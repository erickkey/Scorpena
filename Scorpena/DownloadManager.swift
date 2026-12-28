import Foundation
import Combine
import AVFoundation

/// Runs the external command-line jobs the app needs: a `yt-dlp` download and the
/// `ffmpeg` conversion that can follow it. Only one job runs at a time.
final class DownloadManager: ObservableObject {

    enum Phase: Equatable {
        case idle
        case running
        case finished
        case cancelled
        case awaitingFolder
        case paused                                      // stopped by the user, can be resumed
        case failed(String)
    }

    struct PreparedFile: Codable {
        let directory: String
        let name: String
        let conversionFailed: Bool
        var missingAudio: Bool? // earlier saved queues only had a yes/no result
        var audioCheck: DownloadAudio.Check?
        // Set only during delivery or while the source disk is offline.
        var saveTo: String?
        var sourceVolume: String?

        func url(in root: URL) -> URL? {
            guard directory.hasPrefix("ready-"), UUID(uuidString: String(directory.dropFirst(6))) != nil,
                  !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
            return root.appendingPathComponent(directory, isDirectory: true).appendingPathComponent(name)
        }
    }

    private(set) var preparedFile: PreparedFile?
    private var delivery: Task<Void, Never>?
    private var sourceVolume: String?
    var waitingForDisk: Bool { needsFolder && preparedFile?.saveTo != nil }
    /// Queried on the main thread. A returning disk may hold many waiting files.
    var canResumeDelivery: (() -> Bool)?

    private enum CompletionStatus {
        case done, audio(String), converted, original

        var text: String {
            switch self {
            case .done: return tr("Готово ✅")
            case .audio(let format): return trf("Готово ✅ (%@)", format)
            case .converted: return tr("Готово ✅ (перекодировано в H.264)")
            case .original: return tr("Скачано, но не в H.264")
            }
        }
    }
    private var completionStatus = CompletionStatus.done
    private var completedDuration: TimeInterval?
    private var completedSize: Int64?
    private var completionLine: String {
        var line = completionStatus.text
        if let completedDuration { line += " · " + Self.formatDuration(completedDuration) }
        if let completedSize { line += " · " + ContentView.formatBytes(completedSize) }
        return line
    }
    private var workspaceID: UUID?
    private var workRoot = DownloadManager.partialDir
    private(set) var receivedBytes: Int64 = 0

    static func workDirectory(destination: URL, workspaceID: UUID?) -> URL {
        guard let workspaceID else { return partialDir }
        return destination.appendingPathComponent(".Scorpena-" + workspaceID.uuidString, isDirectory: true)
    }

    private enum Job {
        case download
        case alternateAudio
        case muxAudio
        case localClip
        case transcode(reencode: Bool, resizing: Bool, hdr: Bool)

        var isAudioRecovery: Bool {
            switch self {
            case .alternateAudio, .muxAudio: return true
            default: return false
            }
        }

        var isPostprocessing: Bool {
            if case .download = self { return false }
            if case .localClip = self { return false }
            return true
        }

        var label: String {
            switch self {
            case .download, .alternateAudio: return "yt-dlp"
            case .transcode, .muxAudio, .localClip: return "ffmpeg"
            }
        }
    }

    // MARK: Published state (mutated on the main queue only)

    /// Only the main window's engine remembers an unfinished download across
    /// launches; the extra engines the queue starts for parallel downloads don't.
    var tracksUnfinished = true
    private var lastRequest: UnfinishedDownload?

    @Published private(set) var phase: Phase = .idle {
        didSet {
            // A finished, failed or cancelled download is nothing to resume later.
            switch phase {
            case .finished, .failed, .cancelled:
                if tracksUnfinished && !isLocalExport { UnfinishedDownload.clear() }
                removeEmptyStaging()
            case .paused:
                // A resumed job reuses temp/*.part but creates a new ready directory.
                removeEmptyStaging()
            default: break
            }
        }
    }
    /// True while a download (not a conversion) is at the stage where pausing is safe.
    @Published private(set) var canPause = false
    @Published private(set) var progress: Double = 0          // 0.0 ... 1.0
    @Published private(set) var indeterminate = false
    @Published private(set) var statusLine: String = ""
    @Published private(set) var log: String = ""

    @Published private(set) var ytDlpPath: String?
    @Published private(set) var ffmpegPath: String?

    @Published private(set) var isCheckingToolUpdate = false
    @Published private(set) var toolUpdateCheckStatus: String?
    private var lastToolCheck: (outcome: ToolAutoUpdater.Outcome, seconds: Int)?
    @Published private(set) var ytDlpVersion: String?
    private var toolProgressTimer: Timer?

    /// Set when a download needs Safari cookies but the app lacks Full Disk Access.
    @Published private(set) var needsFullDiskAccess = false

    /// The finished video file (for "Показать файл"). Nil until a download completes.
    @Published private(set) var lastDownloadedFile: URL?

    // Quality probe.
    @Published private(set) var isProbing = false
    @Published private(set) var probedTitle: String?
    @Published private(set) var probedDuration: Double?                  // seconds, from the quality check
    @Published private(set) var availableHeights: [Int] = []      // sorted high → low
    @Published private(set) var approxSizeByHeight: [Int: Int64] = [:]   // bytes, video+audio combined
    @Published private(set) var silentSizeByHeight: [Int: Int64] = [:]
    @Published private(set) var approxAudioBytes: Int64?                 // bytes, mp3 320kbps estimate

    /// True while downloading a fragmented (DASH/HLS) stream.
    @Published private(set) var fragmentedDownload = false
    /// True when the current download is from a site that serves video in many
    /// tiny slow fragments (Vimeo). Used only to show an explanatory note.
    @Published private(set) var slowFragmentedSite = false

    private enum CookieSource: Equatable {
        case none
        case browser(String)

        var ytDlpArgs: [String] {
            switch self {
            case .none: return []
            case .browser(let b): return ["--cookies-from-browser", DownloadManager.cookiesBrowserArg(for: b)]
            }
        }
        var describe: String {
            switch self {
            case .none: return tr("без входа")
            case .browser(let b): return trf("cookies из %@", b.capitalized)
            }
        }
        var storageKey: String {
            switch self {
            case .none: return ""
            case .browser(let b): return "browser:\(b)"
            }
        }
        static func fromStorage(_ s: String) -> CookieSource? {
            if s.hasPrefix("browser:") { return .browser(String(s.dropFirst(8))) }
            return nil
        }
    }

    private var process: Process?
    private var currentJob: Job = .download
    private var lineBuffer = Data()

    private var lastDestination: URL?          // folder of the current/last download
    private var stagingDir: URL?               // where the finished file waits until it is moved to lastDestination
    private var transcodeInput: URL?           // original file being replaced
    private var transcodeOutput: URL?          // ffmpeg's temp output
    private var transcodeDuration: Double?     // seconds, for progress

    // Auto cookie-fallback state for the current download request.
    private(set) var pendingURL = ""
    private var localSource: LocalVideo?
    var isLocalExport: Bool { localSource != nil }
    private(set) var issue: DownloadIssue?
    private var lastAuthReason = ""
    private var pendingMaxHeight: Int?
    private var pendingExactHeight = false
    private var pendingPlaylistLimit = false
    private var sourceAdvertisesHDR = false
    private var audioSource = DownloadAudio()
    private var savedVideo: (file: URL, status: CompletionStatus, conversionFailed: Bool, check: DownloadAudio.Check)?
    private var audioWorkDir: URL?
    private var pendingAudioOnly = false
    private var pendingStripAudio = false
    private var pendingVideoFormat: VideoFormat = .mp4
    private var pendingAudioFormat: AudioFormat = .mp3
    var pendingSection: ClipSection?

    // One bar for the whole job, from the first byte to the finished file. yt-dlp counts every
    // stream (video, then sound) from 0 to 100 on its own, and the re-encoding counts again, so the
    // job is laid out on one scale: the streams share the first 80%, joining takes the next 10%,
    // and the 10% left is for the re-encoding to H.264 when one is needed.
    private var streamIndex = -1
    private var streamsExpected = 1
    private let prepBand = 0.08         // the first part of the bar belongs to the preparation (it creeps there)
    private let downloadBand = 0.8
    private var transcodeFraction = 0.0
    private var expectedBytes: Double?          // the whole file's size from the quality check, if it was made
    private var streamApprox: [Bool] = []       // yt-dlp wrote «~» (a guess) instead of a size
    private var streamSizes: [Double] = []      // bytes of each stream, as yt-dlp reports them
    /// How many downloads share the speed limit right now (set by the queue).
    var speedShare: (DownloadManager) -> Int = { _ in 1 }
    /// Playlist videos are recorded in the history as one playlist entry, not one by one.
    var recordsHistory = true
    private var pendingSpeedLimit = 0
    private var userPaused = false
    private var runningSpeedLimit = 0          // limit the current yt-dlp process was started with
    private var resumeAfterPause = false       // a "pause" that is really a restart (new speed limit)
    private var restartStartTime: Date?
    private var silentRestart = false          // the restart for a new speed limit: nothing on screen starts over
    private var restartTicker: Timer?          // keeps the figure creeping while yt-dlp starts up again
    private var statusShownAt = Date.distantPast
    private var speedApplyWork: DispatchWorkItem?
    private(set) var downloadStartTime: Date?
    private var cookieQueue: [CookieSource] = []
    /// YouTube refuses with its bot check even for signed-in cookies on some connections: as the very last try the
    /// download asks through another of its player clients, which does not need the checks (it gives fewer, lower formats).
    private var altYouTubeClient = false
    private var triedAltYouTubeClient = false
    /// A failure that looks like an old yt-dlp triggers one forced update per download, then the download starts over.
    private var triedRepairUpdate = false
    private var retriedClip = false
    typealias UpdateCheck = (String, String?, @escaping (ToolAutoUpdater.Outcome) -> Void) -> Void
    private let checkAfterForbidden: UpdateCheck
    private var forbiddenResponses = 0
    private var forbiddenUpdate: ToolAutoUpdater.Outcome?
    private var cancelRequested = false
    private var currentCookieSource: CookieSource = .none
    private var downloadAttempt = 0
    private var sawSafariPermissionBlock = false
    private var attemptLog = ""

    private let lastCookieKey = "lastCookieSource"

    private var chimePlayer: AVAudioPlayer?
    private var probeTimer: Timer?

    private let ytDlpKey = "ytDlpPath"
    private let ffmpegKey = "ffmpegPath"

    private var isResuming = false
    private var resumeProgress: Double = 0
    private var restartID = UUID()
    private var stoppedForRestart = false
    private var languageWatcher: AnyCancellable?

    init(sharingToolsWith owner: DownloadManager? = nil,
         checkAfterForbidden: @escaping UpdateCheck = ToolAutoUpdater.shared.checkAfterForbidden) {
        self.checkAfterForbidden = checkAfterForbidden
        if let owner, owner.toolsReady {
            // Restoring a batch of completed files must not spawn a tool per card.
            ytDlpPath = owner.ytDlpPath
            ffmpegPath = owner.ffmpegPath
            ytDlpVersion = owner.ytDlpVersion
        } else {
            refreshTools()
        }
        // Whatever error or «cancelled» note is on screen was worded in the old language: it is put into
        // the new one when it is a plain text, and goes away when it cannot be (it has numbers in it).
        languageWatcher = LanguageSettings.shared.$language.dropFirst().sink { [weak self] _ in
            // `@Published` announces before the new value is in: look again a moment later.
            DispatchQueue.main.async { self?.languageChanged() }
        }
    }

    private func languageChanged() {
        if let result = lastToolCheck {
            toolUpdateCheckStatus = Self.toolResultText(result.outcome, seconds: result.seconds)
        }
        switch phase {
        case .finished:
            statusLine = completionLine
        case .failed(let message):
            if let again = issue?.text ?? retranslated(message) {
                phase = .failed(again)
                statusLine = retranslated(statusLine) ?? statusLine
            } else {
                statusLine = retranslated(statusLine) ?? statusLine
            }
        case .cancelled:
            statusLine = retranslated(statusLine) ?? ""
        default: break
        }
    }

    var isRunning: Bool { phase == .running }
    var needsFolder: Bool { phase == .awaitingFolder }
    var isPaused: Bool { phase == .paused }
    /// Whether this download can be paused at all (a cut-out clip cannot).
    var pausable: Bool { pendingSection == nil }
    var toolsReady: Bool { ytDlpPath != nil && ffmpegPath != nil }

    // MARK: Tool discovery

    func refreshTools() {
        let defaults = UserDefaults.standard
        ytDlpPath = ToolLocator.find("yt-dlp", userOverride: defaults.string(forKey: ytDlpKey))
        ffmpegPath = ToolLocator.find("ffmpeg", userOverride: defaults.string(forKey: ffmpegKey))
        refreshYtDlpVersion()
        CookiePreflight.runOnceInBackground()
    }

    func refreshYtDlpVersion() {
        guard let ytDlp = ytDlpPath else { ytDlpVersion = nil; return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let version = Self.captureOutput(ytDlp, ["--version"])?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { self?.ytDlpVersion = (version?.isEmpty == false) ? version : nil }
        }
    }

