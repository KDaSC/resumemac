import AppKit
import CodexWire

// Manual diagnostic only. Never called by the monitor or the window trial.
package enum NativeLinkProbe {
    package static func inspect(id: UUID, expectedAccount: Account?, console: ConsoleGuard) throws -> String {
        try Task.checkCancellation()
        if let stop = Preflight.initialStop(console) { throw stop }
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == "com.openai.codex",
              let url = front.bundleURL, url.path == "/Applications/ChatGPT.app",
              Bundle(url:url)?.object(forInfoDictionaryKey:"CFBundleVersion") as? String == "48034",
              AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
            throw Report.unknown("当前客户端版本或已有权限不支持链接核对")
        }
        let rpc = try RPC(timeout:5)
        let usage = try rpc.usage()
        guard usage.attributionIssue == nil, usage.allowed,
              expectedAccount == nil || expectedAccount == usage.account else {
            throw Report.paused("账号或额度尚未确认可用")
        }
        let job = try rpc.selectedJob(id)
        guard job.id == id, !job.turn.isEmpty, !job.modelBlocked,
              ["completed","failed","interrupted"].contains(job.phase),
              !job.title.isEmpty, job.title != "指定任务", try rpc.account() == usage.account else {
            throw Report.paused("无法确认原聊天的名称、账号或最新回合")
        }
        let desktop = try Desktop(Binding(id:id,marker:""),name:job.title,console:console,readOnly:true)
        guard desktop.pid == front.processIdentifier,
              value(desktop.window,kAXTitleAttribute) as? String == "ChatGPT" else {
            throw Report.paused("当前窗口不符合链接核对布局")
        }
        let controls = try Probe.waitForBody(retry:true,sample:desktop.checkedControls)
        let events: EditorEventGuard
        do {
            events = try EditorEventGuard(pid:desktop.pid,field:controls.field)
        } catch let report as Report {
            throw LinkEditorCheck.beforeMenuFailure(report,clipboardRead:false)
        } catch {
            throw Report.unknown("未打开菜单，未访问剪贴板 · 无法监听输入区变化")
        }
        defer { events.close() }

        let menu = NativeLinkMenu(desktop:desktop,controls:controls)
        let target = LinkTargetCheck(usage:usage,job:job,readAccount:rpc.account,readJob:rpc.selectedJob)
        let (editor,openedMenu) = try LinkEditorCheck.beforeCopy(
            verifyEvents:{ try events.verify(); try console.uninterrupted() },
            verifyNow:{ try events.verifyNow(); try console.uninterrupted() },
            preflight:{ try desktop.editorPreflight(controls.field,source:$0) }
        ) { check in
            try menu.copyAndRestore(target:target,editor:check)
        }
        do {
            try Task.checkCancellation()
            try menu.verifyClosure(of:openedMenu)
            guard usage.allowed, try rpc.account() == usage.account,
                  job.matches(try rpc.selectedJob(id)) else { throw Report.paused("复制期间账号、额度或聊天发生变化") }
            try desktop.verify(controls.field)
            let input = try classify(desktop,controls.field,editor:editor)
            try Task.checkCancellation()
            try console.uninterrupted()
            let current = try rpc.usage()
            guard current.attributionIssue == nil, current.account == usage.account,
                  job.matches(try rpc.selectedJob(id)), try rpc.account() == usage.account else {
                throw Report.paused("账号、聊天或最新回合已发生变化")
            }
            try desktop.verify(controls.field)
            try Task.checkCancellation()
            try console.uninterrupted()
            guard usage.allowed, current.allowed else { throw Report.paused("额度快照过期或已受限") }
            try editor.recheck()
            try desktop.verify(controls.field)
            guard try menu.closed() else { throw Report.paused("返回前无法确认标题菜单已收起") }
            try menu.verifyFocus()
            try editor.verifyNow()
            guard usage.allowed, current.allowed else { throw Report.paused("返回时额度快照无效") }
            return "仅诊断 · 复制时聊天链接匹配 · 剪贴板已恢复 · " + input + " · 编辑状态未确认 · 尚未完全排除附件 · 未填写或发送"
        } catch let report as Report {
            switch report {
            case .paused(let reason): throw Report.paused("剪贴板已恢复 · " + reason)
            case .unknown(let reason): throw Report.unknown("剪贴板已恢复 · " + reason)
            case .observed: throw Report.unknown("剪贴板已恢复 · 无法确认复查结果")
            }
        } catch {
            throw Report.unknown("剪贴板已恢复 · 复查中断或无法核实当前回合")
        }
    }

    private static func classify(_ desktop: Desktop, _ field: AXUIElement, editor: LinkEditorCheck) throws -> String {
        let first = try editor.checkedSample { try desktop.sample(field,source:$0) }
        Thread.sleep(forTimeInterval:0.4)
        try desktop.verify(field)
        let second = try editor.checkedSample { try desktop.sample(field,source:$0) }
        switch ComposerSnapshot.classify(first,second) {
        case .observed(let detail): return detail
        case .paused(let reason): throw Report.paused(reason)
        case .unknown(let reason): return "输入未确认 · " + reason
        }
    }
}

