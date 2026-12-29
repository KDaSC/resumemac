import AppKit
import XCTest
@testable import DesktopProbe

final class WindowIdentityTests: XCTestCase {
    private let chatName = "Caf\u{00e9} TEST48034"
    private let equivalent = "Cafe\u{0301} TEST48034"
    private func layout(title: String = "ChatGPT", readOnly: Bool = true, build: String? = "48034",
                        bundle: String = "com.openai.codex", path: String = "/Applications/ChatGPT.app",
                        diagnostic: Bool = false) throws -> WindowIdentity {
        try WindowIdentity(name:chatName,title:title,readOnly:readOnly,bundleID:bundle,path:path,
                           build:build,diagnostic49173:diagnostic)
    }

    func testGenericTitleRestrictedToObservedReadOnlyBuild() throws {
        let fixture = try layout()
        XCTAssertEqual(try fixture.headerIndex(pages:[chatName],headers:["其他",chatName]),1)
        XCTAssertThrowsError(try layout(readOnly:false))
        XCTAssertThrowsError(try layout(build:"46709"))
        XCTAssertThrowsError(try layout(build:nil))
        XCTAssertThrowsError(try layout(bundle:"other.app"))
        XCTAssertThrowsError(try layout(path:"/tmp/ChatGPT.app"))
        XCTAssertThrowsError(try layout(title:"ChatGPT "))
    }

    func testPageAndHeaderMustBeUniqueAndByteExact() throws {
        let fixture = try layout()
        for pages: [String?] in [[],[nil],[equivalent],["另一个聊天"],[chatName,chatName],[chatName,"other"]] {
            XCTAssertThrowsError(try fixture.headerIndex(pages:pages,headers:[chatName]))
        }
        for headers in [[],[equivalent],[chatName,chatName],[chatName,equivalent],["other"]] {
            XCTAssertThrowsError(try fixture.headerIndex(pages:[chatName],headers:headers))
        }
    }

    func testLegacyRequiresExactNativeTitleAndSingleExactHeader() throws {
        let old = try layout(title:chatName,readOnly:false,build:"46709")
        XCTAssertEqual(try old.headerIndex(pages:[nil],headers:[chatName]),0)
        XCTAssertThrowsError(try layout(title:equivalent,readOnly:false,build:"46709"))
        XCTAssertThrowsError(try old.headerIndex(pages:[chatName],headers:[equivalent]))
        XCTAssertThrowsError(try old.headerIndex(pages:[chatName],headers:[chatName,chatName]))
    }

    func testHeaderAndEditorMustReachTheSamePageWithoutCrossingLinks() throws {
        let fixture = try layout()
        let roles = ["bar":"AXToolbar","group":"AXGroup","page":"AXWebArea",
                     "stale":"AXWebArea","link":"AXLink","window":"AXWindow"]
        func check(_ replacement:[String:String]) throws {
            let parents = ["header":"bar","bar":"page","editor":"group","group":"page","link":"page"]
                .merging(replacement) { _,new in new }
            try fixture.checkParents(header:"header",field:"editor",web:"page",
                                     parent:{ parents[$0] ?? "window" },role:{ roles[$0] },equal: ==)
        }
        try check([:])
        for bad in [["bar":"stale"],["group":"stale"],["bar":"link"],["header":"group"],
                    ["editor":"window"],["group":"group"]] {
            XCTAssertThrowsError(try check(bad))
        }
    }

    func testDiagnostic49173RejectsDefaultWritesAndUnofficialIdentity() throws {
        XCTAssertThrowsError(try layout(build:"49173"))
        XCTAssertThrowsError(try layout(readOnly:false, build:"49173", diagnostic:true))
        XCTAssertThrowsError(try layout(build:"49173", bundle:"other.app", diagnostic:true))
        XCTAssertThrowsError(try layout(build:"49173", path:"/tmp/ChatGPT.app", diagnostic:true))
        XCTAssertThrowsError(try layout(build:"49173", path:"/Applications/ChatGPT.app/", diagnostic:true))
        for build: String? in ["49172","48035","46709",nil] {
            XCTAssertThrowsError(try layout(build:build, diagnostic:true))
        }
        XCTAssertThrowsError(try layout(title:"ChatGPT ", build:"49173", diagnostic:true))
        XCTAssertThrowsError(try layout(title:chatName, readOnly:true, build:"49173", diagnostic:true))
        XCTAssertThrowsError(try layout(title:chatName, readOnly:false, build:"49173"))
        XCTAssertNoThrow(try layout(build:"48034", diagnostic:true))
        XCTAssertNil(try layout(build:"48034").diagnosticBuild)
        XCTAssertEqual(try layout(build:"49173", diagnostic:true).diagnosticBuild, "49173")
        XCTAssertEqual(try layout(title:chatName, readOnly:false, build:"46709")
            .headerIndex(pages:[nil], headers:[chatName]), 0)
    }

