import XCTest
@testable import JamReader

final class ReaderPageJumpTransitionTests: XCTestCase {
    private func resolve(
        from: Int,
        to: Int,
        direction: ReaderReadingDirection,
        reduceMotion: Bool = false,
        prefersCrossFade: Bool = false
    ) -> ReaderPageJumpTransition? {
        ReaderPageJumpTransition.resolve(
            fromSpreadIndex: from,
            toSpreadIndex: to,
            spreadCount: 20,
            readingDirection: direction,
            reduceMotion: reduceMotion,
            prefersCrossFade: prefersCrossFade
        )
    }

    /// Left to right: later pages sit to the right, so forward enters from the right.
    func testForwardJumpLeftToRightEntersFromRight() {
        XCTAssertEqual(resolve(from: 2, to: 12, direction: .leftToRight), .push(from: .right))
    }

    func testBackwardJumpLeftToRightEntersFromLeft() {
        XCTAssertEqual(resolve(from: 12, to: 2, direction: .leftToRight), .push(from: .left))
    }

    /// Right to left: later pages sit to the left, so forward enters from the left.
    func testForwardJumpRightToLeftEntersFromLeft() {
        XCTAssertEqual(resolve(from: 2, to: 12, direction: .rightToLeft), .push(from: .left))
    }

    func testBackwardJumpRightToLeftEntersFromRight() {
        XCTAssertEqual(resolve(from: 12, to: 2, direction: .rightToLeft), .push(from: .right))
    }

    func testSameSpreadDoesNotAnimate() {
        for direction in ReaderReadingDirection.allCases {
            XCTAssertNil(resolve(from: 5, to: 5, direction: direction))
            XCTAssertNil(resolve(from: 5, to: 5, direction: direction, reduceMotion: true))
        }
    }

    func testReduceMotionCrossFadesEveryJump() {
        for direction in ReaderReadingDirection.allCases {
            XCTAssertEqual(resolve(from: 2, to: 12, direction: direction, reduceMotion: true), .crossFade)
            XCTAssertEqual(resolve(from: 12, to: 2, direction: direction, reduceMotion: true), .crossFade)
        }
    }

    /// Prefer Cross-Fade Transitions cross-fades even with Reduce Motion off.
    func testPrefersCrossFadeCrossFadesEveryJump() {
        for direction in ReaderReadingDirection.allCases {
            XCTAssertEqual(resolve(from: 2, to: 12, direction: direction, prefersCrossFade: true), .crossFade)
            XCTAssertEqual(resolve(from: 12, to: 2, direction: direction, prefersCrossFade: true), .crossFade)
        }
    }

    func testPushTravelsThirtyPercentFromItsEdge() {
        XCTAssertEqual(ReaderPageJumpTransition.push(from: .right).initialOffsetX(viewportWidth: 400), 120, accuracy: 0.001)
        XCTAssertEqual(ReaderPageJumpTransition.push(from: .left).initialOffsetX(viewportWidth: 400), -120, accuracy: 0.001)
        XCTAssertEqual(ReaderPageJumpTransition.crossFade.initialOffsetX(viewportWidth: 400), 0)
    }

    func testEachRequestIsDistinct() {
        XCTAssertNotEqual(ReaderPageJumpRequest(pageIndex: 3), ReaderPageJumpRequest(pageIndex: 3))
    }
}
