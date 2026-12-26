import AppKit
import Carbon
import ApplicationServices
import CodexWire
import DesktopProbe

final class GuardSession: @unchecked Sendable {
    private let console = ConsoleGuard()
    private let start = Date()
    private let uptime = ProcessInfo.processInfo.systemUptime
    private let lock = NSLock()
    private var invalid = false
    private var tokens = [NSObjectProtocol]()
    let pid: pid_t
    private var observer: AXObserver?
    private var sourceToken: NSObjectProtocol?
    private let center = NSWorkspace.shared.notificationCenter

    init() throws {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == "com.openai.codex",
              let url = front.bundleURL, url.path == "/Applications/ChatGPT.app",
              Bundle(url:url)?.object(forInfoDictionaryKey:"CFBundleVersion") as? String == "46709"
        else { throw Halt.build }
        pid = front.processIdentifier
        try console.verify(pid:pid)
        for event in [NSWorkspace.didActivateApplicationNotification,NSWorkspace.willSleepNotification,
                      NSWorkspace.didWakeNotification,NSWorkspace.sessionDidResignActiveNotification] {
            tokens.append(center.addObserver(forName:event,object:nil,queue:nil) { [weak self] _ in
                self?.stop()
            })
        }
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { throw Halt.desktop }
        let ax = AXUIElementCreateApplication(pid)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax,kAXRoleAttribute as CFString,&role) == .success,
              role as? String == kAXApplicationRole else { throw Halt.desktop }
        var ref: AXObserver?
        guard AXObserverCreate(pid, { _,_,_,context in
            if let context { Unmanaged<GuardSession>.fromOpaque(context).takeUnretainedValue().stop() }
        }, &ref) == .success, let ref else { throw Halt.desktop }
        observer = ref
        for key in [kAXFocusedWindowChangedNotification,kAXFocusedUIElementChangedNotification] {
            guard AXObserverAddNotification(ref,ax,key as CFString,Unmanaged.passUnretained(self).toOpaque()) == .success
            else { throw Halt.desktop }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(ref),.commonModes)
        sourceToken = DistributedNotificationCenter.default().addObserver(
            forName:Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object:nil,queue:nil) { [weak self] _ in self?.stop() }
        try verify()
    }
    deinit {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes) }
        if let sourceToken { DistributedNotificationCenter.default().removeObserver(sourceToken) }
        for token in tokens { center.removeObserver(token) }
    }
    private func stop() { lock.lock(); invalid = true; lock.unlock() }
    func verify() throws {
        try console.verify(pid:pid)
        let elapsed = ProcessInfo.processInfo.systemUptime - uptime
        guard elapsed < 30, abs(Date().timeIntervalSince(start) - elapsed) < 0.3,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              WindowObservation.abcSelected(),
              CGEventSource.flagsState(.combinedSessionState).intersection([.maskShift,.maskControl,.maskCommand,.maskAlternate,.maskAlphaShift]).isEmpty,
              [CGEventType.keyDown,.keyUp,.flagsChanged,.mouseMoved,.leftMouseDown,.leftMouseUp,
               .rightMouseDown,.rightMouseUp,.otherMouseDown,.leftMouseDragged,.scrollWheel].allSatisfy({
                    CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0) > elapsed + 8
              }) else { throw Halt.activity }
        // The ABC input-source read can wait for the main thread.
        try console.verify(pid:pid)
        lock.lock(); defer { lock.unlock() }
        guard !invalid else { throw Halt.activity }
    }
}

struct Checks {
    let rpc: RPC
    let trial: Trial
    let supplied: String
    let session: GuardSession

    func snapshot(previous:Account?) throws -> Usage {
        try session.verify()
        let usage = try rpc.usage()
        try Trial.match(usage,supplied,previous)
        let job = try rpc.selectedJob(Trial.id)
        guard job.id == Trial.id, job.title == trial.title, job.phase == "completed",
              job.turn == Trial.base, !job.modelBlocked else { throw Halt.baseline }
        try trial.check(rpc.thread(Trial.id))
        guard try rpc.account() == usage.account else { throw Halt.account }
        try session.verify()
        guard usage.allowed else { throw Halt.expired }
        return usage
    }

