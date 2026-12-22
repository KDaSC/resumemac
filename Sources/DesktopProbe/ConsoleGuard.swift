import AppKit

struct ConsoleEvidence {
    var onConsole: Bool?
    var loginDone: Bool?
    var sameUser: Bool?
    var locked: Bool?
    var awake: Bool?
    var focused: Bool?

    func validate() throws {
        if locked == true { throw Report.paused("屏幕已锁定") }
        if onConsole == false || loginDone == false || sameUser == false {
            throw Report.paused("当前用户不在已登录的本机控制台")
        }
        if awake == false { throw Report.paused("显示器休眠或不可用") }
        if focused == false { throw Report.paused("系统前台焦点已离开原客户端") }
        guard onConsole == true, loginDone == true, sameUser == true,
              awake == true, focused == true else {
            throw Report.unknown("无法确认控制台、显示器或系统前台焦点")
        }
    }
}

// One lifetime per sample, never reset by a wake or a return to the console.
package final class ConsoleGuard: @unchecked Sendable {
    private let center: NotificationCenter
    private let lock = NSLock()
    private var invalid = false
    private var observers = [NSObjectProtocol]()
    private let started = Date()
    private let uptime = ProcessInfo.processInfo.systemUptime

    package convenience init() { self.init(center:NSWorkspace.shared.notificationCenter) }

    init(center:NotificationCenter) {
        self.center = center
        let changes = [NSWorkspace.willSleepNotification,NSWorkspace.didWakeNotification,
                       NSWorkspace.screensDidSleepNotification,NSWorkspace.screensDidWakeNotification,
                       NSWorkspace.sessionDidResignActiveNotification,NSWorkspace.sessionDidBecomeActiveNotification]
        for change in changes {
            observers.append(center.addObserver(forName:change,object:nil,queue:nil) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.invalid = true
                self.lock.unlock()
            })
        }
    }
    deinit { for observer in observers { center.removeObserver(observer) } }

    package func uninterrupted() throws {
        lock.lock(); defer { lock.unlock() }
        let elapsed = ProcessInfo.processInfo.systemUptime - uptime
        guard !invalid, abs(Date().timeIntervalSince(started) - elapsed) < 0.3 else {
            throw Report.paused("采样期间发生睡眠、唤醒、会话切换或时钟变化")
        }
    }

    private func displaysAwake() -> Bool? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0,nil,&count) == .success, count > 0 else { return nil }
        let capacity = count
        var ids = [CGDirectDisplayID](repeating:0,count:Int(count))
        guard CGGetOnlineDisplayList(capacity,&ids,&count) == .success, count == capacity,
              ids.contains(CGMainDisplayID()) else { return nil }
        return ids.allSatisfy {
            $0 != kCGNullDirectDisplay && CGDisplayIsOnline($0) != 0 &&
            CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0
        }
    }

    package func verify(pid:pid_t) throws {
        try uninterrupted()
        guard let d = CGSessionCopyCurrentDictionary() as? [String:Any] else {
            throw Report.unknown("控制台会话不可读")
        }
        let lockKey = "CGSSessionScreenIsLocked"
        let locked = d[lockKey] as? Bool
        guard d[lockKey] == nil || locked != nil else { throw Report.unknown("锁屏标志格式异常") }
        var evidence = ConsoleEvidence(onConsole:d[kCGSessionOnConsoleKey] as? Bool,
            loginDone:d[kCGSessionLoginDoneKey] as? Bool,
            sameUser:(d[kCGSessionUserIDKey] as? UInt32).map { $0 == getuid() },
            locked:locked,awake:displaysAwake(),focused:nil)
        if locked == true || evidence.onConsole != true || evidence.sameUser != true ||
            evidence.loginDone != true || evidence.awake != true { try evidence.validate() }
        guard AXIsProcessTrusted() else { throw Report.unknown("无法核对系统 AX 焦点，未请求权限") }
        let front = try element(AXUIElementCreateSystemWide(),kAXFocusedApplicationAttribute)
        var owner: pid_t = 0
        guard AXUIElementGetPid(front,&owner) == .success, owner > 0,
              let active = value(front,kAXFrontmostAttribute) as? Bool,
              let current = NSWorkspace.shared.frontmostApplication else {
            throw Report.unknown("无法确认前台应用身份")
        }
        evidence.focused = active && current.processIdentifier == pid && owner == pid &&
            current.bundleIdentifier == "com.openai.codex"
        try evidence.validate()
        try uninterrupted()
    }
}
