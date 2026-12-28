import AppKit
import Combine
import SwiftUI

/// Which playlist a queued video came from (the history keeps the playlist as one entry).
struct PlaylistInfo {
    let id: UUID
    let title: String?
    let listURL: String
    let thumbnail: URL?
    var folder: URL? = nil
}

private struct ActiveDownloadKey: Hashable {
    let link: String
    let audioOnly: Bool
    // Whole downloads keep their link-level duplicate guard. Clips can be
    // exported concurrently with different settings or into different folders.
    let clipSettings: String?
    let folder: String?
    let source: LocalVideo?
}

/// One link waiting for its turn, with the choices made when it was added.
struct QueuedDownload: Identifiable {
    private(set) var id = UUID()
    let url: String
    var destination: URL
    let maxHeight: Int?
    let audioOnly: Bool
    let stripAudio: Bool
    let videoFormat: VideoFormat
    let audioFormat: AudioFormat
    /// Set for videos taken from a playlist: the title and cover are already known.
    var knownTitle: String? = nil
    var thumbnail: URL? = nil
    var playlist: PlaylistInfo? = nil
    /// Set when only a part of the video is wanted.
    var section: ClipSection? = nil
    /// Finished bytes awaiting a destination after a relaunch.
    var preparedFile: DownloadManager.PreparedFile?
    /// Taken from the saved queue at launch (not added just now).
    var resumedFromSaved = false
    /// The size told by the quality check, when there was one: the bar shows the final size from the start.
    var expectedBytes: Int64? = nil
    /// An actual resolution offered for this video. Playlist selections are height limits.
    var exactHeight: Bool? = nil
    /// Optional private staging area on the selected volume, retained across pauses.
    var workspaceID: UUID? = nil
    /// Stable across pauses and retries, independent of the site's title and of the card ID.
    var restartID = UUID()

    var localVideo: LocalVideo? = nil

    var title: String { localVideo?.name ?? URL(string: url)?.host ?? url }

    /// Only clear the field that submitted this exact URL. Two playlist links
    /// for the same video can be different requests even if their active keys match.
    func matchesInput(_ input: String) -> Bool {
        input.trimmingCharacters(in: .whitespacesAndNewlines) == url
    }

    var hasValidSource: Bool {
        guard let localVideo else { return ContentView.isCheckable(url) }
        return localVideo.key == url && localVideo.file.isFileURL && section != nil && playlist == nil
    }
    var formatLabel: String { audioOnly ? audioFormat.title : videoFormat.title }
    var subtitle: String {
        guard let section else { return title + " – " + formatLabel }
        let times = ClipSection.mark(section.start) + "–" + ClipSection.mark(section.end)
        return times + " · " + formatLabel + (localVideo == nil ? " · " + title : "")
    }

    fileprivate var activeKey: ActiveDownloadKey {
        ActiveDownloadKey(link: DownloadLink.key(url), audioOnly: audioOnly,
                          clipSettings: section == nil ? nil : settingsKey,
                          folder: section == nil ? nil : destination.standardizedFileURL.path,
                          source: localVideo?.original)
    }

    func forRetry(fromBeginning: Bool = false) -> Self {
        var copy = self
        copy.id = UUID()
        copy.preparedFile = nil
        copy.resumedFromSaved = false
        if fromBeginning { copy.restartID = UUID() }
        return copy
    }
}

/// Title and cover picture of a link, fetched from the site in the background.
struct LinkPreview {
    var title: String?
    var image: NSImage?
}

/// A line in the «Недавно завершённые» list (this session only).
struct FinishedDownload: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let url: String
    let succeeded: Bool
    let note: String
    let image: NSImage?
    let fileURL: URL?
    let retryItem: QueuedDownload?
    let needsFullDiskAccess: Bool
    var issue: DownloadIssue? = nil
}

/// A download that is running (or paused) on one of the engines.
struct RunningJob: Identifiable {
    let item: QueuedDownload
    let manager: DownloadManager
    var id: UUID { item.id }
}

/// Up to three active or paused downloads. Completed files waiting for a
/// folder or a disconnected disk keep their own card outside this limit.
final class DownloadQueue: ObservableObject {
    static let shared = DownloadQueue()
    static let maxParallel = 3

    @Published private(set) var items: [QueuedDownload] = [] { didSet { save() } }
    @Published private(set) var running: [RunningJob] = [] { didSet { save() } }
    @Published private(set) var finished: [FinishedDownload] = []
    private var primaryFinishedID: UUID?
    var restartInMainWindow: UUID? {
        guard let id = primaryFinishedID, let result = finished.first(where: { $0.id == id }),
              result.issue?.restartFromBeginning == true, canRetry(result) else { return nil }
        return id
    }
    @Published private(set) var extras: [DownloadManager] = []
    @Published private(set) var previews: [UUID: LinkPreview] = [:]
    /// One «batch» = everything added since the queue was last empty; it drives
    /// the common progress bar on the main window.
    @Published private(set) var batchTotal = 0
    @Published private(set) var batchDone = 0

    /// Links brought back from the last session (so the old «unfinished» offer can stay quiet).
    private(set) var restoredURLs: Set<String> = []
    private var restoringItems: [QueuedDownload] = []

    /// Playlists still in the queue and how many of their videos came through.
    private var playlistSucceeded: [UUID: Int] = [:]
    private var playlistInfo: [UUID: PlaylistInfo] = [:]
    /// Restored downloads that were on pause: they come back paused, not running.
    private var startPaused: Set<UUID> = []
    /// Pause-all applies to the whole queue, including jobs still preparing
    /// and those waiting behind a conversion that cannot safely be paused.
    @Published private var holdingQueue = false
    private var pausingJobs: Set<UUID> = []

    private weak var primary: DownloadManager?
    private var watchers: [ObjectIdentifier: [AnyCancellable]] = [:]

    /// The red number on the program's icon in the Dock: how many downloads are going or waiting (nothing when none).
    var pendingCount: Int { items.count + running.count }

    var badgeLabel: String? { pendingCount > 0 ? String(pendingCount) : nil }

    var managers: [DownloadManager] { (primary.map { [$0] } ?? []) + extras }
    // Paused jobs occupy slots, but neither they nor the jobs behind them are transferring data.
    var downloadingCount: Int { managers.filter(\.isRunning).count }
    var pausedCount: Int { managers.filter(\.isPaused).count }
    var hasRunningDownloads: Bool { downloadingCount > 0 }
    var onlyPaused: Bool { !hasRunningDownloads && hasPaused }
    var busyCount: Int { downloadingCount + pausedCount }

    var batchStatus: String {
        let active = downloadingCount, paused = pausedCount
        if paused == 0 {
            return trf("Загрузок идёт: %d · в очереди: %d · готово: %d", active, items.count, batchDone)
        }
        if active == 0 {
            return trf("На паузе: %d · в очереди: %d · готово: %d", paused, items.count, batchDone)
        }
        return trf("Загрузок идёт: %d · на паузе: %d · в очереди: %d · готово: %d",
                   active, paused, items.count, batchDone)
    }

    var canRemovePartials: Bool {
        restoringItems.isEmpty && pendingCount == 0 && busyCount == 0
            && UnfinishedDownload.saved == nil
    }

