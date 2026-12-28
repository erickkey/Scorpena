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
check((snapshot?.first?["restartID"] as? String).flatMap(UUID.init(uuidString:)) != nil,
      "a pre-4.0 pause gets its own directory instead of reusing an unidentified partial")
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
    case "$argument" in home:*) stage=${argument#home:} ;; temp:*) parts=${argument#temp:} ;; esac
done
write_video() {
    movie="$stage/test.mkv"
    case "$argument" in *sound-test-*) movie="$stage/missing.mkv" ;; esac
    printf 'video payload' > "$movie" || exit 1
    touch -t 200001011200 "$movie"
    echo "$*" >> "$(dirname "$0")/downloads.log"
}
case "$*" in
    *--version*) echo 1.0.0; exit 0 ;;
    *test-pause-*)
        case "$*" in *--skip-download*) exit 0 ;; esac
        printf '%s' "$argument" > "$parts/video.mp4.part"
        case "$argument" in
            *delayed*|*fail*)
                for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
                    [ -f "$SCORPENA_SUPPORT_DIR/pause-ready" ] && break
                    sleep 0.1
                done ;;
        esac
        case "$argument" in *fail*) echo "ERROR: Requested file not available" >&2; exit 1 ;; esac
        echo '[download]  25.0% of    1.00MiB at    1.00MiB/s ETA 00:01'
        exec sleep 10 ;;
    *--skip-download*sound-test-*) exit 0 ;;
    *test-empty-list*) echo 'SCORPENA_COUNT|0'; exit 0 ;;
    *test-valid-list*) printf 'https://example.invalid/one\\tClip\\tPlaylist\\tprivate\\nhttps://example.invalid/two\\t[Deleted video]\\tPlaylist\\tNA\\nSCORPENA_COUNT|2\\n'; exit 0 ;;
    *test-unavailable-list*) printf 'https://example.invalid/one\\t[Deleted video]\\tPlaylist\\tNA\\nSCORPENA_COUNT|1\\n'; exit 0 ;;
    *test-unknown-list*) echo 'unrecognized response'; exit 0 ;;
    *test-resume-*)
        if [ -f "$parts/interrupted.part" ]; then
                echo '[download] Resuming download at byte 120'
                case "$argument" in
                    *unsupported) echo '[download] Unable to resume'; exec sleep 10 ;;
                    *changed) echo 'ERROR: remote file has changed' ;;
                    *range) echo 'ERROR: HTTP Error 416: Requested Range Not Satisfiable' ;;
                esac
                exit 1
        fi
        write_video "$@"; exit 0 ;;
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
    *test-cancel-scan*) printf 'video' > "$stage/cancel-scan.mkv"; exit $? ;;
    *test-verify-*)
        case "$*" in *--skip-download*) exit 0 ;; esac
        name=${argument##*/test-verify-}
        if [ "$name" = "repair.mp4" ]; then
            case "$*" in *format_id=a2*) cp "$SCORPENA_SUPPORT_DIR/music.mp4" "$stage/track.mp4"; exit $? ;; esac
            echo 'SCORPENA_AUDIO|v1+a1|NA|NA|[{"format_id":"a2","acodec":"aac","vcodec":"none"}]'
            cp "$SCORPENA_SUPPORT_DIR/gap.mp4" "$stage/repair.mp4"; exit $?
        fi
        cp "$SCORPENA_SUPPORT_DIR/$name" "$stage/$name"; exit $? ;;
    *sound-test-*)
        count="$SCORPENA_SUPPORT_DIR/${argument##*/}"
        echo "$*" >> "$count"
        case "$argument" in
            *original-silent) echo 'SCORPENA_AUDIO|v1|none|NA|[{"acodec":"none"}]'; write_video "$@"; exit 0 ;;
            *muted) echo 'SCORPENA_AUDIO|v1+a1|aac|NA|[]'; write_video "$@"; exit 0 ;;
            *no-other) echo 'SCORPENA_AUDIO|v1+a1|aac|NA|[{"format_id":"a1","acodec":"aac"}]'; write_video "$@"; exit 0 ;;
            *no-sound) echo 'ERROR: Postprocessing: WARNING: unable to obtain file audio codec with ffprobe' >&2; exit 1 ;;
        esac
        echo 'SCORPENA_AUDIO|v1+a1|NA|NA|[{"format_id":"a1","acodec":"aac"},{"format_id":"a2","acodec":"aac","vcodec":"none"}]'
        case "$argument" in
            *probe-failed) printf 'keep this sound' > "$stage/unverified.wav"; exit $? ;;
            *short-track|*short-repair)
                if [ "$(wc -l < "$count")" -eq 1 ]; then
                    printf 'partial sound' > "$stage/partial.mkv"; exit $?
                fi
                case "$argument" in *short-track) exit 1 ;; esac
                printf 'sound' > "$stage/track.m4a"; exit $? ;;
            *extract)
                if [ "$(wc -l < "$count")" -eq 1 ]; then
                    echo "ERROR: Postprocessing: WARNING: unable to obtain file audio codec with ffprobe" >&2
                    exit 1
                fi
                printf 'sound' > "$stage/sound.wav"; exit $? ;;
            *broken) if [ "$(wc -l < "$count")" -gt 1 ]; then exit 1; fi; write_video "$@"; exit 0 ;;
            *empty) printf 'empty track' > "$stage/empty.mkv"; exit $? ;;
        esac
        if [ "$(wc -l < "$count")" -eq 1 ]; then write_video "$@"; else printf 'sound' > "$stage/track.m4a"; fi
        exit 0 ;;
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
    *"-map 1:a:0"*"-c:v copy"*)
        for output do :; done
        printf 'sound' > "$output"; exit $? ;;
    *"-map 0:V:0"*"-abort_on"*) exit 0 ;;
    *cancel-scan.mkv*aselect*)
        trap 'touch "$SCORPENA_SUPPORT_DIR/scan-cancelled"; exit 1' TERM
        touch "$SCORPENA_SUPPORT_DIR/scan-active"
        n=0
        while [ "$n" -lt 100 ]; do n=$((n+1)); sleep 0.1; done
        exit 1 ;;
    *aselect*) echo "Empty output" >&2; exit 1 ;;
    *unverified.wav*) echo "Cannot initialise decoder" >&2; exit 1 ;;
    *missing.mkv*"-abort_on"*) echo "Stream map '0:a:0' matches no streams." >&2; exit 1 ;;
    *empty.mkv*"-abort_on"*|*"-ss "*partial.mkv*|*"-sseof "*partial.mkv*) echo "Empty output" >&2; exit 1 ;;
    *"-abort_on"*) exit 0 ;;
    *mux.mkv*|*sound.wav*|*test.wav*)
        echo '  Stream #0:0: Video: h264, yuv420p, 320x180' >&2
        echo '  Stream #0:1: Audio: aac, 48000 Hz, stereo' >&2
        exit 0 ;;
    *empty.mkv*)
        echo '  Stream #0:0: Video: h264, yuv420p, 320x180' >&2
        echo '  Stream #0:1: Audio: aac, 48000 Hz, stereo' >&2
        exit 1 ;;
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

