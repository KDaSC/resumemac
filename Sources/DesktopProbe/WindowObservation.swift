import AppKit

// The optional trial can only obtain handles to elements observed in this session.
package final class WindowObservation {
    private let desktop: Desktop
    package let field: AXUIElement
    private var empty: ComposerSnapshot?
    private var filled: ComposerSnapshot?
    private var send: AXUIElement?
    private let abc = "com.apple.keylayout.ABC"

    package init(id: UUID, title: String, marker: String, pid: pid_t) throws {
        let binding = Binding(id:id, marker:marker)
        _ = try binding.validate(title)
        let d = try Desktop(binding,name:title)
        guard d.pid == pid else { throw Report.paused("前台进程变化") }
        desktop = d
        field = try Probe.waitForBody(retry:true,sample:d.editor)
        try verify()
    }

    package static func abcSelected() -> Bool {
        Activity().source == "com.apple.keylayout.ABC"
    }

    package func verify() throws {
        try desktop.verify(field)
        guard Self.abcSelected(),
              let windows = value(desktop.app,kAXWindowsAttribute) as? [AXUIElement],
              windows.filter({ value($0,kAXMainAttribute) as? Bool == true }).count == 1,
              value(desktop.window,kAXMainAttribute) as? Bool == true else {
            throw Report.paused("主窗口或 ABC 无法核对")
        }
    }

    private func snapshot() throws -> ComposerSnapshot {
        try verify()
        guard let editor = try desktop.editor(), CFEqual(field,editor) else { throw Report.paused("编辑器变化") }
        let frame = try desktop.sample(field,source:abc)
        try verify()
        return frame
    }

    package func lastRead(filled expected: Bool) throws {
        try verify()
        guard let previous = expected ? filled : empty,
              let current = value(field,kAXValueAttribute) as? String,
              current.utf8.elementsEqual(previous.text.utf8),
              try desktop.readSelection(field) == previous.selection else {
            throw Report.paused("最终正文或选区变化")
        }
    }

    package func confirmEmpty() throws {
        let next = try snapshot()
        guard ComposerSnapshot.classify(empty ?? next,next) == .observed("符合空框特征"),
              next.text == "\n", next.selection == NSRange(location:0,length:0)
              else { throw Report.paused("空框证据不完整或有浮窗") }
        var writable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(field,kAXValueAttribute as CFString,&writable) == .success,
              writable.boolValue else { throw Report.unknown("输入区不可定点填写") }
        empty = next
    }

    package func confirmFilled() throws -> AXUIElement {
        let next = try snapshot()
        guard empty != nil, next.text.utf8.elementsEqual("继续".utf8),
              next.icon == empty?.icon, next.selection.length == 0,
              ComposerSnapshot.classify(filled ?? next,next) == .observed("检测到稳定草稿") else {
            throw Report.paused("写后内容或结构不符")
        }
        let group = try element(field,kAXParentAttribute)
        guard let controls = value(group,kAXChildrenAttribute) as? [AXUIElement],
              controls.count == 7, CFEqual(controls[0],field) else { throw Report.unknown("父组变化") }
        let buttons = controls.filter { item in
            value(item,kAXRoleAttribute) as? String == "AXButton" &&
            [kAXTitleAttribute,kAXDescriptionAttribute].contains { value(item,$0) as? String == "发送" }
        }
        var actions: CFArray?
        guard buttons.count == 1, let button = buttons.first, CFEqual(button,controls[6]),
              send.map({ CFEqual($0,button) }) ?? true,
              value(button,kAXEnabledAttribute) as? Bool == true,
              try CFEqual(element(button,kAXWindowAttribute),desktop.window),
              AXUIElementCopyActionNames(button,&actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else {
            throw Report.unknown("无法核对唯一可用发送按钮")
        }
        filled = next
        send = button
        try verify()
        return button
    }
}
