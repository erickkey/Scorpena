import Foundation
import AppKit
import AVFoundation

guard !AppSupport.isReal else { print("FAIL  run with Scripts/test.sh"); exit(1) }
func check(_ value: Bool, _ info: String) {
    print(value ? "ok  " : "FAIL", info)
    if !value { exit(1) }
}

func wait(_ block: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(12)
    while !block(), Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    return block()
}

let root = AppSupport.folder
let fm = FileManager.default
let source = root.appendingPathComponent("Видео с пробелами #1.mp4")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
check(LocalVideo(root) == nil && LocalVideo(source) == nil, "directories and missing files cannot be local sources")
check(LocalVideo(URL(string: "https://example.invalid/video.mp4")!) == nil, "a site cannot supply a local file")
guard let ffmpeg = ProcessInfo.processInfo.environment["SCORPENA_TEST_FFMPEG"] else {
    print("Set SCORPENA_TEST_FFMPEG to run the real local export checks")
    exit(0)
}

func media(_ args: [String]) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: ffmpeg)
    task.arguments = ["-nostdin", "-loglevel", "error"] + args
    try task.run()
    task.waitUntilExit()
    check(task.terminationStatus == 0, "offline fixture or decoder")
}
try media(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=sample_rate=48000",
           "-t", "8", "-c:v", "libx264", "-c:a", "aac", source.path])
let original = try Data(contentsOf: source)
let input = LocalVideo(source)!
let restored = try JSONDecoder().decode(LocalVideo.self, from: JSONEncoder().encode(input))
check(restored == input && restored.isCurrent, "queue and history can round-trip a local source")
UserDefaults.standard.register(defaults: [CookiePreflight.doneKey: true, "muteChime": true, DiagnosticReporter.enabledKey: false,
                                         "ytDlpPath": "/usr/bin/false", "ffmpegPath": ffmpeg])
LanguageSettings.shared.language = .ru
let queue = DownloadQueue.shared, owner = DownloadManager(), history = DownloadHistory.shared
owner.tracksUnfinished = false
queue.attach(owner)
let m = TrimModel()
check(!m.acceptDrop([NSItemProvider(object: "text" as NSString)]), "plain text is not a Finder file drop")
let provider = NSItemProvider(object: source as NSURL)
check(m.acceptDrop([provider]), "accept a Finder file URL")
check(wait { m.previewReady } && abs(m.total - 8) < 0.1 && m.localVideo == input, "open a local file offline")
m.player?.isMuted = true
check(m.exportTitle == "Сохранить фрагмент", "local action is save")
func mark(_ start: Double, _ end: Double) {
    m.seek(to: start)
    m.markStartHere()
    m.seek(to: end)
    m.markEndHere()
}
check(!m.canAddClip && !m.localWithoutAudio, "unmarked video cannot become an extra clip")
m.addClip()
check(!m.addingClip && m.pinned.isEmpty, "premature + does not pin the whole source")
mark(0.24, 1.48)
let first = m.section
m.addClip()
check(m.addingClip && m.selectedSections == [first], "the + placeholder is never exported")
m.undoMarks()
check(!m.addingClip && m.selectedSections == [first], "undo +")
m.addClip()
m.clickTimeline(at: 2.4)
m.seek(to: 3.2)
m.markEndHere()
let second = ClipSection(start: 2.4, end: 3.2)
check(m.selectedSections == [first, second], "timeline click begins a second selection")
m.addClip()
mark(4.2, 6.2)
let third = m.section
let selection = [first, second, third]
m.clickTimeline(at: 2.5)
check(m.activeIndex == 1 && m.section == second && m.current == second.start, "click an earlier clip to activate it")
m.togglePlay()
check(wait { m.isPlaying && m.current > 2.8 } && wait { m.isPlaying && m.current >= 2.39 && m.current < 2.65 },
      "space loops the active selection")
