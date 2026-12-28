import AppKit
import SwiftUI

/// A YouTube link that carries a playlist (`…&list=…`, or `/playlist?list=…`).
struct PlaylistLink {
    /// The link also names one particular video (`watch?v=…&list=…`).
    let hasVideo: Bool
    /// Address of the playlist itself, for listing its videos.
    let listURL: String

    /// Auto-generated "Mix" lists («RD…») never end, so they aren't treated as playlists.
    static func detect(_ raw: String) -> PlaylistLink? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.lowercased().hasPrefix("http") ? trimmed : "https://" + trimmed
        guard let components = URLComponents(string: text),
              let host = components.host?.lowercased(),
              host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtu.be",
              let list = components.queryItems?.first(where: { $0.name == "list" })?.value,
              !list.isEmpty, !list.hasPrefix("RD") else { return nil }
        let hasVideo = components.queryItems?.contains { $0.name == "v" } == true
            || (host == "youtu.be" && components.path.count > 1)
        return PlaylistLink(hasVideo: hasVideo, listURL: "https://www.youtube.com/playlist?list=\(list)")
    }

    struct Entry {
        let url: String
        let title: String?
    }

    struct Contents {
        let title: String?
        let entries: [Entry]
        let total: Int
        var cookies: [String] = []
    }

    static func playlistIssue(_ log: String) -> String? {
        let last = log.lowercased().components(separatedBy: "error:").last ?? ""
        if ["playlist has been deleted", "playlist was deleted", "playlist has been removed",
            "playlist was removed"].contains(where: last.contains) { return tr("Плейлист удалён.") }
        if ["private playlist", "playlist is private", "playlist is password protected"].contains(where: last.contains) {
            return tr("Доступ к этому плейлисту ограничен.")
        }
        if last.contains("playlist is empty") { return tr("В плейлисте нет видео.") }
        if last.contains("no available videos") || last.contains("all videos are unavailable") {
            return tr("В этом плейлисте нет доступных видео.")
        }
        return nil
    }

    /// Reads the playlist's title and videos (without downloading anything).
    /// Blocking — call from a background queue. `entries` holds at most `limit`
    /// videos; `total` is how many the playlist really has.
    static func fetch(listURL: String, ytDlp: String, limit: Int = 1000, safariBlocked: inout Bool, failure: inout String)
        -> Contents? {
        for cookies in DownloadManager.metadataCookieArgs(trySafari: true) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ytDlp)
            p.arguments = ["--flat-playlist", "--skip-download", "--no-warnings",
                           "--print", "%(url)s\t%(title)s\t%(playlist_title)s\t%(availability)s",
                           "--print", "playlist:SCORPENA_COUNT|%(playlist_count)s"]
                + DownloadManager.jsRuntimeArgs() + cookies + [listURL]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = DownloadManager.toolSearchPath(ytDlp: ytDlp)
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            do { try p.run() } catch {
                failure = tr("Не получилось запустить загрузчик")
                DiagnosticReporter.report(.toolBroken, details: error.localizedDescription)
                return nil
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            if p.terminationStatus != 0 {
                let blocked = DownloadManager.safariCookiesBlocked(in: text, cookieArgs: cookies)
                safariBlocked = safariBlocked || blocked
                if DownloadManager.isAuthWall(text.lowercased()) {
                    failure = playlistIssue(text) ?? (DownloadManager.isBotCheck(text.lowercased()) ? DownloadManager.youTubeBotMessage() : DownloadManager.authWallMessage(fdaBlocked: false, link: listURL))
                    continue
                }
                if DownloadManager.browserCookiesFailed(in: text, cookieArgs: cookies) { continue }
                safariBlocked = false
                if let message = playlistIssue(text) { failure = message }
                else if let issue = DownloadIssue.classify(text, link: listURL, canChangeQuality: false),
                        issue != .connectionLost { failure = issue.text }
                else {
                    failure = tr("Не получилось открыть плейлист.")
                    DiagnosticReporter.noteDownloadFailure(category: "ошибка плейлиста", source: listURL, log: text)
                }
                return nil
            }

            func clean(_ s: String?) -> String? {
                guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty, s != "NA" else { return nil }
                return s
            }
            var title: String?
            var entries: [Entry] = []
            var unavailable = 0
            var count: Int?
            for line in text.split(separator: "\n") {
                if line.hasPrefix("SCORPENA_COUNT|") {
                    count = Int(line.dropFirst("SCORPENA_COUNT|".count))
                    continue
                }
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                // A private video with a real title may be accessible to its owner.
                if parts.count > 1, ["[Deleted video]", "[Private video]"].contains(parts[1]),
                   parts.count < 4 || parts[3] != "public" {
                    unavailable += 1
                    continue
                }
                guard let url = clean(parts.first), url.hasPrefix("http") else { continue }
                if title == nil { title = clean(parts.count > 2 ? parts[2] : nil) }
                entries.append(Entry(url: url, title: clean(parts.count > 1 ? parts[1] : nil)))
            }
            if entries.isEmpty {
                safariBlocked = false
                if unavailable > 0, count == nil || count == unavailable {
                    failure = tr("В этом плейлисте нет доступных видео.")
                } else if count == 0 {
                    failure = tr("В плейлисте нет видео.")
                } else {
                    failure = tr("Не получилось открыть плейлист.")
                    DiagnosticReporter.noteDownloadFailure(category: "ошибка плейлиста", source: listURL,
                                                          log: "ERROR: No readable playlist entries")
                }
                return nil
            }
            return Contents(title: title, entries: Array(entries.prefix(limit)), total: entries.count, cookies: cookies)
        }
        return nil
    }

    /// A folder name made from the playlist title.
    static func folderName(for title: String?) -> String {
        let base = (title ?? "").replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? tr("Плейлист") : String(base.prefix(80))
    }

    /// The small picture YouTube keeps for every video.
    static func thumbnail(forVideoURL url: String) -> URL? {
        guard let id = URLComponents(string: url)?.queryItems?.first(where: { $0.name == "v" })?.value else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")
    }
}

