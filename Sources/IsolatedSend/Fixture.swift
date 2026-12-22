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
                result = ["accountId":workspace,"ordinaryUsageAllowed":true, "rateLimits":[
                    "primary":["windowDurationMins":300,"usedPercent":12],
                    "secondary":["windowDurationMins":10080,"usedPercent":34]]]
            case "thread/read":
                reads += 1
                let old: [String: Any] = ["id":turn.uuidString,"status":"failed",
                    "error":["codexErrorInfo":"usageLimitExceeded"]]
                var turns = [old]
                if reads > 1 && ProcessInfo.processInfo.environment["FIXTURE_ADVANCED"] == "yes" {
                    turns.append(["id":UUID().uuidString,"status":"completed"])
                }
                guard try MockEvent.append(to:&turns) else { continue }
                result = ["thread":["id":task.uuidString,"status":["type":"idle"],"turns":turns]]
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
        NSApp.activate(ignoringOtherApps:true)
    }
    @objc func update() { send.isHidden = editor.string.isEmpty }
    @objc func change() {
        switch mode {
        case "focus": window.makeFirstResponder(nil)
        case "window": window.title = "其他聊天"
        default: editor.string += "已修改"; editor.revision += 1
        }
    }
    @objc func clicked() {
        clicks += 1
        let exact = editor.string.utf8.elementsEqual((mode == "empty" ? "继续" : Fixture.draft).utf8)
        let row = try? SubmissionJournal(directory:directory).read(Fixture.binding)
        let armed = row?.stage == .invocationPossible
        if armed, let row, mode == "receipt" {
            let event = MockEvent(binding:row.binding, request:row.token, successor:UUID(), clicks:clicks)
            try? JSONEncoder().encode(event).write(to:MockEvent.url(directory), options:.atomic)
        }
        let untouched = mode == "empty" || editor.revision == 0
        window.title = "armed=\(armed) untouched=\(untouched) clicks=\(clicks) exact=\(exact)"
    }
}
