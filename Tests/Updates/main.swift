import Foundation

guard !AppSupport.isReal else { fatalError("Run via Scripts/test.sh") }

func check(_ value: Bool, _ label: String) {
    guard value else { print("FAIL ", label); exit(1) }
    print("ok   ", label)
}

func manifest(_ version: String) -> Data { Data("{\"version\":\"\(version)\"}".utf8) }
var state = AppVersionCheck()
let oldRequest = state.begin()
let recentRequest = state.begin()
state.finish(recentRequest, current: "3.3", data: manifest("3.5"), status: 200)
state.finish(oldRequest, current: "3.3", data: manifest("3.4"), status: 200)
check(state.newVersion == "3.5", "an older response cannot overwrite a more recent update")
let withdrawn = state.begin()
state.finish(withdrawn, current: "3.3", data: manifest("3.3.0"), status: 200)
check(state.result == .current && state.newVersion == nil, "a withdrawn update disappears")
let offline = state.begin()
state.finish(offline, current: "3.3", error: URLError(.notConnectedToInternet))
check(state.result == .offline && state.newVersion == nil, "offline is not proof of running the latest version")
for (data, status) in [(manifest("3.4"), 404), (manifest(""), 200), (manifest("3..4"), 200),
                       (manifest("3.4beta"), 200), (Data("{}".utf8), 200)] {
    let bad = state.begin()
    state.finish(bad, current: "3.3", data: data, status: status)
    check(state.result == .failed, "unusable manifest does not advertise an update")
}
let restored = state.begin()
state.finish(restored, current: "3.3", data: manifest("3.10"), status: 200)
check(state.newVersion == "3.10", "a later valid update is accepted")

@MainActor
func updateExitTests() async throws {
    let suite = "ScorpenaTest-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let pending = "pendingAppUpdateVersion"
    defaults.set("4.0", forKey: pending)
    check(UpdateChecker.pendingTarget(current: "4.0", defaults: defaults) == "4.0" &&
          defaults.string(forKey: pending) == "4.0", "the new app keeps the pending version through probation")
    check(UpdateChecker.pendingTarget(current: "3.3", defaults: defaults) == "4.0" &&
          defaults.string(forKey: pending) == nil, "the rollback can be reported exactly once")
    defaults.set("4.0", forKey: pending)
    UpdateChecker.resolvePending("3.3", defaults: defaults)
    check(defaults.string(forKey: pending) == "4.0", "stale completion cannot clear a newer update")
    UpdateChecker.resolvePending("4.0", defaults: defaults)
    check(defaults.string(forKey: pending) == nil, "successful confirmation clears the pending version")
    let active: [UpdatePanel.Phase] = [.downloading(0.5), .verifying, .installing, .finishing]
    let idle: [UpdatePanel.Phase] = [.confirm("4.0"), .downloadRunning, .finished("4.0"), .rolledBack, .failed("error")]
    for phase in active { check(phase.blocksUserExit, "exit blocked during \(phase)") }
    for phase in idle { check(!phase.blocksUserExit, "exit allowed during \(phase)") }

    let fm = FileManager.default
    let dir = AppSupport.folder
    let app = dir.appendingPathComponent("Fixture.app", isDirectory: true)
    let previous = dir.appendingPathComponent("Fixture.app.previous", isDirectory: true)
    let other = dir.appendingPathComponent("Other.app.previous", isDirectory: true)
    try fm.createDirectory(at: app, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: app) }
    check(!AppInstaller.isPendingReplacement(of: app), "ordinary launch has no pending replacement")
    try fm.createDirectory(at: other, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: other) }
    check(!AppInstaller.isPendingReplacement(of: app), "another app's backup does not block exit")
    try fm.createDirectory(at: previous, withIntermediateDirectories: false)
    check(AppInstaller.isPendingReplacement(of: app), "the previous copy marks replacement in progress")
    let log = dir.appendingPathComponent("app-update.log")
    try Data("2025-01-01T00:00:00Z installed as \(app.path), launching\n".utf8).write(to: log)
    defaults.set("4.0", forKey: pending)
    let ready = await AppInstaller.waitForReplacement(of: app)
    if ready { UpdateChecker.resolvePending("4.0", defaults: defaults) }
    check(ready && UpdateChecker.pendingTarget(current: "4.0", defaults: defaults) == nil,
          "an orphaned legacy backup cannot fail the update or block the next launch")
    AppInstaller.recoverInterruptedInstall(of: app)
    check(fm.fileExists(atPath: previous.path), "confirmation does not authorize removing an unverified legacy copy")
    try fm.removeItem(at: log)
    try fm.removeItem(at: previous)
    check(!AppInstaller.isPendingReplacement(of: app), "removing the previous copy releases exit")

    let original = LanguageSettings.shared.language
    defer { LanguageSettings.shared.language = original }
    var labels = Set<String>()
    for language in AppLanguage.allCases {
        LanguageSettings.shared.language = language
        let label = tr("Идёт обновление…")
        check(!label.isEmpty && labels.insert(label).inserted, "\(language.rawValue): localized update in progress")
    }
}
try await updateExitTests()