    static let openFolderKey = "openFolderWhenDone"
    /// Files finished since the queue last went quiet (for «open the folder when it's all done»).
    private var finishedFiles: [URL] = []

    /// Called when nothing is running or waiting any more: shows what came down, if the setting is on.
    private func revealIfAllDone() {
        guard running.isEmpty, busyCount == 0, items.isEmpty else { return }
        let files = finishedFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
        finishedFiles = []
        guard UserDefaults.standard.bool(forKey: Self.openFolderKey), !files.isEmpty else { return }
        // One playlist, nothing else: open its folder rather than selecting the folder in its parent.
        if files.count == 1, (try? files[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            NSWorkspace.shared.open(files[0])
        } else if files.count <= 20 {
            NSWorkspace.shared.activateFileViewerSelecting(files)
        } else if let folder = files.last?.deletingLastPathComponent() {
            NSWorkspace.shared.open(folder)
        }
    }

    func attach(_ manager: DownloadManager) {
        guard primary == nil else { return }
        primary = manager
        watch(manager)
        restore()
    }

    // MARK: Saved between launches

    /// Everything still to do — what is running now comes first, then what waits.
    private struct SavedItem: Codable {
        var url: String
        var destination: String
        var maxHeight: Int?
        var audioOnly: Bool
        var stripAudio: Bool
        var videoFormat: String
        var audioFormat: String
        var knownTitle: String?
        var thumbnail: String?
        var playlistID: UUID?
        var playlistTitle: String?
        var playlistURL: String?
        var playlistFolder: String?
        var playlistThumbnail: String?
        var playlistDone: Int?   // videos of this playlist already finished before the save
        var preparedFile: DownloadManager.PreparedFile?
        var paused: Bool?        // was on pause when saved
        var queueHeld: Bool?     // a queue-wide pause can outlive the last running job
        var section: ClipSection?
        var exactHeight: Bool?
        var expectedBytes: Int64?
        var workspaceID: UUID?
        var restartID: UUID?
        var localVideo: LocalVideo?
    }

    private static var storeURL: URL {
        AppSupport.folder.appendingPathComponent("queue.json")
    }

    private func save() { try? persistQueue() }

    func persistQueue() throws {
        let pending = running.map { job in
            var item = job.item
            item.preparedFile = job.manager.preparedFile ?? item.preparedFile
            return item
        } + items + restoringItems
        let pausedIDs = Set(running.filter {
            $0.manager.isPaused || (holdingQueue && $0.manager.isRunning && $0.item.localVideo == nil)
        }.map(\.item.id))
        let url = Self.storeURL
        guard !pending.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let saved = pending.map {
            SavedItem(url: $0.url, destination: $0.destination.path, maxHeight: $0.maxHeight,
                      audioOnly: $0.audioOnly, stripAudio: $0.stripAudio,
                      videoFormat: $0.videoFormat.rawValue, audioFormat: $0.audioFormat.rawValue,
                      knownTitle: $0.knownTitle, thumbnail: $0.thumbnail?.absoluteString,
                      playlistID: $0.playlist?.id, playlistTitle: $0.playlist?.title,
                      playlistURL: $0.playlist?.listURL,
                      playlistFolder: $0.playlist.flatMap { playlistInfo[$0.id]?.folder?.path ?? $0.folder?.path },
                      playlistThumbnail: $0.playlist?.thumbnail?.absoluteString,
                      playlistDone: $0.playlist.flatMap { playlistSucceeded[$0.id] },
                      preparedFile: $0.preparedFile,
                      paused: pausedIDs.contains($0.id) || startPaused.contains($0.id),
                      queueHeld: holdingQueue ? true : nil,
                      section: $0.section, exactHeight: $0.exactHeight,
                      expectedBytes: $0.expectedBytes, workspaceID: $0.workspaceID, restartID: $0.restartID,
                      localVideo: $0.localVideo)
        }
        try JSONEncoder().encode(saved).write(to: url, options: .atomic)
    }

    /// Picks the queue up where the last session left it; downloads carry on from their partial files.
    @Published private(set) var restoreFailed = false
    private func restore() {
        guard FileManager.default.fileExists(atPath: Self.storeURL.path) else { return }
        guard let data = try? Data(contentsOf: Self.storeURL),
              let saved = try? JSONDecoder().decode([SavedItem].self, from: data) else {
            restoreFailed = true
            let backup = Self.storeURL.deletingLastPathComponent().appendingPathComponent("queue-broken-" + UUID().uuidString + ".json")
            try? FileManager.default.copyItem(at: Self.storeURL, to: backup)
            DiagnosticReporter.report(.dataRead, details: "Очередь")
            return
        }
        guard !saved.isEmpty else { return }
        let restored = saved.map { item in
            let destination = URL(fileURLWithPath: item.destination, isDirectory: true)
            return QueuedDownload(url: item.url, destination: destination,
                           maxHeight: item.maxHeight, audioOnly: item.audioOnly, stripAudio: item.stripAudio,
                           videoFormat: VideoFormat(rawValue: item.videoFormat) ?? .mp4,
                           audioFormat: AudioFormat(rawValue: item.audioFormat) ?? .mp3,
                           knownTitle: item.knownTitle, thumbnail: item.thumbnail.flatMap(URL.init(string:)),
                           playlist: item.playlistID.map { id in
                               PlaylistInfo(id: id, title: item.playlistTitle, listURL: item.playlistURL ?? "",
                                            thumbnail: item.playlistThumbnail.flatMap(URL.init(string:)),
                                            folder: item.playlistFolder.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? destination)
                           },
                           section: item.section, preparedFile: item.preparedFile,
                           resumedFromSaved: true, expectedBytes: item.expectedBytes,
                           exactHeight: item.exactHeight, workspaceID: item.workspaceID, restartID: item.restartID ?? UUID(),
                           localVideo: item.localVideo)
        }
        for item in saved {
            if let id = item.playlistID, let done = item.playlistDone, done > 0 {
                playlistSucceeded[id] = max(playlistSucceeded[id] ?? 0, done)
            }
        }
        for (item, was) in zip(restored, saved) where was.paused == true && item.localVideo == nil { startPaused.insert(item.id) }
        restoredURLs = Set(restored.map(\.url))
        restoringItems = restored
        holdingQueue = saved.contains { $0.queueHeld == true }
        // A beat after launch, so the start-up windows come first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.restoringItems.isEmpty else { return }
            // Read the live list. A cancellation during startup may have
            // removed requests since we decoded the queue.
            let remaining = self.restoringItems
            self.restoringItems = []
            self.submit(remaining)
        }
    }

