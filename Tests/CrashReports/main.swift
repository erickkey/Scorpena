import Foundation

guard !AppSupport.isReal else { fatalError("Run via Scripts/test.sh") }
var failed = false
func check(_ condition: Bool, _ label: String) {
    if !condition { failed = true }
    print(condition ? "ok   " : "FAIL ", label)
}

let release = "com.yaroslavlukyanov.VideoDownloader"
let review = "com.yaroslavlukyanov.Scorpena.Review"
let since: TimeInterval = 1_700_000_000
let launch = DiagnosticReporter.ReleaseLaunch(pid: 1234, since: since, version: "4.0")
check(!DiagnosticReporter.isRelease, "test runs cannot send reports even if reporting is enabled")

// Generate both JSON records locally. No reads from the Mac's DiagnosticReports directory.
func ips(_ symbol: String = "Genuine.run()", headerID: String? = release, bodyID: String? = release,
         metadata: [String: Any] = [:], report: [String: Any] = [:], image: Int = 0) throws -> Data {
    var header: [String: Any] = ["bug_type": "309", "app_version": "4.0"]
    header["bundleID"] = headerID
    header.merge(metadata) { _, value in value }
    var bundle = ["CFBundleShortVersionString": "4.0"]
    bundle["CFBundleIdentifier"] = bodyID
    var body: [String: Any] = [
        "bundleInfo": bundle, "procName": "VideoDownloader", "pid": 1234,
        "procPath": "/Applications/Scorpena.app/Contents/MacOS/VideoDownloader",
        "exception": ["type": "EXC_BREAKPOINT", "signal": "SIGTRAP"],
        "faultingThread": 0, "usedImages": [["name": "VideoDownloader"]],
        "threads": [["frames": [["imageIndex": image, "symbol": symbol]]]]
    ]
    body.merge(report) { _, value in value }
    var data = try JSONSerialization.data(withJSONObject: header)
    data.append(0x0a)
    data.append(try JSONSerialization.data(withJSONObject: body))
    return data
}

