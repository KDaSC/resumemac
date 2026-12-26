import XCTest
@testable import DesktopProbe

final class WindowIdentityTests: XCTestCase {
    private let chatName = "Caf\u{00e9} TEST48034"
    private let equivalent = "Cafe\u{0301} TEST48034"
    private func layout(title: String = "ChatGPT", readOnly: Bool = true, build: String? = "48034",
                        bundle: String = "com.openai.codex", path: String = "/Applications/ChatGPT.app") throws -> WindowIdentity {
        try WindowIdentity(name:chatName,title:title,readOnly:readOnly,bundleID:bundle,path:path,build:build)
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
}
