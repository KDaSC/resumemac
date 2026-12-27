import AppKit
import XCTest
@testable import DesktopProbe

final class EditorPreflightTests: XCTestCase {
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
}
