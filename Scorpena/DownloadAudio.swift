import Foundation

/// Only public format descriptors. Never put stream URLs or request headers in the log.
struct DownloadAudio {
    static let marker = "SCORPENA_AUDIO|"
    static let template = "before_dl:" + marker
        + "%(format_id)s|%(acodec)s|%(language)s|%(formats.:.{format_id,acodec,vcodec,protocol,language,has_drm})j"

    // VK's fragmented HLS audio can produce zero samples when seeking. Prefer
    // a seekable audio file for cuts, without changing how the video is selected.
    static func preferredTracks(url: String, clip: Bool) -> [String] {
        guard clip, let host = URL(string: url)?.host?.lowercased(), DownloadLink.isVK(host: host)
        else { return ["ba"] }
        return ["ba[ext=m4a][protocol=https]", "ba[protocol=https]", "ba"]
    }

    var expectsAudio = false
    var alternate: String?

    init() {}

    init(line: String) {
        let fields = line.dropFirst(Self.marker.count).split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4 else { return }
        let used = Set(fields[0].split(separator: "+").map(String.init))
        let language = String(fields[2])
        expectsAudio = used.count > 1 || !["none", "NA", ""].contains(String(fields[1]))
        guard let formats = try? JSONSerialization.jsonObject(with: Data(fields[3].utf8)) as? [[String: Any]] else { return }
        // Formats are ordered worst to best. Prefer a separate track to a combined
        // stream. Only use IDs from this response, never the one that just failed.
        var best = -1
        for format in formats {
            guard format["has_drm"] as? Bool != true,
                  let codec = format["acodec"] as? String, !["", "none", "NA"].contains(codec) else { continue }
            expectsAudio = true
            guard let id = format["format_id"] as? String, !used.contains(id),
                  id.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil else { continue }
            let lang = format["language"] as? String
            if language != "NA", let lang, lang != language { continue }
            let separate = format["vcodec"] as? String == "none"
            let direct = ["https", "http"].contains(format["protocol"] as? String ?? "")
            let score = (separate ? 4 : 0) + (direct ? 2 : 0) + (lang == language ? 1 : 0)
            if score >= best {
                best = score
                alternate = (separate ? "ba" : "b") + "[format_id=\(id)]"
            }
        }
    }

    enum Check: String, Codable {
        case present, missing, truncated, unverified
    }

    /// Require one decoded picture, excluding cover art. Unlike cuts, whole
    /// downloads can have arbitrary frame rates and starting timestamps.
    static func containsPicture(_ file: URL, ffmpeg: String) -> Bool {
        sample(file, ffmpeg: ffmpeg, seek: [], picture: true) == .present
    }

    static func check(_ file: URL, ffmpeg: String, clipLength: Double?, audioOnly: Bool,
                      scanStarted: (Process) -> Void = { _ in }) -> Check {
        if audioOnly, (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 { return .missing }
        let seek: [String]
        if let length = clipLength, length.isFinite, length > 0 {
            // Allow for frame boundaries, encoder padding and short clips.
            let tolerance = min(0.25, max(0.06, length * 0.1))
            seek = length > tolerance ? ["-ss", String(length - tolerance)] : []
        } else {
            // For a whole video the container provides the reference length.
            // A whole audio-only file has no independent end to compare with.
            seek = audioOnly ? [] : ["-sseof", "-0.25"]
        }
        let tail = sample(file, ffmpeg: ffmpeg, seek: seek)
        if tail == .missing, !seek.isEmpty {
            // Distinguish an early end from a completely absent or empty track.
            let first = sample(file, ffmpeg: ffmpeg, seek: [])
            return first == .present ? .truncated : first
        }
        guard tail == .present else { return tail }
        // PCM WAV and MP3 contain consecutive samples without a container clock.
        if audioOnly && ["wav", "mp3"].contains(file.pathExtension.lowercased()) { return .present }

        // Compare each audio frame's timestamp to the end of the last decoded
        // samples (register 0, initially zero). Container packet durations can
        // cover missing samples. Encoded silence, however, has no timestamp gap.
        // Output only the first frame after a gap, never a per-frame log.
        let tolerance = min(0.12, (clipLength ?? 1) / 2)
        let gap = "aselect='st(1,gt(t-ld(0),\(tolerance)));st(0,t+samples_n/sample_rate);ld(1)'"
        switch sample(file, ffmpeg: ffmpeg, seek: [], filter: gap, started: scanStarted) {
        case .present: return .truncated
        case .missing: return .present
        default: return .unverified
        }
    }

    private static func sample(_ file: URL, ffmpeg: String, seek: [String], picture: Bool = false,
                               filter: String? = nil, started: (Process) -> Void = { _ in }) -> Check {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        let stream = picture ? ["-map", "0:V:0", "-frames:v", "1"] : ["-map", "0:a:0", "-frames:a", "1"]
        let filters = filter.map { ["-af", $0] } ?? []
        // Avoid allocating a decoder frame per CPU core for a single 4K picture.
        let decoder = picture ? ["-threads", "1"] : []
        let input = ["-nostdin", "-v", "error", "-xerror", "-protocol_whitelist", "file"] + seek + decoder
        process.arguments = input + ["-i", file.path] + stream + filters + ["-abort_on", "empty_output", "-f", "null", "-"]
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do { try process.run() } catch { return .unverified }
        started(process)
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationReason == .exit else { return .unverified }
        if process.terminationStatus == 0 { return .present }
        // A failed launch, I/O error or unavailable decoder proves nothing
        // about the track. Only accept FFmpeg's explicit negative results.
        let lines = message.split(whereSeparator: \.isNewline)
        if let first = lines.first, first.hasPrefix("Stream map "), first.contains("matches no streams") {
            return .missing
        }
        let empty = !lines.isEmpty && lines.allSatisfy {
            $0 == "Empty output" || $0.contains("Output file is empty, nothing was encoded")
        }
        if empty { return .missing }
        return .unverified
    }
}
