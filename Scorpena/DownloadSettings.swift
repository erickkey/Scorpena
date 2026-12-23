import Foundation

/// The container «Скачать видео» saves. MP4 and MOV prefer H.264 for SDR.
/// HDR keeps a compatible stream or uses a 10-bit encoder.
enum VideoFormat: String, CaseIterable, Identifiable {
    case mp4, mov, webm, mkv

    static let key = "videoFormat"
    var id: String { rawValue }

    static var current: VideoFormat {
        VideoFormat(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .mp4
    }

    var title: String {
        switch self {
        case .mp4:  return "MP4"
        case .mov:  return "MOV"
        case .webm: return "WebM"
        case .mkv:  return "MKV"
        }
    }

    /// MP4 and MOV are checked afterwards and converted to H.264 for SDR when needed.
    var convertsToH264: Bool { self == .mp4 || self == .mov }

    static let fileExtensions: Set<String> = ["mp4", "mkv", "webm", "mov", "m4v"]
}

enum VideoStreamSelection {
    // yt-dlp returns its formats in this order in the probe, worst first.
    static let sortArguments = ["--format-sort-force", "-S", "height,res,hdr,fps"]

    static func formatSelector(height: Int?, exact: Bool, stripAudio: Bool, playlistLimit: Bool = false) -> String {
        guard let height else { return stripAudio ? "bv*" : "bv*+ba/bv*" }
        if exact {
            let video = "bv*[height=\(height)]"
            return stripAudio ? video : "\(video)+ba/\(video)"
        }
        if playlistLimit {
            let within = "bv*[height<=\(height)]"
            let above = "wv*[height>\(height)]"
            let unknown = "bv*[height<=?\(height)]"
            // Prefer a source at or below the requested resolution. If there are only larger
            // versions, choose the smallest one for downscaling to the playlist limit.
            let alternatives = [within, above, unknown]
            return (stripAudio ? alternatives : alternatives.flatMap { ["\($0)+ba", $0] }).joined(separator: "/")
        }
        let known = "[height<=\(height)]"
        let includingUnknown = "[height<=?\(height)]"
        return stripAudio ? "bv*\(known)/b\(known)/bv*\(includingUnknown)"
            : "bv*\(known)+ba/b\(known)/bv*\(includingUnknown)+ba/b\(includingUnknown)/bv*\(includingUnknown)"
    }

    struct Sizes {
        var heights: [Int] = []
        var withAudio: [Int: Int64] = [:]
        var withoutAudio: [Int: Int64] = [:]
    }

    static func sizes(formats: [[String: Any]], duration: Double?) -> Sizes {
        func estimate(_ format: [String: Any], bitrateKey: String = "tbr", useReportedSize: Bool = true) -> Int64? {
            if useReportedSize {
                for key in ["filesize", "filesize_approx"] {
                    if let bytes = (format[key] as? NSNumber)?.int64Value, bytes > 0 { return bytes }
                }
            }
            guard let duration, let bitrate = (format[bitrateKey] as? NSNumber)?.doubleValue else { return nil }
            let bytes = duration * bitrate * 125
            guard bytes >= 1, bytes < Double(Int64.max) else { return nil }
            return Int64(bytes)
        }

        let formats = formats.filter { ($0["has_drm"] as? Bool) != true }
        let audio = formats.last {
            guard $0["vcodec"] as? String == "none", let codec = $0["acodec"] as? String else { return false }
            return codec != "none"
        }
        let audioBytes = audio.flatMap { estimate($0) ?? estimate($0, bitrateKey: "abr") }
        var result = Sizes()
        var seen = Set<Int>()
        for video in formats.reversed() {
            guard let codec = video["vcodec"] as? String, codec != "none",
                  let height = video["height"] as? Int, height > 0, seen.insert(height).inserted else { continue }
            result.heights.append(height)
            let hasAudio = video["acodec"] as? String != "none"
            let videoBytes = estimate(video)
            if hasAudio {
                result.withAudio[height] = videoBytes
                if let videoBytes, let muxedAudio = estimate(video, bitrateKey: "abr", useReportedSize: false), videoBytes > muxedAudio {
                    result.withoutAudio[height] = videoBytes - muxedAudio
                } else {
                    result.withoutAudio[height] = estimate(video, bitrateKey: "vbr", useReportedSize: false)
                }
            } else {
                result.withoutAudio[height] = videoBytes
                if let videoBytes {
                    if let audioBytes, audioBytes <= Int64.max - videoBytes {
                        result.withAudio[height] = videoBytes + audioBytes
                    } else if audio == nil {
                        result.withAudio[height] = videoBytes
                    }
                }
            }
        }
        result.heights.sort(by: >)
        return result
    }
}

/// The format «Скачать звук» saves.
enum AudioFormat: String, CaseIterable, Identifiable {
    case mp3, wav, m4a

