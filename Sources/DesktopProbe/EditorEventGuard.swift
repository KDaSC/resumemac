import AppKit
import Carbon

// Once a callback, timeout or close has invalidated this sample, a later
// matching snapshot cannot make it valid again.
final class EditorEventState: @unchecked Sendable {
    static let inputSourceChanged = kTISNotifySelectedKeyboardInputSourceChanged as String
    private let lock = NSLock()
    private var stop: Report?
    private var closed = false

    func changed(_ notification: String = kAXValueChangedNotification) {
        let reason: String
        switch notification {
        case kAXValueChangedNotification,kAXSelectedTextChangedNotification:
            reason = "核对期间输入内容或选区发生变化"
        case kAXFocusedWindowChangedNotification,kAXFocusedUIElementChangedNotification,kAXMainWindowChangedNotification:
            reason = "核对期间窗口或输入焦点曾发生变化"
        case Self.inputSourceChanged:
            reason = "核对期间输入源曾发生变化"
        default:
            reason = "核对期间页面、标题或控件曾发生变化"
        }
        lock.withLock { stop = stop ?? .paused(reason) }
    }

    func verify(deliver: () -> Bool) throws {
        if let failure = lock.withLock({ stop }) { throw failure }
        try verifyNow(active:deliver())
    }

    func verifyNow(active: Bool) throws {
        try Task.checkCancellation()
        try lock.withLock {
            if !active { stop = stop ?? .unknown("无法确认输入框变化监听仍然有效") }
            if let stop { throw stop }
        }
    }

    func close() -> Bool {
        lock.withLock {
            guard !closed else { return false }
            closed = true
            stop = stop ?? .unknown("输入框变化监听已结束")
            return true
        }
    }
}

// Never pass an unretained pointer to AX. An in-flight callback either retains
// the state while reporting a change or sees that the observer was removed.
private final class EditorCallbacks: @unchecked Sendable {
    static let shared = EditorCallbacks()
    private let lock = NSLock()
    private var states = [ObjectIdentifier: EditorEventState]()
    subscript(observer: AXObserver) -> EditorEventState? {
        get { lock.withLock { states[ObjectIdentifier(observer)] } }
        set { lock.withLock { states[ObjectIdentifier(observer)] = newValue } }
    }
}

final class EditorEventGuard {
    private let state = EditorEventState()
    private let observer: AXObserver
    private let expectedCount: Int
    private var registrations: [(AXUIElement,String)] = []
    private var inputObserver: NSObjectProtocol?

    init(pid: pid_t, field: AXUIElement, context: WindowControls? = nil) throws {
        var owner: pid_t = 0
        guard pid > 0, AXUIElementGetPid(field,&owner) == .success, pid == owner,
              value(field,kAXRoleAttribute) as? String == kAXTextAreaRole else {
            throw Report.unknown("无法绑定原进程的输入框")
        }
        var requests: [(AXUIElement,[String])] = [(field,[kAXValueChangedNotification,kAXSelectedTextChangedNotification])]
        // The clipboard diagnostic deliberately opens a menu and has its own
        // focus checks. Only the passive path should watch these transitions.
        if let context {
            guard CFEqual(field,context.field) else { throw Report.unknown("输入框绑定不一致") }
            requests += [
                (AXUIElementCreateApplication(pid),[kAXFocusedWindowChangedNotification,
                                                    kAXFocusedUIElementChangedNotification,kAXMainWindowChangedNotification]),
                (context.header,[kAXTitleChangedNotification,kAXUIElementDestroyedNotification]),
                (context.webArea,[kAXTitleChangedNotification,"AXLoadComplete",kAXUIElementDestroyedNotification]),
                (field,[kAXUIElementDestroyedNotification])
            ]
        }
        expectedCount = requests.reduce(0) { $0 + $1.1.count }
        var created: AXObserver?
        guard AXObserverCreate(pid, { observer,_,name,_ in
            EditorCallbacks.shared[observer]?.changed(name as String)
        }, &created) == .success, let created else {
            throw Report.unknown("无法创建输入框变化监听")
        }
        observer = created
        EditorCallbacks.shared[observer] = state
        CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
        if context != nil {
            let source = Notification.Name(EditorEventState.inputSourceChanged)
            inputObserver = DistributedNotificationCenter.default().addObserver(
                forName:source,object:nil,queue:nil) { [weak state] _ in state?.changed(source.rawValue) }
        }
        for (target,names) in requests {
            guard AXUIElementGetPid(target,&owner) == .success, owner == pid else {
                close()
                throw Report.unknown("界面控件进程不一致")
            }
            for name in names {
                let result = AXObserverAddNotification(observer,target,name as CFString,nil)
                guard result == .success else {
                    close()
                    throw Report.unknown("无法监听 \(name)（\(result.rawValue)）")
                }
                registrations.append((target,name))
            }
        }
    }

    private var listening: Bool {
        let source = AXObserverGetRunLoopSource(observer)
        return registrations.count == expectedCount && EditorCallbacks.shared[observer] === state &&
            CFRunLoopSourceIsValid(source) &&
            CFRunLoopContainsSource(CFRunLoopGetMain(),source,.commonModes)
    }

    // Veto an already-observed change without scheduling another delivery
    // interval. A quiet observer cannot establish that editing has ended.
    func verifyNow() throws {
        try state.verifyNow(active:listening)
    }

    func verify() throws {
        try Task.checkCancellation()
        try state.verify {
            // Called on the probe worker. Allow the main run loop a delivery
            // interval, without waiting forever or synchronously re-entering it.
            guard !Thread.isMainThread, listening else { return false }
            let completed = DispatchSemaphore(value:0)
            DispatchQueue.main.async {
                DispatchQueue.main.asyncAfter(deadline:.now() + .milliseconds(30)) {
                    completed.signal()
                }
            }
            return completed.wait(timeout:.now() + .milliseconds(450)) == .success && listening
        }
        try Task.checkCancellation()
    }

    func close() {
        guard state.close() else { return }
        EditorCallbacks.shared[observer] = nil
        CFRunLoopRemoveSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
        if let inputObserver { DistributedNotificationCenter.default().removeObserver(inputObserver) }
        for (target,name) in registrations { AXObserverRemoveNotification(observer,target,name as CFString) }
    }

    deinit { close() }
}
