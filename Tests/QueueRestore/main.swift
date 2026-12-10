import Foundation

guard !AppSupport.isReal else {
    print("FAIL  run with Scripts/test.sh to keep the real queue untouched")
    exit(1)
}
UserDefaults.standard.register(defaults: [CookiePreflight.doneKey: true, "muteChime": true,
                                         DiagnosticReporter.enabledKey: false, "ytDlpPath": "/usr/bin/false", "ffmpegPath": "/usr/bin/true"])

func waitFor(_ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    return condition()
}

func check(_ condition: Bool, _ message: String) {
    print(condition ? "ok  " : "FAIL", message)
    if !condition { exit(1) }
}

let fm = FileManager.default
let folder = AppSupport.folder.appendingPathComponent("Custom location/Playlist", isDirectory: true)
let temp = DownloadManager.partialDir.appendingPathComponent("temp", isDirectory: true)
let part = temp.appendingPathComponent("interrupted.mp4.part")
let store = AppSupport.folder.appendingPathComponent("queue.json")
let playlistURL = "https://example.invalid/playlist"
let oldDate = Date().addingTimeInterval(-15 * 24 * 3600)
let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
try fm.createDirectory(at: folder, withIntermediateDirectories: true)
try fm.createDirectory(at: temp, withIntermediateDirectories: true)
try Data("partial".utf8).write(to: part)
for url in [part, temp] {
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
}

// A queue saved by the old version. Only the destination carries the playlist folder.
let saved: [[String: Any]] = [[
    "url": "https://example.invalid/video", "destination": folder.path,
    "audioOnly": false, "stripAudio": false, "videoFormat": "mp4", "audioFormat": "mp3",
    "playlistID": UUID().uuidString, "playlistURL": playlistURL, "playlistTitle": "Playlist",
    "knownTitle": "Video", "thumbnail": "https://example.invalid/cover.jpg",
    "playlistDone": 1, "paused": true,
]]
try JSONSerialization.data(withJSONObject: saved).write(to: store)

let queue = DownloadQueue()
let manager = DownloadManager()
manager.tracksUnfinished = false
queue.attach(manager)
check(!queue.hasRunningDownloads, "a saved pause permits updating during startup")
check(!queue.canRemovePartials, "restoring downloads blocks partial cleanup immediately")
check(queue.isActive(url: "https://example.invalid/video", audioOnly: false), "a restoring item is already in the queue")
check(Cleanup.stagePartials([part], queue: queue, olderThan: cutoff) == nil, "cleanup moves nothing while restoring")
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
check(fm.fileExists(atPath: store.path), "the queue on disk survives the startup delay")
check(waitFor { manager.isPaused }, "the old queue restores its paused download")
check(!queue.hasRunningDownloads, "a restored pause permits updating")
try queue.persistQueue()
let snapshot = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as? [[String: Any]]
check(snapshot?.first?["paused"] as? Bool == true, "the updater persists the pause before quitting")
check(!queue.canRemovePartials && fm.fileExists(atPath: part.path), "the old partial survives restoration")
check(Cleanup.stagePartials([part], queue: queue, olderThan: cutoff) == nil, "cleanup moves nothing during a paused download")

// Cancelling the remaining item finalizes history for the video that already finished.
queue.cancelAll()
let history = DownloadHistory.shared
check(waitFor { history.items.contains { $0.url == playlistURL } }, "history includes the partially completed playlist")
let entry = history.items.first { $0.url == playlistURL }!
check(entry.playlistCount == 1, "history preserves the count of finished videos")
check(history.fileURL(for: entry)?.path == folder.path, "history resolves the saved playlist folder")

// Downloads from versions older than the queue can still be resumed from their own prompt.
UnfinishedDownload(url: "https://example.invalid/old-video", destination: folder.path, maxHeight: nil,
                   audioOnly: false, stripAudio: false, videoFormat: "mp4", audioFormat: "mp3", name: nil).save()
check(!queue.canRemovePartials, "a legacy unfinished download is protected until its prompt is decided")
UnfinishedDownload.clear()

