import Foundation

/// Maps reading order onto the screen for paged reading. Spread and page
/// indices always count in reading order; only their position mirrors.
enum ReaderPagingDirection {
    /// The reading-order step of an edge tap, or nil for the center.
    static func step(
        forTap region: ReaderTapRegion,
        direction: ReaderReadingDirection
    ) -> Int? {
        switch region {
        case .center:
            return nil
        case .leading:
            return direction == .leftToRight ? -1 : 1
        case .trailing:
            return direction == .leftToRight ? 1 : -1
        }
    }

    /// The edge whose action continues past the first or last page:
    /// `trailing` opens the next comic whichever side was tapped.
    static func edgeRegion(forStep step: Int) -> ReaderTapRegion {
        step < 0 ? .leading : .trailing
    }

    /// The reading-order step of the arrow key pointing left or right. The
    /// key shows the page on that side of the screen.
    static func step(
        forArrowPointingRight pointsRight: Bool,
        direction: ReaderReadingDirection
    ) -> Int {
        (direction == .leftToRight) == pointsRight ? 1 : -1
    }

    /// The slot, counted from the left, of the item at `index` in reading
    /// order. The mapping is its own inverse.
    static func slot(
        forIndex index: Int,
        count: Int,
        direction: ReaderReadingDirection
    ) -> Int {
        guard direction == .rightToLeft, count > 0 else {
            return index
        }
        return count - 1 - index
    }
}