    private func watch(_ manager: DownloadManager) {
        manager.speedShare = { [weak self] engine in
            guard let self else { return 1 }
            return self.managers.filter { $0.isRunning || $0 === engine }.count
        }
        manager.canResumeDelivery = { [weak self] in
            guard let self else { return false }
            return self.busyCount < Self.maxParallel
        }
        let phase = manager.$phase.sink { [weak self, weak manager] phase in
            guard let manager else { return }
            self?.phaseChanged(manager, phase)
        }
        let pause = manager.$canPause.removeDuplicates().filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak manager] _ in
                if let manager { self?.pauseIfReady(manager) }
            }
        watchers[ObjectIdentifier(manager)] = [phase, pause]
    }

    /// Starts the download right away when there is a free slot, otherwise queues it.
    func submit(_ item: QueuedDownload) {
        submit([item])
    }

    /// The same link, as video or as audio, that is already downloading or waiting.
    /// Different clips of one video can wait together.
    func isActive(url: String, audioOnly: Bool, section: ClipSection? = nil) -> Bool {
        let link = DownloadLink.key(url)
        return hasJob { $0.audioOnly == audioOnly && $0.section?.ytDlpValue == section?.ytDlpValue && DownloadLink.key($0.url) == link }
    }

    func isActive(_ request: QueuedDownload) -> Bool {
        let key = request.activeKey
        return hasJob { $0.activeKey == key }
    }

    private func hasJob(_ matches: (QueuedDownload) -> Bool) -> Bool {
        restoringItems.contains(where: matches) || items.contains(where: matches) || running.contains { matches($0.item) }
    }

    /// Like `submit`, but when this link was already downloaded with the same choices and the
    /// file is still there, asks first: show the file, or download it once more.
    func submitUnlessDownloaded(_ item: QueuedDownload, onSubmitted: @escaping () -> Void = {}) {
        let history = DownloadHistory.shared
        guard let file = history.existingFile(url: item.url, settingsKey: item.settingsKey, in: item.destination)
                ?? history.existingFile(url: item.url, settingsKey: item.settingsKey) else {
            if submit([item]) > 0 { onSubmitted() }
            return
        }
        AlreadyDownloadedPanel.shared.ask(file: file) { choice in
            switch choice {
            case .show:
                if !FileReveal.show(file) {
                    let alert = NSAlert()
                    alert.messageText = FileReveal.missingText(folder: false)
                    alert.runModal()
                }
            case .again:
                if self.submit([item]) > 0 { onSubmitted() }
            case .cancel:
                break
            }
        }
    }

    @discardableResult
    func submit(_ newItems: [QueuedDownload]) -> Int {
        var seen = Set<ActiveDownloadKey>()
        for item in restoringItems + items + running.map(\.item) {
            seen.insert(item.activeKey)
        }
        let newItems = newItems.filter { $0.hasValidSource && seen.insert($0.activeKey).inserted }
        guard !newItems.isEmpty else { return 0 }
        if running.isEmpty && busyCount == 0 && items.isEmpty {
            batchTotal = 0
            batchDone = 0
        }
        batchTotal += newItems.count
        for item in newItems {
            if let playlist = item.playlist, playlistInfo[playlist.id] == nil { playlistInfo[playlist.id] = playlist }
        }
        items.append(contentsOf: newItems)
        for item in newItems {
            if let local = item.localVideo {
                previews[item.id] = LinkPreview(title: item.knownTitle ?? local.name, image: nil)
            } else if let title = item.knownTitle {
                previews[item.id] = LinkPreview(title: title, image: nil)   // the picture loads when its card comes into view
                if item.thumbnail == nil { fetchPreview(for: item) }        // a clip: the title is known, the cover is not
            } else {
                fetchPreview(for: item)
            }
        }
        startWhilePossible()
        return newItems.count
    }

    /// Fetches a playlist video's cover once its card is about to be shown.
    func loadThumbnailIfNeeded(_ item: QueuedDownload) {
        guard let thumbnail = item.thumbnail, previews[item.id]?.image == nil,
              !imageRequested.contains(item.id) else { return }
        imageRequested.insert(item.id)
        loadImage(thumbnail, for: item.id)
    }

    private var imageRequested: Set<UUID> = []

    private func loadImage(_ address: URL, for id: UUID) {
        URLSession.shared.dataTask(with: URLRequest(url: address, timeoutInterval: 20)) { [weak self] data, _, _ in
            guard let data, let image = NSImage(data: data) else { return }
            DispatchQueue.main.async {
                guard let self, self.previews[id] != nil else { return }
                self.previews[id]?.image = image
            }
        }.resume()
    }

    /// Asks the site for the title and cover picture, so the queue can show
    /// each download as a card with its own picture.
    private func fetchPreview(for item: QueuedDownload) {
        guard let ytDlp = primary?.ytDlpPath else { return }
        let cookieSets = DownloadManager.metadataCookieArgs()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var lines: [String] = []
            // YouTube, Vimeo and TikTok hand out title and picture publicly —
            // faster than yt-dlp, and no browser cookies are needed.
            if let (title, picture) = Self.publicPreview(for: item.url) {
                lines = [title, picture]
            }
            for cookies in (lines.isEmpty ? cookieSets : []) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ytDlp)
                p.arguments = ["--no-warnings", "--no-playlist", "--skip-download",
                               "--print", "%(title)s", "--print", "%(thumbnail)s"]
                    + DownloadManager.jsRuntimeArgs() + cookies + [item.url]
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = DownloadManager.toolSearchPath(ytDlp: ytDlp)
                p.environment = env
                let out = Pipe()
                p.standardOutput = out
                p.standardError = Pipe()
                guard (try? p.run()) != nil else { continue }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) {
                    lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                    break
                }
            }
            guard !lines.isEmpty else { return }
            let title = item.knownTitle ?? lines.first.flatMap { $0.isEmpty || $0 == "NA" ? nil : $0 }
            DispatchQueue.main.async { self?.previews[item.id] = LinkPreview(title: title, image: nil) }
            guard lines.count > 1, let address = URL(string: lines[1]), address.scheme?.hasPrefix("http") == true else { return }
            var request = URLRequest(url: address)
            request.timeoutInterval = 20
            URLSession.shared.dataTask(with: request) { data, _, _ in
                guard let data, let image = NSImage(data: data) else { return }
                DispatchQueue.main.async { self?.previews[item.id] = LinkPreview(title: title, image: image) }
            }.resume()
        }
    }

    /// Resolve both IDs when the drop completes. A slot may have opened during the drag.
    func moveWaiting(_ id: UUID, relativeTo target: UUID, after: Bool) {
        guard id != target, let from = items.firstIndex(where: { $0.id == id }),
              let to = items.firstIndex(where: { $0.id == target }) else { return }
        let index = to + (after ? 1 : 0) - (from < to ? 1 : 0)
        guard index != from else { return }
        var reordered = items
        let moved = reordered.remove(at: from)
        reordered.insert(moved, at: index)
        items = reordered   // one queue.json write, with the full list
    }

    func remove(_ id: UUID) {
        clearSpaceWarning(id)
        startPaused.remove(id)
        let playlist = items.first { $0.id == id }?.playlist
        if items.contains(where: { $0.id == id }) { batchTotal = max(batchDone, batchTotal - 1) }
        items.removeAll { $0.id == id }
        releaseHoldIfEmpty()
        if let playlist { finishPlaylistIfDone(playlist.id) }
    }

    /// When the last video of a playlist is over, the history gets ONE entry for the whole playlist.
    private func finishPlaylistIfDone(_ id: UUID) {
        let stillGoing = items.contains { $0.playlist?.id == id } || running.contains { $0.item.playlist?.id == id }
            || restoringItems.contains { $0.playlist?.id == id }
        guard !stillGoing, let info = playlistInfo[id] else { return }
        let succeeded = playlistSucceeded[id] ?? 0
        playlistInfo[id] = nil
        if succeeded > 0 {
            DownloadHistory.shared.recordPlaylist(url: info.listURL, title: info.title,
                                                  count: succeeded, thumbnail: info.thumbnail, folder: info.folder)
        }
        discardPlaylistCountsWithoutRetry()
    }

    /// More than one download in the current batch, and something still to do.
    var batchActive: Bool { batchTotal > 1 && pendingCount > 0 }

    /// Share of the whole batch that is done, counting the running ones part-way.
    func batchFraction() -> Double {
        guard batchTotal > 0 else { return 0 }
        let partial = managers.filter { $0.isRunning || $0.isPaused || $0.needsFolder }.map(\.progress).reduce(0, +)
        return min(1, (Double(batchDone) + partial) / Double(batchTotal))
    }

    /// Something is running that can be paused right now.
    var canPauseAll: Bool { !holdingQueue && managers.contains { $0.isRunning && $0.canPause } }
    var hasPaused: Bool { holdingQueue || pausedCount > 0 }

    private func pauseIfReady(_ manager: DownloadManager) {
        guard holdingQueue, manager.isRunning, manager.canPause,
              let job = running.first(where: { $0.manager === manager }),
              pausingJobs.insert(job.id).inserted else { return }
        manager.pause()
    }

    private func releaseHoldIfEmpty() {
        if holdingQueue && pendingCount == 0 && restoringItems.isEmpty { holdingQueue = false }
    }

    /// Pauses everything that is downloading (nothing is lost; «Продолжить все» carries on).
    func pauseAll() {
        guard canPauseAll else { return }
        holdingQueue = true
        managers.forEach(pauseIfReady)
        save()
    }

    func resumeAll() {
        holdingQueue = false
        startPaused.removeAll()
        for manager in managers where manager.isPaused { manager.resume() }
        startWhilePossible()
        save()
    }

    /// Cancels what is running and empties the waiting list.
    func cancelAll() {
        if let id = spaceDialog?.id { clearSpaceWarning(id) }
        spaceNeeded.removeAll()
        holdingQueue = false
        startPaused.removeAll()
        pausingJobs.removeAll()
        let removed = (items + restoringItems).filter { $0.preparedFile == nil }
        let playlists = Set(removed.compactMap { $0.playlist?.id })
        for item in removed {
            previews[item.id] = nil
            if let playlist = item.playlist, playlistInfo[playlist.id] == nil { playlistInfo[playlist.id] = playlist }
        }
        // A completed file awaiting a save location is not a pending transfer.
        restoringItems.removeAll { $0.preparedFile == nil }
        items.removeAll { $0.preparedFile == nil }
        batchTotal = batchDone + running.count + items.count
        for manager in managers where manager.isRunning || manager.isPaused { manager.cancel() }
        for id in playlists { finishPlaylistIfDone(id) }
    }

    func clearFinished() {
        finished.removeAll()
        discardPlaylistCountsWithoutRetry()
    }

    func removeFinished(_ id: UUID) {
        finished.removeAll { $0.id == id }
        discardPlaylistCountsWithoutRetry()
    }

    private func discardPlaylistCountsWithoutRetry() {
        let retryPlaylists = Set(finished.compactMap { $0.retryItem?.playlist?.id })
        playlistSucceeded = playlistSucceeded.filter { playlistInfo[$0.key] != nil || retryPlaylists.contains($0.key) }
    }

    func canRetry(_ download: FinishedDownload) -> Bool {
        guard let item = download.retryItem else { return false }
        return !isActive(item)
    }

    func retry(_ id: UUID) {
        guard let download = finished.first(where: { $0.id == id }), canRetry(download),
              let item = download.retryItem else { return }
        if submit([item.forRetry(fromBeginning: download.issue?.restartFromBeginning == true)]) > 0 {
            removeFinished(id)
        }
    }

    /// The «готово» sound is for the end of the whole list, not for each file.
    func shouldChime(whenFinishing manager: DownloadManager) -> Bool {
        items.isEmpty && !managers.contains { $0 !== manager && ($0.isRunning || $0.isPaused || $0.needsFolder) }
    }

    private func idleManager() -> DownloadManager? {
        // An engine whose finished job hasn't been written up yet isn't free either.
        func idle(_ m: DownloadManager) -> Bool {
            !m.isRunning && !m.isPaused && !m.needsFolder && !running.contains { $0.manager === m }
        }
        if let primary, idle(primary) { return primary }
        if let free = extras.first(where: idle) { return free }
        // Only a completed file waiting for delivery can justify an extra
        // engine. A finishing or paused download still occupies its slot.
        let waiting = managers.filter(\.needsFolder).count
        guard 1 + extras.count < Self.maxParallel + waiting else { return nil }
        let extra = DownloadManager(sharingToolsWith: primary)
        extra.tracksUnfinished = false
        extras.append(extra)
        watch(extra)
        return extra
    }

    // MARK: Disk space

    @Published private(set) var spaceNeeded: [UUID: Int64] = [:]
    private var spaceDialog: (id: UUID, window: NSWindow)?
    private var reservations: [DownloadSpace.Reservation] {
        running.compactMap { job in
            guard !job.manager.needsFolder, let bytes = job.item.estimatedDiskBytes, bytes > 0 else { return nil }
            return .init(destination: job.item.destination, bytes: bytes, received: job.manager.receivedBytes,
                         workingOnDestination: job.item.workspaceID != nil)
        }
    }

    private func showSpaceWarning(for item: QueuedDownload, missing: Int64) {
        spaceNeeded[item.id] = missing
        if let dialog = spaceDialog, dialog.window.isVisible { return }
        let view = DownloadSpaceView(missing: missing, title: previews[item.id]?.title ?? item.knownTitle ?? item.title,
                                     retry: { [weak self] in self?.retrySpace(item.id) },
                                     choose: { [weak self] in self?.chooseDisk(item.id) })
        let window = makeDialogWindow(view)
        spaceDialog = (item.id, window)
        window.makeKeyAndOrderFront(nil)
    }

    private func clearSpaceWarning(_ id: UUID) {
        if spaceDialog?.id == id {
            spaceDialog?.window.close()
            spaceDialog = nil
        }
        if spaceNeeded[id] != nil { spaceNeeded[id] = nil }
    }

    func chooseDisk(_ id: UUID) {
        let picker = NSOpenPanel()
        picker.title = tr("Выбрать диск")
        picker.prompt = tr("Выбрать диск")
        picker.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.canCreateDirectories = true
        guard picker.runModal() == .OK, let folder = picker.url else { return }
        retrySpace(id, destination: folder)
    }

    func retrySpace(_ id: UUID, destination: URL? = nil) {
        guard spaceNeeded[id] != nil, let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let destination {
            var item = items[index]
            item.destination = destination
            item.workspaceID = nil
            items[index] = item
        }
        clearSpaceWarning(id)
        startWhilePossible()
    }

    private func startWhilePossible() {
        let limit = Self.maxParallel
        while busyCount < limit, let index = items.firstIndex(where: {
                  spaceNeeded[$0.id] == nil && (!holdingQueue || startPaused.contains($0.id) || $0.preparedFile != nil)
              }),
              let manager = idleManager() {
            var item = items[index]
            if item.preparedFile == nil && !startPaused.contains(item.id) {
                switch DownloadSpace.plan(for: item, active: reservations) {
                case .missing(let bytes):
                    showSpaceWarning(for: item, missing: bytes)
                    continue
                case .stageOnDestination:
                    if item.workspaceID == nil { item.workspaceID = UUID() }
                case .standard: break
                }
            }
            items.remove(at: index)
            if manager === primary { primaryFinishedID = nil }
            running.append(RunningJob(item: item, manager: manager))
            manager.recordsHistory = item.playlist == nil
            if let prepared = item.preparedFile {
                manager.restorePreparedFile(prepared, item: item)
                continue
            }
            if startPaused.remove(item.id) != nil {
                manager.restorePaused(UnfinishedDownload(
                    url: item.url, destination: item.destination.path, maxHeight: item.maxHeight,
                    audioOnly: item.audioOnly, stripAudio: item.stripAudio,
                    videoFormat: item.videoFormat.rawValue, audioFormat: item.audioFormat.rawValue, name: nil,
                    section: item.section, exactHeight: item.exactHeight, playlistLimit: item.playlist != nil,
                    workspaceID: item.workspaceID, restartID: item.restartID))
                continue
            }
            manager.start(urlString: item.url,
                          destination: item.destination,
                          maxHeight: item.maxHeight,
                          audioOnly: item.audioOnly,
                          stripAudio: item.stripAudio,
                          videoFormat: item.videoFormat,
                          audioFormat: item.audioFormat,
                          expectedBytes: item.expectedBytes,
                          section: item.section, exactHeight: item.exactHeight == true, playlistLimit: item.playlist != nil,
                          workspaceID: item.workspaceID, restartID: item.restartID, resuming: item.resumedFromSaved,
                          localVideo: item.localVideo)
        }
    }

    /// (title, picture address) from the site's public oEmbed endpoint.
    private static func publicPreview(for link: String) -> (String, String)? {
        guard let host = URL(string: link)?.host?.lowercased(),
              let encoded = link.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        let endpoint: String
        if host.hasSuffix("youtube.com") || host == "youtu.be" {
            endpoint = "https://www.youtube.com/oembed?format=json&url=\(encoded)"
        } else if host.hasSuffix("vimeo.com") {
            endpoint = "https://vimeo.com/api/oembed.json?url=\(encoded)"
        } else if host.hasSuffix("tiktok.com") {
            endpoint = "https://www.tiktok.com/oembed?url=\(encoded)"
        } else {
            return nil
        }
        guard let url = URL(string: endpoint) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let done = DispatchSemaphore(value: 0)
        var result: (String, String)?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            defer { done.signal() }
            guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let title = json["title"] as? String else { return }
            result = (title, (json["thumbnail_url"] as? String) ?? "")
        }.resume()
        _ = done.wait(timeout: .now() + 20)
        return result
    }

    private func phaseChanged(_ manager: DownloadManager, _ phase: DownloadManager.Phase) {
        // Pause / resume is part of what is saved (the phase changes just after this sink fires).
        DispatchQueue.main.async { [weak self] in self?.save() }
        let succeeded: Bool
        var failed = false
        var note = ""
        switch phase {
        case .running:
            // Persist the completed source before a long copy to a different disk.
            if manager.preparedFile != nil { save() }
            // @Published sends before the change. A manual resume of one
            // paused card also lets the waiting list use available slots.
            if holdingQueue, manager.isPaused {
                holdingQueue = false
                DispatchQueue.main.async { [weak self] in self?.startWhilePossible() }
            }
            // The main view observes the queue, not each of its additional managers.
            objectWillChange.send()
            return
        case .paused:
            if let job = running.first(where: { $0.manager === manager }),
               pausingJobs.remove(job.id) != nil, !holdingQueue {
                // Resume-all may arrive before the child process finishes stopping.
                DispatchQueue.main.async { [weak self, weak manager] in
                    guard let self, let manager, !self.holdingQueue, manager.isPaused,
                          self.running.contains(where: { $0.id == job.id }) else { return }
                    manager.resume()
                }
            }
            objectWillChange.send()
            return
        case .awaitingFolder:
            save()
            objectWillChange.send()
            // @Published delivers before needsFolder becomes true.
            DispatchQueue.main.async { [weak self] in self?.startWhilePossible() }
            return
        case .finished:
            succeeded = true
            note = "Готово"        // looked up with `tr` when shown, so a change of language reaches it
        case .cancelled:
            succeeded = false
            note = "Отменено"
        case .failed(let message):
            succeeded = manager.lastDownloadedFile != nil
            failed = !succeeded
            note = message
        default:
            return
        }
        // Let the engine finish publishing the phase before assigning another job to it.
        let job = running.first { $0.manager === manager }
        let needsFullDiskAccess = failed && manager.needsFullDiskAccess
        DispatchQueue.main.async { [weak self, weak manager] in
            guard let self else { return }
            if let job, self.running.contains(where: { $0.id == job.id }) {
                // Counted before the job leaves `running`, so the saved queue already knows it.
                if let playlist = job.item.playlist, succeeded { self.playlistSucceeded[playlist.id, default: 0] += 1 }
                self.pausingJobs.remove(job.id)
                self.running.removeAll { $0.id == job.id }
                self.releaseHoldIfEmpty()
                if succeeded { self.batchDone += 1 }
                if succeeded, let file = manager?.lastDownloadedFile {
                    let folder = file.deletingLastPathComponent()
                    let shown = job.item.playlist != nil ? folder : file
                    if let id = job.item.playlist?.id, let original = self.playlistInfo[id]?.folder,
                       folder.standardizedFileURL.path != original.standardizedFileURL.path {
                        self.playlistInfo[id]?.folder = folder
                    }
                    if !self.finishedFiles.contains(shown) { self.finishedFiles.append(shown) }
                }
                let preview = self.previews[job.item.id]
                self.finished.insert(
                    FinishedDownload(title: preview?.title ?? job.item.title,
                                     subtitle: job.item.subtitle,
                                     url: job.item.url,
                                     succeeded: succeeded,
                                     note: note,
                                     image: preview?.image,
                                     fileURL: succeeded ? manager?.lastDownloadedFile : nil,
                                     retryItem: failed ? job.item : nil,
                                     needsFullDiskAccess: needsFullDiskAccess, issue: manager?.issue),
                    at: 0)
                if manager === self.primary { self.primaryFinishedID = self.finished.first?.id }
                if !failed, self.finished.lazy.filter({ $0.retryItem == nil }).count > 8,
                   let oldest = self.finished.lastIndex(where: { $0.retryItem == nil }) {
                    self.finished.remove(at: oldest)
                }
                if let playlist = job.item.playlist { self.finishPlaylistIfDone(playlist.id) }
                self.previews[job.item.id] = nil
            }
            self.startWhilePossible()
            if let manager, manager !== self.primary, self.extras.count >= Self.maxParallel,
               !self.running.contains(where: { $0.manager === manager }) {
                self.watchers[ObjectIdentifier(manager)] = nil
                self.extras.removeAll { $0 === manager }
            }
            self.revealIfAllDone()
        }
    }
}

