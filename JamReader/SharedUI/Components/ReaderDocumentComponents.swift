import SwiftUI

struct ReaderFallbackStateView: View {
    let title: String
    let systemImage: String?
    let message: String?
    var showsProgress = false

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: Spacing.md) {
                if showsProgress {
                    ProgressView()
                        .tint(.white)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                }

                Text(title)
                    .font(AppFont.headline(.semibold))
                    .foregroundStyle(.white)

                if let message, !message.isEmpty {
                    Text(message)
                        .font(AppFont.callout())
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, Spacing.xl)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .background(Color.black.ignoresSafeArea())
    }
}

struct ReaderDocumentContentView<UnsupportedContent: View>: View {
    let document: ComicDocument
    let pageIndex: Int
    let layout: ReaderDisplayLayout
    let isDismissGestureActive: Bool
    let heroContext: ReaderHeroContext
    let onPageChanged: (Int) -> Void
    let onReaderTap: (ReaderTapRegion) -> Void
    let onZoomStateChanged: ((Bool) -> Void)?
    let onFirstPageShown: () -> Void
    var pageJumpRequest: ReaderPageJumpRequest? = nil
    @ViewBuilder let unsupportedContent: (UnsupportedComicDocument) -> UnsupportedContent

    var body: some View {
        switch document {
        case .imageSequence(let imageSequence):
            readerImageSequenceContent(for: imageSequence)
        case .ebook(let ebook):
            readerEBookContent(for: ebook)
        case .unsupported(let unsupportedDocument):
            unsupportedContent(unsupportedDocument)
        }
    }

    @ViewBuilder
    private func readerImageSequenceContent(for document: ImageSequenceComicDocument) -> some View {
        let resolvedLayout = document.usesComicImageLayout
            ? layout
            : layout.normalizedForRenderedDocument(
                followsReadingDirection: document.followsReadingDirection
            )

        if resolvedLayout.pagingMode == .verticalContinuous {
            VerticalImageSequenceReaderContainerView(
                document: document,
                initialPageIndex: pageIndex,
                layout: resolvedLayout,
                isDismissGestureActive: isDismissGestureActive,
                heroContext: heroContext,
                onPageChanged: onPageChanged,
                onReaderTap: onReaderTap,
                onZoomStateChanged: onZoomStateChanged,
                onFirstPageShown: onFirstPageShown
            )
            .ignoresSafeArea()
            .background(Color.black.ignoresSafeArea())
        } else {
            ImageSequenceReaderContainerView(
                document: document,
                initialPageIndex: pageIndex,
                layout: resolvedLayout,
                isHorizontalScrollingDisabled: isDismissGestureActive,
                heroContext: heroContext,
                onPageChanged: onPageChanged,
                onReaderTap: onReaderTap,
                onZoomStateChanged: onZoomStateChanged,
                onFirstPageShown: onFirstPageShown,
                pageJumpRequest: pageJumpRequest
            )
            .ignoresSafeArea()
            .background(Color.black.ignoresSafeArea())
        }
    }

    @ViewBuilder
    private func readerEBookContent(for document: EBookComicDocument) -> some View {
        switch document.readerKind {
        case .quickLook:
            QuickLookDocumentReaderView(fileURL: document.url)
                .ignoresSafeArea()
                .background(Color.black.ignoresSafeArea())
        case .epubJS:
            EPUBReaderContainerView(
                document: document,
                onReaderTap: onReaderTap
            )
            .ignoresSafeArea()
            .background(Color.black.ignoresSafeArea())
        }
    }
}

private extension ReaderDisplayLayout {
    /// Rendered PDF pages keep the reading direction; rendered EPUB pages do not.
    func normalizedForRenderedDocument(followsReadingDirection: Bool) -> ReaderDisplayLayout {
        ReaderDisplayLayout(
            pagingMode: .paged,
            spreadMode: .singlePage,
            readingDirection: followsReadingDirection ? readingDirection : .leftToRight,
            coverAsSinglePage: true,
            fitMode: .page,
            rotation: rotation
        )
    }
}

struct ReaderPageJumpBar: View {
    let pageIndicatorText: String
    let onTap: () -> Void

    var body: some View {
        HStack {
            Spacer(minLength: 0)

            Button(action: onTap) {
                ReaderPageIndicatorChip(text: pageIndicatorText)
            }
            .buttonStyle(.plain)
        }
    }
}
