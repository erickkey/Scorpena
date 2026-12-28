import Foundation
import Darwin

/// Only publish a complete file. Cross-volume copies remain invisible until the
/// last rename, and the original stays available on cancellation or failure.
enum FileDelivery {
    private static var receipts: URL { AppSupport.folder.appendingPathComponent("Transfers", isDirectory: true) }

    /// Keep a receipt *before* copying any payload. A new process can then
    /// discard just this incomplete file, even if the original job was lost.
    private struct Receipt: Codable {
        let folder: URL
        let volume: String?
        let device: dev_t
        let inode: ino_t
        let created: Int
        let nanos: Int

        static func file(in folder: URL, id: UUID) -> URL {
            folder.appendingPathComponent(".Scorpena-" + id.uuidString + ".part")
        }

        init(folder: URL, fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw CocoaError(.fileWriteUnknown) }
            self.folder = folder
            volume = try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            device = info.st_dev
            inode = info.st_ino
            created = info.st_birthtimespec.tv_sec
            nanos = info.st_birthtimespec.tv_nsec
        }

        func discard(id: UUID, record: URL) {
            // A disconnected volume may come back with a different device number.
            guard folder.isFileURL, (folder.host ?? "").isEmpty else { return }
            let file = Self.file(in: folder, id: id)
            var parent = stat()
            guard stat(folder.path, &parent) == 0 else { return }
            if let volume {
                guard (try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == volume else { return }
            } else if parent.st_dev != device { return }

            var info = stat()
            if lstat(file.path, &info) != 0 {
                guard errno == ENOENT else { return }
            } else if info.st_mode & S_IFMT == S_IFREG, info.st_dev == parent.st_dev,
                      info.st_ino == inode, info.st_birthtimespec.tv_sec == created,
                      info.st_birthtimespec.tv_nsec == nanos {
                guard unlink(file.path) == 0 else { return }
            }
            // Already published, removed or replaced. Never follow a symlink.
            unlink(record.path)
        }
    }

    struct Transfer {
        let file: URL
        let output: FileHandle
        private let id = UUID()
        private let record: URL
        private let receipt: Receipt
        private let lock: FileHandle

        init(in folder: URL) throws {
            try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
            record = receipts.appendingPathComponent(id.uuidString)
            let handle = open(record.path, O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK | O_CLOEXEC, 0o600)
            guard handle >= 0 else { throw CocoaError(.fileWriteUnknown) }
            lock = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
            file = Receipt.file(in: folder, id: id)
            let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            guard fd >= 0 else { unlink(record.path); throw CocoaError(.fileWriteUnknown) }
            output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                receipt = try Receipt(folder: folder, fd: fd)
                try lock.write(contentsOf: JSONEncoder().encode(receipt))
                try lock.synchronize()
            } catch {
                unlink(file.path)
                unlink(record.path)
                throw error
            }
        }

        func release() { try? lock.close() }

        func finish() {
            try? output.close()
            receipt.discard(id: id, record: record)
            release()
        }
    }

    /// Called off the main thread at launch and when a disk returns. The
    /// kernel releases the lock on crash. Live copies retain it until publish.
    static func recoverTransfers() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: receipts, includingPropertiesForKeys: nil)
        else { return }
        for record in files {
            guard let id = UUID(uuidString: record.lastPathComponent) else { continue }
            let fd = open(record.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK)
            guard fd >= 0 else { continue }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? input.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_size <= 16_384, let data = try? input.readToEnd(),
                  let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { continue }
            receipt.discard(id: id, record: record)
        }
    }

    static func deliver(_ source: URL, to destination: URL) throws -> (url: URL, size: Int64) {
        try Task.checkCancellation()
        let fm = FileManager.default
        let parts = destination.standardizedFileURL.pathComponents
        if parts.count >= 3, parts[1] == "Volumes",
           !fm.fileExists(atPath: "/Volumes/" + parts[2]) {
            throw CocoaError(.fileNoSuchFile)
        }
        let folder = destination.resolvingSymlinksInPath().standardizedFileURL.path
        let partial = DownloadManager.partialDir.resolvingSymlinksInPath().standardizedFileURL.path
        guard folder != partial, !folder.hasPrefix(partial + "/") else { throw CocoaError(.fileWriteNoPermission) }

        var metadata = stat()
        guard lstat(source.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var target = stat()
        guard stat(destination.path, &target) == 0 else { throw CocoaError(.fileNoSuchFile) }
        let bytes = metadata.st_size
        if metadata.st_dev == target.st_dev {
            return (try publish(source, named: source, in: destination), bytes)
        }

        let transfer = try Transfer(in: destination)
        defer { transfer.finish() }
        let output = transfer.output
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var written: Int64 = 0
        while let block = try input.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: block)
            written += Int64(block.count)
        }
        guard written == bytes else { throw CocoaError(.fileReadCorruptFile) }
        try output.synchronize()
        try output.close()
        let file = try publish(transfer.file, named: source, in: destination)
        // The disk may have disappeared and remounted during the copy.
        var current = stat()
        if lstat(source.path, &current) == 0, current.st_dev == metadata.st_dev, current.st_ino == metadata.st_ino {
            unlink(source.path)
        }
        return (file, bytes)
    }

    private static func publish(_ file: URL, named source: URL, in folder: URL) throws -> URL {
        let name = source.deletingPathExtension().lastPathComponent
        var candidate = folder.appendingPathComponent(source.lastPathComponent)
        var index = 1
        while true {
            try Task.checkCancellation()
            // A second worker may be saving a file with the same name right now.
            if renamex_np(file.path, candidate.path, UInt32(RENAME_EXCL)) == 0 { return candidate }
            let code = errno
            if code == ENOTSUP || code == EINVAL {
                // Some external filesystems have no exclusive rename.
                do {
                    try FileManager.default.moveItem(at: file, to: candidate)
                    return candidate
                } catch CocoaError.fileWriteFileExists {}
            } else if code != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            index += 1
            candidate = folder.appendingPathComponent("\(name) (\(index))").appendingPathExtension(source.pathExtension)
        }
    }
}