// MARK: - Window

enum DownloadsTab { case queue, history }

final class DownloadsTabState: ObservableObject {
    @Published var tab: DownloadsTab = .queue
}

/// One window for «Очередь» and «История»: what is downloading and waiting, and
/// what was downloaded before. Picking a line of the history hands its link back.
final class DownloadsPanel {
    static let shared = DownloadsPanel()
    private var window: NSWindow?
    private let tabState = DownloadsTabState()

    /// `tab: nil` picks the queue when something is going on, the history otherwise.
    func show(manager: DownloadManager, tab: DownloadsTab? = nil, onPick: @escaping (String) -> Void) {
        let queue = DownloadQueue.shared
        let busy = queue.busyCount > 0 || !queue.items.isEmpty || !queue.finished.isEmpty
        tabState.tab = tab ?? (busy ? .queue : .history)

        NSApp.activate(ignoringOtherApps: true)
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(
            rootView: DownloadsView(
                manager: manager,
                tabState: tabState,
                onPick: { [weak self] url in
                    self?.window?.close()
                    onPick(url)
                },
                onClose: { [weak self] in self?.window?.close() })
        )
        let win = NSWindow(contentViewController: hosting)
        win.styleMask = [.titled, .closable]
        win.setLocalizedTitle("Загрузки")
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        win.setContentSize(NSSize(width: 560, height: 700))
        win.centerExactlyOnScreen()
        win.makeKeyAndOrderFront(nil)
        window = win
    }
}

