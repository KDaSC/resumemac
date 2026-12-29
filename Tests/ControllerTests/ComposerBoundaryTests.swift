import XCTest
@testable import DesktopProbe

final class ComposerBoundaryTests: XCTestCase {
    private func sample(controls: [Int] = Array(0...6), wrapper: [Int] = [10],
                        stack: [Int] = [11], outer: Int = 12, style: String = "relative") throws -> ComposerBoundary<Int> {
        try ComposerBoundary(field:0,parent:{ [0:10,10:11,11:outer][$0] ?? -1 },role:{ _ in "AXGroup" },
            classes:{ [10:["ComposerLayoutBody-test"],11:[style],outer:["flex","flex-col","w-full","gap-2","relative"]][$0] ?? [] },
            children:{ [10:controls,11:wrapper,outer:stack][$0] ?? [] },equal:==)
    }
    func testOuterSiblingsAndAmbiguousControlsStop() throws {
        XCTAssertThrowsError(try sample(wrapper:[10,30]))
        XCTAssertThrowsError(try sample(stack:[30,11]))
        XCTAssertThrowsError(try sample(stack:[30]))
        XCTAssertThrowsError(try sample(style:"upload"))
        XCTAssertThrowsError(try sample(controls:[0,1,2,3,4,5,5]))
        XCTAssertThrowsError(try sample(controls:[0,1,2,3,4,5,11]))
    }
    func testReplacementWithSameShapeIsNotStable() throws {
        let original = try sample()
        XCTAssertTrue(try original.matches(sample(),equal:==))
        XCTAssertFalse(try original.matches(sample(outer:13),equal:==))
        XCTAssertFalse(try original.matches(sample(controls:[0,1,2,3,4,5,40]),equal:==))
        XCTAssertFalse(try original.matches(sample(controls:Array(0...7)),equal:==))
    }
}