// Bind each native action independently. A successful check before opening does not authorize copying.
struct LinkTargetCheck {
    let usage: Usage
    let job: Job
    let readAccount: () throws -> Account?
    let readJob: (UUID) throws -> Job

    func withCurrentTarget<Result>(_ action: () throws -> Result) throws -> Result {
        try Task.checkCancellation()
        guard usage.attributionIssue == nil, usage.allowed,
              try readAccount() == usage.account, job.matches(try readJob(job.id)),
              try readAccount() == usage.account, usage.allowed else {
            throw Report.paused("账号、最新回合或额度已变化")
        }
        try Task.checkCancellation()
        return try action()
    }
}

// This gate only observes non-text signals until the native link has been verified.
struct LinkEditorCheck {
    private let source: String
    private let baseline: EditorPreflight
    private let currentSource: () -> String?
    private let verifyEvents: () throws -> Void
    private let immediate: () throws -> Void
    private let preflight: (String) throws -> EditorPreflight

    static func beforeCopy<Result>(currentSource:@escaping () -> String? = { Activity().source },
                                   sleep:(TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                                   verifyEvents:@escaping () throws -> Void,
                                   verifyNow:@escaping () throws -> Void = {},
                                   preflight:@escaping (String) throws -> EditorPreflight,
                                   copy:(Self) throws -> Result) throws -> (Self,Result) {
        let check: Self
        do {
            try Task.checkCancellation()
            guard let source = currentSource(), !source.isEmpty else { throw Report.unknown("输入源不可读") }
            try verifyEvents()
            try Task.checkCancellation()
            guard currentSource() == source else { throw Report.paused("输入源发生变化或不可读") }
            check = Self(source:source,baseline:try preflight(source),currentSource:currentSource,
                         verifyEvents:verifyEvents,immediate:verifyNow,preflight:preflight)
            try check.verifySignals()
            sleep(0.4)
            try check.recheck()
        } catch let report as Report {
            throw beforeMenuFailure(report,clipboardRead:false)
        } catch is CancellationError {
            throw Report.paused("未打开菜单，未访问剪贴板 · 已取消初筛")
        } catch {
            throw Report.unknown("未打开菜单，未访问剪贴板 · 无法完成输入区初筛")
        }
        return (check,try copy(check))
    }

    static func beforeMenuFailure(_ report:Report, clipboardRead:Bool) -> Report {
        let prefix = clipboardRead ? "未打开菜单，未请求复制 · " : "未打开菜单，未访问剪贴板 · "
        switch report {
        case .paused(let reason): return .paused(prefix + reason)
        case .unknown(let reason): return .unknown(prefix + reason)
        case .observed: return .unknown(prefix + "输入状态未确认")
        }
    }

    func verifyNow() throws {
        try Task.checkCancellation()
        guard currentSource() == source else { throw Report.paused("输入源发生变化或不可读") }
        try immediate()
        try Task.checkCancellation()
    }

    func verifySignals() throws {
        try verifyNow()
        try verifyEvents()
        try verifyNow()
    }

    func checkBaseline(duringMenu read: ((String) throws -> EditorPreflight)? = nil) throws {
        try verifyNow()
        let matches = try read.map { baseline.matchesDuringMenu(try $0(source)) } ?? (preflight(source) == baseline)
        guard matches else { throw Report.paused("输入区初筛信号发生变化") }
        try verifyNow()
    }

    func recheck() throws {
        try verifySignals()
        try checkBaseline()
        try verifySignals()
    }

    func checkedSample(_ read:(String) throws -> ComposerSnapshot) throws -> ComposerSnapshot {
        try recheck()
        let sample = try read(source)
        try verifySignals()
        guard baseline.matches(sample) else { throw Report.paused("输入区与复制前初筛不一致") }
        return sample
    }
}

struct NativeLinkMenu {
    let desktop: Desktop
    let controls: WindowControls