m.togglePlay()
mark(2.6, 3.5)
check(m.selectedSections == [first, ClipSection(start: 2.6, end: 3.5), third], "I and O affect only the active clip")
m.undoMarks()
m.undoMarks()
check(m.selectedSections == selection, "undo restores only the edits")
m.removeActiveClip()
check(m.selectedSections == [first, third] && m.section == third, "delete selects the next clip")
m.undoMarks()
check(m.activeIndex == 1 && m.selectedSections == selection, "undo deletion restores order and focus")
check(m.exportTitle == "Сохранить 3 фрагмента" && m.canExport, "three clips ready for separate export")
// A failed replacement must leave the existing player, marks, selection and undo state intact.
let originalPlayer = m.player
let plain = root.appendingPathComponent("plain.txt")
try Data("ordinary text".utf8).write(to: plain)
m.dragStart(2.5)
m.finishMarkEdit()
let edited = m.selectedSections
check(m.acceptDrop([NSItemProvider(object: plain as NSURL)]), "a Finder drop is checked before switching sources")
check(wait { m.queuedNote != nil } && m.player === originalPlayer && m.selectedSections == edited &&
      m.activeIndex == 1 && m.localVideo == input && m.previewReady, "dropping text keeps the active video and all cuts")
m.undoMarks()
check(m.selectedSections == selection, "undo still works after a rejected drop")
let broken = root.appendingPathComponent("broken.mp4")
try Data("not a movie".utf8).write(to: broken)
m.openLocal(broken)
check(!m.canExport && wait { !m.checkingLocalFile } && m.player === originalPlayer && m.selectedSections == selection,
      "an invalid movie cannot erase an edit")
m.openLocal(root.appendingPathComponent("missing.mov"))
check(m.selectedSections == selection && m.canExport, "a missing replacement keeps the current selection")
m.openLocal(broken)
m.openLocal(source)
RunLoop.main.run(until: Date().addingTimeInterval(0.12))
check(m.player === originalPlayer && m.queuedNote == nil && m.selectedSections == selection,
      "reopening the current file keeps marks and invalidates earlier work")
m.selectClip(2)
mark(first.start, first.end)
check(!m.canExport && m.matchingClips?.first == 1 && m.matchingClips?.second == 3, "detect coinciding marks with visible clip numbers")
m.selectClip(1)
check(m.activeIndex == 1 && m.section == second && m.pinned == [first, first], "identical inactive clips do not block navigation")
m.selectClip(2)
mark(third.start, third.end)
check(m.selectedSections == selection && m.canExport, "edit a duplicate to make it distinct again")
m.selectClip(1)
m.downloadClip(audioOnly: false, qualityHeight: 144, stripAudio: false, destination: root)
check(queue.pendingCount == 3, "one save queues all three clips")
m.downloadClip(audioOnly: false, qualityHeight: 144, stripAudio: false, destination: root)
check(queue.pendingCount == 3 && m.duplicateNote, "no duplicate files on a second click")
check(wait { queue.pendingCount == 0 }, "initial batch finishes")
m.downloadClip(audioOnly: false, qualityHeight: 144, stripAudio: false, destination: root)
check(queue.pendingCount == 0 && !m.duplicateNote && m.queuedNote == "Все выбранные фрагменты уже сохранены",
      "a completed batch is not enqueued again and the editor explains why")
m.addClip()
mark(6.6, 7.4)
let fourth = m.section
m.downloadClip(audioOnly: false, qualityHeight: 144, stripAudio: false, destination: root)
check(queue.pendingCount == 1 && queue.running.first?.item.section == fourth,
      "adding another clip only saves the new range")
check(wait { queue.pendingCount == 0 }, "the additional clip finishes")
func savedMP4s() throws -> [URL] {
    try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter {
        $0.pathExtension == "mp4" && $0.lastPathComponent.hasPrefix("Видео с пробелами #1 (")
    }
}
let saved = try savedMP4s()
check(saved.count == 4 && !saved.contains { $0.lastPathComponent.hasSuffix("(2).mp4") },
      "four selected cuts produce exactly four outputs after repeated saves")
