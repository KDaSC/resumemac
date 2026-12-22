import XCTest
@testable import DesktopProbe

final class ComposerTests: XCTestCase {
    private typealias Sample = ComposerSnapshot
    private func sample(_ text: String = "\n", empty: Bool = true) -> Sample {
        let pairs = [("AXTextArea",""),("AXButton","添加文件等内容"),("AXPopUpButton",""),
                     ("AXImage","上下文用量：5%"),("AXPopUpButton",""),("AXButton","听写"),
                     ("AXButton",empty ? "开启语音聊天" : "发送")]
        let controls = pairs.map { Sample.Control(role:$0.0,label:$0.1,enabled:true) }
        let groups: [Sample.Paragraph] = empty
            ? [.init(classes:["placeholder","before:composer-placeholder"],leaves:[])]
            : [.init(classes:[],leaves:text.components(separatedBy:"\n").map { Data($0.utf8) })]
        return Sample(text:text,selection:NSRange(location:0,length:0),
                      classes:["ProseMirror","ProseMirror-focused"],groups:groups,controls:controls,icon:nil)
    }

    private func blocked(_ a: Sample, _ b: Sample? = nil, line: UInt = #line) {
        if case .observed = Sample.classify(a,b ?? a) { XCTFail("不应分类",line:line) }
    }

    func testEmptyRequiresBothHintsAndVoice() {
        let a = sample()
        XCTAssertEqual(Sample.classify(a,a),.observed("符合空框特征"))
        var b = a
        b.groups[0].classes.remove("before:composer-placeholder")
        blocked(b)
        b = a
        b.controls[6] = sample("test",empty:false).controls[6]
        blocked(b)
        blocked(sample(""))
        var blank = sample("\n\n",empty:false)
        blank.controls = a.controls
        blocked(blank)
        blocked(sample(" \t",empty:false))
    }

    func testUsageLabelIsAnchoredAndBounded() {
        for label in ["上下文用量：0%","上下文用量：99%","上下文用量：100%"] {
            var a = sample()
            a.controls[3] = .init(role:"AXImage",label:label,enabled:nil)
            XCTAssertEqual(Sample.classify(a,a),.observed("符合空框特征"))
        }
        for label in ["上下文用量","上下文用量：101%","上下文用量：-1%","上下文用量：5%\n",
                      "其他上下文用量：5%","上下文用量：5%附件","上下文用量：05%"] {
            var a = sample()
            a.controls[3] = .init(role:"AXImage",label:label,enabled:nil)
            blocked(a)
        }
    }

    func testTextLeavesAndExactUTF8() {
        for text in ["test","第一行\n  e\u{301} 🐈"] {
            let a = sample(text,empty:false)
            XCTAssertEqual(Sample.classify(a,a),.observed("检测到稳定草稿"))
            XCTAssertFalse(Sample.classify(a,a).message.contains(text))
            var b = a
            b.groups[0].leaves = []
            blocked(b)
        }
        var multi = sample("a\nb",empty:false)
        multi.groups = [.init(classes:[],leaves:[Data("a".utf8),Data("b".utf8)])]
        XCTAssertEqual(Sample.classify(multi,multi),.observed("检测到稳定草稿"))
        let measured = sample("1234567\n7654321",empty:false)
        XCTAssertEqual(measured.groups[0].leaves.map(\.count),[7,7])
        XCTAssertEqual(Sample.classify(measured,measured),.observed("检测到稳定草稿"))
        var mismatch = measured
        mismatch.text = "1234567\n\n7654321"
        blocked(mismatch)
        mismatch.text = "1234567\r\n7654321"
        blocked(mismatch)
        mismatch.text = "12345677654321"
        XCTAssertEqual(Sample.classify(mismatch,mismatch),.observed("检测到稳定草稿"))
        multi.groups[0].leaves[0] = Data("a\n".utf8)
        XCTAssertEqual(Sample.classify(multi,multi),.observed("检测到稳定草稿"))
        blocked(sample("é",empty:false),sample("e\u{301}",empty:false))
    }

    func testSelectionStructureAndAttachment() {
        let a = sample("test",empty:false)
        var b = a
        b.selection.location = 2
        blocked(a,b)
        b.selection.length = 1
        blocked(b)
        b = a
        b.controls.append(.init(role:"AXImage",label:"",enabled:nil))
        blocked(b)
        b = a
        b.groups[0].classes.insert("placeholder")
        blocked(a,b)
        blocked(b)
        b = a
        b.controls[6] = .init(role:"AXButton",label:"发送",enabled:false)
        blocked(a,b)
        blocked(b)
        b = a
        b.classes.remove("ProseMirror-focused")
        blocked(b)
    }

    func testOverlayOnlyExactInputSourceIconIsRecognized() {
        func verify(_ layer:Int, _ owner:Bool = true, _ dialog:Bool = true,
                    _ one:Bool = true, _ id:String = "InputSource", _ label:String = "fixture") throws {
            try NearbyWindow(sameProcess:owner,layer:layer,dialog:dialog,singleButton:one,
                             identifier:id,description:label).verifyIcon(source:"fixture")
        }
        XCTAssertNoThrow(try verify(3))
        XCTAssertThrowsError(try verify(20)) { e in
            guard case Report.paused = e else { return XCTFail() }
        }
        XCTAssertThrowsError(try verify(3,false))
        XCTAssertThrowsError(try verify(3,true,false))
        XCTAssertThrowsError(try verify(3,true,true,false))
        XCTAssertThrowsError(try verify(3,true,true,true,"other"))
        XCTAssertThrowsError(try verify(3,true,true,true,"InputSource","other"))
        XCTAssertThrowsError(try verify(4))
    }
}
