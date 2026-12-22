import AppKit
import CodexWire
import Carbon

struct Activity {
    static var idleSeconds: Double { [CGEventType.keyDown,.mouseMoved,.leftMouseDown,.rightMouseDown,.scrollWheel,.flagsChanged,.leftMouseDragged]
        .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0) }.min() ?? 0 }
    let seconds = Activity.idleSeconds
    let source: String?
    init() {
        source = Thread.isMainThread ? Self.readSource() : DispatchQueue.main.sync { Self.readSource() }
    }
    private static func readSource() -> String? {
        let input = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        return TISGetInputSourceProperty(input,kTISPropertyInputSourceID).map {
            Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
        }
    }
}

func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element,key as CFString,&result) == .success else { return nil }
    return result
}

func element(_ parent: AXUIElement, _ key: String) throws -> AXUIElement {
    guard let x = value(parent,key), CFGetTypeID(x) == AXUIElementGetTypeID() else {
        throw Report.unknown("无法读取属性 \(key)")
    }
    return x as! AXUIElement
}

func frame(_ item: AXUIElement) throws -> CGRect {
    var point = CGPoint.zero, size = CGSize.zero
    guard let p = value(item,kAXPositionAttribute), let z = value(item,kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(z) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue,.cgPoint,&point),
          AXValueGetValue(z as! AXValue,.cgSize,&size), size.width > 0, size.height > 0 else {
        throw Report.unknown("无法定位界面元素")
    }
    return CGRect(origin:point,size:size)
}

struct Desktop {
    let console: ConsoleGuard
    let pid: pid_t
    let app: AXUIElement
    let window: AXUIElement
    let binding: Binding
    let name: String

