import SwiftUI
import AppKit
import AVFoundation
import AVKit
import Combine

/// A public, directly seekable format the system player can try without browser credentials.
struct ProgressivePreview {
    let url: URL
    let title: String

    static func select(from info: [String: Any], title: String) -> Self? {
        guard info["is_live"] as? Bool != true, info["has_drm"] as? Bool != true,
              let formats = info["formats"] as? [[String: Any]] else { return nil }
        let candidates = formats.compactMap { format -> (height: Int, url: URL)? in
            guard format["protocol"] as? String == "https", format["ext"] as? String == "mp4",
                  let video = format["vcodec"] as? String, video.hasPrefix("avc1") || video == "h264",
                  let audio = format["acodec"] as? String, audio.hasPrefix("mp4a") || audio == "aac",
                  let height = format["height"] as? Int, (1...360).contains(height),
                  format["has_drm"] as? Bool != true,
                  let raw = format["url"] as? String, let url = URL(string: raw),
                  url.scheme == "https", let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
            let allowedHeaders: Set<String> = ["user-agent", "accept", "accept-language", "accept-encoding", "sec-fetch-mode"]
            for headers in [info["http_headers"], format["http_headers"]] {
                if let headers = headers as? [String: String],
                   headers.contains(where: { !allowedHeaders.contains($0.key.lowercased()) && !$0.value.isEmpty }) { return nil }
            }
            return (height, url)
        }
        return candidates.max(by: { $0.height < $1.height }).map { Self(url: $0.url, title: title) }
    }
}

// «Вырезать фрагмент»: a window where the video can be watched (with sound) and the
// beginning and the end of the wanted part are marked, then only that part is downloaded.

/// The link field of the clip window.
final class LinkField: ObservableObject {
    /// The clip window's own field. It keeps what was in it until the program is closed — nothing is
    /// copied into it from the other windows (that used to start preparing a preview by itself).
    static let clip = LinkField()
    @Published var text = ""
}

final class TrimPanel {
    static let shared = TrimPanel()
    private var window: NSWindow?
    private var model: TrimModel?
    var openPreviewFile: URL? {
        guard let asset = model?.player?.currentItem?.asset as? AVURLAsset, asset.url.isFileURL else { return nil }
        return asset.url
    }
    private var closeObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var clickMonitor: Any?

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let model = TrimModel()
        self.model = model
        let hosting = NSHostingController(
            rootView: TrimView(model: model, onClose: { [weak self] in self?.window?.close() })
        )
        let win = NSWindow(contentViewController: hosting)
        win.styleMask = [.titled, .closable]
        win.setLocalizedTitle("Вырезать фрагмент")
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        win.setContentSize(NSSize(width: 660, height: 706))
        win.centerExactlyOnScreen()
        win.makeKeyAndOrderFront(nil)
        window = win
        // Keys, as on YouTube, while a time is not being typed in:
        //  Space — play, pause;  ← / → — 5 s back / forward (Shift: 1 s);  , / . — one frame;
        //  0–9 — jump to that tenth of the video.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak win] event in
            guard let self, let win, event.window === win, let model = self.model, model.previewReady,
                  !(win.firstResponder is NSTextView),
                  !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control) else { return event }
            let shift = event.modifierFlags.contains(.shift)
            // The key codes do not depend on the keyboard layout.
            let digits: [UInt16: Int] = [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
                                         82: 0, 83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9]    // the keypad too
            switch event.keyCode {
            case 49: model.togglePlay()                                   // Space
            case 123: model.nudge(by: shift ? -1 : -5)                    // ←
            case 124: model.nudge(by: shift ? 1 : 5)                      // →
            case 43: model.stepFrame(-1)                                  // ,
            case 47: model.stepFrame(1)                                   // .
            case 34: model.markStartHere()                                // I — the start mark
            case 31: model.markEndHere()                                  // O — the end mark
            default:
                guard let tenth = digits[event.keyCode] else { return event }
                model.jump(toTenth: tenth)
            }
            return nil
        }
        // A click anywhere except a text field takes the cursor out of the link / time fields,
        // so the keys above go to the player and not into the text.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak win] event in
            guard let win, event.window === win, win.firstResponder is NSTextView else { return event }
            let hit = win.contentView?.hitTest(event.locationInWindow)
            var view = hit
            while let v = view {
                if v is NSTextField || v is NSTextView { return event }
                view = v.superview
            }
            win.makeFirstResponder(nil)
            return event
        }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self] _ in
            if let monitor = self?.keyMonitor { NSEvent.removeMonitor(monitor) }
            self?.keyMonitor = nil
            if let monitor = self?.clickMonitor { NSEvent.removeMonitor(monitor) }
            self?.clickMonitor = nil
            self?.model?.shutdown()
            self?.model = nil
            self?.window = nil
        }
    }
}

// MARK: - Model

final class TrimModel: ObservableObject {
    enum Phase: Equatable {
        case empty
        case preparing(Double?)            // nil = the percent isn't known yet
        case ready
        case failed(String, diskAccess: Bool)
    }

    private struct CopyProblem {
        let message: String
        let diskAccess: Bool
        let issue: DownloadIssue?
    }

    private enum ClipPlayback { case inactive, playing, paused }

    private struct PlaybackPosition {
        let time: Double
        let wasPlaying: Bool
        let clip: ClipPlayback
    }

    /// One link, with a stream and a local copy that can prepare at the same time.
    private final class LoadJob {
        enum StreamState { case waiting, playing, unavailable }

        let url: String
        let ytDlp: String
        let ffmpeg: String
        weak var editor: TrimModel?
        var copyPercent: Double?
        var stream: StreamState = .waiting
        var copy: CopyJob?
        var copyProblem: CopyProblem?
        var resumePosition: PlaybackPosition?

        init(url: String, ytDlp: String, ffmpeg: String) {
            self.url = url
            self.ytDlp = ytDlp
            self.ffmpeg = ffmpeg
        }

        func cancelCopy() {
            copy?.cancel()
            copy = nil
        }
    }

    /// Cancellation of the temporary download does not cancel network playback.
    private final class CopyJob {
        let directory = DownloadManager.partialDir.appendingPathComponent("preview-" + UUID().uuidString, isDirectory: true)
        private let lock = NSLock()
        private var stopped = false
        private var process: Process?

        var cancelled: Bool { lock.withLock { stopped } }

        func cancel() {
            lock.withLock {
                stopped = true
                if let process, process.isRunning { process.terminate() }
            }
        }

        func run(_ process: Process) -> Bool {
            lock.withLock {
                guard !stopped, (try? process.run()) != nil else { return false }
                self.process = process
                return true
            }
        }

        func didExit() { lock.withLock { process = nil } }
    }

