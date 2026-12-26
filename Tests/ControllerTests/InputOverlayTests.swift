import AppKit
import XCTest
@testable import DesktopProbe

final class InputOverlayTests: XCTestCase {
    private let editor = CGRect(x:100,y:300,width:300,height:80)
    private let main = CGRect(x:0,y:0,width:500,height:500)
    private let cursorBox = CGRect(x:200,y:320,width:23,height:22)
    private let server = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer"

    private func row(_ owner:pid_t, _ layer:Int, _ rect:CGRect) -> [String:Any] {
        ["kCGWindowOwnerPID":owner,"kCGWindowLayer":layer,"kCGWindowBounds":rect.dictionaryRepresentation]
    }
    private var cursor:[String:Any] {
        var item = row(77,InputOverlay.cursorLevel,cursorBox)
        item["kCGWindowOwnerName"] = "Window Server"
        item["kCGWindowName"] = "Cursor"
        return item
    }
    private func check(_ rows:[[String:Any]], allow:Bool = true, path:String? = nil,
                       point:CGPoint? = CGPoint(x:201,y:321)) throws -> CGRect? {
        try InputOverlay.icon(in:rows + [row(101,0,main)],editor:editor,main:main,pid:101,
                              allowCursor:allow,path:{ $0 == 77 ? path ?? self.server : nil },pointer:{ point })
    }

    func testVerifiedCursorOnlySkipsItself() throws {
        XCTAssertNil(try check([cursor]))
        XCTAssertEqual(try check([cursor,row(101,3,cursorBox)]),cursorBox)
        XCTAssertThrowsError(try check([cursor,row(99,20,cursorBox)])) {
            XCTAssertEqual($0 as? Report,.paused("输入区附近有疑似选字浮窗"))
        }
        XCTAssertThrowsError(try check([cursor,row(99,3,cursorBox)]))
        XCTAssertThrowsError(try check([cursor,cursor]))
        XCTAssertThrowsError(try check([cursor],allow:false))
    }

    func testRejectsUnverifiedPointerIdentityAndBounds() {
        for (key,value) in [("kCGWindowOwnerPID",Int32(90) as Any),("kCGWindowLayer",40 as Any),
                            ("kCGWindowOwnerName","WindowServer" as Any),("kCGWindowName","Cursor " as Any),
                            ("kCGWindowBounds",editor.dictionaryRepresentation as Any)] {
            var changed = cursor
            changed[key] = value
            XCTAssertThrowsError(try check([changed]),key)
        }
        XCTAssertThrowsError(try check([cursor],path:"/tmp/WindowServer"))
        XCTAssertThrowsError(try check([cursor],point:nil))
        XCTAssertThrowsError(try check([cursor],point:.zero))
    }
}
