import Foundation

// The tests never touch the real queue, history and caches: Scripts/test.sh gives each its own folder.
if AppSupport.isReal { print("FAIL  run the tests with Scripts/test.sh (they need their own data folder)"); exit(1) }
// The texts are checked in Russian whatever the language of the computer that runs the tests.
LanguageSettings.shared.language = .ru
import SwiftUI

var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "ok   " : "FAIL ", what); if !ok { failures += 1 } }

// Exercise the real handoff and cleanup paths without downloading or installing anything.
do {
    let fm = FileManager.default
    let root = AppSupport.folder
    let temporary = root.appendingPathComponent("CFNetworkDownload_fixture.tmp")
    let payload = Data("fixture DMG".utf8)
    let destination = try AppInstaller.prepareDownloadDestination()
    let directory = destination.deletingLastPathComponent()
    guard directory.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else {
        fatalError("installer must use the isolated test folder")
    }
    let marker = directory.appendingPathComponent("in-progress")
    try Data().write(to: marker)
    func runToolUpdate(whileKeeping file: URL) throws {
        let tool = try ToolAutoUpdater.DownloadWorkspace()
        defer { tool.remove() }
        try Data("fixture ZIP".utf8).write(to: tool.archive)
        check(fm.fileExists(atPath: file.path), "starting a tool update preserves \(file.lastPathComponent)")
    }
    try runToolUpdate(whileKeeping: marker)
    check(fm.fileExists(atPath: marker.path), "finishing a tool update preserves an in-progress app update")
    try payload.write(to: temporary)
    try AppInstaller.saveDownload(from: temporary, to: destination)
    try runToolUpdate(whileKeeping: destination)
    check(try Data(contentsOf: destination) == payload, "tool cleanup preserves the downloaded DMG")

    // Simulate the missing parent from the 3.2.6 report after the network request started.
    let next = try AppInstaller.prepareDownloadDestination()
    try payload.write(to: temporary)
    try fm.removeItem(at: directory)
    try AppInstaller.saveDownload(from: temporary, to: next)
    check(try Data(contentsOf: next) == payload && !fm.fileExists(atPath: temporary.path),
          "the completed download survives a missing destination folder without another request")

    let first = try ToolAutoUpdater.DownloadWorkspace()
    defer { first.remove() }
    let second = try ToolAutoUpdater.DownloadWorkspace()
    defer { second.remove() }
    try Data().write(to: second.archive)
    first.remove()
    check(!fm.fileExists(atPath: first.archive.deletingLastPathComponent().path) && fm.fileExists(atPath: second.archive.path),
          "tool cleanup only removes its own temporary directory")
    let missingDestination = try AppInstaller.prepareDownloadDestination()
    do {
        try AppInstaller.saveDownload(from: temporary, to: missingDestination)
        check(false, "a missing source must fail the update")
    } catch {
        let message = AppInstaller.friendlyMessage(for: error)
        check(!fm.fileExists(atPath: missingDestination.path), "a missing source cannot create a fake DMG")
        check(!message.isEmpty && !message.contains(temporary.lastPathComponent), "the panel hides network temporary file names")
    }
} catch {
    check(false, "overlapping updates: \(error)")
}

// --- link hints (the same line under every link field)
check(ContentView.linkHint("") == nil, "empty link: no hint")
check(ContentView.linkHint("привет мир")?.text.contains("не ссылка") == true, "garbage: «не ссылка»")
check(ContentView.linkHint("https://youtube.com/")?.text.contains("конкретное видео или плейлист") == true, "homepage hint")
check(ContentView.linkHint("https://www.youtube.com/watch?v=jNQXAC9IVRw")?.text.contains("списке") == true, "known site hint")
check(ContentView.linkHint("https://vkvideo.ru/video-100000000_123456789")?.text == tr("Сайт есть в списке поддерживаемых ✅"),
      "VK Video links show the supported-site hint")
check(["WWW.VKVIDEO.RU", "live.vkvideo.ru", "vk.ru", "dzen.ru", "dai.ly"].allSatisfy(SupportedSites.isKnown(host:)),
      "recognized alternative domains and the www form are covered")
