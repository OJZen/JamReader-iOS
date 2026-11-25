import CoreGraphics
import Foundation

enum ReaderSpreadMode: String, CaseIterable, Hashable {
    case singlePage
    case doublePage

    var title: String {
        switch self {
        case .singlePage:
            return String(localized: "Single Page")
        case .doublePage:
            return String(localized: "Double Page")
        }
    }
}

enum ReaderReadingDirection: String, CaseIterable, Hashable {
    case leftToRight
    case rightToLeft

    var title: String {
        switch self {
        case .leftToRight:
            return String(localized: "Left to Right")
        case .rightToLeft:
            return String(localized: "Right to Left")
        }
    }
}

/// Reading direction is remembered per group of library types, not per comic.
enum ReaderReadingDirectionGroup: String, CaseIterable, Hashable {
    case manga
    case other

    /// Comics without a type, such as remote comics, use `other`.
    init(fileType: LibraryFileType?) {
        self = fileType == .manga ? .manga : .other
    }

    var defaultDirection: ReaderReadingDirection {
        switch self {
        case .manga:
            return .rightToLeft
        case .other:
            return .leftToRight
        }
    }

    var title: String {
        switch self {
        case .manga:
            return String(localized: "Manga")
        case .other:
            return String(localized: "All Other Types")
        }
    }
}

enum ReaderPagingMode: String, CaseIterable, Hashable {
    case paged
    case verticalContinuous

    var title: String {
        switch self {
        case .paged:
            return String(localized: "Paged")
        case .verticalContinuous:
            return String(localized: "Vertical Scroll")
        }
    }
}

enum ReaderFitMode: String, CaseIterable, Hashable {
    case page
    case width
    case height
    case originalSize

    var title: String {
        switch self {
        case .page:
            return String(localized: "Fit Page")
        case .width:
            return String(localized: "Fit Width")
        case .height:
            return String(localized: "Fit Height")
        case .originalSize:
            return String(localized: "Original Size")
        }
    }
}

enum ReaderRotationAngle: Int, CaseIterable, Hashable {
    case degrees0 = 0
    case degrees90 = 90
    case degrees180 = 180
    case degrees270 = 270

    var title: String {
        "\(rawValue)°"
    }

    var radians: CGFloat {
        CGFloat(rawValue) * .pi / 180
    }

    var isQuarterTurn: Bool {
        self == .degrees90 || self == .degrees270
    }

    func rotatedClockwise() -> ReaderRotationAngle {
        switch self {
        case .degrees0:
            return .degrees90
        case .degrees90:
            return .degrees180
        case .degrees180:
            return .degrees270
        case .degrees270:
            return .degrees0
        }
    }

    func rotatedCounterClockwise() -> ReaderRotationAngle {
        switch self {
        case .degrees0:
            return .degrees270
        case .degrees90:
            return .degrees0
        case .degrees180:
            return .degrees90
        case .degrees270:
            return .degrees180
        }
    }

    func rotatedSize(for size: CGSize) -> CGSize {
        guard isQuarterTurn else {
            return size
        }

        return CGSize(width: size.height, height: size.width)
    }
}

struct ReaderDisplayLayout: Equatable {
    var pagingMode: ReaderPagingMode
    var spreadMode: ReaderSpreadMode
    var readingDirection: ReaderReadingDirection
    var coverAsSinglePage: Bool
    var pageSpacingEnabled: Bool
    var fitMode: ReaderFitMode
    var rotation: ReaderRotationAngle

    init(
        pagingMode: ReaderPagingMode = .paged,
        spreadMode: ReaderSpreadMode = .singlePage,
        readingDirection: ReaderReadingDirection = .leftToRight,
        coverAsSinglePage: Bool = true,
        pageSpacingEnabled: Bool = true,
        fitMode: ReaderFitMode = .page,
        rotation: ReaderRotationAngle = .degrees0
    ) {
        self.pagingMode = pagingMode
        self.spreadMode = spreadMode
        self.readingDirection = readingDirection
        self.coverAsSinglePage = coverAsSinglePage
        self.pageSpacingEnabled = pageSpacingEnabled
        self.fitMode = fitMode
        self.rotation = rotation
    }

    init(defaultsFor type: LibraryFileType) {
        switch type {
        case .manga, .yonkoma:
            self.init(
                pagingMode: .paged,
                spreadMode: .singlePage,
                readingDirection: .rightToLeft,
                coverAsSinglePage: true,
                fitMode: .page
            )
        case .webComic:
            self.init(
                pagingMode: .verticalContinuous,
                spreadMode: .singlePage,
                readingDirection: .leftToRight,
                coverAsSinglePage: true,
                fitMode: .width
            )
        case .westernManga, .comic:
            self.init(
                pagingMode: .paged,
                spreadMode: .singlePage,
                readingDirection: .leftToRight,
                coverAsSinglePage: true,
                fitMode: .page
            )
        }
    }

    func normalized(allowingDoublePageSpread: Bool) -> ReaderDisplayLayout {
        var adjustedLayout = self

        if adjustedLayout.pagingMode == .verticalContinuous {
            adjustedLayout.spreadMode = .singlePage
        }

        if !allowingDoublePageSpread, adjustedLayout.spreadMode == .doublePage {
            adjustedLayout.spreadMode = .singlePage
        }

        return adjustedLayout
    }

    var canConfigurePageSpacing: Bool {
        pagingMode == .verticalContinuous || spreadMode == .doublePage
    }
}

struct ReaderSpreadDescriptor: Equatable {
    let pageIndices: [Int]

    var primaryPageIndex: Int {
        pageIndices.min() ?? 0
    }

    func displayPageIndices(for direction: ReaderReadingDirection) -> [Int] {
        guard direction == .rightToLeft, pageIndices.count > 1 else {
            return pageIndices
        }

        return pageIndices.reversed()
    }

    static func makeSpreads(pageCount: Int, layout: ReaderDisplayLayout) -> [ReaderSpreadDescriptor] {
        guard pageCount > 0 else {
            return []
        }

        switch layout.spreadMode {
        case .singlePage:
            return (0..<pageCount).map { ReaderSpreadDescriptor(pageIndices: [$0]) }
        case .doublePage:
            var spreads: [ReaderSpreadDescriptor] = []
            var currentIndex = 0

            if layout.coverAsSinglePage {
                spreads.append(ReaderSpreadDescriptor(pageIndices: [0]))
                currentIndex = 1
            }

            while currentIndex < pageCount {
                let nextIndex = currentIndex + 1
                if nextIndex < pageCount {
                    spreads.append(ReaderSpreadDescriptor(pageIndices: [currentIndex, nextIndex]))
                    currentIndex += 2
                } else {
                    spreads.append(ReaderSpreadDescriptor(pageIndices: [currentIndex]))
                    currentIndex += 1
                }
            }

            return spreads
        }
    }

    static func spreadIndex(containing pageIndex: Int, in spreads: [ReaderSpreadDescriptor]) -> Int? {
        spreads.firstIndex { $0.pageIndices.contains(pageIndex) }
    }
}
