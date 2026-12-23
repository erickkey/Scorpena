import Foundation
import AVFoundation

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
check(queue.onlyPaused && queue.pausedCount == 1 && QuitWarningPanel.warning(for: queue).title == tr("Есть незавершённая загрузка"),
      "one paused download keeps the singular quit warning")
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

// An active transfer is never a drag target. Only a successful drop mutates queue.json.
do {
    let ordering = DownloadQueue()
    let main = DownloadManager()
    main.tracksUnfinished = false
    ordering.attach(main)
    let jobs = (1...6).map { number in
        QueuedDownload(url: "https://example.invalid/order-\(number)", destination: folder,
                       maxHeight: 720, audioOnly: false, stripAudio: false, videoFormat: .mp4, audioFormat: .mp3,
                       knownTitle: "Fixture", thumbnail: URL(string: "https://example.invalid/fixture.jpg"),
                       expectedBytes: 12345)
    }
    ordering.submit(jobs)
    let running = ordering.running.map(\.id)
    check(running == Array(jobs.prefix(3)).map(\.id), "drag fixture has three running jobs")
    ordering.moveWaiting(jobs[5].id, relativeTo: jobs[3].id, after: false)
    check(ordering.items.map(\.id) == [jobs[5].id, jobs[3].id, jobs[4].id], "last waiting job can be next")
    ordering.moveWaiting(jobs[3].id, relativeTo: jobs[4].id, after: true)
    ordering.moveWaiting(jobs[1].id, relativeTo: jobs[5].id, after: true)
    ordering.moveWaiting(jobs[4].id, relativeTo: UUID(), after: false)
    let expected = [jobs[5], jobs[4], jobs[3]]
    check(ordering.items.map(\.id) == expected.map(\.id) && ordering.running.map(\.id) == running,
          "downward and stale drops leave every active job in place")
    let persisted = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as! [[String: Any]]
    check(persisted.suffix(3).compactMap { $0["url"] as? String } == expected.map(\.url) &&
          persisted.last?["expectedBytes"] as? Int == 12345, "saved queue retains new order and size estimates")
    check(ordering.batchTotal == 6 && ordering.pendingCount == 6, "reorder never changes the job count")
    ordering.cancelAll()
    check(waitFor { ordering.pendingCount == 0 }, "drag test cleaned up")
}