check(!SupportedSites.isKnown(host: "vkvideo.ru.example.org") && !SupportedSites.isKnown(host: "other-publisher.substack.com"),
      "a lookalike or an unrelated publisher does not inherit support")
check(!ContentView.isCheckable("https://vkvideo.ru/") && ContentView.isCheckable("https://vkvideo.ru/video-100000000_123456789"),
      "the common link check distinguishes the VK Video homepage from a video")
check(ContentView.linkHint("https://tips.tips/000490838")?.text.contains("Сайта нет в списке") == true, "unknown site hint")
check(ContentView.isCheckable("https://www.youtube.com/watch?v=jNQXAC9IVRw"), "video link is checkable")
let historySearch = HistoryItem(url: "https://example.invalid/clip42", title: "Café Москва", audioOnly: false, date: Date())
check(historySearch.matchesSearch("CAFE") && historySearch.matchesSearch("МОСКВА"), "history finds a title regardless of accents or case")
check(historySearch.matchesSearch("clip42") && !historySearch.matchesSearch("unrelated"), "history finds links and filters out nonmatches")

let safariDenial = "ERROR: [Errno 1] Operation not permitted: Cookies.binarycookies"
let safariArgs = ["--cookies-from-browser", "safari"]
let chromeArgs = ["--cookies-from-browser", "chrome"]
check(DownloadManager.safariCookiesBlocked(in: safariDenial, cookieArgs: safariArgs), "a denied Safari cookie read requests access")
check(!DownloadManager.safariCookiesBlocked(in: safariDenial, cookieArgs: chromeArgs), "Chrome errors do not request Safari disk access")
check(!DownloadManager.safariCookiesBlocked(in: safariDenial, cookieArgs: []), "public downloads do not request Safari disk access")
check(!DownloadManager.safariCookiesBlocked(in: "Extracting cookies\nERROR: permission denied: downloads.mp4", cookieArgs: safariArgs),
      "a denied write to the downloads folder is not a Safari permission failure")
check(DownloadManager.browserCookiesFailed(in: "ERROR: could not copy Chrome cookie database", cookieArgs: chromeArgs),
      "an unreadable Chrome cookie database allows another browser attempt")
check(!ContentView.isCheckable("https://youtube.com/"), "homepage is not checkable")

// --- sizes
check(ContentView.formatBytesParts(0).number == "0", "0 bytes shows 0")
check(ContentView.formatBytes(674_000) == "674 КБ", "674 KB")
check(ContentView.progressAmounts(done: 10_000_000, total: 558_000_000) == "10 из 558 МБ", "10 из 558 МБ (unit once)")
check(!ContentView.progressAmounts(done: 10_000_000, total: 558_000_000).contains("≈"), "no ≈ in the progress line")
check(ContentView.progressAmounts(done: 10_000_000, total: 558_000_000, estimated: true).contains("≈"),
      "an estimated total is marked until the streams report their sizes")

let streamSizes = VideoStreamSelection.sizes(formats: [
    ["vcodec": "none", "acodec": "opus", "filesize": 900_000],
    ["vcodec": "none", "acodec": "mp4a", "filesize": 600_000],
    ["vcodec": "av1", "acodec": "none", "height": 1088, "filesize": 8_000_000],
    ["vcodec": "h264", "acodec": "none", "height": 1088, "filesize": 5_000_000],
    ["vcodec": "h264", "acodec": "mp4a", "height": 1080, "filesize": 4_000_000, "abr": 80],
], duration: 100)
check(streamSizes.heights == [1088, 1080], "the picker keeps real heights, including 1088")
check(streamSizes.withAudio[1088] == 5_600_000 && streamSizes.withoutAudio[1088] == 5_000_000,
      "estimates follow the preferred streams and exclude audio when muted")
check(streamSizes.withAudio[1080] == 4_000_000 && streamSizes.withoutAudio[1080] == 3_000_000,
      "a file with audio already included does not add another audio stream to the estimate")
check(VideoStreamSelection.formatSelector(height: 1088, exact: true, stripAudio: false)
      == "bv*[height=1088]+ba/bv*[height=1088]", "a manual height has no lower-resolution fallback")

