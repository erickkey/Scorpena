import SwiftUI

/// Keep the cause and its parameters so an open error can follow a change of language.
struct DownloadIssue: Equatable {
    let key: String
    var argument: String?
    var date: Date?
    var countries: [String] = []
    let restartFromBeginning: Bool

    init(_ key: String, argument: String? = nil, date: Date? = nil, countries: [String] = [],
         restartFromBeginning: Bool = false) {
        self.key = key
        self.argument = argument
        self.date = date
        self.countries = countries
        self.restartFromBeginning = restartFromBeginning
    }

    var text: String {
        if let date {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: LanguageSettings.shared.language.localeIdentifier)
            if Calendar.current.isDateInToday(date) {
                formatter.timeStyle = .short
                return trf("Эфир начнётся сегодня в %@. Записи пока нет.", formatter.string(from: date))
            }
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            formatter.doesRelativeDateFormatting = true
            return trf(key, formatter.string(from: date))
        }
        if let argument { return trf(key, argument) }
        return tr(key)
    }

    static let liveArguments = [
        "--print", "pre_process:SCORPENA_LIVE|%(live_status)s|%(release_timestamp)s",
        "--no-simulate", "--no-quiet", "--progress"
    ]
    static let fileFilter = "ext != unknown_video & live_status !=? is_live & live_status !=? is_upcoming"

    static func liveIssue(in log: String, failed: Bool) -> DownloadIssue? {
        guard let line = log.components(separatedBy: .newlines).last(where: { $0.hasPrefix("SCORPENA_LIVE|") }) else { return nil }
        let parts = line.components(separatedBy: "|")
        guard parts.count == 3 else { return nil }
        switch parts[1] {
        case "is_upcoming":
            if let seconds = Double(parts[2]), seconds.isFinite, seconds > 0 {
                return .init("Эфир начнётся %@. Записи пока нет.", date: Date(timeIntervalSince1970: seconds))
            }
            return .init("Эфир ещё не начался. Записи пока нет.")
        case "is_live": return .init("Эфир ещё идёт. Запись можно будет скачать, если автор её опубликует.")
        case "post_live" where failed: return .init("Эфир закончился. Сайт готовит запись.")
        default: return nil
        }
    }

    static func forbidden(_ link: String) -> DownloadIssue {
        .init("%@ отклонил скачивание. Если включён VPN, попробуй выключить его и повторить скачивание.", argument: DownloadManager.siteName(link))
    }

    static let resumeUnsupported = DownloadIssue("Сайт не позволяет продолжить загрузку с места остановки.",
                                                  restartFromBeginning: true)
    static let resumeFailed = DownloadIssue("Не получилось продолжить загрузку.", restartFromBeginning: true)
    static let connectionLost = DownloadIssue("Во время скачивания прервалось соединение с сайтом.")

    /// Only diagnose the last failed request. A rejected byte range alone says
    /// nothing about whether the original file changed.
    static func resumeIssue(_ log: String, resuming: Bool) -> DownloadIssue? {
        let text = log.lowercased()
        guard resuming || text.contains("[download] resuming download at byte") else { return nil }
        let cause = text.components(separatedBy: "error:").last ?? text
        if ["remote file has changed", "remote file changed", "source file has changed", "file has changed since"].contains(where: cause.contains) {
            return .init("Видео на сайте изменилось. Продолжить загрузку невозможно.", restartFromBeginning: true)
        }
        if cause.contains("no such file or directory"), cause.contains(".part") {
            return .init("Недокачанный файл не найден.", restartFromBeginning: true)
        }
        if ["does not support resume", "does not support resuming", "does not support byte ranges",
            "does not support range requests", "doesn't support resuming"].contains(where: cause.contains) {
            return .resumeUnsupported
        }
        if cause.contains("http error 416") || cause.contains("range not satisfiable") ||
           cause.contains("unable to resume") || cause.contains("cannot resume") { return .resumeFailed }
        return nil
    }

    static func classify(_ log: String, link: String, canChangeQuality: Bool = true) -> DownloadIssue? {
        let last = log.range(of: "ERROR:", options: [.backwards, .caseInsensitive]).map { String(log[$0.upperBound...]) } ?? log
        let l = last.lowercased()
        func has(_ phrases: String...) -> Bool { phrases.contains(where: l.contains) }

        if has("no space left on device", "disk is full") { return .init("Не хватает места на диске. Освободи место или выбери другой диск.") }
        if has("permission denied", "read-only file system"), !l.contains("cookie") { return .init("Не получилось записать временный файл.") }
        if has("http error 429", "too many requests", "rate-limit reached") { return .init("Сайт попросил подождать. Попробуй позже.") }
        if has("http error 503", "503 service unavailable", "server returned 503") { return .init("Сайт временно недоступен. Попробуй позже.") }
        if has("connection reset by peer", "remote end closed connection", "connection aborted", "connection was lost") {
            return .connectionLost
        }
        if has("internet connection appears to be offline") { return .init("Нет подключения к интернету.") }
        if has("timed out", "timeout error") { return .init("Сайт долго не отвечает. Попробуй позже.") }
        if has("drm protected", "drm-protected", "protected by drm") { return .init("Это видео защищено от скачивания.") }
        if has("this live event will begin", "premieres in ", "premieres at ", "will begin at ", "live event has not started", "is upcoming") {
            if let range = last.range(of: #"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:Z|[+-]\d{2}:?\d{2})"#, options: .regularExpression),
               let date = ISO8601DateFormatter().date(from: String(last[range])) {
                return .init("Эфир начнётся %@. Записи пока нет.", date: date)
            }
            return .init("Эфир ещё не начался. Записи пока нет.")
        }
        if has("live stream recording is not available yet", "live stream is being processed", "processing the live recording") {
            return .init("Эфир закончился. Сайт готовит запись.")
        }
        if has("live event is still in progress", "livestream is ongoing", "live stream is currently running", "is currently live") {
            return .init("Эфир ещё идёт. Запись можно будет скачать, если автор её опубликует.")
        }
        let region = RegionAvailability.parse(last)
        if let region {
            if region.isEmpty { return .init("Видео сейчас недоступно.") }
            return .init("Это видео недоступно в твоей стране.", countries: region)
        }
        if has("this video is available in ", "this video is blocked in ", "not made this video available in your country", "not available in your country", "blocked in your country", "geo restrict", "geo-restrict", "not available from your location") {
            return .init("Это видео недоступно в твоей стране. Включи VPN или поменяй в нём страну и попробуй ещё раз.")
        }
        if has("only for friends", "only available to friends", "only available for friends", "friends only", "friends-only") { return .init("Видео доступно только друзьям автора.") }
        if has("members-only", "join this channel", "paid subscription") { return .init("Для этого видео нужна платная подписка на канал.") }
        if has("private video", "video is private", "video is password protected") { return .init("Доступ к этому видео ограничен.") }
        if has("video has been removed", "video has been deleted", "video was removed", "video was deleted", "removed by the uploader") { return .init("Видео удалено.") }
        if DownloadManager.isBotCheck(l), DownloadManager.isYouTubeLink(link) { return .init("YouTube запросил проверку и не дал скачать видео. Повтори скачивание позже или попробуй без VPN, если он включён.") }
        if has("http error 403", "http 403", "403 forbidden") ||
            (has("ffmpeg exited with code") && log.range(of: #"(?:HTTP error|Server returned) 403\b"#,
                                                      options: [.regularExpression, .caseInsensitive]) != nil) {
            return forbidden(link)
        }
        if let live = liveIssue(in: log, failed: true) { return live }
        let unavailable = l.range(of: #"^\s*\[dailymotion\]\s+\S+:\s*not found\.?\s*$"#,
                                  options: .regularExpression) != nil
        let pageMissing = has("unable to download webpage") && has("http error 404", "http error 410")
        if pageMissing || unavailable || has("video unavailable", "this video is not available", "this video is unavailable") {
            return .init("Видео сейчас недоступно.")
        }
        if has("is not a valid url", "unsupported url") { return .init("Не получилось распознать ссылку. Вставь ссылку на страницу с видео.") }
        if log.contains("[generic]"), log.contains("could be a direct video link"),
           has("did not match filter", "does not pass filter", ".unknown_video: invalid data") { return .init("Здесь нет видео или аудио. Нужна другая ссылка.") }
        if has("requested format is not available") {
            return .init(canChangeQuality ? "Не нашёлся формат под выбранное качество. Попробуй «Максимальное»." : "Не получилось скачать видео с этого сайта.")
        }
        if has("unable to resolve host", "could not resolve host", "could not contact dns", "network is unreachable", "connection refused", "nodename nor servname", "temporary failure in name resolution") {
            return .init("Не получилось связаться с сайтом. Если включён VPN, попробуй его выключить.")
        }
        return nil
    }
}