    private func children(_ item: AXUIElement) throws -> [AXUIElement] {
        guard let list = value(item,kAXChildrenAttribute) as? [AXUIElement] else {
            throw Report.unknown("无法核对菜单层级")
        }
        return list
    }

    private func topMenus() throws -> [AXUIElement] {
        try children(desktop.window).filter {
            guard let role = value($0,kAXRoleAttribute) as? String else {
                throw Report.unknown("无法核对窗口内菜单状态")
            }
            return role == "AXMenu"
        }
    }

    func closed() throws -> Bool {
        try topMenus().isEmpty && ConsoleEvidence.flag(value(controls.header,kAXExpandedAttribute)) == false
    }

    // Only a direct submenu chain is eligible. Body links and generic Copy buttons are never followed.
    static func linkItem<Node>(in menu: Node, children: (Node) throws -> [Node],
                               attribute: (Node,String) -> String?, enabled: (Node) -> Bool) throws -> Node {
        var node = menu
        for (role,title) in [("AXMenuItem","复制"),("AXMenu",""),("AXMenuItem","复制深度链接")] {
            let matches = try children(node).filter {
                attribute($0,kAXRoleAttribute) == role && (title.isEmpty || attribute($0,kAXTitleAttribute) == title)
            }
            guard matches.count == 1, let next = matches.first, enabled(next) else {
                throw Report.unknown("没有找到唯一可用的原生复制深度链接菜单")
            }
            node = next
        }
        return node
    }