let recent = temp.appendingPathComponent("recent.mp4.part")
let finished = folder.appendingPathComponent("finished.mp4")
try Data("recent".utf8).write(to: recent)
try Data("finished".utf8).write(to: finished)
try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: finished.path)
let previewCache = DownloadManager.partialDir.appendingPathComponent(PreviewCache.directoryName, isDirectory: true)
try fm.createDirectory(at: previewCache, withIntermediateDirectories: true)
try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: previewCache.path)
guard let batch = Cleanup.stagePartials([part, recent, temp, finished, previewCache], queue: queue, olderThan: cutoff) else {
    fatalError("the idle queue could not stage the old partial")
}
let staged = try fm.contentsOfDirectory(atPath: batch.path)
check(staged.count == 1 && !fm.fileExists(atPath: part.path), "only the old partial is moved aside")
check(fm.fileExists(atPath: recent.path) && fm.fileExists(atPath: temp.path), "staging preserves recent partials and the temp directory")
check(fm.fileExists(atPath: finished.path), "staging leaves completed downloads alone")
check(fm.fileExists(atPath: previewCache.path), "old completed previews survive partial download cleanup")

// A valid test URL and a local failing executable exercise the queue without contacting a site.
let next = QueuedDownload(url: "https://example.invalid/next-video", destination: folder, maxHeight: 720,
                          audioOnly: false, stripAudio: true, videoFormat: .mov, audioFormat: .wav,
                          knownTitle: "Next", thumbnail: URL(string: "https://example.invalid/cover.jpg"),
                          section: ClipSection(start: 8, end: 31), expectedBytes: 123_456)
queue.submit(next)
check(queue.hasRunningDownloads, "an actual download blocks the update")
check(queue.running.contains { $0.id == next.id } && fm.fileExists(atPath: batch.path), "new downloads start before staged data is deleted")

let replacement = Data("new partial".utf8)
try replacement.write(to: part)
Cleanup.checkOnLaunch(queue: queue)
check(waitFor { !fm.fileExists(atPath: batch.path) }, "startup removes a batch left behind by an interrupted cleanup")
check(try Data(contentsOf: part) == replacement, "background deletion preserves a new file at the original path")
check(waitFor { queue.running.isEmpty }, "the test download leaves the queue")

guard let failed = queue.finished.first(where: { $0.retryItem?.id == next.id }) else {
    fatalError("a failed download should keep its original request")
}
check(queue.canRetry(failed), "the failed request can be retried from its card")
queue.retry(failed.id)
guard let retry = queue.running.first?.item else { fatalError("retry did not restart the request") }
check(retry.id != next.id && retry.url == next.url && retry.destination == folder, "retry keeps the link and destination and gets a new queue identity")
check(retry.maxHeight == 720 && retry.stripAudio && retry.videoFormat == .mov && retry.audioFormat == .wav,
      "retry keeps quality and format choices")
check(retry.section == next.section && retry.expectedBytes == next.expectedBytes, "retry keeps clip marks and the size estimate")
check(!queue.finished.contains { $0.id == failed.id }, "retry removes the old failure card")
check(waitFor { queue.running.isEmpty }, "the retried request leaves the queue")

try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: part.path)
Cleanup.checkOnLaunch(queue: queue)
check(waitFor { !fm.fileExists(atPath: part.path) }, "startup stages old files when the queue is idle")

