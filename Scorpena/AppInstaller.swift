import AppKit

/// Replaces the running app with a newer build from GitHub without the user
/// touching a browser or a DMG. Because *this process* downloads the file it
/// carries no "downloaded from the internet" quarantine flag, so macOS doesn't
/// put the usual Gatekeeper block in front of the new version.
///
/// Flow: download the release DMG → mount it read-only → copy the app next to
/// the installed one → verify it (same bundle id, newer version, valid
/// signature, all bundled tools present) → quit; a tiny shell helper swaps the
/// folders, relaunches, and puts the old version back if the new one doesn't
/// stay running.
enum AppInstaller {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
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

    /// Removes anything a previous update attempt left behind.
    static func cleanupLeftovers() {
        let fm = FileManager.default
        try? fm.removeItem(at: updateDir)
        try? fm.removeItem(at: stagingURL)
        // left by 2.x updates
        try? fm.removeItem(at: currentAppURL.deletingLastPathComponent().appendingPathComponent(".VideoDownloader-update.app"))
    }

    private static var unpackMessage: String {
        tr("Скачанный файл не открылся: возможно, загрузка прервалась. Попробуй ещё раз.")
    }

    /// Human reason for any error the update can run into.
    static func friendlyMessage(for error: Error) -> String {
        if let failure = error as? Failure { return failure.message }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
                return tr("Нет связи с интернетом или GitHub недоступен. Проверь подключение и попробуй ещё раз.")
            default: break
            }
        }
        switch (error as? CocoaError)?.code {
        case .fileWriteOutOfSpace:
            return tr("Не хватает места на диске. Освободи около 1 ГБ и попробуй снова.")
        case .fileNoSuchFile, .fileReadNoSuchFile:
            return tr("Не получилось скачать файл. Попробуй ещё раз.")
        case .fileWriteNoPermission, .fileWriteVolumeReadOnly, .fileWriteFileExists:
            return tr("Не получилось скопировать обновление. Проверь свободное место и доступ к папке программы.")
        default:
            // The panel already offers a manual download. Do not expose local
            // paths or a CFNetwork temporary filename in a system error.
            return ""
        }
    }

    /// The update needs roughly the download plus an unpacked copy.
    static func ensureDiskSpace() throws {
        let needed: Int64 = 900_000_000
        for url in [supportDir, currentAppURL.deletingLastPathComponent()] {
            let probe = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
            if let free = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage, free < needed {
                throw Failure(message: tr("Не хватает места на диске. Освободи около 1 ГБ и попробуй снова."))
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
        try fm.moveItem(at: temporaryFile, to: destination)
    }

    static func download(from url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let destination = try prepareDownloadDestination()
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
        let mount = updateDir.appendingPathComponent("mnt", isDirectory: true)
        try? fm.removeItem(at: mount)
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)

        guard run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-noverify", "-noautoopen",
                                       "-readonly", "-mountpoint", mount.path]) == 0
        else { throw Failure(message: unpackMessage) }
        defer {
            _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-force"])
            try? fm.removeItem(at: mount)
        }

        let candidates = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles]).filter {
            $0.pathExtension == "app" && (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
                && Bundle(url: $0)?.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        guard candidates.count == 1, let source = candidates.first else {
            throw Failure(message: unpackMessage)
        }
        try? fm.removeItem(at: stagingURL)
        guard run("/usr/bin/ditto", [source.path, stagingURL.path]) == 0 else {
            try? fm.removeItem(at: stagingURL)
            throw Failure(message: tr("Не получилось скопировать обновление. Проверь свободное место и доступ к папке программы."))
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
        let bad = Failure(message: tr("Скачанный файл повреждён или не подходит к этому приложению."))
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let id = info?["CFBundleIdentifier"] as? String, id == Bundle.main.bundleIdentifier,
              let version = info?["CFBundleShortVersionString"] as? String,
              UpdateChecker.isNewer(version, than: current)
        else { throw bad }

        let fm = FileManager.default
        for relative in ["Contents/MacOS/VideoDownloader", "Contents/Resources/bin/yt-dlp",
                         "Contents/Resources/bin/ffmpeg", "Contents/Resources/bin/deno"] {
            guard fm.isExecutableFile(atPath: app.appendingPathComponent(relative).path) else { throw bad }
        }
        guard run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0 else { throw bad }
    }

    // MARK: Swap + relaunch

    /// Starts the helper that waits for this process to exit, swaps the app in
    /// place, relaunches it, and restores the old copy if the new one doesn't
    /// stay running. The caller must quit the app right after this returns.
    static func launchInstaller(staged: (file: URL, name: String)) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: updateDir, withIntermediateDirectories: true)
        let script = updateDir.appendingPathComponent("install.sh")
        try installScript.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let final = currentAppURL.deletingLastPathComponent().appendingPathComponent(staged.name)
        let installedID = try currentAppURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        let targetID = try? final.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        guard !fm.fileExists(atPath: final.path) || (installedID != nil && installedID == targetID) else {
            throw CocoaError(.fileWriteFileExists)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, currentAppURL.path, staged.file.path, String(getpid()),
                             supportDir.appendingPathComponent("app-update.log").path, final.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private static let installScript = """
    #!/bin/sh
    APP="$1"; NEW="$2"; PID="$3"; LOG="$4"; FINAL="${5:-$1}"
    log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$LOG"; }

    i=0
    while kill -0 "$PID" 2>/dev/null; do
        i=$((i+1))
        if [ "$i" -gt 100 ]; then log "app did not quit, giving up"; rm -rf "$NEW"; exit 1; fi
        sleep 0.3
    done

    OLD="${APP}.previous"
    if [ -e "$OLD" ] || [ -L "$OLD" ]; then log "previous copy exists, keeping it"; open "$APP"; exit 1; fi
    if { [ -e "$FINAL" ] || [ -L "$FINAL" ]; } && [ ! "$FINAL" -ef "$APP" ]; then
        log "target name is occupied"; open "$APP"; exit 1
    fi
    if ! mv "$APP" "$OLD"; then
        log "could not move the old app aside"; rm -rf "$NEW"; open "$APP"; exit 1
    fi
    if ! mv "$NEW" "$FINAL"; then
        log "could not move the new app into place, restoring"; mv "$OLD" "$APP"; open "$APP"; exit 1
    fi
    xattr -cr "$FINAL" 2>/dev/null
    log "installed as $FINAL, launching"
    open "$FINAL"

    sleep 10
    if ps -axo comm= | awk -v prefix="$FINAL/Contents/MacOS/" 'index($0, prefix) == 1 { found=1 } END { exit !found }'; then
        rm -rf "$OLD"
        log "new version is running, old copy removed"
    else
        log "new version did not stay running, restoring the previous one"
        rm -rf "$FINAL"
        mv "$OLD" "$APP"
        open "$APP"
    fi
    """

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
            finish(.failure(AppInstaller.Failure(
                message: trf("GitHub не отдал файл обновления (код %d). Попробуй позже или скачай вручную.", code))))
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
