import AppKit
import ApplicationServices
import CodexWire
import ResumeCore

struct Stop: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = reason }
}

struct Snapshot {
    let window: AXUIElement
    let field: AXUIElement
    let text: String
    let revision: String
}

protocol SendAdapter {
    associatedtype State
    associatedtype PressTarget
    func inspect() throws -> State
    func verify() throws
    func stable(_ old: State) throws
    func isEmpty(_ snapshot: State) -> Bool
    func writeContinue(_ snapshot: State) throws
    func sameTarget(_ old: State, _ new: State) -> Bool
    func isExactContinue(_ snapshot: State) -> Bool
    func sendButton(_ snapshot: State) throws -> PressTarget
    func inject(_ snapshot: State) throws
    func sameButton(_ old: PressTarget, _ new: PressTarget) -> Bool
    func press(_ button: PressTarget)
}

extension SendAdapter {
    func dispatch(journal: SubmissionJournal, binding: SubmissionBinding) throws {
        guard try journal.read(binding) == nil else { throw Stop("duplicate") }
        var snapshot = try inspect()
        try verify()
        try stable(snapshot)
        let token = try journal.reserve(binding).token
        let button: PressTarget
        do {
            try stable(snapshot)
            if isEmpty(snapshot) {
                try verify()
                try stable(snapshot)
                try writeContinue(snapshot)
                let filled = try inspect()
                guard sameTarget(snapshot, filled), isExactContinue(filled) else { throw Stop("readback") }
                snapshot = filled
            }
            _ = try journal.prepared(binding, token: token)
            button = try sendButton(snapshot)
            try verify()
            try stable(snapshot)
            _ = try journal.arm(binding, token: token)
            try inject(snapshot)
            try verify()
            guard sameButton(button, try sendButton(snapshot)) else { throw Stop("button") }
            try stable(snapshot)
        } catch {
            _ = try journal.finish(binding, token: token, evidence: .definitelyNotInvoked)
            throw error
        }
        // No retry, including AX timeouts. A click cannot establish delivery.
        // The AX write/readback/checks and this press still leave a final-moment
        // race: the editor or target can change between the last check and AX.
        press(button)
        _ = try journal.finish(binding, token: token, evidence: .uncertain)
    }
}

final class Sandbox {
    private let process = Process()
    private let nonce = UUID().uuidString
    private let journal: SubmissionJournal
    private let binding: SubmissionBinding
    private let rpc: RPC
    private let watch: ResumeWatch
    private let mode: String
    private let app: AXUIElement

