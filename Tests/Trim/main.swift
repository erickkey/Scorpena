import Foundation
import AVFoundation

// The tests never touch the real queue, history and caches: Scripts/test.sh gives each its own folder.
if AppSupport.isReal { print("FAIL  run the tests with Scripts/test.sh (they need their own data folder)"); exit(1) }
// The texts are checked in Russian whatever the language of the computer that runs the tests.
LanguageSettings.shared.language = .ru
var fails = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "ok   " : "FAIL ", what); if !ok { fails += 1 } }
check(TrimWindowLayout.contentSize(available: CGSize(width: 1280, height: 900)) == CGSize(width: 660, height: 724),
      "the clip editor keeps its original size when there is room")
for height in [724.0, 696, 648, 580, 532.5] {
    let size = TrimWindowLayout.contentSize(available: CGSize(width: 1280, height: height))
    check(size.width == 660 && size.height == floor(height), "the editor fits below the title bar at \(height) pt")
}
check(TrimWindowLayout.contentSize(available: CGSize(width: 580, height: 480)) == CGSize(width: 580, height: 480),
      "the window stays inside a display smaller than the scrollable editor")
// A cache hit never invokes the downloader, even in a test executable without bundled tools.
UserDefaults.standard.register(defaults: ["ytDlpPath": "/usr/bin/true"])
let mainManager = DownloadManager()
let mainLink = "https://example.invalid/watch/main"
ProbeCache.store(mainLink, title: "Main", heights: [720], sizes: [720: 944_000], duration: 19)
mainManager.probeQuality(urlString: mainLink)
let model = TrimModel()
check(mainManager.probedDuration == 19 && model.total == 0 && model.manager.availableHeights.isEmpty,
      "the empty clip window has its own duration and quality")
model.manager.probeQuality(urlString: mainLink)
model.linkChanged()
check(model.manager.approxSizeByHeight.isEmpty && model.manager.approxAudioBytes == nil && model.total == 0
      && mainManager.approxSizeByHeight[720] == 944_000, "clearing the clip clears just its own probe")
check(!model.sectionIsValid, "no link: nothing can be cut")
LinkField.clip.text = "https://www.youtube.com/watch?v=jNQXAC9IVRw"
check(!model.sectionIsValid && model.markHint == nil, "no premature error while loading")
model.startText = "1"; model.startTextEdited()
model.startText = "1:07"; model.startTextEdited(); model.commitStartText()
model.endText = "3:00"; model.endTextEdited(); model.commitEndText()
model.undoMarks()
check(model.start == 67 && model.end == 0, "typed fields can be undone separately before a preview loads")
model.undoMarks()
check(model.startText == "0:00" && model.endText == "0:00", "typing a time makes one undo step per field")
model.startText = "1:07"; model.startTextEdited()
model.endText = "3:00"; model.endTextEdited()
check(model.sectionIsValid, "times typed at once, no preview: valid")
check(Int(model.section.start) == 67 && Int(model.section.end) == 180, "section is 1:07–3:00 (\(model.section.start)–\(model.section.end))")
model.endText = "abc"; model.endTextEdited(); model.commitEndText()
check(!model.sectionIsValid && model.endText == "abc", "an invalid edit cannot submit the last valid clip")
model.endText = "3:00"; model.endTextEdited()
check(!model.previewReady, "the preview is not ready, and the clip can still be downloaded")
model.endText = "1:00"; model.endTextEdited()
check(!model.sectionIsValid && model.markProblem == .inverted && model.markHint != nil, "explain a reversed interval")
model.endText = "1:07.1"; model.endTextEdited()
check(!model.sectionIsValid && model.markProblem == .tooShort && model.markHint != nil, "explain a gap under half a second")
model.startText = "1,01"; model.startTextEdited()
model.endText = "1,51"; model.endTextEdited()
check(model.canExport && model.section.ytDlpValue == "*1.01-1.51", "exactly 500 ms is valid before the preview opens")
for end in ["1.21", "1,50"] {
    model.endText = end; model.endTextEdited()
    check(!model.canExport && model.markProblem == .tooShort && model.markHint?.hasSuffix("0:01.51") == true,
          "the end hint accounts for half a second at \(end)")
}
model.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: false, destination: AppSupport.folder)
check(DownloadQueue.shared.pendingCount == 0, "an invalid typed interval cannot reach the queue")
model.endText = "garbage"; model.endTextEdited()
check(!model.sectionIsValid, "unreadable end keeps the old (invalid) value")
LinkField.clip.text = "не ссылка"
model.endText = "3:00"; model.endTextEdited()
check(!model.sectionIsValid, "not a link: not valid")
LinkField.clip.text = mainLink
model.startText = "4.50"; model.startTextEdited()
model.endText = "30"; model.endTextEdited(); model.commitEndText()
check(model.end == 30 && model.total == 0, "keep a typed end while the duration is unknown")
model.manager.probeQuality(urlString: mainLink)
check(model.start == 4.5 && model.end == 19 && model.endText == "0:19" && model.canExport && !model.previewReady,
      "limit typed end when metadata arrives before the player")
