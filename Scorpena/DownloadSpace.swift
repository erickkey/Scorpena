import AppKit
import SwiftUI

/// The size displayed by the quality picker is also our preflight estimate.
/// The estimate is not a guarantee: a site can return another bitrate.
extension QueuedDownload {
    var estimatedDiskBytes: Int64? {
        if let bytes = expectedBytes, bytes > 0 { return bytes }
        let cached = ProbeCache.lookup(url)
        if audioOnly {
            guard let seconds = section?.length ?? cached?.duration, seconds > 0 else { return nil }
            let rate: Double
            switch audioFormat {
            case .mp3: rate = 40_000
            case .wav: rate = 176_400
            case .m4a: return nil   // the original AAC bitrate is unknown
            }
            return Int64(exactly: (seconds * rate).rounded(.up))
        }
        guard let cached, let height = maxHeight ?? cached.heights.first,
              let bytes = (stripAudio ? cached.silentSizes : cached.sizes)?[String(height)], bytes > 0
        else { return nil }
        guard let section else { return bytes }
        guard let duration = cached.duration, duration > 0 else { return nil }
        return Int64(exactly: (Double(bytes) * min(1, section.length / duration)).rounded(.up))
    }
}

enum DownloadSpace {
    struct Volume {
        let id: UInt64
        let available: Int64

        /// A playlist's folder may not exist yet. Never fall through a missing
        /// mount point to the Mac's own disk.
        static func read(_ folder: URL) -> Volume? {
            let fm = FileManager.default
            var url = folder.standardizedFileURL
            while !fm.fileExists(atPath: url.path) {
                guard url.pathComponents.count > 1, url.deletingLastPathComponent().path != "/Volumes" else { return nil }
                url.deleteLastPathComponent()
            }
            guard let values = try? fm.attributesOfFileSystem(forPath: url.resolvingSymlinksInPath().path),
                  let device = values[.systemNumber] as? NSNumber,
                  let bytes = values[.systemFreeSize] as? NSNumber else { return nil }
            return Volume(id: device.uint64Value, available: max(0, bytes.int64Value))
        }
    }

    struct Reservation {
        let destination: URL
        let bytes: Int64
        let received: Int64
        let workingOnDestination: Bool
    }

    enum Plan: Equatable {
        case standard
        case stageOnDestination
        case missing(Int64)
    }

    static func plan(for item: QueuedDownload, active: [Reservation],
                     volume: (URL) -> Volume? = Volume.read) -> Plan {
        guard let needed = item.estimatedDiskBytes, needed > 0,
              let target = volume(item.destination) else { return .standard }
        let scratch = volume(DownloadManager.partialDir)
        var free = target.available
        var scratchFree = scratch?.available ?? 0
        for other in active {
            let output = volume(other.destination)?.id
            let work = other.workingOnDestination ? output : scratch?.id
            // Bytes already written are already absent from the free-space figure.
            let remaining = max(0, other.bytes - min(other.bytes, other.received))
            if target.id == work { free = max(0, free - remaining) }
            else if target.id == output { free = max(0, free - other.bytes) }
            if work == scratch?.id { scratchFree = max(0, scratchFree - remaining) }
        }
        if needed > free { return .missing(needed - free) }
        if let scratch, scratch.id != target.id, needed > scratchFree { return .stageOnDestination }
        return .standard
    }

    static func message(_ missing: Int64) -> String {
        let size = missing % 1_000_000_000 == 0
            ? "\(missing / 1_000_000_000) " + tr("ГБ") : ContentView.formatBytes(missing)
        return trf("Освободи ещё %@ или выбери другой диск.", size)
    }
}

/// A closed warning leaves the job in the queue, where both actions remain available.
struct DownloadSpaceView: View {
    @ObservedObject private var languageSettings = LanguageSettings.shared
    let missing: Int64
    let title: String
    let retry: () -> Void
    let choose: () -> Void

    var body: some View {
        DialogLayout(title: tr("На диске недостаточно места."), message: DownloadSpace.message(missing),
                     width: 480, extra: {
            Text(title).font(.caption).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
        }, buttons: {
            DialogButton(title: tr("Выбрать диск"), action: choose)
            DialogButton(title: tr("Повторить"), primary: true, action: retry)
        })
    }
}