    func run(_ ledger:Ledger) throws {
        try ledger.unused()
        let view = try WindowObservation(id:Trial.id,title:trial.title,marker:trial.marker,pid:session.pid)
        let first = try snapshot(previous:nil)
        try view.confirmEmpty()
        Thread.sleep(forTimeInterval:0.4)
        let latest = try snapshot(previous:first.account)
        try view.confirmEmpty()
        try session.verify()
        guard latest.allowed else { throw Halt.expired }
        guard trial.execute else {
            print("preview=matched baseline=completed empty=observed writes=0 presses=0")
            return
        }
        try ledger.reserve()
        print("reserved=true")
        try view.confirmEmpty()
        try session.verify()
        guard latest.allowed else { throw Halt.expired }
        try view.lastRead(filled:false)
        try session.verify()
        guard latest.allowed else { throw Halt.expired }
        let writeResult = AXUIElementSetAttributeValue(view.field,kAXValueAttribute as CFString,
                                                       Trial.text as CFString)
        print("writeAttempt=1 axReturnedSuccess=\(writeResult == .success)")
        fflush(stdout)
        guard writeResult == .success else { throw Halt.write }
        // Allow one DOM render, never repeat the write.
        for _ in 0..<4 {
            Thread.sleep(forTimeInterval:0.1)
            try view.verify()
            try session.verify()
            guard latest.allowed else { throw Halt.expired }
        }
        _ = try view.confirmFilled()
        Thread.sleep(forTimeInterval:0.4)
        let final = try snapshot(previous:first.account)
        _ = try view.confirmFilled()
        try ledger.mark(.invocationPossible)
        let button = try view.confirmFilled()
        try session.verify()
        guard final.allowed else { throw Halt.expired }
        try view.lastRead(filled:true)
        try session.verify()
        guard final.allowed else { throw Halt.expired }
        // No AX action can atomically compare the server turn and UI before dispatch.
        let result = AXUIElementPerformAction(button,kAXPressAction as CFString)
        do { try ledger.mark(.unknown) }
        catch { print("journal=invocationPossible result=unknown") }
        print("pressAttempt=1 axReturnedSuccess=\(result == .success) attribution=unknown")
        fflush(stdout)
        for _ in 0..<3 {
            Thread.sleep(forTimeInterval:0.65)
            try session.verify()
            guard try rpc.account() == first.account else { throw Halt.account }
            let t = try rpc.thread(Trial.id)
            guard t["name"] as? String == trial.title, try rpc.account() == first.account else { throw Halt.unknown }
            print(Trial.observation(t))
        }
    }
}

@main enum Run {
    // Public snapshot: no private target, no live trial, even with --execute-once.
    static func main() {
        print("WindowTrial disabled in the public snapshot. No client access or submission.")
        exit(1)
    }

    private static func localTrial() {
        do {
            let trial = try Trial(Array(CommandLine.arguments.dropFirst()))
            guard isatty(STDIN_FILENO) == 0, let supplied = readLine(), !supplied.isEmpty,
                  supplied.utf8.count <= 256, !supplied.contains(where: { $0.isWhitespace }) else { throw Halt.account }
            let ledger = try Ledger.fixed()
            try ledger.unused()
            let session = try GuardSession()
            let cli = URL(fileURLWithPath:"/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
            DispatchQueue.global().async {
                do {
                    let checks = try Checks(rpc:RPC(binary:cli,timeout:4),trial:trial,supplied:supplied,session:session)
                    try checks.run(ledger)
                    exit(0)
                } catch { fail(error) }
            }
            RunLoop.main.run()
            exit(1)
        } catch { fail(error) }
    }
    static func fail(_ error:Error) -> Never {
        if let report = error as? Report { print(report.message) }
        else { print("stop=\((error as? Halt ?? .unknown).rawValue)") }
        exit(1)
    }
}