// No network. Use a fresh defaults suite to cover a pending report from an earlier launch.
@MainActor
func reportTests() async {
    let suite = "ScorpenaTest-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(String(repeating: "a", count: 4800), forKey: "unsentDownloadReport")
    var sent: [String] = []
    var completions: [(Bool) -> Void] = []
    let reports = ManualReports(defaults: defaults) { message, done in
        sent.append(message)
        completions.append(done)
    }
    let old = reports.retryable!
    reports.retry(old)
    reports.retry(old)
    check(sent.count == 1 && sent[0].utf16.count <= 4096, "old oversized report is retried once within the service limit")
    reports.submit(message: "A", version: "3.3", link: "https://example.invalid/" + String(repeating: "0", count: 1300),
                   log: String(repeating: "🎞", count: 3000) + "last line")
    check(sent[1].utf16.count <= 4096 && sent[1].contains("Сообщение: A") && sent[1].hasSuffix("last line"),
          "a long link and Unicode log fit with the error and the last log line")
    completions[1](false)
    try? await Task.sleep(nanoseconds: 20_000_000)
    check(reports.status == .failed, "an unconfirmed report can be retried")
    reports.beginDownload()
    completions[0](true)
    try? await Task.sleep(nanoseconds: 20_000_000)
    check(reports.status == .idle, "an old confirmation leaves the new error available")
    let first = reports.retryable!
    reports.retry(first)
    reports.submit(message: "B", version: "3.3", link: nil, log: "private-name.mov")
    check(!sent[3].contains("private-name.mov"), "local reports exclude file names")
    completions[2](true)
    try? await Task.sleep(nanoseconds: 20_000_000)
    check(reports.status == .sending, "a retry of A cannot mark B as sent")
    completions[3](true)
    try? await Task.sleep(nanoseconds: 20_000_000)
    check(reports.status == .sent(2) && reports.retryable == nil, "the current report has its own confirmation")
}
await reportTests()

// Exercise the real atomic exchange on plain directories. No user app is
// launched, no installer is downloaded and no system settings are touched.
let fm = FileManager.default
let dir = AppSupport.folder
let app = dir.appendingPathComponent("Test App.app")
let new = dir.appendingPathComponent("New App.app")
let previous = dir.appendingPathComponent("Test App.app.previous")
try fm.createDirectory(at: previous, withIntermediateDirectories: false)
defer { try? fm.removeItem(at: previous) }

func prepare(name: String) throws -> AppInstaller.Swap {
    for url in [app, new] {
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
    }
    let swap = try AppInstaller.Swap(app: app, staged: new, name: name)
    try JSONEncoder().encode(swap).write(to: swap.receipt)
    try Data().write(to: swap.marker)
    try fm.moveItem(at: new, to: swap.backup(in: dir))
    return swap
}