let missingOutput = root.appendingPathComponent(input.outputName(clip: second, ext: "mp4"))
try fm.removeItem(at: missingOutput)
m.downloadClip(audioOnly: false, qualityHeight: 144, stripAudio: false, destination: root)
check(queue.pendingCount == 1 && queue.running.first?.item.section == second, "only the deleted output is remade")
m.shutdown()
check(wait { queue.pendingCount == 0 }, "exports finish after closing the editor")
check(history.items.count == 4, "each local export creates a separate history entry")
for clip in selection {
    let output = root.appendingPathComponent(input.outputName(clip: clip, ext: "mp4"))
    let asset = AVURLAsset(url: output)
    check(abs(asset.duration.seconds - clip.length) < 0.05, "output duration matches the marks")
    check(asset.tracks(withMediaType: .audio).count == 1 && asset.tracks(withMediaType: .video).first?.naturalSize.width == 320,
          "sound and local resolution preserved")
}
let editor = TrimModel()
check(editor.acceptDrop([provider]), "start a new asynchronous drop")
editor.clearLocal()
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
check(editor.localVideo == nil && editor.phase == .empty, "an older drop cannot replace a new selection")
editor.openFromHistory(history.items.first { $0.clipStart == second.start }!)
check(wait { editor.previewReady } && abs(editor.current - second.start) < 0.1 && editor.localVideo == input,
      "history opens the original video at the correct time")
editor.shutdown()

func save(_ format: VideoFormat, _ audio: AudioFormat? = nil, silent: Bool = false) -> URL {
    let mgr = DownloadManager()
    mgr.tracksUnfinished = false
    mgr.recordsHistory = false
    mgr.start(urlString: input.key, destination: root, maxHeight: nil, audioOnly: audio != nil, stripAudio: silent,
              videoFormat: format, audioFormat: audio ?? .mp3, section: second, localVideo: input)
    check(wait { !mgr.isRunning } && mgr.phase == .finished && mgr.lastDownloadedFile != nil, "local export " + (audio?.rawValue ?? format.rawValue))
    return mgr.lastDownloadedFile!
}
let muted = save(.mp4, silent: true)
check(AVURLAsset(url: muted).tracks(withMediaType: .audio).isEmpty, "explicitly silent output")
let quietEditor = TrimModel()
quietEditor.openLocal(muted)
check(wait { quietEditor.previewReady } && quietEditor.localWithoutAudio, "detect an absent audio track before export")
quietEditor.downloadClip(audioOnly: true, qualityHeight: 0, stripAudio: false, destination: root)
check(queue.pendingCount == 0, "a silent source cannot start audio extraction")
quietEditor.dragEnd(0.50)
quietEditor.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: false, destination: root)
check(queue.running.first?.item.stripAudio == true && wait { queue.pendingCount == 0 } &&
      queue.finished.first?.succeeded == true && queue.finished.first?.issue == nil,
      "a silent video is saved without an audio repair or a failure")
quietEditor.openLocal(source)
check(wait { !quietEditor.checkingLocalFile } && quietEditor.localVideo == input && !quietEditor.localWithoutAudio,
      "an ordinary video restores the audio choices")