/// Reads real formats while the playlist dialog is open. The user can start with the best
/// available quality immediately, and closing the dialog stops the format check.
final class PlaylistQualityCheck: ObservableObject {
    @Published private(set) var heights: [Int] = []
    @Published private(set) var isChecking = false
    private var process: Process?

    // Ask yt-dlp for just the fields the picker needs, without the stream URLs or other metadata.
    static let outputTemplate = "SCORPENA_PLAYLIST|%(formats.:.{height,vcodec,has_drm})j"

    static func resolutions(in line: Data) -> [Int] {
        let prefix = Data("SCORPENA_PLAYLIST|".utf8)
        guard line.starts(with: prefix),
              let formats = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(prefix.count)))) as? [[String: Any]] else { return [] }
        return formats.compactMap { format in
            guard let height = format["height"] as? Int, height > 0,
                  let codec = format["vcodec"] as? String, codec != "none", (format["has_drm"] as? Bool) != true else { return nil }
            return height <= 720 || [1080, 1440, 2160].contains(height) ? height : nil
        }
    }

    func start(contents: PlaylistLink.Contents, ytDlp: String) {
        var seen = Set<String>()
        let urls = contents.entries.map(\.url).filter { seen.insert($0).inserted }
        guard !urls.isEmpty else { return }
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: ytDlp)
        tool.arguments = ["--skip-download", "--no-playlist", "--ignore-errors", "--no-warnings", "--socket-timeout", "10",
                          "--print", Self.outputTemplate] + DownloadManager.jsRuntimeArgs() + contents.cookies + ["--"] + urls
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = DownloadManager.toolSearchPath(ytDlp: ytDlp)
        tool.environment = env
        let output = Pipe()
        tool.standardOutput = output
        tool.standardError = FileHandle.nullDevice
        do { try tool.run() } catch { return }
        process = tool
        isChecking = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buffer = Data()
            var found = Set<Int>()
            while let chunk = try? output.fileHandleForReading.read(upToCount: 8192), !chunk.isEmpty {
                buffer.append(chunk)
                var additions = Set<Int>()
                while let newline = buffer.firstIndex(of: 10) {
                    additions.formUnion(Self.resolutions(in: buffer.prefix(upTo: newline)))
                    buffer.removeSubrange(...newline)
                }
                let newHeights = additions.subtracting(found)
                if !newHeights.isEmpty {
                    found.formUnion(newHeights)
                    let heights = found.sorted(by: >)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.process === tool else { return }
                        self.heights = heights
                    }
                }
            }
            tool.waitUntilExit()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === tool else { return }
                self.process = nil
                self.isChecking = false
            }
        }
    }

    func cancel() {
        if let process, process.isRunning { process.terminate() }
        process = nil
        isChecking = false
    }
}