    static let key = "audioFormat"
    var id: String { rawValue }

    static var current: AudioFormat {
        AudioFormat(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .mp3
    }

    var title: String {
        switch self {
        case .mp3: return "MP3"
        case .wav: return "WAV"
        case .m4a: return "M4A"
        }
    }

    /// "Готово ✅ (MP3)" — just the format, no extras.
    var resultName: String { title }

    var fileExtensions: Set<String> {
        switch self {
        case .mp3: return ["mp3"]
        case .wav: return ["wav"]
        case .m4a: return ["m4a", "aac"]
        }
    }

    /// yt-dlp options for audio-only downloads. MP3 and M4A (AAC audio,
    /// which every Apple app plays) get the cover art and tags; WAV can't carry them.
    var ytDlpArgs: [String] {
        let tags = ["--embed-metadata", "--embed-thumbnail", "--convert-thumbnails", "jpg"]
        switch self {
        case .mp3: return ["-f", "ba/b", "-x", "--audio-format", "mp3", "--audio-quality", "320K"] + tags
        case .wav: return ["-f", "ba/b", "-x", "--audio-format", "wav"]
        case .m4a: return ["-f", "ba[ext=m4a]/ba/b", "-x", "--audio-format", "m4a"] + tags
        }
    }
}

/// Download speed cap, chosen with a 10-step slider in «Дополнительно». Steps
/// are in megabits per second — the unit an internet plan is sold in; the
/// matching MB/s is shown beside it. The last step means "no limit" (default).
enum SpeedLimit {
    static let key = "speedLimitStep"
    /// Mbit/s for each step; 0 = no limit.
    static let steps = [5, 10, 20, 30, 50, 75, 100, 150, 200, 0]
    static var defaultStep: Int { steps.count - 1 }

    private static func mbit(step: Int) -> Int { steps[min(max(step, 0), steps.count - 1)] }

    /// Mbit/s for the saved step (0 = no limit).
    static var current: Int {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key) != nil else { return 0 }
        return mbit(step: defaults.integer(forKey: key))
    }

    /// "50 Мбит/с"
    static func title(step: Int) -> String {
        let value = mbit(step: step)
        return value == 0 ? tr("Без ограничения") : trf("%d Мбит/с", value)
    }

    /// "≈ 6,3 МБ/с" — the same speed in the units file sizes use.
    static func megabytesNote(step: Int) -> String? {
        let value = mbit(step: step)
        guard value > 0 else { return nil }
        let formatter = NumberFormatter()
        formatter.maximumFractionDigits = 1
        formatter.minimumFractionDigits = 0
        let text = formatter.string(from: NSNumber(value: Double(value) / 8)) ?? "\(value / 8)"
        return trf("≈ %@ МБ/с", text)
    }

    /// yt-dlp wants bytes per second; the limit comes in kilobits per second.
    static func ytDlpArgs(kbit: Int) -> [String] {
        kbit > 0 ? ["--limit-rate", "\(kbit * 125)"] : []
    }
}

/// The part of a video to save instead of all of it (seconds from the start).
struct ClipSection: Codable, Hashable {
    var start: Double
    var end: Double

    var length: Double { max(0, end - start) }

    // The fields, queue and file name use the same precision as --download-sections.
    static func hundredths(_ seconds: Double) -> Int {
        Int(exactly: (max(0, seconds) * 100).rounded()) ?? 0
    }

    static func mark(_ seconds: Double) -> String {
        let value = hundredths(seconds)
        let fraction = value % 100
        return clock(Double(value / 100)) + (fraction == 0 ? "" : String(format: ".%02d", fraction))
    }

    /// Keep the previous whole-second names, distinguish fractions from hours.
    var fileTag: String {
        func text(_ t: Double) -> String {
            Self.mark(t).replacingOccurrences(of: ".", with: ",").replacingOccurrences(of: ":", with: ".")
        }
        return text(start) + "-" + text(end)
    }

    /// yt-dlp's `--download-sections` value.
    var ytDlpValue: String {
        func seconds(_ t: Double) -> String {
            let value = Self.hundredths(t)
            return "\(value / 100)." + String(format: "%02d", value % 100)
        }
        return "*\(seconds(start))-\(seconds(end))"
    }

