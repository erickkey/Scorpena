import AppKit
import Darwin
import SwiftUI

/// Measures the eligible files before asking which categories to clear.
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
        // The preview cache manages its own limit. Its contents are finished, reusable videos.
        guard url.lastPathComponent != PreviewCache.directoryName else { return false }
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        if let date = attrs?[.modificationDate] as? Date, date < cutoff { return true }
        return includeEmptyStaging && url.lastPathComponent.hasPrefix("ready-")
            && url.deletingLastPathComponent().resolvingSymlinksInPath().path == partialRoots[0].path
            && (try? fm.contentsOfDirectory(atPath: url.path).isEmpty) == true
    }

    private static func stalePartials(olderThan cutoff: Date, excluding protected: Set<String>,
                                      includeEmptyStaging: Bool = false) -> [URL] {
        partialRoots.flatMap { root in
            let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return entries.filter {
                $0.lastPathComponent != "temp" && !protected.contains($0.resolvingSymlinksInPath().path)
                    && isStale($0, olderThan: cutoff, includeEmptyStaging: includeEmptyStaging)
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
        let protected = TrimModel.protectedPreviewDirectories
        for (index, url) in urls.enumerated() {
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard roots.contains(parent), url.lastPathComponent != "temp", !protected.contains(url.resolvingSymlinksInPath().path),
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
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]) else { return 0 }
        guard values.isDirectory == true, values.isSymbolicLink != true else { return Int64(values.fileSize ?? 0) }
        var total: Int64 = 0
        if let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) {
            for case let file as URL in walker {
                if let child = try? file.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]), child.isDirectory != true {
                    total += Int64(child.fileSize ?? 0)
                }
            }
        }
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
        let protected = TrimModel.protectedPreviewDirectories
        DispatchQueue.global(qos: .utility).async {
            let urls = stalePartials(olderThan: cutoff, excluding: protected, includeEmptyStaging: true)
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
        offer(queue: queue, reminder: true) { _ in }
    }

    /// «Очистить сейчас»: asks regardless of size; says so (false) when there is nothing to remove.
    static func cleanNow(queue: DownloadQueue, completion: @escaping (Bool) -> Void) {
        offer(queue: queue, reminder: false, completion: completion)
    }

    enum Category: CaseIterable {
        case partials, history, previews

        var title: String {
            switch self {
            case .partials: return tr("Недокачанные файлы")
            case .history: return tr("История скачиваний")
            case .previews: return tr("Предпросмотры для обрезки")
            }
        }
    }

    struct Offer {
        let reminder: Bool
        let cutoff: Date
        let partials: [URL]
        let partialBytes: Int64
        let history: (count: Int, bytes: Int64)
        let previews: [PreviewCache.CleanupEntry]

        var defaultSelection: Set<Category> { partials.isEmpty ? [] : [.partials] }
        func summary(_ category: Category) -> (count: Int, bytes: Int64) {
            switch category {
            case .partials: return (partials.count, partialBytes)
            case .history: return history
            case .previews: return (previews.count, previews.reduce(0) { $0 + $1.bytes })
            }
        }
        func bytes(for categories: Set<Category>) -> Int64 {
            categories.reduce(0) { $0 + summary($1).bytes }
        }
        func clean(_ selection: Set<Category>, queue: DownloadQueue) {
            if selection.contains(.partials) {
                Cleanup.stageAndDiscard(partials, queue: queue, olderThan: cutoff)
            }
            if selection.contains(.history) {
                DownloadHistory.shared.removeEntries(olderThan: cutoff)
            }
            if selection.contains(.previews) {
                PreviewCache.removeForCleanup(previews, olderThan: cutoff, excluding: TrimPanel.shared.openPreviewFile)
            }
        }
    }

    private static func offer(queue: DownloadQueue, reminder: Bool, completion: @escaping (Bool) -> Void) {
        scan(queue: queue, reminder: reminder) { offer in
            let categories = Category.allCases
            let hasData = reminder ? offer.bytes(for: Set(categories)) >= threshold
                : categories.contains { offer.summary($0).count > 0 }
            completion(hasData)
            if hasData {
                CleanupPanel.shared.show(offer) { selection in offer.clean(selection, queue: queue) }
            }
        }
    }

    static func scan(queue: DownloadQueue, reminder: Bool, completion: @escaping (Offer) -> Void) {
        // A manual cleanup includes everything present now. Later work belongs to the next offer.
        let cutoff = reminder ? Date().addingTimeInterval(-age) : Date()
        let scanPartials = queue.canRemovePartials
        let protected = TrimModel.protectedPreviewDirectories
        DispatchQueue.global(qos: .utility).async {
            let urls = scanPartials ? stalePartials(olderThan: cutoff, excluding: protected) : []
            let sizes = urls.map { (url: $0, bytes: size(of: $0)) }
            DispatchQueue.main.async {
                let protectedNow = TrimModel.protectedPreviewDirectories
                let partials = queue.canRemovePartials ? sizes.filter { !protectedNow.contains($0.url.resolvingSymlinksInPath().path) } : []
                let offer = Offer(reminder: reminder, cutoff: cutoff, partials: partials.map(\.url),
                                  partialBytes: partials.reduce(0) { $0 + $1.bytes },
                                  history: DownloadHistory.shared.staleSummary(olderThan: cutoff),
                                  previews: PreviewCache.cleanupEntries(olderThan: cutoff, excluding: TrimPanel.shared.openPreviewFile))
                completion(offer)
            }
        }
    }
}

final class CleanupPanel {
    static let shared = CleanupPanel()
    private var window: NSWindow?

    func show(_ offer: Cleanup.Offer, onClean: @escaping (Set<Cleanup.Category>) -> Void) {
        window?.close()
        let win = makeDialogWindow(CleanupView(offer: offer, selection: offer.defaultSelection, onLater: { [weak self] in
            self?.window?.close()
        }, onClean: { [weak self] selection in
            onClean(selection)
            self?.window?.close()
        }))
        win.makeKeyAndOrderFront(nil)
        window = win
    }
}

private struct CleanupView: View {
    let offer: Cleanup.Offer
    @State var selection: Set<Cleanup.Category>
    let onLater: () -> Void
    let onClean: (Set<Cleanup.Category>) -> Void

    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        DialogLayout(title: tr("Что очистить?"), message: offer.reminder ? tr("Старше 7 дней") : "", extra: {
            VStack(spacing: 8) {
                ForEach(Cleanup.Category.allCases, id: \.self) { category in
                    let group = offer.summary(category)
                    Toggle(isOn: Binding(get: { selection.contains(category) }, set: { checked in
                        if checked { selection.insert(category) } else { selection.remove(category) }
                    })) {
                        HStack(spacing: 8) {
                            Text(category.title)
                            Spacer(minLength: 10)
                            Text(size(group.bytes)).monospacedDigit().foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }
                    .toggleStyle(.checkbox)
                    .disabled(group.count == 0)
                }
            }
        }) {
            DialogButton(title: tr("Позже"), action: onLater)
            DialogButton(title: tr("Очистить") + " · " + size(offer.bytes(for: selection)), primary: true) {
                onClean(selection)
            }.disabled(selection.isEmpty)
        }
    }

    private func size(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file, spellsOutZero: false)
            .locale(Locale(identifier: languageSettings.language.localeIdentifier)))
    }
}