model.startText = "18.51"; model.startTextEdited()
check(!model.canExport && model.markProblem == .tooShort && model.markHint?.hasSuffix("0:18.50") == true,
      "when less than half a second remains the hint moves the start, not the end beyond the video")
model.startText = "18.50"; model.startTextEdited()
check(model.canExport && model.section.length == 0.5, "a clip ending on the last instant is allowed")
LinkField.clip.text = "не ссылка"
model.nudge(by: 1)   // must not crash without a player
check(true, "arrow keys without a preview do nothing")

let progressive: [String: Any] = ["protocol": "https", "ext": "mp4", "vcodec": "avc1.42001e",
                                  "acodec": "mp4a.40.2", "height": 360, "url": "https://example.invalid/preview.mp4"]
func selected(_ variants: [[String: Any]]) -> ProgressivePreview? {
    ProgressivePreview.select(from: ["formats": variants], title: "Test")
}
let dash = progressive.merging(["protocol": "http_dash_segments"]) { _, new in new }
let privateStream = progressive.merging(["http_headers": ["Cookie": "example=1"]]) { _, new in new }
let high = progressive.merging(["height": 1080]) { _, new in new }
check(selected([dash, privateStream, high]) == nil, "unsupported and private streams keep the local preview")
check(selected([dash, high, progressive])?.url.absoluteString == "https://example.invalid/preview.mp4",
      "public MP4 with audio is eligible for progressive preview")
check(ProgressivePreview.select(from: ["is_live": true, "formats": [progressive]], title: "Live") == nil,
      "live videos are not selected for progressive preview")

func timeRange(_ start: Double, _ end: Double) -> CMTimeRange {
    CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                end: CMTime(seconds: end, preferredTimescale: 600))
}
let loaded = [timeRange(50, 70), timeRange(3, 9), timeRange(-2, 5), timeRange(9, 10), .invalid, timeRange(80, 90)]
check(TrimModel.bufferedRanges(from: loaded, duration: 60) == [0..<10, 50..<60],
      "the buffer bar merges overlaps, clamps to the video, and leaves gaps after seeking")
check(TrimModel.bufferedRanges(from: [timeRange(2, 6)], duration: .nan).isEmpty,
      "the buffer bar stays empty until the duration is known")
let firstHalf = TrimModel.bufferedRanges(from: [timeRange(0, 30)], duration: 60)
check(TrimModel.bufferedRanges(from: [timeRange(18, 30)], duration: 60, keeping: firstHalf) == firstHalf,
      "seeking within the loaded half does not erase the beginning")
check(TrimModel.bufferedRanges(from: [], duration: 60, keeping: firstHalf) == firstHalf,
      "a temporary empty player report does not erase the buffer bar")