    // Retry only an absent menu. An ambiguous hierarchy must not be clicked or cancelled.
    static func waitForMenu<Node>(sleep:(TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                                  sample:() throws -> ([Node], Bool)) throws -> Node {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.9
        for index in 0...16 {
            if index != 0 { sleep(0.05) }
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            let (menus, expanded) = try sample()
            guard menus.count <= 1 else { break }
            if expanded, let menu = menus.first { return menu }
        }
        throw Report.unknown("无法确认唯一标题菜单。如有菜单弹出，请手动收起")
    }

    // The menu can disappear before or after AXExpanded changes. Never repeat an action here.
    static func waitForClosure<Node>(of original: Node, same:(Node,Node) -> Bool,
                                    sleep:(TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                                    sample:() throws -> ([Node], Bool?)) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.9
        var disappeared = false
        var collapsed = false
        for index in 0...16 {
            if index != 0 { sleep(0.05) }
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            let (menus, expanded) = try sample()
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            guard let expanded else { throw Report.unknown("标题菜单展开状态不可读") }
            guard menus.count <= 1, menus.allSatisfy({ same($0,original) }),
                  !disappeared || menus.isEmpty, !collapsed || !expanded else {
                throw Report.paused("标题菜单已变化或重新打开，无法确认收起")
            }
            disappeared = menus.isEmpty
            collapsed = !expanded
            if disappeared && collapsed { return }
        }
        throw Report.unknown("未能及时确认标题菜单收起。如仍可见，请手动收起")
    }

    func verifyClosure(of menu: AXUIElement) throws {
        try Self.waitForClosure(of:menu,same:{ CFEqual($0,$1) }) {
            try desktop.console.verify(pid:desktop.pid)
            guard try CFEqual(desktop.window,element(desktop.app,kAXFocusedWindowAttribute)),
                  try CFEqual(controls.field,element(desktop.app,kAXFocusedUIElementAttribute)),
                  ConsoleEvidence.flag(value(controls.field,kAXFocusedAttribute)) == true else {
                throw Report.paused("等待标题菜单收起时窗口或焦点发生变化")
            }
            let menus = try topMenus()
            let expanded = ConsoleEvidence.flag(value(controls.header,kAXExpandedAttribute))
            try Task.checkCancellation()
            try desktop.console.uninterrupted()
            return (menus,expanded)
        }
    }

    func verifyFocus() throws {
        try desktop.console.verify(pid:desktop.pid)
        guard try CFEqual(desktop.window,element(desktop.app,kAXFocusedWindowAttribute)),
              (value(controls.header,kAXTitleAttribute) as? String)?.utf8.elementsEqual(desktop.name.utf8) == true,
              (value(controls.webArea,kAXTitleAttribute) as? String)?.utf8.elementsEqual(desktop.name.utf8) == true,
              try CFEqual(controls.field,element(desktop.app,kAXFocusedUIElementAttribute)),
              ConsoleEvidence.flag(value(controls.field,kAXFocusedAttribute)) == true else {
            throw Report.paused("聊天标题、窗口或输入焦点发生变化")
        }
    }

    private func linkItem(in menu: AXUIElement) throws -> AXUIElement {
        let visible = try topMenus()
        guard visible.count == 1, CFEqual(visible[0],menu),
              ConsoleEvidence.flag(value(controls.header,kAXExpandedAttribute)) == true else {
            throw Report.paused("原标题菜单已变化")
        }
        let item = try Self.linkItem(in:menu,children:children,
                                     attribute:{ value($0,$1) as? String },
                                     enabled:{ ConsoleEvidence.flag(value($0,kAXEnabledAttribute)) == true })
        var actions: CFArray?
        guard AXUIElementCopyActionNames(item,&actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else {
            throw Report.paused("无法确认原菜单项可用")
        }
        return item
    }

    func copyAndRestore(target: LinkTargetCheck, editor: LinkEditorCheck) throws -> AXUIElement {
        let board = NSPasteboard.general
        if #available(macOS 15.4,*), board.accessBehavior != .alwaysAllow {
            throw Report.paused("未确认已有剪贴板读取权限，未打开菜单")
        }
        let original = try LinkClipboard.beforeMenu(board,id:desktop.binding.id)
        // Finish all waits before the final AX checks. Never retry either action.
        func perform(_ element: AXUIElement, in menu: AXUIElement? = nil) throws -> AXError {
            try editor.verifySignals()
            return try target.withCurrentTarget {
                try desktop.verify(controls.field)
                if let menu {
                    guard try CFEqual(element,linkItem(in:menu)) else { throw Report.paused("复制菜单项已变化") }
                    try editor.checkBaseline(duringMenu:{ try desktop.editorPreflight(controls.field,source:$0,titleMenuOpen:true) })
                } else {
                    try editor.checkBaseline()
                }
                try verifyFocus()
                if let menu {
                    guard try CFEqual(element,linkItem(in:menu)) else { throw Report.paused("复制菜单项已变化") }
                } else {
                    guard try closed() else { throw Report.paused("已有菜单或菜单状态不明") }
                }
                try editor.verifyNow()
                guard target.usage.allowed, board.changeCount == original.revision else {
                    throw Report.paused("额度失效或剪贴板发生变化")
                }
                try Task.checkCancellation()
                return AXUIElementPerformAction(element,(menu == nil ? kAXShowMenuAction : kAXPressAction) as CFString)
            }
        }
        let opened: AXError
        do {
            guard try closed() else { throw Report.paused("已有菜单或菜单状态不明") }
            opened = try perform(controls.header)
        } catch let report as Report {
            throw LinkEditorCheck.beforeMenuFailure(report,clipboardRead:true)
        } catch {
            throw Report.paused("未打开菜单，未请求复制 · 账号、回合或输入区复核中断")
        }
        let menu: AXUIElement
        do {
            guard opened == .success else { throw Report.unknown("打开菜单失败") }
            menu = try Self.waitForMenu {
                try Task.checkCancellation()
                try desktop.console.uninterrupted()
                return (try topMenus(),ConsoleEvidence.flag(value(controls.header,kAXExpandedAttribute)) == true)
            }
        } catch {
            throw Report.unknown("未确认标题菜单，未请求复制。如有菜单弹出，请手动收起")
        }
        defer {
            if (try? desktop.console.verify(pid:desktop.pid)) != nil,
               let window = try? element(desktop.app,kAXFocusedWindowAttribute), CFEqual(window,desktop.window),
               ConsoleEvidence.flag(value(controls.header,kAXExpandedAttribute)) == true,
               let remaining = try? topMenus(), remaining.count == 1, CFEqual(remaining[0],menu) {
                _ = AXUIElementPerformAction(menu,kAXCancelAction as CFString)
            }
        }
        let pressed: AXError
        do {
            try desktop.verify(controls.field)
            pressed = try perform(linkItem(in:menu),in:menu)
        } catch Report.paused(let reason), Report.unknown(let reason) {
            throw Report.paused("未请求复制 · " + reason)
        } catch {
            throw Report.paused("未请求复制 · 账号、回合或输入区复核中断")
        }
        // Even cancellation or a late AX response must not skip clipboard cleanup.
        for _ in 0..<60 {
            if board.changeCount != original.revision { break }
            Thread.sleep(forTimeInterval:0.025)
        }
        Thread.sleep(forTimeInterval:0.15)
        try original.restore(on:board,id:desktop.binding.id)
        guard pressed == .success else { throw Report.unknown("剪贴板已恢复 · 复制动作返回异常") }
        return menu
    }
}

// Ephemeral, bounded, plain text only. An empty board and an empty string are distinct.
struct LinkClipboard {
    let revision: Int
    let bytes: Data?