// Restore three occupied slots and nine waiting jobs, then resume only two.
do {
    let list: [[String: Any]] = (1...12).map { n in
        ["url": "https://example.invalid/batch-\(n)", "destination": folder.path,
         "audioOnly": false, "stripAudio": false, "videoFormat": "mp4", "audioFormat": "mp3",
         "knownTitle": "Sample", "thumbnail": "https://example.invalid/fixture.jpg", "paused": n <= 3]
    }
    try JSONSerialization.data(withJSONObject: list).write(to: store)
    let group = DownloadQueue()
    let owner = DownloadManager()
    owner.tracksUnfinished = false
    group.attach(owner)
    check(waitFor { group.busyCount == 3 && group.items.count == 9 }, "three paused jobs still occupy the three slots")
    check(group.onlyPaused && !group.hasRunningDownloads, "waiting jobs do not turn a paused queue into a running one")
    check(group.downloadingCount == 0 && group.pausedCount == 3 && group.badgeLabel == "12",
          "paused jobs stay in the badge without counting as active downloads")
    let language = LanguageSettings.shared.language
    LanguageSettings.shared.language = .ru
    check(group.batchStatus == "На паузе: 3 · в очереди: 9 · готово: 0", "paused batch status")
    let warning = QuitWarningPanel.warning(for: group)
    check(warning.title == "Есть незавершённые загрузки" && warning.message == "После запуска загрузки останутся на паузе",
          "quitting a paused batch with a backlog does not announce a running download")
    try group.persistQueue()
    let persisted = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as! [[String: Any]]
    check(persisted.count == 12 && persisted.filter { $0["paused"] as? Bool == true }.count == 3,
          "showing the paused status preserves all three pauses and all nine waiting jobs")
    for slot in group.managers.suffix(2) { slot.resume() }
    check(!group.onlyPaused && group.hasRunningDownloads && group.busyCount == 3,
          "resuming secondary managers changes the status without freeing slots")
    check(group.batchStatus == "Загрузок идёт: 2 · на паузе: 1 · в очереди: 9 · готово: 0",
          "a mixed batch shows the actual transfer and pause counts")
    check(QuitWarningPanel.warning(for: group).title == "Идёт скачивание", "a mixed batch still warns about active transfers")
    for language in AppLanguage.allCases where language != .ru {
        LanguageSettings.shared.language = language
        check(!group.batchStatus.contains("паузе") && group.batchStatus.contains("2") && group.batchStatus.contains("1"),
              "mixed batch translated: \(language.rawValue)")
    }
    LanguageSettings.shared.language = language
    group.resumeAll()
    check(group.downloadingCount == 3 && !group.hasPaused && group.items.count == 9, "resuming all jobs keeps the limit")
    group.cancelAll()
    check(waitFor { group.pendingCount == 0 }, "paused queue test cleaned up")
}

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
    *test-forbidden-*)
        count="$SCORPENA_SUPPORT_DIR/$(basename "$argument")"
        echo "$*" >> "$count"
        case "$argument" in
            *fresh) if [ "$(wc -l < "$count")" -ge 2 ]; then write_video "$@"; exit 0; fi ;;
            *updated) if [ "$(wc -l < "$count")" -ge 3 ]; then write_video "$@"; exit 0; fi ;;
        esac
        echo "ERROR: unable to download video data: HTTP Error 403: Forbidden" >&2
        exit 1 ;;
    *test-cancel-save*) printf 'cancelled' > "$stage/cancel-save.mkv"; exit $? ;;
    *clip-test-*)
        count="$SCORPENA_SUPPORT_DIR/${argument##*/}"
        echo "$*" >> "$count"
        case "$argument" in
            *fade-audio) printf 'audio' > "$stage/test.wav"; exit $? ;;
            *fade-muted) write_video "$@"; exit 0 ;;
            *retry) if [ "$(wc -l < "$count")" -gt 1 ]; then write_video "$@"; exit 0; fi ;;
            *disk) echo 'Error writing trailer: No space left on device' >&2 ;;
            *media) cp "$SCORPENA_SUPPORT_DIR/source.mkv" "$stage/clip.mkv"; exit $? ;;
            *aac) cp "$SCORPENA_SUPPORT_DIR/aac.mp4" "$stage/aac.mp4"; exit $? ;;
            *shifted) cp "$SCORPENA_SUPPORT_DIR/shifted.mkv" "$stage/shifted.mkv"; exit $? ;;
            *) echo '[https @ 0x1234] HTTP error 503 Service Unavailable' >&2 ;;
        esac
        printf 'ERROR: ffmpeg exited with code 1' >&2
        exit 1 ;;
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
    *cancel-save*)
        touch "$SCORPENA_SUPPORT_DIR/probing"
        sleep 0.3
        echo '  Stream #0:0: Video: h264, yuv420p, 320x180' >&2
        touch "$SCORPENA_SUPPORT_DIR/probed"
        exit 1 ;;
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
// Model a second disk by giving this job a private scratch directory on its destination.
do {
    let secondary = folder.appendingPathComponent("External", isDirectory: true)
    try fm.createDirectory(at: secondary, withIntermediateDirectories: true)
    let id = UUID()
    let work = DownloadManager.workDirectory(destination: secondary, workspaceID: id)
    let storageManager = DownloadManager()
    storageManager.tracksUnfinished = false
    storageManager.recordsHistory = false
    storageManager.start(urlString: "https://example.invalid/recovery-video", destination: secondary,
                         maxHeight: nil, videoFormat: .mkv, workspaceID: id)
    check(waitFor { !storageManager.isRunning } && storageManager.phase == .finished,
          "external staging finishes without the normal partial directory")
    check(fm.fileExists(atPath: secondary.appendingPathComponent("test.mkv").path) && !fm.fileExists(atPath: work.path),
          "only the final file remains on the destination disk")
}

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
let ready = playlistManager.preparedFile!.url(in: DownloadManager.partialDir)!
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

let clipManager = DownloadManager()
clipManager.tracksUnfinished = false
clipManager.recordsHistory = false
let marks = ClipSection(start: 1809, end: 1810)
clipManager.start(urlString: "https://example.invalid/test-cancel-save", destination: newFolder, maxHeight: 720, videoFormat: .mkv)
check(waitFor { fm.fileExists(atPath: AppSupport.folder.appendingPathComponent("probing").path) }, "cancel during the save probe")
clipManager.cancel()
check(clipManager.phase == .cancelled, "cancel takes effect while the probe is still running")
check(waitFor { fm.fileExists(atPath: AppSupport.folder.appendingPathComponent("probed").path) }, "the late probe returns")
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
check(clipManager.phase == .cancelled && !fm.fileExists(atPath: newFolder.appendingPathComponent("cancel-save.mkv").path),
      "the late result cannot deliver a cancelled file")

