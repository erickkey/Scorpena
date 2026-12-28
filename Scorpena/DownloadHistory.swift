import Foundation
import AppKit
import Combine
import SwiftUI

struct HistoryItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var url: String
    var title: String?
    var thumbnailFile: String?
    var audioOnly: Bool
    var date: Date
    /// Set for a whole playlist: how many of its videos were downloaded.
    var playlistCount: Int? = nil
    /// Where the finished file went, and the choices it was made with (format, quality,
    /// no-audio, clip): the same link with the same choices is «already downloaded».
    var filePath: String? = nil
    var localVideo: LocalVideo? = nil
    var settingsKey: String? = nil
    /// Keep a fallback visible in history without treating it as a completed
    /// request for sound. Older entries and deliberate mutes remain reusable.
    var audioCheck: DownloadAudio.Check? = nil
    var matchesRequestedAudio: Bool { audioCheck == nil || audioCheck == .present }
    /// Length of the video in seconds (of the clip, for a clip).
    var duration: Double? = nil
    /// Size of the finished file in bytes.
    var fileSize: Int64? = nil
    /// Keep a single visible row even after the same export went to other folders.
    /// Old history files store only the most recent path and size.
    struct Output: Codable, Equatable {
        let path: String
        let size: Int64?
    }
    var earlierOutputs: [Output]? = nil
    var outputs: [Output] {
        let current = filePath.map { [Output(path: $0, size: fileSize)] } ?? []
        return current + (earlierOutputs ?? [])
    }

    func availableOutput(in destination: URL? = nil) -> URL? {
        let folder = destination?.resolvingSymlinksInPath().standardizedFileURL.path
        for output in outputs {
            let file = URL(fileURLWithPath: output.path)
            if let folder, file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path != folder {
                continue
            }
            guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size > 0,
                  output.size == nil || output.size == Int64(size) else { continue }
            return file
        }
        return nil
    }

    /// Position in the original video. A clip's duration alone cannot tell us this.
    var clipStart: Double? = nil

    var isPlaylist: Bool { playlistCount != nil }

    var trimPosition: Double { savedStart ?? 0 }
    var isVideoClip: Bool { !audioOnly && !isPlaylist && savedStart != nil }
    var hasFrame: Bool { thumbnailFile?.hasSuffix("-frame.jpg") == true }

    private var savedStart: Double? {
        if let clipStart { return clipStart }
        // Earlier versions stored the range only in the fourth field of settingsKey.
        guard let fields = settingsKey?.components(separatedBy: "|"), fields.count == 4 else { return nil }
        let marks = fields[3].components(separatedBy: "-")
        guard marks.count == 2,
              let start = ClipSection.parse(marks[0].replacingOccurrences(of: ".", with: ":")),
              let end = ClipSection.parse(marks[1].replacingOccurrences(of: ".", with: ":")),
              end > start else { return nil }
        return start
    }

    func matchesSearch(_ query: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        return query.isEmpty || title?.range(of: query, options: options) != nil || url.range(of: query, options: options) != nil
    }
}

/// Finished downloads, kept across launches (a JSON file plus small JPEG
/// previews in Application Support) and shown by day. Nothing is dropped
/// automatically; when a day gets past `dayLimit` entries the window offers to
/// clear it. A whole playlist is ONE entry.
final class DownloadHistory: ObservableObject {
    static let shared = DownloadHistory()
    /// A day with more entries than this gets a «clear it» notice.
    static let dayLimit = 100

    @Published private(set) var items: [HistoryItem] = []

    private let dir: URL
    private var storeURL: URL { dir.appendingPathComponent("history.json") }
    private let covers = NSCache<NSString, NSImage>()

    private init() {
        dir = AppSupport.folder.appendingPathComponent("History", isDirectory: true)
        covers.countLimit = 48
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        load()
        prune()
    }