struct DownloadsView: View {
    @ObservedObject var manager: DownloadManager
    @ObservedObject var tabState: DownloadsTabState
    var onPick: (String) -> Void
    var onClose: () -> Void

    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            PillSegments(options: [("queue", tr("Очередь")), ("history", tr("История"))],
                         selected: tabState.tab == .queue ? "queue" : "history") { picked in
                tabState.tab = picked == "queue" ? .queue : .history
            }
            .padding(.top, 14)
            .padding(.bottom, 2)
            Group {
                switch tabState.tab {
                case .queue:   QueueView(manager: manager, onClose: onClose)
                case .history: HistoryView(onPick: onPick, onClose: onClose)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 560, height: 700, alignment: .top)
        .onAppear { DownloadHistory.shared.fillMissingDurations(ytDlp: manager.ytDlpPath) }
    }
}

/// The link field and the format choice of the main window, repeated here: links can be
/// added to the queue without going back to the main window. (Its own field — links are
/// added one after another, and the main window's field stays as it is.)
private struct QueueAdder: View {
    @State private var link = ""
    @State private var note: String?
    @State private var noteIsError = false
    @State private var playlistNeedsAccess = false
    @State private var qualityCheckWork: DispatchWorkItem?
    @StateObject private var prober = DownloadManager()      // checks the quality of the typed link
    @AppStorage(VideoFormat.key) private var videoFormat = VideoFormat.mp4.rawValue
    @AppStorage(AudioFormat.key) private var audioFormat = AudioFormat.mp3.rawValue
    @AppStorage("downloadMode") private var downloadMode = "video"
    @AppStorage("videoNoAudio") private var videoNoAudio = false
    @AppStorage("qualityHeight") private var qualityHeight = 0
    @AppStorage("destinationFolder") private var destinationPath: String =
        (FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path) ?? NSHomeDirectory()
    @ObservedObject private var languageSettings = LanguageSettings.shared

