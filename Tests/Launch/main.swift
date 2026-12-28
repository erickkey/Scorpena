import AppKit

guard !AppSupport.isReal else { fatalError("Run via Scripts/test.sh") }
let root = AppSupport.folder
func mark(_ name: String) throws { try Data().write(to: root.appendingPathComponent(name)) }
func marked(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
func wait(_ seconds: TimeInterval = 10, for condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}
func check(_ value: Bool, _ label: String) {
    print(value ? "ok   " : "FAIL ", label)
    if !value { exit(1) }
}

// Each worker has its own process and main queue. A barrier makes all launches compete.
if CommandLine.arguments.contains("--worker") {
    try mark("ready-\(getpid())")
    guard wait(for: { marked("start") }) else { exit(2) }
    guard let owner = try SingleInstance.acquire(in: root, background: SingleInstance.isBackground(),
                                                 onReopen: { try? mark("shown") }) else { exit(0) }
    if CommandLine.arguments.contains("--once") { exit(3) }
    try mark("owner-\(getpid())")
    withExtendedLifetime(owner) {
        guard wait(20, for: { marked("crash") }) else { exit(2) }
        // Simulate abnormal termination of this test worker only, with no cleanup callback.
        raise(SIGKILL)
    }
    exit(2)
}

func worker(_ args: String...) throws -> Process {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--worker"] + args
    try child.run()
    return child
}

let workers = try (0..<6).map { _ in try worker("--autostart") }
check(wait { workers.allSatisfy { marked("ready-\($0.processIdentifier)") } }, "all launches reached the barrier")
try mark("start")
check(wait { workers.allSatisfy { marked("owner-\($0.processIdentifier)") || !$0.isRunning } },
      "concurrent launches finish arbitration")
let owners = workers.filter { $0.isRunning }
check(owners.count == 1 && workers.allSatisfy { $0.isRunning || $0.terminationStatus == 0 },
      "only one process may operate on the queue")
let independent = try SingleInstance.acquire(in: root.appendingPathComponent("test"), background: false) {
    try? mark("wrong-window")
}
check(independent != nil, "independent test data allows a second instance")
let quiet = try worker("--once", "--autostart")
quiet.waitUntilExit()
check(quiet.terminationStatus == 0 && !wait(0.25) { marked("shown") }, "autostart leaves the existing window alone")
for _ in 0..<2 {
    let manual = try worker("--once")
    manual.waitUntilExit()
    check(manual.terminationStatus == 0 && wait { marked("shown") }, "manual launch reopens the existing window")
    try FileManager.default.removeItem(at: root.appendingPathComponent("shown"))
}
check(!marked("wrong-window"), "manual launch does not reopen a different test copy")
try mark("crash")
owners[0].waitUntilExit()
check(owners[0].terminationReason == .uncaughtSignal, "the owner exited without cleanup")
let replacement = try worker("--once")
replacement.waitUntilExit()
check(replacement.terminationStatus == 3, "the next launch takes ownership after a crash")
let finalOwner = try SingleInstance.acquire(in: root, background: true) { try? mark("early-open") }
check(finalOwner != nil, "the next launch takes ownership after normal exit")
// Keep the main queue busy until a manual request has already been sent.
let early = try worker("--once")
early.waitUntilExit()
withExtendedLifetime(finalOwner) {
    check(early.terminationStatus == 0 && wait { marked("early-open") },
          "a manual request during automatic startup reaches the owner")
}

let reopen = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
                                   targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                   transactionID: AETransactionID(kAnyTransactionID))
check(!SingleInstance.isBackground(arguments: [], event: reopen), "ordinary reopen shows the window")
reopen.setParam(.init(boolean: false), forKeyword: AEKeyword(kAEApplicationActivationExpected))
check(SingleInstance.isBackground(arguments: [], event: reopen), "background reopen does not activate the window")
reopen.setParam(.init(boolean: true), forKeyword: AEKeyword(kAEApplicationActivationExpected))
check(!SingleInstance.isBackground(arguments: [], event: reopen), "foreground reopen activates the window")
reopen.setParam(.init(enumCode: OSType(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))
check(SingleInstance.isBackground(arguments: [], event: reopen), "a login item stays quiet")
let service = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                    targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                    transactionID: AETransactionID(kAnyTransactionID))
service.setParam(.init(boolean: true), forKeyword: AEKeyword(keyAELaunchedAsServiceItem))
check(SingleInstance.isBackground(arguments: [], event: service), "a service request stays quiet")
check(!SingleInstance.isBackground(arguments: ["Scorpena", "--scorpena-install", UUID().uuidString]),
      "the update helper launches the foreground app")
