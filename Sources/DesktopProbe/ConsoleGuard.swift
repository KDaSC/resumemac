import AppKit

struct ConsoleEvidence {
    var onConsole: Bool?
    var loginDone: Bool?
    var sameUser: Bool?
    var locked: Bool?
    var awake: Bool?
    var focused: Bool?

    // NSNumber(1) can bridge to Bool. Require an actual CFBoolean for session and AX flags.
    static func flag(_ value:Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    static func read(_ session:[String:Any], user:uid_t, awake:Bool?,
                     focus:() throws -> Bool?) throws -> ConsoleEvidence {
        let lockFlag = session["CGSSessionScreenIsLocked"]
        let locked = flag(lockFlag)
        // An unlocked session can omit this key. A present but invalid key is inconclusive.
        guard lockFlag == nil || locked != nil else { throw Report.unknown("锁屏标志格式异常") }
        guard let id = session[kCGSessionUserIDKey] as? NSNumber, CFGetTypeID(id) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(id), let owner = id as? uid_t else {
            throw Report.unknown("控制台用户标识不可读")
        }
        var result = ConsoleEvidence(onConsole:flag(session[kCGSessionOnConsoleKey]),
                                     loginDone:flag(session[kCGSessionLoginDoneKey]),
                                     sameUser:owner == user,locked:locked,awake:awake,focused:nil)
        if locked != true, result.onConsole == true, result.loginDone == true,
           result.sameUser == true, awake == true {
            result.focused = try focus()
        }
        return result
    }

    static func allAwake(_ ids:[CGDirectDisplayID], main:CGDirectDisplayID,
                         check:(CGDirectDisplayID) -> Bool) -> Bool? {
        guard ids.contains(main), !ids.contains(kCGNullDirectDisplay),
              Set(ids).count == ids.count else { return nil }
        return ids.allSatisfy(check)
    }

    func validateSession() throws {
        if locked == true { throw Report.paused("屏幕已锁定") }
        if onConsole == false || loginDone == false || sameUser == false {
            throw Report.paused("当前用户不在已登录的本机控制台")
        }
        if awake == false { throw Report.paused("显示器休眠或不可用") }
        guard onConsole == true, loginDone == true, sameUser == true,
              awake == true else {
            throw Report.unknown("无法确认控制台或显示器")
        }
    }

    func validate() throws {
        try validateSession()
        guard let focused else { throw Report.unknown("无法确认系统前台焦点") }
        if !focused { throw Report.paused("系统前台焦点已离开原客户端") }
    }
}

// One lifetime per sample, never reset by a wake or a return to the console.
package final class ConsoleGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var invalid = false
    private var boundPID: pid_t?
    private var observers = [(NotificationCenter,NSObjectProtocol)]()
    private let idleSeconds: @Sendable () -> TimeInterval
    private let foregroundPID: (@Sendable () -> pid_t?)?
    private let started = Date()
    private let uptime = ProcessInfo.processInfo.systemUptime

    package convenience init() {
        self.init(center:NSWorkspace.shared.notificationCenter,screenCenter:DistributedNotificationCenter.default(),
                  appCenter:.default,foregroundPID:{
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app.bundleIdentifier == "com.openai.codex", app.processIdentifier > 0 else { return nil }
            return app.processIdentifier
        })
    }

    init(center:NotificationCenter, screenCenter:NotificationCenter? = nil,
         appCenter:NotificationCenter? = nil, countdownOnly:Bool = false,
         foregroundPID:(@Sendable () -> pid_t?)? = nil,
         idleSeconds:@escaping @Sendable () -> TimeInterval = { Activity.idleSeconds }) {
        self.idleSeconds = idleSeconds
        self.foregroundPID = foregroundPID
        var changes = [NSWorkspace.willSleepNotification,NSWorkspace.didWakeNotification,
                       NSWorkspace.screensDidSleepNotification,NSWorkspace.screensDidWakeNotification,
                       NSWorkspace.sessionDidResignActiveNotification,NSWorkspace.sessionDidBecomeActiveNotification]
        if !countdownOnly {
            changes += [NSWorkspace.activeSpaceDidChangeNotification,NSWorkspace.didDeactivateApplicationNotification,
                        NSWorkspace.didActivateApplicationNotification]
        }
        observe(center,changes)
        observe(appCenter ?? center,[NSApplication.didChangeScreenParametersNotification])
        // Supplemental stop signals only. Their absence never establishes an unlocked session.
        observe(screenCenter ?? center,[.init("com.apple.screenIsLocked"),.init("com.apple.screenIsUnlocked")])
        // Bind the frontmost client before the first RPC, without touching AX.
        boundPID = foregroundPID?()
    }
    private func observe(_ center:NotificationCenter, _ changes:[Notification.Name]) {
        for name in changes {
            let token = center.addObserver(forName:name,object:nil,queue:nil) { [weak self] _ in
                self?.invalidate()
            }
            observers.append((center,token))
        }
    }
    deinit { for (center,observer) in observers { center.removeObserver(observer) } }