    private var usable: Bool { ContentView.isCheckable(link) }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "link").font(.title3).foregroundStyle(.secondary)
                TextField(tr("Вставь ссылку на видео"), text: Binding(get: { link }, set: {
                    link = $0
                    note = nil
                }))
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .lineLimit(1)
                    .disableAutocorrection(true)
                    .onSubmit { add() }
                    .onChange(of: link) { _ in
                        prober.resetProbe()
                        playlistNeedsAccess = false
                        scheduleQualityCheck()
                    }
                Button { add() } label: { Text(tr("Добавить в очередь")).lineLimit(1) }
                    .buttonStyle(PrimaryPillStyle())
                    .disabled(!usable)
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))

            // The same line as under the main window's field (blank when there is nothing to say).
            let hint = ContentView.linkHint(link)
            HStack(spacing: 10) {
                Text(hint?.text ?? " ").foregroundStyle(hint?.color ?? .secondary).opacity(hint == nil ? 0 : 1)
                Text(prober.probedTitle.map { "▸ \($0)" } ?? " ")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .opacity(prober.probedTitle == nil ? 0 : 1)
                Spacer(minLength: 0)
            }
            .font(.caption)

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

            // Like the main window: no sound · quality — one quiet line.
            HStack(spacing: 8) {
                if downloadMode != "audio" {
                    Toggle(tr("без звука"), isOn: $videoNoAudio)
                        .toggleStyle(.checkbox)
                    if PlaylistLink.detect(link)?.hasVideo != false {
                        Text("·")
                        QualityPicker(manager: prober, stripAudio: videoNoAudio, height: $qualityHeight)
                    }
                }
            }
            .frame(minHeight: 20)
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text(note ?? " ")
                    .font(.caption)
                    .foregroundStyle(noteIsError ? .red : .green)
                if playlistNeedsAccess || prober.needsFullDiskAccess {
                    Button(tr("Открыть настройки")) { DiskAccessSettings.open() }
                        .buttonStyle(SoftPillStyle(compact: true))
                }
            }
        }
    }

    /// Like the main window: the qualities are looked up by themselves a moment after the link is pasted.
    private func scheduleQualityCheck() {
        qualityCheckWork?.cancel()
        guard ContentView.isCheckable(link), PlaylistLink.detect(link)?.hasVideo != false else { return }
        let work = DispatchWorkItem {
            guard ContentView.isCheckable(link), prober.availableHeights.isEmpty, !prober.isProbing else { return }
            prober.probeQuality(urlString: link)
        }
        qualityCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func add() {
        let url = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ContentView.isCheckable(url) else { return }
        playlistNeedsAccess = false
        let audioOnly = downloadMode == "audio"
        // Capture every choice now. A later playlist or duplicate-file answer
        // may arrive while another video is already in the field.
        let height = audioOnly ? nil : prober.selectedHeight(qualityHeight)
        let item = QueuedDownload(url: url, destination: URL(fileURLWithPath: destinationPath), maxHeight: height,
                                  audioOnly: audioOnly, stripAudio: videoNoAudio && !audioOnly,
                                  videoFormat: .current, audioFormat: .current,
                                  expectedBytes: prober.expectedSize(height: height, audioOnly: audioOnly, stripAudio: videoNoAudio),
                                  exactHeight: height != nil)
        if let list = PlaylistLink.detect(url) {
            PlaylistFlow.start(list, ytDlp: prober.ytDlpPath, request: item,
                               hooks: .init(status: { text, isError in
                                   guard item.matchesInput(link) else { return }
                                   if let text { show(text, isError: isError) } else { note = nil }
                               }, safariBlocked: {
                                   if item.matchesInput(link) { playlistNeedsAccess = true }
                               }, single: { addSingle(item) }, added: {
                                   if item.matchesInput(link) { link = "" }
                               }))
            return
        }
        addSingle(item)
    }

    private func addSingle(_ item: QueuedDownload) {
        if DownloadQueue.shared.isActive(url: item.url, audioOnly: item.audioOnly) {
            if item.matchesInput(link) { show(tr("Эта ссылка уже скачивается или стоит в очереди")) }
            return
        }
        DownloadQueue.shared.submitUnlessDownloaded(item) {
            guard item.matchesInput(link) else { return }
            link = ""
            show(tr("Добавлено в очередь"))
        }
    }

    private func show(_ text: String, isError: Bool = false) {
        note = text
        noteIsError = isError
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if note == text { note = nil } }
    }
}

