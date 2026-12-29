import AppKit
import CodexWire
import Carbon

struct Activity {
    static var idleSeconds: Double {
        let events: [CGEventType] = [.keyDown,.keyUp,.flagsChanged,.mouseMoved,.scrollWheel,
                                    .leftMouseDown,.leftMouseUp,.leftMouseDragged,
                                    .rightMouseDown,.rightMouseUp,.rightMouseDragged,
                                    .otherMouseDown,.otherMouseUp,.otherMouseDragged]
        return events.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0) }
            .map { $0.isFinite ? $0 : 0 }.min() ?? 0
    }
    static func quiet(idle:TimeInterval, elapsed:TimeInterval) -> Bool {
        // A slow RPC must not let activity during this sample age out of the 8 s window.
        elapsed >= 0 && idle.isFinite && idle > elapsed + 8
    }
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

final class Desktop {
    let console: ConsoleGuard
    let pid: pid_t
    let app: AXUIElement
    let window: AXUIElement
    let binding: Binding
    let name: String
    private let identity: WindowIdentity
    private let allowSystemCursor: Bool
    private var pinned: WindowControls?

    init(_ binding: Binding, name: String, console: ConsoleGuard = ConsoleGuard(),
         readOnly: Bool = false, diagnostic49173: Bool = false) throws {
        self.console = console
        guard !diagnostic49173 || readOnly else { throw Report.paused("诊断模式仅支持只读") }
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
        let bundle = front.bundleURL.flatMap(Bundle.init(url:))
        let build = bundle?.object(forInfoDictionaryKey:"CFBundleVersion") as? String
        identity = try WindowIdentity(name:name, title:value(window,kAXTitleAttribute) as? String,
                                      readOnly:readOnly, bundleID:front.bundleIdentifier,
                                      path:front.bundleURL?.path, build:build,
                                      diagnostic49173:diagnostic49173)
        allowSystemCursor = readOnly && build == "48034" && identity.title == "ChatGPT"
    }

    var diagnosticBuild: String? { identity.diagnosticBuild }