func testFilter() throws {
    let fm = FileManager.default
    let dir = AppSupport.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    func write(_ data: Data, _ name: String, _ age: Int) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        let modified = Date(timeIntervalSince1970: since + Double(age))
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }
    func single(_ data: Data, name: String = "VideoDownloader-001.ips", age: Int = 1) throws -> String? {
        let file = try write(data, name, age)
        defer { try? fm.removeItem(at: file) }
        return launch.newestCrash(in: dir)?.details
    }
    check(launch.newestCrash(in: dir) == nil, "empty crash folder")
    check(try single(ips(), age: 0) == nil, "report must be newer than the last launch")
    check(try single(ips(), age: -1) == nil, "old reports are ignored")
    check(try single(ips(), name: "ScorpenaTest-001.ips") == nil, "test executable filename")
    check(try single(Data("bad header\n{}".utf8)) == nil, "broken metadata")
    check(try single(Data("{\"bug_type\":\"309\"}\n{".utf8)) == nil, "truncated incident")
    check(try single(ips(metadata: ["bug_type": "288"])) == nil, "unrelated incident type")
    check(try single(ips(report: ["procName": "ScorpenaTest"])) == nil, "wrong executable in body")
    check(try single(ips(report: ["procPath": "/tmp/ScorpenaTest"])) == nil, "mismatched executable path")
    check(try single(ips(report: ["pid": 4321])) == nil, "same bundle, different process")
    check(try single(ips(report: ["pid": NSNull()])) == nil, "missing process identity")
    check(try single(ips(headerID: nil, bodyID: nil)) == nil, "bundle identity is mandatory")
    check(try single(ips(headerID: review)) == nil, "conflicting metadata bundle")
    check(try single(ips(bodyID: review)) == nil, "conflicting body bundle")
    check(try single(ips(headerID: nil))?.contains("Genuine.run()") == true, "bundle ID only in body")
    check(try single(ips(bodyID: nil))?.contains("Genuine.run()") == true, "bundle ID only in metadata")
    func group(_ offset: Int, message: String = "user 123", symbol: String? = "Genuine.run()",
               signal: String = "SIGTRAP", image: Int = 0) throws -> String? {
        var frame: [String: Any] = ["imageIndex": image, "imageOffset": offset]
        frame["symbol"] = symbol
        let report: [String: Any] = ["threads": [["frames": [frame]]],
            "exception": ["type": "EXC_BREAKPOINT", "signal": signal],
            "asi": ["AppKit": [message]], "usedImages": Array(repeating: ["name": "VideoDownloader"], count: image + 1)]
        let file = try write(ips(report: report), "VideoDownloader-signature.ips", 3)
        defer { try? fm.removeItem(at: file) }
        return launch.newestCrash(in: dir)?.signature
    }
    let first = try group(172)
    check(try first != nil && first == group(172, message: "user 456", image: 1),
          "varying diagnostic text and image ordering do not reset the crash limit")
    check(try first == group(172, symbol: nil), "symbolication does not split a crash group")
    check(try first != group(188), "two failures inside one symbol have separate quotas")
    check(try first != group(172, signal: "SIGABRT"), "different signals have separate quotas")
    check(try single(ips(metadata: ["app_version": "3.3"])) == nil, "wrong metadata version")
    let wrong = ["CFBundleIdentifier": release, "CFBundleShortVersionString": "3.3"]
    check(try single(ips(report: ["bundleInfo": wrong])) == nil, "wrong body version")
    for badIndex in [-1, 100] {
        let thread = try single(ips(report: ["faultingThread": badIndex]))
        check(thread?.contains("Genuine.run()") != true, "invalid thread index \(badIndex) is safe")
        let image = try single(ips(image: badIndex))
        check(image?.contains("VideoDownloader ·") != true, "invalid image index \(badIndex) is safe")
    }

    let legacy = """
    Process:               VideoDownloader [1234]
    Path:                  /Applications/Scorpena.app/Contents/MacOS/VideoDownloader
    Identifier:            \(release)
    Version:               4.0 (4.0)
    Exception Type:        EXC_BREAKPOINT (SIGTRAP)
    """
    func classic(_ text: String) throws -> String? {
        try single(Data(text.utf8), name: "VideoDownloader-001.crash")
    }
    check(try classic(legacy) != nil, "identified legacy report")
    check(try classic(legacy.replacingOccurrences(of: release, with: review)) == nil, "legacy test bundle")
    check(try classic(legacy.replacingOccurrences(of: "[1234]", with: "[9999]")) == nil, "legacy foreign PID")
    check(try classic(legacy.replacingOccurrences(of: "4.0", with: "3.3")) == nil, "legacy wrong version")
    check(try classic("Process: VideoDownloader [1234]") == nil, "legacy report without bundle")
    func classicGroup(_ pc: String, _ offset: Int) throws -> String? {
        let text = legacy + "\nThread 0 Crashed:\n0 VideoDownloader  \(pc)  Example.run() + \(offset)\n\nThread 1:\n0 Other \(pc) + 99"
        let log = try write(Data(text.utf8), "VideoDownloader-legacy.crash", 4)
        defer { try? fm.removeItem(at: log) }
        return launch.newestCrash(in: dir)?.signature
    }
    let groupA = try classicGroup("0x0123", 3)
    check(try groupA != nil && groupA == classicGroup("0xfff0", 3) && groupA != classicGroup("0xfff0", 6),
          "legacy reports ignore ASLR but keep relative offsets")

    let target = try write(ips(), "ignored.txt", 1)
    let link = dir.appendingPathComponent("VideoDownloader-002.ips")
    try fm.createSymbolicLink(at: link, withDestinationURL: target)
    check(launch.newestCrash(in: dir) == nil, "skip symlinks to reports")
    try fm.removeItem(at: link)
    _ = try write(ips("Older.run()"), "VideoDownloader-003.ips", 3)
    _ = try write(ips(), "VideoDownloader-004.ips", 4)
    _ = try write(ips("Shot.run()", headerID: review, bodyID: review), "VideoDownloader-005.ips", 5)
    _ = try write(Data("broken".utf8), "VideoDownloader-006.ips", 6)
    let result = launch.newestCrash(in: dir)?.details ?? ""
    check(result.contains("Genuine.run()") && !result.contains("Shot.run()") && !result.contains("Older.run()"),
          "a newer test crash or unreadable file cannot hide the latest release crash")
    check(!result.contains("/Applications/") && !result.contains("1234"), "the summary excludes paths and PID")
}

func testOutbox(combined: Bool) {
    let suite = "Scorpena.tests.crash." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let crash = DiagnosticReporter.Kind.crash.rawValue
    let other = DiagnosticReporter.Kind.appUpdateFailed.rawValue
    let messages = [crash: "unverified crash", other: "update failure"]
    if combined {
        defaults.set(["pending": messages], forKey: "diagnosticOutbox")
    } else {
        defaults.set(messages, forKey: "diagnosticPendingReports")
    }
    var box = DiagnosticReporter.Outbox(from: defaults)
    check(box.pending == [other: "update failure"], "skip only unverified queued crashes (combined: \(combined))")
    box.enqueue(.crash, downloadCause: nil, at: since, message: "unverified crash")
    check(!box.pending.values.contains("unverified crash"), "generic reporting cannot bypass incident verification")
    let event = DiagnosticReporter.Crash(id: "test", data: Data(), version: "4.0", details: "crash")
    box.enqueueCrash(event, at: since, message: "verified crash")
    box.save(to: defaults)
    let restored = DiagnosticReporter.Outbox(from: defaults)
    check(Set(restored.pending.values) == ["update failure", "verified crash"],
          "verified crash survives restart (combined: \(combined))")
}