// Stand-in for yt-dlp. It uses no network and lets a playlist finish with one working and one failed item.
let downloader = AppSupport.folder.appendingPathComponent("test-yt-dlp")
let fakeDownloader = """
#!/bin/sh
for argument do
    case "$argument" in home:*) stage=${argument#home:} ;; esac
done
write_video() {
    printf 'video payload' > "$stage/test.mkv" || exit 1
    touch -t 200001011200 "$stage/test.mkv"
    echo "$*" >> "$(dirname "$0")/downloads.log"
}
case "$*" in
    *--version*) echo 1.0.0; exit 0 ;;
    *SCORPENA_PLAYLIST*)
        printf '%s\\n' 'SCORPENA_PLAYLIST|[{"height":2160,"vcodec":"av1"},{"height":720,"vcodec":"h264"},{"height":720,"vcodec":"h264"}]'
        printf '%s\\n' 'SCORPENA_PLAYLIST|[{"height":480,"vcodec":"h264"},{"height":1080,"vcodec":"none"},{"height":1440,"vcodec":"av1","has_drm":true}]'
        exit 0 ;;
    *browser-test*safari*|*safari*browser-test*) echo "ERROR: Operation not permitted: Cookies.binarycookies" >&2; exit 1 ;;
    *chrome*browser-test*) printf 'https://example.invalid/one\\tOne\\tPlaylist\\n'; exit 0 ;;
    *browser-test*) echo "ERROR: Please log in to see this playlist" >&2; exit 1 ;;
    *playlist-higher-only*) printf 'original 1080p' > "$stage/1920x1080 higher.mkv"; exit $? ;;
    *video-one*|*recovery-video*) write_video "$@"; exit 0 ;;
    *video-two*) if [ -f "$(dirname "$0")/allow-second" ]; then write_video "$@"; exit 0; fi ;;
esac
echo "ERROR: Requested file not available" >&2
exit 1
"""
try fakeDownloader.write(to: downloader, atomically: true, encoding: .utf8)
try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: downloader.path)
let probe = AppSupport.folder.appendingPathComponent("test-ffmpeg")
try """
#!/bin/sh
case "$*" in
    *"-vf scale=-2:"*"min(ih,720)"*)
        for output do :; done
        printf 'scaled 1280x720' > "$output"; exit $? ;;
    *1920x1080*) echo '  Stream #0:0: Video: h264, yuv420p, 1920x1080' >&2 ;;
    *)
        size=320x180
        if [ "$(cat "$3" 2>/dev/null)" = 'scaled 1280x720' ]; then size=1280x720; fi
        echo "  Stream #0:0: Video: h264, yuv420p, $size" >&2 ;;
esac
exit 1
""".write(to: probe, atomically: true, encoding: .utf8)
try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: probe.path)
UserDefaults.standard.register(defaults: ["ytDlpPath": downloader.path, "ffmpegPath": probe.path,
                                         CookiePreflight.orderKey: ["safari", "chrome"]])
var safariBlocked = false
var playlistFailure = ""
let browserPlaylist = PlaylistLink.fetch(listURL: "https://example.invalid/browser-test", ytDlp: downloader.path,
                                         safariBlocked: &safariBlocked, failure: &playlistFailure)
check(safariBlocked && browserPlaylist?.entries.count == 1, "after Safari is blocked a working browser can still open the playlist")

let mixedURL = "https://example.invalid/mixed-playlist"
let playlist = PlaylistInfo(id: UUID(), title: "Mixed playlist", listURL: mixedURL, thumbnail: nil, folder: folder)
let playlistQueue = DownloadQueue()
let playlistManager = DownloadManager()
playlistManager.tracksUnfinished = false
playlistQueue.attach(playlistManager)
let playlistItems = ["video-one", "video-two"].map { name in
    QueuedDownload(url: "https://example.invalid/" + name, destination: folder, maxHeight: nil,
                   audioOnly: false, stripAudio: false, videoFormat: .mkv, audioFormat: .mp3,
                   knownTitle: name, thumbnail: URL(string: "https://example.invalid/cover.jpg"), playlist: playlist)
}
playlistQueue.submit(playlistItems)
check(waitFor { playlistQueue.pendingCount == 0 }, "the mixed playlist has finished its first attempt")
check(history.items.first(where: { $0.url == mixedURL })?.playlistCount == 1, "history counts the successful playlist item")
guard let failedVideo = playlistQueue.finished.first(where: { $0.retryItem != nil }) else {
    fatalError("the failed playlist video should have a retry card")
}
try Data().write(to: AppSupport.folder.appendingPathComponent("allow-second"))
playlistQueue.retry(failedVideo.id)
check(playlistQueue.running.map(\.item.url) == [playlistItems[1].url], "retry submits only the failed playlist video")
check(waitFor { playlistQueue.pendingCount == 0 }, "the failed video succeeds on retry")
let playlistCommands = try String(contentsOf: AppSupport.folder.appendingPathComponent("downloads.log"))
check(playlistCommands.split(separator: "\n").last?.contains("--format-sort-force -S height,res,hdr,fps -f bv*+ba/bv*") == true,
      "maximum quality sorts by resolution before the site's format preferences")