for (test, attempts, success) in [("fresh", 2, true), ("updated", 3, true), ("current", 2, false),
                                   ("offline", 2, false), ("still-blocked", 3, false), ("cancelled", 2, false)] {
    var checks = 0
    var pending: ((ToolAutoUpdater.Outcome) -> Void)?
    let download = DownloadManager { _, _, done in
        checks += 1
        switch test {
        case "current": done(.upToDate("1"))
        case "offline": done(.offline)
        case "cancelled": pending = done
        default: done(.updated(from: "1", to: "2"))
        }
    }
    download.tracksUnfinished = false
    download.recordsHistory = false
    let name = "test-forbidden-" + test
    let url = "https://example.invalid/" + name
    download.start(urlString: url, destination: newFolder, maxHeight: 180, videoFormat: .mkv,
                   section: ClipSection(start: 3.41, end: 4.62), exactHeight: true)
    if test == "cancelled" {
        check(waitFor { pending != nil }, "403 check in progress")
        download.cancel()
        pending?(.updated(from: "1", to: "2"))
        check(download.phase == .cancelled, "an update completion cannot restart a cancelled job")
    }
    check(waitFor { !download.isRunning }, "403 handling finished: " + test)
    let calls = try String(contentsOf: AppSupport.folder.appendingPathComponent(name)).split(separator: "\n")
    check(checks == (test == "fresh" ? 0 : 1) && calls.count == attempts, "bounded 403 retries: " + test)
    check(Set(calls).count == 1 && calls[0].contains("*3.41-4.62") && calls[0].contains("height=180"),
          "403 retries preserve section and exact quality: " + test)
    check(calls.allSatisfy { $0.contains("--downloader-args ffmpeg_o:-af afade=t=in:d=5ms,afade=t=out:st=1205ms:d=5ms") },
          "video retries keep the audio fades: " + test)
    if test != "cancelled" {
        check(download.phase == (success ? .finished : .failed(DownloadIssue.forbidden(url).text)), "403 result: " + test)
    }
}

for audioOnly in [true, false] {
    let name = audioOnly ? "clip-test-fade-audio" : "clip-test-fade-muted"
    clipManager.start(urlString: "https://example.invalid/" + name, destination: newFolder, maxHeight: nil,
                      audioOnly: audioOnly, stripAudio: !audioOnly, videoFormat: .mkv, audioFormat: .wav, section: marks)
    check(waitFor { !clipManager.isRunning } && clipManager.phase == .finished, "clip saved: " + name)
    let args = try String(contentsOf: AppSupport.folder.appendingPathComponent(name))
    check(args.contains("ffmpeg_o:-af afade=t=in:d=5ms,afade=t=out:st=995ms:d=5ms") == audioOnly,
          "fade audio-only clips and skip muted clips: " + name)
}

// No _internal folder here: the first check completes asynchronously without network.
let updater = ToolAutoUpdater()
var completions = 0
var starts = 0
for _ in 0..<3 {
    updater.updateNow(ytDlp: downloader.path, knownVersion: nil, onStage: { _ in starts += 1 }) { outcome in
        if case .failed = outcome { completions += 1 }
    }
}
check(waitFor { completions == 3 } && starts == 1, "concurrent checks share one result and release all waiters")