let afterJump = TrimModel.bufferedRanges(from: [timeRange(43, 51)], duration: 60, keeping: firstHalf)
check(afterJump == [0..<30, 43..<51], "a jump outside the loaded half leaves the intervening gap")
check(TrimModel.bufferedRanges(from: [timeRange(29, 44)], duration: 60, keeping: afterJump) == [0..<51],
      "the gap disappears once the player reports it loaded")

// Hold the media request open across the handoff. The bundled sound supplies a small playable
// asset, so these checks need neither a network connection nor an installed downloader.
model.shutdown()
let root = AppSupport.folder
let downloader = root.appendingPathComponent("preview-tool")
let media = URL(fileURLWithPath: "Scorpena/DownloadComplete.mp3")
try FileManager.default.copyItem(at: media, to: root.appendingPathComponent("sample.mp3"))
try """
#!/bin/sh
case " $* " in
    *" --no-simulate "*) ;;
    *) exit 0 ;;
esac
for arg in "$@"; do case "$arg" in home:*) dir=${arg#home:} ;; esac; done
echo start >> "$SCORPENA_SUPPORT_DIR/requests"
while [ ! -f "$SCORPENA_SUPPORT_DIR/continue" ]; do sleep 0.1; done
cp "$SCORPENA_SUPPORT_DIR/sample.mp3" "$dir/preview.mp3"
""".write(to: downloader, atomically: true, encoding: .utf8)
try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: downloader.path)
UserDefaults.standard.register(defaults: ["ytDlpPath": downloader.path, "ffmpegPath": "/usr/bin/true"])
func waitForPreview(_ ready: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(8)
    while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
    return ready()
}
let requests = root.appendingPathComponent("requests")
let previewLink = "https://example.invalid/preview-handoff"
var fromHistory = HistoryItem(url: previewLink, audioOnly: false, date: Date(),
                              filePath: root.appendingPathComponent("gone.mp4").path,
                              settingsKey: "vmp4|720||0.00,35-0.01,15")
let editor = TrimModel()
TrimModel.prefetch(previewLink, using: editor.manager)
check(waitForPreview { FileManager.default.fileExists(atPath: requests.path) }, "preview starts before opening the clip")
LinkField.clip.text = previewLink
editor.linkChanged()
TrimModel.cancelPrefetch()
editor.load()
let activeDirectories = TrimModel.protectedPreviewDirectories
editor.shutdown()
check(!activeDirectories.isEmpty && TrimModel.protectedPreviewDirectories == activeDirectories,
      "closing the clip window keeps the copy alive and protected from cleanup")
let secondEditor = TrimModel()
TrimModel.prefetch(previewLink, using: secondEditor.manager)
secondEditor.openFromHistory(fromHistory)
check(TrimModel.protectedPreviewDirectories == activeDirectories, "reopening the same clip adopts its running copy")
secondEditor.shutdown()
TrimModel.cancelPrefetch()
try Data().write(to: root.appendingPathComponent("continue"))
check(waitForPreview { PreviewCache.lookup(previewLink, markUsed: false) != nil },
      "the copy finishes even with the clip window closed and main field cleared")
let reopened = TrimModel()
LinkField.clip.text = ""
reopened.openFromHistory(fromHistory)
reopened.linkChanged()  // opening the window also calls this
check(reopened.previewReady, "the finished preview opens immediately")
check(reopened.link == previewLink && reopened.start == 0 && reopened.end == reopened.duration &&
      reopened.duration > 1.15 && !reopened.isPlaying, "history opens the full original even after the export is deleted")
func pausedAt(_ time: Double) -> Bool {
    guard let player = reopened.player else { return false }
    return abs(player.currentTime().seconds - time) < 0.02 && abs(reopened.current - time) < 0.02 && !reopened.isPlaying
}
check(waitForPreview { pausedAt(0.35) }, "the player and timeline seek to the previous clip's start")
let cachedPlayer = reopened.player
reopened.dragStart(0.12)
reopened.dragEnd(0.60)
check(reopened.section == ClipSection(start: 0.12, end: 0.62) && reopened.canExport,
      "the end handle stops half a second from the start")