do {
    let restoredLink = "https://example.invalid/test-pause-startup"
    let parked: [[String: Any]] = [[
        "url": restoredLink, "destination": folder.path, "audioOnly": false, "stripAudio": false,
        "videoFormat": "mp4", "audioFormat": "mp3", "knownTitle": "Old",
        "thumbnail": "https://example.invalid/image.jpg", "paused": false
    ]]
    try JSONSerialization.data(withJSONObject: parked).write(to: store)
    let group = DownloadQueue()
    let owner = DownloadManager()
    owner.tracksUnfinished = false
    group.attach(owner)
    func transfer(_ name: String) -> QueuedDownload {
        QueuedDownload(url: "https://example.invalid/test-pause-" + name, destination: folder,
                       maxHeight: nil, audioOnly: false, stripAudio: false, videoFormat: .mp4,
                       audioFormat: .mp3, knownTitle: name, thumbnail: URL(string: "https://example.invalid/image.jpg"))
    }
    let first = transfer("first")
    group.submit(first)
    check(group.isActive(url: restoredLink, audioOnly: false), "prior session is still restoring")
    group.cancelAll()
    check(waitFor { group.pendingCount == 0 } && !group.isActive(url: restoredLink, audioOnly: false),
          "cancel-all includes the previous session during launch")
    RunLoop.main.run(until: Date().addingTimeInterval(2.15))
    check(group.pendingCount == 0 && !fm.fileExists(atPath: store.path), "the startup timer cannot revive removed jobs")

    let gate = AppSupport.folder.appendingPathComponent("pause-ready")
    let last = transfer("last")
    group.submit([first, transfer("delayed"), transfer("fail"), last])
    check(waitFor { owner.canPause } && group.managers.filter(\.canPause).count == 1, "only one job is ready to pause")
    group.pauseAll()
    try Data().write(to: gate)
    check(waitFor { group.pausedCount == 2 && group.running.count == 2 } && group.items.map(\.id) == [last.id],
          "pause-all also stops late starters and holds the queue after an early failure")
    try group.persistQueue()
    let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as! [[String: Any]]
    check(stored.count == 3 && stored.allSatisfy { $0["queueHeld"] as? Bool == true },
          "a global pause is kept even with a free worker slot")
    let directories = stored.compactMap { $0["restartID"] as? String }
    check(Set(directories).count == 3, "different requests never share a partial directory")
    for row in stored where row["paused"] as? Bool == true {
        let file = temp.appendingPathComponent(row["restartID"] as! String).appendingPathComponent("video.mp4.part")
        check((try? String(contentsOf: file)) == row["url"] as? String, "paused bytes belong to this exact request")
    }
    let beforeResume = owner.progress
    group.resumeAll()
    check(beforeResume > 0 && owner.progress >= beforeResume, "progress stays visible while reconnecting after pause")
    check(waitFor { group.downloadingCount == 3 && group.managers.allSatisfy(\.canPause) } && group.items.isEmpty,
          "resume-all fills the free slot and restarts the two paused jobs")
    group.pauseAll()
    group.resumeAll()
    check(waitFor { group.downloadingCount == 3 && !group.hasPaused && group.managers.allSatisfy(\.canPause) },
          "an immediate resume-all is accepted")
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))
    check(group.downloadingCount == 3 && !group.hasPaused, "late process exits cannot undo resume-all")
    group.pauseAll()
    check(waitFor { group.pausedCount == 3 }, "all three transfers pause")
    let paused = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as! [[String: Any]]
    check(Set(paused.compactMap { $0["restartID"] as? String }) == Set(directories),
          "resume retains the original directory through repeated pauses")
    group.cancelAll()
    check(waitFor { group.pendingCount == 0 } && !group.hasPaused, "cancelling the paused list releases the hold")
    group.submit(transfer("fresh"))
    check(waitFor { group.canPauseAll }, "a fresh batch starts normally")
    group.cancelAll()
    check(waitFor { group.pendingCount == 0 }, "pause test cleaned up")
}
var safariBlocked = false
var playlistFailure = ""
let browserPlaylist = PlaylistLink.fetch(listURL: "https://example.invalid/browser-test", ytDlp: downloader.path,
                                         safariBlocked: &safariBlocked, failure: &playlistFailure)
