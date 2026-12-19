import AppKit
import ApplicationServices
import CoreGraphics
import ResumeCore

struct Composer {
    let app: AXUIElement
    let window: AXUIElement
    let field: AXUIElement
    let button: AXUIElement
    let text: String
}

@MainActor
enum Desktop {
    private static func value(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil
    }
    private static func element(_ e: AXUIElement, _ key: String) -> AXUIElement? {
        guard let v = value(e,key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    private static func string(_ e: AXUIElement, _ key: String) -> String {
        if let uri = value(e, key) as? URL { return uri.absoluteString }
        return value(e, key) as? String ?? ""
    }
    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        value(e,kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    private static func urlID(_ e: AXUIElement) -> UUID? {
        for key in [kAXURLAttribute, kAXDocumentAttribute] {
            let s = string(e,key)
            guard let u = URL(string:s), u.scheme == "codex", u.host == "threads",
                  u.pathComponents.count == 2 else { continue }
            if let id = UUID(uuidString:u.lastPathComponent) { return id }
        }
        return nil
    }
    static func selectedID() -> UUID? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first,
              let w = element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute) else { return nil }
        return windowTaskID(w)
    }
    private static func windowTaskID(_ window: AXUIElement) -> UUID? {
        if let direct = urlID(window) { return direct }
        let documents = children(window).flatMap { [$0] + children($0) }.filter {
            ["AXWebArea", "AXDocument"].contains(string($0, kAXRoleAttribute))
        }
        let ids = Set(documents.compactMap(urlID))
        return ids.count == 1 ? ids.first : nil
    }
    private static func descendant(_ root: AXUIElement) -> [AXUIElement] {
        var pending = [root], result: [AXUIElement] = []
        while let e = pending.popLast(), result.count < 1400 {
            result.append(e)
            pending.append(contentsOf: children(e).prefix(120))
        }
        return result
    }
    private static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = value(e,kAXPositionAttribute), let s = value(e,kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue,.cgPoint,&origin),
              AXValueGetValue(s as! AXValue,.cgSize,&size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin:origin,size:size)
    }
    private static func supportsPress(_ e: AXUIElement) -> Bool {
        var actions: CFArray?
        return AXUIElementCopyActionNames(e,&actions) == .success && (actions as? [String])?.contains(kAXPressAction) == true
    }
    private static func writable(_ e: AXUIElement) -> Bool {
        var out: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &out) == .success && out.boolValue
    }
    private static func label(_ e: AXUIElement) -> [String] {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, "AXDOMIdentifier", "AXPlaceholderValue"]
            .map { string(e, $0).trimmingCharacters(in:.whitespacesAndNewlines).lowercased() }
    }
    private static func send(_ e: AXUIElement) -> Bool {
        guard string(e,kAXRoleAttribute) == kAXButtonRole else { return false }
        return label(e).contains { ["send","send message","send prompt","发送","发送消息","发送提示词","send-button","composer-send-button"].contains($0) }
    }
    private static func composer(_ e: AXUIElement) -> Bool {
        guard [kAXTextAreaRole, kAXTextFieldRole].contains(string(e,kAXRoleAttribute)), writable(e) else { return false }
        return label(e).contains { n in
            ["composer","composer-input","prompt-textarea","message-input","chat-input","message","send a message",
             "ask anything","send a message to codex","给 codex 发送消息","输入消息","问任何问题"].contains(n)
        }
    }
    static func inspect(_ id: UUID) -> Composer? {
        guard AXIsProcessTrusted(),
              let running = NSRunningApplication.runningApplications(withBundleIdentifier:"com.openai.codex").first else { return nil }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        _ = AXUIElementSetMessagingTimeout(app, 0.65)
        guard let window = element(app,kAXFocusedWindowAttribute), windowTaskID(window) == id else { return nil }
        guard let bounds = frame(window) else { return nil }
        let nodes = descendant(window)
        guard !nodes.contains(where: { node in
            let role = string(node,kAXRoleAttribute)
            return ["AXSheet","AXDialog"].contains(role) ||
                (role == kAXButtonRole && label(node).contains { ["停止","停止生成","停止任务","停止响应","stop","stop generating","stop task","stop response"].contains($0) })
        }) else { return nil }
        let valid = nodes.filter(composer).compactMap { field -> Composer? in
            guard let parent = element(field,kAXParentAttribute) else { return nil }
            var group = parent
            for _ in 0..<4 {
                let member = descendant(group)
                let editors = member.filter(composer)
                let buttons = member.filter(send)
                if editors.count == 1 && buttons.count == 1,
                   let editorBox = frame(field), let buttonBox = frame(buttons[0]),
                   bounds.intersects(editorBox), bounds.intersects(buttonBox),
                   editorBox.minY >= bounds.minY + bounds.height * 0.52,
                   buttonBox.midX >= editorBox.midX, buttonBox.minY >= editorBox.minY - 24,
                   supportsPress(buttons[0]),
                   let text = value(field,kAXValueAttribute) as? String {
                    return Composer(app:app,window:window,field:field,button:buttons[0],text:text)
                }
                guard let next = element(group,kAXParentAttribute), !CFEqual(next,window) else { break }
                group = next
            }
            return nil
        }
        return valid.count == 1 ? valid.first : nil
    }

    static func apply(task: UUID, known: Composer, original: String, text: String,
                      from: Origin) -> Submission {
        guard let current = inspect(task), CFEqual(current.window,known.window),
              CFEqual(current.field,known.field), CFEqual(current.button,known.button),
              current.text == original, !text.isEmpty,
              let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.bundleIdentifier == "com.openai.codex" else { return .notSubmitted }
        if from != .desktop {
            guard AXUIElementSetAttributeValue(current.field,kAXValueAttribute as CFString,text as CFString) == .success else {
                return .unknown
            }
        }
        guard let last = inspect(task), CFEqual(last.window,current.window),
              CFEqual(last.field,current.field), CFEqual(last.button,current.button),
              last.text == text,
              value(last.button,kAXEnabledAttribute) as? Bool == true else { return .unknown }
        let outcome = AXUIElementPerformAction(last.button,kAXPressAction as CFString)
        return outcome == .success ? .submitted : .unknown
    }
}
