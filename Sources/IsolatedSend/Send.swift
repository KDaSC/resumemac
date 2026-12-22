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

final class Sandbox {
    private let process = Process()
    private let nonce = UUID().uuidString
    private let journal: SubmissionJournal
    private let binding: SubmissionBinding
    private let rpc: RPC
    private let mode: String
    private let app: AXUIElement

    init(mode: String, directory: URL) throws {
        self.mode = mode
        journal = SubmissionJournal(directory: directory)
        let task = UUID()
        setenv("ISOLATED_CHAT_ID", task.uuidString, 1)
        binding = SubmissionBinding(user: Fixture.user, workspace: Fixture.workspace,
            desktop: "isolated", task: task, interruptedTurn: Fixture.turn)
        setenv("FIXTURE_ADVANCED", mode == "advanced" ? "yes" : "no", 1)
        rpc = try RPC(binary: Fixture.executable, timeout: 3)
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
    func ready() throws {
        for _ in 0..<60 {
            if (try? title()) == process.arguments?[2],
               value(app,kAXFrontmostAttribute) as? Bool == true { return }
            Thread.sleep(forTimeInterval:0.05)
        }
        throw Stop("fixture not frontmost")
    }
    private func inspect() throws -> Snapshot {
        let window = try element(kAXFocusedWindowAttribute)
        guard value(app,kAXFrontmostAttribute) as? Bool == true,
              value(window,kAXTitleAttribute) as? String == process.arguments?[2] else { throw Stop("window") }
        let field = try control(window,"composer",kAXTextAreaRole)
        guard try CFEqual(element(kAXFocusedUIElementAttribute),field),
              value(field,kAXFocusedAttribute) as? Bool == true else { throw Stop("focus") }
        guard let revision = value(field,kAXHelpAttribute) as? String, revision.hasPrefix("idle-"),
              let text = value(field,kAXValueAttribute) as? String,
              value(field,kAXHelpAttribute) as? String == revision else { throw Stop("editing") }
        guard text.isEmpty || !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw Stop("spaces") }
        return Snapshot(window:window,field:field,text:text,revision:revision)
    }
    private func stable(_ old: Snapshot) throws {
        let current = try inspect()
        guard CFEqual(old.window,current.window), CFEqual(old.field,current.field),
              current.text.utf8.elementsEqual(old.text.utf8), current.revision == old.revision else { throw Stop("changed") }
    }
    private func verify() throws {
        let usage = try rpc.usage()
        guard usage.allowed, usage.attributionIssue == nil, usage.account.userID == binding.user, usage.account.selectedID == binding.workspace,
              let job = try rpc.job(rpc.thread(binding.task),fallback:"fixture"),
              job.id == binding.task, UUID(uuidString:job.turn) == binding.interruptedTurn,
              job.resumable, usage.allowed, try rpc.account() == usage.account else { throw Stop("advanced") }
    }
    func record() throws -> SubmissionRecord? { try journal.read(binding) }
    func attempt() throws {
        guard try record() == nil else { throw Stop("duplicate") }
        var snapshot = try inspect()
        try verify()
        try stable(snapshot)
        let token = try journal.reserve(binding).token
        let button: AXUIElement
        do {
            try stable(snapshot)
            if snapshot.text.isEmpty {
                guard AXUIElementSetAttributeValue(snapshot.field,kAXValueAttribute as CFString,
                                                  "继续" as CFString) == .success else { throw Stop("write") }
                let filled = try inspect()
                guard CFEqual(filled.window,snapshot.window), CFEqual(filled.field,snapshot.field),
                      filled.text == "继续" else { throw Stop("readback") }
                snapshot = filled
            }
            _ = try journal.prepared(binding,token:token)
            button = try control(snapshot.window,"send",kAXButtonRole)
            try verify()
            try stable(snapshot)
            _ = try journal.arm(binding,token:token)
            if ["changed","focus","window"].contains(mode) {
                let inject = try control(snapshot.window,"inject",kAXButtonRole)
                guard AXUIElementPerformAction(inject,kAXPressAction as CFString) == .success else { throw Stop("inject") }
                Thread.sleep(forTimeInterval:0.15)
            }
            guard try CFEqual(button,control(snapshot.window,"send",kAXButtonRole)) else { throw Stop("button") }
            try stable(snapshot)
        } catch {
            _ = try journal.finish(binding,token:token,evidence:.definitelyNotInvoked)
            throw error
        }
        // No retry, including AX timeouts. A click cannot establish delivery.
        _ = AXUIElementPerformAction(button,kAXPressAction as CFString)
        _ = try journal.finish(binding,token:token,evidence:.uncertain)
    }
}