    let manager = DownloadManager()
    @Published private(set) var phase: Phase = .empty
    @Published private(set) var player: AVPlayer?
    @Published private(set) var duration: Double = 0
    @Published private(set) var current: Double = 0
    @Published private(set) var bufferedRanges: [Range<Double>] = []
    @Published private(set) var isPlaying = false
    @Published private(set) var title: String?
    @Published var start: Double = 0 { didSet { if start != oldValue { clipPlayback = .inactive } } }
    @Published var end: Double = 0 { didSet { if end != oldValue { clipPlayback = .inactive } } }
    @Published var startText = "0:00"
    @Published var endText = "0:00"
    private(set) var duplicateNote = false
    @Published private(set) var queuedNote: String?
    /// The current stream is switching to the local copy of the same video.
    @Published private(set) var refreshing = false
    @Published private(set) var refreshPercent: Double?

    private(set) var issue: DownloadIssue?
    private var job: LoadJob?
    // Main-thread ownership: a copy belongs to the main field until the editor adopts it.
    private static var prefetched: LoadJob?
    private static weak var editingJob: LoadJob?
    // Closing a window releases the player, but a copy already requested by the
    // editor belongs to the cache until it finishes or the same link is reopened.
    private static var finishing: [String: LoadJob] = [:]

    static var protectedPreviewDirectories: Set<String> {
        let openDirectory = TrimPanel.shared.openPreviewFile?.deletingLastPathComponent()
        let active = [prefetched?.copy?.directory, editingJob?.copy?.directory, openDirectory]
        return Set((active + finishing.values.map { $0.copy?.directory })
            .compactMap { $0?.resolvingSymlinksInPath().path })
    }

    static func cancelPrefetch() {
        prefetched?.cancelCopy()
        prefetched = nil
    }

    static func cancelAllCopies() {
        cancelPrefetch()
        editingJob?.cancelCopy()
        finishing.values.forEach { $0.cancelCopy() }
        finishing.removeAll()
    }

    static func prefetch(_ link: String, using manager: DownloadManager) {
        let url = DownloadManager.normalizedURLString(link)
        let key = DownloadLink.key(url)
        if let current = prefetched, DownloadLink.key(current.url) == key { return }
        cancelPrefetch()
        if let active = editingJob, DownloadLink.key(active.url) == key { return }
        guard finishing[key] == nil, PreviewCache.lookup(url, markUsed: false) == nil,
              let ytDlp = manager.ytDlpPath, let ffmpeg = manager.ffmpegPath else { return }
        let job = LoadJob(url: url, ytDlp: ytDlp, ffmpeg: ffmpeg)
        prefetched = job
        loadLocalCopy(for: job)
    }

    private var playingTempDir: URL?
    private var editingKey = ""
    private var loadedKey = ""
    private var timeObserver: Any?
    private var playerObservation: AnyCancellable?
    private var bufferObservation: AnyCancellable?
    private var streamStatus: AnyCancellable?
    private var streamFailure: AnyCancellable?
    private var streamBuffering: AnyCancellable?
    private var copyDeadline: DispatchWorkItem?
    private var streamDeadline: DispatchWorkItem?
    private var stallDeadline: DispatchWorkItem?
    private var cancellables = Set<AnyCancellable>()
    private var endObservation: AnyCancellable?
    private var clipPlayback = ClipPlayback.inactive {
        didSet {
            guard clipPlayback != oldValue else { return }
            player?.currentItem?.forwardPlaybackEndTime = clipPlayback == .inactive
                ? .invalid : CMTime(seconds: min(end, duration), preferredTimescale: 600)
        }
    }

    init() {
        // Invalidate the previous selection synchronously. Debounce only network work.
        LinkField.clip.$text
            .map(DownloadLink.key)
            .removeDuplicates()
            .handleEvents(receiveOutput: { [weak self] key in
                guard let self, self.editingKey != key else { return }
                self.editingKey = key
                self.reset()
                self.manager.resetProbe()
            })
            .debounce(for: .milliseconds(350), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.linkChanged() }
            .store(in: &cancellables)
    }