    /// Multiple clips can refer to the same JPEG. Keep a single image for their visible rows.
    func cover(for item: HistoryItem) -> NSImage? {
        guard !item.isPlaylist, let name = item.thumbnailFile else { return nil }
        if let image = covers.object(forKey: name as NSString) { return image }
        let url = dir.appendingPathComponent(name)
        guard let image = NSImage(contentsOf: url) else { return nil }
        covers.setObject(image, forKey: name as NSString)
        return image
    }

    /// Call on the main thread right after a download finishes successfully.
    func record(url: String, audioOnly: Bool, ytDlp: String?, cookieArgs: [String],
                filePath: String? = nil, settingsKey: String? = nil, section: ClipSection? = nil, fileSize: Int64? = nil,
                ffmpeg: String? = nil, audioCheck: DownloadAudio.Check = .present, localVideo: LocalVideo? = nil) {
        // Same link: the new entry replaces the old one, unless the old one is a different file
        // (another clip, another format) — that one stays.
        let linkKey = DownloadLink.key(url)
        func isSame(_ old: HistoryItem) -> Bool {
            !old.isPlaylist && DownloadLink.key(old.url) == linkKey &&
                old.matchesRequestedAudio == (audioCheck == .present) &&
                (old.settingsKey == nil || settingsKey == nil || old.settingsKey == settingsKey)
        }
        let previous = items.first(where: isSame) ?? items.first { !$0.isPlaylist && DownloadLink.key($0.url) == linkKey }
        items.removeAll(where: isSame)
        var item = HistoryItem(url: url,
                               title: localVideo?.name ?? previous?.title,
                               thumbnailFile: previous?.hasFrame == true ? nil : previous?.thumbnailFile,
                               audioOnly: audioOnly,
                               date: Date())
        item.localVideo = localVideo
        item.filePath = filePath
        item.settingsKey = settingsKey
        item.audioCheck = audioCheck == .present ? nil : audioCheck
        item.fileSize = fileSize
        if let filePath, let settingsKey, let previous, previous.settingsKey == settingsKey,
           previous.audioOnly == audioOnly, previous.audioCheck == item.audioCheck,
           previous.localVideo == localVideo {
            let otherCopies = previous.outputs.filter { $0.path != filePath }
            if !otherCopies.isEmpty { item.earlierOutputs = otherCopies }
        }
        item.clipStart = section?.start
        item.duration = section?.length ?? (previous?.settingsKey == nil || previous?.settingsKey == settingsKey ? previous?.duration : nil)
        items.insert(item, at: 0)
        prune()

        prepareFrame(for: item, ffmpeg: ffmpeg)
        if localVideo == nil, item.title == nil || item.thumbnailFile == nil || item.duration == nil, let ytDlp {
            fetchMetadata(for: item.id, url: url, ytDlp: ytDlp, cookieArgs: cookieArgs)
        }
    }

    /// One entry for a whole playlist (its link, name, cover and how many videos came down).
    func recordPlaylist(url: String, title: String?, count: Int, thumbnail: URL?, folder: URL? = nil) {
        items.removeAll { $0.url == url && $0.isPlaylist }
        var item = HistoryItem(url: url, title: title, thumbnailFile: nil, audioOnly: false,
                               date: Date(), playlistCount: count)
        item.filePath = folder?.path
        items.insert(item, at: 0)
        prune()
        guard let thumbnail else { return }
        URLSession.shared.dataTask(with: URLRequest(url: thumbnail, timeoutInterval: 20)) { [weak self] data, _, _ in
            guard let data else { return }
            DispatchQueue.main.async { self?.storeThumbnail(data, for: item.id) }
        }.resume()
    }

    func clear() {
        items.removeAll()
        prune()
    }