fromHistory.clipStart = 0.81
reopened.openFromHistory(fromHistory)
check(reopened.player === cachedPlayer && reopened.start == 0 && reopened.end == reopened.duration &&
      waitForPreview { pausedAt(0.81) }, "another clip uses the same player with a different position and no old marks")
reopened.undoMarks()
check(reopened.start == 0 && reopened.end == reopened.duration, "another history item clears undo even for the same URL")
reopened.openFromHistory(HistoryItem(url: previewLink, audioOnly: false, date: Date()))
check(waitForPreview { pausedAt(0) }, "a whole video opens at the beginning")
reopened.openFromHistory(HistoryItem(url: mainLink, audioOnly: false, date: Date(), playlistCount: 2))
check(reopened.link == previewLink && reopened.player === cachedPlayer, "a playlist cannot replace the current editor")
check(try String(contentsOf: requests) == "start\n", "both openings used one media download")
// Use the system player with the cached local fixture, without playing any sound.
reopened.player?.isMuted = true
let fullDuration = reopened.duration
reopened.endText = "99:00"; reopened.endTextEdited(); reopened.commitEndText()
check(reopened.canExport && reopened.markHint == nil && reopened.end == fullDuration &&
      reopened.endText == ClipSection.mark(fullDuration), "a typed end beyond the video snaps to its last instant")
reopened.undoMarks()
check(reopened.markHint == nil && reopened.canExport, "valid marks clear the hint")
reopened.dragStart(0.10)
reopened.dragStart(0.23)
reopened.dragStart(0.354)
reopened.finishMarkEdit()
reopened.dragStart(0.40)
reopened.finishMarkEdit()
reopened.dragEnd(1.05)
reopened.dragEnd(0.95)
reopened.finishMarkEdit()
reopened.seek(to: 1.10)
reopened.markStartHere()
check(reopened.end == fullDuration, "a new start past the end moves both marks")
reopened.undoMarks()
check(reopened.start == 0.40 && reopened.end == 0.95 && reopened.endText == "0:00.95",
      "one undo restores both marks after setting the start")
reopened.seek(to: 0.25)
reopened.markEndHere()
reopened.undoMarks()
check(reopened.start == 0.40 && reopened.end == 0.95, "setting the end before the start is also one action")
reopened.dragStart(0.12)
reopened.dragStart(0.40)
reopened.finishMarkEdit()
reopened.seek(to: 0.51)
reopened.undoMarks()
check(reopened.start == 0.40 && reopened.end == fullDuration && reopened.current == 0.51,
      "seeking and dragging back to the same point add no steps, one undo reverts the entire end drag")
reopened.undoMarks()
check(reopened.start == 0.354 && reopened.startText == "0:00.35", "successive drags on one handle preserve full precision")
reopened.undoMarks()
check(reopened.start == 0 && reopened.end == fullDuration, "one undo reverts all updates within the first drag")
reopened.undoMarks()
check(reopened.start == 0 && reopened.end == fullDuration, "an empty undo stack does nothing")
reopened.dragStart(0.35)
reopened.dragEnd(1.15)
reopened.finishMarkEdit()
reopened.endText = "120"; reopened.endTextEdited()
check(reopened.start == 0.35 && reopened.end == fullDuration && reopened.canExport,
      "excess end input keeps the chosen start and can be exported immediately")