// --- clips
let clip = ClipSection(start: 3, end: 12)
check(clip.length == 9, "clip length")
check(clip.fileTag == "0.03-0.12", "clip file tag \(clip.fileTag)")
check(ClipSection.mark(3599.999) == "1:00:00" && ClipSection.mark(3601.1) == "1:00:01.10", "fractional times across an hour")
check(ClipSection(start: 3.41, end: 4.62).ytDlpValue == "*3.41-4.62", "fractional marks go to yt-dlp unchanged")

// --- queue: parts of one video are different downloads
func item(_ section: ClipSection?) -> QueuedDownload {
    QueuedDownload(url: "https://www.youtube.com/watch?v=aaa", destination: URL(fileURLWithPath: "/tmp"), maxHeight: nil,
                   audioOnly: false, stripAudio: false, videoFormat: .mp4, audioFormat: .mp3, section: section)
}
let queue = DownloadQueue.shared
let firstShort = item(ClipSection(start: 1.10, end: 1.40))
let secondShort = item(ClipSection(start: 1.15, end: 1.45))
check(firstShort.settingsKey != secondShort.settingsKey, "distinct short clips have distinct filenames and history keys")
check(firstShort.settingsKey == item(ClipSection(start: 1.10001, end: 1.39999)).settingsKey, "sub-centisecond jitter is ignored")
let caseLinks = ["https://example.invalid/Video", "https://example.invalid/video"]
for link in caseLinks {
    for short in [firstShort, secondShort] {
        DownloadHistory.shared.record(url: link, audioOnly: false, ytDlp: nil, cookieArgs: [], settingsKey: short.settingsKey)
    }
}
check(DownloadHistory.shared.items.filter { caseLinks.contains($0.url) }.count == 4, "history keeps two clips of each case-sensitive video")
queue.submit(item(ClipSection(start: 1, end: 5)))
check(queue.isActive(url: item(nil).url, audioOnly: false, section: ClipSection(start: 1, end: 5)), "same clip is active")
check(!queue.isActive(url: item(nil).url, audioOnly: false, section: ClipSection(start: 6, end: 9)), "another clip is NOT active")
check(!queue.isActive(url: item(nil).url, audioOnly: false), "whole video is NOT active while a clip waits")
queue.submit(item(ClipSection(start: 6, end: 9)))
queue.submit(item(ClipSection(start: 10, end: 12)))
let total = { queue.items.count + queue.running.count }
check(total() == 3, "three clips of one video are all taken (got \(total()))")
queue.submit(item(ClipSection(start: 6, end: 9)))
check(total() == 3, "the same clip twice is refused (got \(total()))")
check(queue.badgeLabel == "3", "the number on the Dock icon is the number of downloads going and waiting (got \(queue.badgeLabel ?? "nothing"))")
queue.cancelAll()
check(queue.badgeLabel == (queue.running.isEmpty ? nil : String(queue.running.count)), "once the waiting ones are cancelled only the running ones are counted")

// --- a normal download: lines in, status and bar out
let m = DownloadManager()
func feed(_ lines: [String]) { lines.forEach { m.handle(line: $0) } }
var last = 0.0
var monotonic = true
func step(_ line: String) { m.handle(line: line); if m.progress < last - 1e-9 { monotonic = false }; last = m.progress }
step("[info] x: Downloading 2 format(s): 137+140")
step("[download] Destination: v.f137.mp4")
for p in stride(from: 5.0, through: 100.0, by: 5.0) {
    step(String(format: "[download] %5.1f%% of  200.00MiB at  3.00MiB/s ETA 00:30", p))
    if p == 50 { check(!m.statusLine.contains("≈"), "status has no ≈: \(m.statusLine)") }
}
step("[download] Destination: a.f140.m4a")
for p in stride(from: 10.0, through: 100.0, by: 30.0) { step(String(format: "[download] %5.1f%% of  4.00MiB at  3.00MiB/s ETA 00:01", p)) }
step("[Merger] Merging formats into \"x.mp4\"")
check(m.statusLine == tr("Склеиваю видео и звук…"), "merge status: \(m.statusLine)")
check(monotonic, "bar never goes back (normal download)")
check(m.progress >= 0.8 && m.progress < 1, "bar is near the end before finishing: \(m.progress)")