/// Card positions use the same coordinates as the pointer, even while the list scrolls.
private struct WaitingFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// Keep a long queue scrolling while the pointer is held near a visible edge.
private struct QueueAutoscroll: NSViewRepresentable {
    let point: CGPoint?
    let origin: CGPoint
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(view: view, y: point.map { $0.y - origin.y })
    }
    func makeCoordinator() -> Driver { Driver() }
    final class Driver {
        private var timer: Timer?
        private var delta: CGFloat = 0
        func update(view: NSView, y: CGFloat?) {
            guard let y, let scroll = view.enclosingScrollView else { stop(); return }
            let clip = scroll.contentView
            let local = y - clip.bounds.minY
            let height = clip.bounds.height
            delta = local < 28 ? -6 : (local > height - 28 ? 6 : 0)
            guard delta != 0, local >= -12, local <= height + 12 else { stop(); return }
            guard timer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak scroll] timer in
                guard let self, let scroll else { timer.invalidate(); return }
                let clip = scroll.contentView
                let bounds = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: self.delta))
                clip.scroll(to: bounds.origin)
                scroll.reflectScrolledClipView(clip)
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        private func stop() { timer?.invalidate(); timer = nil }
        deinit { timer?.invalidate() }
    }
}

private struct WaitingDrag {
    let source: UUID
    var pointer: CGPoint
}

struct QueueView: View {
    @ObservedObject var manager: DownloadManager
    var onClose: () -> Void

    @ObservedObject private var queue = DownloadQueue.shared
    @ObservedObject private var languageSettings = LanguageSettings.shared
    @State private var missingFile: UUID?
    @State private var waitingFrames: [UUID: CGRect] = [:]
    @GestureState private var drag: WaitingDrag?

    private func insertion(at point: CGPoint) -> (id: UUID, after: Bool)? {
        guard let (id, frame) = waitingFrames.first(where: { $0.value.insetBy(dx: 0, dy: -5).contains(point) })
        else { return nil }
        return (id, point.y >= frame.midY)
    }

    private func reorder(_ source: UUID) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                state = WaitingDrag(source: source, pointer: value.location)
            }
            .onEnded { value in
                guard let drop = insertion(at: value.location) else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    queue.moveWaiting(source, relativeTo: drop.id, after: drop.after)
                }
            }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top to bottom: the title, where the next link is added, then the queue itself.
            WindowTitleRow(title: tr("Очередь загрузок"))
                .padding(EdgeInsets(top: 22, leading: 24, bottom: 10, trailing: 24))
                .frame(maxWidth: .infinity, alignment: .leading)
            QueueAdder()
                .padding(EdgeInsets(top: 0, leading: 24, bottom: 12, trailing: 24))
            ThinLine().padding(.horizontal, 24)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if queue.restoreFailed { Text(tr("Не получилось восстановить очередь")).foregroundStyle(.red) }
                    if queue.pendingCount == 0 && queue.busyCount == 0 {
                        Text(tr("Очередь пуста"))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 30)
                    }
                    ForEach(queue.managers, id: \.queueIdentity) { manager in
                        RunningCard(manager: manager, job: queue.running.first { $0.manager === manager })
                    }
                    ForEach(queue.items) { waitingCard($0) }
                    if !queue.finished.isEmpty {
                        if queue.busyCount > 0 || !queue.items.isEmpty {
                            ThinLine().padding(.top, 6)
                        }
                        HStack(spacing: 8) {
                            Text(tr("Недавно завершённые")).font(.subheadline.weight(.semibold))
                            Spacer(minLength: 8)
                            // A real button with a body to hit (a bare caption was only clickable on its letters).
                            Button { queue.clearFinished() } label: { Text(tr("Очистить")).lineLimit(1).fixedSize() }
                                .buttonStyle(SoftPillStyle(compact: true))
                        }
                        .padding(.top, 8)
                        ForEach(queue.finished) { finishedCard($0) }
                    }
                }
                .padding(EdgeInsets(top: 14, leading: 24, bottom: 8, trailing: 24))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GeometryReader { proxy in
                    QueueAutoscroll(point: drag?.pointer, origin: proxy.frame(in: .global).origin)
                        .allowsHitTesting(false)
                })
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .onPreferenceChange(WaitingFrames.self) { waitingFrames = $0 }
            ThinLine().padding(.horizontal, 24)
            HStack(spacing: 10) {
                // The managers' own state isn't published through the queue, so look again twice a second.
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    HStack(spacing: 10) {
                        if queue.canPauseAll {
                            Button(tr("Остановить все")) { queue.pauseAll() }
                                .buttonStyle(SoftPillStyle())
                                .lineLimit(1).fixedSize()
                        } else if queue.hasPaused {
                            Button(tr("Продолжить все")) { queue.resumeAll() }
                                .buttonStyle(SoftPillStyle())
                                .lineLimit(1).fixedSize()
                        }
                        if queue.busyCount > 0 || !queue.items.isEmpty {
                            Button(tr("Удалить все")) { queue.cancelAll() }
                                .buttonStyle(SoftPillStyle())
                                .lineLimit(1).fixedSize()
                        }
                    }
                }
                Spacer(minLength: 8)
                Button(tr("Закрыть")) { onClose() }
                    .buttonStyle(PrimaryPillStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .padding(EdgeInsets(top: 12, leading: 24, bottom: 16, trailing: 24))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func waitingCard(_ item: QueuedDownload) -> some View {
        let preview = queue.previews[item.id]
        let needed = queue.spaceNeeded[item.id]
        return DownloadCard(title: preview?.title ?? item.title,
                            subtitle: item.subtitle,
                            image: preview?.image,
                            progress: nil,
                            statusIcon: needed == nil ? "clock" : "externaldrive.badge.exclamationmark",
                            status: needed.map(DownloadSpace.message) ?? tr("Ждёт очереди")) {
            if needed != nil {
                CardButton(title: tr("Выбрать диск")) { queue.chooseDisk(item.id) }
                CardButton(title: tr("Повторить")) { queue.retrySpace(item.id) }
            }
            CardButton(systemImage: "xmark", help: tr("Убрать из очереди")) { queue.remove(item.id) }
        }
        .onAppear { queue.loadThumbnailIfNeeded(item) }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .simultaneousGesture(reorder(item.id))
        .opacity(drag?.source == item.id ? 0.48 : 1)
        .background(GeometryReader { proxy in
            Color.clear.preference(key: WaitingFrames.self,
                                   value: [item.id: proxy.frame(in: .global)])
        })
        .overlay {
            if let drag, drag.source != item.id, let drop = insertion(at: drag.pointer), drop.id == item.id {
                Capsule().fill(Color.accentColor).frame(height: 3)
                    .frame(maxHeight: .infinity, alignment: drop.after ? .bottom : .top)
                    .offset(y: drop.after ? 5 : -5).allowsHitTesting(false)
            }
        }
    }

    private func finishedCard(_ item: FinishedDownload) -> some View {
        DownloadCard(title: item.title,
                     subtitle: item.subtitle,
                     image: item.image,
                     progress: item.succeeded ? 1 : nil,
                     statusIcon: item.succeeded ? (item.issue == nil ? "checkmark.circle.fill" : "exclamationmark.triangle") : "xmark.circle",
                     status: item.issue?.text ?? retranslated(item.note) ?? tr(item.note),
                     countries: item.issue?.countries ?? []) {
            if let file = item.fileURL {
                if missingFile == item.id {
                    // Red on a light pill: readable on top of any cover picture.
                    Text(FileReveal.missingText(folder: false))
                        .font(.caption.weight(.semibold)).foregroundStyle(.red).lineLimit(1).fixedSize()
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(0.92)))
                } else {
                    CardButton(title: FileReveal.buttonTitle(folder: false)) {
                        if !FileReveal.show(file) {
                            missingFile = item.id
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if missingFile == item.id { missingFile = nil } }
                        }
                    }
                }
            }
            if item.needsFullDiskAccess {
                CardButton(systemImage: "lock.shield", help: tr("Открыть настройки")) { DiskAccessSettings.open() }
            }
            if queue.canRetry(item) {
                CardButton(title: item.issue?.restartFromBeginning == true ? tr("Скачать заново") : tr("Повторить")) {
                    queue.retry(item.id)
                }
            }
            CardButton(systemImage: "xmark", help: tr("Убрать из списка")) { queue.removeFinished(item.id) }
        }
    }
}

