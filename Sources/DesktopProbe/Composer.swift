import Foundation

// Ephemeral evidence only. No serialization or logging of field values.
struct ComposerSnapshot {
    struct Control: Equatable {
        let role: String
        let label: String
        let enabled: Bool?
        var verifiedReadOnlySpacer = false
    }
    struct Paragraph: Equatable {
        var classes: Set<String>
        var leaves: [Data]
    }
    var text: String
    var selection: NSRange
    var classes: Set<String>
    var groups: [Paragraph]
    var controls: [Control]
    var icon: CGRect?

    static func classify(_ a: Self, _ b: Self) -> Report {
        guard a.text.utf8.elementsEqual(b.text.utf8) else { return .paused("输入内容发生变化") }
        guard a.selection == b.selection else { return .paused("选区发生变化") }
        guard a.classes == b.classes, a.groups == b.groups, a.controls == b.controls,
              a.icon == b.icon else { return .paused("输入区结构、按钮或输入法图标变化") }
        guard a.classes.isSuperset(of:["ProseMirror","ProseMirror-focused"]) else {
            return .unknown("编辑器或焦点类名不匹配")
        }
        let range = a.selection
        guard range.length == 0, range.location >= 0, range.location <= a.text.utf16.count,
              Range(range,in:a.text) != nil else { return .paused("存在选中内容或选区异常") }
        // Keep the full layout through the comparison above. A 7 ↔ 8 transition must pause.
        var c = a.controls
        if c.count == 8, c[1].verifiedReadOnlySpacer { c.remove(at:1) }
        guard c.map(\.role) == ["AXTextArea","AXButton","AXPopUpButton","AXImage",
                               "AXPopUpButton","AXButton","AXButton"],
              c[1].label == "添加文件等内容", c[3].label.range(
                  of:#"\A上下文用量：(100|[1-9]?[0-9])%\z"#,options:.regularExpression
              ) != nil, c[5].label == "听写"
        else { return .unknown("输入区控件结构异常或存在未确认附件") }
        guard c[6].enabled == true else { return .unknown("末按钮不可用或状态不明") }
        let hints: Set<String> = ["placeholder","before:composer-placeholder"]
        if a.text == "\n", range.location == 0, a.groups.count == 1,
           a.groups[0].classes.isSuperset(of:hints), a.groups[0].leaves.isEmpty,
           c[6].label == "开启语音聊天" {
            return .observed("符合空框特征")
        }
        guard !a.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            return .paused("仅有空白或空框证据不足")
        }
        guard c[6].label == "发送", !a.groups.isEmpty,
              a.groups.allSatisfy({ $0.classes.isDisjoint(with:hints) }),
              a.groups.contains(where:{ !$0.leaves.isEmpty }) else {
            return .unknown("正文、占位与发送按钮不一致")
        }
        // Compare against the original AXValue only. Never synthesize draft content.
        guard a.groups.count == 1, let leaves = a.groups.first?.leaves,
              !leaves.isEmpty, leaves.allSatisfy({ !$0.isEmpty }) else {
            return .unknown("正文段落结构尚未核实")
        }
        let bytes = a.text.utf8
        guard bytes.elementsEqual(leaves.joined()) ||
              (leaves.count > 1 && bytes.elementsEqual(leaves.joined(separator:[UInt8(10)]))) else {
            return .unknown("正文子项与完整值不一致")
        }
        return .observed("检测到稳定草稿")
    }
}

struct NearbyWindow {
    let sameProcess: Bool
    let layer: Int
    let dialog: Bool
    let singleButton: Bool
    let identifier: String?
    let description: String?

    func verifyIcon(source: String) throws {
        if layer == 20 { throw Report.paused("输入区附近有疑似选字浮窗") }
        guard sameProcess, layer == 3, dialog, singleButton, identifier == "InputSource",
              !source.isEmpty, description == source else {
            throw Report.unknown("输入区附近浮窗身份或结构不明")
        }
    }
}