quietEditor.shutdown()
for format in AudioFormat.allCases {
    let output = save(.mp4, format)
    try media(["-i", output.path, "-map", "0:a:0", "-f", "null", "-"])
}
for format in [VideoFormat.mov, .webm, .mkv] {
    let output = save(format)
    try media(["-i", output.path, "-map", "0:v:0", "-map", "0:a:0", "-f", "null", "-"])
    if format == .mkv {
        // Hold the real conversion at the point where its working directory
        // exists. A short fixture could otherwise finish before the first scan.
        let wrapper = root.appendingPathComponent("preview-ffmpeg")
        let marker = root.appendingPathComponent("converting")
        let proceed = root.appendingPathComponent("continue")
        try """
        #!/bin/sh
        if [ "$1" = "-y" ]; then
            for output do :; done
            printf '%s' "$output" > "$SCORPENA_SUPPORT_DIR/converting"
            n=0
            while [ ! -e "$SCORPENA_SUPPORT_DIR/continue" ]; do
                n=$((n + 1))
                [ "$n" -lt 500 ] || exit 1
                sleep 0.02
            done
        fi
        exec "$SCORPENA_TEST_FFMPEG" "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        UserDefaults.standard.register(defaults: ["ffmpegPath": wrapper.path])
        let local = TrimModel()
        UserDefaults.standard.register(defaults: ["ffmpegPath": ffmpeg])
        local.openLocal(output)
        check(wait { (try? String(contentsOf: marker, encoding: .utf8).hasSuffix("preview-play.mp4")) == true },
              "local MKV conversion started")
        let preview = URL(fileURLWithPath: try String(contentsOf: marker, encoding: .utf8))
        let working = preview.deletingLastPathComponent().resolvingSymlinksInPath()
        func cleanWhileOpen() throws {
            let stray = DownloadManager.partialDir.appendingPathComponent("unrelated.part")
            try Data([1]).write(to: stray)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: stray.path)
            var scan: Cleanup.Offer?
            Cleanup.scan(queue: queue, reminder: false) { scan = $0 }
            check(wait { scan != nil } && !scan!.partials.contains { $0.resolvingSymlinksInPath().path == working.path },
                  "manual cleanup excludes the active MKV preview")
            scan!.clean([.partials, .previews], queue: queue)
            check(!fm.fileExists(atPath: stray.path) && fm.fileExists(atPath: working.path),
                  "manual cleanup removes unrelated data and keeps the local preview directory")
        }
        try cleanWhileOpen()
        try Data().write(to: proceed)
        check(wait { local.previewReady }, "non-native input can be previewed")
        local.player?.isMuted = true
        local.togglePlay()
        check(wait { local.isPlaying && local.current > 0.05 }, "converted MKV plays after manual cleanup")
        try cleanWhileOpen()
        check(fm.fileExists(atPath: preview.path), "the playing copy remains on disk while the editor is open")
        local.shutdown()
        check(!fm.fileExists(atPath: working.path) && fm.fileExists(atPath: output.path),
              "closing a converted preview removes the copy and keeps the original")
    }
}
// Exercise the real encoder, not just its argument builder. Check the actual
// streams in the saved file even when FFmpeg exited successfully.
let shortCut = ClipSection(start: 0.30, end: 0.80)
let fractionalCut = ClipSection(start: 2.07, end: 3.54)
func localExport(_ video: LocalVideo, _ clip: ClipSection, muted: Bool = false,
                 audio: AudioFormat? = nil) -> DownloadManager {
    let mgr = DownloadManager()
    mgr.tracksUnfinished = false
    mgr.recordsHistory = false
    mgr.start(urlString: video.key, destination: root, maxHeight: nil, audioOnly: audio != nil, stripAudio: muted,
              videoFormat: .mp4, audioFormat: audio ?? .wav, section: clip, localVideo: video)
    check(wait { !mgr.isRunning }, "local job finished")
    return mgr
}
func verifyClip(_ mgr: DownloadManager, _ clip: ClipSection, audio: Bool, label: String) throws {
    guard let output = mgr.lastDownloadedFile, mgr.phase == .finished else {
        check(false, "\(label) not saved: \(mgr.phase)")
        return
    }
    let asset = AVURLAsset(url: output)
    check(asset.tracks(withMediaType: .video).count == 1 && asset.tracks(withMediaType: .audio).count == (audio ? 1 : 0),
          "\(label) has the requested tracks")
    let track = asset.tracks(withMediaType: .video)[0]
    check(abs(track.timeRange.start.seconds) < 0.002 && abs(track.timeRange.duration.seconds - clip.length) < 0.022,
          "\(label) picture starts at zero and lasts to the requested frame")
    try media(["-i", output.path, "-map", "0:V:0", "-abort_on", "empty_output", "-f", "null", "-"])
}

let fractional = root.appendingPathComponent("29.97.mp4")
try media(["-i", source.path, "-t", "5", "-r", "30000/1001", "-c:v", "libx264", "-c:a", "aac", fractional.path])
let fractionalJob = localExport(LocalVideo(fractional)!, fractionalCut, muted: true)
try verifyClip(fractionalJob, fractionalCut, audio: false, label: "muted fractional-rate MP4")
let nativeRate = AVURLAsset(url: fractionalJob.lastDownloadedFile!).tracks(withMediaType: .video)[0].nominalFrameRate
check(abs(Double(nativeRate) - 30_000 / 1001) < 0.001, "preserve the fractional source frame rate")
let transport = root.appendingPathComponent("long-gop.ts")
try media(["-i", fractional.path, "-c:v", "libx264", "-g", "250", "-c:a", "aac", "-f", "mpegts", transport.path])
for silent in [false, true] {
    let range = silent ? shortCut : fractionalCut
    try verifyClip(localExport(LocalVideo(transport)!, range, muted: silent), range,
                   audio: !silent, label: "MPEG-TS, mute=\(silent)")
}
let slides = root.appendingPathComponent("slides.mp4")
try media(["-i", source.path, "-r", "1", "-c:v", "libx264", "-c:a", "copy", slides.path])
try verifyClip(localExport(LocalVideo(slides)!, shortCut), shortCut, audio: true, label: "one frame per second")
for rate in [10, 12] {
    let slow = root.appendingPathComponent("slow-\(rate).mp4")
    try media(["-i", source.path, "-t", "2", "-r", String(rate), "-c:v", "libx264", "-c:a", "copy", slow.path])
    try verifyClip(localExport(LocalVideo(slow)!, shortCut), shortCut, audio: true, label: "half a second at \(rate) fps")
}

// VK can seek to the next segment when the requested start falls inside
// the first five seconds. The shifted picture can still be exactly five
// seconds long. Check every frame and the decoded sound against the marks.
let vkSource = root.appendingPathComponent("vk.mov")
try media(["-f", "lavfi", "-i", "color=black:s=64x48:r=25:d=51," +
           "drawbox=t=fill:color=red:enable='gte(t,2)*lt(t,5)+gte(t,42)*lt(t,43)'," +
           "drawbox=t=fill:color=blue:enable='gte(t,5)*lt(t,7)+gte(t,43)*lt(t,47)'",
           "-f", "lavfi", "-i", "aevalsrc='0.15*sin(2*PI*440*t)*(between(t,5,7)+between(t,43,47))':s=48000:d=51",
           "-c:v", "libx264", "-c:a", "pcm_s16le", vkSource.path])
func checkVKCut(start: Double, redFrames: Int, audioOnly: Bool) throws {
    let clip = ClipSection(start: start, end: start + 5)
    let args = clip.downloadArguments(url: "https://vkvideo.ru/video1_2", withAudio: true, audioOnly: audioOnly)
    guard let section = args.first(where: { $0.hasPrefix("*") }),
          let filters = args.first(where: { $0.hasPrefix("ffmpeg_o:") }) else {
        check(false, "VK cut missing range or filters")
        return
    }
    let times = section.dropFirst().split(separator: "-").compactMap { Double($0) }
    check(times.count == 2 && times[0] >= 0 && times[1] > times[0], "VK requests a valid interval")
    let seek = times[0] > 0 && times[0] < 5 ? 5 : times[0]
    let output = root.appendingPathComponent("vk-\(start)").appendingPathExtension(audioOnly ? "mp3" : "mp4")
    let options = filters.dropFirst("ffmpeg_o:".count).split(separator: " ").map(String.init)
    let codecs = audioOnly ? ["-vn", "-c:a", "libmp3lame"] : ["-c:v", "libx264", "-c:a", "aac"]
    try media(["-ss", String(seek), "-t", String(times[1] - times[0]), "-i", vkSource.path] +
              options + codecs + [output.path])
    if !audioOnly {
        let rgb = output.appendingPathExtension("rgb")
        try media(["-i", output.path, "-vf", "scale=1:1", "-pix_fmt", "rgb24", "-f", "rawvideo", rgb.path])
        let pixels = try Data(contentsOf: rgb)
        check(pixels.count == 125 * 3 && (0..<125).allSatisfy { i in
            pixels[i * 3 + (i < redFrames ? 0 : 2)] > 220
        }, "VK cut at \(start) matches the selected source frames")
    }
    let pcm = output.appendingPathExtension("raw")
    try media(["-i", output.path, "-ar", "8000", "-ac", "1", "-f", "u8", pcm.path])
    let samples = try Data(contentsOf: pcm)
    let firstTone = samples.firstIndex { abs(Int($0) - 128) > 3 } ?? -1
    check(abs(samples.count - 40_000) < 200 && abs(firstTone - redFrames * 8000 / 25) < 80 &&
          samples.suffix(800).contains { abs(Int($0) - 128) > 3 },
          "\(output.lastPathComponent) has sound from the first blue frame to the end")
}
try checkVKCut(start: 2, redFrames: 75, audioOnly: false)
try checkVKCut(start: 2, redFrames: 75, audioOnly: true)
try checkVKCut(start: 42, redFrames: 25, audioOnly: false)

// A recording holds the red frame from 1.10 to 3.833 s. Force a keyframe on
// the colour change: its decode timestamp can precede the cut by seconds.
let recording = root.appendingPathComponent("screen-recording.mov")
try media(["-f", "lavfi", "-i", "color=c=red:size=176x100:rate=30:duration=6," +
           "drawbox=t=fill:color=blue:enable='gte(t,3.8)',select='lte(n,33)+gte(n,115)'",
           "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=6,volume=0:enable='lt(t,3.83)'",
           "-fps_mode", "vfr", "-force_key_frames", "3.83", "-c:v", "libx264", "-c:a", "aac", recording.path])
for (start, redCount) in [(2.0, 30), (3.4, 13)] {
    let cut = ClipSection(start: start, end: start + 1)
    let job = localExport(LocalVideo(recording)!, cut)
    try verifyClip(job, cut, audio: true, label: "screen recording at \(start)")
    let rgb = root.appendingPathComponent("frames-\(start).rgb")
    try media(["-i", job.lastDownloadedFile!.path, "-vf", "scale=1:1", "-pix_fmt", "rgb24", "-f", "rawvideo", rgb.path])
    let pixels = try Data(contentsOf: rgb)
    check(pixels.count == 30 * 3 && (0..<30).allSatisfy { i in
        pixels[i * 3 + (i < redCount ? 0 : 2)] > 220
    }, "show the frame held at the mark and keep the original scene change at \(start)")
    if redCount < 30 {
        let pcm = root.appendingPathComponent("screen-recording.raw")
        try media(["-i", job.lastDownloadedFile!.path, "-ar", "8000", "-ac", "1", "-f", "u8", pcm.path])
        let samples = try Data(contentsOf: pcm)
        let tone = samples.firstIndex { abs(Int($0) - 128) > 3 } ?? -1
        check(abs(tone - redCount * 8000 / 30) < 200, "sound remains aligned with the colour change")
    }
}

// A hold needs a real earlier picture. Never pull the first scene backwards
// when the video track only starts after the selected interval.
let latePicture = root.appendingPathComponent("late-picture.mp4")
try media(["-itsoffset", "2.5", "-i", recording.path, "-i", recording.path, "-map", "0:v:0", "-map", "1:a:0",
           "-c", "copy", latePicture.path])
let beforePicture = localExport(LocalVideo(latePicture)!, shortCut)
check(beforePicture.issue != nil && beforePicture.lastDownloadedFile == nil && beforePicture.phase != .finished,
      "do not substitute a future scene for a selection before the first frame")

// Only the audio extends to the cut. FFmpeg normally writes a valid MP4
// containing just audio (or a tiny empty header if muted) and returns zero.
let shortPicture = root.appendingPathComponent("short-picture.mp4")
try media(["-f", "lavfi", "-i", "testsrc2=size=176x100:rate=25:duration=1", "-i", source.path,
           "-map", "0:v:0", "-map", "1:a:0", "-c:v", "libx264", "-c:a", "copy", shortPicture.path])
for silent in [false, true] {
    let job = localExport(LocalVideo(shortPicture)!, fractionalCut, muted: silent)
    check(job.issue != nil && job.lastDownloadedFile == nil && job.phase != .finished,
          "never present a clip with no video frames as a successful video")
}

// The first audio stream stops before the cut, the default (second) track
// continues. Both preview and export must choose the second stream.
let tracks = root.appendingPathComponent("two-soundtracks.mp4")
try media(["-i", source.path, "-f", "lavfi", "-i", "sine=frequency=890:sample_rate=48000:duration=1",
           "-map", "0:v", "-map", "1:a", "-map", "0:a", "-disposition:a:0", "0", "-disposition:a:1", "default",
           "-c:v", "copy", "-c:a", "aac", tracks.path])
let twoTracks = TrimModel()
twoTracks.openLocal(tracks)
check(wait { twoTracks.previewReady && twoTracks.player?.currentItem?.status == .readyToPlay },
      "preview a file with multiple audio streams")
let selectedAudio = twoTracks.localVideo!.usingAudio(from: twoTracks.player?.currentItem)
let restoredAudio = try JSONDecoder().decode(LocalVideo.self, from: JSONEncoder().encode(selectedAudio))
check(restoredAudio == selectedAudio && restoredAudio.isCurrent, "audio selection survives queue restoration")
check(DownloadManager.previewAudioMap(for: tracks, ffmpeg: ffmpeg) == "0:a:1?", "converted preview uses the default stream")
try verifyClip(localExport(restoredAudio, fractionalCut), fractionalCut, audio: true, label: "selected audio stream")
let wav = localExport(restoredAudio, fractionalCut, audio: .wav)
check(wav.phase == .finished && wav.lastDownloadedFile != nil, "audio-only export uses the same stream")
twoTracks.shutdown()

// A late track must start at the same instant in the exported interval.
// Decode actual samples because a container duration can include an empty edit.
let delayed = root.appendingPathComponent("late-audio.mp4")
try media(["-i", source.path, "-itsoffset", "1.5", "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=5",
           "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "aac", delayed.path])
let lateSource = LocalVideo(delayed)!
for format in AudioFormat.allCases {
    let clip = ClipSection(start: 0.5, end: 3.5)
    let saved = localExport(lateSource, clip, audio: format)
    check(saved.phase == .finished && saved.lastDownloadedFile != nil, "save delayed audio as \(format.rawValue)")
    let pcm = root.appendingPathComponent("samples-\(format.rawValue).raw")
    try media(["-i", saved.lastDownloadedFile!.path, "-ar", "8000", "-ac", "1", "-f", "u8", pcm.path])
    let samples = try Data(contentsOf: pcm)
    let firstTone = samples.firstIndex { abs(Int($0) - 128) > 3 } ?? -1
    check(abs(samples.count - 24_000) < 200 && abs(firstTone - 8_000) < 80,
          "\(format.rawValue) keeps the one-second pause and the entire three-second selection")
    let early = localExport(lateSource, ClipSection(start: 0, end: 1), audio: format)
    check(early.issue != nil && early.lastDownloadedFile == nil && early.phase != .finished,
          "no empty \(format.rawValue) when the selected interval precedes the audio track")
}

let cancelled = DownloadManager()
cancelled.tracksUnfinished = false
cancelled.start(urlString: input.key, destination: root, maxHeight: nil, section: third, localVideo: input)
cancelled.cancel()
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check(cancelled.phase == .cancelled && cancelled.lastDownloadedFile == nil, "cancel during the local probe never starts the encoder")
check(input.isCurrent && (try? Data(contentsOf: source)) == original, "source byte-for-byte unchanged")
try Data("replacement".utf8).write(to: source, options: .atomic)
let invalid = DownloadManager()
invalid.tracksUnfinished = false
invalid.start(urlString: input.key, destination: root, maxHeight: nil, section: third, localVideo: input)
check(!input.isCurrent && !invalid.isRunning && invalid.lastDownloadedFile == nil && invalid.issue != nil,
      "a file replaced after preview cannot be exported with old marks")
print("ALL OK")
