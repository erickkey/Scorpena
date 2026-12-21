import Foundation
import AppKit
import CryptoKit

/// Automatic reports to the developer. Download failures include the source page.
/// Each download error gets up to three reports per video and install.
/// The user can turn off reporting in «Дополнительно».
enum DiagnosticReporter {
    static let enabledKey = "sendDiagnosticReports"
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    enum Kind: String {
        case appUpdateFailed = "не удалось обновить приложение"
        case appUpdateRolledBack = "новая версия не запустилась, вернули прежнюю"
        case ytDlpRolledBack = "yt-dlp откатили после обновления"
        case dataRead = "не удалось прочитать сохранённые данные"
        case crash = "приложение аварийно закрылось"
        case toolBroken = "встроенный инструмент не работает"
        case repeatedFailures = "ошибка скачивания"
    }

    private static let sentKey = "diagnosticReportSentAt"
    private static let idKey = "diagnosticInstallId"
    private static let crashCheckKey = "diagnosticLastCrashCheck"

    // MARK: Sending

    private static let delivery = DispatchQueue(label: "Scorpena.diagnostics")
    private static let pendingKey = "diagnosticPendingReports"
    private static var sending = false
    private static var retryScheduled = false

    /// Keep pending messages and delivery acknowledgements together so a restart can't
    /// lose a message between removing it from the queue and recording its delivery.
    struct Outbox {
        private static let storeKey = "diagnosticOutbox"
        private static let downloadPrefix = "download:"
        private(set) var pending: [String: String]
        private var sent: [String: Double]

        init(from defaults: UserDefaults) {
            if let state = defaults.dictionary(forKey: Self.storeKey) {
                pending = state["pending"] as? [String: String] ?? [:]
                sent = state["sent"] as? [String: Double] ?? [:]
            } else {
                pending = defaults.dictionary(forKey: pendingKey) as? [String: String] ?? [:]
                sent = defaults.dictionary(forKey: sentKey) as? [String: Double] ?? [:]
            }
        }

        func save(to defaults: UserDefaults) {
            defaults.set(["pending": pending, "sent": sent], forKey: Self.storeKey)
            defaults.removeObject(forKey: pendingKey)
            defaults.removeObject(forKey: sentKey)
        }

        mutating func enqueue(_ kind: Kind, downloadCause: String?, at now: TimeInterval,
                              message: @autoclosure () -> String) {
            sent = sent.filter { $0.key.hasPrefix(Self.downloadPrefix) || now - $0.value < 20 * 3600 }
            let keys = downloadCause.map { cause in
                (1...3).map { "\(Self.downloadPrefix)\(cause):\($0)" }
            } ?? [kind.rawValue]
            guard let key = keys.first(where: { sent[$0] == nil && pending[$0] == nil }) else { return }
            pending[key] = message()
        }

        mutating func confirm(_ key: String, at now: TimeInterval) {
            pending.removeValue(forKey: key)
            sent[key] = now
        }

        mutating func discardPending() { pending.removeAll() }
    }

    static func report(_ kind: Kind, details: String, downloadCause: String? = nil) {
        guard enabled, AppSupport.isReal else { return }
        delivery.async {
            guard enabled else { return }
            let defaults = UserDefaults.standard
            var outbox = Outbox(from: defaults)
            outbox.enqueue(kind, downloadCause: downloadCause, at: Date().timeIntervalSince1970,
                           message: "⚠️ Автоотчёт: \(kind.rawValue)\n\(environmentLine())\n\n\(String(details.prefix(2800)))")
            outbox.save(to: defaults)
            deliverNext()
        }
    }

    static func resumeDelivery() {
        guard AppSupport.isReal else { return }
        delivery.async { deliverNext() }
    }