    func testDiagnostic49173RequiresUniqueExactTitlesAndToolbarOwnership() throws {
        let fixture = try layout(build:"49173", diagnostic:true)
        XCTAssertEqual(try fixture.headerIndex(pages:[chatName], headers:["其他",chatName]), 1)
        for pages: [String?] in [[],[nil],[equivalent],["另一个聊天"],[chatName,chatName],[chatName,"other"]] {
            XCTAssertThrowsError(try fixture.headerIndex(pages:pages, headers:[chatName]), "\(pages)")
        }
        for headers in [[],[equivalent],[chatName,chatName],[chatName,equivalent],["other"]] {
            XCTAssertThrowsError(try fixture.headerIndex(pages:[chatName], headers:headers), "\(headers)")
        }
        let roles = ["bar":"AXToolbar","group":"AXGroup","page":"AXWebArea",
                     "stale":"AXWebArea","window":"AXWindow"]
        func check(_ replacement:[String:String]) throws {
            let parents = ["header":"bar","bar":"page","editor":"group","group":"page"]
                .merging(replacement) { _,new in new }
        try fixture.checkParents(header:"header",field:"editor",web:"page",
                                 parent:{ parents[$0] ?? "window" },role:{ roles[$0] },equal: ==)
        }
        try check([:])
        for bad in [["bar":"stale"],["group":"stale"],["header":"group"],["editor":"window"]] {
            XCTAssertThrowsError(try check(bad), "\(bad)")
        }
    }

    func testDiagnostic49173FieldFailureIsAnonymousAndTitleProtected() throws {
        let diagnostic = try layout(build:"49173", diagnostic:true)
        let cases: [(textAreas: Int, textFields: Int, role: String?, contained: Bool?,
                     issue: String, bounds: String?)] = [
            (0, 0, nil, nil, "none", nil),
            (2, 1, nil, nil, "multiple", nil),
            (0, 1, "AXTextField", true, "nonTextArea", "true"),
            (1, 0, "AXTextArea", false, "sizeOrPosition", "false"),
            (1, 0, "AXTextArea", nil, "sizeOrPosition", "unknown")
        ]
        for item in cases {
            var titleChecks = 0
            let report = try Desktop.fieldFailure(
                textAreaCount:item.textAreas, textFieldCount:item.textFields,
                uniqueRole:item.role, boundsContains:item.contained,
                diagnosticBuild:"49173", verifyHeader:{
                    titleChecks += 1
                    _ = try diagnostic.headerIndex(pages:[chatName],
                                                   headers:["其他",chatName])
                })
            guard case .unknown(let reason) = report else {
                return XCTFail("失败类别不应改变")
            }
            XCTAssertEqual(titleChecks, 1)
            XCTAssertTrue(reason.hasPrefix("无法确认唯一的窗口内输入区 "))
            let fields = reason.split(separator:" ").map(String.init)
            for field in ["inputFieldIssue=\(item.issue)",
                          "axTextAreaCount=\(item.textAreas)",
                          "axTextFieldCount=\(item.textFields)",
                          "readOnly=true", "dispatch=false"] {
                XCTAssertTrue(fields.contains(field), field)
            }
            let bounds = item.bounds.map { "boundsContains=\($0)" }
            XCTAssertEqual(fields.contains { $0.hasPrefix("boundsContains=") }, bounds != nil)
            if let bounds { XCTAssertTrue(fields.contains(bounds), bounds) }
            for secret in [chatName, "ChatGPT", "AXValue", "title", "id="] {
                XCTAssertFalse(reason.contains(secret), secret)
            }
        }

        for build: String? in [nil, "48034"] {
            var titleChecks = 0
            let report = Desktop.fieldFailure(
                textAreaCount:0, textFieldCount:0, uniqueRole:nil,
                boundsContains:nil, diagnosticBuild:build, verifyHeader:{
                    titleChecks += 1
                })
            XCTAssertEqual(report, .unknown("无法确认唯一的窗口内输入区"))
            XCTAssertEqual(titleChecks, 0)
        }

        let titleFailures: [(pages: [String?], headers: [String], expected: Report)] = [
            ([nil], [chatName], .paused("当前网页标题与原聊天不一致")),
            ([chatName], [chatName, chatName],
             .paused("顶部当前聊天缺失、重复或与原聊天不一致")),
            ([chatName, chatName], [chatName], .unknown("无法确认唯一网页区域"))
        ]
        for failure in titleFailures {
            XCTAssertThrowsError(try Desktop.fieldFailure(
                textAreaCount:0, textFieldCount:0, uniqueRole:nil,
                boundsContains:nil, diagnosticBuild:"49173", verifyHeader:{
                    _ = try diagnostic.headerIndex(pages:failure.pages, headers:failure.headers)
                })) { error in
                XCTAssertEqual(error as? Report, failure.expected)
                if case .paused(let reason)? = error as? Report {
                    XCTAssertFalse(reason.contains("inputFieldIssue"))
                    XCTAssertFalse(reason.contains("dispatch=false"))
                }
            }
        }
    }

    func testReadOnlySpacerRejectsDiagnosticBuildWithoutReadingItsControls() throws {
        let diagnostic = try layout(build:"49173", diagnostic:true)
        XCTAssertThrowsError(try Desktop.readOnlySpacer(identity:diagnostic, read:{ _ in
            XCTFail("不应读取未验收版本的额外控件")
            return (.noValue,nil)
        }, actions:{
            XCTFail("不应读取未验收版本的额外控件动作")
            return nil
        }))
    }
}