enum RegionAvailability {
    // Typical VPN locations, in display order. Only include locations allowed for this video.
    private static let preferredLocations = [
        "DE", "NL", "US", "FR", "GB", "RU", "FI", "SE", "CH", "PL", "CA", "TR",
        "KZ", "ES", "IT", "JP", "AU", "SG", "AT", "CZ", "NO", "BE", "IE", "RO",
        "EE", "LV", "LT", "HK", "KR", "IN", "BR", "AE"
    ]

    static func displayNames(for codes: [String], locale: Locale) -> [String] {
        func name(_ code: String) -> String { locale.localizedString(forRegionCode: code) ?? code }
        var remaining = Set(codes)
        let first = preferredLocations.filter { remaining.remove($0) != nil }
        let rest = remaining.map(name).sorted {
            $0.compare($1, options: .caseInsensitive, range: nil, locale: locale) == .orderedAscending
        }
        return first.map(name) + rest
    }

    // ISO 3166-1 territories used by yt-dlp. Its formal country names can differ from
    // Foundation's display names, and some contain commas (for example the two Congos).
    private static let codes = Set("""
        AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS
        BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE
        EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM
        HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC
        LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA
        NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW
        SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO
        TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let names: [String: String] = {
        let english = Locale(identifier: "en_US")
        var map: [String: String] = [
            "antigua and barbuda": "AG",
            "bolivia, plurinational state of": "BO",
            "bonaire, sint eustatius and saba": "BQ",
            "bosnia and herzegovina": "BA",
            "british indian ocean territory": "IO",
            "brunei darussalam": "BN",
            "china": "CN",
            "congo": "CG",
            "congo, the democratic republic of the": "CD",
            "czech republic": "CZ",
            "côte d'ivoire": "CI",
            "falkland islands (malvinas)": "FK",
            "heard island and mcdonald islands": "HM",
            "holy see (vatican city state)": "VA",
            "iran, islamic republic of": "IR",
            "korea, democratic people's republic of": "KP",
            "korea, republic of": "KR",
            "lao people's democratic republic": "LA",
            "macedonia, the former yugoslav republic of": "MK",
            "micronesia, federated states of": "FM",
            "moldova, republic of": "MD",
            "myanmar": "MM",
            "palestine, state of": "PS",
            "pitcairn": "PN",
            "russian federation": "RU",
            "saint barthélemy": "BL",
            "saint helena, ascension and tristan da cunha": "SH",
            "saint kitts and nevis": "KN",
            "saint lucia": "LC",
            "saint martin (french part)": "MF",
            "saint pierre and miquelon": "PM",
            "saint vincent and the grenadines": "VC",
            "sao tome and principe": "ST",
            "sint maarten (dutch part)": "SX",
            "south georgia and the south sandwich islands": "GS",
            "svalbard and jan mayen": "SJ",
            "swaziland": "SZ",
            "syrian arab republic": "SY",
            "taiwan, province of china": "TW",
            "tanzania, united republic of": "TZ",
            "the netherlands": "NL",
            "trinidad and tobago": "TT",
            "turkey": "TR",
            "turks and caicos islands": "TC",
            "uk": "GB",
            "united states minor outlying islands": "UM",
            "united states of america": "US",
            "venezuela, bolivarian republic of": "VE",
            "viet nam": "VN",
            "virgin islands, british": "VG",
            "virgin islands, u.s.": "VI",
            "wallis and futuna": "WF",
        ]
        for code in codes {
            map[code.lowercased()] = code
            if let name = english.localizedString(forRegionCode: code) { map[name.lowercased()] = code }
        }
        return map
    }()

    /// Only complete, explicitly labelled lists can establish availability.
    static func parse(_ text: String) -> [String]? {
        let markers = [("this video is available in ", false), ("this video is blocked in ", true)]
        for line in text.lowercased().components(separatedBy: .newlines) {
            for (marker, blocked) in markers {
                guard let range = line.range(of: marker) else { continue }
                var list = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if list.hasSuffix(".") { list.removeLast() }
                for prefix in ["the following countries: ", "this country list: "] where list.hasPrefix(prefix) { list.removeFirst(prefix.count) }
                var found = Set<String>()
                while !list.isEmpty {
                    if let code = names[list] { found.insert(code); break }
                    guard let separator = list.indices.reversed().first(where: { list[$0] == "," && names[String(list[..<$0])] != nil }),
                          let code = names[String(list[..<separator])] else { return nil }
                    found.insert(code)
                    list = String(list[list.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
                    if list.isEmpty { return nil }
                }
                guard !found.isEmpty else { return nil }
                return (blocked ? codes.subtracting(found) : found).sorted()
            }
        }
        return nil
    }
}

struct DownloadIssueDetails<Message: View>: View {
    let codes: [String]
    var alignment: HorizontalAlignment = .leading
    @ViewBuilder var message: Message

    var body: some View {
        if codes.isEmpty {
            message
        } else {
            VStack(alignment: alignment, spacing: 5) {
                message
                AvailableCountriesHint(codes: codes)
                    .id(codes)
            }
        }
    }
}

private struct AvailableCountriesHint: View {
    let codes: [String]
    @ObservedObject private var language = LanguageSettings.shared
    @State private var showing = false
    @State private var overLabel = false
    @State private var overHint = false

    var body: some View {
        let names = countryNames
        Text(tr("Доступные страны"))
            .underline(pattern: .dot)
            .accessibilityValue(Text(verbatim: names))
            .contentShape(Rectangle())
            .onHover { inside in
                overLabel = inside
                if inside { showing = true }
            }
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                let font = NSFont.preferredFont(forTextStyle: .callout)
                let width = ceil((names as NSString).size(withAttributes: [.font: font]).width) + 2
                let text = Text(verbatim: names).font(Font(font)).fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .vertical) {
                    text
                    ScrollView { text }
                }
                .frame(width: min(width, 340), alignment: .leading)
                .frame(maxHeight: 210)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .padding(12)
                .contentShape(Rectangle())
                .onHover { overHint = $0 }
                .onDisappear { overHint = false }
            }
            .task(id: overLabel || overHint) {
                guard showing, !overLabel, !overHint else { return }
                // Give the pointer time to cross the gap between the label and the popover.
                do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
                showing = false
            }
    }

    private var countryNames: String {
        let locale = Locale(identifier: language.language.localeIdentifier)
        return RegionAvailability.displayNames(for: codes, locale: locale)
            .joined(separator: language.language == .zh ? "、" : ", ")
    }
}