// The bar includes preparation, while the byte counter describes the transfer alone.
for percent in [0.0, 12.5, 25.0] {
    let small = DownloadManager()
    small.handle(line: "[download] Destination: small.mp4")
    small.handle(line: "[download]  " + String(percent) + "% of  620.00KiB")
    let bytes = Int64(620 * 1024 * percent / 100)
    check(small.statusLine.contains(ContentView.progressAmounts(done: bytes, total: 634_880)),
          "small file displays the transferred bytes at \(percent)%: \(small.statusLine)")
    check(abs(small.progress - (0.08 + 0.72 * percent / 100)) < 0.0001, "bar still includes preparation")
}

// --- site that sends pieces and guesses the size: no total in the line
let f = DownloadManager()
f.handle(line: "[info] x: Downloading 1 format(s): hls-720")
f.handle(line: "[download] Destination: v.mp4")
f.handle(line: "[download]  10.0% of ~ 120.00MiB at  2.00MiB/s ETA 00:40 (frag 3/30)")
check(!f.statusLine.contains(" из "), "guessed size: no «из» in line: \(f.statusLine)")

// --- a clip: progress comes from ffmpeg time, no pause
let c = DownloadManager()
c.pendingSection = ClipSection(start: 3, end: 12)
var lastC = 0.0, monoC = true
for t in ["time=-577014:32:22.77", "time=00:00:02.75", "time=00:00:04.01", "time=00:00:05.35", "time=00:00:08.99"] {
    c.handle(line: "frame=  38 fps= 25 q=32.0 size= 1kB \(t) bitrate=1.7kbits/s speed=2.7x")
    if c.progress < lastC - 1e-9 { monoC = false }; lastC = c.progress
}
check(monoC, "clip bar never goes back")
check(c.progress > 0.8, "clip bar reaches the end of its range: \(c.progress)")
check(!c.canPause, "a clip cannot be paused")
check(!c.pausable, "a clip has no pause button")

// --- a link to an ordinary file (not a video)
let fileLinkLog = """
[generic] Extracting URL: https://example.com/Scorpena.dmg
WARNING: [generic] URL could be a direct video link, returning it as such.
[download] 0263df20 does not pass filter (ext != unknown_video), skipping ..
[info] Encountered a video that did not match filter, stopping due to --break-match-filter
"""
let fileLinkOldLog = """
[generic] Extracting URL: https://example.com/Scorpena.dmg
WARNING: [generic] URL could be a direct video link, returning it as such.
[download] 100% of  174.94MiB
ERROR: Postprocessing: file:/tmp/x.unknown_video: Invalid data found when processing input
"""
check(DownloadManager.friendlyDownloadError(in: fileLinkLog)?.contains("нет видео или аудио") == true, "a link to a file: «нет видео или аудио»")
check(DownloadManager.friendlyDownloadError(in: fileLinkOldLog)?.contains("нет видео или аудио") == true, "a link to a file (late failure): «нет видео или аудио»")
check(DownloadManager.friendlyDownloadError(in: "ERROR: Unsupported URL: https://example.com/") != nil
      && DownloadManager.friendlyDownloadError(in: "ERROR: Unsupported URL: https://example.com/")?.contains("нет видео или аудио") == false, "unsupported link keeps its own message")
let geoLog = "ERROR: [youtube] xnP7qKxwzjg: The uploader has not made this video available in your country. This video is available in this country list: Spain, France.\nYou might want to use a VPN or a proxy server (with --proxy) to workaround."
check(DownloadManager.friendlyDownloadError(in: geoLog)?.contains("недоступно в твоей стране") == true, "geo block: «недоступно в твоей стране»")
check(DownloadManager.friendlyDownloadError(in: "ERROR: Video unavailable")?.contains("недоступно в твоей стране") == false, "plain unavailable keeps its own message")
check(DownloadManager.friendlyDownloadError(in: "[generic] URL could be a direct video link\n[download] 100% of 5MiB") == nil, "a direct video link that downloaded fine is no error")

