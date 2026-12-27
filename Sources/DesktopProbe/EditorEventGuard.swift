import AppKit

// Once a callback, timeout or close has invalidated this sample, a later
// matching snapshot cannot make it valid again.
final class EditorEventState: @unchecked Sendable {
    private let lock = NSLock()
    private var stop: Report?
    private var closed = false

    func changed() {
        lock.withLock { stop = stop ?? .paused("核对期间输入内容或选区发生变化") }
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
    private let field: AXUIElement
    private var names: [String] = []

    init(pid: pid_t, field: AXUIElement) throws {
        var owner: pid_t = 0
        guard pid > 0, AXUIElementGetPid(field,&owner) == .success, pid == owner,
              value(field,kAXRoleAttribute) as? String == kAXTextAreaRole else {
            throw Report.unknown("无法绑定原进程的输入框")
        }
        var created: AXObserver?
        guard AXObserverCreate(pid, { observer,_,_,_ in
            EditorCallbacks.shared[observer]?.changed()
        }, &created) == .success, let created else {
            throw Report.unknown("无法创建输入框变化监听")
        }
        observer = created
        self.field = field
        EditorCallbacks.shared[observer] = state
        CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
        for name in [kAXValueChangedNotification,kAXSelectedTextChangedNotification] {
            let result = AXObserverAddNotification(observer,field,name as CFString,nil)
            guard result == .success else {
                close()
                throw Report.unknown("输入框无法监听 \(name)（\(result.rawValue)）")
            }
            names.append(name)
        }
    }

    private var listening: Bool {
        let source = AXObserverGetRunLoopSource(observer)
        return names.count == 2 && EditorCallbacks.shared[observer] === state &&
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
        for name in names { AXObserverRemoveNotification(observer,field,name as CFString) }
    }

    deinit { close() }
}
