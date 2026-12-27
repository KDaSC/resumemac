import AppKit
import XCTest
@testable import DesktopProbe

final class NativeLinkProbeTests: XCTestCase {
    private let id = UUID(uuidString:"11111111-aaaa-4111-8111-111111111111")!

    func testOnlyTheUniqueEnabledNativeMenuPathIsSelected() throws {
        let roles = ["copy":"AXMenuItem","sub":"AXMenu","deep":"AXMenuItem","body":"AXButton","link":"AXLink"]
        let labels = ["copy":"复制","deep":"复制深度链接","body":"复制","link":"复制深度链接"]
        func select(_ change: [String:[String]] = [:], disabled: String = "") throws -> String {
            let tree = ["menu":["body","link","copy"],"copy":["sub"],"sub":["deep"]].merging(change) { _,new in new }
            return try NativeLinkMenu.linkItem(in:"menu",children:{tree[$0] ?? []},
                                                attribute:{ $1 == kAXRoleAttribute ? roles[$0] : labels[$0] },
                                                enabled:{ $0 != disabled })
        }
        XCTAssertEqual(try select(),"deep")
        for bad in [["menu":["body","link"]],["copy":["deep"]],["sub":["link"]],
                    ["sub":["deep","deep"]],["copy":["sub","sub"]],["menu":["copy","copy"]]] {
            XCTAssertThrowsError(try select(bad))
        }
        for disabled in ["copy","sub","deep"] { XCTAssertThrowsError(try select(disabled:disabled)) }
    }

    func testBoundedMenuWaitRejectsAmbiguityAndTimeout() throws {
        var calls = 0
        let delayed: Int = try NativeLinkMenu.waitForMenu(sleep:{ _ in }) {
            calls += 1
            return calls == 1 ? ([],false) : ([42],true)
        }
        XCTAssertEqual(delayed,42)
        calls = 0
        XCTAssertThrowsError(try NativeLinkMenu.waitForMenu(sleep:{ _ in }) {
            calls += 1
            return ([1,2],true)
        })
        XCTAssertEqual(calls,1)
        calls = 0
        XCTAssertThrowsError(try NativeLinkMenu.waitForMenu(sleep:{ _ in }) {
            calls += 1
            return ([1],false)
        })
        XCTAssertTrue((1...17).contains(calls))
    }

    func testClosureWaitsForBothSignalsInEitherOrder() throws {
        for intermediate: ([Int],Bool?) in [([],true),([42],false)] {
            var samples: [([Int],Bool?)] = [([42],true),intermediate,([],false)]
            try NativeLinkMenu.waitForClosure(of:42,same: ==,sleep:{ _ in }) {
                try XCTUnwrap(samples.isEmpty ? nil : samples.removeFirst())
            }
            XCTAssertTrue(samples.isEmpty)
        }
    }

    func testClosureRejectsReappearingMenuOrReexpandedHeader() {
        for partial: ([Int],Bool?) in [([],true),([42],false)] {
            var samples: [([Int],Bool?)] = [partial,([42],true),([],false)]
            XCTAssertThrowsError(try NativeLinkMenu.waitForClosure(of:42,same: ==,sleep:{ _ in }) {
                try XCTUnwrap(samples.isEmpty ? nil : samples.removeFirst())
            }) { error in
                guard case .paused = error as? Report else { return XCTFail("应在状态反转时立即暂停") }
            }
            XCTAssertEqual(samples.count,1)
        }
    }

