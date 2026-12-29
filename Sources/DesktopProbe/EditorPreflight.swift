import AppKit

// Non-text evidence for passive observation and the manual link diagnostic.
struct EditorPreflight: Equatable {
    enum Structure: String, Equatable {
        case single
        case multiple
    }

    struct Signals: Equatable {
        let selection: NSRange
        let count: Int
        private let present: Set<String>
        var explicitNoMark: Bool { !present.isDisjoint(with: ["AXMarkedTextRange","AXMarkedRange"]) }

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
    var explicitNoMark: Bool { signals.explicitNoMark }
    private let classes: Set<String>
    private let paragraphs: [Set<String>]
    private let leafCounts: [Int]
    private let controls: [ComposerSnapshot.Control]
    private var icon: CGRect?
    var structure: Structure { paragraphs.count == 1 ? .single : .multiple }

    init(source: String, signals: Signals, classes: Set<String>, paragraph: Set<String>,
         leafCount: Int, controls: [ComposerSnapshot.Control], icon: CGRect?) throws {
        try self.init(source:source,signals:signals,classes:classes,paragraphs:[paragraph],
                      leafCounts:[leafCount],controls:controls,icon:icon)
    }

    init(source: String, signals: Signals, classes: Set<String>,
         paragraphs: [Set<String>], leafCounts: [Int],
         controls: [ComposerSnapshot.Control], icon: CGRect?,
         allowsMultipleParagraphs: Bool = false) throws {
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
        guard paragraphs.count == leafCounts.count, (1...128).contains(paragraphs.count),
              leafCounts.allSatisfy({ $0 >= 0 }) else {
            throw Report.paused("输入区段落结构异常")
        }
        var totalLeaves = 0
        for leafCount in leafCounts {
            let (sum, overflow) = totalLeaves.addingReportingOverflow(leafCount)
            guard !overflow, sum <= 256 else { throw Report.paused("输入区段落结构超出检查范围") }
            totalLeaves = sum
        }
        let hints: Set<String> = ["placeholder","before:composer-placeholder"]
        if paragraphs.count == 1 {
            let paragraph = paragraphs[0], leafCount = leafCounts[0]
            let empty = leafCount == 0 && signals.count == 1 && signals.selection.location == 0 &&
                paragraph.isSuperset(of:hints) && c[6].label == "开启语音聊天"
            let draft = leafCount > 0 && leafCount <= signals.count &&
                paragraph.isDisjoint(with:hints) && c[6].label == "发送"
            guard empty || draft else { throw Report.paused("输入区占位、文字结构或按钮不一致") }
        } else {
            guard allowsMultipleParagraphs else {
                throw Report.paused("输入区段落结构尚未核实")
            }
            // Multi-paragraph evidence proves layout consistency only.
            guard c[6].label == "发送", paragraphs.allSatisfy({ $0.isDisjoint(with:hints) }),
                  leafCounts.contains(where:{ $0 > 0 }), totalLeaves <= signals.count else {
                throw Report.paused("多段占位、文字结构或按钮不一致")
            }
        }
        self.source = source
        self.signals = signals
        self.classes = classes
        self.paragraphs = paragraphs
        self.leafCounts = leafCounts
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
        guard paragraphs.count == 1 else { return false }
        return sample.selection == signals.selection && sample.text.utf16.count == signals.count &&
        sample.classes == classes && sample.groups.count == 1 &&
        sample.groups[0].classes == paragraphs[0] &&
        sample.groups[0].leaves.count == leafCounts[0] && sample.icon == icon &&
        sample.controls.first?.role == "AXTextArea" && sample.controls.first?.enabled == true &&
        sample.controls.dropFirst() == controls.dropFirst()
    }
}
