import Foundation
import AVFoundation

// The tests never touch the real queue, history and caches: Scripts/test.sh gives each its own folder.
if AppSupport.isReal { print("FAIL  run the tests with Scripts/test.sh (they need their own data folder)"); exit(1) }
// The texts are checked in Russian whatever the language of the computer that runs the tests.
LanguageSettings.shared.language = .ru
var fails = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "ok   " : "FAIL ", what); if !ok { fails += 1 } }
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
check(!model.sectionIsValid, "link but no times yet: not valid")
model.startText = "1:07"; model.startTextEdited()
model.endText = "3:00"; model.endTextEdited()
check(model.sectionIsValid, "times typed at once, no preview: valid")
check(Int(model.section.start) == 67 && Int(model.section.end) == 180, "section is 1:07–3:00 (\(model.section.start)–\(model.section.end))")
model.endText = "abc"; model.endTextEdited(); model.commitEndText()
check(!model.sectionIsValid && model.endText == "abc", "an invalid edit cannot submit the last valid clip")
model.endText = "3:00"; model.endTextEdited()
check(!model.previewReady, "the preview is not ready, and the clip can still be downloaded")
model.endText = "1:00"; model.endTextEdited()
check(!model.sectionIsValid, "end before start: not valid")
model.endText = "1:07.1"; model.endTextEdited()
check(!model.sectionIsValid, "a gap under 0.2 s: not valid")
model.endText = "garbage"; model.endTextEdited()
check(!model.sectionIsValid, "unreadable end keeps the old (invalid) value")
LinkField.clip.text = "не ссылка"
model.endText = "3:00"; model.endTextEdited()
check(!model.sectionIsValid, "not a link: not valid")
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
let editor = TrimModel()
TrimModel.prefetch(previewLink, using: editor.manager)
check(waitForPreview { FileManager.default.fileExists(atPath: requests.path) }, "preview starts before opening the clip")
LinkField.clip.text = previewLink
editor.linkChanged()
TrimModel.cancelPrefetch()
editor.load()
try Data().write(to: root.appendingPathComponent("continue"))
check(waitForPreview { editor.previewReady }, "the editor finishes the already running preview")
editor.shutdown()
let reopened = TrimModel()
reopened.linkChanged()
check(reopened.previewReady, "the finished preview opens immediately")
check(try String(contentsOf: requests) == "start\n", "both openings used one media download")
reopened.shutdown()
print(fails == 0 ? "ALL OK" : "FAILURES: \(fails)")
exit(fails == 0 ? 0 : 1)