// MARK: - The question window

enum PlaylistChoice { case whole(maxHeight: Int?), single, cancel }

/// «Это плейлист» — a window in the app's own style (like «Дополнительно» or the
/// history), not a system alert. Closing it with the red button counts as «Отмена».
final class PlaylistQuestionPanel {
    static let shared = PlaylistQuestionPanel()
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    func ask(message: String, canTakeWhole: Bool, canTakeSingle: Bool, quality: PlaylistQualityCheck?,
             onChoice: @escaping (PlaylistChoice) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        window?.close()
        var answered = false

        func finish(_ choice: PlaylistChoice) {
            guard !answered else { return }
            answered = true
            quality?.cancel()
            window?.close()
            onChoice(choice)
        }

        let win = makeDialogWindow(PlaylistQuestionView(
            message: message, canTakeWhole: canTakeWhole, canTakeSingle: canTakeSingle, quality: quality, onChoose: finish))
        win.makeKeyAndOrderFront(nil)
        window = win

        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { _ in finish(.cancel) }
    }
}

private struct PlaylistQuestionView: View {
    let message: String
    let canTakeWhole: Bool
    let canTakeSingle: Bool
    let quality: PlaylistQualityCheck?
    let onChoose: (PlaylistChoice) -> Void

    @ObservedObject private var languageSettings = LanguageSettings.shared
    @State private var height = 0

    var body: some View {
        DialogLayout(title: tr("Это плейлист"), message: message, width: 540) {
            if let quality { PlaylistQualityPicker(quality: quality, height: $height) }
        } buttons: {
            DialogButton(title: tr("Отмена")) { onChoose(.cancel) }
            if canTakeSingle {
                DialogButton(title: tr("Только это видео")) { onChoose(.single) }
            }
            if canTakeWhole {
                DialogButton(title: tr("Весь плейлист"), primary: true) {
                    onChoose(.whole(maxHeight: height > 0 ? height : nil))
                }
            }
        }
    }
}