    private func verifyWindow(_ field: AXUIElement? = nil) throws {
        try Task.checkCancellation()
        try console.verify(pid:pid)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw Report.paused("前台进程已变化")
        }
        guard Activity.idleSeconds > 8 else { throw Report.paused("预检期间检测到用户活动") }
        guard let front = ConsoleEvidence.flag(value(app,kAXFrontmostAttribute)) else { throw Report.unknown("AXFrontmost 不可读") }
        guard front else { throw Report.paused("应用失去前台") }
        guard try CFEqual(window,element(app,kAXFocusedWindowAttribute)) else { throw Report.paused("焦点窗口已切换") }
        guard let title = value(window,kAXTitleAttribute) as? String else { throw Report.unknown("窗口标题不可读") }
        guard title.utf8.elementsEqual(identity.title.utf8) else { throw Report.paused("窗口标题不匹配") }
        if let field {
            try Probe.requireFocus(CFEqual(field,element(app,kAXFocusedUIElementAttribute)))
            guard let focused = ConsoleEvidence.flag(value(field,kAXFocusedAttribute)) else { throw Report.unknown("输入区 AXFocused 不可读") }
            try Probe.requireFocus(focused)
            guard try CFEqual(window,element(field,kAXWindowAttribute)) else { throw Report.paused("输入区 AXWindow 不匹配") }
        }
    }

    func verify(_ field: AXUIElement) throws {
        guard let current = try checkedControls(), CFEqual(current.field,field) else {
            throw Report.paused("当前聊天或输入框已变化")
        }
    }

    func editor() throws -> AXUIElement? { try checkedControls()?.field }

    func checkedControls() throws -> WindowControls? {
        guard let controls = try visibleControls() else { return nil }
        try verifyWindow(controls.field)
        return controls
    }

    // Metadata diagnostics may inspect advertised capabilities without editor
    // focus. Keep the stronger focus check in every actual editor path.
    func visibleControls() throws -> WindowControls? {
        try verifyWindow()
        let bounds = try frame(window)
        var pending = [window], headers = [AXUIElement](), fields = [AXUIElement](), pages = [AXUIElement]()
        var textAreas = 0, textFields = 0
        var count = 0
        while let item = pending.popLast() {
            count += 1
            guard count <= 2000, let role = value(item,kAXRoleAttribute) as? String else {
                throw Report.unknown("窗口结构无法完整核对")
            }
            if role == "AXWebArea" { pages.append(item) }
            if Probe.excluded(role,value(item,kAXSubroleAttribute) as? String) { continue }
            if role == "AXPopUpButton", let rect = try? frame(item), Probe.header(rect,window:bounds) {
                headers.append(item)
            }
            if ["AXTextArea","AXTextField"].contains(role) {
                fields.append(item)
                if role == "AXTextArea" { textAreas += 1 } else { textFields += 1 }
                continue
            }
            if role != "AXStaticText" { pending.append(contentsOf:try children(item)) }
        }
        try verifyWindow()
        if pinned == nil && pages.isEmpty && fields.isEmpty && headers.isEmpty { return nil }
        let field: AXUIElement
        if identity.diagnosticBuild == "49173" {
            let single = fields.count == 1 ? fields.first : nil
            let role = single.flatMap { value($0,kAXRoleAttribute) as? String }
            let contained = single.flatMap { item in
                (try? frame(item)).map { bounds.contains($0) }
            }
            guard let unique = single, role == "AXTextArea", contained == true else {
                let failure = try Self.fieldFailure(
                    textAreaCount:textAreas, textFieldCount:textFields, uniqueRole:role,
                    boundsContains:contained, diagnosticBuild:identity.diagnosticBuild,
                    verifyHeader:{
                        _ = try identity.headerIndex(
                            pages:pages.map { value($0,kAXTitleAttribute) as? String },
                            headers:headers.map { value($0,kAXTitleAttribute) as? String ?? "" })
                    })
                throw failure
            }
            field = unique
        } else {
            guard fields.count == 1, let unique = fields.first,
                  value(unique,kAXRoleAttribute) as? String == "AXTextArea",
                  bounds.contains(try frame(unique)) else {
                throw Report.unknown("无法确认唯一的窗口内输入区")
            }
            field = unique
        }
        let index = try identity.headerIndex(pages:pages.map { value($0,kAXTitleAttribute) as? String },
                                             headers:headers.map { value($0,kAXTitleAttribute) as? String ?? "" })
        let controls = WindowControls(header:headers[index],webArea:pages[0],field:field)
        if let pinned, !pinned.matches(controls) { throw Report.paused("网页、标题控件或输入框已切换") }
        try identity.checkParents(header:controls.header,field:field,web:controls.webArea,
                                  parent:{ try element($0,kAXParentAttribute) },
                                  role:{ value($0,kAXRoleAttribute) as? String },equal:{ CFEqual($0,$1) })
        guard try CFEqual(window,element(field,kAXWindowAttribute)) else { throw Report.paused("输入区窗口不匹配") }
        pinned = controls
        return controls
    }

    static func fieldFailure(textAreaCount: Int, textFieldCount: Int, uniqueRole: String?,
                             boundsContains: Bool?, diagnosticBuild: String?,
                             verifyHeader: () throws -> Void) rethrows -> Report {
        guard diagnosticBuild == "49173" else {
            return .unknown("无法确认唯一的窗口内输入区")
        }
        try verifyHeader()
        let total = textAreaCount + textFieldCount
        let issue: String
        if total == 0 {
            issue = "none"
        } else if total > 1 {
            issue = "multiple"
        } else if uniqueRole != "AXTextArea" {
            issue = "nonTextArea"
        } else {
            issue = "sizeOrPosition"
        }
        var details = ["inputFieldIssue=\(issue)",
                       "axTextAreaCount=\(textAreaCount)",
                       "axTextFieldCount=\(textFieldCount)"]
        if total == 1 {
            let contained = boundsContains.map { $0 ? "true" : "false" } ?? "unknown"
            details.append("boundsContains=\(contained)")
        }
        details += ["readOnly=true", "dispatch=false"]
        return .unknown("无法确认唯一的窗口内输入区 " + details.joined(separator:" "))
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
        guard let box = try InputOverlay.icon(in:rows,editor:editor,main:frame(window),pid:pid,
                                              allowCursor:allowSystemCursor) else { return nil }
        guard let windows = value(app,kAXWindowsAttribute) as? [AXUIElement] else {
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
        try NearbyWindow(sameProcess:true,layer:3,dialog:true,
                         singleButton:items.count == 1 && value(item,kAXRoleAttribute) as? String == "AXButton",
                         identifier:value(item,kAXIdentifierAttribute) as? String,
                         description:value(item,kAXDescriptionAttribute) as? String).verifyIcon(source:source)
        return box
    }

    func readSelection(_ field: AXUIElement) throws -> NSRange {
        var r = CFRange()
        guard let x = value(field,kAXSelectedTextRangeAttribute), CFGetTypeID(x) == AXValueGetTypeID(),
              AXValueGetValue(x as! AXValue,.cfRange,&r) else {
            throw Report.unknown("AXSelectedTextRange 不可读")
        }
        return NSRange(location:r.location,length:r.length)
    }

    static func readOnlySpacer(identity: WindowIdentity, read: (String) -> (AXError,CFTypeRef?),
                               actions: () -> [String]?) throws -> ComposerSnapshot.Control {
        func attribute(_ key: String) -> CFTypeRef? {
            let (status,result) = read(key)
            return status == .success ? result : nil
        }
        // Only the verified official read-only build 48034 may use this spacer.
        // The unverified diagnostic build must not read it.
        var size = CGSize.zero
        guard identity.diagnosticBuild == nil, identity.title == "ChatGPT",
              attribute(kAXRoleAttribute) as? String == "AXGroup",
              attribute(kAXSubroleAttribute) as? String == "AXEmptyGroup",
              attribute("AXDOMClassList") as? [String] == ["z-20"],
              let z = attribute(kAXSizeAttribute), CFGetTypeID(z) == AXValueGetTypeID(),
              AXValueGetValue(z as! AXValue,.cgSize,&size), size == .zero,
              (attribute(kAXChildrenAttribute) as? [AXUIElement])?.isEmpty == true,
              [kAXTitleAttribute,kAXDescriptionAttribute,kAXValueAttribute,"AXDOMIdentifier"]
                .allSatisfy({ attribute($0) as? String == "" }),
              ConsoleEvidence.flag(attribute(kAXFocusedAttribute)) == false,
              ConsoleEvidence.flag(attribute(kAXSelectedAttribute)) == false,
              ConsoleEvidence.flag(attribute(kAXEnabledAttribute)) == true,
              ["AXURL","AXHelp","AXFilename"].allSatisfy({ read($0).0 == .noValue }),
              actions()?.sorted() == ["AXScrollToVisible","AXShowMenu"] else {
            throw Report.unknown("输入区额外控件未确认或存在附件")
        }
        return .init(role:"AXGroup",label:"",enabled:true,verifiedReadOnlySpacer:true)
    }

    func composerBoundary(_ field: AXUIElement) throws -> ComposerBoundary<AXUIElement> {
        guard identity.title == "ChatGPT", let pinned, CFEqual(pinned.field,field) else {
            throw Report.paused("无法绑定当前版本的输入区")
        }
        return try ComposerBoundary(field:field,parent:{ try element($0,kAXParentAttribute) },
                                    role:{ value($0,kAXRoleAttribute) as? String },
                                    classes:classes,children:children,equal:{ CFEqual($0,$1) })
    }

    private func composerControls(_ field: AXUIElement, preflight: Bool = false) throws -> [ComposerSnapshot.Control] {
        let parent = try element(field,kAXParentAttribute)
        guard value(parent,kAXRoleAttribute) as? String == "AXGroup" else {
            throw Report.unknown("输入区父组不匹配")
        }
        let siblings = try children(parent)
        guard siblings.count == 7 || siblings.count == 8, CFEqual(siblings[0],field) else {
            throw Report.unknown("存在额外子项、附件或缺少控件")
        }
        return try siblings.enumerated().map { index,item -> ComposerSnapshot.Control in
            if siblings.count == 8, index == 1 {
                return try Self.readOnlySpacer(identity:identity,read:{ key in
                    var result: CFTypeRef?
                    let status = AXUIElementCopyAttributeValue(item,key as CFString,&result)
                    return (status,result)
                },actions:{
                    var names: CFArray?
                    guard AXUIElementCopyActionNames(item,&names) == .success else { return nil }
                    return names as? [String]
                })
            }
            guard let role = value(item,kAXRoleAttribute) as? String else { throw Report.unknown("控件角色不可读") }
            let keys = role == "AXImage" ? [kAXTitleAttribute] : [kAXDescriptionAttribute,kAXTitleAttribute]
            let labels = preflight && index == 0 ? [] : keys.compactMap { value(item,$0) as? String }
            let enabled = value(item,kAXEnabledAttribute)
            return .init(role:role,label:labels.first(where:{ !$0.isEmpty }) ?? "",
                         enabled:preflight ? ConsoleEvidence.flag(enabled) : enabled as? Bool)
        }
    }

    // The preflight only inspects structure. Only sample() supplies a reader for leaf text.
    private func paragraphs<Leaf>(_ field: AXUIElement, leaf: (AXUIElement) throws -> Leaf)
        throws -> [(classes:Set<String>,leaves:[Leaf])] {
        let nodes = try children(field)
        guard nodes.count <= 128 else { throw Report.unknown("正文结构超出检查范围") }
        var remaining = 256
        return try nodes.map { node in
            guard value(node,kAXRoleAttribute) as? String == "AXGroup" else {
                throw Report.unknown("编辑器内存在非段落子项或附件")
            }
            let parts = try children(node)
            remaining -= parts.count
            guard remaining >= 0 else { throw Report.unknown("正文子项过多") }
            let leaves = try parts.map { part -> Leaf in
                guard value(part,kAXRoleAttribute) as? String == "AXStaticText" else {
                    throw Report.unknown("存在无法核实的正文子项或附件")
                }
                return try leaf(part)
            }
            return (try classes(node),leaves)
        }
    }

    static func allowsMultipleParagraphs(requested: Bool, titleMenuOpen: Bool) -> Bool {
        requested && !titleMenuOpen
    }

    func editorPreflight(_ field: AXUIElement, source: String,
                         allowMultipleParagraphs: Bool = false,
                         titleMenuOpen: Bool = false) throws -> EditorPreflight {
        // Only the known title menu can obscure the input overlay. All AX evidence is still required.
        func overlay() throws -> CGRect? {
            if titleMenuOpen { return nil }
            return try popup(frame(field),source:source)
        }
        func signals() throws -> EditorPreflight.Signals {
            try EditorPreflight.Signals(selection:readSelection(field)) { key in
                var result: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(field,key as CFString,&result)
                return (status,result)
            }
        }
        do {
            guard identity.title == "ChatGPT", let pinned, CFEqual(pinned.field,field), !source.isEmpty else {
                throw Report.paused("无法确认当前聊天、输入框或输入源")
            }
            try verifyWindow(field)
            let icon = try overlay()
            let start = try signals()
            let controls = try composerControls(field,preflight:true)
            let parts = try paragraphs(field) { part -> Void in
                guard try children(part).isEmpty else { throw Report.paused("输入区存在未确认子项或附件") }
            }
            let result = try EditorPreflight(source:source,signals:start,classes:classes(field),
                                              paragraphs:parts.map { $0.classes },
                                              leafCounts:parts.map { $0.leaves.count },
                                              controls:controls,icon:icon,
                                              allowsMultipleParagraphs:Self.allowsMultipleParagraphs(
                                                  requested:allowMultipleParagraphs,titleMenuOpen:titleMenuOpen))
            guard try signals() == start, try overlay() == icon else {
                throw Report.paused("预检期间选区、字符数或输入法状态变化")
            }
            try verifyWindow(field)
            return result
        } catch Report.unknown(let reason) {
            throw Report.paused(reason)
        }
    }

    func sample(_ field: AXUIElement, source: String) throws -> ComposerSnapshot {
        try verifyWindow(field)
        let icon = try popup(frame(field),source:source)
        guard let text = value(field,kAXValueAttribute) as? String else { throw Report.unknown("正文不可读") }
        let range = try readSelection(field)
        let controls = try composerControls(field)
        let parts = try paragraphs(field) { part -> Data in
            guard let content = value(part,kAXValueAttribute) as? String else {
                throw Report.unknown("存在无法核实的正文子项或附件")
            }
            return Data(content.utf8)
        }
        let groups = parts.map { ComposerSnapshot.Paragraph(classes:$0.classes,leaves:$0.leaves) }
        let editorClasses = try classes(field)
        try verifyWindow(field)
        guard let current = value(field,kAXValueAttribute) as? String,
              current.utf8.elementsEqual(text.utf8), try readSelection(field) == range else {
            throw Report.paused("采样期间正文或选区变化")
        }
        return ComposerSnapshot(text:text,selection:range,classes:editorClasses,groups:groups,
                                controls:controls,icon:icon)
    }
}