    /// Where the file of an entry is now. Entries made before the path was kept are looked for by
    /// their title in the folder the downloads go to (and then remembered).
    func fileURL(for item: HistoryItem) -> URL? {
        let fm = FileManager.default
        if item.isPlaylist {
            guard let path = item.filePath, fm.fileExists(atPath: path) else { return nil }
            return URL(fileURLWithPath: path)
        }
        if item.filePath != nil { return item.availableOutput() }
        guard let title = item.title else { return nil }
        func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let wanted = plain(title)
        guard wanted.count >= 4 else { return nil }
        let folder = UserDefaults.standard.string(forKey: "destinationFolder")
            ?? fm.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? NSHomeDirectory()
        let names = (try? fm.contentsOfDirectory(atPath: folder)) ?? []
        let matches = names.filter { name in
            let stem = (name as NSString).deletingPathExtension
            guard stem.hasSuffix("(Scorpena video downloader)") else { return false }
            let title = String(stem.dropLast("(Scorpena video downloader)".count))
                .replacingOccurrences(of: #"^\d+[xх×]\d+\s+"#, with: "", options: .regularExpression)
            return plain(title) == wanted
        }
        guard matches.count == 1, let name = matches.first else { return nil }
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name)
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index].filePath = url.path; save() }
        return url
    }

    /// The file of an earlier download of this link with the same choices, if it is still there.
    func existingFile(url: String, settingsKey: String, in destination: URL? = nil) -> URL? {
        let wanted = DownloadLink.key(url)
        for item in items where item.matchesRequestedAudio && item.settingsKey == settingsKey
            && DownloadLink.key(item.url) == wanted && item.localVideo?.isCurrent != false {
            if let file = item.availableOutput(in: destination) { return file }
        }
        return nil
    }

    /// One entry out of the list.
    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        prune()
    }

    /// Everything from one day.
    func removeDay(_ day: Date) {
        let calendar = Calendar.current
        items.removeAll { calendar.isDate($0.date, inSameDayAs: day) }
        prune()
    }

    /// Serialized records and covers that the remaining entries no longer need.
    func staleSummary(olderThan cutoff: Date) -> (count: Int, bytes: Int64) {
        let old = items.filter { $0.date < cutoff }
        guard !old.isEmpty else { return (0, 0) }
        let remaining = items.filter { $0.date >= cutoff }
        let covers = Set(old.compactMap(\.thumbnailFile)).subtracting(remaining.compactMap(\.thumbnailFile))
        let coverBytes = covers.reduce(Int64(0)) { sum, name in
            let size = try? dir.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]).fileSize
            return sum + Int64(size ?? 0)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // The enclosing brackets stay. One additional comma goes away if entries remain.
        let recordBytes = max(0, ((try? encoder.encode(old).count) ?? 2) - 2) + (remaining.isEmpty ? 0 : 1)
        return (old.count, coverBytes + Int64(recordBytes))
    }

    func removeEntries(olderThan cutoff: Date) {
        items.removeAll { $0.date < cutoff }
        prune()
    }

    /// Deletes preview files that no entry refers to any more.
    func prune() {
        save()
        let used = Set(items.compactMap(\.thumbnailFile))
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in files where name.hasSuffix(".jpg") && !used.contains(name) {
            covers.removeObject(forKey: name as NSString)
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: Persistence

    @Published private(set) var historyUnreadable = false

    private func load() {
        let data: Data
        do { data = try Data(contentsOf: storeURL) }
        catch {
            historyUnreadable = (error as NSError).code != NSFileReadNoSuchFileError
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // One entry that cannot be read must not wipe all the others.
        struct Lossy: Decodable {
            let item: HistoryItem?
            init(from decoder: Decoder) throws { item = try? HistoryItem(from: decoder) }
        }
        guard let entries = try? decoder.decode([Lossy].self, from: data) else {
            historyUnreadable = true
            DiagnosticReporter.report(.dataRead, details: "История")
            // The file as a whole is unreadable: it is put aside (not written over with an empty list).
            var aside = dir.appendingPathComponent("history-broken.json")
            if FileManager.default.fileExists(atPath: aside.path) {
                aside = dir.appendingPathComponent("history-broken-" + UUID().uuidString + ".json")
            }
            try? FileManager.default.moveItem(at: storeURL, to: aside)
            return
        }
        items = entries.compactMap(\.item)
        if items.count != entries.count {
            let aside = dir.appendingPathComponent("history-before-repair.json")
            try? FileManager.default.removeItem(at: aside)
            try? data.write(to: aside, options: .atomic)
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if historyUnreadable && (items.isEmpty || FileManager.default.fileExists(atPath: storeURL.path)) { return }
        guard let data = try? encoder.encode(items) else { return }
        do {
            try data.write(to: storeURL, options: .atomic)
            historyUnreadable = false
        } catch { DiagnosticReporter.report(.dataRead, details: "Ошибка сохранения истории: " + String((error as NSError).code)) }
    }

    // MARK: Title + preview picture

    /// Asks yt-dlp for the title and thumbnail address of the link we just
    /// downloaded (same cookies that worked for the download), fetches the
    /// picture once and stores a small copy, so the history works offline.
    private func fetchMetadata(for id: UUID, url: String, ytDlp: String, cookieArgs: [String]) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ytDlp)
            p.arguments = ["--no-warnings", "--no-playlist", "--skip-download",
                           "--print", "%(title)s", "--print", "%(thumbnail)s", "--print", "%(duration)s"]
                + DownloadManager.jsRuntimeArgs() + cookieArgs + [url]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = DownloadManager.toolSearchPath(ytDlp: ytDlp)
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8)
            else { return }

            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let title = lines.first.flatMap { $0.isEmpty || $0 == "NA" ? nil : $0 }
            let thumbAddress = lines.count > 1 ? URL(string: lines[1]) : nil
            let seconds = lines.count > 2 ? Double(lines[2]) : nil

            DispatchQueue.main.async { self?.apply(title: title, duration: seconds, to: id) }

            guard let thumbAddress, thumbAddress.scheme?.hasPrefix("http") == true else { return }
            var request = URLRequest(url: thumbAddress)
            request.timeoutInterval = 20
            URLSession.shared.dataTask(with: request) { data, _, _ in
                guard let data else { return }
                DispatchQueue.main.async { self?.storeThumbnail(data, for: id) }
            }.resume()
        }
    }

    private func apply(title: String?, duration: Double?, to id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let title { items[index].title = title }
        // A clip keeps its own length; a whole video gets the length the site reports.
        if let duration, items[index].duration == nil { items[index].duration = duration }
        save()
    }

    /// Entries made before lengths were kept get theirs, a few at a time, one after another.
    func fillMissingDurations(ytDlp: String?) {
        guard let ytDlp, !backfilling else { return }
        let missing = items.filter { $0.duration == nil && !$0.isPlaylist && $0.localVideo == nil }.prefix(12).map { ($0.id, $0.url) }
        guard !missing.isEmpty else { return }
        backfilling = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for (id, url) in missing {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ytDlp)
                p.arguments = ["--no-warnings", "--no-playlist", "--skip-download", "--print", "%(duration)s"]
                    + DownloadManager.jsRuntimeArgs() + [url]
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = DownloadManager.toolSearchPath(ytDlp: ytDlp)
                p.environment = env
                let out = Pipe()
                p.standardOutput = out
                p.standardError = Pipe()
                guard (try? p.run()) != nil else { continue }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8),
                      let seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
                DispatchQueue.main.async { self?.apply(title: nil, duration: seconds, to: id) }
            }
            DispatchQueue.main.async { self?.backfilling = false }
        }
    }
    private var backfilling = false

    // Each clip gets an independent, persistent image. Old entries are filled as
    // they come into view. Never seek in or fetch the full source for a cover.
    private let frameQueue = DispatchQueue(label: "Scorpena.clip-covers", qos: .utility)
    private var readingFrames = Set<UUID>()

    func prepareFrame(for item: HistoryItem, ffmpeg: String? = nil) {
        guard item.isVideoClip, !item.hasFrame, let path = item.filePath,
              let tool = ffmpeg ?? ToolLocator.find("ffmpeg", userOverride: UserDefaults.standard.string(forKey: "ffmpegPath")),
              readingFrames.insert(item.id).inserted else { return }
        frameQueue.async { [weak self] in
            let data = Self.firstFrame(file: URL(fileURLWithPath: path), ffmpeg: tool)
            DispatchQueue.main.async {
                guard let self else { return }
                self.readingFrames.remove(item.id)
                if let data { self.storeThumbnail(data, for: item.id, frame: true) }
            }
        }
    }

    static func firstFrame(file: URL, ffmpeg: String) -> Data? {
        guard file.isFileURL, ["mp4", "mov", "mkv", "webm"].contains(file.pathExtension.lowercased()),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-nostdin", "-loglevel", "error", "-protocol_whitelist", "file",
                             "-format_whitelist", "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm",
                             "-threads", "2", "-i", file.path, "-map", "0:V:0", "-an",
                             "-frames:v", "1", "-vf", "scale=320:320:force_original_aspect_ratio=decrease",
                             "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "3", "pipe:1"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        return process.terminationStatus == 0 && !data.isEmpty ? data : nil
    }

    private func storeThumbnail(_ data: Data, for id: UUID, frame: Bool = false) {
        guard let index = items.firstIndex(where: { $0.id == id }), !items[index].hasFrame,
              let jpeg = frame ? data : Self.smallJPEG(from: data) else { return }
        let old = items[index].thumbnailFile
        let name = id.uuidString + (frame ? "-frame.jpg" : ".jpg")
        guard (try? jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil else { return }
        covers.removeObject(forKey: name as NSString)
        items[index].thumbnailFile = name
        save()
        if let old, old != name, old.hasSuffix(".jpg"), !old.contains("/"),
           !items.contains(where: { $0.thumbnailFile == old }) {
            covers.removeObject(forKey: old as NSString)
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(old))
        }
    }

    private static func smallJPEG(from data: Data, maxWidth: CGFloat = 320) -> Data? {
        guard let image = NSImage(data: data),
              let source = image.representations.first
        else { return nil }
        let width = CGFloat(source.pixelsWide > 0 ? source.pixelsWide : Int(image.size.width))
        let height = CGFloat(source.pixelsHigh > 0 ? source.pixelsHigh : Int(image.size.height))
        guard width > 0, height > 0 else { return nil }
        let scale = min(1, maxWidth / width)
        let size = NSSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}