    var link: String { LinkField.clip.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var linkIsUsable: Bool { ContentView.isCheckable(link) }
    var section: ClipSection {
        ClipSection(start: Double(ClipSection.hundredths(start)) / 100, end: Double(ClipSection.hundredths(end)) / 100)
    }
    private var hasMinimumLength: Bool {
        ClipSection.hundredths(end) - ClipSection.hundredths(start) >= ClipSection.hundredths(minimumGap)
    }
    /// The length of the video: from the viewing copy when it is ready, from the quality check before that
    /// (0 = not known yet).
    var total: Double { duration > 0 ? duration : (manager.probedDuration ?? 0) }
    /// A part can be downloaded as soon as the link is usable and the times make sense — the preview
    /// does not have to be ready (the times may be typed in at once).
    var sectionIsValid: Bool {
        linkIsUsable && editingKey == DownloadLink.key(link) &&
            ClipSection.parse(startText) != nil && ClipSection.parse(endText) != nil &&
            hasMinimumLength && start >= 0 && (total <= 0 || end <= total + 0.05)
    }
    /// Playing and the marks on the timeline need the viewing copy.
    var previewReady: Bool { phase == .ready }
    private var typedByUser = false

    // MARK: Loading the viewing copy

    func linkChanged() {
        guard linkIsUsable else { manager.resetProbe(); return }
        if loadedKey != editingKey { load() }
    }

    private func reset() {
        cancelLoad()
        removePlayer()
        loadedKey = ""
        issue = nil
        queuedNote = nil
        duplicateNote = false
        title = nil
        duration = 0; start = 0; end = 0; current = 0
        typedByUser = false
        refreshing = false
        startText = "0:00"; endText = "0:00"
        phase = .empty
    }

    private func cancelLoad() {
        if Self.editingJob === job { Self.editingJob = nil }
        job?.editor = nil
        job?.cancelCopy()
        job = nil
        stopWatchingStream()
    }

    /// Shows the first seekable preview available. The final clip still uses the chosen quality.
    func load() {
        guard linkIsUsable else { return }
        if loadedKey == editingKey {
            switch phase {
            case .preparing, .ready: return
            case .empty, .failed: break
            }
        }
        let url = DownloadManager.normalizedURLString(link)
        cancelLoad()
        issue = nil
        loadedKey = editingKey
        manager.resetProbe()
        // A usable local copy can open immediately, even when the online format information has expired.
        if let hit = PreviewCache.lookup(url) {
            let asset = AVURLAsset(url: hit.file)
            let seconds = asset.duration.seconds
            if seconds.isFinite, seconds > 0, asset.isPlayable {
                manager.probeQuality(urlString: url)
                title = hit.title
                show(player: AVPlayer(playerItem: AVPlayerItem(asset: asset)), duration: seconds)
                return
            }
        }
        guard let ytDlp = manager.ytDlpPath, let ffmpeg = manager.ffmpegPath else {
            refreshing = false
            phase = .failed(tr("Внутри программы не хватает файлов. Скачай Scorpena заново."), diskAccess: false)
            return
        }
        let job: LoadJob
        let key = DownloadLink.key(url)
        if let running = Self.finishing.removeValue(forKey: key) {
            job = running
            job.stream = .waiting
        } else if let prepared = Self.prefetched, DownloadLink.key(prepared.url) == key {
            job = prepared
            Self.prefetched = nil
        } else {
            job = LoadJob(url: url, ytDlp: ytDlp, ffmpeg: ffmpeg)
        }
        self.job = job
        job.editor = self
        Self.editingJob = job
        phase = .preparing(job.copyPercent)

        // Give the stream a head start. A slow lookup should neither delay the backup download
        // indefinitely nor prevent the stream from being shown when it becomes ready.
        let copyDeadline = DispatchWorkItem { [weak self, weak job] in
            guard let self, let job, self.job === job, job.stream == .waiting else { return }
            Self.loadLocalCopy(for: job)
        }
        self.copyDeadline = copyDeadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: copyDeadline)
        let streamDeadline = DispatchWorkItem { [weak self, weak job] in
            guard let self, let job, self.job === job, job.stream == .waiting else { return }
            self.fallBackToCopy(for: job)
        }
        self.streamDeadline = streamDeadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: streamDeadline)
        manager.probeQuality(urlString: url) { [weak self, weak job] preview in
            guard let self, let job, self.job === job, job.stream == .waiting else { return }
            if let preview { self.tryStreaming(preview, job: job) }
            else { self.fallBackToCopy(for: job) }
        }
    }

    private func fallBackToCopy(for job: LoadJob) {
        guard self.job === job, job.stream != .unavailable else { return }
        if job.stream == .playing {
            job.resumePosition = PlaybackPosition(time: current, wasPlaying: player?.timeControlStatus != .paused, clip: clipPlayback)
            player?.pause()
            typedByUser = true
            refreshing = true
            refreshPercent = job.copyPercent
        }
        job.stream = .unavailable
        stopWatchingStream()
        if let hit = PreviewCache.lookup(job.url) {
            let asset = AVURLAsset(url: hit.file)
            let seconds = asset.duration.seconds
            if seconds.isFinite, seconds > 0, asset.isPlayable {
                showCopy(hit.file, duration: seconds, job: job)
                return
            }
        }
        if let problem = job.copyProblem { showCopyProblem(problem) }
        else { Self.loadLocalCopy(for: job) }
    }

    private func showCopy(_ file: URL, duration: Double, job: LoadJob) {
        job.stream = .unavailable
        stopWatchingStream()
        show(player: AVPlayer(url: file), duration: duration)
        if let position = job.resumePosition {
            job.resumePosition = nil
            seek(to: position.time)
            clipPlayback = position.clip
            if position.wasPlaying { player?.play() }
        }
    }

    private func tryStreaming(_ preview: ProgressivePreview, job: LoadJob) {
        let item = AVPlayerItem(url: preview.url)
        let candidate = AVPlayer(playerItem: item)
        let fallback: () -> Void = { [weak self, weak job] in
            if let job { self?.fallBackToCopy(for: job) }
        }
        streamStatus = item.publisher(for: \.status)
            .combineLatest(item.publisher(for: \.duration), item.publisher(for: \.seekableTimeRanges))
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak job] status, time, ranges in
                guard let self, let job, self.job === job, job.stream != .unavailable else { return }
                if status == .failed { fallback(); return }
                guard status == .readyToPlay, job.stream == .waiting else { return }
                let seconds = time.seconds
                guard seconds.isFinite, seconds > 0 else { return }
                let canSeek = ranges.contains {
                    let range = $0.timeRangeValue
                    return range.start.seconds <= 0.5 && range.end.seconds >= seconds - 0.5
                }
                guard canSeek else { return }
                self.cancelStartupDeadlines()
                job.stream = .playing
                if job.copyProblem == nil { Self.loadLocalCopy(for: job) }
                self.title = preview.title
                self.show(player: candidate, duration: seconds)
            }
        streamFailure = NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { _ in fallback() }
        streamBuffering = candidate.publisher(for: \.timeControlStatus)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak job, weak candidate] status in
                guard let self, let job, let candidate, self.job === job,
                      job.stream == .playing, self.player === candidate else { return }
                self.stallDeadline?.cancel()
                if status == .waitingToPlayAtSpecifiedRate {
                    let deadline = DispatchWorkItem(block: fallback)
                    self.stallDeadline = deadline
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: deadline)
                }
            }
    }

    private func stopWatchingStream() {
        cancelStartupDeadlines()
        streamStatus = nil
        streamFailure = nil
        streamBuffering = nil
        stallDeadline?.cancel()
        stallDeadline = nil
    }

    private func cancelStartupDeadlines() {
        copyDeadline?.cancel()
        copyDeadline = nil
        streamDeadline?.cancel()
        streamDeadline = nil
    }

    private static func loadLocalCopy(for job: LoadJob) {
        guard job.copy == nil else { return }
        let copy = CopyJob()
        job.copy = copy
        let dir = copy.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ffmpegDir = (job.ffmpeg as NSString).deletingLastPathComponent

        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                if copy.cancelled { try? FileManager.default.removeItem(at: dir) }
            }
            var log = ""
            var sawAuth = false
            var safariBlocked = false
            var found: URL?
            var foundTitle: String?
            for cookieArgs in DownloadManager.metadataCookieArgs(trySafari: true) {
                if copy.cancelled { return }
                let result = Self.downloadViewingCopy(job: copy, ytDlp: job.ytDlp, ffmpegDir: ffmpegDir, url: job.url, dir: dir,
                                                      cookieArgs: cookieArgs) { percent in
                    DispatchQueue.main.async {
                        guard job.copy === copy else { return }
                        job.copyPercent = percent
                        guard job.stream != .playing, let editor = job.editor else { return }
                        if editor.refreshing { editor.refreshPercent = percent } else { editor.phase = .preparing(percent) }
                    }
                }
                log = result.log
                if let file = result.file { found = file; foundTitle = result.title; break }
                let lower = result.log.lowercased()
                let blocked = DownloadManager.safariCookiesBlocked(in: lower, cookieArgs: cookieArgs)
                safariBlocked = safariBlocked || blocked
                if DownloadManager.isAuthWall(lower) || DownloadManager.browserCookiesFailed(in: lower, cookieArgs: cookieArgs) {
                    sawAuth = true
                    continue
                }
                sawAuth = false
                safariBlocked = false
                break
            }
            if copy.cancelled { return }
            let playable = found.flatMap { Self.makePlayable(file: $0, ffmpeg: job.ffmpeg, job: copy) }
            if copy.cancelled { return }
            let seconds = playable.map { AVURLAsset(url: $0).duration.seconds } ?? 0
            DispatchQueue.main.async {
                guard job.copy === copy else {
                    try? FileManager.default.removeItem(at: dir)
                    return
                }
                job.copy = nil
                if prefetched === job { prefetched = nil }
                let key = DownloadLink.key(job.url)
                if finishing[key] === job { finishing[key] = nil }
                if let playable, seconds.isFinite, seconds > 0 {
                    // Reopening the link reuses the finished local copy.
                    let stored = PreviewCache.store(file: playable, link: job.url, title: foundTitle)
                    // The running stream must not jump to zero when its disk copy arrives.
                    guard job.stream != .playing, let editor = job.editor else {
                        try? FileManager.default.removeItem(at: dir)
                        return
                    }
                    editor.title = foundTitle
                    editor.showCopy(stored ?? playable, duration: seconds, job: job)
                    if stored != nil { try? FileManager.default.removeItem(at: dir) }
                    else { editor.playingTempDir = dir }
                } else {
                    try? FileManager.default.removeItem(at: dir)
                    guard let editor = job.editor else { return }
                    let issue = DownloadIssue.classify(log, link: job.url, canChangeQuality: false)
                    let message = sawAuth
                        ? DownloadManager.authWallMessage(fdaBlocked: safariBlocked, link: job.url)
                        : (DownloadManager.friendlyDownloadError(in: log)
                           ?? tr("Не получилось открыть ролик для просмотра."))
                    let problem = CopyProblem(message: issue?.text ?? message, diskAccess: sawAuth && safariBlocked && issue == nil, issue: issue)
                    if issue == nil && !sawAuth && job.stream != .playing {
                        DiagnosticReporter.noteDownloadFailure(category: "ошибка предпросмотра", source: job.url, log: log)
                    }
                    job.copyProblem = problem
                    if job.stream == .unavailable { editor.showCopyProblem(problem) }
                }
            }
        }
    }

    private func showCopyProblem(_ problem: CopyProblem) {
        refreshing = false
        removePlayer()
        issue = problem.issue
        phase = .failed(problem.message, diskAccess: problem.diskAccess)
    }

    /// Returns the file and the title, or nil with the log of what went wrong.
    private static func downloadViewingCopy(job: CopyJob, ytDlp: String, ffmpegDir: String, url: String, dir: URL,
                                            cookieArgs: [String], progress: @escaping (Double) -> Void)
        -> (file: URL?, title: String?, log: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ytDlp)
        p.arguments = DownloadIssue.liveArguments + [
            "--newline", "--no-color", "--no-playlist", "--no-simulate", "--progress",
            "--break-match-filters", DownloadIssue.fileFilter,   // a link to an ordinary file is not a video
            "--ffmpeg-location", ffmpegDir,
            "--retries", "10", "--socket-timeout", "20", "--concurrent-fragments", "5",
            "--print", "before_dl:SCORPENA_TITLE|%(title)s",
            "-f", "bv*[height<=360][vcodec^=avc1]+ba[ext=m4a]/b[height<=360][vcodec^=avc1]/bv*[height<=360]+ba/b[height<=360]/bv*+ba/b",
            "-S", "res:360,vcodec:h264,acodec:aac,ext:mp4:m4a",
            "--merge-output-format", "mp4",
            "-P", "home:" + dir.path, "-o", "preview.%(ext)s",
        ] + DownloadManager.jsRuntimeArgs() + cookieArgs + [url]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = DownloadManager.toolSearchPath(ytDlp: ytDlp, extraFirst: [ffmpegDir])
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out

        var log = ""
        var title: String?
        var buffer = Data()
        let queue = DispatchQueue(label: "trim.read")
        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            queue.sync {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    let line = String(decoding: lineData, as: UTF8.self)
                    log += line + "\n"
                    if line.hasPrefix("SCORPENA_TITLE|") { title = String(line.dropFirst("SCORPENA_TITLE|".count)) }
                    else if line.hasPrefix("[download]"), let percent = Self.percent(in: line) { progress(percent) }
                }
            }
        }
        guard job.run(p) else { return (nil, nil, "yt-dlp не запустился") }
        p.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        queue.sync {}
        job.didExit()
        guard p.terminationStatus == 0 else { return (nil, nil, log) }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let file = files.first { $0.lastPathComponent.hasPrefix("preview.") && !$0.lastPathComponent.hasSuffix(".part") }
        return (file, title, log)
    }

    private static func percent(in line: String) -> Double? {
        guard let range = line.range(of: #"\d+(\.\d+)?%"#, options: .regularExpression) else { return nil }
        return Double(line[range].dropLast()).map { min(1, $0 / 100) }
    }

    /// The viewing copy plays in the system player; if the site gave something else, it is converted.
    private static func makePlayable(file: URL, ffmpeg: String, job: CopyJob) -> URL? {
        if AVURLAsset(url: file).isPlayable { return file }
        let out = file.deletingLastPathComponent().appendingPathComponent("preview-play.mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-y", "-i", file.path, "-vf", "scale=-2:360", "-c:v", "libx264", "-preset", "veryfast",
                       "-crf", "30", "-c:a", "aac", "-movflags", "+faststart", out.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard job.run(p) else { return nil }
        p.waitUntilExit()
        job.didExit()
        return p.terminationStatus == 0 && AVURLAsset(url: out).isPlayable ? out : nil
    }

    private func show(player: AVPlayer, duration seconds: Double) {
        refreshing = false
        duration = seconds.isFinite && seconds > 0 ? seconds : 0
        if typedByUser, hasMinimumLength {
            // The times were typed in while the preview was being prepared: they stay.
            start = min(start, max(0, duration - minimumGap))
            end = min(end, duration)
        } else {
            start = 0
            end = duration
        }
        startText = ClipSection.mark(start)
        endText = ClipSection.mark(end)
        current = 0
        removePlayer()
        self.player = player
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.04, preferredTimescale: 600),
                                                      queue: .main) { [weak self] time in self?.tick(time.seconds) }
        playerObservation = player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in self?.isPlaying = (status != .paused) }
        if duration > 0, let item = player.currentItem {
            endObservation = NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] _ in
                    guard let self, let item, self.player?.currentItem === item,
                          self.clipPlayback == .playing, !self.refreshing else { return }
                    self.playClipFromStart()
                }
            if (item.asset as? AVURLAsset)?.url.isFileURL == true {
                bufferedRanges = [0..<duration]
            } else {
                let end = duration
                bufferObservation = item.publisher(for: \.loadedTimeRanges)
                    .removeDuplicates()
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self, weak item] ranges in
                        guard let self, let item, self.player?.currentItem === item else { return }
                        // Seeking can replace or temporarily clear AVPlayer's reported ranges.
                        let updated = Self.bufferedRanges(from: ranges.map(\.timeRangeValue), duration: end,
                                                          keeping: self.bufferedRanges)
                        if updated != self.bufferedRanges { self.bufferedRanges = updated }
                    }
            }
        }
        phase = duration > 0 ? .ready : .failed(tr("Не получилось открыть ролик для просмотра."), diskAccess: false)
    }

    /// Remember the parts reported for this preview and keep gaps that have never been buffered.
    static func bufferedRanges(from ranges: [CMTimeRange], duration: Double,
                               keeping previous: [Range<Double>] = []) -> [Range<Double>] {
        guard duration.isFinite, duration > 0 else { return [] }
        let valid = ranges.compactMap { range -> Range<Double>? in
            let lower = range.start.seconds
            let upper = range.end.seconds
            guard lower.isFinite, upper.isFinite else { return nil }
            let start = max(0, lower)
            let end = min(duration, upper)
            return start < end ? start..<end : nil
        }
        var merged: [Range<Double>] = []
        for range in (previous + valid).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let previous = merged.last, previous.upperBound >= range.lowerBound {
                merged[merged.count - 1] = previous.lowerBound..<max(previous.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private func tick(_ time: Double) {
        guard time.isFinite else { return }
        current = time
    }

    private func removePlayer() {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        playerObservation = nil
        bufferObservation = nil
        endObservation = nil
        bufferedRanges = []
        player?.pause()
        player = nil
        isPlaying = false
        clipPlayback = .inactive
        if let playingTempDir { try? FileManager.default.removeItem(at: playingTempDir) }
        playingTempDir = nil
    }

    func shutdown() {
        if let job, job.copy != nil || (job.stream == .waiting && job.copyProblem == nil) {
            job.editor = nil
            job.resumePosition = nil
            Self.editingJob = nil
            Self.finishing[DownloadLink.key(job.url)] = job
            Self.loadLocalCopy(for: job)
            self.job = nil
        }
        reset()
        cancellables.removeAll()
    }

    // MARK: Watching

    func togglePlay() {
        guard let player else { return }
        if player.timeControlStatus != .paused || clipPlayback == .playing {
            if clipPlayback == .playing { clipPlayback = .paused }
            player.pause()
            return
        }
        if clipPlayback == .paused {
            clipPlayback = .playing
            if current < start || current >= end { seek(to: start) }
        } else if current >= duration - 0.05 {
            seek(to: 0)
        }
        player.play()
    }

    func seek(to time: Double) {
        guard let player else { return }
        let t = min(max(0, time), duration)
        if t < start || t >= end { clipPlayback = .inactive }
        current = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// A fresh preview starts at the mark. A pause within the loop resumes in place.
    func toggleClipPlayback() {
        guard let player, phase == .ready, sectionIsValid else { return }
        if player.timeControlStatus != .paused || clipPlayback != .inactive {
            togglePlay()
        } else {
            playClipFromStart()
        }
    }

    private func playClipFromStart() {
        guard let player, phase == .ready, sectionIsValid else { return }
        clipPlayback = .playing
        seek(to: start)
        player.play()
    }

    func clickTimeline(at time: Double) {
        if time <= start, sectionIsValid {
            playClipFromStart()
        } else {
            seek(to: time)
        }
    }

    // MARK: Marking

    /// The two marks never cross: the start stays at least this far before the end.
    private let minimumGap = 0.2

    /// «Начало здесь»: if the video is already past the end mark, the end moves to the very end.
    func markStartHere() { place(start: current, pushingEnd: true) }

    /// «Конец здесь»: if the video is before the start mark, the start moves to the very beginning.
    func markEndHere() { place(end: current, pushingStart: true) }

    /// Dragging a handle: it stops against the other one.
    func dragStart(_ time: Double) {
        start = min(max(0, time), max(0, end - minimumGap))
        startText = ClipSection.mark(start)
        seek(to: start)
    }

    func dragEnd(_ time: Double) {
        end = max(min(duration, time), min(duration, start + minimumGap))
        endText = ClipSection.mark(end)
        seek(to: end)
    }

    private func place(start newStart: Double, pushingEnd: Bool) {
        var s = min(max(0, newStart), max(0, duration - minimumGap))
        if pushingEnd, s > end - minimumGap { end = duration }
        s = min(s, max(0, end - minimumGap))
        start = s
        startText = ClipSection.mark(start)
        endText = ClipSection.mark(end)
    }

    private func place(end newEnd: Double, pushingStart: Bool) {
        var e = min(max(0, newEnd), duration)
        if pushingStart, e < start + minimumGap { start = 0 }
        e = max(e, min(duration, start + minimumGap))
        end = e
        startText = ClipSection.mark(start)
        endText = ClipSection.mark(end)
    }

    /// Typing a time: it counts at once (so «Скачать фрагмент» can be pressed right after typing).
    func startTextEdited() {
        if let value = ClipSection.parse(startText) { start = max(0, value); typedByUser = true }
    }

    func endTextEdited() {
        if let value = ClipSection.parse(endText) { end = max(0, value); typedByUser = true }
    }

    func commitStartText() {
        guard let value = ClipSection.parse(startText) else { return }
        typedByUser = true
        start = value
    }

    func commitEndText() {
        guard let value = ClipSection.parse(endText) else { return }
        typedByUser = true
        end = value
    }

    /// A step back or forward in the video.
    func nudge(by seconds: Double) {
        guard phase == .ready else { return }
        seek(to: current + seconds)
    }

    /// «,» and «.» (as on YouTube): one frame back or forward, with the video paused.
    func stepFrame(_ direction: Int) {
        guard phase == .ready, let item = player?.currentItem else { return }
        player?.pause()
        clipPlayback = .inactive
        item.step(byCount: direction)
        current = min(max(0, item.currentTime().seconds), duration)
    }

    /// Keys 0–9: jump to that tenth of the video.
    func jump(toTenth tenth: Int) {
        guard phase == .ready else { return }
        seek(to: duration * Double(tenth) / 10)
    }


    // MARK: Downloading the part

    /// Puts the marked part into the download queue, with the choices of the main window.
    /// The part of the whole file's size that the marks cover.
    private func clipExpectedBytes(height: Int?, audioOnly: Bool, stripAudio: Bool) -> Int64? {
        guard total > 0, let whole = manager.expectedSize(height: height, audioOnly: audioOnly, stripAudio: stripAudio) else { return nil }
        return Int64(Double(whole) * (end - start) / total)
    }

    func downloadClip(audioOnly: Bool, qualityHeight: Int, stripAudio: Bool, destination: URL) {
        guard sectionIsValid else { return }
        commitStartText(); commitEndText()      // a time typed a moment ago and not confirmed yet
        guard sectionIsValid else { return }
        let section = self.section
        let maxHeight = manager.selectedHeight(qualityHeight)
        let item = QueuedDownload(url: link, destination: destination, maxHeight: maxHeight,
                                  audioOnly: audioOnly, stripAudio: stripAudio,
                                  videoFormat: .current, audioFormat: .current,
                                  knownTitle: title, section: section,
                                  expectedBytes: clipExpectedBytes(height: maxHeight, audioOnly: audioOnly, stripAudio: stripAudio),
                                  exactHeight: maxHeight != nil)
        if DownloadQueue.shared.isActive(url: link, audioOnly: audioOnly, section: section) {
            duplicateNote = true
            queuedNote = tr("Этот отрывок уже скачивается или стоит в очереди")
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.queuedNote = nil }
            return
        }
        DownloadQueue.shared.submitUnlessDownloaded(item) { [weak self] in
            guard self?.editingKey == DownloadLink.key(item.url) else { return }
            self?.duplicateNote = false
            self?.queuedNote = tr("Фрагмент добавлен в загрузки. Выбери ещё один или закрой окно")
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self?.queuedNote = nil }
        }
    }
}

// MARK: - Window content

/// Plays the video without the system controls: the timeline below is our own.
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

struct TrimView: View {
    @ObservedObject var model: TrimModel
    var onClose: () -> Void

    @ObservedObject private var link = LinkField.clip
    @FocusState private var linkFocused: Bool
    @ObservedObject private var manager: DownloadManager
    @ObservedObject private var languageSettings = LanguageSettings.shared
    @AppStorage("qualityHeight") private var qualityHeight = 0
    @AppStorage("videoNoAudio") private var videoNoAudio = false
    @AppStorage(VideoFormat.key) private var videoFormat = VideoFormat.mp4.rawValue
    @AppStorage(AudioFormat.key) private var audioFormat = AudioFormat.mp3.rawValue
    @AppStorage("downloadMode") private var downloadMode = "video"
    @AppStorage("destinationFolder") private var destinationPath: String =
        (FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path) ?? NSHomeDirectory()

    init(model: TrimModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _manager = ObservedObject(wrappedValue: model.manager)
    }

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                linkField
                // The same line as under the main window's field.
                let hint = ContentView.linkHint(link.text)
                HStack {
                    Text(hint?.text ?? " ").foregroundStyle(hint?.color ?? .secondary).opacity(hint == nil ? 0 : 1)
                    Spacer(minLength: 0)
                }
                .font(.caption)
            }
            playerArea
            // The controls are there from the start. The timeline and the «здесь» buttons wait for the
            // preview; the times and the choices work as soon as there is a link, so a part whose times
            // are known can be cut at once.
            TrimTimeline(model: model)
                .disabled(!model.previewReady)
                .opacity(model.previewReady ? 1 : 0.4)
            markRow
            optionsRow
                .disabled(!model.linkIsUsable)
                .opacity(model.linkIsUsable ? 1 : 0.4)
            Spacer(minLength: 0)
            bottomRow
        }
        .padding(EdgeInsets(top: 20, leading: 24, bottom: 18, trailing: 24))
        .frame(width: 660, height: 724)
        .onAppear { model.linkChanged() }
        // Once the window starts working on the video, the cursor leaves the link field, so the keys work.
        .onChange(of: workStarted) { started in if started { linkFocused = false } }
        // If it didn't start (say, a half-typed link), the cursor leaves by itself 2 s after the last change.
        .task(id: link.text) {
            guard model.linkIsUsable else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { linkFocused = false }
        }
    }

    private var workStarted: Bool {
        switch model.phase {
        case .preparing, .ready: return true
        default: return false
        }
    }

    // MARK: Pieces

    private var linkField: some View {
        HStack(spacing: 8) {
            Image(systemName: "link").font(.title3).foregroundStyle(.secondary)
            TextField(tr("Вставь ссылку на видео"), text: $link.text)
                .textFieldStyle(.plain)
                .font(.title3)
                .lineLimit(1)
                .disableAutocorrection(true)
                .focused($linkFocused)
                .onSubmit { model.load(); linkFocused = false }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))
    }

    /// The frame is always 16:9 and as wide as the window; whatever is inside (a message, the video)
    /// is laid over it and can never change its shape.
    private var playerArea: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay { playerContent }
            .overlay(alignment: .bottomLeading) {
                if model.phase == .ready {
                    Text(tr("Просмотр в сниженном качестве. Скачается в том, что выбрано ниже"))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(8)
                }
            }
            .overlay(alignment: .bottomTrailing) { KeysHint() }
    }

    private var playerContent: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.9))
            switch model.phase {
            case .empty:
                Text(tr("Вставь ссылку и ролик откроется здесь"))
                    .foregroundStyle(.white.opacity(0.6))
            case .preparing(let percent):
                VStack(spacing: 10) {
                    if let percent {
                        ProgressView(value: percent).frame(width: 220)
                        Text(trf("Готовлю просмотр… %d%%", Int(percent * 100))).foregroundStyle(.white.opacity(0.75))
                    } else {
                        ProgressView().controlSize(.small)
                        Text(tr("Готовлю просмотр…")).foregroundStyle(.white.opacity(0.75))
                    }
                }
            case .failed(let message, let diskAccess):
                VStack(spacing: 10) {
                    DownloadIssueDetails(codes: model.issue?.countries ?? [], alignment: .center) {
                        Text(model.issue?.text ?? retranslated(message) ?? message)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    if diskAccess {
                        Button(tr("Открыть настройки")) { DiskAccessSettings.open() }
                        .buttonStyle(SoftPillStyle(compact: true))
                    }
                }
                .padding(20)
            case .ready:
                PlayerSurface(player: model.player)
                    .opacity(model.refreshing ? 0.35 : 1)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                // The system player view swallows clicks, so a clear layer on top catches them:
                // a click plays or pauses.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { model.togglePlay() }
                if model.refreshing {
                    VStack(spacing: 10) {
                        if let percent = model.refreshPercent {
                            ProgressView(value: percent).frame(width: 220)
                            Text(trf("Готовлю просмотр… %d%%", Int(percent * 100))).foregroundStyle(.white.opacity(0.85))
                        } else {
                            ProgressView().controlSize(.small)
                            Text(tr("Готовлю просмотр…")).foregroundStyle(.white.opacity(0.85))
                        }
                    }
                } else if !model.isPlaying {
                    Image(systemName: "play.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 54)
                        .background(Circle().fill(Color.black.opacity(0.45)))
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private enum TimeField { case start, end }
    @FocusState private var focusedTime: TimeField?
    @State private var previousFocus: TimeField?

    private var markRow: some View {
        HStack(spacing: 18) {
            markGroup(title: tr("Начало"), field: .start, text: $model.startText,
                      edited: { model.startTextEdited() }, commit: { model.commitStartText()},
                      button: tr("Начало здесь")) { model.markStartHere() }
            markGroup(title: tr("Конец"), field: .end, text: $model.endText,
                      edited: { model.endTextEdited() }, commit: { model.commitEndText() },
                      button: tr("Конец здесь")) { model.markEndHere() }
        }
        .opacity(model.linkIsUsable ? 1 : 0.4)
        .onChange(of: focusedTime) { now in
            // Leaving a field confirms what was typed in it.
            if previousFocus == .start, now != .start { model.commitStartText() }
            if previousFocus == .end, now != .end { model.commitEndText() }
            previousFocus = now
        }
    }

    private func markGroup(title: String, field: TimeField, text: Binding<String>,
                           edited: @escaping () -> Void, commit: @escaping () -> Void,
                           button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField("", text: text, onCommit: commit)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.center)
                .frame(width: 96)
                .font(.system(.body, design: .monospaced))
                .focused($focusedTime, equals: field)
                .onChange(of: text.wrappedValue) { _ in if focusedTime == field { edited() } }
                .disabled(!model.linkIsUsable)
            Button(action: action) { Text(button) }
                .buttonStyle(SoftPillStyle(compact: true))
                .disabled(!model.previewReady)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var optionsRow: some View {
        VStack(spacing: 10) {
            HStack(spacing: 20) {
                FormatSegments(title: tr("Видео"),
                               options: VideoFormat.allCases.map { ($0.rawValue, $0.title) },
                               selected: videoFormat, active: downloadMode == "video", disabled: false) { picked in
                    videoFormat = picked
                    downloadMode = "video"
                }
                FormatSegments(title: tr("Звук"),
                               options: AudioFormat.allCases.map { ($0.rawValue, $0.title) },
                               selected: audioFormat, active: downloadMode == "audio", disabled: false) { picked in
                    audioFormat = picked
                    downloadMode = "audio"
                }
            }
            // Sound only has no picture to choose the quality of.
            HStack(spacing: 8) {
                if downloadMode != "audio" {
                    Toggle(tr("без звука"), isOn: $videoNoAudio)
                        .toggleStyle(.checkbox)
                    Text("·")
                    QualityPicker(manager: manager, stripAudio: videoNoAudio, height: $qualityHeight)
                }
            }
            .frame(minHeight: 20)
            .font(.caption)
            .foregroundStyle(.secondary)
            Text(sizeText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    /// «Фрагмент: 1:53 · ≈ 38 МБ (весь ролик: 214 МБ)» — the size is a guess from the whole video's size.
    private var sizeText: String {
        let length = ClipSection.mark(model.section.length)
        var text = tr("Фрагмент:") + " " + length
        let height = (qualityHeight == 0 || !manager.availableHeights.contains(qualityHeight))
            ? manager.availableHeights.first : qualityHeight
        let whole: Int64? = downloadMode == "audio" ? (audioFormat == AudioFormat.mp3.rawValue ? manager.approxAudioBytes : nil)
            : manager.expectedSize(height: height, audioOnly: false, stripAudio: videoNoAudio)
        if let whole, model.total > 0 {
            let part = Int64(Double(whole) * (model.end - model.start) / model.total)
            text += " · ≈ " + ContentView.formatBytes(part) + " (" + tr("весь ролик:") + " " + ContentView.formatBytes(whole) + ")"
        }
        return text
    }

    private var bottomRow: some View {
        VStack(spacing: 8) {
            // Notes have a line of their own: beside the buttons they squeezed the labels into two lines.
            Group {
                if model.linkIsUsable && ClipSection.parse(model.startText) == nil {
                    Text(tr("Проверь время начала фрагмента")).foregroundStyle(.red)
                } else if model.linkIsUsable && ClipSection.parse(model.endText) == nil {
                    Text(tr("Проверь время конца фрагмента")).foregroundStyle(.red)
                } else if let note = model.queuedNote {
                    Text(note).foregroundStyle(model.duplicateNote ? .red : .green)
                } else {
                    Text(" ")
                }
            }
            .font(.caption)
            HStack(spacing: 10) {
                Button {
                    model.toggleClipPlayback()
                } label: {
                    Label(model.isPlaying ? tr("Пауза") : tr("Посмотреть фрагмент"),
                          systemImage: model.isPlaying ? "pause.fill" : "play.fill")
                        .lineLimit(1)
                        .fixedSize()
                        .frame(width: 190)
                }
                .buttonStyle(SoftPillStyle())
                .disabled(!model.previewReady || !model.sectionIsValid)
                Spacer()
                Button { onClose() } label: { Text(tr("Закрыть")).lineLimit(1).fixedSize() }
                    .buttonStyle(SoftPillStyle())
                Button {
                    model.downloadClip(audioOnly: downloadMode == "audio", qualityHeight: qualityHeight,
                                       stripAudio: videoNoAudio, destination: URL(fileURLWithPath: destinationPath))
                } label: { Text(tr("Скачать фрагмент")).lineLimit(1).fixedSize() }
                    .buttonStyle(PrimaryPillStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.sectionIsValid)
            }
        }
    }
}

// MARK: - Timeline with two handles

private struct TrimTimeline: View {
    @ObservedObject private var languageSettings = LanguageSettings.shared   // texts below are looked up on every redraw
    @ObservedObject var model: TrimModel
    private let handleWidth: CGFloat = 12
    private enum DragTarget { case start(Double), end(Double), playhead }
    @State private var dragTarget: DragTarget?

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { proxy in
                let width = proxy.size.width
                let usable = max(1, width - handleWidth)
                let scale = model.duration > 0 ? usable / model.duration : 0
                ZStack(alignment: .leading) {
                    // The whole video.
                    Capsule().fill(Color.primary.opacity(0.12)).frame(height: 6)
                        .padding(.horizontal, handleWidth / 2)
                    // A separate lane stays visible even when the whole clip is selected.
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.10))
                        ForEach(model.bufferedRanges, id: \.self) { range in
                            Capsule().fill(Color.primary.opacity(0.38))
                                .frame(width: CGFloat(range.upperBound - range.lowerBound) * scale, height: 3)
                                .offset(x: CGFloat(range.lowerBound) * scale)
                        }
                    }
                    .frame(width: usable, height: 3)
                    .clipShape(Capsule())
                    .offset(x: handleWidth / 2, y: 7)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    // The wanted part.
                    Capsule().fill(Color.accentColor)
                        .frame(width: max(0, CGFloat(model.end - model.start) * scale), height: 6)
                        .offset(x: handleWidth / 2 + CGFloat(model.start) * scale)
                    // Where the video is now.
                    Rectangle().fill(Color.primary)
                        .frame(width: 2, height: 30)
                        .offset(x: handleWidth / 2 + CGFloat(model.current) * scale - 1)
                        .allowsHitTesting(false)
                    handle(at: model.start, scale: scale)
                    handle(at: model.end, scale: scale)
                }
                .frame(height: 34)
                .contentShape(Rectangle())
                .gesture(trackGesture(scale: max(scale, 0.0001)))
            }
            .frame(height: 34)
            HStack {
                Text(ClipSection.clock(0))
                Spacer()
                Text(trf("Сейчас %@ из %@", ClipSection.clock(model.current), ClipSection.clock(model.duration)))
                Spacer()
                Text(ClipSection.clock(model.duration))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
    }

    private func trackGesture(scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let delta = value.translation.width
                if dragTarget == nil {
                    // A plain click never shifts a mark, even on a very long video.
                    guard abs(delta) >= 3 else { return }
                    let x = value.startLocation.x - handleWidth / 2
                    let nearStart = abs(x - CGFloat(model.start) * scale) <= handleWidth / 2
                    let nearEnd = abs(x - CGFloat(model.end) * scale) <= handleWidth / 2
                    // When a short selection hides one handle under the other, pull them apart.
                    if nearStart && (!nearEnd || delta < 0) { dragTarget = .start(model.start) }
                    else if nearEnd { dragTarget = .end(model.end) }
                    else { dragTarget = .playhead }
                }
                switch dragTarget {
                case .start(let initial): model.dragStart(initial + Double(delta / scale))
                case .end(let initial): model.dragEnd(initial + Double(delta / scale))
                case .playhead: model.seek(to: Double((value.location.x - handleWidth / 2) / scale))
                case nil: break
                }
            }
            .onEnded { value in
                defer { dragTarget = nil }
                guard dragTarget == nil else { return }
                let x = value.startLocation.x - handleWidth / 2
                let onStart = abs(x - CGFloat(model.start) * scale) <= handleWidth / 2
                model.clickTimeline(at: onStart ? model.start : Double(x / scale))
            }
    }

    private func handle(at time: Double, scale: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.accentColor, lineWidth: 1.5))
            .frame(width: handleWidth, height: 24)
            .offset(x: CGFloat(time) * scale)
    }
}


