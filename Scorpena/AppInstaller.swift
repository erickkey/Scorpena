import AppKit

/// Replaces the running app with a newer build from GitHub without the user
/// touching a browser or a DMG. Because *this process* downloads the file it
/// carries no "downloaded from the internet" quarantine flag, so macOS doesn't
/// put the usual Gatekeeper block in front of the new version.
///
/// Flow: download the release DMG → mount it read-only → copy the app next to
/// the installed one → verify it (same bundle id, newer version, valid
/// signature, all bundled tools present) → quit; a headless helper swaps the
/// folders, relaunches, and puts the old version back if the new one doesn't
/// stay running.
enum AppInstaller {
    /// Only fixed stage names and numeric codes go to diagnostics. Never forward a
    /// system error's description (it may contain a private path or a signed URL).
    struct Failure: Error {
        let diagnostic: String
        let retryDownload: Bool
        let underlying: Error?

        init(_ diagnostic: String, retryDownload: Bool = false, underlying: Error? = nil) {
            self.diagnostic = diagnostic
            self.retryDownload = retryDownload
            self.underlying = underlying
        }
    }

    static func diagnostic(for error: Error) -> String {
        if let failure = error as? Failure {
            return failure.diagnostic + (failure.underlying.map { " · " + diagnostic(for: $0) } ?? "")
        }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }

    /// Only the download and validation may be repeated. Never repeat the swap.
    static func withDownloadRecovery<T>(_ attempt: () async throws -> T) async throws -> T {
        do {
            return try await attempt()
        } catch let first as Failure where first.retryDownload {
            try Task.checkCancellation()
            do { return try await attempt() }
            catch { throw Failure("1. " + diagnostic(for: first) + "\n2. Повторная загрузка", underlying: error) }
        }
    }

    static let downloadURL = URL(string:
        "https://github.com/erickkey/Scorpena/releases/latest/download/Scorpena.dmg")!

    static var currentAppURL: URL { Bundle.main.bundleURL }

    private static let supportDir = AppSupport.folder
    // Reserved for the app installer, including its mount point and relaunch script.
    private static var updateDir: URL { supportDir.appendingPathComponent("Update", isDirectory: true) }
    private static var stagingURL: URL {
        currentAppURL.deletingLastPathComponent().appendingPathComponent(".Scorpena-update.app")
    }