for scenario in ["running", "quit", "crash", "manual running", "manual quit", "manual crash", "interrupted", "before swap"] {
    for name in [app.lastPathComponent, "New Name.app"] {
        let swap = try prepare(name: name)
        let backup = swap.backup(in: dir)
        let final = dir.appendingPathComponent(name)
        let args = ["Test", "--scorpena-install", swap.attempt.uuidString]
        if scenario != "before swap" { try swap.exchange(in: dir) }
        var reopened = false
        if scenario == "interrupted" {
            let lock = AppInstaller.installerLock()!
            AppInstaller.recoverInterruptedInstall(of: final)
            check(AppInstaller.Identity(backup) == swap.installed, "an active installer keeps its rollback copy")
            try lock.close()
            check(AppInstaller.launchMarker(arguments: [], app: final) == nil,
                  "a leftover receipt alone cannot turn a manual launch into an update")
            check(AppInstaller.launchMarker(arguments: args, app: final) == nil,
                  "a stale installer argument is not an active update")
            AppInstaller.recoverInterruptedInstall(of: final)
        } else if scenario == "before swap" {
            let lock = AppInstaller.installerLock()!
            check(AppInstaller.launchMarker(arguments: [], app: app) == nil, "the old app cannot attest to the new launch")
            try lock.close()
            AppInstaller.recoverInterruptedInstall(of: app)
        } else {
            let lock = AppInstaller.installerLock()!
            let manual = scenario.hasPrefix("manual")
            let proof = AppInstaller.launchMarker(arguments: manual ? ["Test"] : args, app: final)
            check(proof != nil, "the owner alone confirms \(scenario) for \(name)")
            check(AppInstaller.launchMarker(arguments: manual ? args : ["Test"], app: final) == nil,
                  "a later launch cannot claim the owner's proof")
            if scenario.hasSuffix("quit") { AppInstaller.recordNormalExit(proof) }
            if !scenario.hasSuffix("running") { try proof?.close() }
            AppInstaller.settle(swap, in: dir) { reopened = $0.path == app.path }
            if scenario.hasSuffix("running") { try proof?.close() }
            try lock.close()
        }
        let crash = scenario.hasSuffix("crash")
        let restored = crash || scenario == "before swap"
        let live = restored ? app : final
        check(AppInstaller.Identity(live) == (restored ? swap.installed : swap.replacement) &&
              reopened == crash, "installer handles \(scenario) for \(name)")
        check(AppInstaller.launchMarker(arguments: args, app: live) == nil, "a completed attempt cannot be claimed again")
        check(![swap.receipt, swap.marker, backup].contains { fm.fileExists(atPath: $0.path) },
              "installer leaves no copy, marker or receipt after \(scenario)")
        check(fm.fileExists(atPath: previous.path), "unidentified legacy backup is not a blocker or removed")
        try fm.removeItem(at: live)
    }
}

for link in [false, true] {
    let swap = try prepare(name: app.lastPathComponent)
    let backup = swap.backup(in: dir)
    try swap.exchange(in: dir)
    try fm.moveItem(at: backup, to: new)
    if link { try fm.createSymbolicLink(at: backup, withDestinationURL: new) }
    else { try fm.createDirectory(at: backup, withIntermediateDirectories: false) }
    let lock = AppInstaller.installerLock()!
    check(AppInstaller.launchMarker(arguments: [], app: app) == nil, "a replaced backup cannot attest to a manual launch")
    try lock.close()
    AppInstaller.recoverInterruptedInstall(of: app)
    check(fm.fileExists(atPath: backup.path) && AppInstaller.Identity(new) == swap.installed,
          "cleanup leaves unrelated directories and symlinks untouched")
    for item in [backup, new, app, swap.receipt] { try fm.removeItem(at: item) }
}

let occupied = try prepare(name: previous.lastPathComponent + ".app")
let target = dir.appendingPathComponent(occupied.final)
try fm.createDirectory(at: target, withIntermediateDirectories: false)
let owner = AppInstaller.Identity(target)
check((try? occupied.exchange(in: dir)) == nil && AppInstaller.Identity(target) == owner &&
      AppInstaller.Identity(app) == occupied.installed, "a conflicting final name cannot displace either app")
occupied.finish(app: app)
for item in [app, target] { try fm.removeItem(at: item) }