public enum Preflight {
    package static func initialStop(_ console:ConsoleGuard) -> Report? {
        do {
            try ConsoleGuard.checkSession()
            guard Activity.idleSeconds > 8 else { return .paused("启动时检测到近期用户活动") }
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex" else {
                return .paused("启动时客户端不在前台")
            }
            try checkConsole(console)
        } catch let report as Report { return report }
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

    package static func inspect(_ job: Job, marker: String, usage: Usage, console:ConsoleGuard) throws -> Report {
        let binding = Binding(id:job.id,marker:marker)

        try binding.validateMarker()
        if let issue = usage.attributionIssue { throw Report.unknown(issue) }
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
            guard title.utf8.elementsEqual(job.title.utf8) else { throw Report.paused("原任务标题变化") }
            try Task.checkCancellation()
            try checkConsole(console)
            guard usage.allowed else { throw Report.paused("额度快照已过期") }
            return title
        }
        let name = try recheck()
        let desktop = try Desktop(binding,name:name,console:console,readOnly:true)
        let first = try Probe.waitForBody(retry:true, sample:desktop.editor)
        guard let source = initial.source, !source.isEmpty else { throw Report.unknown("输入源不可读") }
        let before = try desktop.sample(first,source:source)
        Thread.sleep(forTimeInterval:0.4)
        let updated = try recheck()
        guard name.utf8.elementsEqual(updated.utf8) else { throw Report.paused("聊天名称已变化") }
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
        try console.uninterrupted()
        guard usage.allowed else { throw Report.paused("返回时额度快照无效") }
        return result
    }

}
