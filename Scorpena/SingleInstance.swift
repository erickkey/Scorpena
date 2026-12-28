import AppKit
import Darwin

/// One owner per queue and history. The kernel drops the lock even after a crash.
/// Never unlink the file: another launch may already have the same inode open.
final class SingleInstance {
    private let events: DispatchSourceFileSystemObject

    static func acquire(in folder: URL, background: Bool,
                        onReopen: @escaping @MainActor () -> Void) throws -> SingleInstance? {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent(".scorpena-instance").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var owned = false
        defer { if !owned { close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }

        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if !background {
                // A single byte is a pending request, even before the owner has a run loop.
                var flag: UInt8 = 1
                while pwrite(fd, &flag, 1, 0) != 1 {
                    if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                }
            }
            return nil
        }
        owned = true
        return SingleInstance(fd: fd, onReopen: onReopen)
    }

    private init(fd: Int32, onReopen: @escaping @MainActor () -> Void) {
        events = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend], queue: .main)
        let consume = {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_size > 0, ftruncate(fd, 0) == 0 else { return }
            MainActor.assumeIsolated { onReopen() }
        }
        // Cover requests arriving between flock and registration, without polling.
        events.setRegistrationHandler(handler: consume)
        events.setEventHandler(handler: consume)
        events.setCancelHandler { close(fd) }
        events.resume()
    }

    deinit { events.cancel() }

    static func isBackground(arguments: [String] = CommandLine.arguments,
                             event: NSAppleEventDescriptor? = nil) -> Bool {
        if arguments.contains("--autostart") { return true }
        guard let event else { return false }
        let reason = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        for key in [keyAELaunchedAsLogInItem, keyAELaunchedAsServiceItem] {
            if reason == OSType(key) || event.paramDescriptor(forKeyword: AEKeyword(key)) != nil { return true }
        }
        let activation = AEKeyword(kAEApplicationActivationExpected)
        if let expected = event.paramDescriptor(forKeyword: activation) ?? event.attributeDescriptor(forKeyword: activation) {
            return !expected.booleanValue
        }
        // Launch Services sends 'aapd' for a normal open, but omits it for
        // 'open -g'. Keep unmarked requests from interactive apps (e.g. Dock)
        // working even on systems that omit the activation hint.
        if event.eventID == AEEventID(kAEReopenApplication),
           let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
           pid > 0, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == nil {
            return true
        }
        return false
    }
}
