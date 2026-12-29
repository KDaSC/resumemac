import AppKit
import XCTest
@testable import DesktopProbe

final class EditorPreflightTests: XCTestCase {
    private let hints: Set<String> = ["placeholder","before:composer-placeholder"]

    private func sample(_ text: String = "\n") -> ComposerSnapshot {
        let empty = text == "\n"
        let pairs = [("AXTextArea",""),("AXButton","添加文件等内容"),("AXPopUpButton","模式"),
                     ("AXImage","上下文用量：5%"),("AXPopUpButton","模型"),("AXButton","听写"),
                     ("AXButton",empty ? "开启语音聊天" : "发送")]
        return .init(text:text,selection:NSRange(location:empty ? 0 : text.utf16.count,length:0),
                     classes:["ProseMirror","ProseMirror-focused"],
                     groups:[.init(classes:empty ? ["placeholder","before:composer-placeholder"] : [],
                                   leaves:empty ? [] : [Data(text.utf8)])],
                     controls:pairs.map { .init(role:$0.0,label:$0.1,enabled:true) },icon:nil)
    }

    private func preflight(_ sample: ComposerSnapshot, values: [String:Any] = [:],
                           omit: String? = nil, missing: AXError = .attributeUnsupported) throws -> EditorPreflight {
        let signals = try EditorPreflight.Signals(selection:sample.selection) { key in
            XCTAssertFalse(["AXValue","AXSelectedText","AXStringForRange","AXMarkedText"].contains(key))
            if key == omit { return (missing,nil) }
            if let raw = values[key] { return (.success,raw as AnyObject) }
            if key == "AXNumberOfCharacters" { return (.success,NSNumber(value:sample.text.utf16.count)) }
            if key == "AXSelectedTextRanges" { return (.success,[range(sample.selection.location,0)] as NSArray) }
            if key == "AXElementBusy" { return (.success,kCFBooleanFalse) }
            return (missing,nil)
        }
        return try .init(source:"test",signals:signals,classes:sample.classes,
                         paragraph:sample.groups[0].classes,leafCount:sample.groups[0].leaves.count,
                         controls:sample.controls,icon:sample.icon)
    }

    private func range(_ location: Int, _ length: Int) -> AXValue {
        var r = CFRange(location:location,length:length)
        return AXValueCreate(.cfRange,&r)!
    }

    private func controls(_ button: String = "发送") -> [ComposerSnapshot.Control] {
        let roles = ["AXTextArea","AXButton","AXPopUpButton","AXImage","AXPopUpButton","AXButton","AXButton"]
        let labels = ["","添加文件等内容","模式","上下文用量：5%","模型","听写",button]
        return zip(roles,labels).map { .init(role:$0,label:$1,enabled:true) }
    }

    private func makePreflight(paragraphs: [Set<String>], leaves: [Int],
                               characters: Int? = nil, selectionLocation: Int? = nil,
                               button: String = "发送",
                               allowMultiple: Bool? = true) throws -> EditorPreflight {
        let count = characters ?? max(leaves.reduce(0,+),1)
        let selection = NSRange(location:selectionLocation ?? count,length:0)
        let signals = try EditorPreflight.Signals(selection:selection) { key in
            switch key {
            case "AXNumberOfCharacters": return (.success,NSNumber(value:count))
            case "AXSelectedTextRanges": return (.success,[self.range(selection.location,0)] as NSArray)
            case "AXElementBusy": return (.success,kCFBooleanFalse)
            default: return (.attributeUnsupported,nil)
            }
        }
        let controls = self.controls(button)
        if let allowMultiple {
            return try .init(source:"test",signals:signals,
                             classes:["ProseMirror","ProseMirror-focused"],
                             paragraphs:paragraphs,leafCounts:leaves,controls:controls,icon:nil,
                             allowsMultipleParagraphs:allowMultiple)
        }
        return try .init(source:"test",signals:signals,
                         classes:["ProseMirror","ProseMirror-focused"],
                         paragraphs:paragraphs,leafCounts:leaves,controls:controls,icon:nil)
    }