    private func invalidate() { lock.withLock { invalid = true } }

    static func checkSession(session:() -> [String:Any]? = { CGSessionCopyCurrentDictionary() as? [String:Any] },
                             awake:() -> Bool? = displaysAwake) throws {
        guard let snapshot = session() else { throw Report.unknown("控制台会话不可读") }
        let evidence = try ConsoleEvidence.read(snapshot,user:getuid(),awake:awake(),focus:{ nil })
        try evidence.validateSession()
    }

    // The countdown allows changing windows. It cannot issue a desktop sample.
    package static func watchCountdown() -> () throws -> Void {
        watchCountdown(center:NSWorkspace.shared.notificationCenter,
                       screenCenter:DistributedNotificationCenter.default(),appCenter:.default,
                       session:{ CGSessionCopyCurrentDictionary() as? [String:Any] },
                       awake:displaysAwake)
    }

    static func watchCountdown(center:NotificationCenter, screenCenter:NotificationCenter? = nil,
                               appCenter:NotificationCenter? = nil, session:@escaping () -> [String:Any]?,
                               awake:@escaping () -> Bool?) -> () throws -> Void {
        let watch = ConsoleGuard(center:center,screenCenter:screenCenter,appCenter:appCenter,countdownOnly:true)
        return {
            do {
                try checkSession(session:session,awake:awake)
                guard !watch.lock.withLock({ watch.invalid }) else {
                    throw Report.paused("倒计时期间发生锁屏、唤醒或会话变化，请重新诊断")
                }
            } catch {
                watch.invalidate()
                throw error
            }
        }
    }

    package func uninterrupted() throws {
        let idle = idleSeconds()
        let current = foregroundPID?()
        lock.lock(); defer { lock.unlock() }
        let elapsed = ProcessInfo.processInfo.systemUptime - uptime
        guard !invalid, abs(Date().timeIntervalSince(started) - elapsed) < 0.3 else {
            invalid = true
            throw Report.paused("采样已失效，请重新核对锁屏、唤醒、前台和会话状态")
        }
        guard Activity.quiet(idle:idle,elapsed:elapsed) else {
            invalid = true
            throw Report.paused("采样前或采样期间检测到用户活动")
        }
        if foregroundPID != nil, current == nil || current != boundPID {
            invalid = true
            throw Report.paused("检查开始时客户端不在前台或前台进程已变化")
        }
    }

    private static func displaysAwake() -> Bool? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0,nil,&count) == .success, count > 0 else { return nil }
        // One extra slot detects a display connecting between the two queries.
        let expected = count
        guard expected < UInt32.max else { return nil }
        var ids = [CGDirectDisplayID](repeating:0,count:Int(expected)+1)
        guard CGGetOnlineDisplayList(expected+1,&ids,&count) == .success, count == expected else { return nil }
        ids.removeLast()
        return ConsoleEvidence.allAwake(ids,main:CGMainDisplayID()) {
            CGDisplayIsOnline($0) != 0 && CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0
        }
    }

    package func verify(pid:pid_t) throws {
        try verify(pid:pid) {
            guard let session = CGSessionCopyCurrentDictionary() as? [String:Any] else {
                throw Report.unknown("控制台会话不可读")
            }
            return try ConsoleEvidence.read(session,user:getuid(),awake:Self.displaysAwake()) {
                guard AXIsProcessTrusted() else { throw Report.unknown("无法核对系统 AX 焦点，未请求权限") }
                let front = try element(AXUIElementCreateSystemWide(),kAXFocusedApplicationAttribute)
                var owner: pid_t = 0
                guard AXUIElementGetPid(front,&owner) == .success, owner > 0,
                      let active = ConsoleEvidence.flag(value(front,kAXFrontmostAttribute)),
                      let current = NSWorkspace.shared.frontmostApplication else {
                    throw Report.unknown("无法确认前台应用身份")
                }
                return active && current.processIdentifier == pid && owner == pid &&
                    current.bundleIdentifier == "com.openai.codex"
            }
        }
    }

    func verify(pid:pid_t, sample:() throws -> ConsoleEvidence) throws {
        do {
            try uninterrupted()
            try lock.withLock {
                guard pid > 0, boundPID == nil || boundPID == pid else { throw Report.paused("前台进程已变化") }
                boundPID = pid
            }
            try sample().validate()
            try uninterrupted()
        } catch {
            invalidate()
            throw error
        }
    }
}