    private static func deliverNext() {
        let defaults = UserDefaults.standard
        var outbox = Outbox(from: defaults)
        guard enabled else {
            outbox.discardPending()
            outbox.save(to: defaults)
            return
        }
        guard !sending, !retryScheduled,
              let (key, text) = outbox.pending.first else { return }
        sending = true
        sendMessage(text) { ok in
            delivery.async {
                sending = false
                if ok {
                    var current = Outbox(from: defaults)
                    current.confirm(key, at: Date().timeIntervalSince1970)
                    current.save(to: defaults)
                    deliverNext()
                } else {
                    retryScheduled = true
                    delivery.asyncAfter(deadline: .now() + 60) { retryScheduled = false; deliverNext() }
                }
            }
        }
    }

    static func sendMessage(_ text: String, completion: @escaping (Bool) -> Void) {
        guard !Secrets.telegramBotToken.isEmpty, let url = URL(string: "https://api.telegram.org/bot\(Secrets.telegramBotToken)/sendMessage") else {
            completion(false)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["chat_id": Secrets.telegramChatID, "text": text])
        URLSession.shared.dataTask(with: request) { data, response, error in
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            completion(error == nil && (response as? HTTPURLResponse)?.statusCode == 200 && body?["ok"] as? Bool == true)
        }.resume()
    }