// Exercise the real MKV → MP4 path with the build's FFmpeg when available.
if let ffmpeg = ProcessInfo.processInfo.environment["SCORPENA_TEST_FFMPEG"] {
    let fixture = Process()
    fixture.executableURL = URL(fileURLWithPath: ffmpeg)
    fixture.arguments = ["-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25",
                         "-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "1",
                         "-c:v", "libx264", "-c:a", "libvorbis", AppSupport.folder.appendingPathComponent("source.mkv").path]
    try fixture.run()
    fixture.waitUntilExit()
    check(fixture.terminationStatus == 0, "test video with Vorbis pre-roll")
    UserDefaults.standard.register(defaults: ["ffmpegPath": ffmpeg])
    let mediaManager = DownloadManager()
    mediaManager.tracksUnfinished = false
    mediaManager.recordsHistory = false
    mediaManager.start(urlString: "https://example.invalid/clip-test-media", destination: newFolder,
                       maxHeight: nil, videoFormat: .mp4, section: marks)
    check(waitFor { !mediaManager.isRunning } && mediaManager.phase == .finished, "one-second clip saved")
    let asset = AVURLAsset(url: newFolder.appendingPathComponent("clip.mp4"))
    let frames = AVAssetImageGenerator(asset: asset)
    frames.requestedTimeToleranceBefore = .zero
    frames.requestedTimeToleranceAfter = .zero
    check((try? frames.copyCGImage(at: .zero, actualTime: nil)) != nil, "first frame available at exactly zero")
    let clipURL = "https://example.invalid/old-clip"
    history.record(url: clipURL, audioOnly: false, ytDlp: nil, cookieArgs: [],
                   filePath: newFolder.appendingPathComponent("clip.mp4").path,
                   settingsKey: "vmp4|720||0.00-0.01", ffmpeg: ffmpeg)
    check(waitFor { history.items.first(where: { $0.url == clipURL })?.hasFrame == true },
          "local video cover for a legacy clip, without fetching a URL")
    let clipEntry = history.items.first { $0.url == clipURL }!
    check(history.cover(for: clipEntry) != nil, "first-frame JPEG decodes as a cover")
    history.record(url: clipURL, audioOnly: false, ytDlp: nil, cookieArgs: [], settingsKey: "vmp4|720||")
    check(history.items.first?.thumbnailFile == nil, "the whole source never inherits a different clip's first frame")
    check(asset.tracks(withMediaType: .audio).count == 1 && abs(asset.duration.seconds - 1) < 0.04, "sound and length preserved")
    func runFFmpeg(_ arguments: [String]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-nostdin", "-hide_banner"] + arguments
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        check(process.terminationStatus == 0, "FFmpeg fixture or inspection succeeded")
        return String(decoding: data, as: UTF8.self)
    }
    // At 48 kHz each 5 ms ramp spans 240 samples. Constant PCM makes the gain measurable.
    let raw = AppSupport.folder.appendingPathComponent("level.pcm")
    let faded = AppSupport.folder.appendingPathComponent("faded.pcm")
    try Data(repeating: 0x40, count: 48_000 * 2).write(to: raw)
    _ = try runFFmpeg(["-f", "s16le", "-ar", "48000", "-ac", "1", "-i", raw.path,
                       "-af", marks.audioFadeFilter!, "-f", "s16le", faded.path])
    let samples = try Data(contentsOf: faded).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    check(samples.count == 48_000 && samples.indices.allSatisfy { i in
        let expected = 0x4040 * min(i, 48_000 - i, 240) / 240
        return abs(Int(samples[i]) - expected) <= 1
    }, "two 5 ms ramps leave every middle sample and the duration intact")

    let aac = AppSupport.folder.appendingPathComponent("aac.mp4")
    let shifted = AppSupport.folder.appendingPathComponent("shifted.mkv")
    _ = try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i",
                       "sine=sample_rate=48000", "-t", "1", "-c:v", "libx264", "-c:a", "aac", aac.path])
    _ = try runFFmpeg(["-i", aac.path, "-c", "copy", shifted.path])
    func startsAtZero(_ url: URL) throws -> Bool {
        let log = try runFFmpeg(["-copyts", "-i", url.path, "-vf", "showinfo", "-frames:v", "1", "-f", "null", "-"])
        return log.contains("Audio:") && log.range(of: #"n:\s*0\s+pts:\s*0\s+pts_time:0\s"#, options: .regularExpression) != nil
    }
    let delayed = try startsAtZero(shifted)
    check(!delayed, "the baseline MKV has a first-frame delay")
    for (name, stem) in [("media", "clip"), ("aac", "aac"), ("shifted", "shifted")] {
        mediaManager.start(urlString: "https://example.invalid/clip-test-" + name, destination: newFolder,
                           maxHeight: nil, videoFormat: .mkv, section: marks)
        check(waitFor { !mediaManager.isRunning } && mediaManager.phase == .finished, "MKV clip saved: " + name)
        let available = try startsAtZero(newFolder.appendingPathComponent(stem + ".mkv"))
        check(available, "MKV first frame at zero with audio: " + name)
    }
}
for (test, attempts) in [("retry", 2), ("twice", 2), ("disk", 1), ("whole", 1)] {
    let name = "clip-test-" + test
    clipManager.start(urlString: "https://example.invalid/" + name, destination: newFolder, maxHeight: 720,
                      videoFormat: .mkv, section: test == "whole" ? nil : marks)
    check(waitFor { !clipManager.isRunning }, "clip test completed: " + test)
    let calls = try String(contentsOf: AppSupport.folder.appendingPathComponent(name)).split(separator: "\n")
    check(calls.count == attempts, "bounded FFmpeg retries: " + test)
    if test == "whole" {
        check(!calls[0].contains("afade"), "whole downloads have no fade")
    }
    if attempts == 2 {
        check(calls[0] == calls[1] && calls[1].contains("*1809.00-1810.00"), "the exact request is retried")
    }
    check((clipManager.phase == .finished) == (test == "retry"), "final state: " + test)
}