let retriedPlaylist = history.items.filter { $0.url == mixedURL }
check(retriedPlaylist.count == 1 && retriedPlaylist.first?.playlistCount == 2,
      "history keeps the first success and adds the retried video to the same playlist entry")

// Quality, identity and destination recovery through the queue, with actual local files.
let barePlaylist = "https://www.youtube.com/playlist?list=PLtest"
check(playlistManager.selectedHeight(720) == nil, "the single-video picker does not invent an unchecked resolution")
let list = PlaylistLink(hasVideo: false, listURL: barePlaylist)
let capQueue = DownloadQueue()
let timed = "https://www.youtube.com/watch?v=TestClip123&t=308s"
let short = "https://youtu.be/TestClip123?si=demo"
let contents = PlaylistLink.Contents(title: "Caps", entries: [.init(url: timed, title: "One"), .init(url: short, title: "One again")], total: 2)
let quality = PlaylistQualityCheck()
check(quality.heights.isEmpty, "a playlist initially shows no assumed resolution limits")
quality.start(contents: contents, ytDlp: downloader.path)
check(waitFor { !quality.isChecking } && quality.heights == [2160, 720, 480],
      "playlist limits reflect the checked videos, excluding duplicate, encrypted and non-video formats")
let capped = PlaylistFlow.enqueue(contents,
                                  list: list, maxHeight: 720, audioOnly: false, stripAudio: false, destination: folder,
                                  queue: capQueue)
check(capped == 1 && (capQueue.items + capQueue.running.map(\.item)).map(\.maxHeight) == [720], "playlist requests retain the selected height and skip repeats within a batch")
check((capQueue.items + capQueue.running.map(\.item)).first?.exactHeight != true,
      "a playlist uses the chosen resolution as an upper limit")
let cappedSelector = VideoStreamSelection.formatSelector(height: 720, exact: false, stripAudio: false, playlistLimit: true)
check(cappedSelector.hasPrefix("bv*[height<=720]+ba/bv*[height<=720]/wv*[height>720]+ba"),
      "a playlist prefers the highest source within its limit and then the smallest available source above it")
check(capQueue.isActive(url: short, audioOnly: false), "another form of the video URL is already active")
check(!capQueue.isActive(url: short, audioOnly: true) && !capQueue.isActive(url: short, audioOnly: false, section: ClipSection(start: 1, end: 9)),
      "audio and individual clips stay independent")
check(!capQueue.isActive(url: "https://youtu.be/testClip123", audioOnly: false), "YouTube video IDs are case-sensitive")
check(!capQueue.isActive(url: "https://notyoutube.com/watch?v=TestClip123", audioOnly: false), "another site cannot match a YouTube video")
check(DownloadLink.key("m.youtube.com/shorts/TestClip123") == DownloadLink.key(short), "a mobile Shorts link identifies the same video")
capQueue.cancelAll()
check(waitFor { capQueue.pendingCount == 0 }, "the isolated duplicate check has finished")

let blocker = folder.appendingPathComponent("ordinary-file")
try Data("blocker".utf8).write(to: blocker)
let invalidFolder = blocker.appendingPathComponent("unavailable", isDirectory: true)
let recoveryLink = "https://example.invalid/recovery-video"
let recoveryItem = QueuedDownload(url: recoveryLink, destination: invalidFolder, maxHeight: 720, audioOnly: false,
                                  stripAudio: false, videoFormat: .mkv, audioFormat: .mp3, knownTitle: "Recovery",
                                  thumbnail: URL(string: "https://example.invalid/cover.jpg"))
