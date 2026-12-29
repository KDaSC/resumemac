import AppKit
import Foundation
import ResumeCore

enum Fixture {
    static let task = UUID(uuidString: ProcessInfo.processInfo.environment["ISOLATED_CHAT_ID"]!)!
    static var binding: SubmissionBinding {
        SubmissionBinding(user:user, workspace:workspace, desktop:"isolated", task:task, interruptedTurn:turn)
    }
    static let turn = UUID(uuidString: "00000000-0000-4000-8000-000000000010")!
    static let user = "fixture@example.invalid"
    static let workspace = "isolated"
    static let draft = "  原稿\n第二行 e\u{301} 🐈  \n"
    static var executable: URL { Bundle.main.executableURL! }

    // A private stdio peer for the unmodified CodexWire RPC client.
    static func server() throws {
        var reads = 0
        let reset = ProcessInfo.processInfo.environment["FIXTURE_RESET"].flatMap(Double.init)
        while let line = readLine() {
            guard let packet = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = packet["method"] as? String else { exit(2) }
            let result: [String: Any]
            switch method {
            case "initialize": result = [:]
            case "initialized": continue
            case "account/read":
                result = ["userId":user, "workspaceRouting":["chatgptAccountId":workspace], "account":["type":"chatgpt", "email":user]]
            case "account/rateLimits/read":
                let latest = reset ?? Date().timeIntervalSince1970 + 300
                let now = Date().timeIntervalSince1970
                let weekBlocked = reset != nil && now < latest
                let shortBlocked = reset != nil && now < latest - 1
                result = ["accountId":workspace,"ordinaryUsageAllowed":!weekBlocked, "rateLimits":[
                    "primary":["windowDurationMins":300,"usedPercent":shortBlocked ? 100 : 12,"resetsAt":latest - 1],
                    "secondary":["windowDurationMins":10080,"usedPercent":weekBlocked ? 100 : 34,"resetsAt":latest]]]
            case "thread/list":
                guard let p = packet["params"] as? [String:Any], p["currentAccountOnly"] as? Bool == true,
                      p["archived"] as? Bool == false, p["useStateDbOnly"] as? Bool == true,
                      p["includedThreadIds"] as? [String] == [task.uuidString.lowercased()] else { exit(4) }
                result = ["data":[["id":task.uuidString,"source":"desktop","status":["type":"idle"]]]]
            case "thread/read":
                guard let p = packet["params"] as? [String:Any],
                      p["threadId"] as? String == task.uuidString.lowercased(),
                      p["includeTurns"] as? Bool == false else { exit(4) }
                reads += 1
                result = ["thread":["id":task.uuidString,"source":"desktop","status":["type":"notLoaded"],"turns":[]]]
            case "thread/turns/list" where ProcessInfo.processInfo.environment["MOCK_RECEIPT_DIR"] == nil:
                guard let p = packet["params"] as? [String:Any],
                      p["threadId"] as? String == task.uuidString.lowercased(),
                      p["itemsView"] as? String == "notLoaded", p["sortDirection"] as? String == "desc",
                      p["limit"] as? Int == 2 else { exit(4) }
                let old: [String: Any] = ["id":turn.uuidString,"status":"failed","itemsView":"notLoaded","items":[],
                    "error":["codexErrorInfo":"usageLimitExceeded"]]
                var turns = [old]
                if reads > 2 && ProcessInfo.processInfo.environment["FIXTURE_ADVANCED"] == "yes" {
                    turns.insert(["id":UUID().uuidString,"status":"completed","itemsView":"notLoaded","items":[]],at:0)
                }
                result = ["data":turns,"itemsRevision":"snapshot","nextCursor":NSNull()]
            case "thread/turns/list", "thread/items/list":
                guard let p = packet["params"] as? [String:Any],
                      p["threadId"] as? String == task.uuidString.lowercased(),
                      let page = try MockEvent.readPage(method,params:p) else { continue }
                result = page
            default: exit(3)
            }
            let data = try JSONSerialization.data(withJSONObject: ["id":packet["id"]!, "result":result])
            FileHandle.standardOutput.write(data + Data([10]))
        }
    }
}