    /// FFmpeg sees clip-relative timestamps. Match the two rounded marks sent to yt-dlp.
    var audioFadeFilter: String? {
        let duration = Self.hundredths(end) - Self.hundredths(start)
        guard duration > 0, duration <= Int.max / 10 else { return nil }
        let fadeMS = 5
        let fadeOutMS = duration * 10 - fadeMS
        return "afade=t=in:d=\(fadeMS)ms,afade=t=out:st=\(fadeOutMS)ms:d=\(fadeMS)ms"
    }

    /// «1:07» or «1:02:03» for the fields of the clip window.
    static func clock(_ t: Double) -> String {
        let s = max(0, Int(t.rounded()))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// Reads «1:07», «1:02:03», «67» or «67,5» (seconds); nil when it isn't a time.
    static func parse(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty else { return nil }
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= 3 else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            let pattern = index == parts.count - 1 ? #"^[0-9]+(?:\.[0-9]+)?$"# : #"^[0-9]+$"#
            guard part.range(of: pattern, options: .regularExpression) != nil,
                  let value = Double(part), index == 0 || value < 60 else { return nil }
            total = total * 60 + value
            guard total.isFinite, total < Double(Int.max / 1000) else { return nil }
        }
        return total
    }
}

/// Identity for comparing downloads. Keep the original URL for playback and for yt-dlp.
enum DownloadLink {
    static func key(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = DownloadManager.normalizedURLString(trimmed)
        guard !trimmed.isEmpty, var parts = URLComponents(string: url) else { return trimmed }
        // A path, query or fragment can contain a case-sensitive video ID.
        let host = parts.percentEncodedHost?.lowercased()
        parts.scheme = parts.scheme?.lowercased()
        parts.percentEncodedHost = host
        let canonical = parts.string ?? trimmed
        guard DownloadManager.isYouTubeLink(url) else { return canonical }
        let path = parts.path.split(separator: "/")
        let id: String?
        if parts.host?.lowercased() == "youtu.be", path.count == 1 {
            id = String(path[0])
        } else if parts.path == "/watch" {
            id = parts.queryItems?.first { $0.name == "v" }?.value
        } else if path.count == 2, ["shorts", "embed", "live"].contains(String(path[0])) {
            id = String(path[1])
        } else {
            id = nil
        }
        guard let id, id.utf8.count == 11, id.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return canonical }
        return "https://www.youtube.com/watch?v=" + id
    }
}

extension QueuedDownload {
    /// Everything that makes one file differ from another of the same link.
    var settingsKey: String {
        [audioOnly ? "a" + audioFormat.rawValue : "v" + videoFormat.rawValue,
         audioOnly ? "0" : (exactHeight == true ? "exact-" : "") + String(maxHeight ?? 0),
         stripAudio && !audioOnly ? "mute" : "",
         section?.fileTag ?? ""].joined(separator: "|")
    }
}

/// A download that didn't finish — paused by the user, or cut off when the app
/// was closed. yt-dlp keeps the partial file, so running the same request again
/// continues from where it stopped.
struct UnfinishedDownload: Codable, Equatable {
    var url: String
    var destination: String
    var maxHeight: Int?
    var audioOnly: Bool
    var stripAudio: Bool
    var videoFormat: String
    var audioFormat: String
    var name: String?
    var section: ClipSection? = nil
    var exactHeight: Bool? = nil
    var playlistLimit: Bool? = nil

    private static let key = "unfinishedDownload"

    static var saved: UnfinishedDownload? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(UnfinishedDownload.self, from: data)
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// What to call it in a prompt: the file name when yt-dlp has printed one, else the site.
    var displayName: String {
        if let name, !name.isEmpty { return name }
        return URL(string: url)?.host ?? url
    }
}

/// Whose voice says "download complete".
enum ChimeVoice: String, CaseIterable, Identifiable {
    case female, male

    static let key = "chimeVoice"
    var id: String { rawValue }

    static var current: ChimeVoice {
        ChimeVoice(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .female
    }

    var title: String {
        switch self {
        case .female: return tr("Женский")
        case .male:   return tr("Мужской")
        }
    }

    /// Russian recordings in the Russian interface, English ones in the English one.
    var resourceName: String {
        let suffix = LanguageSettings.shared.language.voiceSuffix
        switch self {
        case .female: return "DownloadComplete" + suffix
        case .male:   return "DownloadCompleteMale" + suffix
        }
    }

    var soundURL: URL? { Bundle.main.url(forResource: resourceName, withExtension: "mp3") }
}