// Terminal site responses as returned by the downloader.
let geo = DownloadIssue.classify(geoLog, link: "https://www.youtube.com/watch?v=example")
check(geo?.countries == ["ES", "FR"], "a country button carries the complete list for this video")
check(RegionAvailability.parse("This video is blocked in Germany, France.")?.contains("DE") == false
      && RegionAvailability.parse("This video is blocked in Germany, France.")?.contains("US") == true, "a full block list is complemented")
check(RegionAvailability.parse("This video is available in Congo, the Democratic Republic of the, France.") == ["CD", "FR"], "formal country names may contain commas")
check(RegionAvailability.parse("This video is available in Germany, France, ...") == nil, "incomplete lists are never presented as complete")
let sampleRegions = ["AD", "JP", "RU", "TR", "GB", "CA", "AF", "AU"]
for language in AppLanguage.allCases {
    let locale = Locale(identifier: language.localeIdentifier)
    func name(_ code: String) -> String { locale.localizedString(forRegionCode: code) ?? code }
    let remaining = ["AD", "AF"].map(name).sorted {
        $0.compare($1, options: .caseInsensitive, range: nil, locale: locale) == .orderedAscending
    }
    let expected = ["GB", "RU", "CA", "TR", "JP", "AU"].map(name) + remaining
    check(RegionAvailability.displayNames(for: sampleRegions, locale: locale) == expected,
          "available VPN locations first, then local alphabetical order (\(language.rawValue))")
}
check(DownloadIssue.classify("ERROR: Video unavailable", link: "")?.countries.isEmpty == true, "no country guesses")
check(DownloadIssue.classify("ERROR: [vimeo] Unable to download: HTTP Error 403", link: "https://vimeo.com/1")?.argument == "Vimeo", "a 403 names the origin site")

// Automatic diagnostics must identify the failed entry even when two videos fail in the same way.
let ffmpegLog = """
[https @ 0x1234] HTTP error 503 Service Unavailable
Error opening input file https://media.invalid/?token=secret
Error opening output file /Users/example/private.mov
Conversion failed!
ERROR: ffmpeg exited with code 1
"""
let clipPage = "https://example.invalid/watch/123"
let clipError = DiagnosticReporter.downloadFailureReport(category: "FFmpeg", source: clipPage, log: ffmpegLog,
    section: ClipSection(start: 1809, end: 1810))
let otherCut = DiagnosticReporter.downloadFailureReport(category: "FFmpeg", source: clipPage, log: ffmpegLog,
    section: ClipSection(start: 3601.25, end: 3601.55))
check(clipError.details.contains("Фрагмент 30:09–30:10") && otherCut.details.contains("1:00:01.25–1:00:01.55")
      && otherCut.cause == clipError.cause, "report exact marks without resetting the per-video error cap")
let exitOnly = DiagnosticReporter.downloadFailureReport(category: "FFmpeg", source: clipPage,
    log: "ERROR: ffmpeg exited with code 1")
check(exitOnly.details.hasSuffix("ffmpeg exited with code 1") && !exitOnly.details.contains("Фрагмент")
      && exitOnly.cause != clipError.cause, "no guessed details when FFmpeg gave no additional cause")
check(clipError.details.contains("HTTP error 503") && clipError.details.contains("ffmpeg exited with code 1"),
      "the FFmpeg cause survives the generic exit code")
check(!["secret", "/Users/", "0x1234", "media.invalid"].contains(where: clipError.details.contains),
      "FFmpeg diagnostics exclude private paths, network parameters and memory addresses")
let conversion = DiagnosticReporter.downloadFailureReport(category: "конвертация H.264", source: clipPage,
    log: "[out#0/mp4 @ 0xaaaa] Error writing trailer: No space left on device\nConversion failed!")
check(conversion.details.contains("No space left on device"), "direct FFmpeg errors without an ERROR prefix")
let media403 = "ERROR: unable to download video data: HTTP Error 403: Forbidden"
let forbiddenLink = "https://www.youtube.com/watch?v=AbC123xYz_9"
check(DownloadIssue.classify("[https @ 0x1234] HTTP error 403 Forbidden\nERROR: ffmpeg exited with code 1", link: forbiddenLink) ==
      DownloadIssue.forbidden(forbiddenLink), "a clip gets the same 403 recovery")