check(safariBlocked && browserPlaylist?.entries.count == 1, "after Safari is blocked a working browser can still open the playlist")

do {
    let language = LanguageSettings.shared.language
    LanguageSettings.shared.language = .ru
    defer { LanguageSettings.shared.language = language }
    let readable = PlaylistLink.fetch(listURL: "https://example.invalid/test-valid-list", ytDlp: downloader.path,
                                      safariBlocked: &safariBlocked, failure: &playlistFailure)
    check(readable?.entries.count == 1 && readable?.entries.first?.title == "Clip",
          "private metadata alone does not reject a playable item")
    for (kind, message) in [("empty", "В плейлисте нет видео."), ("unavailable", "В этом плейлисте нет доступных видео."),
                            ("unknown", "Не получилось открыть плейлист.")] {
        var blocked = false, failure = ""
        let contents = PlaylistLink.fetch(listURL: "https://example.invalid/test-" + kind + "-list", ytDlp: downloader.path,
                                          safariBlocked: &blocked, failure: &failure)
        check(contents == nil && !blocked && failure == message, "playlist result: " + kind)
    }

    let destination = folder.appendingPathComponent("restart", isDirectory: true)
    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
    let restartQueue = DownloadQueue()
    let owner = DownloadManager()
    owner.tracksUnfinished = false
    restartQueue.attach(owner)
    for (kind, message) in [("unsupported", "Сайт не позволяет продолжить загрузку с места остановки."),
                            ("changed", "Видео на сайте изменилось. Продолжить загрузку невозможно."),
                            ("range", "Не получилось продолжить загрузку.")] {
        let originalID = UUID()
        let originalParts = temp.appendingPathComponent(originalID.uuidString, isDirectory: true)
        try fm.createDirectory(at: originalParts, withIntermediateDirectories: true)
        try Data("interrupted".utf8).write(to: originalParts.appendingPathComponent("interrupted.part"))
        let request = QueuedDownload(url: "https://example.invalid/test-resume-" + kind, destination: destination,
                                     maxHeight: nil, audioOnly: false, stripAudio: false, videoFormat: .mkv, audioFormat: .mp3,
                                     knownTitle: "Restart", thumbnail: URL(string: "https://example.invalid/image.jpg"),
                                     resumedFromSaved: true, restartID: originalID)
        restartQueue.submit(request)
        check(waitFor { restartQueue.pendingCount == 0 } && owner.issue?.text == message,
              "failed resume offers a fresh download: " + kind)
        guard let id = restartQueue.restartInMainWindow, id == restartQueue.finished.first?.id else {
            fatalError("main window and queue must offer the same restart")
        }
        restartQueue.retry(id)
        let started = restartQueue.running.first?.item
        check(started?.restartID != nil && started?.restartID != originalID && started?.url == request.url && started?.destination == destination &&
              started?.videoFormat == .mkv && started?.resumedFromSaved == false, "restart isolates old bytes and keeps the request")
        try restartQueue.persistQueue()
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as! [[String: Any]]
        check(saved.first?["restartID"] as? String == started?.restartID.uuidString, "a relaunch keeps the new partial directory")
        check(waitFor { restartQueue.pendingCount == 0 } && owner.phase == .finished && restartQueue.restartInMainWindow == nil,
              "successful restart clears the action: " + kind)
    }
}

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
let submittedLink = QueuedDownload(url: timed + "&list=PLold", destination: folder, maxHeight: 720,
                                    audioOnly: false, stripAudio: false, videoFormat: .mov, audioFormat: .mp3)
check(submittedLink.matchesInput("  " + submittedLink.url + "\n") && !submittedLink.matchesInput(timed + "&list=PLnew")
      && !submittedLink.matchesInput(short), "a delayed answer can clear only the submitted link, even for the same video")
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
check(waitFor { playlistManager.needsFolder } && !fm.fileExists(atPath: missingDrive.path), "an unplugged drive is never recreated on the system disk")
check((try? Data(contentsOf: ready)) == payload && playlistManager.lastDownloadedFile == nil, "the complete bytes survive without reporting success")
check(!history.items.contains { $0.url == recoveryLink } && !playlistQueue.canRemovePartials, "history and cleanup wait for a real delivery")
let logURL = AppSupport.folder.appendingPathComponent("downloads.log")
let beforeRecovery = try String(contentsOf: logURL)
check(beforeRecovery.split(separator: "\n").last?.contains("-f bv*[height<=720]+ba/b[height<=720]/bv*[height<=?720]+ba/b[height<=?720]/bv*[height<=?720] ") == true,
      "the actual downloader command caps every fallback for an older saved limit")
