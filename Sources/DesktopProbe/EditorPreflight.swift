import AppKit

// Non-text evidence for the manual link diagnostic only. No positive evidence of idle editing.
struct EditorPreflight: Equatable {
    struct Signals: Equatable {
        let selection: NSRange
        let count: Int
        private let present: Set<String>

        init(selection: NSRange, read: (String) -> (AXError,CFTypeRef?)) throws {
            var available = Set<String>()
            func attribute(_ key: String) throws -> CFTypeRef? {
                let (status,value) = read(key)
                switch status {
                case .noValue, .attributeUnsupported: return nil
                case .success where value != nil:
                    available.insert(key)
                    return value
                default: throw Report.paused("无法核对编辑器状态")
                }
            }
            func range(_ value: CFTypeRef) throws -> NSRange {
                var result = CFRange()
                guard CFGetTypeID(value) == AXValueGetTypeID(),
                      AXValueGetValue(value as! AXValue,.cfRange,&result) else {
                    throw Report.paused("无法核对编辑器范围")
                }
                return NSRange(location:result.location,length:result.length)
            }
            guard let n = try attribute(kAXNumberOfCharactersAttribute) as? NSNumber,
                  CFGetTypeID(n) == CFNumberGetTypeID(), !CFNumberIsFloatType(n),
                  let count = n as? Int, count > 0, count < NSNotFound else { throw Report.paused("输入框字符数无法核对") }
            guard selection.length == 0, (0...count).contains(selection.location) else {
                throw Report.paused("存在选中内容或选区异常")
            }
            guard let ranges = try attribute(kAXSelectedTextRangesAttribute) as? [AnyObject],
                  ranges.count == 1, try range(ranges[0]) == selection else {
                throw Report.paused("编辑器的选区不一致或不可读")
            }
            guard ConsoleEvidence.flag(try attribute(kAXElementBusyAttribute)) == false else {
                throw Report.paused("输入区忙碌或状态不明")
            }
            for key in ["AXMarkedTextRange","AXMarkedRange"] {
                if let value = try attribute(key) {
                    let marked = try range(value)
                    guard marked.length == 0, marked.location == kCFNotFound || marked.location == NSNotFound else {
                        throw Report.paused("可能正在组字或选字")
                    }
                }
            }
            if let value = try attribute("AXBusy"), ConsoleEvidence.flag(value) != false {
                throw Report.paused("输入区忙碌或状态不明")
            }
            // Missing optional attributes remain unknown and differ from explicit negative evidence.
            self.selection = selection
            self.count = count
            present = available
        }
    }

    private let source: String
    private let signals: Signals
    private let classes: Set<String>
    private let paragraph: Set<String>
    private let leafCount: Int
    private let controls: [ComposerSnapshot.Control]
    private var icon: CGRect?

    init(source: String, signals: Signals, classes: Set<String>, paragraph: Set<String>,
         leafCount: Int, controls: [ComposerSnapshot.Control], icon: CGRect?) throws {
        guard !source.isEmpty, classes.isSuperset(of:["ProseMirror","ProseMirror-focused"]) else {
            throw Report.paused("无法确认输入源或编辑器焦点")
        }
        var c = controls
        if c.count == 8, c[1] == .init(role:"AXGroup",label:"",enabled:true,verifiedReadOnlySpacer:true) {
            c.remove(at:1)
        }
        guard c.map(\.role) == ["AXTextArea","AXButton","AXPopUpButton","AXImage",
                                "AXPopUpButton","AXButton","AXButton"],
              c.allSatisfy({ $0.enabled == true }), c[1].label == "添加文件等内容",
              !c[2].label.isEmpty, !c[4].label.isEmpty,
              c[3].label.range(of:#"\A上下文用量：(100|[1-9]?[0-9])%\z"#,options:.regularExpression) != nil,
              c[5].label == "听写" else {
            throw Report.paused("输入区控件结构异常或存在未确认附件")
        }
        let hints: Set<String> = ["placeholder","before:composer-placeholder"]
        let empty = leafCount == 0 && signals.count == 1 && signals.selection.location == 0 &&
            paragraph.isSuperset(of:hints) && c[6].label == "开启语音聊天"
        let draft = leafCount > 0 && leafCount <= signals.count && paragraph.isDisjoint(with:hints) &&
            c[6].label == "发送"
        guard empty || draft else { throw Report.paused("输入区占位、文字结构或按钮不一致") }
        self.source = source
        self.signals = signals
        self.classes = classes
        self.paragraph = paragraph
        self.leafCount = leafCount
        self.controls = controls
        self.icon = icon
    }

    func matchesDuringMenu(_ sample: Self) -> Bool {
        var expected = self
        expected.icon = nil
        return expected == sample
    }

    // Only compare metadata shared with the post-link sample. Its text still needs full classification.
    func matches(_ sample: ComposerSnapshot) -> Bool {
        sample.selection == signals.selection && sample.text.utf16.count == signals.count &&
        sample.classes == classes && sample.groups.count == 1 && sample.groups[0].classes == paragraph &&
        sample.groups[0].leaves.count == leafCount && sample.icon == icon &&
        sample.controls.first?.role == "AXTextArea" && sample.controls.first?.enabled == true &&
        sample.controls.dropFirst() == controls.dropFirst()
    }
}