@MainActor final class Editor: NSTextView {
    var busy = false
    var revision = 0
    private var lastKey = -Double.infinity
    override func keyDown(with event: NSEvent) {
        lastKey = ProcessInfo.processInfo.systemUptime
        super.keyDown(with:event)
    }
    override func didChangeText() {
        revision += 1
        super.didChangeText()
    }
    override func accessibilityHelp() -> String? {
        if ProcessInfo.processInfo.systemUptime - lastKey < 8 || !isEditable || busy || hasMarkedText() || textStorage?.containsAttachments == true { return "busy" }
        return "idle-\(revision)"
    }
}

@MainActor final class Chat: NSObject {
    let window = NSWindow(contentRect: NSRect(x:0,y:0,width:490,height:210),
                          styleMask:[.titled], backing:.buffered, defer:false)
    let editor = Editor(frame:NSRect(x:15,y:65,width:460,height:120))
    let send = NSButton()
    let mode: String
    let directory: URL
    var clicks = 0
    init(mode: String, title: String, directory: URL) {
        self.directory = directory
        self.mode = mode
        super.init()
        window.title = title
        window.setAccessibilityIdentifier(Fixture.task.uuidString)
        editor.isRichText = false
        editor.setAccessibilityIdentifier("composer")
        editor.string = mode == "empty" ? "" : mode == "spaces" ? " \n " : Fixture.draft
        editor.busy = mode == "editing"
        window.contentView!.addSubview(editor)
        send.frame = NSRect(x:345,y:12,width:120,height:36)
        send.title = "发送"
        send.target = self
        send.action = #selector(clicked)
        send.setAccessibilityIdentifier("send")
        window.contentView!.addSubview(send)
        send.isHidden = editor.string.isEmpty
        let inject = NSButton(title:"模拟中途变化", target:self, action:#selector(change))
        inject.frame = NSRect(x:15,y:12,width:165,height:36)
        inject.setAccessibilityIdentifier("inject")
        window.contentView!.addSubview(inject)
        NotificationCenter.default.addObserver(self, selector:#selector(update),
            name:NSText.didChangeNotification, object:editor)
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        if mode == "marked" {
            editor.setMarkedText("a", selectedRange:NSRange(location:1,length:0),
                                 replacementRange:NSRange(location:0,length:0))
            precondition(editor.hasMarkedText())
        }
        if mode == "attachment" {
            editor.isRichText = true
            editor.textStorage?.append(NSAttributedString(attachment:NSTextAttachment()))
            precondition(editor.textStorage?.containsAttachments == true)
        }
        NSApp.activate(ignoringOtherApps:true)
    }
    @objc func update() { send.isHidden = editor.string.isEmpty }
    @objc func change() {
        switch mode {
        case "focus": window.makeFirstResponder(nil)
        case "focusRoundTrip":
            window.makeFirstResponder(nil)
            DispatchQueue.main.asyncAfter(deadline:.now() + .milliseconds(240)) { [self] in
                window.makeFirstResponder(editor)
            }
        case "window": window.title = "其他聊天"
        case "sameTitle": window.setAccessibilityIdentifier(UUID().uuidString)
        default: editor.string += "已修改"; editor.revision += 1
        }
    }
    @objc func clicked() {
        clicks += 1
        // The fixture owns this callback. A remote AX observer has no comparable
        // transaction with the real client. Make this residual race observable.
        if mode == "lateSwitch" { window.setAccessibilityIdentifier(UUID().uuidString) }
        let receiver = UUID(uuidString:window.accessibilityIdentifier())
        let exact = editor.string.utf8.elementsEqual((mode == "empty" ? "继续" : Fixture.draft).utf8)
        let row = try? SubmissionJournal(directory:directory).read(Fixture.binding)
        let armed = row?.stage == .invocationPossible
        if armed, exact, let row, ["receipt","empty","lateSwitch"].contains(mode) {
            let event = MockEvent(binding:row.binding, request:row.token, successor:UUID(), clientID:UUID(),
                                  receivingTask:receiver,clicks:clicks, wasEmpty:mode == "empty")
            try? JSONEncoder().encode(event).write(to:MockEvent.url(directory), options:.atomic)
        }
        if mode == "lateSwitch" {
            window.setAccessibilityIdentifier(Fixture.task.uuidString)
            window.title = "lateSwitch=true clicks=\(clicks) targetMatches=\(receiver == Fixture.task)"
            return
        }
        let untouched = mode == "empty" || editor.revision == 0
        window.title = "armed=\(armed) untouched=\(untouched) clicks=\(clicks) exact=\(exact)"
    }
}