reopened.undoMarks()
check(reopened.end == 1.15 && reopened.start == 0.35, "undo restores the earlier end after automatic clamping")
reopened.clickTimeline(at: 0.9)
check(abs(reopened.current - 0.9) < 0.001 && !reopened.isPlaying, "clicking inside seeks without changing the marks")
reopened.toggleClipPlayback()
check(abs(reopened.current - 0.35) < 0.001, "a new loop starts at the selected mark")
check(waitForPreview { reopened.isPlaying && reopened.current > 0.55 && reopened.current < 1.1 }, "clip is playing")
reopened.toggleClipPlayback()
check(waitForPreview { !reopened.isPlaying }, "pause the loop")
let paused = reopened.current
reopened.toggleClipPlayback()
check(abs(reopened.current - paused) < 0.05, "continuing from pause preserves the position")
for _ in 1...2 {
    check(waitForPreview { reopened.current > 0.95 }, "reaches the end of the marked section")
    check(waitForPreview { reopened.current >= 0.34 && reopened.current < 0.52 && reopened.isPlaying },
          "the system player returns to the start without stopping")
}
reopened.clickTimeline(at: 0.1)
check(reopened.current == 0.35 && reopened.start == 0.35 && reopened.end == 1.15, "left click replays without moving either mark")
reopened.togglePlay()
check(waitForPreview { !reopened.isPlaying }, "the main playback control pauses the loop")
reopened.clickTimeline(at: reopened.start)
check(waitForPreview { reopened.isPlaying }, "clicking the start handle plays from pause")
reopened.dragStart(0.15)
check(reopened.start == 0.15 && reopened.current == 0.15, "only a drag moves the start handle")
reopened.dragEnd(1.40)
reopened.dragStart(1.10)
check(reopened.startText == "0:00.90" && reopened.endText == "0:01.40", "the start handle stops at the 500 ms limit")
reopened.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: false, destination: root)
func submittedClips() -> [QueuedDownload] { DownloadQueue.shared.running.map(\.item) + DownloadQueue.shared.items }
check(submittedClips().first?.section == ClipSection(start: 0.90, end: 1.40), "the queue receives a 500 ms clip")
reopened.addClip()
reopened.clickTimeline(at: 0.1)
reopened.seek(to: 0.6)
reopened.markEndHere()
reopened.addClip()
reopened.seek(to: 0.5)
reopened.markStartHere()
reopened.seek(to: 1.05)
reopened.markEndHere()
check(reopened.exportTitle == "Скачать 3 фрагмента", "online action counts all selected clips")
check(reopened.selectedSections == [ClipSection(start: 0.90, end: 1.40), ClipSection(start: 0.1, end: 0.6),
                                    ClipSection(start: 0.5, end: 1.05)], "hotkeys and pinned sections preserve half-second selections")
reopened.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: false, destination: root)
check(submittedClips().compactMap(\.section) == reopened.selectedSections && submittedClips().count == 3,
      "new clips from one link are queued in order without duplicating an active clip")
check(Set(submittedClips().map(\.subtitle)).count == 3, "the queue distinguishes clips by their time ranges")
let secondFolder = root.appendingPathComponent("Other")
reopened.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: false, destination: secondFolder)
check(submittedClips().filter { $0.destination == secondFolder }.count == 3,
      "an in-flight batch does not swallow the same three clips in another folder")
reopened.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: true, destination: root)
check(submittedClips().filter(\.stripAudio).count == 3, "a muted copy of each active selection is a distinct export")
let newCount = submittedClips().count
reopened.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: true, destination: root)
check(reopened.duplicateNote && submittedClips().count == newCount, "identical batches still run only once")
LinkField.clip.text = "https://example.invalid/Preview-handoff"
reopened.undoMarks()
check(reopened.start == 0 && reopened.end == 0, "undo cannot bring marks or a pending edit across links")
check(!reopened.sectionIsValid && reopened.player == nil && reopened.title == nil && reopened.total == 0 &&
      reopened.start == 0 && reopened.end == 0, "a new video immediately invalidates player, metadata and marks")