// MARK: - Quality choice shared by the clip window and the queue window

/// «Выбор качества: …» — the one menu of the main, queue and clip windows: nothing is known until
/// the link's automatic quality check is done, then every height with its size.
struct QualityPicker: View {
    @ObservedObject private var languageSettings = LanguageSettings.shared   // texts below are looked up on every redraw
    @ObservedObject var manager: DownloadManager
    let stripAudio: Bool
    @Binding var height: Int

    private var choices: [Int] { manager.availableHeights }

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                Button { height = 0 } label: {
                    if height == 0 { Label(maxLabel, systemImage: "checkmark") } else { Text(maxLabel) }
                }
                ForEach(choices, id: \.self) { h in
                    Button { height = h } label: {
                        if height == h { Label(menuLabel(h), systemImage: "checkmark") } else { Text(menuLabel(h)) }
                    }
                }
            } label: {
                Text(tr("Выбор качества:") + " " + (height == 0 || !choices.contains(height) ? maxLabel : menuLabel(height)))
                    .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .onChange(of: choices) { heights in
                if height != 0, !heights.contains(height) { height = 0 }
            }
            // The turning ring stands beside the menu while the qualities are being counted
            // (a spinner inside a menu button is not drawn by the system).
            if manager.isProbing { DotsSpinner() }
        }
    }

    private var maxLabel: String {
        guard !manager.availableHeights.isEmpty else { return tr("Максимально доступное") }
        if let bytes = manager.expectedSize(height: nil, audioOnly: false, stripAudio: stripAudio) {
            return trf("Максимальное: %@", "≈ " + ContentView.formatBytes(bytes))
        }
        return tr("Максимальное")
    }

    private func menuLabel(_ h: Int) -> String {
        let name = "\(h)p"
        if let bytes = manager.expectedSize(height: h, audioOnly: false, stripAudio: stripAudio) {
            return "\(name), ≈ " + ContentView.formatBytes(bytes)
        }
        return name
    }
}


