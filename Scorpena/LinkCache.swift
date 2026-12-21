import Foundation
import CryptoKit

// Old non-YouTube keys lost the original case. A lower-case URL must never inherit
// a preview stored for a different video. YouTube IDs were already case-sensitive.
private func cacheIdentity(_ link: String) -> String {
    let key = DownloadLink.key(link)
    return DownloadManager.isYouTubeLink(key) ? key : "v2:" + key
}

/// What was found out about a link a short while ago (its title, qualities, sizes and length), kept for
/// a day in a small file — like the history. Pasting the same link again in any window does not
/// ask the site again.
enum ProbeCache {
    struct Entry: Codable {
        var title: String
        var heights: [Int]
        var sizes: [String: Int64]      // height → bytes
        var silentSizes: [String: Int64]?
        var duration: Double?
        var date: Date
    }

    static let lifetime: TimeInterval = 24 * 3600
    static let limit = 100

    private static let file: URL = AppSupport.folder.appendingPathComponent("probe-cache.json")

    private static var entries: [String: Entry] = {
        guard let data = try? Data(contentsOf: file),
              let loaded = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return loaded
    }()

    private static func key(_ url: String) -> String {
        cacheIdentity(url)
    }

    /// Main thread only.
    static func lookup(_ url: String) -> Entry? {
        guard let entry = entries[key(url)], entry.silentSizes != nil else { return nil }
        guard Date().timeIntervalSince(entry.date) < lifetime else {
            entries[key(url)] = nil
            return nil
        }
        return entry
    }

    /// Main thread only.
    static func store(_ url: String, title: String, heights: [Int], sizes: [Int: Int64], duration: Double?, silentSizes: [Int: Int64] = [:]) {
        entries[key(url)] = Entry(title: title, heights: heights,
                                  sizes: Dictionary(uniqueKeysWithValues: sizes.map { (String($0.key), $0.value) }),
                                  silentSizes: Dictionary(uniqueKeysWithValues: silentSizes.map { (String($0.key), $0.value) }),
                                  duration: duration, date: Date())
        // Old and surplus entries go.
        let now = Date()
        entries = entries.filter { now.timeIntervalSince($0.value.date) < lifetime }
        if entries.count > limit {
            let keep = entries.sorted { $0.value.date > $1.value.date }.prefix(limit)
            entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: file, options: .atomic) }
    }
}

/// The clip window reuses its eight most recently used local viewing copies.
enum PreviewCache {
    private struct Meta: Codable {
        var file: String
        var title: String?
        var date: Date
    }

    static let limit = 8
    static let directoryName = "preview-cache"

    struct CleanupEntry: Hashable {
        let file: URL
        let lastUse: Date
        let bytes: Int64
        var metadata: URL { file.deletingPathExtension().appendingPathExtension("json") }
    }

    static func cleanupEntries(olderThan cutoff: Date, excluding openFile: URL?) -> [CleanupEntry] {
        let folder = dir
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let protected = openFile?.resolvingSymlinksInPath()
        return urls.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url), let meta = try? JSONDecoder().decode(Meta.self, from: data),
                  meta.date < cutoff, (meta.file as NSString).lastPathComponent == meta.file,
                  (meta.file as NSString).deletingPathExtension == url.deletingPathExtension().lastPathComponent else { return nil }
            let file = folder.appendingPathComponent(meta.file)
            guard file.resolvingSymlinksInPath() != protected,
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
            return CleanupEntry(file: file, lastUse: meta.date, bytes: Int64(size) + Int64(data.count))
        }
    }

    static func removeForCleanup(_ entries: [CleanupEntry], olderThan cutoff: Date, excluding openFile: URL?) {
        let current = Set(cleanupEntries(olderThan: cutoff, excluding: openFile))
        for entry in entries where current.contains(entry) {
            do {
                try FileManager.default.removeItem(at: entry.file)
                try FileManager.default.removeItem(at: entry.metadata)
            } catch { continue }
        }
    }

    private static var dir: URL {
        let dir = DownloadManager.partialDir.appendingPathComponent(directoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func key(_ link: String) -> String {
        let digest = SHA256.hash(data: Data(cacheIdentity(link).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func lookup(_ link: String, markUsed: Bool = true) -> (file: URL, title: String?)? {
        let metaURL = dir.appendingPathComponent(key(link) + ".json")
        guard let data = try? Data(contentsOf: metaURL),
              var meta = try? JSONDecoder().decode(Meta.self, from: data) else { return nil }
        let file = dir.appendingPathComponent(meta.file)
        guard FileManager.default.isReadableFile(atPath: file.path) else { return nil }
        if markUsed {
            meta.date = Date()
            try? JSONEncoder().encode(meta).write(to: metaURL, options: .atomic)
        }
        return (file, meta.title)
    }

    /// Moves the prepared copy into the cache; returns where it is now (nil if that did not work).
    static func store(file: URL, link: String, title: String?) -> URL? {
        let name = key(link) + "." + (file.pathExtension.isEmpty ? "mp4" : file.pathExtension)
        let target = dir.appendingPathComponent(name)
        let fm = FileManager.default
        try? fm.removeItem(at: target)
        do { try fm.moveItem(at: file, to: target) } catch {
            do { try fm.copyItem(at: file, to: target) } catch { return nil }
        }
        let meta = Meta(file: name, title: title, date: Date())
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: dir.appendingPathComponent(key(link) + ".json"), options: .atomic)
        }
        prune()
        return target
    }

    /// Discard missing entries first so they do not evict an existing copy.
    private static func prune() {
        let fm = FileManager.default
        let metas: [(url: URL, meta: Meta)] = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url), let meta = try? JSONDecoder().decode(Meta.self, from: data) else { return nil }
                guard fm.fileExists(atPath: dir.appendingPathComponent(meta.file).path) else {
                    try? fm.removeItem(at: url)
                    return nil
                }
                return (url, meta)
            }
            .sorted { $0.meta.date > $1.meta.date }
        for item in metas.dropFirst(limit) {
            try? fm.removeItem(at: dir.appendingPathComponent(item.meta.file))
            try? fm.removeItem(at: item.url)
        }
    }
}