struct HistoryView: View {
    var onPick: (String) -> Void
    var onClose: () -> Void

    @ObservedObject private var history = DownloadHistory.shared
    @ObservedObject private var languageSettings = LanguageSettings.shared

    @State private var confirmingClear = false
    @State private var dayToClear: Date?
    @State private var hoveredDay: Date?
    @State private var collapsedDays: Set<Date> = []
    @State private var search = ""

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Entries grouped by day, newest day first.
    private var days: [(day: Date, items: [HistoryItem])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: history.items.filter { $0.matchesSearch(query) }) { calendar.startOfDay(for: $0.date) }
        return grouped.keys.sorted(by: >).map { day in
            (day, grouped[day]!.sorted { $0.date > $1.date })
        }
    }

    private var locale: Locale {
        Locale(identifier: languageSettings.language.localeIdentifier)
    }

    /// «Сегодня», «Вчера», then «27 октября» (with the year for earlier years).
    private func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return tr("Сегодня") }
        if calendar.isDateInYesterday(day) { return tr("Вчера") }
        let sameYear = calendar.isDate(day, equalTo: Date(), toGranularity: .year)
        let format: Date.FormatStyle = sameYear
            ? .dateTime.day().month(.wide)
            : .dateTime.day().month(.wide).year()
        return day.formatted(format.locale(locale))
    }

    var body: some View {
        let visibleDays = days
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                WindowTitleRow(title: tr("История скачиваний"))
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(tr("Поиск"), text: $search)
                        .disableAutocorrection(true)
                }
                .font(.callout)
                .fieldStyle()
                .frame(width: 156)
            }
            .padding(EdgeInsets(top: 22, leading: 24, bottom: 6, trailing: 24))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if visibleDays.isEmpty {
                        Text(history.historyUnreadable && history.items.isEmpty ? tr("Не получилось загрузить историю") : (query.isEmpty ? tr("Пока нет скачиваний") : tr("Ничего не найдено")))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else {
                        ForEach(Array(visibleDays.enumerated()), id: \.element.day) { index, group in
                            if query.isEmpty {
                                dayHeader(group.day, count: group.items.count, allDays: visibleDays.map(\.day), isFirst: index == 0)
                            } else {
                                Text(dayTitle(group.day)).font(.subheadline.weight(.semibold)).padding(.top, 10)
                            }
                            if !query.isEmpty || !collapsedDays.contains(group.day) {
                                ForEach(group.items) { item in
                                    HistoryRow(item: item, onPick: onPick)
                                }
                            }
                        }
                    }
                }
                .padding(EdgeInsets(top: 0, leading: 24, bottom: 8, trailing: 24))
                .background(AlwaysVisibleScroller())
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            HStack(spacing: 8) {
                Button(tr("Очистить историю")) { confirmingClear = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(history.items.isEmpty ? Color.secondary : Color.red)
                    .disabled(history.items.isEmpty)
                Spacer(minLength: 8)
                Button(tr("Закрыть")) { onClose() }
                    .buttonStyle(PrimaryPillStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .padding(EdgeInsets(top: 12, leading: 24, bottom: 16, trailing: 24))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(tr("Очистить историю?"), isPresented: $confirmingClear) {
            Button(tr("Очистить"), role: .destructive) { history.clear() }
            Button(tr("Отмена"), role: .cancel) {}
        } message: {
            Text(tr("Список будет удалён. Скачанные файлы не затрагиваются."))
        }
        .alert(trf("Очистить записи за %@?", dayToClear.map { dayTitle($0).lowercased() } ?? ""),
               isPresented: Binding(get: { dayToClear != nil }, set: { if !$0 { dayToClear = nil } })) {
            Button(tr("Очистить"), role: .destructive) {
                if let day = dayToClear { history.removeDay(day) }
                dayToClear = nil
            }
            Button(tr("Отмена"), role: .cancel) { dayToClear = nil }
        } message: {
            Text(trf("Записи за %@ будут удалены из списка. Скачанные файлы не затрагиваются.",
                     dayToClear.map { dayTitle($0).lowercased() } ?? ""))
        }
    }

    private func dayHeader(_ day: Date, count: Int, allDays: [Date], isFirst: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
            Button {
                if collapsedDays.contains(day) { collapsedDays.remove(day) } else { collapsedDays.insert(day) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: collapsedDays.contains(day) ? "chevron.right" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(dayTitle(day)).font(.subheadline.weight(.semibold))
                    Text("\(count)").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
                if isFirst {
                    let allCollapsed = allDays.allSatisfy { collapsedDays.contains($0) }
                    Button(allCollapsed ? tr("Развернуть все") : tr("Свернуть все")) {
                        collapsedDays = allCollapsed ? [] : Set(allDays)
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Button { dayToClear = day } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Like the cross on an entry: only while the pointer is over this day.
                .opacity(hoveredDay == day ? 1 : 0)
                .allowsHitTesting(hoveredDay == day)
                .help(trf("Очистить записи за %@", dayTitle(day).lowercased()))
                .accessibilityLabel(trf("Очистить записи за %@", dayTitle(day).lowercased()))
            }
            if count > DownloadHistory.dayLimit {
                Text(tr("За этот день больше 100 записей. Можно очистить."))
                    .font(.caption)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.14)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.yellow.opacity(0.5)))
            }
        }
        .padding(.top, 10)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.12)) {
                if inside { hoveredDay = day } else if hoveredDay == day { hoveredDay = nil }
            }
        }
    }
}