// Recreate interrupted onedir swaps without a download or a real application.
// Each stub starts only with its own libraries and can fail in the final path.
func toolRecoveryTests() throws {
    let bin = dir.appendingPathComponent("Tool fixture", isDirectory: true)
    let old = bin.appendingPathComponent(".ytdlp-old", isDirectory: true)
    let fresh = bin.appendingPathComponent(".ytdlp-new", isDirectory: true)
    let executable = "yt-dlp", libraries = "_internal"
    func makePair(in folder: URL, version: String) throws {
        let libs = folder.appendingPathComponent(libraries)
        try fm.createDirectory(at: libs, withIntermediateDirectories: true)
        try Data().write(to: libs.appendingPathComponent(version))
        let file = folder.appendingPathComponent(executable)
        let script = """
        #!/bin/sh
        [ "$1" = "--version" ] && [ -f "${0%/*}/_internal/\(version)" ] || exit 1
        echo "\(version)"
        [ ! -f "${0%/*}/fail" ]
        """
        try Data(script.utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }
    func intact(_ folder: URL, _ version: String) -> Bool {
        let binary = folder.appendingPathComponent(executable)
        return fm.fileExists(atPath: folder.appendingPathComponent(libraries + "/" + version).path)
            && (try? String(contentsOf: binary, encoding: .utf8))?.contains(version) == true
    }
    let before = "2026.01.01", after = "2026.02.02"
    for count in 0...4 {
        try makePair(in: bin, version: before)
        try makePair(in: fresh, version: after)
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        for (from, to, name) in [(bin, old, executable), (bin, old, libraries),
                                 (fresh, bin, executable), (fresh, bin, libraries)].prefix(count) {
            try fm.moveItem(at: from.appendingPathComponent(name), to: to.appendingPathComponent(name))
        }
        let wanted = count == 4 ? after : before
        check(ToolAutoUpdater.recoverInterruptedSwap(in: bin) && intact(bin, wanted),
              "interruption after move \(count) leaves the correct executable with its libraries")
        check(!fm.fileExists(atPath: old.path) && !fm.fileExists(atPath: fresh.path),
              "only a confirmed working pair releases the backup")
        try fm.removeItem(at: bin)
    }
    try makePair(in: old, version: before)
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bin.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path) }
    check(!ToolAutoUpdater.recoverInterruptedSwap(in: bin) && intact(old, before),
          "a failed file move preserves the only complete backup")
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
    check(ToolAutoUpdater.recoverInterruptedSwap(in: bin) && intact(bin, before),
          "restarting recovery after a failed move reinstalls the old pair")
    try fm.removeItem(at: bin)

    try makePair(in: bin, version: after)
    try makePair(in: old, version: before)
    let fault = bin.appendingPathComponent("fail")
    try Data().write(to: fault)
    check(!ToolAutoUpdater.recoverInterruptedSwap(in: bin) && intact(old, before),
          "a version printed with a nonzero exit is not proof of a working tool")
    try fm.removeItem(at: fault)
    check(ToolAutoUpdater.recoverInterruptedSwap(in: bin) && intact(bin, before),
          "successful final verification releases the backup after a restart")
    try fm.removeItem(at: bin)

    try makePair(in: bin, version: after)
    try makePair(in: old, version: before)
    try fm.removeItem(at: bin.appendingPathComponent(libraries))
    try fm.createDirectory(at: bin.appendingPathComponent(libraries), withIntermediateDirectories: false)
    check(ToolAutoUpdater.recoverInterruptedSwap(in: bin) && intact(bin, before),
          "an empty library folder does not count as a working installation")
    try fm.removeItem(at: bin)

    try makePair(in: bin, version: after)
    try makePair(in: old, version: before)
    let stage = old.appendingPathComponent(".restore")
    try fm.createSymbolicLink(at: stage, withDestinationURL: fresh)
    check(!ToolAutoUpdater.recoverInterruptedSwap(in: bin) && intact(old, before) && intact(bin, after),
          "an unrelated link cannot redirect recovery writes")
    try fm.removeItem(at: stage)
    try fm.createDirectory(at: stage, withIntermediateDirectories: false)
    check(ToolAutoUpdater.recoverInterruptedSwap(in: bin) && intact(bin, before),
          "a pending rollback is completed even if the unwanted version now starts")
    try fm.removeItem(at: bin)
}
try toolRecoveryTests()
print("ALL OK")