playlistQueue.submit(recoveryItem)
check(waitFor { playlistManager.needsFolder }, "a failed move asks for a folder")
let payload = Data("video payload".utf8)
let ready = playlistManager.preparedFile!.url!
var lostFile = recoveryItem
lostFile.preparedFile = playlistManager.preparedFile
check(lostFile.forRetry().preparedFile == nil, "a missing prepared file can be downloaded again")
let missingDrive = URL(fileURLWithPath: "/Volumes/Scorpena-test-" + UUID().uuidString, isDirectory: true)
playlistManager.savePreparedFile(to: missingDrive.appendingPathComponent("Clips"))
check(playlistManager.needsFolder && !fm.fileExists(atPath: missingDrive.path), "an unplugged drive is never recreated on the system disk")
check((try? Data(contentsOf: ready)) == payload && playlistManager.lastDownloadedFile == nil, "the complete bytes survive without reporting success")
check(!history.items.contains { $0.url == recoveryLink } && !playlistQueue.canRemovePartials, "history and cleanup wait for a real delivery")
let logURL = AppSupport.folder.appendingPathComponent("downloads.log")
let beforeRecovery = try String(contentsOf: logURL)
check(beforeRecovery.split(separator: "\n").last?.contains("-f bv*[height<=720]+ba/b[height<=720]/bv*[height<=?720]+ba/b[height<=?720]/bv*[height<=?720] ") == true,
      "the actual downloader command caps every fallback for an older saved limit")
playlistManager.savePreparedFile(to: invalidFolder)
check(playlistManager.needsFolder && fm.fileExists(atPath: ready.path), "a second failed move leaves the file available")
let anotherQueue = DownloadQueue()
let anotherManager = DownloadManager()
anotherManager.tracksUnfinished = false
anotherQueue.attach(anotherManager)
check(waitFor { anotherManager.needsFolder }, "reopening restores the ready file without downloading")
let newFolder = folder.appendingPathComponent("Recovered", isDirectory: true)
try fm.createDirectory(at: newFolder, withIntermediateDirectories: true)
let original = newFolder.appendingPathComponent("test.mkv")
try Data("existing".utf8).write(to: original)
anotherManager.savePreparedFile(to: newFolder)
check(waitFor { anotherQueue.pendingCount == 0 }, "delivery to the newly chosen folder finishes the queue entry")
check((try? String(contentsOf: logURL)) == beforeRecovery, "retrying a save never invokes the downloader")
check((try? Data(contentsOf: original)) == Data("existing".utf8), "a name collision keeps the previous file")
let recovered = newFolder.appendingPathComponent("test (2).mkv")
check((try? Data(contentsOf: recovered)) == payload && !fm.fileExists(atPath: ready.path), "only the recovered file moves out of staging")
check(history.existingFile(url: recoveryLink, settingsKey: recoveryItem.settingsKey)?.path == recovered.path,
      "history opens the actual recovered file")
history.record(url: timed, audioOnly: false, ytDlp: nil, cookieArgs: [], filePath: recovered.path, settingsKey: "fixture-video")
check(history.existingFile(url: short, settingsKey: "fixture-video")?.path == recovered.path, "old history URLs match a new share link")
check(history.existingFile(url: short, settingsKey: "fixture-other-format") == nil, "different settings can still be downloaded")
history.record(url: short, audioOnly: false, ytDlp: nil, cookieArgs: [], filePath: recovered.path, settingsKey: "fixture-video")
check(history.items.filter { DownloadLink.key($0.url) == DownloadLink.key(timed) }.count == 1, "re-downloading through a link variant updates the same history entry")

let higherOnly = QueuedDownload(url: "https://example.invalid/playlist-higher-only", destination: newFolder,
                                maxHeight: 720, audioOnly: false, stripAudio: false, videoFormat: .mkv,
                                audioFormat: .mp3, playlist: playlist)
anotherQueue.submit(higherOnly)
check(waitFor { anotherQueue.pendingCount == 0 }, "a playlist handles a video with only a higher resolution")
let scaledFile = newFolder.appendingPathComponent("1280x720 higher.mkv")
check((try? String(contentsOf: scaledFile)) == "scaled 1280x720",
      "the playlist delivers the resized video and names it with its final resolution")
check(!fm.fileExists(atPath: newFolder.appendingPathComponent("1920x1080 higher.mkv").path),
      "the larger source is not delivered alongside the requested file")