    init(_ binding: Binding, name: String, console: ConsoleGuard = ConsoleGuard()) throws {
        self.console = console
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
            throw Report.unknown("现有权限不足，未请求授权")
        }
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == "com.openai.codex" else {
            throw Report.paused("Codex 不在前台")
        }
        self.binding = binding
        self.name = name
        pid = front.processIdentifier
        try console.verify(pid:pid)
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.5)
        guard value(app,kAXRoleAttribute) as? String == kAXApplicationRole else {
            throw Report.unknown("应用根角色不是可确认的 AXApplication")
        }
        window = try element(app,kAXFocusedWindowAttribute)
    }

    func verify(_ field: AXUIElement? = nil) throws {
        try Task.checkCancellation()
        try console.verify(pid:pid)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw Report.paused("前台进程已变化")
        }
        guard Activity.idleSeconds > 8 else { throw Report.paused("预检期间检测到用户活动") }
        guard let front = value(app,kAXFrontmostAttribute) as? Bool else { throw Report.unknown("AXFrontmost 不可读") }
        guard front else { throw Report.paused("应用失去前台") }
        guard try CFEqual(window,element(app,kAXFocusedWindowAttribute)) else { throw Report.paused("焦点窗口已切换") }
        guard let title = value(window,kAXTitleAttribute) as? String else { throw Report.unknown("窗口标题不可读") }
        guard title == name else { throw Report.paused("窗口标题不匹配") }
        if let field {
            try Probe.requireFocus(CFEqual(field,element(app,kAXFocusedUIElementAttribute)))
            guard let focused = value(field,kAXFocusedAttribute) as? Bool else { throw Report.unknown("输入区 AXFocused 不可读") }
            try Probe.requireFocus(focused)
            guard try CFEqual(window,element(field,kAXWindowAttribute)) else { throw Report.paused("输入区 AXWindow 不匹配") }
        }
    }

    func editor() throws -> AXUIElement? {
        try verify()
        let bounds = try frame(window)
        var pending = [window], headers = [String](), fields = [AXUIElement]()
        var count = 0, web = 0
        while let item = pending.popLast() {
            count += 1
            guard count <= 2000, let role = value(item,kAXRoleAttribute) as? String else {
                throw Report.unknown("窗口结构无法完整核对")
            }
            if role == "AXWebArea" { web += 1 }
            let subrole = value(item,kAXSubroleAttribute) as? String
            if Probe.excluded(role,subrole) { continue }
            if role == "AXPopUpButton", let rect = try? frame(item),
               Probe.header(rect,window:bounds),
               let title = value(item,kAXTitleAttribute) as? String { headers.append(title) }
            if ["AXTextArea","AXTextField"].contains(role) { fields.append(item); continue }
            if let children = value(item,kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf:children)
            }
        }
        try verify()
        if web == 0 && fields.isEmpty && headers.isEmpty { return nil }
        try binding.checkTitle(name,window:value(window,kAXTitleAttribute) as? String,headers:headers)
        guard fields.count == 1, let field = fields.first else { throw Report.unknown("正文输入区数量异常") }
        guard value(field,kAXRoleAttribute) as? String == "AXTextArea" else { throw Report.unknown("输入区角色不匹配") }
        let rect = try frame(field)
        guard bounds.contains(rect) else { throw Report.unknown("输入区超出当前窗口") }
        try verify(field)
        return field
    }

    private func children(_ node: AXUIElement) throws -> [AXUIElement] {
        if let list = value(node,kAXChildrenAttribute) as? [AXUIElement] { return list }
        var count = 0
        guard AXUIElementGetAttributeValueCount(node,kAXChildrenAttribute as CFString,&count) == .success,
              count == 0 else { throw Report.unknown("AXChildren 不可读") }
        return []
    }

    private func classes(_ node: AXUIElement) throws -> Set<String> {
        guard let list = value(node,"AXDOMClassList") as? [String] else {
            throw Report.unknown("AXDOMClassList 不可读")
        }
        return Set(list)
    }

    private func popup(_ editor: CGRect, source: String) throws -> CGRect? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String:Any]] else {
            throw Report.unknown("窗口列表不可读")
        }
        let main = try frame(window)
        var icon: CGRect?
        // CG orders windows front to back. Only inspect overlapping windows in front of this one.
        for row in rows {
            guard let owner = row["kCGWindowOwnerPID"] as? Int32,
                  let layer = row["kCGWindowLayer"] as? Int,
                  let bounds = row["kCGWindowBounds"] as? NSDictionary,
                  let box = CGRect(dictionaryRepresentation:bounds) else {
                throw Report.unknown("窗口归属或边界不可读")
            }
            if owner == pid && layer == 0 && box == main { return icon }
            guard !box.isEmpty, box.intersects(editor.insetBy(dx:-48,dy:-160)) else { continue }
            if layer == 20 { throw Report.paused("输入区附近有疑似选字浮窗") }
            guard owner == pid, layer == 3, icon == nil,
                  let windows = value(app,kAXWindowsAttribute) as? [AXUIElement] else {
                throw Report.unknown("输入区附近有未确认浮窗")
            }
            let matches = windows.filter { (try? frame($0)) == box }
            guard matches.count == 1, let dialog = matches.first,
                  value(dialog,kAXRoleAttribute) as? String == "AXWindow",
                  value(dialog,kAXSubroleAttribute) as? String == "AXDialog" else {
                throw Report.unknown("无法唯一关联输入法图标窗口")
            }
            let items = try children(dialog)
            guard let item = items.first else { throw Report.unknown("输入法图标结构不可读") }
            try NearbyWindow(sameProcess:owner == pid,layer:layer,dialog:true,
                             singleButton:items.count == 1 && value(item,kAXRoleAttribute) as? String == "AXButton",
                             identifier:value(item,kAXIdentifierAttribute) as? String,
                             description:value(item,kAXDescriptionAttribute) as? String).verifyIcon(source:source)
            icon = box
        }
        throw Report.unknown("公开窗口列表未匹配当前窗口边界")
    }

    func readSelection(_ field: AXUIElement) throws -> NSRange {
        var r = CFRange()
        guard let x = value(field,kAXSelectedTextRangeAttribute), CFGetTypeID(x) == AXValueGetTypeID(),
              AXValueGetValue(x as! AXValue,.cfRange,&r) else {
            throw Report.unknown("AXSelectedTextRange 不可读")
        }
        return NSRange(location:r.location,length:r.length)
    }

    func sample(_ field: AXUIElement, source: String) throws -> ComposerSnapshot {
        try verify(field)
        let icon = try popup(frame(field),source:source)
        guard let text = value(field,kAXValueAttribute) as? String else { throw Report.unknown("正文不可读") }
        let range = try readSelection(field)
        let parent = try element(field,kAXParentAttribute)
        guard value(parent,kAXRoleAttribute) as? String == "AXGroup" else {
            throw Report.unknown("输入区父组不匹配")
        }
        let siblings = try children(parent)
        guard siblings.count == 7, CFEqual(siblings[0],field) else {
            throw Report.unknown("存在额外子项、附件或缺少控件")
        }
        let controls = try siblings.map { item -> ComposerSnapshot.Control in
            guard let role = value(item,kAXRoleAttribute) as? String else { throw Report.unknown("控件角色不可读") }
            let keys = role == "AXImage" ? [kAXTitleAttribute] : [kAXDescriptionAttribute,kAXTitleAttribute]
            let labels = keys.compactMap { value(item,$0) as? String }
            return .init(role:role,label:labels.first(where:{ !$0.isEmpty }) ?? "",
                         enabled:value(item,kAXEnabledAttribute) as? Bool)
        }
        let nodes = try children(field)
        guard nodes.count <= 128 else { throw Report.unknown("正文结构超出检查范围") }
        var remaining = 256
        let groups = try nodes.map { node -> ComposerSnapshot.Paragraph in
            guard value(node,kAXRoleAttribute) as? String == "AXGroup" else {
                throw Report.unknown("编辑器内存在非段落子项或附件")
            }
            let parts = try children(node)
            remaining -= parts.count
            guard remaining >= 0 else { throw Report.unknown("正文子项过多") }
            let leaves = try parts.map { part -> Data in
                guard value(part,kAXRoleAttribute) as? String == "AXStaticText",
                      let content = value(part,kAXValueAttribute) as? String else {
                    throw Report.unknown("存在无法核实的正文子项或附件")
                }
                return Data(content.utf8)
            }
            return .init(classes:try classes(node),leaves:leaves)
        }
        let editorClasses = try classes(field)
        try verify(field)
        guard let current = value(field,kAXValueAttribute) as? String,
              current.utf8.elementsEqual(text.utf8), try readSelection(field) == range else {
            throw Report.paused("采样期间正文或选区变化")
        }
        return ComposerSnapshot(text:text,selection:range,classes:editorClasses,groups:groups,
                                controls:controls,icon:icon)
    }
}