// MARK: - The keys of the clip window

/// A small keyboard in the corner of the video: with the pointer over it, the list of keys opens on a
/// see-through panel; with the pointer gone, it folds back. The keys are drawn as little keys (the same in
/// every language and keyboard layout), the explanations are small text beside them.
struct KeysHint: View {
    @State private var open: Bool
    @ObservedObject private var languageSettings = LanguageSettings.shared

    init(startOpen: Bool = false) { _open = State(initialValue: startOpen) }

    private enum Cap { case space, text(String) }

    private static let rows: [(keys: [Cap], text: String)] = [
        ([.space], "пауза и воспроизведение"),
        ([.text("←"), .text("→")], "перемотка на 5 секунд"),
        ([.text("⇧"), .text("←"), .text("→")], "точная перемотка на 1 секунду"),
        ([.text(","), .text(".")], "покадровая перемотка"),
        ([.text("I"), .text("O")], "отметить начало и конец отрезка"),
        ([.text("0–9")], "быстрый переход по видео (5 это середина)"),
    ]

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if open {
                VStack(alignment: .leading, spacing: 5) {
                    Text(tr("Клавиши")).font(.caption.weight(.semibold))
                    ForEach(Array(Self.rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 8) {
                            HStack(spacing: 3) {
                                ForEach(Array(row.keys.enumerated()), id: \.offset) { _, cap in keycap(cap) }
                            }
                            .frame(width: 92, alignment: .leading)
                            Text(tr(row.text)).font(.system(size: 10))
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.62)))
                .transition(.opacity)
            } else {
                Image(systemName: "keyboard")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(6)
                    .background(Circle().fill(Color.black.opacity(0.4)))
                    .transition(.opacity)
            }
        }
        .padding(10)
        .contentShape(Rectangle())
        .onHover { open = $0 }
        .animation(.easeOut(duration: 0.15), value: open)
    }

    @ViewBuilder
    private func keycap(_ cap: Cap) -> some View {
        Group {
            switch cap {
            case .space: Image(systemName: "space").font(.system(size: 10, weight: .medium)).frame(width: 34)
            case .text(let symbol): Text(symbol).font(.system(size: 10, weight: .medium, design: .rounded)).frame(minWidth: 12)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.16)))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5))
    }
}
