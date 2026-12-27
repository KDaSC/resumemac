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
        let menu = NativeLinkMenu(desktop:desktop,controls:controls)
        let openedMenu = try menu.copyAndRestore(usage:usage)
        do {
            try Task.checkCancellation()
            try menu.verifyClosure(of:openedMenu)
            guard usage.allowed, try rpc.account() == usage.account,
                  job.matches(try rpc.selectedJob(id)) else { throw Report.paused("复制期间账号、额度或聊天发生变化") }
            try desktop.verify(controls.field)
            let input = try classify(desktop,controls.field)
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
            guard try menu.closed() else { throw Report.paused("返回前无法确认标题菜单已收起") }
            try Task.checkCancellation()
            try console.uninterrupted()
            return "仅诊断 · 复制时聊天链接匹配 · 剪贴板已恢复 · " + input + " · 未填写或发送"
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

    private static func classify(_ desktop: Desktop, _ field: AXUIElement) throws -> String {
        guard let source = Activity().source, !source.isEmpty else { return "输入源未知" }
        let first = try desktop.sample(field,source:source)
        Thread.sleep(forTimeInterval:0.4)
        try desktop.verify(field)
        let second = try desktop.sample(field,source:source)
        guard Activity().source == source else { throw Report.paused("输入源发生变化") }
        switch ComposerSnapshot.classify(first,second) {
        case .observed(let detail): return detail + " · 编辑状态未确认"
        case .paused(let reason): throw Report.paused(reason)
        case .unknown(let reason): return "输入未确认 · " + reason
        }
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

    func copyAndRestore(usage: Usage) throws -> AXUIElement {
        let board = NSPasteboard.general
        if #available(macOS 15.4,*), board.accessBehavior != .alwaysAllow {
            throw Report.paused("未确认已有剪贴板读取权限，未打开菜单")
        }
        let original = try LinkClipboard.beforeMenu(board,id:desktop.binding.id)
        try desktop.verify(controls.field)
        guard try closed(), usage.allowed, board.changeCount == original.revision else {
            throw Report.paused("已有菜单、额度失效或剪贴板发生变化")
        }
        try Task.checkCancellation()
        try desktop.console.uninterrupted()
        let opened = AXUIElementPerformAction(controls.header,kAXShowMenuAction as CFString)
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
        try desktop.verify(controls.field)
        let item = try Self.linkItem(in:menu,children:children,
                                     attribute:{ value($0,$1) as? String },
                                     enabled:{ ConsoleEvidence.flag(value($0,kAXEnabledAttribute)) == true })
        var actions: CFArray?
        let visible = try topMenus()
        guard visible.count == 1, CFEqual(visible[0],menu),
              ConsoleEvidence.flag(value(controls.header,kAXExpandedAttribute)) == true,
              AXUIElementCopyActionNames(item,&actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true,
              try CFEqual(desktop.window,element(desktop.app,kAXFocusedWindowAttribute)),
              (value(controls.header,kAXTitleAttribute) as? String)?.utf8.elementsEqual(desktop.name.utf8) == true,
              (value(controls.webArea,kAXTitleAttribute) as? String)?.utf8.elementsEqual(desktop.name.utf8) == true,
              try CFEqual(controls.field,element(desktop.app,kAXFocusedUIElementAttribute)) else {
            throw Report.paused("标题菜单或输入焦点变化，未复制")
        }
        try desktop.console.verify(pid:desktop.pid)
        try Task.checkCancellation()
        guard usage.allowed, value(item,kAXRoleAttribute) as? String == "AXMenuItem",
              value(item,kAXTitleAttribute) as? String == "复制深度链接",
              ConsoleEvidence.flag(value(item,kAXEnabledAttribute)) == true else {
            throw Report.paused("菜单或额度已变化，未复制")
        }
        try desktop.console.uninterrupted()
        try Task.checkCancellation()
        guard board.changeCount == original.revision else { throw Report.paused("剪贴板已变化，未复制") }
        let pressed = AXUIElementPerformAction(item,kAXPressAction as CFString)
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