reopened.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: false, destination: root)
check(submittedClips().count == newCount && reopened.pinned.isEmpty, "no marks can be submitted for the new URL")
reopened.startText = "3.41"; reopened.startTextEdited()
reopened.endText = "4.62"; reopened.endTextEdited()
reopened.downloadClip(audioOnly: false, qualityHeight: 0, stripAudio: false, destination: root)
check(submittedClips().contains { $0.section?.ytDlpValue == "*3.41-4.62" && $0.url == LinkField.clip.text },
      "manually entered marks belong to the new video")
reopened.shutdown()
reopened.undoMarks()
check(reopened.start == 0 && reopened.end == 0, "closing the editor discards all undo steps")
if let tool = ProcessInfo.processInfo.environment["SCORPENA_TEST_FFMPEG"] {
    let file = root.appendingPathComponent("history.mp4")
    let ff = Process()
    ff.executableURL = URL(fileURLWithPath: tool)
    ff.arguments = ["-v", "error", "-f", "lavfi", "-i", "color=red:s=64x64:d=4", "-c:v", "libx264", file.path]
    try ff.run()
    ff.waitUntilExit()
    guard ff.terminationStatus == 0, let video = LocalVideo(file) else { fatalError("fixture") }
    let local = TrimModel()
    // The chosen track is persisted inside LocalVideo, not in the window preferences.
    func audioChoice(_ index: Int, mute: Bool = false) throws -> QueuedDownload {
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(video)) as! [String: Any]
        object["selectedAudioIndex"] = index
        let variant = try JSONDecoder().decode(LocalVideo.self, from: JSONSerialization.data(withJSONObject: object))
        return QueuedDownload(url: video.key, destination: root, maxHeight: nil, audioOnly: false,
                              stripAudio: mute, videoFormat: .mp4, audioFormat: .mp3,
                              section: ClipSection(start: 0, end: 1), localVideo: variant)
    }
    let first = try audioChoice(0), second = try audioChoice(1)
    let muted = try audioChoice(0, mute: true), otherMuted = try audioChoice(1, mute: true)
    check(first.settingsKey != second.settingsKey && muted.settingsKey == otherMuted.settingsKey,
          "history distinguishes selected audio tracks only when exporting sound")
    let queue = DownloadQueue.shared
    check(queue.submit([first, second, muted, otherMuted]) == 3 && queue.submit([first, second, muted]) == 0,
          "two tracks and one muted video are three different jobs")
    func online(_ height: Int, _ format: VideoFormat, _ exact: Bool) -> QueuedDownload {
        QueuedDownload(url: previewLink, destination: root, maxHeight: height, audioOnly: false, stripAudio: false,
                       videoFormat: format, audioFormat: .mp3, section: ClipSection(start: 0, end: 1), exactHeight: exact)
    }
    let variants = [online(720, .mp4, true), online(720, .mp4, false), online(1080, .mp4, true), online(720, .mov, true)]
    check(queue.submit(variants) == 4 && queue.submit(variants) == 0,
          "clip format, resolution and exact selection survive a second submission")
    var entry = HistoryItem(url: video.key, audioOnly: false, date: Date(), localVideo: video, clipStart: 0.5)
    local.openFromHistory(entry)
    check(waitForPreview { local.previewReady }, "history opens the local source")
    let player = local.player
    local.dragEnd(1.5)
    local.addClip()
    local.clickTimeline(at: 2)
    check(!local.pinned.isEmpty, "multiple local cuts before the second history action")
    entry.clipStart = 2.25
    local.openFromHistory(entry)
    check(local.player === player && local.start == 0 && local.end == local.duration &&
          local.pinned.isEmpty && !local.addingClip && abs(local.current - 2.25) < 0.02,
          "reopening the same local source from history clears all cuts and seeks without reloading")
    local.undoMarks()
    check(local.pinned.isEmpty && local.start == 0 && local.end == local.duration,
          "undo cannot resurrect marks from another local history entry")
    local.shutdown()
}
print(fails == 0 ? "ALL OK" : "FAILURES: \(fails)")
exit(fails == 0 ? 0 : 1)