check(DownloadIssue.classify("WARNING: HTTP error 403 Forbidden\nERROR: No space left on device", link: forbiddenLink) !=
      DownloadIssue.forbidden(forbiddenLink), "an earlier warning does not hide a disk failure")
check(DownloadIssue.classify(media403, link: forbiddenLink)?.text ==
      "YouTube отклонил скачивание. Если включён VPN, попробуй выключить его и повторить скачивание.", "403 no longer asks for a manual update")
let recovery = "Ответов 403: 2 · mp4 · 720p · yt-dlp: актуальная версия 1"
let recoveredReport = DiagnosticReporter.downloadFailureReport(category: "403 от сайта", source: forbiddenLink, log: media403,
                                                              section: firstShort.section, recovery: recovery)
check(recoveredReport.details.contains(recovery) && recoveredReport.details.contains("Фрагмент 0:01.10–0:01.40") &&
      recoveredReport.cause == report403(forbiddenLink).cause, "403 details preserve the per-video report limit")
func report403(_ page: String) -> (details: String, cause: String) {
    DiagnosticReporter.downloadFailureReport(category: "403 от сайта", source: page, log: media403)
}
let playlistEntry = report403("https://www.youtube.com/watch?v=AbC123xYz_9&list=exampleList&index=2")
let secondEntry = report403("https://www.youtube.com/watch?v=ZyX987aBc_1&list=exampleList&index=3")
check(playlistEntry.details.components(separatedBy: "\n") == ["www.youtube.com — 403 от сайта",
      "https://www.youtube.com/watch?v=AbC123xYz_9", "unable to download video data: HTTP Error 403: Forbidden"],
      "a 403 report contains the failed video link and the server error")
check(secondEntry.details.contains("watch?v=ZyX987aBc_1") && secondEntry.cause != playlistEntry.cause,
      "different playlist entries have independent report limits")
check(report403("https://youtu.be/AbC123xYz_9?si=example").details.contains("\nhttps://www.youtube.com/watch?v=AbC123xYz_9\n"),
      "a short link identifies the same video")
check(report403("https://www.youtube.com/playlist?list=exampleList").details.contains("/playlist?list=exampleList"),
      "a failure to read the playlist itself keeps its ID")
let otherSite = report403("https://test:secret@media.example/watch?video_id=CaseSensitive&token=secret#secret")
check(otherSite.details.contains("\nhttps://media.example/watch?video_id=CaseSensitive\n") && !otherSite.details.contains("secret"),
      "a non-YouTube report keeps the video ID and omits credentials")
let sameVideo = report403("https://youtu.be/AbC123xYz_9?si=share-id").cause
check(playlistEntry.cause == sameVideo, "short and playlist links share one video's limit")
check(report403("https://media.example/watch?episode=38&utm_source=test").cause == report403("https://media.example/watch?episode=38").cause &&
      report403("https://media.example/watch?episode=39").cause != report403("https://media.example/watch?episode=38").cause,
      "site-specific video IDs are distinct and tracking parameters do not reset the cap")