public enum Preflight {
    public static func initialStop() -> Report? {
        guard Activity.idleSeconds > 8 else { return .paused("启动时检测到近期用户活动") }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex" else {
            return .paused("启动时客户端不在前台")
        }
        do { try checkConsole(ConsoleGuard()) }
        catch let report as Report { return report }
        catch { return .unknown("当前会话不可确认") }
        return nil
    }

    private static func checkConsole(_ console:ConsoleGuard) throws {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            throw Report.unknown("无前台应用")
        }
        try console.verify(pid:pid)
    }

    public static func validate(_ job: Job, marker: String) throws {
        _ = try Binding(id: job.id, marker: marker).validate(job.title)
    }

    public static func inspect(_ job: Job, marker: String, usage: Usage) throws -> Report {
        let binding = Binding(id:job.id,marker:marker)

        try binding.validateMarker()
        if let issue = usage.attributionIssue { throw Report.unknown(issue) }
        let console = ConsoleGuard()
        try checkConsole(console)
        let initial = Activity()
        guard initial.seconds > 8 else { throw Report.paused("检测到近期用户活动") }
        let rpc = try RPC(timeout:5)
        func recheck() throws -> String {
            try Task.checkCancellation()
            try checkConsole(console)
            guard usage.allowed else { throw Report.paused("额度快照不再有效") }
            guard try rpc.account() == usage.account else { throw Report.paused("账号已变化") }
            let latest = try rpc.selectedJob(binding.id)
            guard latest.id == job.id,
                  latest.matches(job), !latest.modelBlocked else {
                throw Report.paused("原任务回合或状态已变化")
            }
            let title = try binding.validate(latest.title)
            guard title == job.title else { throw Report.paused("原任务标题变化") }
            try Task.checkCancellation()
            try checkConsole(console)
            guard usage.allowed else { throw Report.paused("额度快照已过期") }
            return title
        }
        let name = try recheck()
        let desktop = try Desktop(binding,name:name,console:console)
        let first = try Probe.waitForBody(retry:true, sample:desktop.editor)
        guard let source = initial.source, !source.isEmpty else { throw Report.unknown("输入源不可读") }
        let before = try desktop.sample(first,source:source)
        Thread.sleep(forTimeInterval:0.4)
        let updated = try recheck()
        guard name == updated else { throw Report.paused("聊天名称已变化") }
        let second = try Probe.waitForBody(retry:false, sample:desktop.editor)
        guard CFEqual(first,second) else { throw Report.paused("输入区已切换") }
        let after = try desktop.sample(second,source:source)
        let last = Activity()
        guard last.seconds > 8 else { throw Report.paused("采样期间检测到活动") }
        guard let end = last.source else { throw Report.unknown("输入源不可读") }
        guard source == end else { throw Report.paused("输入源已变化") }
        let result = ComposerSnapshot.classify(before,after)
        try desktop.verify(second)
        try Task.checkCancellation()
        guard Activity.idleSeconds > 8 else { throw Report.paused("返回前检测到活动") }
        guard usage.allowed else { throw Report.paused("返回时额度快照无效") }
        return result
    }

}
