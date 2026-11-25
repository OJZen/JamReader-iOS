import XCTest
@testable import JamReader

final class ReaderPagingDirectionTests: XCTestCase {
    func testCenterTapNeverTurnsThePage() {
        for direction in ReaderReadingDirection.allCases {
            XCTAssertNil(ReaderPagingDirection.step(forTap: .center, direction: direction))
        }
    }

    func testLeftToRightEdgeTaps() {
        XCTAssertEqual(ReaderPagingDirection.step(forTap: .leading, direction: .leftToRight), -1)
        XCTAssertEqual(ReaderPagingDirection.step(forTap: .trailing, direction: .leftToRight), 1)
    }

    /// The left edge means next and the right edge means previous.
    func testRightToLeftEdgeTapsAreMirrored() {
        XCTAssertEqual(ReaderPagingDirection.step(forTap: .leading, direction: .rightToLeft), 1)
        XCTAssertEqual(ReaderPagingDirection.step(forTap: .trailing, direction: .rightToLeft), -1)
    }

    /// Past the last page, "next" opens the next comic from whichever edge
    /// means next; the router treats `trailing` as next.
    func testEdgeActionFollowsReadingOrder() {
        XCTAssertEqual(ReaderPagingDirection.edgeRegion(forStep: 1), .trailing)
        XCTAssertEqual(ReaderPagingDirection.edgeRegion(forStep: -1), .leading)

        for direction in ReaderReadingDirection.allCases {
            for region in [ReaderTapRegion.leading, .trailing] {
                let step = ReaderPagingDirection.step(forTap: region, direction: direction)
                let expectedRegion: ReaderTapRegion = (direction == .leftToRight) == (region == .trailing)
                    ? .trailing
                    : .leading
                XCTAssertEqual(step.map(ReaderPagingDirection.edgeRegion(forStep:)), expectedRegion)
            }
        }
    }

    /// Arrow keys follow the screen: the left arrow shows the page on the left.
    func testArrowKeysFollowTheScreen() {
        XCTAssertEqual(ReaderPagingDirection.step(forArrowPointingRight: true, direction: .leftToRight), 1)
        XCTAssertEqual(ReaderPagingDirection.step(forArrowPointingRight: false, direction: .leftToRight), -1)
        XCTAssertEqual(ReaderPagingDirection.step(forArrowPointingRight: true, direction: .rightToLeft), -1)
        XCTAssertEqual(ReaderPagingDirection.step(forArrowPointingRight: false, direction: .rightToLeft), 1)
    }

    func testLeftToRightKeepsSlotOrder() {
        XCTAssertEqual(
            (0..<5).map { ReaderPagingDirection.slot(forIndex: $0, count: 5, direction: .leftToRight) },
            [0, 1, 2, 3, 4]
        )
    }

    /// Page 1 sits at the right end and the mapping converts both ways.
    func testRightToLeftMirrorsSlotOrder() {
        XCTAssertEqual(
            (0..<5).map { ReaderPagingDirection.slot(forIndex: $0, count: 5, direction: .rightToLeft) },
            [4, 3, 2, 1, 0]
        )
        for index in 0..<186 {
            let slot = ReaderPagingDirection.slot(forIndex: index, count: 186, direction: .rightToLeft)
            XCTAssertEqual(
                ReaderPagingDirection.slot(forIndex: slot, count: 186, direction: .rightToLeft),
                index
            )
        }
        XCTAssertEqual(ReaderPagingDirection.slot(forIndex: 0, count: 0, direction: .rightToLeft), 0)
    }
}