func testReportLimit() {
    let suite = "Scorpena.test.diagnostic-reports." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let oldKey = "www.youtube.com|403 от сайта|unable to download video data"
    defaults.set([oldKey: 10.0], forKey: "diagnosticReportSentAt")
    defaults.set(["старый отчёт": "legacy message"], forKey: "diagnosticPendingReports")
    var box = DiagnosticReporter.Outbox(from: defaults)
    check(box.pending.values.contains("legacy message"), "previously queued reports survive the update")
    box.confirm("старый отчёт", at: 20)
    for i in 1...4 {
        box.enqueue(.repeatedFailures, downloadCause: sameVideo, at: 30, message: "attempt \(i)")
    }
    check(Set(box.pending.values) == ["attempt 1", "attempt 2", "attempt 3"], "three offline attempts are kept, the fourth is suppressed")
    box.save(to: defaults)
    box = DiagnosticReporter.Outbox(from: UserDefaults(suiteName: suite)!)
    let first = box.pending.first { $0.value == "attempt 2" }!.key
    box.confirm(first, at: 40)
    box.enqueue(.repeatedFailures, downloadCause: sameVideo, at: 41, message: "retry while two are still pending")
    check(Set(box.pending.values) == ["attempt 1", "attempt 3"], "confirmed and pending reports share the same limit")
    for key in Array(box.pending.keys) { box.confirm(key, at: 50) }
    box.save(to: defaults)
    box = DiagnosticReporter.Outbox(from: UserDefaults(suiteName: suite)!)
    let later: TimeInterval = 10 * 24 * 3600
    box.enqueue(.repeatedFailures, downloadCause: sameVideo, at: later, message: "after restart")
    check(box.pending.isEmpty, "delivery acknowledgements persist and the download limit does not expire")
    let otherError = DiagnosticReporter.downloadFailureReport(category: "не нашёлся формат", source: "https://youtu.be/AbC123xYz_9", log: "")
    box.enqueue(.repeatedFailures, downloadCause: otherError.cause, at: later, message: "other error")
    box.enqueue(.repeatedFailures, downloadCause: secondEntry.cause, at: later, message: "other video")
    check(Set(box.pending.values) == ["other error", "other video"], "both another error and another video can be reported immediately")
    box.enqueue(.crash, downloadCause: nil, at: later, message: "crash")
    box.confirm(DiagnosticReporter.Kind.crash.rawValue, at: later)
    box.enqueue(.crash, downloadCause: nil, at: later + 1, message: "too soon")
    box.enqueue(.crash, downloadCause: nil, at: later + 21 * 3600, message: "new crash")
    check(box.pending.values.contains("new crash") && !box.pending.values.contains("too soon"), "system diagnostics keep their original cooldown")
}
testReportLimit()
check(DownloadManager.siteName("https://fakevimeo.com/1") == "fakevimeo.com", "lookalike domains keep their own name")
check(DownloadIssue.classify("ERROR: [generic] HTTP Error 429: Too Many Requests", link: "")?.text.contains("подождать") == true, "429 asks to wait")
check(DownloadIssue.classify("[generic] URL could be a direct video link\\nERROR: Postprocessing: No space left on device", link: "")?.text.contains("места на диске") == true, "a disk error takes precedence over media detection")
check(DownloadIssue.classify("ERROR: timed out\\nERROR: Private video", link: "")?.text == "Это закрытое видео.", "the last failure supplies the reason")
check(DownloadIssue.classify("ERROR: The uploader has not made this video available in your country", link: "")?.text.contains("VPN") == true, "general VPN advice when no list is known")
check(DownloadIssue.liveIssue(in: "SCORPENA_LIVE|is_upcoming|1999999999", failed: false)?.date?.timeIntervalSince1970 == 1999999999, "start time comes from the site")
check(DownloadIssue.liveIssue(in: "SCORPENA_LIVE|is_upcoming|NA", failed: false)?.date == nil && DownloadIssue.liveIssue(in: "SCORPENA_LIVE|is_upcoming|NA", failed: false) != nil, "upcoming stream without a timestamp")
check(DownloadIssue.liveIssue(in: "SCORPENA_LIVE|is_live|NA", failed: false)?.text.contains("ещё идёт") == true, "ongoing stream")
check(DownloadIssue.liveIssue(in: "SCORPENA_LIVE|post_live|NA", failed: true)?.text.contains("готовит запись") == true, "archive is being processed")
check(DownloadIssue.liveIssue(in: "SCORPENA_LIVE|was_live|NA", failed: true) == nil, "published recordings are ordinary videos")
check(ContentView.isCheckable("https://example.invalid/"), "unknown homepages can contain a video")
check(!DownloadManager.isAuthWall("available only for viewers in france"), "country restrictions do not imply sign-in")
check(ClipSection.parse("inf") == nil && ClipSection.parse("1:99") == nil, "invalid or infinite clip times are rejected")

print(failures == 0 ? "ALL OK" : "FAILURES: \(failures)")
exit(failures == 0 ? 0 : 1)