    init(revision: Int, items: [[NSPasteboard.PasteboardType]], load: () -> Data?) throws {
        self.revision = revision
        if items.isEmpty { bytes = nil; return }
        guard items == [[.string]], let data = load(), data.count < 1_048_576,
              String(data:data,encoding:.utf8) != nil else {
            throw Report.paused("请先保存剪贴板内容，再自行复制目标聊天的深度链接")
        }
        bytes = data
    }

    static func read(_ board: NSPasteboard) throws -> Self {
        let revision = board.changeCount
        guard let items = board.pasteboardItems else { throw Report.unknown("剪贴板不可读") }
        let result = try Self(revision:revision,items:items.map(\.types)) { items.first?.data(forType:.string) }
        guard board.changeCount == revision else { throw Report.paused("读取期间剪贴板已变化") }
        return result
    }

    private static func link(_ id: UUID) -> Data {
        Data(("codex://threads/" + id.uuidString.lowercased()).utf8)
    }

    static func beforeMenu(_ board: NSPasteboard, id: UUID) throws -> Self {
        let snapshot = try read(board)
        guard (snapshot.bytes?.isEmpty ?? true) || snapshot.bytes == link(id) else {
            throw Report.paused("请先保存剪贴板内容，再自行复制目标聊天的深度链接")
        }
        return snapshot
    }

    func ownsCopy(_ copy: Self, id: UUID, current: Int) -> Bool {
        copy.revision == revision &+ 1 && current == copy.revision &&
            copy.bytes == Self.link(id)
    }

    func restore(on board: NSPasteboard, id: UUID) throws {
        let item = NSPasteboardItem()
        guard board.changeCount == revision &+ 1,
              bytes == nil || bytes == Self.link(id) || (bytes == Data() && item.setData(Data(),forType:.string)),
              let copy = try? Self.read(board), ownsCopy(copy,id:id,current:board.changeCount),
              board.changeCount == copy.revision else {
            throw Report.unknown("链接不符、复制超时或另有改动。剪贴板内容可能已变化，请检查")
        }
        if bytes == copy.bytes { return } // The fresh copy already matches the previous bytes.
        // NSPasteboard has no compare-and-swap. Recheck ownership before each write; never retry.
        let cleared = board.prepareForNewContents(with:.currentHostOnly)
        guard cleared == copy.revision &+ 1, board.changeCount == cleared,
              bytes == nil || board.writeObjects([item]),
              let restored = try? Self.read(board), restored.bytes == bytes else {
            throw Report.unknown("未能核实剪贴板已恢复，请手动检查")
        }
    }
}
