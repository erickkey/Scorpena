import AppKit
import Darwin
import SwiftUI

/// At launch, as often as the user chose: if old history pictures and abandoned partial
/// downloads add up to a lot of space, offer to remove them.
enum Cleanup {
    private static let lastCheckKey = "lastCleanupCheck"
    private static let threshold: Int64 = 100_000_000
    /// What counts as old.
    private static let age: TimeInterval = 7 * 24 * 3600
    private static let automaticAge = 2 * age
    private static let deletionQueue = DispatchQueue(label: "Scorpena.partialCleanup", qos: .utility)

    private static var partialRoots: [URL] {
        let partial = DownloadManager.partialDir.resolvingSymlinksInPath()
        return [partial, partial.appendingPathComponent("temp", isDirectory: true)]
    }

    private static var stagedRoot: URL {
        AppSupport.folder.appendingPathComponent("PartialCleanup", isDirectory: true)
    }

    private static func isStale(_ url: URL, olderThan cutoff: Date, includeEmptyStaging: Bool) -> Bool {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        if let date = attrs?[.modificationDate] as? Date, date < cutoff { return true }
        return includeEmptyStaging && url.lastPathComponent.hasPrefix("ready-")
            && url.deletingLastPathComponent().resolvingSymlinksInPath().path == partialRoots[0].path
            && (try? fm.contentsOfDirectory(atPath: url.path).isEmpty) == true
    }

    private static func stalePartials(olderThan cutoff: Date, includeEmptyStaging: Bool = false) -> [URL] {
        partialRoots.flatMap { root in
            let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return entries.filter {
                $0.lastPathComponent != "temp" && isStale($0, olderThan: cutoff, includeEmptyStaging: includeEmptyStaging)
            }
        }
    }