    /// nil when the app can replace itself; otherwise why it can't (the caller
    /// then just opens the download page like before).
    static func cannotReplaceSelfReason() -> String? {
        let path = currentAppURL.path
        if path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") {
            return "running from a mounted or translocated location"
        }
        if !FileManager.default.isWritableFile(atPath: currentAppURL.deletingLastPathComponent().path) {
            return "the folder the app lives in isn't writable"
        }
        return nil
    }

    /// Never touch the active helper's files. Rollback copies are handled
    /// separately after startup probation, even if a reboot lost the defaults.
    static func cleanupLeftovers() {
        guard let lock = installerLock() else { return }
        defer { try? lock.close() }
        let fm = FileManager.default
        try? fm.removeItem(at: updateDir)
        try? fm.removeItem(at: stagingURL)
        // left by 2.x updates
        try? fm.removeItem(at: currentAppURL.deletingLastPathComponent().appendingPathComponent(".VideoDownloader-update.app"))
    }

    static var failureTitle: String { tr("Не удалось установить обновление.") }

    static func friendlyMessage(for error: Error) -> String {
        if let cause = (error as? Failure)?.underlying { return friendlyMessage(for: cause) }
        if (error as? URLError)?.code == .notConnectedToInternet {
            return tr("Нет подключения к интернету.")
        }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            return tr("Не хватает места на диске. Освободи около 1 ГБ и попробуй снова.")
        }
        return failureTitle
    }

    /// The update needs roughly the download plus an unpacked copy.
    static func ensureDiskSpace() throws {
        let needed: Int64 = 900_000_000
        for url in [supportDir, currentAppURL.deletingLastPathComponent()] {
            let probe = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
            if let free = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage, free < needed {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
    }

    // MARK: Download

    static func prepareDownloadDestination() throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: updateDir, withIntermediateDirectories: true)
        let destination = updateDir.appendingPathComponent("Scorpena.dmg")
        try? fm.removeItem(at: destination)
        return destination
    }

    static func saveDownload(from temporaryFile: URL, to destination: URL) throws {
        // URLSession owns the temporary file until this callback returns. Restore a
        // missing parent here so the completed download can be kept without a retry.
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try fm.moveItem(at: temporaryFile, to: destination) }
        catch {
            let code = (error as? CocoaError)?.code
            throw Failure("Сохранение загруженного DMG", retryDownload: code == .fileNoSuchFile || code == .fileReadNoSuchFile,
                          underlying: error)
        }
    }

    static func download(from url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let destination = try prepareDownloadDestination()
        // Check after removing a rejected image so its space counts on a retry.
        try ensureDiskSpace()
        let delegate = DownloadDelegate(destination: destination, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    // MARK: Unpack + verify (blocking — call off the main thread)

    static func prepare(dmg: URL, currentVersion: String) throws -> (file: URL, name: String) {
        let fm = FileManager.default
        let mount = updateDir.appendingPathComponent("mnt-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        defer { _ = rmdir(mount.path) }
        guard fm.fileExists(atPath: dmg.path) else { throw Failure("Файл DMG отсутствует", retryDownload: true) }
        let verification = run("/usr/bin/hdiutil", ["verify", dmg.path])
        guard verification == 0 else {
            throw Failure("hdiutil verify · код \(verification)", retryDownload: verification > 0)
        }
        let attach = run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-noverify", "-noautoopen",
                                            "-readonly", "-mountpoint", mount.path])
        guard attach == 0 else {
            throw Failure("hdiutil attach · код \(attach)", retryDownload: !fm.fileExists(atPath: dmg.path))
        }
        defer {
            _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-force"])
        }

        let candidates = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles]).filter {
            $0.pathExtension == "app" && (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
                && Bundle(url: $0)?.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        guard candidates.count == 1, let source = candidates.first else {
            throw Failure("Подходящих приложений в DMG: \(candidates.count), ожидалось одно")
        }
        try? fm.removeItem(at: stagingURL)
        let copy = run("/usr/bin/ditto", [source.path, stagingURL.path])
        guard copy == 0 else {
            try? fm.removeItem(at: stagingURL)
            throw Failure("Копирование приложения · ditto \(copy)")
        }
        do {
            try verify(stagingURL, newerThan: currentVersion)
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw error
        }
        return (stagingURL, source.lastPathComponent)
    }

    private static func verify(_ app: URL, newerThan current: String) throws {
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let id = info?["CFBundleIdentifier"] as? String, id == Bundle.main.bundleIdentifier
        else { throw Failure("Неверный идентификатор приложения") }
        guard let version = info?["CFBundleShortVersionString"] as? String,
              UpdateChecker.isNewer(version, than: current)
        else { throw Failure("В DMG нет более новой версии") }

        let fm = FileManager.default
        for relative in ["Contents/MacOS/VideoDownloader", "Contents/Resources/bin/yt-dlp",
                         "Contents/Resources/bin/ffmpeg", "Contents/Resources/bin/deno"] {
            guard fm.isExecutableFile(atPath: app.appendingPathComponent(relative).path) else {
                throw Failure("Отсутствует исполняемый файл: " + relative)
            }
        }
        let signature = run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        guard signature == 0 else { throw Failure("Проверка подписи · codesign \(signature)") }
    }

    // MARK: Swap + relaunch

    /// Backups are tied to the exact two directories verified for this attempt.
    /// A similarly named file or a link is never proof that we own a backup.
    struct Identity: Codable, Equatable {
        let volume: String
        let inode: ino_t
        let birth: Int64

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
                ?? "device-\(info.st_dev)"
            inode = info.st_ino
            birth = Int64(info.st_birthtimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_birthtimespec.tv_nsec)
        }
    }

    struct Swap: Codable {
        let attempt: UUID
        let original: String
        let final: String
        let installed: Identity
        let replacement: Identity
        var receipt: URL { supportDir.appendingPathComponent("install-" + attempt.uuidString + ".json") }
        var marker: URL { supportDir.appendingPathComponent("app-update.log." + attempt.uuidString) }
        func backup(in folder: URL) -> URL {
            folder.appendingPathComponent(".Scorpena-" + attempt.uuidString + ".previous")
        }

        init(app: URL, staged: URL, name: String) throws {
            guard let before = Identity(app), let after = Identity(staged),
                  before.volume == after.volume, before != after,
                  name.hasSuffix(".app"), !name.contains("/"), !name.hasPrefix(".") else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            attempt = UUID()
            original = app.lastPathComponent
            final = name
            installed = before
            replacement = after
        }

        /// Exchange both versions atomically so even a power cut leaves a
        /// launchable app. Name changes, if any, are a separate exclusive rename.
        func exchange(in folder: URL, reverting: Bool = false) throws {
            let from = folder.appendingPathComponent(reverting ? final : original)
            let to = folder.appendingPathComponent(reverting ? original : final)
            let backup = backup(in: folder)
            guard Identity(from) == (reverting ? replacement : installed),
                  Identity(backup) == (reverting ? installed : replacement) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if original != final {
                guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw CocoaError(.fileWriteFileExists)
                }
            }
            if renamex_np(to.path, backup.path, UInt32(RENAME_SWAP)) != 0 {
                if original != final { _ = renamex_np(to.path, from.path, UInt32(RENAME_EXCL)) }
                throw CocoaError(.fileWriteUnknown)
            }
        }

        /// Recheck both identities immediately before cleanup, including on
        /// recovery after a reboot. Only the installed pair can match.
        func finish(app: URL) {
            let backup = backup(in: app.deletingLastPathComponent())
            guard let live = Identity(app), live == installed || live == replacement else { return }
            if Identity(backup) == (live == installed ? replacement : installed) {
                try? FileManager.default.removeItem(at: backup)
            }
            try? FileManager.default.removeItem(at: marker)
            var info = stat()
            if lstat(backup.path, &info) != 0, errno == ENOENT {
                try? FileManager.default.removeItem(at: receipt)
            }
        }
    }

    // One lock per installation, inherited by the detached helper on stdin.
    // The kernel releases it even when the Mac shuts down during installation.
    private static let lockURL = supportDir.appendingPathComponent(".installer-lock")
    static func installerLock() -> FileHandle? {
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
        return lock
    }

    private static func readReceipt(_ url: URL) -> Swap? {
        var info = stat()
        guard url.lastPathComponent.hasPrefix("install-"), url.pathExtension == "json",
              lstat(url.path, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_size < 4096,
              let data = try? Data(contentsOf: url), let swap = try? JSONDecoder().decode(Swap.self, from: data),
              swap.receipt.lastPathComponent == url.lastPathComponent else { return nil }
        return swap
    }

    static func recoverInterruptedInstall(of app: URL) {
        guard let lock = installerLock() else { return }
        defer { try? lock.close() }
        for item in (try? FileManager.default.contentsOfDirectory(at: supportDir, includingPropertiesForKeys: nil)) ?? [] {
            readReceipt(item)?.finish(app: app)
        }
        recoverLegacyBackup(of: app)
    }

    static func isPendingReplacement(of app: URL) -> Bool {
        Identity(URL(fileURLWithPath: app.path + ".previous")) != nil
    }

    /// The 3.3 installer did not leave a receipt. Only consider its exact logged
    /// target and a verified older copy of this same application after probation.
    private static func recoverLegacyBackup(of app: URL) {
        let old = URL(fileURLWithPath: app.path + ".previous")
        let log = supportDir.appendingPathComponent("app-update.log")
        var info = stat()
        guard let before = Identity(old), let after = Identity(app), before.volume == after.volume,
              lstat(log.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              let last = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").last,
              last.hasSuffix(" installed as \(app.path), launching"),
              let date = ISO8601DateFormatter().date(from: String(last.prefix(20))),
              date.timeIntervalSinceNow <= -20,
              let plist = NSDictionary(contentsOf: old.appendingPathComponent("Contents/Info.plist")),
              let id = plist["CFBundleIdentifier"] as? String, id == Bundle.main.bundleIdentifier,
              let version = plist["CFBundleShortVersionString"] as? String,
              run("/usr/bin/codesign", ["--verify", "--deep", "--strict", old.path]) == 0,
              (try? verify(app, newerThan: version)) != nil,
              Identity(old) == before, Identity(app) == after else { return }
        try? FileManager.default.removeItem(at: old)
    }

    /// The 3.3 helper checks the process after ten seconds. A leftover directory
    /// is not a failure signal: cleanup can be deferred indefinitely if the old
    /// signature or install log cannot be verified.
    static func waitForReplacement(of app: URL) async -> Bool {
        let clock = SuspendingClock()
        guard let launched = Identity(app) else { return false }
        if launchProof == nil {
            // A renamed app may never have had a .previous at its new path.
            // In either case confirm the running directory after probation.
            let sawBackup = isPendingReplacement(of: app)
            let until = clock.now.advanced(by: .seconds(12))
            while !Task.isCancelled && clock.now < until {
                if sawBackup && !isPendingReplacement(of: app) { break }
                try? await Task.sleep(for: .milliseconds(200), clock: clock)
            }
            return !Task.isCancelled && launched == Identity(app)
        }
        let deadline = clock.now.advanced(by: .seconds(20))
        try? await Task.sleep(for: .seconds(10), clock: clock)
        while !Task.isCancelled {
            if let lock = installerLock() {
                defer { try? lock.close() }
                return launched == Identity(app)
            }
            guard clock.now < deadline else { break }
            try? await Task.sleep(for: .milliseconds(200), clock: clock)
        }
        return false
    }

    static func launchInstaller(staged: (file: URL, name: String)) throws {
        let app = currentAppURL
        let folder = app.deletingLastPathComponent()
        guard let executable = Bundle.main.executableURL, let lock = installerLock() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        defer { try? lock.close() }
        let swap = try Swap(app: app, staged: staged.file, name: staged.name)
        let final = folder.appendingPathComponent(swap.final)
        if swap.original != swap.final, FileManager.default.fileExists(atPath: final.path) {
            throw CocoaError(.fileWriteFileExists)
        }

        try JSONEncoder().encode(swap).write(to: swap.receipt, options: .withoutOverwriting)
        do {
            try Data().write(to: swap.marker, options: .withoutOverwriting)
            guard renamex_np(staged.file.path, swap.backup(in: folder).path, UInt32(RENAME_EXCL)) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            let process = Process()
            process.executableURL = executable
            process.arguments = ["--scorpena-update-helper", swap.attempt.uuidString, String(getpid())]
            process.standardInput = lock
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        } catch {
            swap.finish(app: app)
            throw error
        }
    }

    // A lock held only by the new app proves it is still running. macOS
    // releases it on a crash, even if both versions use the same bundle ID.
    // Both the empty installer lock and the launch marker (empty or "quit")
    // are private, regular files. Never create either one just to inspect it.
    private static func openControlFile(_ url: URL) -> FileHandle? {
        let fd = open(url.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size <= 4 else { return nil }
        return handle
    }

    // Keep this descriptor for the whole run, including if the helper itself
    // hangs. Never let a progress-window timeout look like an app crash.
    static let launchProof = launchMarker()

    static func launchMarker(arguments: [String] = CommandLine.arguments, app: URL = currentAppURL) -> FileHandle? {
        // A Dock launch can win SingleInstance before the helper's open -n.
        // Only the owner runs this code. It may claim an active update when
        // both directories still match that exact, already exchanged pair.
        guard let lock = openControlFile(lockURL) else { return nil }
        defer { try? lock.close() }
        guard flock(lock.fileDescriptor, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK else { return nil }
        let receipts: [URL]
        if let index = arguments.firstIndex(of: "--scorpena-install") {
            guard arguments.indices.contains(index + 1),
                  let attempt = UUID(uuidString: arguments[index + 1]) else { return nil }
            receipts = [supportDir.appendingPathComponent("install-" + attempt.uuidString + ".json")]
        } else {
            receipts = (try? FileManager.default.contentsOfDirectory(at: supportDir, includingPropertiesForKeys: nil)) ?? []
        }
        let folder = app.deletingLastPathComponent()
        guard let live = Identity(app),
              let swap = receipts.lazy.compactMap(readReceipt).first(where: {
                  $0.final == app.lastPathComponent && $0.replacement == live && Identity($0.backup(in: folder)) == $0.installed
              }),
              let handle = openControlFile(swap.marker),
              flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { return nil }
        return handle
    }

    static func recordNormalExit(_ proof: FileHandle? = launchProof) {
        // Use the descriptor held by this launch, including a manual launch
        // with no installer arguments. A crash never writes this confirmation.
        try? proof?.write(contentsOf: Data("quit".utf8))
    }

    /// No path arguments or UI. Accept only the current app, its staged,
    /// verified replacement and the parent's inherited, already held lock.
    static func runInstallerIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--scorpena-update-helper" else { return false }
        let app = currentAppURL
        let folder = app.deletingLastPathComponent()
        var inherited = stat(), expected = stat()
        guard args.count == 4, let attempt = UUID(uuidString: args[2]), let pid = pid_t(args[3]), pid > 1,
              fstat(STDIN_FILENO, &inherited) == 0, lstat(lockURL.path, &expected) == 0,
              inherited.st_dev == expected.st_dev, inherited.st_ino == expected.st_ino,
              inherited.st_mode & S_IFMT == S_IFREG, inherited.st_uid == geteuid(), inherited.st_nlink == 1,
              installerLock() == nil, flock(STDIN_FILENO, LOCK_EX | LOCK_NB) == 0,
              let swap = readReceipt(supportDir.appendingPathComponent("install-" + attempt.uuidString + ".json")),
              swap.original == app.lastPathComponent, !swap.final.contains("/"), swap.final.hasSuffix(".app"),
              !swap.final.hasPrefix("."), Identity(app) == swap.installed,
              let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return true }

        for _ in 0..<100 {
            if kill(pid, 0) != 0 { break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        guard kill(pid, 0) != 0 else { swap.finish(app: app); return true }
        let final = folder.appendingPathComponent(swap.final)
        do {
            try verify(swap.backup(in: folder), newerThan: current)
            try swap.exchange(in: folder)
        } catch {
            swap.finish(app: app)
            _ = run("/usr/bin/open", ["-n", app.path])
            return true
        }
        _ = run("/usr/bin/xattr", ["-cr", final.path])
        _ = run("/usr/bin/open", ["-n", final.path, "--args", "--scorpena-install", attempt.uuidString])
        Thread.sleep(forTimeInterval: 10)
        settle(swap, in: folder) { _ = run("/usr/bin/open", ["-n", $0.path]) }
        return true
    }

    static func settle(_ swap: Swap, in folder: URL, reopen: (URL) -> Void) {
        let app = folder.appendingPathComponent(swap.original)
        let final = folder.appendingPathComponent(swap.final)
        let success = openControlFile(swap.marker).map { marker in
            defer { try? marker.close() }
            if flock(marker.fileDescriptor, LOCK_EX | LOCK_NB) != 0 { return errno == EWOULDBLOCK }
            return (try? marker.read(upToCount: 4)) == Data("quit".utf8)
        } ?? false
        if success {
            swap.finish(app: final)
        } else if (try? swap.exchange(in: folder, reverting: true)) != nil {
            swap.finish(app: app)
            reopen(app)
        }
    }

    // MARK: Helpers

    private static func run(_ path: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let destination: URL
    let progress: @Sendable (Double) -> Void
    var continuation: CheckedContinuation<URL, Error>?
    private var finished = false

    init(destination: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        continuation?.resume(with: result)
        continuation = nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            progress(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else {
            guard let code = (downloadTask.response as? HTTPURLResponse)?.statusCode else { finish(.failure(URLError(.badServerResponse))); return }
            finish(.failure(AppInstaller.Failure("Загрузка DMG · HTTP \(code)")))
            return
        }
        do {
            try AppInstaller.saveDownload(from: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}
