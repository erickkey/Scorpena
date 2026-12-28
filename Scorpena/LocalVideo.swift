import Foundation
import AVFoundation

/// Only created for a file chosen in the editor. Text from a site, clipboard
/// or playlist is never interpreted as permission to open a local file.
struct LocalVideo: Codable, Hashable {
    let file: URL
    let size: Int64
    private let modified: TimeInterval
    private let fileNumber: UInt64
    // Recorded only for native previews. Converted previews have already picked
    // the default track of the original and contain just that one track.
    private(set) var selectedAudioIndex: Int?

    var original: Self {
        var source = self
        source.selectedAudioIndex = nil
        return source
    }

    init?(_ file: URL) {
        guard file.isFileURL, (file.host ?? "").isEmpty,
              let info = try? FileManager.default.attributesOfItem(atPath: file.path),
              info[.type] as? FileAttributeType == .typeRegular,
              let size = info[.size] as? NSNumber, size.int64Value > 0,
              let modified = info[.modificationDate] as? Date,
              let number = info[.systemFileNumber] as? NSNumber else { return nil }
        self.file = file
        self.size = size.int64Value
        self.modified = modified.timeIntervalSinceReferenceDate
        self.fileNumber = number.uint64Value
    }

    var isCurrent: Bool {
        guard let current = LocalVideo(file) else { return false }
        return current.size == size && current.modified == modified && current.fileNumber == fileNumber
    }

    func usingAudio(from item: AVPlayerItem?) -> LocalVideo {
        guard let item, (item.asset as? AVURLAsset)?.url == file else { return self }
        let tracks = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
        guard tracks.count > 1, let index = tracks.firstIndex(where: { $0.isEnabled }) else { return self }
        var source = self
        source.selectedAudioIndex = index
        return source
    }

    /// Gather stream details from the existing FFmpeg probe. Stream ordinals
    /// count audio streams only, matching the "0:a:N" stream specifier.
    struct Tracks {
        var audioCount = 0
        var defaultAudio: Int?
        var fps: Double?
        var transportStream = false

        init(probe: String) {
            for line in probe.split(separator: "\n") {
                let text = line.trimmingCharacters(in: .whitespaces)
                if text.hasPrefix("Input #0, mpegts,") { transportStream = true }
                guard text.hasPrefix("Stream #0:") else { continue }
                if text.contains(": Audio:") {
                    if text.contains("(default)"), defaultAudio == nil { defaultAudio = audioCount }
                    audioCount += 1
                } else if fps == nil, text.contains(": Video:"), !text.contains("(attached pic)"),
                          let end = text.range(of: " fps")?.lowerBound,
                          let value = text[..<end].split(separator: " ").last.flatMap({ Double($0) }),
                          value.isFinite, value > 0 {
                    fps = value
                }
            }
        }
    }

    func audioMap(_ tracks: Tracks?) -> String {
        let chosen = selectedAudioIndex.flatMap { index in
            index >= 0 && index < (tracks?.audioCount ?? 0) ? index : nil
        }
        return "0:a:\(chosen ?? tracks?.defaultAudio ?? 0)"
    }

    /// With MPEG-TS, an input seek can hop over the cut to the next keyframe.
    /// Decode to the mark instead. Seekable formats only need a short preroll.
    struct Cut {
        let input: [String]
        let videoFilter: String
        let audioFilter: String

        // A seek uses the decode timestamp (DTS). In recordings with B-frames
        // the next scene can have an early DTS but a much later display time
        // (PTS). Inspect one compressed packet, without decoding the movie.
        private static func firstPacket(file: URL, ffmpeg: String, seek: Double) -> (dts: Double, pts: Double)? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-v", "error", "-protocol_whitelist", "file",
                                 "-ss", String(seek), "-noaccurate_seek", "-i", file.path,
                                 "-map", "0:V:0", "-c", "copy", "-frames:v", "1", "-f", "framecrc", "-"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            let lines = output.split(separator: "\n")
            guard process.terminationStatus == 0,
                  let base = lines.first(where: { $0.hasPrefix("#tb 0:") })?.split(separator: " ").last,
                  let packet = lines.first(where: { $0.hasPrefix("0,") }) else { return nil }
            let units = base.split(separator: "/")
            let fields = packet.split(separator: ",")
            guard units.count == 2, let num = Double(units[0]), let den = Double(units[1]), den > 0,
                  fields.count >= 3, let dts = Double(fields[1].trimmingCharacters(in: .whitespaces)),
                  let pts = Double(fields[2].trimmingCharacters(in: .whitespaces)) else { return nil }
            return (dts * num / den, pts * num / den)
        }

        init(file: URL, ffmpeg: String, tracks: Tracks?, section: ClipSection, audioOnly: Bool) {
            // Avoid scientific notation in -ss, which accepts decimal seconds.
            func preroll(before time: Double) -> Double {
                time > 1.001 ? time - 1 : 0
            }
            var seek = tracks?.transportStream == true ? 0 : preroll(before: section.start)
            if !audioOnly {
                // Back up to the preceding keyframe only if the fast seek
                // skipped the visible frame. A long still can cover the whole cut.
                for _ in 0..<3 {
                    guard seek > 0, let packet = Self.firstPacket(file: file, ffmpeg: ffmpeg, seek: seek),
                          seek + packet.pts > section.start else { break }
                    seek = preroll(before: seek + min(0, packet.dts))
                }
            }
            let seekArgs = ["-ss", String(seek)] + (audioOnly ? [] : ["-noaccurate_seek"])
            input = (seek > 0 ? seekArgs : []) + ["-i", file.path, "-t", String(section.length)]

            let offset = section.start - seek
            // Sample the frame visible at the mark, then at each output tick.
            // Keep the native rational cadence, even if a long hold makes the
            // average FPS much lower. Some containers report a timebase as FPS.
            let fallback = max(25, tracks?.fps ?? 30)
            let rate = "if(between(source_fps,10,\(max(240, fallback + 0.01))),source_fps,\(fallback))"
            videoFilter = "select='lt(start_t,\(section.end - seek))'," +
                "fps='\(rate)':start_time=\(offset):round=up,setpts=PTS-STARTPTS"
            // Subtract the cut point rather than the first audio sample. A genuine
            // gap before the audio starts should stay in sync with the picture.
            // Standalone audio formats may discard an initial timestamp gap.
            // Bound the selection before inserting silence so an audio track
            // starting after the end cannot produce an entirely padded file.
            let stop = audioOnly ? ":end=\(section.end - seek)" : ""
            var audio = "atrim=start=\(offset)\(stop),asetpts=PTS-\(offset)/TB"
            if audioOnly { audio += ",aresample=first_pts=0" }
            if let fade = section.audioFadeFilter { audio += "," + fade }
            audioFilter = audio
        }
    }

    var name: String { file.lastPathComponent }
    var key: String { file.absoluteString }

    func estimatedBytes(for clip: ClipSection, duration: Double, audio: AudioFormat?) -> Int64? {
        guard duration > 0 else { return nil }
        let rate: Double
        switch audio {
        case .wav: rate = 192_000
        case .mp3: rate = 40_000
        case .m4a: rate = 24_000
        case nil: rate = Double(size) / duration
        }
        return Int64(exactly: (rate * clip.length).rounded(.up))
    }

    func outputName(clip: ClipSection, ext: String) -> String {
        var stem = file.deletingPathExtension().lastPathComponent
        while stem.utf8.count > 180 { stem.removeLast() }
        return "\(stem) (\(clip.fileTag)).\(ext)"
    }
}