    /// Quietly brings the bundled yt-dlp up to the latest stable release (at
    /// most once a day, with a backup and rollback — see ToolAutoUpdater).
    /// Waits a few seconds so it never competes with the launch sequence.
    func autoUpdateToolsIfDue() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, !self.isRunning, !self.isProbing else { return }
            ToolAutoUpdater.shared.runIfDue(ytDlp: self.ytDlpPath, knownVersion: self.ytDlpVersion) { [weak self] in
                self?.lastToolCheck = nil
                self?.toolUpdateCheckStatus = nil
                self?.refreshYtDlpVersion()
            }
        }
    }

    func cancel() {
        guard isRunning || isPaused else { return }
        if let delivery {
            delivery.cancel()
            return
        }
        cancelRequested = true
        if let audioScan, audioScan.isRunning { audioScan.terminate() }
        audioScan = nil
        userPaused = false
        resumeAfterPause = false
        silentRestart = false
        canPause = false
        if let process {
            if process.isRunning { process.terminate() }
        } else {
            // Probing the file or waiting for the updater. No process will call finish().
            finishCancellation()
        }
    }

    private func finishCancellation() {
        canPause = false
        indeterminate = false
        cookieQueue.removeAll()
        if let tmp = transcodeOutput {
            try? FileManager.default.removeItem(at: tmp)
            transcodeOutput = nil
        }
        statusLine = tr("Отменено")
        phase = .cancelled
    }

    /// Called when the speed slider moves. yt-dlp can't change its limit while
    /// running, so the download is restarted from its partial file with the new
    /// one (after a short pause, so dragging the slider doesn't restart it each step).
    func speedLimitChanged() {
        speedApplyWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.applySpeedLimitIfNeeded() }
        speedApplyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// The chosen limit (in kilobits per second), split equally between the downloads running at once.
    private var effectiveSpeedLimit: Int {
        let total = SpeedLimit.current * 1000
        guard total > 0 else { return 0 }
        return max(100, total / max(1, speedShare(self)))
    }

    private func applySpeedLimitIfNeeded() {
        guard isRunning, canPause, case .download = currentJob,
              effectiveSpeedLimit != runningSpeedLimit else { return }
        restartStartTime = downloadStartTime
        silentRestart = true
        userPaused = true
        resumeAfterPause = true
        process?.terminate()
    }

    /// Stops yt-dlp but keeps the partly downloaded file; `resume` continues it.
    func pause() {
        guard isRunning, canPause, case .download = currentJob else { return }
        userPaused = true
        process?.terminate()
    }

    /// Brings back a download that was paused when the app closed: it shows as
    /// paused and nothing runs until «Продолжить».
    func restorePaused(_ saved: UnfinishedDownload) {
        guard !isRunning, !isPaused else { return }
        lastRequest = saved
        restartID = saved.restartID ?? UUID()
        workspaceID = saved.workspaceID
        workRoot = Self.workDirectory(destination: URL(fileURLWithPath: saved.destination), workspaceID: workspaceID)
        receivedBytes = 0
        progress = 0
        statusLine = tr("Пауза: нажми «Продолжить»")
        phase = .paused
    }

    func resume() {
        guard isPaused, let saved = lastRequest ?? UnfinishedDownload.saved else { return }
        resume(saved)
    }

    /// Runs the same request again; yt-dlp picks up the partial file.
    func resume(_ saved: UnfinishedDownload) {
        guard !isRunning else { return }
        start(urlString: saved.url,
              destination: URL(fileURLWithPath: saved.destination, isDirectory: true),
              maxHeight: saved.maxHeight,
              audioOnly: saved.audioOnly,
              stripAudio: saved.stripAudio,
              videoFormat: VideoFormat(rawValue: saved.videoFormat) ?? .mp4,
              audioFormat: AudioFormat(rawValue: saved.audioFormat) ?? .mp3,
              section: saved.section, exactHeight: saved.exactHeight == true, playlistLimit: saved.playlistLimit == true,
              workspaceID: saved.workspaceID, restartID: saved.restartID, resuming: true)
    }

    // MARK: Quality probe

    /// Which probe's answer is still wanted: a new link (or a new probe) makes the earlier one stale.
    private var probeToken = UUID()

    func resetProbe() {
        if isProbing {
            // The link changed while a check was running: its answer is no longer wanted.
            probeToken = UUID()
            probeTimer?.invalidate()
            probeTimer = nil
            isProbing = false
        }
        if !isRunning { needsFullDiskAccess = false }
        if probedTitle != nil || !availableHeights.isEmpty {
            probedTitle = nil
            availableHeights = []
            approxSizeByHeight = [:]
            silentSizeByHeight = [:]
            approxAudioBytes = nil
            probedDuration = nil
        }
    }

    func selectedHeight(_ height: Int) -> Int? {
        availableHeights.contains(height) && height > 0 ? height : nil
    }

    /// Asks yt-dlp which resolutions this URL actually has, and publishes them.
    /// Users often paste/type a link with no scheme ("www.site.com/…" or
    /// bare "site.com/…", the way a browser's address bar accepts it) —
    /// yt-dlp needs an actual http(s) URL, so fill one in if it's missing.
    static func normalizedURLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return trimmed }
        return "https://" + trimmed
    }

    func probeQuality(urlString: String, onPreview: ((ProgressivePreview?) -> Void)? = nil) {
        guard !isProbing else { return }
        let url = Self.normalizedURLString(urlString)
        guard !url.isEmpty, let ytDlp = ytDlpPath else { return }

        if ToolLocator.isBundled(ytDlp), let dir = ToolLocator.bundledBinDirectory {
            Self.clearQuarantine(dir)
        }

        // Asked about a short while ago: the answer is already known.
        let known = ProbeCache.lookup(url)
        if let known {
            probedTitle = known.title
            availableHeights = known.heights
            approxSizeByHeight = Dictionary(uniqueKeysWithValues: known.sizes.compactMap { pair in Int(pair.key).map { ($0, pair.value) } })
            silentSizeByHeight = Dictionary(uniqueKeysWithValues: (known.silentSizes ?? [:]).compactMap { pair in Int(pair.key).map { ($0, pair.value) } })
            approxAudioBytes = known.duration.map { Int64($0 * 40_000) }
            probedDuration = known.duration
            // A playing URL can expire; only the quality information is cached.
            if onPreview == nil { return }
        }

        isProbing = true
        let token = UUID()
        probeToken = token
        if known == nil {
            probedTitle = nil
            availableHeights = []
            approxSizeByHeight = [:]
            silentSizeByHeight = [:]
            approxAudioBytes = nil
            probedDuration = nil
        }

        // What the check finds lives in memory and shows only in the quality choice (its own spinner
        // says it is looking) — the status line is for the download.
        probeTimer?.invalidate()
        probeTimer = nil

        let lastGood = CookieSource.fromStorage(
            UserDefaults.standard.string(forKey: lastCookieKey) ?? "")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = ProbeOutcome(wantsPreview: onPreview != nil)
            var result = Self.runProbe(ytDlp: ytDlp, url: url, cookieArgs: [], outcome: outcome)
            if result == nil, outcome.sawAuthWall, let lastGood, case .browser = lastGood {
                result = Self.runProbe(ytDlp: ytDlp, url: url, cookieArgs: lastGood.ytDlpArgs, outcome: outcome)
            }
            DispatchQueue.main.async {
                guard let self, self.probeToken == token else { return }
                self.probeTimer?.invalidate()
                self.probeTimer = nil
                self.isProbing = false
                if let (title, sizes, duration) = result, !sizes.heights.isEmpty {
                    self.probedTitle = title
                    self.availableHeights = sizes.heights
                    self.approxSizeByHeight = sizes.withAudio
                    self.silentSizeByHeight = sizes.withoutAudio
                    self.approxAudioBytes = duration.map { Int64($0 * 40_000) }   // 320 kbps ≈ 40 KB/s
                    self.probedDuration = duration
                    ProbeCache.store(url, title: title, heights: sizes.heights, sizes: sizes.withAudio,
                                     duration: duration, silentSizes: sizes.withoutAudio)
                }
                onPreview?(outcome.preview)
            }
        }
    }

    /// PATH for yt-dlp's child processes: the tools bundled in the app, then the
    /// system's own. Nothing else is looked at on purpose — the app must work on
    /// a Mac that has nothing installed, and a stray deno/node on the developer's
    /// machine would otherwise hide a missing bundled one.
    static func toolSearchPath(ytDlp: String, extraFirst: [String] = []) -> String {
        var dirs = extraFirst
        if ToolLocator.isBundled(ytDlp), let bin = ToolLocator.bundledBinDirectory {
            dirs.append(bin)
        }
        dirs += ["/usr/bin", "/bin"]
        return dirs.joined(separator: ":")
    }

    /// YouTube needs a JavaScript engine to solve its signature/"n"
    /// challenges (yt-dlp ships the solver scripts but not an engine), so
    /// point yt-dlp at the deno bundled next to it.
    /// Cookie choices to try, in order, when asking a site about a video
    /// without downloading it: none first, then the browser that worked last,
    /// then the ones the first-launch check found signed in.
    static func metadataCookieArgs(trySafari: Bool = false) -> [[String]] {
        var sets: [[String]] = [[]]
        func add(_ source: CookieSource) {
            guard case .browser = source, !sets.contains(source.ytDlpArgs) else { return }
            sets.append(source.ytDlpArgs)
        }
        if let good = CookieSource.fromStorage(UserDefaults.standard.string(forKey: "lastCookieSource") ?? "") {
            add(good)
        }
        for browser in CookiePreflight.rankedBrowsers { add(.browser(browser)) }
        if trySafari, installedCookieBrowsers().contains("safari") { add(.browser("safari")) }
        return sets
    }

    static func jsRuntimeArgs() -> [String] {
        guard let bin = ToolLocator.bundledBinDirectory else { return [] }
        let deno = bin + "/deno"
        return FileManager.default.isExecutableFile(atPath: deno) ? ["--js-runtimes", "deno:\(deno)"] : []
    }

    /// Whether a failed check was stopped by a sign-in wall (only then is disk access worth asking for).
    private final class ProbeOutcome {
        let wantsPreview: Bool
        var sawAuthWall = false
        var preview: ProgressivePreview?

        init(wantsPreview: Bool) { self.wantsPreview = wantsPreview }
    }

    private static func runProbe(ytDlp: String, url: String, cookieArgs: [String], outcome: ProbeOutcome? = nil)
        -> (title: String, sizes: VideoStreamSelection.Sizes, duration: Double?)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ytDlp)
        p.arguments = ["-J", "--no-warnings", "--no-playlist", "--no-progress"] + VideoStreamSelection.sortArguments
            + jsRuntimeArgs() + cookieArgs + [url]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = toolSearchPath(ytDlp: ytDlp)
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        // Drain both streams while the tool runs. A long stderr must not stall the quality check.
        let err = Pipe()
        p.standardError = err

        guard (try? p.run()) != nil else { return nil }
        let errors = DispatchGroup()
        let errorData = ProbeErrors()
        errors.enter()
        DispatchQueue.global(qos: .utility).async {
            errorData.data = err.fileHandleForReading.readDataToEndOfFile()
            errors.leave()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        errors.wait()

        guard p.terminationStatus == 0,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            let text = String(data: errorData.data, encoding: .utf8)?.lowercased() ?? ""
            if isAuthWall(text) { outcome?.sawAuthWall = true }
            return nil
        }

        let title = (json["title"] as? String) ?? tr("видео")
        if cookieArgs.isEmpty, let outcome, outcome.wantsPreview {
            outcome.preview = ProgressivePreview.select(from: json, title: title)
        }
        let duration = (json["duration"] as? NSNumber)?.doubleValue
        return (title, VideoStreamSelection.sizes(formats: json["formats"] as? [[String: Any]] ?? [json], duration: duration), duration)
    }

    private final class ProbeErrors { var data = Data() }

    static func safariCookiesBlocked(in log: String, cookieArgs: [String]) -> Bool {
        guard let flag = cookieArgs.firstIndex(of: "--cookies-from-browser"), flag + 1 < cookieArgs.count,
              cookieArgs[flag + 1].split(separator: ":").first == "safari" else { return false }
        return log.lowercased().split(whereSeparator: \.isNewline).contains { line in
            line.contains("cookie") && (line.contains("operation not permitted") || line.contains("permission denied"))
        }
    }

    static func browserCookiesFailed(in log: String, cookieArgs: [String]) -> Bool {
        guard cookieArgs.contains("--cookies-from-browser") else { return false }
        return log.lowercased().split(whereSeparator: \.isNewline).contains { line in
            line.contains("cookie") && (line.contains("operation not permitted") || line.contains("permission denied")
                || line.contains("could not find") || line.contains("could not copy") || line.contains("failed to load"))
        }
    }

    // MARK: Updating the bundled yt-dlp

    /// "Проверить сейчас": checks for a newer stable yt-dlp and installs it
    /// right away (with the same self-check and rollback as the daily automatic update).
    func checkAndUpdateTools() {
        guard !isRunning, !isCheckingToolUpdate else { return }
        guard let ytDlp = ytDlpPath, ToolLocator.isBundled(ytDlp) else { return }
        isCheckingToolUpdate = true
        let start = Date()
        lastToolCheck = nil
        var shownStage = ToolAutoUpdater.Stage.checking
        toolUpdateCheckStatus = Self.toolProgressText(shownStage, since: start)

        // Every step stays on screen long enough to be read: a step that
        // finishes instantly still keeps its line for `minStageDisplay`
        // before the next one (or the result) replaces it. The real work
        // carries on in the background meanwhile.
        var freeAt = Date().addingTimeInterval(Self.minStageDisplay)
        func present(holdFor hold: TimeInterval, _ apply: @escaping () -> Void) {
            let delay = max(0, freeAt.timeIntervalSinceNow)
            freeAt = Date().addingTimeInterval(delay + hold)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: apply)
        }

        toolProgressTimer?.invalidate()
        toolProgressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.toolUpdateCheckStatus = Self.toolProgressText(shownStage, since: start)
        }

        ToolAutoUpdater.shared.updateNow(ytDlp: ytDlp, knownVersion: ytDlpVersion, onStage: { [weak self] newStage in
            present(holdFor: Self.minStageDisplay) {
                shownStage = newStage
                self?.toolUpdateCheckStatus = Self.toolProgressText(newStage, since: start)
            }
        }, completion: { [weak self] outcome in
            present(holdFor: 0) {
                guard let self else { return }
                self.toolProgressTimer?.invalidate()
                self.toolProgressTimer = nil
                self.isCheckingToolUpdate = false
                let seconds = Int(Date().timeIntervalSince(start).rounded())
                switch outcome {
                case .upToDate(let v), .updated(_, let v): self.ytDlpVersion = v
                default: break
                }
                self.lastToolCheck = (outcome, seconds)
                self.toolUpdateCheckStatus = Self.toolResultText(outcome, seconds: seconds)
            }
        })
    }

    static func toolResultText(_ outcome: ToolAutoUpdater.Outcome, seconds: Int) -> String {
        switch outcome {
        case .upToDate(let v): return trf("У тебя последняя версия (%@). Проверка заняла %d с.", v, seconds)
        case .updated(let from, let to): return trf("Обновлено: %@ → %@ ✅ (за %d с)", from, to, seconds)
        case .keptOld(let current, let rejected):
            return trf("Новая версия %@ не прошла проверку, оставил %@.", rejected, current)
        case .offline: return tr("Не получилось проверить обновление")
        case .failed: return tr("Не получилось установить обновление загрузчика")
        }
    }

    private static let minStageDisplay: TimeInterval = 3

    /// "Шаг 3 из 4 · Скачиваю и ставлю новую версию… · 12 с" (+ how long it usually takes).
    private static func toolProgressText(_ stage: ToolAutoUpdater.Stage, since start: Date) -> String {
        let what: String
        switch stage {
        case .checking:    what = tr("Проверяю на GitHub, вышла ли новая версия…")
        case .downloading: what = tr("Скачиваю новую версию (около 54 МБ) и сверяю контрольную сумму…")
        case .unpacking:   what = tr("Распаковываю новую версию рядом со старой…")
        case .verifying:   what = tr("Проверяю, что новая версия работает с YouTube, и только потом заменяю…")
        }
        let elapsed = Int(Date().timeIntervalSince(start))
        var text = trf("Шаг %d из 4 · %@", stage.rawValue, what) + " · " + trf("%d с", elapsed)
        if stage.rawValue >= ToolAutoUpdater.Stage.downloading.rawValue {
            text += "\n" + tr("Обычно занимает до минуты.")
        }
        return text
    }

    static func captureOutput(_ executablePath: String, _ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    static func fetchLatestYtDlpVersion() -> String? {
        guard let url = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("VideoDownloader-app", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        let semaphore = DispatchSemaphore(value: 0)
        var tag: String?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            defer { semaphore.signal() }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            tag = json["tag_name"] as? String
        }.resume()
        _ = semaphore.wait(timeout: .now() + 12)
        return tag
    }

    // MARK: Download job

    /// Downloads `urlString` into `destination` as an H.264 `.mp4`, doing
    /// everything automatically:
    ///  - tries without cookies first (fast path for public videos);
    ///  - if the video needs a login, retries with cookies from each installed
    ///    browser (Safari, Chrome, …);
    ///  - remembers the source that worked and tries it first next time;
    ///  - transcodes VP9/AV1 to H.264 after the download if needed.
    ///
    /// With `audioOnly`, downloads the audio track only and converts it to a
    /// 320 kbps MP3 instead (quality is ignored).
    func start(urlString: String,
               destination: URL,
               maxHeight: Int?,
               audioOnly: Bool = false,
               stripAudio: Bool = false,
               videoFormat: VideoFormat = .current,
               audioFormat: AudioFormat = .current,
               expectedBytes: Int64? = nil,
               section: ClipSection? = nil,
               exactHeight: Bool = false,
               playlistLimit: Bool = false,
               workspaceID: UUID? = nil, restartID: UUID? = nil, resuming: Bool = false,
               localVideo: LocalVideo? = nil) {

        guard !isRunning, !needsFolder else { return }
        let continuing = resuming && isPaused && lastRequest?.url == urlString && lastRequest?.destination == destination.path
        if !continuing { receivedBytes = 0 }
        resumeProgress = continuing ? progress : 0
        isResuming = resuming
        self.restartID = restartID ?? UUID()
        self.workspaceID = workspaceID
        workRoot = Self.workDirectory(destination: destination, workspaceID: workspaceID)
        preparedFile = nil
        issue = nil
        lastDownloadedFile = nil
        localSource = localVideo
        pendingURL = localVideo?.key ?? Self.normalizedURLString(urlString)
        lastAuthReason = ""
        needsFullDiskAccess = false
        if !silentRestart && !continuing { self.expectedBytes = expectedBytes.map(Double.init) }

        let url = pendingURL
        guard localVideo != nil || ContentView.isCheckable(urlString) else {
            phase = .failed(ContentView.linkHint(urlString)?.text ?? tr("Вставь ссылку на видео."))
            return
        }
        guard localVideo != nil || ytDlpPath != nil, ffmpegPath != nil else {
            phase = .failed(tr("Внутри программы не хватает файлов. Скачай Scorpena заново."))
            return
        }

        pendingURL = url
        pendingMaxHeight = maxHeight
        pendingExactHeight = exactHeight
        pendingPlaylistLimit = playlistLimit
        pendingAudioOnly = audioOnly
        pendingStripAudio = stripAudio
        savedVideo = nil
        pendingVideoFormat = videoFormat
        pendingAudioFormat = audioFormat
        pendingSection = section
        retriedClip = false
        forbiddenResponses = 0
        forbiddenUpdate = nil
        cancelRequested = false
        pendingSpeedLimit = effectiveSpeedLimit
        userPaused = false
        canPause = false
        let request = UnfinishedDownload(url: url, destination: destination.path, maxHeight: maxHeight,
                                         audioOnly: audioOnly, stripAudio: stripAudio,
                                         videoFormat: videoFormat.rawValue, audioFormat: audioFormat.rawValue,
                                         name: nil, section: section, exactHeight: exactHeight, playlistLimit: playlistLimit,
                                         workspaceID: workspaceID, restartID: self.restartID)
        lastRequest = request
        if tracksUnfinished && localVideo == nil { request.save() }
        downloadStartTime = Date()
        lastDestination = destination
        let staging = workRoot.appendingPathComponent("ready-\(UUID().uuidString)", isDirectory: true)
        do {
            if workspaceID != nil {
                // Never recreate an unplugged volume or follow a replaced work folder.
                guard FileManager.default.fileExists(atPath: destination.path),
                      (try? workRoot.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
                else { throw CocoaError(.fileWriteNoPermission) }
            }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            phase = .failed(tr("Не получилось записать временный файл."))
            return
        }
        stagingDir = staging
        sourceVolume = workspaceID == nil ? nil : (try? staging.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        audioWorkDir = staging.appendingPathComponent(".audio-" + UUID().uuidString, isDirectory: true)
        lastDownloadedFile = nil
        fragmentedDownload = false
        slowFragmentedSite = url.lowercased().contains("vimeo.")
        needsFullDiskAccess = false
        sawSafariPermissionBlock = false
        downloadAttempt = 0
        transcodeInput = nil
        transcodeOutput = nil
        transcodeDuration = nil

        if let localVideo {
            startLocalExport(localVideo)
        } else {
            buildCookieQueue()
            runNextDownloadAttempt()
        }
    }

    /// The ordered list of ways to ask the site (no cookies first, then the browsers), for a fresh start of a download.
    private func buildCookieQueue() {
        // Ordered list of things to try. Always start with no cookies — fast and
        // transparent for the vast majority of (public) videos. Only if that
        // fails do we reach for cookies, trying the browser that worked last
        // time first (skips retrying browsers that are known not to be logged in).
        var browsers: [CookieSource] = Self.installedCookieBrowsers().map { .browser($0) }
        // Browsers the first-launch check found signed in come before the rest.
        let ranked = CookiePreflight.rankedBrowsers
        browsers = browsers.enumerated().sorted { a, b in
            func rank(_ s: CookieSource) -> Int {
                if case .browser(let name) = s, let i = ranked.firstIndex(of: name) { return i }
                return ranked.count
            }
            let (ra, rb) = (rank(a.element), rank(b.element))
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
        if let good = CookieSource.fromStorage(UserDefaults.standard.string(forKey: lastCookieKey) ?? ""),
           browsers.contains(good) {
            browsers.removeAll { $0 == good }
            browsers.insert(good, at: 0)
        }
        cookieQueue = [.none] + browsers
        altYouTubeClient = false
        triedAltYouTubeClient = false
        triedRepairUpdate = false
    }

    private func retryCurrentDownload() {
        cookieQueue.insert(currentCookieSource, at: 0)
        runNextDownloadAttempt(retrying: true)
    }

    private var audioTemplate: String {
        let tag = pendingSection.map { " (" + tr("фрагмент") + " " + $0.fileTag + ")" } ?? ""
        return "%(title)s\(tag) (Scorpena video downloader).%(ext)s"
    }

    private func runNextDownloadAttempt(retrying: Bool = false) {
        guard !cookieQueue.isEmpty,
              let ytDlp = ytDlpPath,
              let ffmpeg = ffmpegPath,
              let audioWorkDir,
              let destination = lastDestination else { return }

        let source = cookieQueue.removeFirst()
        currentCookieSource = source
        stoppedForRestart = false
        sourceAdvertisesHDR = false
        audioSource = DownloadAudio()

        let ffmpegDir = (ffmpeg as NSString).deletingLastPathComponent

        // A whole download always resumes inside its own directory, even if a
        // different source uses the exact same filename and resolution.
        // A cut cannot resume. Isolate its intermediate files so an empty result
        // from an earlier attempt is never reused as a completed audio stream.
        let tempDir = pendingSection != nil ? audioWorkDir : partialsDirectory
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            phase = .failed(tr("Не получилось записать временный файл."))
            return
        }
        func outputArgs(_ template: String) -> [String] {
            ["-P", "home:" + (stagingDir ?? destination).path, "-P", "temp:" + tempDir.path, "-o", template]
        }

        runningSpeedLimit = pendingSpeedLimit
        var arguments: [String] = [
            "--newline",
            "--no-color",
            "--no-playlist",
            // A link to an ordinary file (an installer, an archive) comes back from yt-dlp as «unknown_video»:
            // stop before anything is downloaded.
            "--break-match-filters", DownloadIssue.fileFilter,
            "--ffmpeg-location", ffmpegDir,
            // Pull DASH/HLS fragments in parallel — big speed-up for Vimeo etc.
            // (With a speed limit, one at a time: yt-dlp applies the limit to each
            // parallel fragment, so five of them would run five times too fast.)
            "--concurrent-fragments", pendingSpeedLimit > 0 ? "1" : "5",
            // A dropped connection isn't an error: wait (1 → 20 s between tries)
            // and carry on from the partial file.
            "--retries", "60", "--fragment-retries", "60",
            "--retry-sleep", "http:exp=1:20", "--retry-sleep", "fragment:exp=1:20",
            "--socket-timeout", "20",
        ] + DownloadIssue.liveArguments + SpeedLimit.ytDlpArgs(kbit: pendingSpeedLimit) + Self.jsRuntimeArgs()
            + (altYouTubeClient ? ["--extractor-args", "youtube:player_client=android_vr"] : [])
        // A part of the video only: yt-dlp cuts it (exact to the frame — the edges are re-encoded).
        var clipTag = ""
        if let section = pendingSection, section.length > 0 {
            arguments += section.downloadArguments(url: pendingURL, withAudio: pendingAudioOnly || !pendingStripAudio,
                                                    audioOnly: pendingAudioOnly)
            clipTag = " (" + tr("фрагмент") + " " + section.fileTag + ")"
        }
        let tracks = DownloadAudio.preferredTracks(url: pendingURL, clip: pendingSection != nil)
        if pendingAudioOnly || !pendingStripAudio {
            arguments += ["--print", DownloadAudio.template]
        }
        if pendingAudioOnly {
            let selector = tracks.count > 1 ? (tracks + ["b"]).joined(separator: "/") : nil
            arguments += pendingAudioFormat.ytDlpArgs(selector: selector)
            // «Название (Scorpena video downloader).mp3»
            arguments += outputArgs(audioTemplate)
        } else {
            let selector = VideoStreamSelection.formatSelector(height: pendingMaxHeight, exact: pendingExactHeight,
                                                              stripAudio: pendingStripAudio, playlistLimit: pendingPlaylistLimit,
                                                              audio: tracks)
            arguments += VideoStreamSelection.sortArguments + ["-f", selector]
            arguments += ["--print", "before_dl:SCORPENA_RANGE|%(dynamic_range)s"]
            // Defer conversion until FFmpeg has inspected the downloaded video and its color metadata.
            let mergeFormat = pendingSection != nil || pendingVideoFormat == .mkv ? "mkv"
                : (pendingVideoFormat == .webm ? "webm/mkv" : "mp4/mkv")
            arguments += ["--merge-output-format", mergeFormat]
            // Keep the original timestamps until we can account for AAC priming below.
            if pendingSection == nil || pendingVideoFormat != .mkv {
                let remuxFormat = pendingVideoFormat == .mkv ? "mkv" : "mp4>mp4/mov>mov/webm>webm/mkv"
                arguments += ["--remux-video", remuxFormat]
            }
            // «1920x1080 Название (Scorpena video downloader).mp4»
            arguments += outputArgs("%(width&{}x|)s%(height&{} |)s%(title)s\(clipTag) (Scorpena video downloader).%(ext)s")
        }
        arguments += source.ytDlpArgs
        arguments.append(pendingURL)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Self.toolSearchPath(ytDlp: ytDlp, extraFirst: [ffmpegDir])

        // Only call it "нужен вход" on an actual retry (attempt > 0) — the very
        // first attempt is never announced as a login requirement, even if it
        // happens to use remembered cookies straight away.
        let startStatus = (downloadAttempt == 0)
            ? tr("Скачивание сейчас начнётся…")
            : (altYouTubeClient || retrying ? tr("Пробую ещё раз…")
                                : tr("Проверяю вход в браузере…"))

        run(executableURL: URL(fileURLWithPath: ytDlp),
            arguments: arguments,
            environment: env,
            job: .download,
            startStatus: startStatus,
            resetLog: downloadAttempt == 0)

        downloadAttempt += 1
    }

    /// Browsers whose cookies we can try. Safari is always present on macOS;
    /// the others only if their data folder exists.
    static func installedCookieBrowsers() -> [String] {
        let home = NSHomeDirectory()
        let fm = FileManager.default
        var out: [String] = ["safari"]
        if fm.fileExists(atPath: "\(home)/Library/Application Support/Google/Chrome") { out.append("chrome") }
        if fm.fileExists(atPath: "\(home)/Library/Application Support/Firefox/Profiles") { out.append("firefox") }
        if fm.fileExists(atPath: "\(home)/Library/Application Support/Yandex/YandexBrowser") { out.append("yandex") }
        return out
    }

    // MARK: Shared process runner

    private func run(executableURL: URL,
                     arguments: [String],
                     environment: [String: String],
                     job: Job,
                     startStatus: String,
                     resetLog: Bool = true) {

        currentJob = job
        // A restart only to change the speed limit looks like nothing at all: the bar, the figures and
        // the line stay where they were, and the first lines of the new run carry on from there.
        let silent = silentRestart && { if case .download = job { return true } else { return false } }()
        silentRestart = false
        if job.isPostprocessing { progress = max(progress, 0.9) }
        else if silent { streamIndex = -1 }
        else {
            progress = resumeProgress
            streamIndex = -1
            streamsExpected = 1
            streamSizes = []
            streamApprox = []
        }
        if !silent { resetSpeedSmoothing() }
        restartTicker?.invalidate()
        restartTicker = nil
        if silent { startRestartTicker() }
        indeterminate = false
        if !silent { statusLine = startStatus }
        statusShownAt = .distantPast
        if resetLog { log = "" } else { log += "\n— \(startStatus) —\n" }
        attemptLog = ""
        lineBuffer.removeAll(keepingCapacity: true)
        phase = .running

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment

        // The last lines from FFmpeg often arrive together with the exit notification.
        // Use one ordered stream and drain it before diagnosing or starting another attempt.
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let drained = DispatchGroup()
        drained.enter()
        output.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                drained.leave()
                return
            }
            DispatchQueue.main.async {
                guard let process, self?.process === process else { return }
                self?.consume(chunk)
            }
        }

        process.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            let reason = proc.terminationReason
            let complete = { [weak self] in
                guard self?.process === proc else { return }
                output.fileHandleForReading.readabilityHandler = nil
                self?.finish(status: status, reason: reason)
            }
            if reason == .exit {
                drained.notify(queue: .main, execute: complete)
                // A surviving child may keep its inherited pipe open.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: complete)
            } else {
                DispatchQueue.main.async(execute: complete)
            }
        }

        self.process = process

        // Binaries shipped inside the .app inherit the download quarantine flag on
        // the recipient's machine; clear it so Gatekeeper lets them execute.
        if ToolLocator.isBundled(executableURL.path),
           let binDir = ToolLocator.bundledBinDirectory {
            Self.clearQuarantine(binDir)
        }

        do {
            try process.run()
        } catch {
            let converter = job.label == "ffmpeg"
            if !isLocalExport {
                DiagnosticReporter.report(.toolBroken, details: executableURL.lastPathComponent + ": " + error.localizedDescription)
            }
            if job.isAudioRecovery { finishWithoutAudio() }
            else if converter, transcodeInput != nil { finalizeTranscode(ok: false) }
            else { phase = .failed(converter ? tr("Не получилось запустить конвертер") : tr("Не получилось запустить загрузчик")) }
            self.process = nil
        }
    }

    /// yt-dlp knows safari/chrome/firefox natively. Yandex Browser is a Chromium
    /// fork it doesn't list, so point the `chrome` reader at its profile directory.
    private static func cookiesBrowserArg(for browser: String) -> String {
        guard browser == "yandex" else { return browser }
        let profile = "\(NSHomeDirectory())/Library/Application Support/Yandex/YandexBrowser"
        return "chrome:\(profile)"
    }

    private static func clearQuarantine(_ path: String) {
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", path]
        xattr.standardOutput = Pipe()
        xattr.standardError = Pipe()
        try? xattr.run()
        xattr.waitUntilExit()
    }

    // MARK: Output parsing (main queue)

    private func consume(_ chunk: Data) {
        lineBuffer.append(chunk)

        while let newline = lineBuffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<newline)
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                handle(line: line)
            }
        }

        if lineBuffer.count > 64_000 {
            lineBuffer.removeAll(keepingCapacity: true)
        }
    }

    /// Where on the one scale of the job this stream's percent lies.
    private func overallProgress(streamPercent percent: Double) -> Double {
        let n = max(1, streamsExpected)
        let i = min(max(0, streamIndex), n - 1)
        // Video first and by far the biggest; the sound after it is a small part.
        let weights: [Double] = n == 1 ? [1] : (n == 2 ? [0.92, 0.08] : Array(repeating: 1 / Double(n), count: n))
        let before = weights[0..<i].reduce(0, +)
        return prepBand + (downloadBand - prepBand) * (before + weights[i] * min(max(percent / 100, 0), 1))
    }

    private static let sizeRegex = try! NSRegularExpression(pattern: #"of\s+~?\s*([\d.]+)\s*(GiB|MiB|KiB|B)\b"#)

    /// «of 507.20MiB» → bytes.
    static func parseSize(_ line: String) -> Double? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = sizeRegex.firstMatch(in: line, range: range),
              let number = Range(match.range(at: 1), in: line), let unit = Range(match.range(at: 2), in: line),
              let value = Double(line[number]) else { return nil }
        let factor: Double = ["GiB": 1_073_741_824, "MiB": 1_048_576, "KiB": 1024, "B": 1][String(line[unit])] ?? 1
        return value * factor
    }

    /// Confirmed size of the streams being downloaded, as reported by the downloader.
    private var knownTotalBytes: Double? {
        let n = max(1, streamsExpected)
        let known = streamSizes.filter { $0 > 0 }
        guard known.count >= n, !streamApprox.contains(true) else { return nil }
        return known.reduce(0, +)
    }

    /// yt-dlp needs a few seconds to start again after a new speed limit; the percent in the line
    /// keeps creeping on together with the bar (by 3% at most) until its own figures come back.
    private func startRestartTicker() {
        let base = progress
        restartTicker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self, self.isRunning else { timer.invalidate(); return }
            let next = min(base + 0.03, self.progress + 0.004)
            guard next > self.progress else { return }
            let before = Int(self.progress * 100)
            self.progress = next
            let after = Int(next * 100)
            if after != before { self.statusLine = self.statusLine.replacingOccurrences(of: "\(before)%", with: "\(after)%") }
        }
    }

    /// The size the quality check found for these choices (video and sound together), if it ran.
    func expectedSize(height: Int?, audioOnly: Bool, stripAudio: Bool = false) -> Int64? {
        // Sound only: what comes down is the site's own audio, not the finished mp3 — no guess of the final size.
        if audioOnly { return nil }
        guard let h = height ?? availableHeights.first else { return nil }
        return stripAudio ? silentSizeByHeight[h] : approxSizeByHeight[h]
    }

    private static let fragmentRegex = try! NSRegularExpression(pattern: #"\(frag (\d+)/(\d+)\)"#)

    /// «(frag 2/3)» → 2/3. For a stream cut into pieces yt-dlp's own percent is only a guess
    /// («100%» again and again while the pieces are still coming), the pieces counted are not.
    static func fragmentFraction(in line: String) -> Double? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = fragmentRegex.firstMatch(in: line, range: range),
              let a = Range(match.range(at: 1), in: line), let b = Range(match.range(at: 2), in: line),
              let done = Double(line[a]), let total = Double(line[b]), total > 0 else { return nil }
        return min(1, done / total)
    }

    func handle(line: String) {
        if line.hasPrefix(DownloadAudio.marker) {
            if case .download = currentJob { audioSource = DownloadAudio(line: line) }
            return
        }
        if case .localClip = currentJob {
            // The input path and container metadata never enter a report.
            if line.hasPrefix("out_time="), let t = Self.parseFFmpegTime(line),
               let duration = pendingSection?.length, duration > 0 {
                progress = max(progress, min(0.99, t / duration))
            }
            return
        }
        appendLog(line)
        if currentJob.isAudioRecovery { return }

        // yt-dlp can silently fall back to a full transfer when a range request
        // is refused. Offer the restart before continuing a large transfer.
        if case .download = currentJob, pendingSection == nil, !userPaused, !cancelRequested,
           line == "[download] Unable to resume", attemptLog.contains("[download] Resuming download at byte"),
           let process, process.isRunning {
            stoppedForRestart = true
            canPause = false
            process.terminate()
            return
        }
        if stoppedForRestart { return }

        if !slowFragmentedSite, line.lowercased().hasPrefix("[vimeo") {
            slowFragmentedSite = true
        }

        if case .transcode(let reencode, _, _) = currentJob {
            if let t = Self.parseFFmpegTime(line), let total = transcodeDuration, total > 0 {
                transcodeFraction = min(t / total, 1)
                progress = max(progress, 0.9 + 0.1 * transcodeFraction)
            }
            if reencode {
                statusLine = transcodeFraction > 0.01 ? trf("Перекодирую видео… %d%%", Int(transcodeFraction * 100)) : tr("Перекодирую видео…")
            }
            return
        }
        if line.hasPrefix("SCORPENA_RANGE|") {
            let range = line.dropFirst("SCORPENA_RANGE|".count).uppercased()
            sourceAdvertisesHDR = range.hasPrefix("HDR") || range == "HLG" || range == "DV"
            return
        }

        // How many streams will come down, and which one this is.
        if line.contains("Downloading"), line.contains("format(s):"),
           let ids = line.components(separatedBy: "format(s):").last?.trimmingCharacters(in: .whitespaces), !ids.isEmpty {
            streamsExpected = max(1, ids.split(separator: "+").count)
        }
        if line.hasPrefix("[download] Destination:") {
            streamIndex += 1
        } else if line.contains("has already been downloaded") {
            // A stream finished before (a resumed download): count it as done.
            streamIndex += 1
            progress = max(progress, overallProgress(streamPercent: 100))
        }

        if line.contains("Retrying") || line.contains("Got error") {
            if let cause = DownloadIssue.classify(line, link: pendingURL) { statusLine = cause.text }
            else { statusLine = tr("Повторяю попытку…") }
            return
        }

        // A clip comes down through ffmpeg, which reports «time=…» (how much of the clip is cut so far)
        // instead of yt-dlp's percent: that is what moves the bar. A clip cannot be paused: ffmpeg
        // has no way to carry on a cut from the middle.
        if let section = pendingSection, section.length > 0, case .download = currentJob,
           let cut = Self.parseFFmpegTime(line) {
            let fraction = min(max(cut / section.length, 0), 1)
            progress = max(progress, prepBand + (0.9 - prepBand) * fraction)
            if Date().timeIntervalSince(statusShownAt) >= 0.5 {
                statusLine = tr("Скачивание… ") + "\(Int(progress * 100))%"
                statusShownAt = Date()
            }
            return
        }

        if let percent = Self.parsePercent(line) {
            restartTicker?.invalidate()
            restartTicker = nil
            canPause = true
            applySpeedLimitIfNeeded()
            let streamPercent = Self.fragmentFraction(in: line).map { $0 * 100 } ?? percent
            progress = max(progress, overallProgress(streamPercent: streamPercent))
            if line.contains("(frag ") { fragmentedDownload = true }
            if let bytes = Self.parseSize(line), streamIndex >= 0 {
                while streamSizes.count <= streamIndex { streamSizes.append(0) }
                streamSizes[streamIndex] = bytes
                while streamApprox.count <= streamIndex { streamApprox.append(false) }
                streamApprox[streamIndex] = line.range(of: #"of\s+~"#, options: .regularExpression) != nil
            }
            var s = (pendingAudioOnly ? tr("Скачивание аудио… ") : tr("Скачивание… ")) + "\(Int(progress * 100))%"
            // «100 МБ из 2 ГБ»: what has come down so far, of the whole file.
            let finishedStreams = streamSizes.prefix(max(0, streamIndex)).reduce(0, +)
            let current = (streamIndex >= 0 && streamIndex < streamSizes.count)
                ? streamSizes[streamIndex] * min(max(streamPercent / 100, 0), 1) : 0
            // Mark the estimate from the picker until the streams report their actual sizes.
            // The amount moves in steps (5 МБ for a big file, finer for a small one) — numbers flickering by are tiring to look at.
            receivedBytes = max(receivedBytes, Int64(exactly: (finishedStreams + current).rounded(.down)) ?? 0)
            let confirmedTotal = knownTotalBytes
            let estimate = expectedBytes.flatMap { $0 > finishedStreams + current ? $0 : nil }
            let total = confirmedTotal ?? estimate
            let step: Double = total.map { max(100_000, min(5_000_000, ($0 / 20 / 100_000).rounded() * 100_000)) } ?? 5_000_000
            var done = finishedStreams + current
            // Keep the first bytes visible, and show small files at their displayed precision.
            if let total, done >= total {
                done = total
            } else if done >= step, (total ?? .infinity) >= 1_000_000 {
                done = (done / step).rounded(.down) * step
            }
            if done > 0 || total != nil {
                if let total {
                    s += " · " + ContentView.progressAmounts(done: Int64(done), total: Int64(total), estimated: confirmedTotal == nil)
                } else {
                    s += " · " + ContentView.formatBytes(Int64(done))
                }
            }
            if let speed = smoothedSpeedText(from: line) { s += " · \(speed)" }
            // The line changes twice a second at most — figures flickering by look nervous.
            if Date().timeIntervalSince(statusShownAt) >= 0.5 {
                statusLine = s
                statusShownAt = Date()
            }
        } else if line.contains("[ExtractAudio]") {
            progress = max(progress, 0.9)
            canPause = false
            statusLine = trf("Конвертирую в %@…", pendingAudioFormat.title)
        } else if line.contains("[Merger]") {
            progress = max(progress, 0.86)
            canPause = false
            statusLine = tr("Склеиваю видео и звук…")
        } else if line.contains("[VideoRemuxer]") || line.contains("[VideoConvertor]") || line.contains("[Recode]") {
            progress = max(progress, 0.9)
            canPause = false
            statusLine = tr("Сохраняю файл…")
        } else if line.contains("Destination:") {
            rememberFileName(from: line)
            statusLine = pendingAudioOnly ? tr("Скачивание аудио…") : tr("Скачивание…")
        } else if line.lowercased().contains("error") {
            return  // The technical reason is already in the log.
        }
    }

    /// "[download] Destination: /…/1920x1080 Name (…).f137.mp4" → "Name" — only
    /// used to say what's unfinished if the app has to ask about it later.
    private func rememberFileName(from line: String) {
        guard let range = line.range(of: "Destination:") else { return }
        var name = (String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces) as NSString)
            .lastPathComponent
        name = (name as NSString).deletingPathExtension
        name = name.replacingOccurrences(of: #"\.f\d+$"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: " (Scorpena video downloader)", with: "")
        name = name.replacingOccurrences(of: #"^\d+x\d+ "#, with: "", options: .regularExpression)
        guard tracksUnfinished, !name.isEmpty, var saved = UnfinishedDownload.saved else { return }
        saved.name = String(name.prefix(80))
        saved.save()
    }

    private func appendLog(_ line: String) {
        log += line + "\n"
        attemptLog += line + "\n"
        if attemptLog.count > 120_000 { attemptLog = String(attemptLog.suffix(90_000)) }
        if log.count > 120_000 {
            log = "… (начало журнала обрезано) …\n" + log.suffix(90_000)
        }
    }

    private static let percentRegex = try! NSRegularExpression(
        pattern: #"\[download\]\s+([0-9]+(?:\.[0-9]+)?)%"#
    )
    private static let speedRegex = try! NSRegularExpression(
        pattern: #"at\s+([0-9.]+\s?[KMGT]?i?B/s)"#
    )

    private static func firstGroup(_ line: String, _ regex: NSRegularExpression) -> String? {
        let range = NSRange(line.startIndex..., in: line)
        guard let m = regex.firstMatch(in: line, range: range),
              let r = Range(m.range(at: 1), in: line) else { return nil }
        return String(line[r])
    }

    static func parseSpeed(_ line: String) -> String? { firstGroup(line, speedRegex) }

    // The speed yt-dlp prints jumps from line to line. Showing it raw looks nervous, so it is
    // averaged over the last few seconds, rounded, and the text changes at most twice a second.
    private var smoothedSpeed: Double?
    private var shownSpeedText: String?
    private var shownSpeedAt = Date.distantPast

    private func smoothedSpeedText(from line: String) -> String? {
        guard let raw = Self.parseSpeed(line), let bytes = Self.bytesPerSecond(raw) else { return shownSpeedText }
        smoothedSpeed = smoothedSpeed.map { $0 * 0.8 + bytes * 0.2 } ?? bytes
        let now = Date()
        if shownSpeedText == nil || now.timeIntervalSince(shownSpeedAt) >= 0.5, let speed = smoothedSpeed {
            shownSpeedText = Self.speedText(speed)
            shownSpeedAt = now
        }
        return shownSpeedText
    }

    private func resetSpeedSmoothing() {
        smoothedSpeed = nil
        shownSpeedText = nil
        shownSpeedAt = .distantPast
    }

    /// "3.21MiB/s" → bytes per second.
    private static func bytesPerSecond(_ text: String) -> Double? {
        let units: [(String, Double)] = [("GiB/s", 1_073_741_824), ("MiB/s", 1_048_576), ("KiB/s", 1024), ("B/s", 1)]
        for (unit, factor) in units where text.hasSuffix(unit) {
            return Double(text.dropLast(unit.count).trimmingCharacters(in: .whitespaces)).map { $0 * factor }
        }
        return nil
    }

    /// One decimal and a space before the unit, so the text keeps its shape: «3.2 МБ/с», «850 КБ/с».
    private static func speedText(_ bytesPerSecond: Double) -> String {
        let mb = bytesPerSecond / 1_048_576
        if mb >= 1 { return String(format: "%.1f ", mb) + tr("МБ/с") }
        return String(format: "%.0f ", bytesPerSecond / 1024) + tr("КБ/с")
    }

    static func parsePercent(_ line: String) -> Double? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = percentRegex.firstMatch(in: line, range: range),
              let captured = Range(match.range(at: 1), in: line) else { return nil }
        return Double(line[captured])
    }

    private func finish(status: Int32, reason: Process.TerminationReason) {
        if !lineBuffer.isEmpty, let tail = String(data: lineBuffer, encoding: .utf8) {
            handle(line: tail)
            lineBuffer.removeAll(keepingCapacity: true)
        }
        process = nil
        indeterminate = false

        let job = currentJob
        if case .download = job, pendingSection != nil, let audioWorkDir {
            try? FileManager.default.removeItem(at: audioWorkDir)
        }

        canPause = false
        if stoppedForRestart, !cancelRequested, status != 0 {
            stoppedForRestart = false
            failResume(.resumeUnsupported)
            return
        }
        stoppedForRestart = false
        if reason == .uncaughtSignal || cancelRequested {
            if userPaused, !cancelRequested, case .download = job {
                userPaused = false
                cookieQueue.removeAll()
                phase = .paused
                if resumeAfterPause {
                    // A new speed limit: carry straight on from the partial file.
                    resumeAfterPause = false
                    let started = restartStartTime
                    resume()
                    silentRestart = false
                    if let started { downloadStartTime = started }
                    return
                }
                statusLine = tr("Пауза: нажми «Продолжить»")
                return
            }
            userPaused = false
            finishCancellation()
            return
        }

        if case .localClip = job, status != 0 {
            failLocalExport()
            return
        }
        if job.isAudioRecovery, status != 0 {
            finishWithoutAudio()
            return
        }
        if case .download = job, let live = DownloadIssue.liveIssue(in: attemptLog, failed: false) {
            issue = live
            statusLine = tr("Ошибка")
            phase = .failed(live.text)
            return
        }
        if status == 0 {
            switch job {
            case .localClip:
                completeLocalExport()
            case .alternateAudio:
                completeAlternateAudio()
            case .muxAudio:
                completeAudioMux()
            case .download:
                UserDefaults.standard.set(currentCookieSource.storageKey, forKey: lastCookieKey)
                cookieQueue.removeAll()
                if pendingAudioOnly {
                    markVideoFinished(.audio(pendingAudioFormat.resultName),
                                      file: newestDownloadedFile(extensions: pendingAudioFormat.fileExtensions))
                } else if pendingSection != nil || pendingMaxHeight != nil || pendingVideoFormat != .mkv || pendingStripAudio || sourceAdvertisesHDR {
                    checkCodecThenFinish()
                } else {
                    markVideoFinished(.done, file: newestDownloadedFile(extensions: VideoFormat.fileExtensions))
                }
            case .transcode(_, let resizing, let hdr):
                if hdr || resizing, let ffmpeg = ffmpegPath, let output = transcodeOutput {
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        let info = Self.probeVideo(at: output, ffmpeg: ffmpeg)
                        DispatchQueue.main.async {
                            guard let self, self.isRunning, self.transcodeOutput == output else { return }
                            if resizing, self.pendingPlaylistLimit, let limit = self.pendingMaxHeight,
                               info.height.map({ $0 <= limit }) != true {
                                self.finalizeTranscode(ok: false)
                                return
                            }
                            self.finalizeTranscode(ok: !hdr || info.isHDR, outputInfo: info)
                        }
                    }
                } else {
                    finalizeTranscode(ok: true)
                }
            }
            return
        }

        // Non-zero exit.

        if case .transcode = job {
            finalizeTranscode(ok: false)
            return
        }

        if case .download = job {
            let l = attemptLog.lowercased()
            if pendingSection == nil, let problem = DownloadIssue.resumeIssue(attemptLog, resuming: isResuming) {
                failResume(problem)
                return
            }
            if pendingAudioOnly, l.contains("unable to obtain file audio codec") ||
                l.contains("requested format is not available") || l.contains("does not contain any audio") {
                recoverAudio()
                return
            }
            let browserCookiesFailed = Self.browserCookiesFailed(in: l, cookieArgs: currentCookieSource.ytDlpArgs)
            if Self.safariCookiesBlocked(in: l, cookieArgs: currentCookieSource.ytDlpArgs) {
                sawSafariPermissionBlock = true
            }

            let diagnosis = DownloadIssue.classify(attemptLog, link: pendingURL, canChangeQuality: pendingMaxHeight != nil && !pendingAudioOnly)
            if diagnosis == DownloadIssue.forbidden(pendingURL) {
                handleForbidden()
                return
            }
            let authWall = Self.isAuthWall(l) || (browserCookiesFailed && !lastAuthReason.isEmpty)
            if Self.isAuthWall(l) && !browserCookiesFailed { lastAuthReason = l }

            // Ask yt-dlp for a fresh media URL once, keeping the exact section and browser.
            // The one retry belongs to the original request, not to each cookie source.
            if pendingSection != nil, !retriedClip, !authWall, diagnosis == nil,
               l.range(of: #"\bffmpeg exited with code 1\b"#, options: .regularExpression) != nil,
               !["no space left", "disk is full", "disk quota exceeded", "permission denied",
                 "read-only file system", "operation not permitted", "too many requests", "http error 429",
                 "invalid argument", "received signal", "immediate exit requested"].contains(where: l.contains) {
                retriedClip = true
                retryCurrentDownload()
                return
            }

            if authWall, !cookieQueue.isEmpty {
                appendLog("note: \(currentCookieSource.describe) не подошло — пробую следующий способ")
                runNextDownloadAttempt()
                return
            }

            // YouTube gave no files or its puzzle was not solved: that is how an old yt-dlp fails. Update it now (even if the
            // newest one failed the self-check earlier) and start the download over.
            if (authWall || Self.isYouTubeNoFormats(l)), !sawSafariPermissionBlock, Self.isYouTubeLink(pendingURL), !triedRepairUpdate,
               let tool = ytDlpPath, ToolLocator.isBundled(tool) {
                triedRepairUpdate = true
                statusLine = tr("Обновляю внутренние инструменты…")
                appendLog("note: похоже на устаревший yt-dlp — обновляю и пробую ещё раз")
                let staging = stagingDir
                ToolAutoUpdater.shared.repairNow(ytDlp: tool, knownVersion: ytDlpVersion) { [weak self] outcome in
                    guard let self, self.isRunning, self.stagingDir == staging, !self.cancelRequested else { return }
                    if case .updated(_, let to) = outcome {
                        self.ytDlpVersion = to
                        self.appendLog("note: yt-dlp обновлён до \(to), начинаю заново")
                        self.downloadAttempt = 0
                        self.buildCookieQueue()
                        self.runNextDownloadAttempt()
                    } else {
                        self.finish(status: status, reason: reason)      // nothing newer: the usual ending
                    }
                }
                return
            }

            // Every way with cookies has failed on YouTube's bot check: one more try through another client.
            if authWall, !triedAltYouTubeClient, Self.isYouTubeLink(pendingURL) {
                triedAltYouTubeClient = true
                altYouTubeClient = true
                cookieQueue = [.none]
                appendLog("note: пробую через другой клиент YouTube (формат может быть ниже)")
                runNextDownloadAttempt()
                return
            }

            if authWall, let diagnosis, !Self.isBotCheck(l), !browserCookiesFailed {
                issue = diagnosis
                statusLine = tr("Ошибка")
                phase = .failed(diagnosis.text)
                return
            }
            if authWall && !lastAuthReason.isEmpty {
                if sawSafariPermissionBlock && (Self.isExplicitSignIn(lastAuthReason) || Self.isBotCheck(lastAuthReason)) {
                    needsFullDiskAccess = true
                    phase = .failed(Self.authWallMessage(fdaBlocked: true))
                    statusLine = tr("Нужен доступ к диску")
                    return
                }
                DiagnosticReporter.noteDownloadFailure(
                    category: "требуется вход / проверка на бота",
                    source: pendingURL, log: log, section: pendingSection)
                let onYouTube = Self.isYouTubeLink(pendingURL)
                let l = lastAuthReason
                phase = .failed(onYouTube && Self.isYouTubeNoFormats(l) ? Self.siteRefusedMessage(pendingURL)
                                : onYouTube && Self.isBotCheck(l) ? Self.youTubeBotMessage()
                                : Self.authWallMessage(fdaBlocked: false, link: pendingURL))
                statusLine = Self.isBotCheck(l) ? tr("Ошибка") : tr("Нужен вход в аккаунт")
                return
            }

            if let diagnosis {
                issue = diagnosis
                if l.contains("requested format is not available") {
                    DiagnosticReporter.noteDownloadFailure(
                        category: "не нашёлся формат", source: pendingURL, log: attemptLog, section: pendingSection)
                }
                phase = .failed(diagnosis.text)
                statusLine = tr("Ошибка")
                return
            }
        }

        if case .download = job {
            let ffmpeg = attemptLog.lowercased().contains("ffmpeg exited with code")
            DiagnosticReporter.noteDownloadFailure(category: ffmpeg ? "FFmpeg" : "неизвестная ошибка",
                                                   source: pendingURL, log: attemptLog, section: pendingSection)
        }
        if isResuming, pendingSection == nil {
            issue = .resumeFailed
            phase = .failed(DownloadIssue.resumeFailed.text)
        } else {
            phase = .failed(Self.siteGaveNoVideo(attemptLog.lowercased()) ? Self.siteRefusedMessage(pendingURL)
                            : tr("Не получилось скачать файл."))
        }
        statusLine = tr("Ошибка")
    }

    private func failResume(_ problem: DownloadIssue) {
        issue = problem
        statusLine = tr("Ошибка")
        DiagnosticReporter.noteDownloadFailure(category: "возобновление загрузки", source: pendingURL,
                                               log: attemptLog, recovery: problem.key)
        phase = .failed(problem.text)
    }

    /// Ask for fresh media URLs once, then retry only if a verified update was installed.
    /// Neither step changes the chosen quality, source, section or browser.
    private func handleForbidden() {
        forbiddenResponses += 1
        if forbiddenResponses == 1 {
            retryCurrentDownload()
        } else if forbiddenResponses == 2, let tool = ytDlpPath {
            let staging = stagingDir
            statusLine = tr("Обновляю внутренние инструменты…")
            checkAfterForbidden(tool, ytDlpVersion) { [weak self] result in
                guard let self, self.isRunning, !self.cancelRequested, self.stagingDir == staging else { return }
                self.forbiddenUpdate = result
                if case .updated(_, let version) = result {
                    self.ytDlpVersion = version
                    self.retryCurrentDownload()
                } else {
                    self.failForbidden()
                }
            }
        } else {
            failForbidden()
        }
    }

    private func failForbidden() {
        let problem = DownloadIssue.forbidden(pendingURL)
        issue = problem
        let update: String
        switch forbiddenUpdate {
        case .updated(let from, let to): update = "обновлён \(from) → \(to)"
        case .upToDate(let version): update = "актуальная версия \(version)"
        case .keptOld: update = "новая версия не прошла проверку"
        case .offline: update = "нет соединения при проверке"
        case .failed, .none: update = "обновление недоступно"
        }
        let format = pendingAudioOnly ? pendingAudioFormat.rawValue : pendingVideoFormat.rawValue
        let height = pendingMaxHeight.map { (pendingExactHeight ? "" : "до ") + "\($0)p" } ?? "максимальное"
        let selection = pendingAudioOnly ? format : "\(format) · \(height)" + (pendingStripAudio ? " · без звука" : "")
        DiagnosticReporter.noteDownloadFailure(category: "403 от сайта", source: pendingURL, log: attemptLog,
                                              section: pendingSection,
                                              recovery: "Ответов 403: \(forbiddenResponses) · \(selection) · yt-dlp: \(update)")
        statusLine = tr("Ошибка")
        phase = .failed(problem.text)
    }

    static func isYouTubeLink(_ link: String) -> Bool {
        guard let host = URL(string: link)?.host?.lowercased() else { return false }
        return host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    static func isBotCheck(_ l: String) -> Bool { l.contains("confirm you") && l.contains("bot") }

    /// YouTube gave no video files at all (only pictures), or yt-dlp could not solve its «n»/signature puzzle:
    /// the cause is on YouTube's side or in an old yt-dlp, not in the link.
    static func isYouTubeNoFormats(_ l: String) -> Bool {
        l.contains("only images are available") || l.contains("sabr") || l.contains("solving failed")
    }

    /// «YouTube» / «Vimeo» / the site's address: the same sentence serves every site that refuses the video.
    static func siteName(_ link: String) -> String {
        guard var host = URL(string: link)?.host?.lowercased() else { return tr("Сайт") }
        for prefix in ["www.", "m."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        if host == "youtu.be" || (host == "youtube.com" || host.hasSuffix(".youtube.com")) { return "YouTube" }
        if (host == "vimeo.com" || host.hasSuffix(".vimeo.com")) { return "Vimeo" }
        if (host == "vk.com" || host.hasSuffix(".vk.com")) || (host == "vk.ru" || host.hasSuffix(".vk.ru")) || (host == "vkvideo.ru" || host.hasSuffix(".vkvideo.ru")) { return "VK" }
        if (host == "instagram.com" || host.hasSuffix(".instagram.com")) { return "Instagram" }
        if (host == "tiktok.com" || host.hasSuffix(".tiktok.com")) { return "TikTok" }
        return host
    }

    static func siteRefusedMessage(_ link: String) -> String {
        tr("Не получилось скачать видео с этого сайта.")
    }

    /// The site answered, but with no video files in it (or yt-dlp could not read the page): not the user's to fix.
    static func siteGaveNoVideo(_ l: String) -> Bool {
        (l.contains("unable to download webpage") && l.contains("http error 412"))
            || l.contains("no video formats found") || l.contains("only images are available")
            || l.contains("unable to extract") || l.contains("sabr") || l.contains("solving failed")
    }

    static func youTubeBotMessage() -> String {
        tr("YouTube запросил проверку и не дал скачать видео. Повтори скачивание позже или попробуй без VPN, если он включён.")
    }

    static func isAuthWall(_ l: String) -> Bool {
        isBotCheck(l) || isExplicitSignIn(l)
    }

    static func isExplicitSignIn(_ l: String) -> Bool {
        // YouTube
        l.contains("login_required")
        || l.contains("sign in to confirm your age")
        || l.contains("this video may be inappropriate")

        || l.contains("account cookies are no longer valid")
        // VK and generic

        || l.contains("account authentication is required")
        || l.contains("only available for authorized")

        || l.contains("please log in") || l.contains("log in to")

        // Vimeo
        || l.contains("only works when logged")
        || l.contains("provide account credentials")
        || l.contains("unable to fetch new oauth tokens")
    }

    static func authWallMessage(fdaBlocked: Bool, link: String = "") -> String {
        if fdaBlocked {
            return tr("""
            Это видео требует входа в аккаунт. Чтобы взять cookies из браузера, приложению нужен \
            доступ к диску. Нажми «Открыть настройки»: в списке приложений найди \
            Scorpena и включи «Полный доступ к диску» (если Scorpena там нет, добавь \
            её кнопкой «+»). Перезапусти приложение и повтори.
            """)
        }
        if siteName(link) != "Vimeo" {
            return tr("Для скачивания требуется вход в аккаунт:\n\nСайт отдаёт это видео только при входе в аккаунт. Войди на сайт в браузере и повтори.")
        }
        return tr("""
        Для скачивания требуется вход в аккаунт:

        Сайт отдаёт это видео только при входе в аккаунт. Войди на сайт в браузере и повтори. \
        Например, Vimeo сейчас требует вход почти для всех роликов, даже открытых.
        """)
    }

    // MARK: Local clips

    static func previewAudioMap(for file: URL, ffmpeg: String) -> String {
        let tracks = probeVideo(at: file, ffmpeg: ffmpeg, localOnly: true).localTracks
        return "0:a:\(tracks?.defaultAudio ?? 0)?"
    }

    private func startLocalExport(_ source: LocalVideo) {
        audioSource = DownloadAudio()
        cookieQueue.removeAll()
        stoppedForRestart = false
        currentJob = .localClip
        log = ""
        attemptLog = ""
        progress = 0
        statusLine = tr("Сохраняю файл…")
        phase = .running
        guard let section = pendingSection, section.hasMinimumLength, let ffmpeg = ffmpegPath,
              let staging = stagingDir, source.isCurrent else { failLocalExport(); return }
        let audioOnly = pendingAudioOnly
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let info = Self.probeVideo(at: source.file, ffmpeg: ffmpeg, localOnly: true)
            let cut = LocalVideo.Cut(file: source.file, ffmpeg: ffmpeg, tracks: info.localTracks,
                                     section: section, audioOnly: audioOnly)
            DispatchQueue.main.async {
                guard let self, self.stagingDir == staging, self.isRunning, !self.cancelRequested else { return }
                guard source.isCurrent, info.codec != nil,
                      info.duration.map({ section.end <= $0 + 0.1 }) ?? true,
                      self.pendingAudioOnly || !info.dolbyVision || info.hdr != nil
                else { self.failLocalExport(); return }
                self.encodeLocal(source, section: section, cut: cut, info: info, staging: staging, ffmpeg: ffmpeg)
            }
        }
    }

    private func encodeLocal(_ source: LocalVideo, section: ClipSection, cut: LocalVideo.Cut, info: VideoInfo,
                             staging: URL, ffmpeg: String) {
        let ext = pendingAudioOnly ? pendingAudioFormat.rawValue : pendingVideoFormat.rawValue
        let output = staging.appendingPathComponent(source.outputName(clip: section, ext: ext))
        // Re-encode the requested interval, not a keyframe-aligned stream copy.
        // Never use the original as a conversion temporary or overwrite a target.
        let audioMap = source.audioMap(info.localTracks)
        var args = ["-n", "-nostdin", "-v", "error", "-progress", "pipe:1", "-protocol_whitelist", "file"]
            + cut.input + ["-map_metadata", "-1", "-map_chapters", "-1"]
        if pendingAudioOnly {
            guard info.audioCodec != nil else { finishWithoutAudio(); return }
            // A header-only MP3 can otherwise look like a successful export.
            args += ["-vn", "-map", audioMap, "-abort_on", "empty_output"]
            switch pendingAudioFormat {
            case .mp3: args += ["-c:a", "libmp3lame", "-b:a", "320k"]
            case .m4a: args += ["-c:a", "aac", "-b:a", "192k"]
            case .wav: args += ["-c:a", "pcm_s16le"]
            }
        } else {
            args += ["-map", "0:V:0", "-vf", cut.videoFilter]
            let odd = [info.width, info.height].compactMap { $0 }.contains { !$0.isMultiple(of: 2) }
            args += videoEncoder(info: info, odd: odd)
            if pendingVideoFormat.convertsToH264 {
                args += ["-movflags", "+faststart"]
                if info.isHDR { args += ["-tag:v", "hvc1"] }
            }
            if pendingStripAudio || info.audioCodec == nil {
                args += ["-an"]
            } else {
                args += ["-map", audioMap]
                switch pendingVideoFormat {
                case .mkv: args += ["-c:a", "flac"]
                case .webm: args += ["-c:a", "libopus", "-b:a", "192k"]
                case .mp4, .mov: args += ["-c:a", "aac", "-b:a", "192k"]
                }
            }
        }
        if info.audioCodec != nil, pendingAudioOnly || !pendingStripAudio {
            args += ["-af", cut.audioFilter]
        }
        transcodeOutput = output
        run(executableURL: URL(fileURLWithPath: ffmpeg), arguments: args + [output.path],
            environment: ProcessInfo.processInfo.environment, job: .localClip, startStatus: tr("Сохраняю файл…"))
    }

    private func completeLocalExport() {
        guard let output = transcodeOutput, localSource?.isCurrent == true,
              let size = try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
              pendingSection != nil else { failLocalExport(); return }
        markVideoFinished(.done, file: output)
    }

    private func failLocalExport() {
        if let output = transcodeOutput { try? FileManager.default.removeItem(at: output) }
        transcodeOutput = nil
        let missing = localSource.map { !FileManager.default.fileExists(atPath: $0.file.path) } ?? true
        if pendingAudioOnly && !missing { finishWithoutAudio(); return }
        let problem = DownloadIssue(missing ? "Файл не найден" : "Не получилось преобразовать видео")
        issue = problem
        statusLine = tr("Ошибка")
        phase = .failed(problem.text)
    }

    // MARK: Audio verification and recovery

    private var audioScan: Process?

    /// nil means the picture is unusable, independent of the audio result.
    private func verifyMedia(_ file: URL, completion: @escaping (DownloadAudio.Check?) -> Void) {
        guard let ffmpeg = ffmpegPath else { completion(nil); return }
        let staging = stagingDir
        let section = pendingSection
        let audioOnly = pendingAudioOnly
        let muted = pendingStripAudio
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: DownloadAudio.Check?
            let hasPicture = audioOnly || (section?.containsPicture(file, ffmpeg: ffmpeg)
                ?? DownloadAudio.containsPicture(file, ffmpeg: ffmpeg))
            if !hasPicture {
                result = nil
            } else if !audioOnly && muted {
                result = .present
            } else {
                result = DownloadAudio.check(file, ffmpeg: ffmpeg, clipLength: section?.length, audioOnly: audioOnly) { [weak self] scan in
                    DispatchQueue.main.async {
                        guard let self, self.isRunning, !self.cancelRequested, self.stagingDir == staging else {
                            if scan.isRunning { scan.terminate() }
                            return
                        }
                        self.audioScan = scan
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self, self.isRunning, !self.cancelRequested, self.stagingDir == staging else { return }
                self.audioScan = nil
                completion(result)
            }
        }
    }

    /// Validate the delivered container, including passthrough MKV and files
    /// created by a converter. An intentional mute never starts an audio repair.
    private func markVideoFinished(_ status: CompletionStatus, file stagedFile: URL?, conversionFailed: Bool = false) {
        guard let file = stagedFile else {
            prepareFile(status, file: stagedFile, conversionFailed: conversionFailed)
            return
        }
        verifyMedia(file) { [weak self] result in
            guard let self else { return }
            if self.localSource?.isCurrent == false { self.failLocalExport(); return }
            guard let result else {
                if self.isLocalExport { self.failLocalExport(); return }
                // Do not deliver a file we know has the wrong picture or length.
                let whole = self.pendingSection == nil
                let problem = DownloadIssue(whole ? "Не получилось скачать файл." : "Не получилось преобразовать видео")
                self.issue = problem
                self.statusLine = tr("Ошибка")
                self.phase = .failed(problem.text)
                DiagnosticReporter.noteDownloadFailure(category: whole ? "проверка видео" : "проверка видеофрагмента", source: self.pendingURL,
                                                       log: self.attemptLog, section: self.pendingSection)
                return
            }
            switch result {
            case .present, .unverified:
                // A failed check is not evidence that the file is bad.
                self.prepareFile(status, file: file, conversionFailed: conversionFailed, audioCheck: result)
            case .missing, .truncated:
                if self.pendingAudioOnly {
                    try? FileManager.default.removeItem(at: file)
                } else {
                    self.savedVideo = (file, status, conversionFailed, result)
                }
                self.recoverAudio()
            }
        }
    }

    /// One different source, only when advertised. The already converted
    /// picture remains untouched until a verified replacement is available.
    private func recoverAudio() {
        guard !isLocalExport, let selector = audioSource.alternate, let work = audioWorkDir, let stagingDir,
              let ytDlp = ytDlpPath, let ffmpeg = ffmpegPath else { finishWithoutAudio(); return }
        audioSource.alternate = nil
        do { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false) }
        catch { finishWithoutAudio(); return }
        let bin = (ffmpeg as NSString).deletingLastPathComponent
        var args = ["--no-playlist", "--no-color", "--newline", "--ffmpeg-location", bin,
                    "--socket-timeout", "20", "--retries", "1", "--fragment-retries", "1",
                    "-P", "temp:" + work.path]
            + Self.jsRuntimeArgs() + SpeedLimit.ytDlpArgs(kbit: pendingSpeedLimit)
        if let section = pendingSection { args += section.downloadArguments(url: pendingURL, withAudio: true, audioOnly: true) }
        if pendingAudioOnly {
            args += pendingAudioFormat.ytDlpArgs(selector: selector)
            args += ["-P", "home:" + stagingDir.path, "-o", audioTemplate]
        } else {
            args += ["-f", selector, "-P", "home:" + work.path, "-o", "track.%(ext)s"]
        }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Self.toolSearchPath(ytDlp: ytDlp, extraFirst: [bin])
        run(executableURL: URL(fileURLWithPath: ytDlp), arguments: args + currentCookieSource.ytDlpArgs + [pendingURL],
            environment: env, job: .alternateAudio, startStatus: tr("Скачивание аудио…"), resetLog: false)
    }

    private func completeAlternateAudio() {
        if pendingAudioOnly {
            guard let file = newestDownloadedFile(extensions: pendingAudioFormat.fileExtensions) else { finishWithoutAudio(); return }
            markVideoFinished(.audio(pendingAudioFormat.resultName), file: file)
            return
        }
        guard let video = savedVideo, let ffmpeg = ffmpegPath, let work = audioWorkDir,
              let track = (try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil))?
                .first(where: { $0.deletingPathExtension().lastPathComponent == "track" }) else {
            finishWithoutAudio()
            return
        }
        let output = work.appendingPathComponent("mux").appendingPathExtension(video.file.pathExtension)
        let codec = video.file.pathExtension.lowercased() == "webm" ? "libopus" : "aac"
        let args = ["-nostdin", "-hide_banner", "-i", video.file.path, "-i", track.path,
                    "-map", "0:v:0", "-map", "1:a:0", "-c:v", "copy", "-c:a", codec, "-b:a", "192k",
                    "-map_metadata", "0", output.path]
        run(executableURL: URL(fileURLWithPath: ffmpeg), arguments: args, environment: ProcessInfo.processInfo.environment,
            job: .muxAudio, startStatus: tr("Склеиваю видео и звук…"), resetLog: false)
    }

    private func completeAudioMux() {
        guard let video = savedVideo, let work = audioWorkDir else { finishWithoutAudio(); return }
        let output = work.appendingPathComponent("mux").appendingPathExtension(video.file.pathExtension)
        verifyMedia(output) { [weak self] result in
            guard let self else { return }
            guard result == .present, rename(output.path, video.file.path) == 0 else { self.finishWithoutAudio(); return }
            self.prepareFile(video.status, file: video.file, conversionFailed: video.conversionFailed)
        }
    }

    private func finishWithoutAudio() {
        if let video = savedVideo {
            prepareFile(video.status, file: video.file, conversionFailed: video.conversionFailed, audioCheck: video.check)
        } else {
            let problem = DownloadIssue("Не получилось скачать звук")
            issue = problem
            statusLine = tr("Ошибка")
            phase = .failed(problem.text)
            guard !isLocalExport else { return }
            DiagnosticReporter.noteDownloadFailure(category: "аудио", source: pendingURL, log: log, section: pendingSection)
        }
    }

    private func prepareFile(_ status: CompletionStatus, file stagedFile: URL?, conversionFailed: Bool = false,
                             audioCheck: DownloadAudio.Check = .present) {
        guard let file = stagedFile, let staging = stagingDir, let destination = lastDestination,
              file.deletingLastPathComponent().standardizedFileURL.path == staging.standardizedFileURL.path else {
            phase = .failed(FileReveal.missingText(folder: false))
            statusLine = tr("Ошибка")
            return
        }
        removeAudioWork()
        transcodeOutput = nil
        preparedFile = PreparedFile(directory: staging.lastPathComponent, name: file.lastPathComponent,
                                    conversionFailed: conversionFailed, audioCheck: audioCheck, sourceVolume: sourceVolume)
        completionStatus = status
        savePreparedFile(to: destination)
    }

    /// Restore only the finished file. No downloader or converter is involved.
    func restorePreparedFile(_ prepared: PreparedFile, item: QueuedDownload) {
        guard delivery == nil else { return }
        audioSource = DownloadAudio()
        transcodeOutput = nil
        issue = nil
        pendingURL = item.url
        localSource = item.localVideo
        pendingMaxHeight = item.maxHeight
        pendingExactHeight = item.exactHeight == true
        pendingAudioOnly = item.audioOnly
        pendingStripAudio = item.stripAudio
        pendingVideoFormat = item.videoFormat
        pendingAudioFormat = item.audioFormat
        pendingSection = item.section
        lastDestination = item.destination
        lastDownloadedFile = nil
        downloadStartTime = nil
        altYouTubeClient = false
        needsFullDiskAccess = false
        preparedFile = prepared
        workspaceID = item.workspaceID
        workRoot = Self.workDirectory(destination: item.destination, workspaceID: item.workspaceID)
        stagingDir = prepared.url(in: workRoot)?.deletingLastPathComponent()
        completionStatus = .done
        if let folder = prepared.saveTo {
            savePreparedFile(to: URL(fileURLWithPath: folder, isDirectory: true))
        } else {
            waitForFolderOrReportMissing()
        }
    }

    /// The work directory is on the selected disk only when local storage was low.
    /// A disconnected source is not evidence that the user deleted the file.
    private static func sourceDiskUnavailable(root: URL, volume: String?) -> Bool {
        let parent = root.deletingLastPathComponent()
        if let expected = volume,
           let actual = try? parent.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString {
            return actual != expected
        }
        let parts = parent.standardizedFileURL.pathComponents
        if parts.count >= 3, parts[1] == "Volumes" {
            return !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2])
        }
        return !FileManager.default.fileExists(atPath: parent.path)
    }

    private var sourceDiskUnavailable: Bool {
        workspaceID != nil && Self.sourceDiskUnavailable(root: workRoot, volume: preparedFile?.sourceVolume)
    }

    private func waitForFolderOrReportMissing() {
        guard let source = preparedFile?.url(in: workRoot) else { reportMissingFile(); return }
        if sourceDiskUnavailable, let destination = preparedFile?.saveTo ?? lastDestination?.path {
            preparedFile?.saveTo = destination
            recheckDisk(for: source, destination: destination)
        } else if FileManager.default.fileExists(atPath: source.path) {
            preparedFile?.saveTo = nil
        } else {
            reportMissingFile()
            return
        }
        progress = 1
        statusLine = ""
        phase = .awaitingFolder
    }

    private func recheckDisk(for source: URL, destination: String) {
        let root = workRoot
        let volume = preparedFile?.sourceVolume
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            let offline = Self.sourceDiskUnavailable(root: root, volume: volume)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.waitingForDisk, self.preparedFile?.url(in: self.workRoot) == source else { return }
                if offline || self.canResumeDelivery?() == false {
                    self.recheckDisk(for: source, destination: destination)
                } else {
                    self.savePreparedFile(to: URL(fileURLWithPath: destination, isDirectory: true))
                }
            }
        }
    }

    private func reportMissingFile() {
        preparedFile = nil
        statusLine = tr("Ошибка")
        phase = .failed(FileReveal.missingText(folder: false))
    }

    func savePreparedFile(to folder: URL) {
        guard delivery == nil, var prepared = preparedFile, let source = prepared.url(in: workRoot) else { return }
        let retryingSave = needsFolder || prepared.saveTo != nil
        prepared.saveTo = folder.path
        preparedFile = prepared
        guard !sourceDiskUnavailable else { waitForFolderOrReportMissing(); return }
        canPause = false
        statusLine = tr("Сохраняю файл…")
        phase = .running
        delivery = Task.detached(priority: .userInitiated) { [self] in
            let result = Result { try FileDelivery.deliver(source, to: folder) }
            let cancelled = Task.isCancelled
            await MainActor.run {
                self.delivery = nil
                switch result {
                case .success(let output):
                    self.didDeliver(output.url, size: output.size)
                case .failure where cancelled && !retryingSave:
                    self.preparedFile = nil
                    self.finishCancellation()
                case .failure:
                    self.waitForFolderOrReportMissing()
                }
            }
        }
    }

    private func didDeliver(_ file: URL, size: Int64) {
        guard let prepared = preparedFile else { return }
        preparedFile = nil
        lastDestination = file.deletingLastPathComponent()
        lastDownloadedFile = file
        let audioCheck = prepared.audioCheck ?? (prepared.missingAudio == true ? .missing : .present)
        progress = 1
        completedDuration = downloadStartTime.map { Date().timeIntervalSince($0) }
        completedSize = size
        statusLine = completionLine
        downloadStartTime = nil
        if recordsHistory {
            let key = QueuedDownload(url: pendingURL, destination: lastDestination ?? URL(fileURLWithPath: NSHomeDirectory()),
                                     maxHeight: pendingMaxHeight, audioOnly: pendingAudioOnly, stripAudio: pendingStripAudio,
                                     videoFormat: pendingVideoFormat, audioFormat: pendingAudioFormat,
                                     section: pendingSection, exactHeight: pendingExactHeight, localVideo: localSource).settingsKey
            DownloadHistory.shared.record(url: pendingURL, audioOnly: pendingAudioOnly,
                                          ytDlp: isLocalExport ? nil : ytDlpPath, cookieArgs: isLocalExport ? [] : currentCookieSource.ytDlpArgs,
                                          filePath: file.path, settingsKey: key,
                                          section: pendingSection, fileSize: size, ffmpeg: ffmpegPath, audioCheck: audioCheck, localVideo: localSource)
        }
        if audioCheck == .unverified && !isLocalExport {
            DiagnosticReporter.noteDownloadFailure(category: "сбой проверки звука", source: pendingURL, log: log, section: pendingSection)
        }
        if audioCheck == .missing || audioCheck == .truncated {
            let problem = DownloadIssue(audioCheck == .truncated
                ? "Видео сохранено. Часть видео без звука" : "Видео сохранено без звука")
            statusLine = tr("Готово")
            issue = problem
            phase = .failed(problem.text)
            if !isLocalExport && (audioSource.expectsAudio || audioCheck == .truncated) {
                let category = audioCheck == .truncated ? "неполная звуковая дорожка" : "видео без звука"
                DiagnosticReporter.noteDownloadFailure(category: category, source: pendingURL, log: log, section: pendingSection)
            }
        } else if prepared.conversionFailed {
            let problem = DownloadIssue("Файл сохранён в исходном формате. Не получилось преобразовать видео в H.264.")
            statusLine = tr("Скачано, но не в H.264")
            issue = problem
            phase = .failed(problem.text)
            DiagnosticReporter.noteDownloadFailure(category: "конвертация H.264", source: pendingURL, log: attemptLog, section: pendingSection)
        } else {
            phase = .finished
            playChime()
        }
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return trf("%d с", s) }
        return trf("%d мин %d с", s / 60, s % 60)
    }

    private func playChime() {
        guard !UserDefaults.standard.bool(forKey: "muteChime"),
              DownloadQueue.shared.shouldChime(whenFinishing: self) else { return }
        let url = ChimeVoice.current.soundURL
            ?? Bundle.main.url(forResource: "DownloadComplete", withExtension: "mp3")
            ?? {
                let home = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                let candidate = home?.appendingPathComponent("download complete.mp3")
                return (candidate.map { FileManager.default.isReadableFile(atPath: $0.path) } == true) ? candidate : nil
            }()
        guard let url else { return }
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        player.prepareToPlay()
        player.play()
        chimePlayer = player               // keep a strong ref while it plays
    }

    /// A site can return a combined stream even when only video was requested.
    private func checkCodecThenFinish() {
        progress = max(progress, 0.9)
        statusLine = tr("Сохраняю файл…")

        let file = newestDownloadedFile(extensions: ["mp4", "mkv", "webm", "mov", "m4v"])
        guard let ffmpeg = ffmpegPath, let file else {
            phase = .failed(file == nil ? FileReveal.missingText(folder: false) : tr("Не получилось запустить конвертер"))
            statusLine = tr("Ошибка")
            return
        }

        let staging = stagingDir
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let info = Self.probeVideo(at: file, ffmpeg: ffmpeg)
            DispatchQueue.main.async {
                guard let self, self.isRunning, self.stagingDir == staging else { return }
                let codec = info.codec?.lowercased()
                if info.audioCodec != nil { self.audioSource.expectsAudio = true }
                if self.pendingExactHeight, let expected = self.pendingMaxHeight,
                   info.height != expected, info.codedHeight != expected {
                    let problem = DownloadIssue("Не нашёлся формат под выбранное качество. Попробуй «Максимальное».")
                    self.issue = problem
                    self.statusLine = tr("Ошибка")
                    self.phase = .failed(problem.text)
                    return
                }
                let resizeLimit: Int? = self.pendingMaxHeight.flatMap { limit in
                    if self.pendingExactHeight { return nil }
                    if let height = info.height, height <= limit { return nil }
                    return limit
                }
                let changeContainer = file.pathExtension.lowercased() != self.pendingVideoFormat.rawValue
                let convertCodec: Bool
                switch self.pendingVideoFormat {
                case .mkv: convertCodec = false
                case .webm: convertCodec = codec.map { !["av1", "vp9", "vp8"].contains($0) } ?? changeContainer
                case .mp4, .mov:
                    if info.isHDR {
                        let supported = self.pendingVideoFormat == .mp4 ? ["hevc", "av1", "vp9"] : ["hevc"]
                        convertCodec = codec.map { !supported.contains($0) } ?? changeContainer
                    } else {
                        convertCodec = codec.map { $0 != "h264" && $0 != "avc1" } ?? changeContainer
                    }
                }
                let reencode = resizeLimit != nil || convertCodec
                if (self.sourceAdvertisesHDR && !info.isHDR) || (info.dolbyVision && info.hdr == nil && reencode) {
                    let problem = DownloadIssue("Не получилось преобразовать видео")
                    self.issue = problem
                    self.statusLine = tr("Ошибка")
                    self.phase = .failed(problem.text)
                    return
                }
                let correctStart = self.mkvClipPreroll(info) != nil
                if reencode || changeContainer || correctStart || (self.pendingStripAudio && (info.audioCodec != nil || codec == nil)) {
                    self.startTranscode(input: file, ffmpeg: ffmpeg, info: info, reencode: reencode, resizeLimit: resizeLimit)
                } else {
                    self.markVideoFinished(.done, file: file)
                }
            }
        }
    }

    private func mkvClipPreroll(_ info: VideoInfo) -> String? {
        guard pendingSection != nil, pendingVideoFormat == .mkv else { return nil }
        switch info.audioCodec {
        case "aac": return "0.024" // one AAC packet at 44.1 or 48 kHz
        case "vorbis": return "0.005"
        default: return nil
        }
    }

    private func videoEncoder(info: VideoInfo, odd: Bool) -> [String] {
        var args: [String] = []
        if pendingVideoFormat == .webm {
            args += ["-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-cpu-used", "4"]
        } else if let hdr = info.hdr {
            args += ["-c:v", "libx265", "-preset", "fast", "-crf", "20"]
            if hdr.transfer == "smpte2084" { args += ["-x265-params", "hdr10=1:repeat-headers=1"] }
        } else {
            args += ["-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", odd ? "yuv444p" : "yuv420p"]
        }
        if let hdr = info.hdr {
            args += ["-pix_fmt", odd ? "yuv444p10le" : "yuv420p10le", "-color_range", hdr.range,
                     "-colorspace", hdr.matrix, "-color_primaries", hdr.primaries, "-color_trc", hdr.transfer]
        }
        return args
    }

    private func startTranscode(input: URL, ffmpeg: String, info: VideoInfo, reencode: Bool, resizeLimit: Int?) {
        let output = input.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(pendingVideoFormat.rawValue)
        transcodeInput = input
        transcodeOutput = output
        transcodeDuration = info.duration
        transcodeFraction = 0

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\((ffmpeg as NSString).deletingLastPathComponent):/usr/bin:/bin"

        var args = ["-y", "-hide_banner", "-loglevel", "info", "-i", input.path, "-map", "0:v:0"]
        // H.264 and HEVC with 4:2:0 chroma need even dimensions. A playlist may
        // offer an odd source height, so preserve that exact limit using 4:4:4.
        let oddHeight = pendingPlaylistLimit && resizeLimit.map { !$0.isMultiple(of: 2) } == true
        var filters: [String] = []
        if let limit = resizeLimit {
            let height = oddHeight ? "min(ih,\(limit))" : "max(2,trunc(min(ih,\(limit))/2)*2)"
            filters.append("scale=-2:'\(height)'")
        }
        if let limit = mkvClipPreroll(info), input.pathExtension.lowercased() == "mkv" {
            // Extend only the first frame back to zero. Leave all later timestamps,
            // audio packets and intentional larger offsets alone.
            let shift = #"STARTPTS*eq(N\,0)*between(STARTPTS*TB\,0\,\#(limit))"#
            if reencode {
                filters.append("setpts=PTS-\(shift)")
            } else {
                args += ["-bsf:v", "setts=pts=PTS-\(shift):dts=DTS-\(shift)"]
            }
        }
        if !filters.isEmpty { args += ["-vf", filters.joined(separator: ",")] }
        if !reencode {
            args += ["-c:v", "copy"]
            if pendingSection != nil, pendingVideoFormat.convertsToH264,
               input.pathExtension.lowercased() == "mkv", info.audioCodec == "vorbis" {
                // Vorbis pre-roll can shift the first picture a few milliseconds past zero
                // in Matroska. Avoid an empty MP4/MOV edit without touching the encoded frames,
                // decoding order, audio, or larger intentional track offsets.
                let offset = #"STARTPTS*between(STARTPTS*TB\,0\,0.005)"#
                args += ["-bsf:v", "setts=pts=PTS-\(offset):dts=DTS-\(offset)"]
            }
        } else {
            args += videoEncoder(info: info, odd: oddHeight)
        }
        if pendingStripAudio {
            args += ["-an"]
        } else {
            args += ["-map", "0:a:0?"]
            if pendingVideoFormat == .webm, let audio = info.audioCodec, !["opus", "vorbis"].contains(audio) {
                args += ["-c:a", "libopus"]
            } else if pendingVideoFormat.convertsToH264, let audio = info.audioCodec, audio != "aac" {
                args += ["-c:a", "aac", "-b:a", "192k"]
            } else {
                args += ["-c:a", "copy"]
                if pendingSection != nil, pendingVideoFormat == .mkv, info.audioCodec == "aac",
                   ["mp4", "mov", "m4v"].contains(input.pathExtension.lowercased()) {
                    // Matroska cannot use the MP4 edit list. Exclude the negative-time
                    // priming packet so the muxer doesn't shift the whole clip forward.
                    args += ["-bsf:a", #"noise=drop=lt(pts\,0)"#]
                }
            }
        }
        if pendingVideoFormat.convertsToH264 {
            args += ["-movflags", "+faststart"]
            if info.isHDR, info.codec == "hevc" || reencode { args += ["-tag:v", "hvc1"] }
        }
        run(executableURL: URL(fileURLWithPath: ffmpeg),
            arguments: args + [output.path],
            environment: env,
            job: .transcode(reencode: reencode, resizing: resizeLimit != nil, hdr: info.isHDR),
            startStatus: reencode ? tr("Перекодирую видео…") : tr("Сохраняю файл…"),
            resetLog: false)
    }

    private func finalizeTranscode(ok: Bool, outputInfo: VideoInfo? = nil) {
        guard case .transcode(let reencode, let resizing, let hdr) = currentJob, let input = transcodeInput, let output = transcodeOutput else {
            phase = .failed(tr("Не получилось преобразовать видео"))
            return
        }
        transcodeInput = nil
        transcodeOutput = nil
        transcodeDuration = nil
        let fm = FileManager.default
        let changeContainer = input.pathExtension.lowercased() != output.pathExtension.lowercased()
        if ok {
            var stem = input.deletingPathExtension().lastPathComponent
            if resizing, let width = outputInfo?.width, let height = outputInfo?.height {
                stem = stem.replacingOccurrences(of: #"^\d+x\d+ "#, with: "\(width)x\(height) ", options: .regularExpression)
            }
            let finished = input.deletingLastPathComponent().appendingPathComponent(stem).appendingPathExtension(output.pathExtension)
            do {
                if finished != input {
                    try fm.moveItem(at: output, to: finished)
                    try? fm.removeItem(at: input)
                } else {
                    _ = try fm.replaceItemAt(input, withItemAt: output)
                }
                markVideoFinished(reencode && pendingVideoFormat.convertsToH264 && !hdr ? .converted : .done,
                                  file: finished)
                return
            } catch {
                // Leave the original available until the converted file is in its final place.
            }
        }
        try? fm.removeItem(at: output)
        if pendingStripAudio || resizing || changeContainer || hdr || !pendingVideoFormat.convertsToH264 {
            // The original would violate the requested height, container, or audio settings.
            if !changeContainer && !hdr { try? fm.removeItem(at: input) }
            statusLine = tr("Ошибка")
            let problem = DownloadIssue("Не получилось преобразовать видео")
            issue = problem
            phase = .failed(problem.text)
            let category = hdr || changeContainer || (!resizing && !pendingStripAudio) ? "формат видео" : (resizing ? "разрешение видео" : "видео без звука")
            DiagnosticReporter.noteDownloadFailure(category: category, source: pendingURL, log: attemptLog, section: pendingSection)
        } else {
            markVideoFinished(.original, file: input, conversionFailed: true)
        }
    }

    /// Everything yt-dlp makes on the way (separate video and audio streams,
    /// `.part` files, the H.264 copy) lives here, out of sight, so the chosen
    /// folder only ever gets the one finished file.
    static var partialDir: URL {
        AppSupport.folder.appendingPathComponent("Partial", isDirectory: true)
    }

    /// A deliberate restart changes the ID. Pausing and reopening keep it.
    private var partialsDirectory: URL {
        workRoot.appendingPathComponent("temp", isDirectory: true)
            .appendingPathComponent(restartID.uuidString, isDirectory: true)
    }

    private func removeAudioWork() {
        if let work = audioWorkDir { try? FileManager.default.removeItem(at: work) }
        audioWorkDir = nil
        savedVideo = nil
    }

    /// The staging folder of a download that ended without a finished file.
    private func removeEmptyStaging() {
        removeAudioWork()
        rmdir(partialsDirectory.path)
        // rmdir only succeeds for an empty directory, even if the disk is
        // unplugged or another process adds a file during cleanup.
        if let staging = stagingDir, rmdir(staging.path) == 0 { stagingDir = nil }
        if let workspaceID, workRoot.lastPathComponent == ".Scorpena-" + workspaceID.uuidString {
            rmdir(workRoot.appendingPathComponent("temp").path)
            rmdir(workRoot.path)
        }
    }

    /// Newest matching file in the staging folder (yt-dlp just wrote it).
    private func newestDownloadedFile(extensions: Set<String>) -> URL? {
        guard let dir = stagingDir else { return nil }
        let exts = Set(extensions.map { $0.lowercased() })
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        return items
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return da < db
            }
    }

    private static let ffmpegTimeRegex = try! NSRegularExpression(
        pattern: #"time=(\d+):(\d\d):(\d\d(?:\.\d+)?)"#
    )
    private static let ffmpegDurationRegex = try! NSRegularExpression(
        pattern: #"Duration:\s*(\d+):(\d\d):(\d\d(?:\.\d+)?)"#
    )
    private static let ffmpegVideoRegex = try! NSRegularExpression(
        pattern: #"Stream #\d+:\d+.*: Video: (\w+)"#
    )

    private static let ffmpegSizeRegex = try! NSRegularExpression(pattern: #",\s*([1-9]\d*)x([1-9]\d*)(?=[\s,]|$)"#)
    private static let ffmpegRotationRegex = try! NSRegularExpression(pattern: #"displaymatrix: rotation of ([-+\d.]+) degrees"#)

    private static func parseFFmpegTime(_ line: String) -> Double? {
        parseHMS(line, regex: ffmpegTimeRegex)
    }

    private static func parseHMS(_ line: String, regex: NSRegularExpression) -> Double? {
        let range = NSRange(line.startIndex..., in: line)
        guard let m = regex.firstMatch(in: line, range: range),
              let hR = Range(m.range(at: 1), in: line),
              let mR = Range(m.range(at: 2), in: line),
              let sR = Range(m.range(at: 3), in: line),
              let h = Double(line[hR]), let mm = Double(line[mR]), let s = Double(line[sR])
        else { return nil }
        return h * 3600 + mm * 60 + s
    }

    private struct HDRColor {
        var matrix: String
        var primaries: String
        var transfer: String
        var range: String
    }

    private struct VideoInfo {
        var codec: String?
        var duration: Double?
        var audioCodec: String?
        var localTracks: LocalVideo.Tracks?
        var width: Int?
        var height: Int?
        var codedHeight: Int?
        var hdr: HDRColor?
        var dolbyVision = false

        var isHDR: Bool { hdr != nil || dolbyVision }
    }

    private static let ffmpegAudioRegex = try! NSRegularExpression(
        pattern: #"^\s*Stream #\d+:\d+.*: Audio: (\w+)"#
    )
    private static let ffmpegHDRRegex = try! NSRegularExpression(
        pattern: #"([\w-]+)/([\w-]+)/(smpte2084|arib-std-b67)"#
    )

    /// AVPlayer can miss tracks in some containers. Confirm absence on the original
    /// using the same probe that will be used to export it. A failed probe is inconclusive.
    static func confirmNoLocalAudio(_ url: URL, ffmpeg: String?) -> Bool {
        guard let ffmpeg else { return false }
        let info = probeVideo(at: url, ffmpeg: ffmpeg, localOnly: true)
        return info.codec != nil && info.audioCodec == nil
    }

    /// Runs `ffmpeg -i FILE` (which exits non-zero but prints stream info) and
    /// reads the first video stream, matching the stream mapped by the converter.
    private static func probeVideo(at url: URL, ffmpeg: String, localOnly: Bool = false) -> VideoInfo {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner"] + (localOnly ? ["-protocol_whitelist", "file"] : []) + ["-i", url.path]
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = Pipe()

        do { try p.run() } catch { return VideoInfo() }
        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()

        guard let text = String(data: data, encoding: .utf8) else { return VideoInfo() }

        var codec: String?
        var duration: Double?
        var width: Int?
        var height: Int?
        var codedHeight: Int?
        var firstVideo = false
        var audioCodec: String?
        var hdr: HDRColor?
        var dolbyVision = false
        for line in text.split(separator: "\n").map(String.init) {
            let range = NSRange(line.startIndex..., in: line)
            if audioCodec == nil, let match = ffmpegAudioRegex.firstMatch(in: line, range: range),
               let value = Range(match.range(at: 1), in: line) {
                audioCodec = String(line[value])
            }
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("Stream #") {
                firstVideo = codec == nil && line.contains(": Video:")
                if firstVideo, let match = ffmpegVideoRegex.firstMatch(in: line, range: range),
                   let value = Range(match.range(at: 1), in: line) {
                    codec = String(line[value])
                    let transfer = ["smpte2084", "arib-std-b67"].first { line.contains($0) }
                    if let transfer {
                        var matrix = "bt2020nc"
                        var primaries = "bt2020"
                        if let color = ffmpegHDRRegex.firstMatch(in: line, range: range),
                           let m = Range(color.range(at: 1), in: line), let p = Range(color.range(at: 2), in: line) {
                            if line[m] != "unknown" { matrix = String(line[m]) }
                            if line[p] != "unknown" { primaries = String(line[p]) }
                        }
                        hdr = HDRColor(matrix: matrix, primaries: primaries, transfer: transfer,
                                       range: line.contains("(pc,") ? "pc" : "tv")
                    }
                    if let size = ffmpegSizeRegex.firstMatch(in: line, range: range),
                       let w = Range(size.range(at: 1), in: line), let h = Range(size.range(at: 2), in: line) {
                        width = Int(line[w])
                        height = Int(line[h])
                        codedHeight = height
                    }
                }
            } else if firstVideo, line.localizedCaseInsensitiveContains("DOVI configuration record") {
                dolbyVision = true
            } else if firstVideo, let match = ffmpegRotationRegex.firstMatch(in: line, range: range),
                      let value = Range(match.range(at: 1), in: line), let angle = Double(line[value]),
                      abs(angle.truncatingRemainder(dividingBy: 180)) == 90 {
                (width, height) = (height, width)
            }
            if duration == nil {
                duration = parseHMS(line, regex: ffmpegDurationRegex)
            }
        }
        return VideoInfo(codec: codec, duration: duration, audioCodec: audioCodec,
                         localTracks: localOnly ? LocalVideo.Tracks(probe: text) : nil, width: width, height: height,
                         codedHeight: codedHeight, hdr: hdr, dolbyVision: dolbyVision)
    }

    /// Turns yt-dlp's other common failures into a one-line explanation.
    /// (The "needs login" family is handled separately in `finish`.)
    static func friendlyDownloadError(in log: String) -> String? {
        DownloadIssue.classify(log, link: "")?.text
    }
}