    /// Runs on the main queue so nothing can start between checking the queue and renaming the files.
    static func stagePartials(_ urls: [URL], queue: DownloadQueue, olderThan cutoff: Date,
                              includeEmptyStaging: Bool = false) -> URL? {
        guard !urls.isEmpty, queue.canRemovePartials else { return nil }
        let batch = stagedRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)) != nil else { return nil }
        let roots = Set(partialRoots.map { $0.resolvingSymlinksInPath().path })
        for (index, url) in urls.enumerated() {
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard roots.contains(parent), url.lastPathComponent != "temp",
                  isStale(url, olderThan: cutoff, includeEmptyStaging: includeEmptyStaging) else { continue }
            let target = batch.appendingPathComponent(String(index))
            // A rename changes only filesystem metadata. If it cannot be done, leave the source in place.
            url.withUnsafeFileSystemRepresentation { sourcePath in
                target.withUnsafeFileSystemRepresentation { targetPath in
                    guard let sourcePath, let targetPath else { return }
                    _ = Darwin.rename(sourcePath, targetPath)
                }
            }
        }
        return batch
    }

    static func discardStagedPartials(_ batches: [URL]) {
        guard !batches.isEmpty else { return }
        deletionQueue.async {
            for batch in batches { try? FileManager.default.removeItem(at: batch) }
        }
    }

    private static func stageAndDiscard(_ urls: [URL], queue: DownloadQueue, olderThan cutoff: Date,
                                        includeEmptyStaging: Bool = false) {
        if let batch = stagePartials(urls, queue: queue, olderThan: cutoff, includeEmptyStaging: includeEmptyStaging) {
            discardStagedPartials([batch])
        }
    }

    private static func size(of url: URL) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        if let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let file as URL in walker {
                total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        return total
    }

    /// How often the offer comes (Дополнительно → «Напоминание об очистке»).
    enum Reminder: String, CaseIterable, Identifiable {
        case weekly, monthly, never
        static let key = "cleanupReminder"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .weekly: return tr("Раз в неделю")
            case .monthly: return tr("Раз в месяц")
            case .never: return tr("Никогда")
            }
        }
        var period: TimeInterval? {
            switch self {
            case .weekly: return 7 * 24 * 3600
            case .monthly: return 30 * 24 * 3600
            case .never: return nil
            }
        }
    }

    static func checkOnLaunch(queue: DownloadQueue) {
        // A previous launch may have ended between staging and deletion. Capture the list before staging again.
        let left = (try? FileManager.default.contentsOfDirectory(at: stagedRoot, includingPropertiesForKeys: nil)) ?? []
        discardStagedPartials(left.filter { UUID(uuidString: $0.lastPathComponent) != nil })
        guard queue.canRemovePartials else {
            checkReminder(queue: queue)
            return
        }
        let cutoff = Date().addingTimeInterval(-automaticAge)
        DispatchQueue.global(qos: .utility).async {
            let urls = stalePartials(olderThan: cutoff, includeEmptyStaging: true)
            DispatchQueue.main.async {
                stageAndDiscard(urls, queue: queue, olderThan: cutoff, includeEmptyStaging: true)
                checkReminder(queue: queue)
            }
        }
    }

    private static func checkReminder(queue: DownloadQueue) {
        let defaults = UserDefaults.standard
        let now = Date()
        let reminder = Reminder(rawValue: defaults.string(forKey: Reminder.key) ?? "") ?? .weekly
        guard let period = reminder.period else { return }
        guard let last = defaults.object(forKey: lastCheckKey) as? Date else {
            defaults.set(now, forKey: lastCheckKey)   // the first period is quiet
            return
        }
        guard now.timeIntervalSince(last) >= period else { return }
        defaults.set(now, forKey: lastCheckKey)
        offer(queue: queue, minimum: threshold) { _ in }
    }

    /// «Очистить сейчас»: asks regardless of size; says so (false) when there is nothing to remove.
    static func cleanNow(queue: DownloadQueue, completion: @escaping (Bool) -> Void) {
        offer(queue: queue, minimum: 1, completion: completion)
    }

    private static func offer(queue: DownloadQueue, minimum: Int64, completion: @escaping (Bool) -> Void) {
        let cutoff = Date().addingTimeInterval(-age)
        let scanPartials = queue.canRemovePartials
        DispatchQueue.global(qos: .utility).async {
            let urls = scanPartials ? stalePartials(olderThan: cutoff) : []
            let bytes = urls.reduce(Int64(0)) { $0 + size(of: $1) }
            DispatchQueue.main.async {
                let idle = queue.canRemovePartials
                let history = DownloadHistory.shared.staleSummary(olderThan: cutoff)
                let total = (idle ? bytes : 0) + history.bytes
                guard total >= minimum || (minimum == 1 && history.count > 0) else {
                    completion(false)
                    return
                }
                completion(true)
                CleanupPanel.shared.show(bytes: total) {
                    DownloadHistory.shared.removeEntries(olderThan: cutoff)
                    if idle { stageAndDiscard(urls, queue: queue, olderThan: cutoff) }
                }
            }
        }
    }
}

final class CleanupPanel {
    static let shared = CleanupPanel()
    private var window: NSWindow?

    func show(bytes: Int64, onClean: @escaping () -> Void) {
        window?.close()
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            .replacingOccurrences(of: " ", with: "\u{00A0}")
        let win = makeDialogWindow(CleanupView(size: size, onLater: { [weak self] in
            self?.window?.close()
        }, onClean: { [weak self] in
            onClean()
            self?.window?.close()
        }))
        win.makeKeyAndOrderFront(nil)
        window = win
    }
}

private struct CleanupView: View {
    let size: String
    let onLater: () -> Void
    let onClean: () -> Void

    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        DialogLayout(title: tr("Пора прибраться"),
                     message: trf("Старые записи истории и недокачанные видео занимают %@. Удалить их? Твои скачанные файлы останутся на месте.", size)) {
            DialogButton(title: tr("Позже"), action: onLater)
            DialogButton(title: tr("Почистить"), primary: true, action: onClean)
        }
    }
}