    init(mode: String, directory: URL, timed: Bool = false) throws {
        self.mode = mode
        journal = SubmissionJournal(directory: directory)
        let task = UUID()
        setenv("ISOLATED_CHAT_ID", task.uuidString, 1)
        binding = SubmissionBinding(user: Fixture.user, workspace: Fixture.workspace,
            desktop: "isolated", task: task, interruptedTurn: Fixture.turn)
        setenv("FIXTURE_ADVANCED", mode == "advanced" ? "yes" : "no", 1)
        if timed { setenv("FIXTURE_RESET", String(Date().timeIntervalSince1970 + 3), 1) }
        else { unsetenv("FIXTURE_RESET") }
        defer { unsetenv("FIXTURE_RESET") }
        rpc = try RPC(binary: Fixture.executable, timeout: 3)
        let first = try ResumeWatch.Reading(rpc:rpc,id:task)
        watch = try ResumeWatch(id:task,initial:first)
        guard first.usage.account.userID == binding.user, first.usage.account.selectedID == binding.workspace,
              UUID(uuidString:watch.job.turn) == binding.interruptedTurn,
              (watch.due != nil) == timed else { throw Stop("fixture baseline") }
        if let due = watch.due {
            guard first.usage.exhausted.count == 2, due == first.usage.exhausted.compactMap({$0}).max()?.addingTimeInterval(60)
                else { throw Stop("wrong deadline") }
            print("blocked=2 delayAfterLastReset=60 waiting=true")
            fflush(stdout)
            try watch.waitUntilDue()
            let sample = try watch.refresh(rpc:rpc)
            print("recheckedAfterDueSeconds=\(sample.usage.sampledAt.timeIntervalSince(due)) sameTurn=true")
        }
        process.executableURL = Fixture.executable
        process.arguments = ["window", mode, nonce + " " + Fixture.user + " " + Fixture.workspace + " " + task.uuidString, directory.path]
        try process.run()
        app = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 1)
    }
    func close() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
    private func value(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard process.isRunning, AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success else { return nil }
        return v
    }
    private func element(_ key: String) throws -> AXUIElement {
        guard let v = value(app,key), CFGetTypeID(v) == AXUIElementGetTypeID() else { throw Stop(key) }
        return v as! AXUIElement
    }
    private func control(_ window: AXUIElement, _ id: String, _ role: String) throws -> AXUIElement {
        let children = value(window,kAXChildrenAttribute) as? [AXUIElement] ?? []
        let hits = children.filter { value($0,kAXIdentifierAttribute) as? String == id &&
            value($0,kAXRoleAttribute) as? String == role }
        guard hits.count == 1, let item = hits.first,
              role == kAXTextAreaRole || value(item,kAXEnabledAttribute) as? Bool == true else { throw Stop(id) }
        return item
    }
    func title() throws -> String {
        try value(element(kAXFocusedWindowAttribute),kAXTitleAttribute) as? String ?? ""
    }
    func windowMatchesTask() throws -> Bool {
        try value(element(kAXFocusedWindowAttribute),kAXIdentifierAttribute) as? String == binding.task.uuidString
    }
    func ready() throws {
        for _ in 0..<60 {
            if (try? title()) == process.arguments?[2],
               value(app,kAXFrontmostAttribute) as? Bool == true { return }
            Thread.sleep(forTimeInterval:0.05)
        }
        throw Stop("fixture not frontmost")
    }
    func inspect() throws -> Snapshot {
        let window = try element(kAXFocusedWindowAttribute)
        guard value(app,kAXFrontmostAttribute) as? Bool == true,
              value(window,kAXTitleAttribute) as? String == process.arguments?[2] else { throw Stop("window") }
        guard value(window,kAXIdentifierAttribute) as? String == binding.task.uuidString else { throw Stop("sameTitle") }
        let field = try control(window,"composer",kAXTextAreaRole)
        guard try CFEqual(element(kAXFocusedUIElementAttribute),field),
              value(field,kAXFocusedAttribute) as? Bool == true else { throw Stop("focus") }
        guard let revision = value(field,kAXHelpAttribute) as? String, revision.hasPrefix("idle-"),
              let text = value(field,kAXValueAttribute) as? String,
              value(field,kAXHelpAttribute) as? String == revision else { throw Stop("editing") }
        guard text.isEmpty || !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw Stop("spaces") }
        return Snapshot(window:window,field:field,text:text,revision:revision)
    }
    func stable(_ old: Snapshot) throws {
        let current = try inspect()
        guard CFEqual(old.window,current.window), CFEqual(old.field,current.field),
              current.text.utf8.elementsEqual(old.text.utf8), current.revision == old.revision else { throw Stop("changed") }
    }
    func verify() throws {
        do { _ = try watch.refresh(rpc:rpc) }
        catch ResumeWatch.Stop.interruption { throw Stop("advanced") }
    }
    func record() throws -> SubmissionRecord? { try journal.read(binding) }
    func isEmpty(_ snapshot: Snapshot) -> Bool { snapshot.text.isEmpty }
    func writeContinue(_ snapshot: Snapshot) throws {
        // The AX write is not transactional with the window/editor checks; the
        // editor can still change in the final moment before the click below.
        guard AXUIElementSetAttributeValue(snapshot.field,kAXValueAttribute as CFString,
                                          "继续" as CFString) == .success else { throw Stop("write") }
    }
    func sameTarget(_ old: Snapshot, _ new: Snapshot) -> Bool {
        CFEqual(old.window,new.window) && CFEqual(old.field,new.field)
    }
    func isExactContinue(_ snapshot: Snapshot) -> Bool {
        snapshot.text.utf8.elementsEqual("继续".utf8)
    }
    func sendButton(_ snapshot: Snapshot) throws -> AXUIElement {
        try control(snapshot.window,"send",kAXButtonRole)
    }
    func inject(_ snapshot: Snapshot) throws {
        if ["changed","focus","window","sameTitle"].contains(mode) {
            let inject = try control(snapshot.window,"inject",kAXButtonRole)
            guard AXUIElementPerformAction(inject,kAXPressAction as CFString) == .success else { throw Stop("inject") }
            Thread.sleep(forTimeInterval:0.15)
        }
    }
    func sameButton(_ old: AXUIElement, _ new: AXUIElement) -> Bool { CFEqual(old,new) }
    func press(_ button: AXUIElement) {
        _ = AXUIElementPerformAction(button,kAXPressAction as CFString)
    }
}

extension Sandbox: SendAdapter {
    func attempt() throws { try dispatch(journal: journal, binding: binding) }
}