playlistManager.savePreparedFile(to: invalidFolder)
check(waitFor { playlistManager.needsFolder } && fm.fileExists(atPath: ready.path), "a second failed move leaves the file available")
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
check(anotherManager.isRunning && anotherManager.preparedFile != nil, "the main thread returns before the save completes")
anotherManager.savePreparedFile(to: folder)
check(waitFor { anotherQueue.pendingCount == 0 }, "delivery to the newly chosen folder finishes the queue entry")
check((try? String(contentsOf: logURL)) == beforeRecovery, "retrying a save never invokes the downloader")
check((try? Data(contentsOf: original)) == Data("existing".utf8), "a name collision keeps the previous file")
let recovered = newFolder.appendingPathComponent("test (2).mkv")
check((try? Data(contentsOf: recovered)) == payload && !fm.fileExists(atPath: ready.path), "only the recovered file moves out of staging")
check(history.existingFile(url: recoveryLink, settingsKey: recoveryItem.settingsKey)?.path == recovered.path,
      "history opens the actual recovered file")

// Two background deliveries racing for the same destination may never overwrite each other.
do {
    let target = folder.appendingPathComponent("Same title", isDirectory: true)
    let count = DownloadQueue.maxParallel
    let expected = Set((0..<count).map { "video-\($0)" })
    let inputs = try expected.map { bytes -> URL in
        let stage = DownloadManager.partialDir.appendingPathComponent("ready-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        let file = stage.appendingPathComponent("Trailer.mp4")
        try Data(bytes.utf8).write(to: file)
        return file
    }
    DispatchQueue.concurrentPerform(iterations: count) { index in
        _ = try? FileDelivery.deliver(inputs[index], to: target)
    }
    let files = try fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
    let contents = try Set(files.map { try String(contentsOf: $0) })
    check(contents == expected && files.count == count && inputs.allSatisfy { !fm.fileExists(atPath: $0.path) },
          "parallel saves with the same title publish every complete file exactly once")
}

// The only complete copy is on the disconnected disk, not in the local Partial folder.
do {
    let drive = folder.appendingPathComponent("Removable", isDirectory: true)
    let detached = folder.appendingPathComponent("Detached", isDirectory: true)
    let id = UUID()
    let work = DownloadManager.workDirectory(destination: drive, workspaceID: id)
    let ready = DownloadManager.PreparedFile(directory: "ready-" + UUID().uuidString,
                                              name: "same.mkv", conversionFailed: false)
    let original = ready.url(in: work)!
    try fm.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
    try payload.write(to: original)
    try fm.moveItem(at: drive, to: detached)
    let request = QueuedDownload(url: "https://example.invalid/removable", destination: drive, maxHeight: nil,
                                 audioOnly: false, stripAudio: false, videoFormat: .mkv, audioFormat: .mp3,
                                 knownTitle: "Drive", thumbnail: URL(string: "https://example.invalid/cover.jpg"),
                                 preparedFile: ready, workspaceID: id)
    let q = DownloadQueue()
    let m = DownloadManager()
    m.tracksUnfinished = false
    q.attach(m)
    q.submit(request)
    check(m.waitingForDisk && m.preparedFile?.saveTo == drive.path && q.pendingCount == 1,
          "an absent disk keeps the source and intended destination, with no redownload")
    try q.persistQueue()
    let data = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as! [[String: Any]]
    check((data[0]["preparedFile"] as? [String: Any])?["saveTo"] as? String == drive.path,
          "disk recovery survives another application restart")
    check(!fm.fileExists(atPath: drive.path), "waiting for a disk never recreates its path")
    try fm.moveItem(at: detached, to: drive)
    check(waitFor { q.pendingCount == 0 } && m.phase == .finished, "the file saves automatically on reconnection")
    check((try? Data(contentsOf: drive.appendingPathComponent(ready.name))) == payload &&
          (try? String(contentsOf: logURL)) == beforeRecovery, "only the already prepared bytes are saved")
    m.restorePreparedFile(ready, item: request)
    check(m.phase == .failed(FileReveal.missingText(folder: false)) && m.preparedFile == nil,
          "a truly missing file on an available volume remains a failure")
}
// Every download slot can finish at once with its destination unavailable.
// An inactive card must never keep the next download from starting.
do {
    let count = DownloadQueue.maxParallel
    let drive = folder.appendingPathComponent("Shared drive", isDirectory: true)
    let detached = folder.appendingPathComponent("Disk offline", isDirectory: true)
    let local = folder.appendingPathComponent("Local", isDirectory: true)
    func request(_ name: String, to destination: URL) -> QueuedDownload {
        QueuedDownload(url: "https://example.invalid/" + name, destination: destination, maxHeight: nil,
                       audioOnly: false, stripAudio: false, videoFormat: .mkv, audioFormat: .mp3,
                       knownTitle: name, thumbnail: URL(string: "https://example.invalid/fixture.jpg"))
    }
    let external = try (1...count).map { number -> QueuedDownload in
        let key = UUID()
        let root = DownloadManager.workDirectory(destination: drive, workspaceID: key)
        let ready = DownloadManager.PreparedFile(directory: "ready-" + UUID().uuidString,
                                                  name: "\(number).mkv", conversionFailed: false)
        let path = ready.url(in: root)!
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([UInt8(number)]).write(to: path)
        var item = request("disk-\(number)", to: drive)
        item.workspaceID = key
        item.preparedFile = ready
        return item
    }
    try fm.moveItem(at: drive, to: detached)
    let transfers = (1...count + 1).map { request("test-pause-local-\($0)", to: local) }
    do {
        let q = DownloadQueue()
        let owner = DownloadManager()
        owner.tracksUnfinished = false
        q.attach(owner)
        q.submit(external)
        check(q.managers.filter(\.waitingForDisk).count == count, "all three completed sources are offline")
        q.submit(transfers)
        check(q.downloadingCount == count && q.items.count == 1, "an offline drive leaves all download slots available")
        check(waitFor { q.managers.filter(\.canPause).count == count }, "local transfers started")
        q.pauseAll()
        check(waitFor { q.pausedCount == count } && q.items.count == 1 && q.pendingCount == 2 * count + 1,
              "pause-all holds the backlog even while a disk is missing")
        q.cancelAll()
        check(waitFor { q.pendingCount == count } && q.managers.allSatisfy(\.waitingForDisk),
              "cancellation releases temporary engines and retains completed sources")
        try q.persistQueue()
    }

    let q = DownloadQueue()
    let owner = DownloadManager()
    owner.tracksUnfinished = false
    q.attach(owner)
    check(waitFor { q.managers.filter(\.waitingForDisk).count == count }, "all offline files survive relaunch")
    q.submit(transfers)
    check(waitFor { q.managers.filter(\.canPause).count == count }, "available slots survive relaunch")
    try fm.moveItem(at: detached, to: drive)
    RunLoop.main.run(until: Date().addingTimeInterval(2.25))
    check(q.downloadingCount == count && q.managers.filter(\.waitingForDisk).count == count,
          "reconnection does not start a second batch on top of active transfers")
    q.cancelAll()
    check(waitFor { q.pendingCount == 0 } && q.managers.count <= count, "reconnection drains the backlog and releases engines")
    for number in 1...count {
        let result = drive.appendingPathComponent("\(number).mkv")
        check((try? Data(contentsOf: result)) == Data([UInt8(number)]), "correct recovered payload \(number)")
    }

    let blocked = (1...count).map { request("recovery-video-blocked-\($0)", to: invalidFolder) }
    q.submit(blocked + [request("recovery-video-local", to: local)])
    check(waitFor { q.managers.filter(\.needsFolder).count == count && q.batchDone == 1 },
          "a failed destination immediately releases a slot to an already queued download")
    check((try? Data(contentsOf: local.appendingPathComponent("test.mkv"))) == payload,
          "local file published before any new folder was chosen")
    for manager in q.managers where manager.needsFolder { manager.savePreparedFile(to: local) }
    check(waitFor { q.pendingCount == 0 } && q.managers.count <= count && q.batchDone == count + 1,
          "choosing a destination completes every waiting job exactly once")
}

history.record(url: timed, audioOnly: false, ytDlp: nil, cookieArgs: [], filePath: recovered.path, settingsKey: "fixture-video")
check(history.existingFile(url: short, settingsKey: "fixture-video")?.path == recovered.path, "old history URLs match a new share link")
check(history.existingFile(url: short, settingsKey: "fixture-other-format") == nil, "different settings can still be downloaded")
history.record(url: short, audioOnly: false, ytDlp: nil, cookieArgs: [], filePath: recovered.path, settingsKey: "fixture-video")
check(history.items.filter { DownloadLink.key($0.url) == DownloadLink.key(timed) }.count == 1, "re-downloading through a link variant updates the same history entry")

// A batch saved to A, then B, then A again must not create A/file (2).
do {
    let a = folder.appendingPathComponent("A", isDirectory: true)
    let b = folder.appendingPathComponent("B", isDirectory: true)
    for dir in [a, b] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    let link = "https://example.invalid/two-folders"
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    for audio in [false, true] {
        let name = audio ? "clip.mp3" : "clip.mp4"
        let key = audio ? "amp3|0||0.01-0.02" : "vmp4|720||0.01-0.02"
        let one = a.appendingPathComponent(name)
        let two = b.appendingPathComponent(name)
        for (path, count) in [(one, 8), (two, 10)] {
            try Data(repeating: 1, count: count).write(to: path)
            history.record(url: link, audioOnly: audio, ytDlp: nil, cookieArgs: [], filePath: path.path,
                           settingsKey: key, fileSize: Int64(count))
        }
        let entries = history.items.filter { $0.url == link && $0.settingsKey == key }
        check(entries.count == 1 && history.existingFile(url: link, settingsKey: key, in: a) == one &&
              history.existingFile(url: link, settingsKey: key, in: b) == two &&
              history.existingFile(url: link, settingsKey: key, in: folder) == nil,
              "one history row remembers the correct copy in each folder: " + name)
        let stored = try decoder.decode([HistoryItem].self, from: Data(contentsOf: AppSupport.folder.appendingPathComponent("History/history.json")))
        check(stored.first(where: { $0.settingsKey == key && $0.url == link })?.availableOutput(in: a) == one,
              "the previous folder is still known after reloading history: " + name)
        try Data().write(to: two)
        check(history.existingFile(url: link, settingsKey: key) == one && history.fileURL(for: entries[0]) == one,
              "an empty last copy falls back to the intact output: " + name)
        try Data([1]).write(to: one)
        check(history.existingFile(url: link, settingsKey: key) == nil &&
              history.existingFile(url: link, settingsKey: key, in: a) == nil &&
              history.existingFile(url: link, settingsKey: key, in: b) == nil,
              "neither single nor batch exports reuse empty or truncated files: " + name)
    }
}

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

clipManager.start(urlString: "https://example.invalid/test-cancel-scan", destination: newFolder, maxHeight: nil, videoFormat: .mkv)
check(waitFor { fm.fileExists(atPath: AppSupport.folder.appendingPathComponent("scan-active").path) },
      "long audio scans leave the main run loop responsive")
clipManager.cancel()
check(clipManager.phase == .cancelled && waitFor { fm.fileExists(atPath: AppSupport.folder.appendingPathComponent("scan-cancelled").path) },
      "cancellation immediately releases the queue and stops the scan process")
check(clipManager.lastDownloadedFile == nil && !fm.fileExists(atPath: newFolder.appendingPathComponent("cancel-scan.mkv").path),
      "an interrupted scan never delivers the file")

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

// Keep the picture and warn if the available sound cannot be recovered.
clipManager.recordsHistory = true
for (test, attempts, success) in [("retry", 2, true), ("extract", 2, true), ("broken", 2, false),
                                   ("empty", 2, false), ("original-silent", 1, false), ("muted", 1, true),
                                   ("no-other", 1, false), ("short-repair", 2, true), ("short-track", 2, false),
                                   ("probe-failed", 1, true)] {
    let name = "sound-test-" + test
    let target = newFolder.appendingPathComponent(name)
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    let request = QueuedDownload(url: "https://example.invalid/" + name, destination: target,
                                 maxHeight: test == "retry" ? 180 : nil, audioOnly: ["extract", "probe-failed"].contains(test),
                                 stripAudio: test == "muted", videoFormat: .mkv, audioFormat: .wav,
                                 section: ["retry", "extract", "short-repair", "short-track"].contains(test) ? marks : nil,
                                 exactHeight: test == "retry")
    clipManager.start(urlString: request.url, destination: target, maxHeight: request.maxHeight, audioOnly: request.audioOnly,
                      stripAudio: request.stripAudio, videoFormat: request.videoFormat, audioFormat: request.audioFormat,
                      section: request.section, exactHeight: request.exactHeight == true)
    check(waitFor { !clipManager.isRunning }, "audio checks complete: " + name)
    let calls = try String(contentsOf: AppSupport.folder.appendingPathComponent(name)).split(separator: "\n")
    let saved = try fm.contentsOfDirectory(atPath: target.path)
    check(calls.count == attempts && (clipManager.phase == .finished) == success && saved.count == 1 &&
          (clipManager.issue != nil) == !success && clipManager.lastDownloadedFile != nil,
          "bounded recovery, keep the video and warn about missing audio: " + name)
    let match = history.existingFile(url: request.url, settingsKey: request.settingsKey)
    let entry = history.items.first { $0.url == request.url }
    check(entry?.filePath == clipManager.lastDownloadedFile?.path &&
          match == (success && test != "probe-failed" ? clipManager.lastDownloadedFile : nil),
          "keep the history entry and only reuse a matching result: " + name)
    if test == "short-track" {
        check(clipManager.issue?.key == "Видео сохранено. Часть видео без звука",
              "warn about partial sound only if recovery did not work")
        check(entry?.audioCheck == .truncated && (try? String(contentsOf: target.appendingPathComponent(saved[0]))) == "partial sound",
              "failed repair keeps the original track and the distinction from a missing track")
    } else if test == "probe-failed" {
        check(entry?.audioCheck == .unverified && (try? String(contentsOf: target.appendingPathComponent(saved[0]))) == "keep this sound",
              "a failed audio check neither deletes the file nor requests another track")
    } else if !success {
        check(clipManager.issue?.key == "Видео сохранено без звука", "actual result without a retry instruction")
    }
    if test == "retry" || test == "extract" || test == "short-repair" {
        check(calls.last?.contains("*1809.00-1810.00") == true && calls.last?.contains("afade=") == true &&
              calls.last?.contains("format_id=a2") == true && (test != "retry" || calls.first?.contains("height=180") == true),
              "another track keeps the same cut, fades and quality: " + name)
        let contents = try String(contentsOf: target.appendingPathComponent(saved[0]))
        check(contents == "sound", "only the verified audio reaches the destination")
    }
}
clipManager.recordsHistory = false

// A later fallback must not replace an older, fully working download.
let sameLink = "https://example.invalid/history-audio"
for (file, result) in [(recovered, DownloadAudio.Check.present), (original, .missing)] {
    history.record(url: sameLink, audioOnly: false, ytDlp: nil, cookieArgs: [], filePath: file.path,
                   settingsKey: "vmp4|720||", audioCheck: result)
}
check(history.items.filter { $0.url == sameLink }.count == 2 &&
      history.existingFile(url: sameLink, settingsKey: "vmp4|720||")?.path == recovered.path,
      "a fallback download doesn't hide the working file")
let historyDecoder = JSONDecoder()
historyDecoder.dateDecodingStrategy = .iso8601
let savedHistory = try historyDecoder.decode([HistoryItem].self, from: Data(contentsOf:
    AppSupport.folder.appendingPathComponent("History/history.json")))
check(savedHistory.first(where: { $0.url == sameLink })?.matchesRequestedAudio == false,
      "audio result survives a history reload")

// A queued fallback can wait for a new destination across a relaunch.
do {
    let staging = DownloadManager.partialDir.appendingPathComponent("ready-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    let prepared = DownloadManager.PreparedFile(directory: staging.lastPathComponent, name: "interrupted.mkv",
                                                conversionFailed: false, audioCheck: .truncated)
    try payload.write(to: prepared.url(in: DownloadManager.partialDir)!)
    let decoded = try JSONDecoder().decode(DownloadManager.PreparedFile.self, from: JSONEncoder().encode(prepared))
    let request = QueuedDownload(url: "https://example.invalid/sound-test-restored", destination: invalidFolder,
                                 maxHeight: nil, audioOnly: false, stripAudio: false, videoFormat: .mkv, audioFormat: .wav, section: marks)
    let restored = DownloadManager()
    restored.tracksUnfinished = false
    restored.restorePreparedFile(decoded, item: request)
    restored.savePreparedFile(to: newFolder)
    check(waitFor { !restored.isRunning } && restored.issue?.key == "Видео сохранено. Часть видео без звука" && restored.lastDownloadedFile != nil &&
          history.existingFile(url: request.url, settingsKey: request.settingsKey) == nil,
          "choosing a new folder after relaunch preserves the warning and history result")
}

let noSound = "sound-test-no-sound"
clipManager.start(urlString: "https://example.invalid/" + noSound, destination: newFolder,
                  maxHeight: nil, audioOnly: true, audioFormat: .mp3, section: marks)
check(waitFor { !clipManager.isRunning } && clipManager.issue?.key == "Не получилось скачать звук"
      && clipManager.lastDownloadedFile == nil, "audio-only failure leaves no empty file or retry advice")
let silentCalls = try String(contentsOf: AppSupport.folder.appendingPathComponent(noSound))
check(silentCalls.split(separator: "\n").count == 1, "no other sound source, no duplicate attempt")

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
    // The bundled encoder is libvorbis. Some local FFmpeg installations
    // offer only the native stereo encoder. Generate a real Vorbis stream
    // in either case so the picture and sound checks always run.
    let encoders = DownloadManager.captureOutput(ffmpeg, ["-hide_banner", "-encoders"]) ?? ""
    let vorbis = encoders.contains(" libvorbis ") ? ["-c:a", "libvorbis"] :
        ["-ac", "2", "-c:a", "vorbis", "-strict", "experimental"]
    let fixture = Process()
    fixture.executableURL = URL(fileURLWithPath: ffmpeg)
    fixture.arguments = ["-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25",
                         "-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "1",
                         "-c:v", "libx264"] + vorbis + [AppSupport.folder.appendingPathComponent("source.mkv").path]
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
    let savedLanguage = LanguageSettings.shared.language
    LanguageSettings.shared.language = .en
    check(waitFor { mediaManager.statusLine.hasPrefix(tr("Готово ✅")) && mediaManager.statusLine.contains(tr("КБ")) },
          "completed duration and bytes follow the app language")
    LanguageSettings.shared.language = savedLanguage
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
    // Reproduce a playable beginning with a missing audio tail. Silence and a
    // failed probe are distinct from an absent stream, even on very short clips.
    func audioCheck(_ file: URL, length: Double? = nil, audioOnly: Bool = false) -> DownloadAudio.Check {
        DownloadAudio.check(file, ffmpeg: ffmpeg, clipLength: length, audioOnly: audioOnly)
    }
    let picture = ["-f", "lavfi", "-i", "color=size=32x32:rate=5:d=42"]
    let partAudio = ["-f", "lavfi", "-i", "sine=sample_rate=48000:duration=2"]
    for ext in ["mp4", "mov", "mkv", "webm"] {
        let file = AppSupport.folder.appendingPathComponent("partial." + ext)
        let codecs = ext == "webm" ? ["-c:v", "libvpx-vp9", "-c:a", "libopus"] : ["-c:v", "libx264", "-c:a", "aac"]
        _ = try runFFmpeg(picture + partAudio + codecs + [file.path])
        check(audioCheck(file, length: 42) == .truncated && audioCheck(file) == .truncated,
              "detect a two-second audio track in a 42-second video and clip: " + ext)
    }
    let silent = AppSupport.folder.appendingPathComponent("silent.mp4")
    _ = try runFFmpeg(picture + ["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=42", "-c:v", "libx264", "-c:a", "aac", silent.path])
    check(audioCheck(silent, length: 42) == .present && audioCheck(silent) == .present, "a silent track is complete")
    let breakInMusic = AppSupport.folder.appendingPathComponent("music.mp4")
    _ = try runFFmpeg(picture + ["-f", "lavfi", "-i", "sine=sample_rate=48000:duration=42",
                                  "-af", "volume=0:enable='between(t,13,14)'", "-c:v", "libx264", "-c:a", "aac",
                                  breakInMusic.path])
    check(audioCheck(breakInMusic, length: 42) == .present && audioCheck(breakInMusic) == .present,
          "a second of encoded silence inside music is not missing audio")
    let lateAudio = AppSupport.folder.appendingPathComponent("late-audio.mp4")
    _ = try runFFmpeg(["-i", silent.path, "-itsoffset", "2", "-i", silent.path, "-map", "0:v:0",
                       "-map", "1:a:0", "-c", "copy", "-t", "42", lateAudio.path])
    check(audioCheck(lateAudio, length: 42) == .truncated && audioCheck(lateAudio) == .truncated,
          "audio present at the end but absent at the start of a clip or whole video")
    // Drop actual packets. An MP4 demuxer can stretch the preceding packet's
    // declared duration to fill the gap, even though no samples exist there.
    for ext in ["mp4", "mov", "mkv", "webm"] {
        let file = AppSupport.folder.appendingPathComponent("gap." + ext)
        let codecs = ext == "webm" ? ["-c:v", "libvpx-vp9", "-c:a", "libopus"] : ["-c:v", "copy", "-c:a", "aac"]
        _ = try runFFmpeg(["-i", silent.path, "-af", "aselect='not(between(t,13,14))'"] + codecs + [file.path])
        check(audioCheck(file, length: 42) == .truncated && audioCheck(file) == .truncated,
              "detect a gap away from the midpoint without testing loudness: " + ext)
    }
    let badVideo = AppSupport.folder.appendingPathComponent("broken.mp4")
    try Data(repeating: 0, count: 18).write(to: badVideo)
    let audioDisguised = AppSupport.folder.appendingPathComponent("no-picture.mp4")
    _ = try runFFmpeg(["-i", silent.path, "-vn", "-c:a", "copy", audioDisguised.path])
    let albumArt = AppSupport.folder.appendingPathComponent("album.mp4")
    _ = try runFFmpeg(["-i", silent.path, "-map", "0:a:0", "-map", "0:v:0", "-frames:v", "1",
                       "-c:a", "copy", "-c:v", "png", "-disposition:v:0", "attached_pic", albumArt.path])
    for file in [badVideo, audioDisguised, albumArt] {
        let result = newFolder.appendingPathComponent(file.lastPathComponent)
        mediaManager.start(urlString: "https://example.invalid/test-verify-" + file.lastPathComponent,
                           destination: newFolder, maxHeight: nil, videoFormat: .mp4)
        check(waitFor { !mediaManager.isRunning } && mediaManager.issue != nil && mediaManager.lastDownloadedFile == nil
              && !fm.fileExists(atPath: result.path), "no success or delivery for " + file.lastPathComponent)
    }
    mediaManager.start(urlString: "https://example.invalid/test-verify-silent.mp4", destination: newFolder,
                       maxHeight: nil, videoFormat: .mp4)
    check(waitFor { !mediaManager.isRunning } && mediaManager.phase == .finished && mediaManager.issue == nil,
          "a complete video with genuine silence still downloads")
    mediaManager.start(urlString: "https://example.invalid/test-verify-gap.mp4", destination: newFolder,
                       maxHeight: nil, videoFormat: .mp4)
    check(waitFor { !mediaManager.isRunning } && mediaManager.issue?.key == "Видео сохранено. Часть видео без звука"
          && mediaManager.lastDownloadedFile != nil, "preserve a playable picture and warn if the gap cannot be repaired")
    mediaManager.start(urlString: "https://example.invalid/test-verify-repair.mp4", destination: newFolder,
                       maxHeight: nil, videoFormat: .mp4)
    check(waitFor { !mediaManager.isRunning } && mediaManager.phase == .finished && mediaManager.issue == nil &&
          mediaManager.lastDownloadedFile.map { audioCheck($0) == .present } == true,
          "an available alternate track repairs a real gap before delivery")
    let noTrack = AppSupport.folder.appendingPathComponent("muted.mp4")
    _ = try runFFmpeg(["-i", silent.path, "-c:v", "copy", "-an", noTrack.path])
    check(audioCheck(noTrack, length: 42) == .missing, "no audio stream at all")
    let brief = AppSupport.folder.appendingPathComponent("very-short.wav")
    _ = try runFFmpeg(partAudio + ["-t", "0.12", brief.path])
    check(audioCheck(brief, length: 0.12, audioOnly: true) == .present &&
          audioCheck(brief, length: 2, audioOnly: true) == .truncated, "audio-only clips use the selected interval")
    check(DownloadAudio.check(brief, ffmpeg: brief.path + ".missing", clipLength: 0.12, audioOnly: true) == .unverified,
          "the checker could not launch")
    let testCut = ClipSection(start: 24.4, end: 29.4)
    check(!testCut.containsPicture(silent, ffmpeg: ffmpeg), "five seconds cannot be delivered as a longer video")
    check(!testCut.containsPicture(brief, ffmpeg: ffmpeg), "no picture in an audio-only file")
    let emptyAudio = AppSupport.folder.appendingPathComponent("empty.wav")
    try Data().write(to: emptyAudio)
    check(audioCheck(emptyAudio, length: 1, audioOnly: true) == .missing, "zero-byte output is never a successful audio download")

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
    // Reproduce a 21 ms picture delay explicitly. Newer Matroska muxers
    // can keep negative timestamps instead of shifting the picture forward.
    _ = try runFFmpeg(["-i", aac.path, "-c", "copy", "-output_ts_offset", "0.021",
                       "-avoid_negative_ts", "disabled", shifted.path])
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