func testCrashLimit() {
    let suite = "Scorpena.tests.crash." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set([DiagnosticReporter.Kind.crash.rawValue: since], forKey: "diagnosticReportSentAt")
    var box = DiagnosticReporter.Outbox(from: defaults)
    func enqueue(_ id: String, _ details: String = "Trap.run() 0x1234", version: String = "4.0", after: Double = 0) {
        let event = DiagnosticReporter.Crash(id: id, data: Data(), version: version, details: details)
        box.enqueueCrash(event, at: since + after, message: id)
    }
    enqueue("a")
    enqueue("A", "Different symbolication")
    check(Set(box.pending.values) == ["a"], "ignore the old crash cooldown, deduplicate a queued incident across symbolication changes")
    enqueue("b", "Trap.run() 0x2345")
    enqueue("c")
    enqueue("d")
    check(Set(box.pending.values) == ["a", "b", "c"], "one group of offline crashes reserves three slots regardless of addresses")
    box.confirm(box.pending.first { $0.value == "a" }!.key, at: since)
    box.save(to: defaults)
    box = DiagnosticReporter.Outbox(from: defaults)
    enqueue("d", after: 60)
    enqueue("e", "Another.run()", after: 60)
    enqueue("f", version: "4.1", after: 60)
    check(Set(box.pending.values) == ["b", "c", "e", "f"], "quota survives restart, different crash or version is delivered immediately")
    for key in Array(box.pending.keys) { box.confirm(key, at: since + 60) }
    enqueue("g", after: 86_399)
    check(box.pending.isEmpty, "no early reset of the rolling 24-hour limit")
    box.enqueue(.toolBroken, downloadCause: nil, at: since + 86_400, message: "tool")
    box.save(to: defaults)
    box = DiagnosticReporter.Outbox(from: defaults)
    enqueue("a", after: 86_400)
    enqueue("g", after: 86_400)
    enqueue("h", after: 86_400)
    check(Set(box.pending.values) == ["tool", "g"], "one slot freed, same incident stays deduplicated after quota expiry")
}

func testRapidRestart() throws {
    let suite = "Scorpena.tests.crash." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let dir = AppSupport.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func run(_ pid: Int, _ version: String = "4.0") -> DiagnosticReporter.ReleaseLaunch {
        .init(pid: pid, since: since + Double(pid - 1234), version: version)
    }
    var formatted = [String]()
    func scan(_ final: Bool = false) {
        DiagnosticReporter.checkCrashes(in: dir, defaults: defaults, final: final) { crash, version in
            let text = version + " " + crash.details
            formatted.append(text)
            return text
        }
    }
    func write(_ n: Int, _ data: Data) throws {
        try data.write(to: dir.appendingPathComponent("VideoDownloader-\(n).ips"))
    }
    check(DiagnosticReporter.crashCheckDelays == [0, 10, 60], "immediate, 10-second and one-minute scans")
    defaults.set(try JSONEncoder().encode(launch), forKey: "diagnosticLastReleaseLaunch")
    check(DiagnosticReporter.recordLaunch(run(1235), in: defaults), "migrate a single stored launch")
    try write(1, Data("incomplete".utf8))
    scan()
    check(formatted.isEmpty, "a partial file can be retried later")
    check(DiagnosticReporter.recordLaunch(run(1236, "4.1"), in: defaults), "keep unchecked PIDs after restart")
    try write(1, ips("One.run()", metadata: ["incident_id": "first"]))
    scan()
    check(formatted.count == 1 && formatted.first?.hasPrefix("4.0 ") == true && formatted.first?.contains("One.run()") == true,
          "the delayed incident keeps its own version after rapid relaunch and update")
    try write(2, ips("Two.run()", report: ["pid": 1235, "incident": "second"]))
    scan()
    scan(true)
    check(formatted.count == 2 && DiagnosticReporter.Outbox(from: defaults).pending.count == 2,
          "both incidents retained exactly once through all scans")
    _ = DiagnosticReporter.recordLaunch(run(1237), in: defaults)
    scan(true)
    try write(3, ips("Late.run()", metadata: ["app_version": "4.1"], report: [
        "bundleInfo": ["CFBundleIdentifier": release, "CFBundleShortVersionString": "4.1"], "pid": 1236]))
    _ = DiagnosticReporter.recordLaunch(run(1238), in: defaults)
    scan()
    check(formatted.count == 2, "previously exhausted launches are no longer checked")
    defaults.set(false, forKey: DiagnosticReporter.enabledKey)
    try write(4, ips("Private.run()", report: ["pid": 1237]))
    scan()
    defaults.set(true, forKey: DiagnosticReporter.enabledKey)
    check(!DiagnosticReporter.recordLaunch(run(1239), in: defaults) && formatted.count == 2,
          "opting out during the wait discards the launch history")
}

try testFilter()
testOutbox(combined: false)
testOutbox(combined: true)
testCrashLimit()
try testRapidRestart()
if failed { exit(1) }
print("ALL OK")