    func testClosureCancellationStopsBeforeNextSample() async {
        await Task<Void,Never> {
            var calls = 0
            do {
                try NativeLinkMenu.waitForClosure(of:42,same: ==,sleep:{ _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                }) {
                    calls += 1
                    return calls == 1 ? ([42],false) : ([],false)
                }
                XCTFail("取消后不得继续检查")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(calls,1)
        }.value
    }

    func testClosureRejectsChangedOrUnknownMenuAndStopsOnInterruption() {
        for invalid: ([Int],Bool?) in [([1],true),([42,42],false),([],nil)] {
            var calls = 0
            XCTAssertThrowsError(try NativeLinkMenu.waitForClosure(of:42,same: ==,sleep:{ _ in }) {
                calls += 1
                return calls == 1 ? invalid : ([],false)
            })
            XCTAssertEqual(calls,1)
        }
        for pending: ([Int],Bool?) in [([42],false),([],true)] {
            var calls = 0
            XCTAssertThrowsError(try NativeLinkMenu.waitForClosure(of:42,same: ==,sleep:{ _ in }) {
                calls += 1
                return pending
            })
            XCTAssertTrue((1...17).contains(calls))
        }
        var calls = 0
        XCTAssertThrowsError(try NativeLinkMenu.waitForClosure(of:42,same: ==,sleep:{ _ in }) {
            calls += 1
            if calls == 1 { return ([],true) }
            throw Report.paused("焦点变化")
        }) { XCTAssertEqual($0 as? Report,.paused("焦点变化")) }
        XCTAssertEqual(calls,2)
    }

    func testRejectsUnknownAndConcealedTypesBeforeReading() throws {
        let empty = try LinkClipboard(revision:4,items:[]) { XCTFail("空剪贴板不应读取数据"); return nil }
        XCTAssertNil(empty.bytes)
        let single = try LinkClipboard(revision:4,items:[[.string]]) { Data() }
        XCTAssertEqual(single.bytes,Data())
        let privateType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        for types: [[NSPasteboard.PasteboardType]] in [[[.string,privateType]],[[.rtf]],[[.string],[.string]],[[]]] {
            XCTAssertThrowsError(try LinkClipboard(revision:4,items:types) { XCTFail("禁止读取"); return nil })
        }
        for bytes: Data? in [nil,Data([255]),Data(repeating:1,count:1_048_576)] {
            XCTAssertThrowsError(try LinkClipboard(revision:4,items:[[.string]]) { bytes })
        }
    }

    func testFreshExactLinkRequiredEvenWhenOldValueLooksValid() throws {
        let exact = "codex://threads/" + id.uuidString.lowercased()
        func board(_ n:Int, _ s:String) throws -> LinkClipboard {
            try LinkClipboard(revision:n,items:[[.string]]) { Data(s.utf8) }
        }
        let initial = try board(4,exact)
        XCTAssertTrue(initial.ownsCopy(try board(5,exact),id:id,current:5))
        XCTAssertFalse(initial.ownsCopy(initial,id:id,current:4))
        XCTAssertFalse(initial.ownsCopy(try board(6,exact),id:id,current:6))
        XCTAssertFalse(initial.ownsCopy(try board(5,exact),id:id,current:6))
        for invalid in [exact+"\n",exact.uppercased(),exact+"?tab=other"," "+exact,"codex://threads/"+UUID().uuidString.lowercased()] {
            XCTAssertFalse(initial.ownsCopy(try board(5,invalid),id:id,current:5))
        }
    }

    func testRestoresBytesAndRefusesConcurrentChangeOnPrivateBoard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func set(_ text: String) throws {
            board.clearContents()
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setString(text,forType:.string))
            XCTAssertTrue(board.writeObjects([item]))
        }
        let link = "codex://threads/" + id.uuidString.lowercased()
        let other = "codex://threads/" + UUID().uuidString.lowercased()
        for unrelated in ["文本", " ", link + "\n", link.uppercased(), other] {
            try set(unrelated)
            let revision = board.changeCount
            XCTAssertThrowsError(try LinkClipboard.beforeMenu(board,id:id))
            XCTAssertEqual(board.changeCount,revision)
            XCTAssertEqual(board.string(forType:.string),unrelated)
        }
        for old in [nil,"",link] {
            if let old { try set(old) } else { board.clearContents() }
            let snapshot = try LinkClipboard.beforeMenu(board,id:id)
            try set(link)
            let copied = board.changeCount
            try snapshot.restore(on:board,id:id)
            if old == link { XCTAssertEqual(board.changeCount,copied) }
            XCTAssertEqual(try LinkClipboard.read(board).bytes,old.map { Data($0.utf8) })
        }
        let target = try LinkClipboard.beforeMenu(board,id:id)
        try set(other)
        let foreign = board.changeCount
        XCTAssertThrowsError(try target.restore(on:board,id:id))
        XCTAssertEqual(board.changeCount,foreign)
        XCTAssertEqual(board.string(forType:.string),other)
        try set(link)
        let prior = try LinkClipboard.read(board)
        try set(link)
        try set("user edit")
        let changed = board.changeCount
        XCTAssertThrowsError(try prior.restore(on:board,id:id))
        XCTAssertEqual(board.changeCount,changed)
        XCTAssertEqual(try LinkClipboard.read(board).bytes,Data("user edit".utf8))
    }
}
