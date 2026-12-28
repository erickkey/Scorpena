import Foundation

guard !AppSupport.isReal else { fatalError("Run with Scripts/test.sh in an isolated data folder") }
let fm = FileManager.default
let queue = DownloadQueue()
let old = Date(timeIntervalSinceNow: -9 * 86400)
let cutoff = Date(timeIntervalSinceNow: -7 * 86400)
let recent = Date(timeIntervalSinceNow: -3600)
let historyDir = AppSupport.folder.appendingPathComponent("History", isDirectory: true)
let partialDir = DownloadManager.partialDir.appendingPathComponent("temp", isDirectory: true)
try fm.createDirectory(at: historyDir, withIntermediateDirectories: true)
try fm.createDirectory(at: partialDir, withIntermediateDirectories: true)

func check(_ value: Bool, _ label: String) {
    guard value else { fatalError(label) }
    print("ok  ", label)
}
func scan(reminder: Bool) -> Cleanup.Offer {
    var result: Cleanup.Offer?
    Cleanup.scan(queue: queue, reminder: reminder) { result = $0 }
    let deadline = Date(timeIntervalSinceNow: 5)
    while result == nil && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    return result!
}
func seedFile(_ folder: URL, _ name: String, _ bytes: Int, date: Date) throws -> URL {
    let url = folder.appendingPathComponent(name)
    try Data(repeating: 1, count: bytes).write(to: url)
    try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    return url
}
func seedPreview(_ name: String, _ bytes: Int, date: Date) throws -> URL {
    let file = try seedFile(AppSupport.folder, name + ".mp4", bytes, date: date)
    let stored = PreviewCache.store(file: file, link: "https://example.invalid/" + name, title: nil)!
    let metadata = stored.deletingPathExtension().appendingPathExtension("json")
    var entry = try JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as! [String: Any]
    entry["date"] = date.timeIntervalSinceReferenceDate
    try JSONSerialization.data(withJSONObject: entry).write(to: metadata)
    return stored
}
func bytes(_ url: URL) throws -> Int64 {
    let attributes = try fm.attributesOfItem(atPath: url.path)
    return (attributes[.size] as! NSNumber).int64Value
}
func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

let partial = try seedFile(partialDir, "old.part", 486, date: old)
let newPartial = try seedFile(partialDir, "recent.part", 73, date: recent)
let finished = try seedFile(AppSupport.folder, "finished.mp4", 2111, date: old)
let cover = try seedFile(historyDir, "unique.jpg", 51, date: old)
let shared = try seedFile(historyDir, "shared.jpg", 917, date: old)
let json = historyDir.appendingPathComponent("history.json")
let records = [(cover, old), (shared, old), (shared, recent)].map { thumbnail, date in
    HistoryItem(url: "https://example.invalid/history", thumbnailFile: thumbnail.lastPathComponent,
                audioOnly: false, date: date, filePath: finished.path, fileSize: 2111)
}
let encoder = JSONEncoder()
encoder.dateEncodingStrategy = .iso8601
try encoder.encode(records).write(to: json)
let preview = try seedPreview("old-clip", 1183, date: old)
let reopened = try seedPreview("reopened", 801, date: old)
let newPreview = try seedPreview("recent-clip", 335, date: recent)
let reminder = scan(reminder: true)
let manual = scan(reminder: false)
check(reminder.defaultSelection == [.partials] && manual.defaultSelection == [.partials], "each dialog starts with unfinished files only")
check(reminder.summary(.partials) == (1, 486) && manual.summary(.partials) == (2, 559), "partials use real file sizes and the age limit only in the reminder")
let cached = [preview, reopened]
let expectedPreviewBytes = try cached.reduce(Int64(0)) { sum, url in
    try sum + bytes(url) + bytes(url.deletingPathExtension().appendingPathExtension("json"))
}
check(reminder.summary(.previews) == (2, expectedPreviewBytes) && manual.summary(.previews).count == 3, "preview sizes include the viewing copies and metadata")
let oldHistory = reminder.summary(.history)
check(oldHistory.count == 2 && manual.summary(.history).count == 3, "only manual cleanup includes recent history")
check(reminder.bytes(for: []) == 0 && reminder.bytes(for: [.history, .previews]) == oldHistory.bytes + expectedPreviewBytes, "the button counts only checked categories")
reminder.clean([], queue: queue)
check(exists(partial) && exists(preview) && exists(cover), "empty selection preserves every group")
reminder.clean(reminder.defaultSelection, queue: queue)
check(!exists(partial) && exists(newPartial) && exists(preview) && exists(cover), "accepting the reminder only clears old unfinished files")
check(!PreviewCache.cleanupEntries(olderThan: cutoff, excluding: preview).contains { $0.file == preview }, "an open preview is never offered")
_ = PreviewCache.lookup("https://example.invalid/reopened")
reminder.clean([.previews], queue: queue)
check(!exists(preview) && exists(reopened) && exists(newPreview) && exists(cover), "reopening a preview after the dialog appears protects it")
let before = try bytes(json)
reminder.clean([.history], queue: queue)
let after = try bytes(json)
check(before - after + 51 == oldHistory.bytes && !exists(cover) && exists(shared), "history bytes: estimated \(oldHistory.bytes), removed \(before - after + 51), shared cover preserved")
check(exists(finished) && DownloadHistory.shared.items.count == 1, "history cleanup preserves downloaded media and recent records")
manual.clean([.partials], queue: queue)
check(!exists(newPartial) && exists(newPreview), "manual cleanup can clear today's unfinished download independently")
let fresh = scan(reminder: false)
check(fresh.defaultSelection.isEmpty, "no optional category is selected when there are no unfinished files")
fresh.clean([.history, .previews], queue: queue)
check(DownloadHistory.shared.items.isEmpty && !exists(newPreview) && !exists(reopened) && exists(finished), "manual selections clear remaining history and previews while keeping the video")

// Only an abandoned transfer that we created may be discarded, even when
// the destination contains another equally plausible Scorpena filename.
do {
    let dir = AppSupport.folder.appendingPathComponent("external")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    func newCopy() throws -> FileDelivery.Transfer {
        let copy = try FileDelivery.Transfer(in: dir)
        try copy.output.write(contentsOf: Data("incomplete".utf8))
        try copy.output.close()
        return copy
    }
    let unrelated = try seedFile(dir, ".Scorpena-\(UUID()).part", 3, date: old)
    let active = try newCopy()
    let orphan = try newCopy()
    let replaced = try newCopy()
    let symlink = try newCopy()
    let published = try newCopy()
    let saved = dir.appendingPathComponent("finished.mp4")
    try fm.moveItem(at: published.file, to: saved)
    try fm.removeItem(at: symlink.file)
    try fm.createSymbolicLink(at: symlink.file, withDestinationURL: saved)
    try fm.moveItem(at: replaced.file, to: dir.appendingPathComponent("moved"))
    try Data("unrelated".utf8).write(to: replaced.file)
    FileDelivery.recoverTransfers()
    check(exists(active.file) && exists(orphan.file), "running transfers are protected from cleanup")
    for transfer in [orphan, replaced, symlink, published] { transfer.release() }
    FileDelivery.recoverTransfers()
    check(!exists(orphan.file) && exists(active.file), "remove just the abandoned copy")
    check(exists(unrelated) && exists(replaced.file), "no filename-only cleanup or deletion of replacement files")
    check(exists(saved) && exists(symlink.file), "a published file and symbolic links are untouched")
    active.finish()
    FileDelivery.recoverTransfers()
    check(!exists(active.file) && exists(finished) && exists(saved), "normal cancellation and repeated recovery are safe")
}