private struct PlaylistQualityPicker: View {
    @ObservedObject private var languageSettings = LanguageSettings.shared
    @ObservedObject var quality: PlaylistQualityCheck
    @Binding var height: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Picker(tr("Выбор качества:"), selection: $height) {
                    Text(tr("Лучшее для каждого видео")).tag(0)
                    ForEach(quality.heights, id: \.self) { height in
                        Text(trf("До %dp", height)).tag(height)
                    }
                }
                .pickerStyle(.menu)
                DotsSpinner().opacity(quality.isChecking ? 1 : 0)
                    .accessibilityHidden(!quality.isChecking)
            }
            Text(tr("Каждое видео скачается в выбранном качестве или в ближайшем доступном."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - The playlist flow, the same in every window

/// A link with a playlist in it: read the playlist first (so the question can say how many videos
/// it has), ask — the whole playlist or just the one video? — and put the videos into the queue,
/// in a folder of their own. The main window and the queue window both run exactly this.
enum PlaylistFlow {
    struct Hooks {
        /// A line for the status under the link field (nil clears it); `isError` for a problem.
        var status: (String?, _ isError: Bool) -> Void
        /// yt-dlp tried Safari and macOS blocked its cookie database.
        var safariBlocked: () -> Void = {}
        /// «Только это видео».
        var single: () -> Void
        /// Videos went to the queue.
        var added: () -> Void
    }

    private static var reading = false

    static func start(_ list: PlaylistLink, ytDlp: String?, request: QueuedDownload, hooks: Hooks) {
        guard let ytDlp, !reading else { return }
        reading = true
        hooks.status(tr("Читаю плейлист…"), false)
        DispatchQueue.global(qos: .userInitiated).async {
            var blocked = false
            var failure = tr("Не получилось открыть плейлист.")
            let result = PlaylistLink.fetch(listURL: list.listURL, ytDlp: ytDlp, safariBlocked: &blocked, failure: &failure)
            let needsAccess = blocked && result == nil
            DispatchQueue.main.async {
                reading = false
                hooks.status(nil, false)
                if result == nil {
                    hooks.status(needsAccess ? DownloadManager.authWallMessage(fdaBlocked: true) : failure, true)
                    if needsAccess { hooks.safariBlocked() }
                }
                guard result != nil || list.hasVideo else { return }
                ask(list, result: result, ytDlp: ytDlp, request: request, hooks: hooks)
            }
        }
    }

    private static func ask(_ list: PlaylistLink,
                            result: PlaylistLink.Contents?,
                            ytDlp: String, request: QueuedDownload, hooks: Hooks) {
        var text: String
        switch (result, list.hasVideo) {
        case let (result?, _) where result.total == 1:
            text = tr("В плейлисте одно видео. Скачать его?")
        case let (result?, true):
            text = trf("В плейлисте %d видео. Скачать весь плейлист или только это видео?", result.total)
        case let (result?, false):
            text = trf("В плейлисте %d видео. Скачать их все? Они встанут в очередь загрузок.", result.total)
        default:
            text = tr("Плейлист открыть не получилось. Скачать только это видео?")
        }
        if let result, result.total > result.entries.count {
            text += "\n\n" + trf("За один раз добавятся первые %d.", result.entries.count)
        }
        let quality = result != nil && !request.audioOnly ? PlaylistQualityCheck() : nil
        PlaylistQuestionPanel.shared.ask(message: text, canTakeWhole: result != nil, canTakeSingle: list.hasVideo, quality: quality) { choice in
            switch choice {
            case .whole(let maxHeight):
                if let result {
                    let added = enqueue(result, list: list, maxHeight: maxHeight, audioOnly: request.audioOnly,
                                        stripAudio: request.stripAudio, destination: request.destination,
                                        videoFormat: request.videoFormat, audioFormat: request.audioFormat)
                    hooks.status(added == 0 ? tr("Эти видео уже в очереди") : trf("В очередь добавлено видео: %d", added), added == 0)
                    if added > 0 { hooks.added() }
                }
            case .single:
                hooks.single()
            case .cancel:
                break
            }
        }
        if let result { quality?.start(contents: result, ytDlp: ytDlp) }
    }

    /// Puts every video of the playlist into the queue, in its own folder.
    static func enqueue(_ result: PlaylistLink.Contents, list: PlaylistLink,
                                maxHeight: Int?, audioOnly: Bool, stripAudio: Bool, destination: URL,
                                videoFormat: VideoFormat = .current, audioFormat: AudioFormat = .current,
                                queue: DownloadQueue = .shared) -> Int {
        let folder = destination.appendingPathComponent(PlaylistLink.folderName(for: result.title), isDirectory: true)
        let playlist = PlaylistInfo(id: UUID(), title: result.title, listURL: list.listURL,
                                    thumbnail: result.entries.first.flatMap { PlaylistLink.thumbnail(forVideoURL: $0.url) },
                                    folder: folder)
        return queue.submit(result.entries.map { entry in
            QueuedDownload(url: entry.url, destination: folder, maxHeight: audioOnly ? nil : maxHeight,
                           audioOnly: audioOnly, stripAudio: stripAudio,
                           videoFormat: videoFormat, audioFormat: audioFormat,
                           knownTitle: entry.title,
                           thumbnail: PlaylistLink.thumbnail(forVideoURL: entry.url),
                           playlist: playlist)
        })
    }
}