    private static var installID: String {
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: idKey) { return id }
        let id = String(UUID().uuidString.prefix(6)).lowercased()
        defaults.set(id, forKey: idKey)
        return id
    }

    /// App + system versions on one line (runs yt-dlp --version, so call it
    /// off the main thread).
    private static func environmentLine() -> String {
        let app = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var ytDlp = "нет"
        if let bin = ToolLocator.bundledBinDirectory,
           let v = DownloadManager.captureOutput(bin + "/yt-dlp", ["--version"])?
               .trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            ytDlp = v
        }
        // «Работает» only when it was really started and answered; the file lying there proves nothing.
        let deno: String
        if let works = denoWorks { deno = works ? "работает" : "НЕ запускается" }
        else if ToolLocator.bundledBinDirectory.map({ FileManager.default.isExecutableFile(atPath: $0 + "/deno") }) == true { deno = "файл есть, запуск не проверен" }
        else { deno = "нет" }
        return "Scorpena \(app) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(arch)\n"
            + "yt-dlp \(ytDlp) · deno \(deno) · установка #\(installID)"
    }

    // MARK: Crashes

    /// Looks for a macOS crash report written since the last launch and
    /// sends a short summary of it (exception, fatal-error message, top frames).
    static func reportPreviousCrashIfAny() {
        let defaults = UserDefaults.standard
        let last = defaults.double(forKey: crashCheckKey)
        defaults.set(Date().timeIntervalSince1970, forKey: crashCheckKey)
        guard last > 0, enabled else { return }

        DispatchQueue.global(qos: .utility).async {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let candidates = files.compactMap { url -> (URL, Date)? in
                let name = url.lastPathComponent
                guard name.hasPrefix("VideoDownloader"), name.hasSuffix(".ips") || name.hasSuffix(".crash"),
                      let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      date.timeIntervalSince1970 > last
                else { return nil }
                return (url, date)
            }
            guard let newest = candidates.max(by: { $0.1 < $1.1 })?.0 else { return }
            report(.crash, details: crashSummary(at: newest) ?? "(отчёт о падении есть, но разобрать его не удалось)")
        }
    }

    /// Pulls the useful, non-personal parts out of a macOS `.ips` crash report.
    static func crashSummary(at url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let newline = text.firstIndex(of: "\n"),
              let object = try? JSONSerialization.jsonObject(
                with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any]
        else { return nil }

        var lines: [String] = []
        if let exception = object["exception"] as? [String: Any] {
            let type = exception["type"] as? String ?? "?"
            let signal = exception["signal"] as? String ?? ""
            lines.append("Исключение: \(type) \(signal)".trimmingCharacters(in: .whitespaces))
        }
        if let termination = object["termination"] as? [String: Any] {
            let indicator = termination["indicator"] as? String ?? ""
            let namespace = termination["namespace"] as? String ?? ""
            lines.append("Завершение: \(namespace) \(indicator)".trimmingCharacters(in: .whitespaces))
        }
        if let asi = object["asi"] as? [String: Any] {
            let messages = asi.values.compactMap { $0 as? [String] }.flatMap { $0 }
            if let message = messages.first { lines.append("Сообщение: \(String(message.prefix(300)))") }
        }
        if let faulting = object["faultingThread"] as? Int,
           let threads = object["threads"] as? [[String: Any]], faulting < threads.count,
           let frames = threads[faulting]["frames"] as? [[String: Any]] {
            let images = (object["usedImages"] as? [[String: Any]]) ?? []
            lines.append("")
            lines.append("Стек (поток, где упало):")
            for frame in frames.prefix(10) {
                let symbol = frame["symbol"] as? String
                let imageName = (frame["imageIndex"] as? Int).flatMap { $0 < images.count ? images[$0]["name"] as? String : nil } ?? "?"
                let offset = frame["imageOffset"] as? Int ?? 0
                lines.append("  \(imageName) · \(symbol ?? "+\(offset)")")
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: Bundled tools

    /// Runs each bundled tool once. If macOS blocks one or it's missing, the
    /// app can't download anything — exactly the thing worth knowing about.
    static func checkBundledTools() {
        guard enabled, let bin = ToolLocator.bundledBinDirectory else { return }
        DispatchQueue.global(qos: .utility).async {
            var problems: [String] = []
            for (name, argument) in [("yt-dlp", "--version"), ("ffmpeg", "-version"), ("deno", "--version")] {
                let path = bin + "/" + name
                guard FileManager.default.isExecutableFile(atPath: path) else {
                    problems.append("\(name): файла нет или нет права на запуск")
                    continue
                }
                let result = runBriefly(path, [argument], timeout: 30)
                if name == "deno" { denoWorks = (result != nil && !(result!.killedBySignal) && result!.status == 0) }
                switch result {
                case .none:                  problems.append("\(name): не удалось запустить")
                case .some(let r) where r.killedBySignal: problems.append("\(name): убит системой (сигнал \(r.status))")
                case .some(let r) where r.status != 0:    problems.append("\(name): код выхода \(r.status)")
                default: break
                }
            }
            if !problems.isEmpty { report(.toolBroken, details: problems.joined(separator: "\n")) }
        }
    }

    /// Set by `checkBundledTools` once deno has really been run.
    private(set) static var denoWorks: Bool?

    private struct RunResult { let status: Int32; let killedBySignal: Bool }

    private static func runBriefly(_ path: String, _ arguments: [String], timeout: TimeInterval) -> RunResult? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = [ToolLocator.bundledBinDirectory, "/usr/bin", "/bin"].compactMap { $0 }.joined(separator: ":")
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()
        return RunResult(status: process.terminationStatus, killedBySignal: process.terminationReason == .uncaughtSignal)
    }

    static func noteDownloadFailure(category: String, source: String, log: String, section: ClipSection? = nil, recovery: String? = nil) {
        let failure = downloadFailureReport(category: category, source: source, log: log, section: section, recovery: recovery)
        report(.repeatedFailures, details: failure.details, downloadCause: failure.cause)
    }

    static func downloadFailureReport(category: String, source: String, log: String, section: ClipSection? = nil, recovery: String? = nil) -> (details: String, cause: String) {
        let url = DownloadManager.normalizedURLString(source)
        let page = DownloadManager.isYouTubeLink(url) ? DownloadLink.key(url) : url
        let site = URLComponents(string: url)?.host ?? "?"
        var reason = lastErrorLine(in: log)
        if reason.isEmpty || reason.lowercased().hasPrefix("ffmpeg exited with code"),
           let cause = ffmpegCause(in: log) {
            reason = reason.isEmpty ? cause : "\(cause)\n\(reason)"
        }
        var lines = ["\(site) — \(category)"]
        var videoKey = page
        if var parts = URLComponents(string: page), let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
           let host = parts.host, !host.isEmpty {
            parts.user = nil
            parts.password = nil
            parts.host = host.lowercased()
            let items = parts.queryItems ?? []
            let ignored: Set<String> = ["fbclid", "gclid", "si", "t", "start", "token", "access_token", "signature", "expires"]
            let stableItems = items.filter {
                let name = $0.name.lowercased()
                return !name.hasPrefix("utm_") && !ignored.contains(name)
            }
            parts.queryItems = stableItems.isEmpty ? nil : stableItems
            if parts.fragment?.hasPrefix("t=") == true { parts.fragment = nil }
            videoKey = parts.string ?? page
            parts.fragment = nil
            // Keep query-based video and playlist IDs, drop tracking and access tokens.
            let idFields: Set<String> = ["v", "id", "list", "video", "video_id", "videoid", "clip", "clip_id", "z", "st.mvid"]
            let identifiers = items.filter { idFields.contains($0.name.lowercased()) }
            parts.queryItems = identifiers.isEmpty ? nil : identifiers
            if let link = parts.string { lines.append(link) }
        }
        if let section {
            lines.append("Фрагмент \(ClipSection.mark(section.start))–\(ClipSection.mark(section.end))")
        }
        if let recovery { lines.append(recovery) }
        if !reason.isEmpty { lines.append(reason) }
        // Page IDs can be case-sensitive. YouTube aliases have already been canonicalized.
        // For unclassified errors the sanitized technical reason distinguishes different failures.
        let generic = ["неизвестная ошибка", "FFmpeg", "ошибка плейлиста", "ошибка предпросмотра", "требуется вход / проверка на бота"].contains(category)
        let identity = [videoKey, category, generic ? reason : ""].joined(separator: "\n")
        let digest = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
        return (lines.joined(separator: "\n"), digest)
    }

    // FFmpeg can put a signed URL, file path or a request header on the same line as the
    // failure. Extract just the diagnostic, never the surrounding input or output name.
    private static func ffmpegCause(in log: String) -> String? {
        let causes = [
            #"No space left on device|Permission denied|Read-only file system|Disk quota exceeded|File too large|Cannot allocate memory"#,
            #"HTTP (?:error |status code )?[45]\d\d(?:[: ]+(?:Forbidden|Not Found|Unauthorized|Too Many Requests|Service Unavailable|Bad Gateway|Gateway Timeout))?|Server returned [45]\d\d|Connection (?:reset by peer|refused|timed out)|Operation timed out|Failed to resolve hostname|Network is unreachable|End of file|Stream ends prematurely"#,
            #"Invalid data found when processing input|Invalid argument|Input/output error|No such file or directory|Broken pipe|moov atom not found|Output file is empty|Nothing was written into output file|Output file does not contain any stream|Encoder not found|Decoder not found|Protocol not found|Could not find codec parameters|Non-monotonous DTS"#,
            #"Error (?:opening (?:input|output|encoder)|while decoding|initializing output stream|writing (?:header|trailer)|during demuxing|submitting a packet|muxing a packet|reinitializing filters)|Could not write header|Failed to (?:open segment|inject frame|configure output pad)"#
        ]
        for pattern in causes {
            if let range = log.range(of: pattern, options: [.regularExpression, .caseInsensitive, .backwards]) {
                return String(log[range])
            }
        }
        return nil
    }

    /// yt-dlp's last "ERROR:" line with the site/video-id prefix and any link removed.
    private static func lastErrorLine(in log: String) -> String {
        guard let line = log.split(separator: "\n").last(where: { $0.contains("ERROR:") }) else { return "" }
        var text = String(line)
        if let range = text.range(of: "ERROR:") { text = String(text[range.upperBound...]) }
        text = text.replacingOccurrences(of: #"https?://\S+"#, with: "<ссылка>", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^\s*\[[^\]]+\]\s*[^:\s]+:\s*"#, with: "", options: .regularExpression)
        return String(text.trimmingCharacters(in: .whitespaces).prefix(220))
    }
}