    private func assertPaused(_ expression: @autoclosure () throws -> EditorPreflight,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file:file, line:line) { error in
            guard case .paused = error as? Report else {
                return XCTFail("应暂停",file:file,line:line)
            }
        }
    }

    func testEmptyAndStableDraftMatchOnlySharedMetadata() throws {
        for sample in [sample(),sample("测试🐈")] {
            let first = try preflight(sample)
            XCTAssertEqual(first,try preflight(sample))
            XCTAssertTrue(first.matches(sample))
            var changed = sample
            changed.text += "a"
            XCTAssertFalse(first.matches(changed))
            changed = sample
            changed.groups[0].leaves.append(Data())
            XCTAssertFalse(first.matches(changed))
            changed = sample
            changed.icon = .zero
            XCTAssertFalse(first.matches(changed))
        }
    }

    func testRejectSelectionInvalidCountAndContradictoryRanges() throws {
        var draft = sample("ab")
        XCTAssertNoThrow(try preflight(draft,values:["AXSelectedTextRanges":[range(2,0)]]))
        XCTAssertThrowsError(try preflight(draft,values:["AXSelectedTextRanges":[range(1,0)]]))
        XCTAssertThrowsError(try preflight(draft,values:["AXSelectedTextRanges":[range(2,0),range(0,1)]]))
        for bad in [true,0,1,2.0,"2"] as [Any] {
            XCTAssertThrowsError(try preflight(draft,values:["AXNumberOfCharacters":bad]))
        }
        draft.selection = NSRange(location:0,length:1)
        XCTAssertThrowsError(try preflight(draft))
    }

    func testRejectMarkedBusyAndFailedReadsWithoutTreatingMissingAsIdle() throws {
        let a = sample()
        let unknown = try preflight(a,missing:.noValue)
        XCTAssertNotEqual(unknown,try preflight(a,values:["AXMarkedRange":range(kCFNotFound,0)]))
        for key in ["AXElementBusy","AXNumberOfCharacters","AXSelectedTextRanges"] {
            XCTAssertThrowsError(try preflight(a,omit:key))
            XCTAssertThrowsError(try preflight(a,omit:key,missing:.noValue))
        }
        XCTAssertThrowsError(try preflight(a,missing:.cannotComplete))
        for key in ["AXElementBusy","AXBusy"] {
            XCTAssertThrowsError(try preflight(a,values:[key:true]))
            XCTAssertThrowsError(try preflight(a,values:[key:0]))
        }
        for key in ["AXMarkedTextRange","AXMarkedRange"] {
            XCTAssertThrowsError(try preflight(a,values:[key:range(0,1)]))
            XCTAssertThrowsError(try preflight(a,values:[key:"bad"]))
        }
    }

    func testRejectAttachmentsAndPreserveSevenEightTransition() throws {
        let a = sample(), first = try preflight(a)
        var b = a
        b.controls.insert(.init(role:"AXGroup",label:"",enabled:true),at:1)
        XCTAssertThrowsError(try preflight(b))
        b.controls[1].verifiedReadOnlySpacer = true
        XCTAssertNotEqual(first,try preflight(b))
        XCTAssertFalse(first.matches(b))
        b.controls.append(.init(role:"AXImage",label:"",enabled:nil))
        XCTAssertThrowsError(try preflight(b))
    }

    func testRejectMissingFocusAndContradictoryButtonsOrPlaceholder() {
        var a = sample()
        a.classes.remove("ProseMirror-focused")
        XCTAssertThrowsError(try preflight(a))
        a = sample()
        a.controls[6] = sample("a").controls[6]
        XCTAssertThrowsError(try preflight(a))
        a = sample("a")
        a.groups[0].classes.insert("placeholder")
        XCTAssertThrowsError(try preflight(a))
        a = sample("a")
        a.controls[6] = .init(role:"AXButton",label:"发送",enabled:false)
        XCTAssertThrowsError(try preflight(a))
    }

    func testMultipleParagraphsKeepEmptyOrderAndStylesInSnapshot() throws {
        let text: Set<String> = ["paragraph"]
        let strong: Set<String> = ["paragraph","strong"]
        let middle = try makePreflight(paragraphs:[text,[],text],leaves:[2,0,1],characters:5)
        XCTAssertEqual(middle.structure,.multiple)
        XCTAssertEqual(middle,try makePreflight(paragraphs:[text,[],text],leaves:[2,0,1],characters:5))
        XCTAssertNoThrow(try makePreflight(paragraphs:[[],text],leaves:[0,2],characters:3))
        XCTAssertNoThrow(try makePreflight(paragraphs:[text,[]],leaves:[2,0],characters:3))
        let consecutive = try makePreflight(paragraphs:[text,[],[],text],leaves:[2,0,0,1],characters:6)
        XCTAssertNotEqual(middle,consecutive)
        let ordered = try makePreflight(paragraphs:[text,text],leaves:[1,3],characters:5)
        let swapped = try makePreflight(paragraphs:[text,text],leaves:[3,1],characters:5)
        XCTAssertNotEqual(ordered,swapped)
        let restyled = try makePreflight(paragraphs:[text,strong],leaves:[1,3],characters:5)
        XCTAssertNotEqual(ordered,restyled)
        let swappedStyles = try makePreflight(paragraphs:[strong,text],leaves:[1,3],characters:5)
        XCTAssertNotEqual(restyled,swappedStyles)
    }

    func testMultipleParagraphsRejectPlaceholderAllEmptyAndInconsistentStates() throws {
        let text: Set<String> = ["paragraph"]
        assertPaused(try makePreflight(paragraphs:[text,hints],leaves:[2,1],characters:4))
        assertPaused(try makePreflight(paragraphs:[hints,text],leaves:[0,2],characters:3))
        assertPaused(try makePreflight(paragraphs:[text,text],leaves:[0,0],characters:2))
        assertPaused(try makePreflight(paragraphs:[text,[],text],leaves:[0,0,0],characters:3))
        assertPaused(try makePreflight(paragraphs:[text,text],leaves:[2,0],characters:3,
                                       button:"开启语音聊天"))
        assertPaused(try makePreflight(paragraphs:[text,text],leaves:[2,2],characters:3))
    }

    func testMultipleParagraphBoundsRejectNegativeOverflowAndExcess() throws {
        let text: Set<String> = ["paragraph"]
        assertPaused(try makePreflight(paragraphs:[],leaves:[],characters:1))
        assertPaused(try makePreflight(paragraphs:[text,text],leaves:[1],characters:2))
        assertPaused(try makePreflight(paragraphs:Array(repeating:text,count:129),
                                       leaves:Array(repeating:1,count:129),characters:200))
        assertPaused(try makePreflight(paragraphs:[text,text],leaves:[-1,1],characters:3))
        assertPaused(try makePreflight(paragraphs:[text,text],leaves:[Int.max,1],characters:3))
        assertPaused(try makePreflight(paragraphs:[text,text],leaves:[200,57],characters:300))
        XCTAssertNoThrow(try makePreflight(paragraphs:Array(repeating:text,count:128),
                                          leaves:Array(repeating:2,count:128),characters:256))
    }

    func testSingleParagraphDegradesAndMultipleNeverConfirmsSample() throws {
        let single = try makePreflight(paragraphs:[["paragraph"]],leaves:[2],characters:2,
                                       allowMultiple:true)
        XCTAssertEqual(single.structure,.single)
        let placeholder = try makePreflight(paragraphs:[hints],leaves:[0],characters:1,
                                            selectionLocation:0,button:"开启语音聊天",
                                            allowMultiple:true)
        XCTAssertEqual(placeholder.structure,.single)
        assertPaused(try makePreflight(paragraphs:[hints],leaves:[0],characters:1,
                                       selectionLocation:0,button:"发送",allowMultiple:true))
        let multi = try makePreflight(paragraphs:[[],[]],leaves:[1,1],characters:2,allowMultiple:true)
        let snapshot = ComposerSnapshot(
            text:"ab",selection:NSRange(location:2,length:0),
            classes:["ProseMirror","ProseMirror-focused"],
            groups:[.init(classes:[],leaves:[Data("a".utf8)]),
                    .init(classes:[],leaves:[Data("b".utf8)])],
            controls:controls(),icon:nil)
        XCTAssertFalse(multi.matches(snapshot))
    }

    func testDefaultAndManualMenuGateKeepSingleParagraphOnly() throws {
        let multi: [Set<String>] = [[],[]]
        assertPaused(try makePreflight(paragraphs:multi,leaves:[1,1],characters:2,
                                       allowMultiple:false))
        assertPaused(try makePreflight(paragraphs:multi,leaves:[1,1],characters:2,
                                       allowMultiple:nil))
        XCTAssertEqual(try makePreflight(paragraphs:[[]],leaves:[1],characters:1,
                                         allowMultiple:false).structure,.single)
        XCTAssertFalse(Desktop.allowsMultipleParagraphs(requested:false,titleMenuOpen:false))
        XCTAssertFalse(Desktop.allowsMultipleParagraphs(requested:false,titleMenuOpen:true))
        XCTAssertFalse(Desktop.allowsMultipleParagraphs(requested:true,titleMenuOpen:true))
        XCTAssertTrue(Desktop.allowsMultipleParagraphs(requested:true,titleMenuOpen:false))
    }
}