private extension DownloadManager {
    var queueIdentity: ObjectIdentifier { ObjectIdentifier(self) }
}

/// One running (or paused) download, with its own pause and cancel.
private struct RunningCard: View {
    @ObservedObject private var languageSettings = LanguageSettings.shared   // texts below are looked up on every redraw
    @ObservedObject var manager: DownloadManager
    let job: RunningJob?
    @ObservedObject private var queue = DownloadQueue.shared

    var body: some View {
        if manager.isRunning || manager.isPaused || manager.needsFolder {
            let url = job?.item.url ?? UnfinishedDownload.saved?.url ?? ""
            let preview = job.flatMap { queue.previews[$0.item.id] }
            let savedName = UnfinishedDownload.saved.flatMap { $0.url == url ? $0.name : nil }
            let host = job?.item.title ?? URL(string: url)?.host ?? url
            DownloadCard(title: preview?.title ?? savedName ?? host,
                         subtitle: job?.item.subtitle ?? host,
                         image: preview?.image,
                         progress: manager.progress,
                         creeping: manager.isRunning && !manager.isPaused,
                         startedAt: manager.isRunning && !manager.isPaused ? manager.downloadStartTime : nil,
                         statusIcon: manager.needsFolder ? "folder" : (manager.isPaused ? "pause.circle" : "arrow.down.circle"),
                         status: manager.needsFolder ? DestinationPicker.recoveryMessage(for: manager) : (manager.isPaused ? tr("Пауза: нажми «Продолжить»") : manager.statusLine)) {
                if manager.needsFolder {
                    if !manager.waitingForDisk {
                        CardButton(title: DestinationPicker.recoveryButton) { DestinationPicker.recover(manager) }
                    }
                } else if manager.isPaused {
                    CardButton(title: tr("Продолжить")) { manager.resume() }
                } else if manager.pausable {
                    CardButton(title: tr("Пауза")) { manager.pause() }
                        .disabled(!manager.canPause)
                }
                if !manager.needsFolder {
                    CardButton(systemImage: "xmark", help: tr("Отменить")) { manager.cancel() }
                }
            }
            .onAppear { if let item = job?.item { queue.loadThumbnailIfNeeded(item) } }
        }
    }
}

private struct CardButton: View {
    var title: String? = nil
    var systemImage: String? = nil
    var help: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 12, weight: .semibold))
                } else if let title {
                    Text(title).font(.caption.weight(.medium)).lineLimit(1).fixedSize()
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, systemImage == nil ? 10 : 8)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.18)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help.isEmpty ? (title ?? "") : help)   // read out in the app's language
    }
}

/// A download as a rectangle with its cover picture behind the text.
private struct DownloadCard<Actions: View>: View {
    @ObservedObject private var languageSettings = LanguageSettings.shared   // texts below are looked up on every redraw
    let title: String
    let subtitle: String
    let image: NSImage?
    let progress: Double?
    var creeping = false
    /// When set, a running count of seconds is shown at the end of the status row.
    var startedAt: Date? = nil
    let statusIcon: String
    let status: String
    var countries: [String] = []
    @ViewBuilder var actions: Actions

    /// Shown behind the text when the site gave no cover picture.
    private static var placeholder: NSImage? {
        Bundle.main.url(forResource: "CardPlaceholder", withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    }

    var body: some View {
        ZStack {
            Color.clear
                .background(
                    Group {
                        if let picture = image ?? Self.placeholder {
                            Color.clear.overlay(Image(nsImage: picture).resizable().scaledToFill())
                        } else {
                            Color.gray.opacity(0.45)
                        }
                    }
                )
                .clipped()
            LinearGradient(colors: [.black.opacity(0.35), .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 6) { actions }
                }
                .padding(10)
                Spacer(minLength: 0)
                if let progress {
                    SmoothBar(value: progress, creeping: creeping, height: 3, tint: .red,
                              track: Color.white.opacity(0.25), square: true)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: statusIcon)
                    DownloadIssueDetails(codes: countries) {
                        Text(status).fixedSize(horizontal: false, vertical: true).monospacedDigit()
                    }
                    Spacer(minLength: 0)
                    // The same «the app hasn't frozen» counter as under the bar of the main window.
                    if let startedAt {
                        TimelineView(.periodic(from: startedAt, by: 1)) { context in
                            Text("\(max(0, Int(context.date.timeIntervalSince(startedAt)))) " + tr("с"))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.6))
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.35))
            }
        }
        .frame(minHeight: 104)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.12)))
    }
}


// MARK: - «Файл уже скачан»

enum AlreadyDownloadedChoice { case show, again, cancel }

final class AlreadyDownloadedPanel {
    static let shared = AlreadyDownloadedPanel()
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var answered = false

    func ask(file: URL, onChoice: @escaping (AlreadyDownloadedChoice) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        window?.close()
        answered = false

        func finish(_ choice: AlreadyDownloadedChoice) {
            guard !answered else { return }
            answered = true
            window?.close()
            onChoice(choice)
        }

        let win = makeDialogWindow(AlreadyDownloadedView(fileName: file.lastPathComponent, onChoose: finish))
        win.makeKeyAndOrderFront(nil)
        window = win

        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { _ in finish(.cancel) }
    }
}

private struct AlreadyDownloadedView: View {
    let fileName: String
    let onChoose: (AlreadyDownloadedChoice) -> Void

    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        DialogLayout(title: tr("Файл уже скачан"),
                     message: tr("Такой файл уже есть. Показать его или скачать ещё раз?"),
                     width: 480,
                     extra: {
            Text(fileName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
        }, buttons: {
            DialogButton(title: tr("Скачать ещё раз")) { onChoose(.again) }
            DialogButton(title: tr("Показать файл"), primary: true) { onChoose(.show) }
        })
    }
}
