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

    /// A playlist address has no single video to probe. Offer height limits for its entries.
    static func qualityLimits(for link: String) -> [Int]? {
        guard detect(link)?.hasVideo == false else { return nil }
        return [4320, 2160, 1440, 1080, 720, 480, 360, 240, 144]
    }

    struct Entry {
        let url: String
        let title: String?
    }

    /// Reads the playlist's title and videos (without downloading anything).
    /// Blocking — call from a background queue. `entries` holds at most `limit`
    /// videos; `total` is how many the playlist really has.
    static func fetch(listURL: String, ytDlp: String, limit: Int = 1000, safariBlocked: inout Bool, failure: inout String)
        -> (title: String?, entries: [Entry], total: Int)? {
        for cookies in DownloadManager.metadataCookieArgs(trySafari: true) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ytDlp)
            p.arguments = ["--flat-playlist", "--no-warnings", "--print", "%(url)s\t%(title)s\t%(playlist_title)s"]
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
                    failure = DownloadManager.isBotCheck(text.lowercased()) ? DownloadManager.youTubeBotMessage() : DownloadManager.authWallMessage(fdaBlocked: false, link: listURL)
                    continue
                }
                if DownloadManager.browserCookiesFailed(in: text, cookieArgs: cookies) { continue }
                safariBlocked = false
                if let issue = DownloadIssue.classify(text, link: listURL) { failure = issue.text }
                else { DiagnosticReporter.noteDownloadFailure(category: "ошибка плейлиста", host: URL(string: listURL)?.host, log: text) }
                return nil
            }

            func clean(_ s: String?) -> String? {
                guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty, s != "NA" else { return nil }
                return s
            }
            var title: String?
            var entries: [Entry] = []
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard let url = clean(parts.first), url.hasPrefix("http") else { continue }
                if title == nil { title = clean(parts.count > 2 ? parts[2] : nil) }
                entries.append(Entry(url: url, title: clean(parts.count > 1 ? parts[1] : nil)))
            }
            if entries.isEmpty { safariBlocked = false; failure = tr("В плейлисте нет видео"); return nil }
            return (title, Array(entries.prefix(limit)), entries.count)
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

// MARK: - The question window

enum PlaylistChoice { case whole, single, cancel }

/// «Это плейлист» — a window in the app's own style (like «Дополнительно» or the
/// history), not a system alert. Closing it with the red button counts as «Отмена».
final class PlaylistQuestionPanel {
    static let shared = PlaylistQuestionPanel()
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var answered = false

    func ask(message: String, canTakeWhole: Bool, canTakeSingle: Bool, onChoice: @escaping (PlaylistChoice) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        window?.close()
        answered = false

        func finish(_ choice: PlaylistChoice) {
            guard !answered else { return }
            answered = true
            window?.close()
            onChoice(choice)
        }

        let win = makeDialogWindow(PlaylistQuestionView(
            message: message, canTakeWhole: canTakeWhole, canTakeSingle: canTakeSingle, onChoose: finish))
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
    let onChoose: (PlaylistChoice) -> Void

    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        DialogLayout(title: tr("Это плейлист"), message: message, width: 540) {
            DialogButton(title: tr("Отмена")) { onChoose(.cancel) }
            if canTakeSingle {
                DialogButton(title: tr("Только это видео")) { onChoose(.single) }
            }
            if canTakeWhole {
                DialogButton(title: tr("Весь плейлист"), primary: true) { onChoose(.whole) }
            }
        }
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

    static func start(_ list: PlaylistLink, ytDlp: String?, maxHeight: Int?, audioOnly: Bool, stripAudio: Bool,
                      destination: URL, hooks: Hooks) {
        guard let ytDlp, !reading else { return }
        reading = true
        hooks.status(tr("Читаю плейлист…"), false)
        DispatchQueue.global(qos: .userInitiated).async {
            var blocked = false
            var failure = tr("Не получилось открыть плейлист. Попробуй ещё раз.")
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
                ask(list, result: result, maxHeight: maxHeight, audioOnly: audioOnly, stripAudio: stripAudio, destination: destination, hooks: hooks)
            }
        }
    }

    private static func ask(_ list: PlaylistLink,
                            result: (title: String?, entries: [PlaylistLink.Entry], total: Int)?,
                            maxHeight: Int?, audioOnly: Bool, stripAudio: Bool, destination: URL, hooks: Hooks) {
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
        PlaylistQuestionPanel.shared.ask(message: text, canTakeWhole: result != nil, canTakeSingle: list.hasVideo) { choice in
            switch choice {
            case .whole:
                if let result {
                    let added = enqueue(result, list: list, maxHeight: maxHeight, audioOnly: audioOnly, stripAudio: stripAudio, destination: destination)
                    hooks.status(added == 0 ? tr("Эти видео уже в очереди") : trf("В очередь добавлено видео: %d", added), added == 0)
                    hooks.added()
                }
            case .single:
                hooks.single()
            case .cancel:
                break
            }
        }
    }

    /// Puts every video of the playlist into the queue, in its own folder.
    static func enqueue(_ result: (title: String?, entries: [PlaylistLink.Entry], total: Int), list: PlaylistLink,
                                maxHeight: Int?, audioOnly: Bool, stripAudio: Bool, destination: URL,
                                queue: DownloadQueue = .shared) -> Int {
        let folder = destination.appendingPathComponent(PlaylistLink.folderName(for: result.title), isDirectory: true)
        let playlist = PlaylistInfo(id: UUID(), title: result.title, listURL: list.listURL,
                                    thumbnail: result.entries.first.flatMap { PlaylistLink.thumbnail(forVideoURL: $0.url) },
                                    folder: folder)
        return queue.submit(result.entries.map { entry in
            QueuedDownload(url: entry.url, destination: folder, maxHeight: audioOnly ? nil : maxHeight,
                           audioOnly: audioOnly, stripAudio: stripAudio,
                           videoFormat: .current, audioFormat: .current,
                           knownTitle: entry.title,
                           thumbnail: PlaylistLink.thumbnail(forVideoURL: entry.url),
                           playlist: playlist)
        })
    }
}