/// A pointer transition only updates this row's controls.
private struct HistoryRow: View {
    let item: HistoryItem
    let onPick: (String) -> Void
    private let history = DownloadHistory.shared
    @ObservedObject private var languageSettings = LanguageSettings.shared
    @State private var hovering = false
    @State private var missing = false

    var body: some View {
        Button {
            if item.localVideo != nil { TrimPanel.shared.show(from: item) }
            else { onPick(item.url) }
        } label: {
            HStack(spacing: 12) {
                thumbnail
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: item.isPlaylist ? "list.bullet.rectangle" : (item.audioOnly ? "music.note" : "film"))
                        if let count = item.playlistCount {
                            Text(trf("Плейлист · %d видео", count))
                        } else {
                            Text(item.audioOnly ? tr("Звук") : tr("Видео"))
                        }
                        if let size = item.fileSize, size > 0 {
                            Text("·")
                            Text(ContentView.formatBytes(size))
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    Text(item.title ?? URL(string: item.url)?.host ?? item.url)
                        .font(.callout.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(item.localVideo?.file.deletingLastPathComponent().lastPathComponent ?? item.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            controls.animation(.easeOut(duration: 0.12), value: hovering)
        }
        .onAppear { history.prepareFrame(for: item) }
        .onHover { hovering = $0 }
    }

    private var controls: some View {
        ZStack(alignment: .topTrailing) {
            if hovering {
                HStack(spacing: 6) {
                    // Show the file (or the playlist's folder) in Finder, or say that it isn't there any more.
                    if missing {
                        Text(FileReveal.missingText(folder: item.isPlaylist))
                            .font(.caption2.weight(.medium)).foregroundStyle(.red).lineLimit(1).fixedSize()
                    } else {
                        actionButton(FileReveal.buttonTitle(folder: item.isPlaylist)) {
                            if !FileReveal.show(history.fileURL(for: item)) {
                                missing = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { missing = false }
                            }
                        } label: {
                            Image(systemName: "folder").font(.system(size: 10, weight: .semibold))
                        }
                    }
                    if !item.isPlaylist && (item.localVideo != nil || ContentView.isCheckable(item.url)) {
                        actionButton(tr("Вырезать фрагмент")) {
                            TrimPanel.shared.show(from: item)
                        } label: {
                            ToolbarIcon(name: "scissors", dimension: 15)
                        }
                    }
                    actionButton(tr("Удалить из истории")) {
                        history.remove(id: item.id)
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    }
                }
                .padding(8)
                .transition(.opacity)
            } else {
                Text(item.date.formatted(date: .omitted, time: .shortened))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.top, 11)
                    .padding(.trailing, 14)
                    .allowsHitTesting(false)
            }
        }
    }

    private func actionButton<Label: View>(_ title: String, action: @escaping () -> Void,
                                           @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            label()
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.primary.opacity(0.1)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private static let placeholder = Bundle.main.url(forResource: "HistoryPlaceholder", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    private var thumbnail: some View {
        Group {
            if let image = history.cover(for: item) ?? Self.placeholder {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.2)
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        // The length of the video, in the corner of the cover (not next to the time it was downloaded).
        .overlay(alignment: .bottomTrailing) {
            if !item.isPlaylist, let seconds = item.duration, seconds > 0 {
                Text(ClipSection.clock(seconds))
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.72)))
                    .padding(4)
            }
        }
    }
}
