import SwiftUI
import ImageIO
import UIKit

struct ImageSequenceReaderContainerView: UIViewControllerRepresentable {
    let document: ImageSequenceComicDocument
    let initialPageIndex: Int
    let layout: ReaderDisplayLayout
    let isHorizontalScrollingDisabled: Bool
    let heroContext: ReaderHeroContext
    let onPageChanged: (Int) -> Void
    let onReaderTap: (ReaderTapRegion) -> Void
    let onZoomStateChanged: ((Bool) -> Void)?
    let onFirstPageShown: () -> Void
    /// The latest page-jump overlay commit; its page change animates once.
    var pageJumpRequest: ReaderPageJumpRequest? = nil

    func makeUIViewController(context: Context) -> ReaderPagedCollectionViewController {
        let viewController = ReaderPagedCollectionViewController(
            document: document,
            layout: layout,
            onPageChanged: onPageChanged,
            onReaderTap: onReaderTap,
            initialPageIndex: clampedPageIndex(initialPageIndex),
            handledPageJumpRequestID: pageJumpRequest?.id
        )
        heroContext.pageSource = viewController
        heroContext.playModeSwitchCrossFade(over: viewController.view)
        return viewController
    }

    func updateUIViewController(_ viewController: ReaderPagedCollectionViewController, context: Context) {
        viewController.onPageChanged = onPageChanged
        viewController.onReaderTap = onReaderTap
        viewController.onZoomStateChanged = onZoomStateChanged
        viewController.onFirstPageShown = onFirstPageShown
        viewController.isDismissGestureActive = isHorizontalScrollingDisabled
        viewController.update(
            document: document,
            layout: layout,
            requestedPageIndex: clampedPageIndex(initialPageIndex),
            pageJumpRequest: pageJumpRequest
        )
    }

    private func clampedPageIndex(_ pageIndex: Int) -> Int {
        guard document.pageCount > 0 else {
            return 0
        }

        return min(max(pageIndex, 0), document.pageCount - 1)
    }
}

enum ReaderSpreadWillDisplayAction: Equatable {
    case preserveCurrentViewport
    case prepareForPresentation
    case prewarmAnimatedTarget

    static func resolve(
        displayedSpreadIndex: Int,
        currentSpreadIndex: Int,
        animatedTransitionTargetSpreadIndex: Int?
    ) -> Self {
        if displayedSpreadIndex == animatedTransitionTargetSpreadIndex {
            return .prewarmAnimatedTarget
        }

        return displayedSpreadIndex == currentSpreadIndex
            ? .preserveCurrentViewport
            : .prepareForPresentation
    }
}

/// One commit of the page-jump overlay. Only these animate in the paged
/// reader; the thumbnail list, bookmarks and other jumps stay instant.
struct ReaderPageJumpRequest: Equatable {
    let id = UUID()
    let pageIndex: Int
}

/// How the paged reader shows a page-jump overlay commit: the old spread is
/// a snapshot that fades out while the new one pushes in or cross-fades.
enum ReaderPageJumpTransition: Equatable {
    enum Edge: Equatable {
        case left
        case right
    }

    /// The new spread enters from `edge`, travelling part of the width.
    case push(from: Edge)
    case crossFade

    /// `nil` when the spread does not change. The new spread enters from the
    /// side of the screen it sits on: from the right for a forward jump in
    /// left to right, from the left in right to left, reversed backward.
    static func resolve(
        fromSpreadIndex: Int,
        toSpreadIndex: Int,
        spreadCount: Int,
        readingDirection: ReaderReadingDirection,
        reduceMotion: Bool,
        prefersCrossFade: Bool
    ) -> ReaderPageJumpTransition? {
        guard fromSpreadIndex != toSpreadIndex else {
            return nil
        }
        if reduceMotion || prefersCrossFade {
            return .crossFade
        }

        let fromSlot = ReaderPagingDirection.slot(
            forIndex: fromSpreadIndex,
            count: spreadCount,
            direction: readingDirection
        )
        let toSlot = ReaderPagingDirection.slot(
            forIndex: toSpreadIndex,
            count: spreadCount,
            direction: readingDirection
        )
        return .push(from: toSlot > fromSlot ? .right : .left)
    }

    /// Where the new spread starts, horizontally, before it settles at 0.
    func initialOffsetX(viewportWidth: CGFloat) -> CGFloat {
        switch self {
        case .push(from: .right):
            return viewportWidth * AppAnimation.pageJumpPushFraction
        case .push(from: .left):
            return -viewportWidth * AppAnimation.pageJumpPushFraction
        case .crossFade:
            return 0
        }
    }
}

enum ReaderViewportLayoutAction: Equatable {
    case waitForTargetViewport
    case preserveViewport
    case resetViewport

    static func resolve(
        currentSize: CGSize,
        previousSize: CGSize,
        targetSize: CGSize?,
        resetRequired: Bool
    ) -> Self {
        guard currentSize.width > 0, currentSize.height > 0 else {
            return .waitForTargetViewport
        }

        if let targetSize, !sizesMatch(currentSize, targetSize) {
            return .waitForTargetViewport
        }

        let viewportChanged = previousSize != .zero && !sizesMatch(currentSize, previousSize)
        return resetRequired || viewportChanged ? .resetViewport : .preserveViewport
    }

    static func sizesMatch(_ lhs: CGSize, _ rhs: CGSize) -> Bool {
        abs(lhs.width - rhs.width) <= 0.5 && abs(lhs.height - rhs.height) <= 0.5
    }
}

enum ReaderSpreadPageGeometry {
    static func spacing(pageCount: Int, pageSpacingEnabled: Bool) -> CGFloat {
        pageCount > 1 && pageSpacingEnabled ? 12 : 0
    }
}

@MainActor
final class ReaderPageLoadGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrent: Int
    private var activeCount = 0
    private var waiters: [Waiter] = []

    var isSuspended: Bool {
        didSet { resumeWaitersIfPossible() }
    }

    init(maxConcurrent: Int, isSuspended: Bool = false) {
        precondition(maxConcurrent > 0)
        self.maxConcurrent = maxConcurrent
        self.isSuspended = isSuspended
    }

    func wait() async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, continuation: continuation))
                resumeWaitersIfPossible()
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiter(id) }
        }
    }

    func signal() {
        precondition(activeCount > 0)
        activeCount -= 1
        resumeWaitersIfPossible()
    }

    private func resumeWaitersIfPossible() {
        while !isSuspended, activeCount < maxConcurrent, !waiters.isEmpty {
            activeCount += 1
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

@MainActor
final class ReaderPagedCollectionViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, ReaderHeroPageSource {
    var onPageChanged: (Int) -> Void
    var onReaderTap: (ReaderTapRegion) -> Void
    var onZoomStateChanged: ((Bool) -> Void)?
    var onFirstPageShown: (() -> Void)?

    var heroPage: ReaderHeroPage? {
        controllerCache[currentSpreadIndex]?.heroPage
    }

    var isDismissGestureActive: Bool = false {
        didSet {
            guard isDismissGestureActive != oldValue else { return }
            collectionView.isScrollEnabled = !isDismissGestureActive
        }
    }

    private let flowLayout = UICollectionViewFlowLayout()
    private lazy var collectionView: UICollectionView = {
        let collectionView = UICollectionView(frame: .zero, collectionViewLayout: flowLayout)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.backgroundColor = .black
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.isPagingEnabled = true
        collectionView.alwaysBounceVertical = false
        collectionView.alwaysBounceHorizontal = true
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ReaderPagedCollectionViewCell.self, forCellWithReuseIdentifier: ReaderPagedCollectionViewCell.reuseIdentifier)
        return collectionView
    }()

    private var document: ImageSequenceComicDocument
    private var layout: ReaderDisplayLayout
    private var spreads: [ReaderSpreadDescriptor]
    private var controllerCache: [Int: ComicImageSpreadViewController] = [:]
    private let pageLoadGate = ReaderPageLoadGate(maxConcurrent: 2, isSuspended: true)
    private var prefetchTask: Task<Void, Never>?
    private var controllerPrewarmWorkItem: DispatchWorkItem?
    private var memoryWarningObserver: NSObjectProtocol?
    private let pageTurnFeedbackGenerator = UIImpactFeedbackGenerator(style: .light)
    private let coldPageTurnFeedbackThresholdNanoseconds: UInt64 = 1_500_000_000
    private let controllerRetentionRadius = 3
    private let prefetchRadius = 3
    private let neighborPrewarmRadius = 2
    private var lastReportedPageIndex: Int?
    private var currentPageIndex: Int
    private var currentSpreadIndex: Int
    private var lastViewportSize: CGSize = .zero
    private var pageViewportSize: CGSize = .zero
    private var pendingScrollSpreadIndex: Int?
    private var staleRequestedPageIndexToIgnore: Int?
    private var lastInteractionBeganUptimeNanoseconds: UInt64?
    private var lastSuccessfulPageTurnUptimeNanoseconds: UInt64?
    private var animatedTransitionTargetSpreadIndex: Int?
    private var isViewportTransitionInFlight = false
    private var handledPageJumpRequestID: UUID?
    private var pageJumpAnimator: UIViewPropertyAnimator?
    private var pageJumpSnapshotView: UIView?

    init(
        document: ImageSequenceComicDocument,
        layout: ReaderDisplayLayout,
        onPageChanged: @escaping (Int) -> Void,
        onReaderTap: @escaping (ReaderTapRegion) -> Void,
        initialPageIndex: Int,
        handledPageJumpRequestID: UUID? = nil
    ) {
        self.handledPageJumpRequestID = handledPageJumpRequestID
        self.document = document
        self.layout = layout
        self.spreads = ReaderSpreadDescriptor.makeSpreads(pageCount: document.pageCount, layout: layout)
        self.currentPageIndex = initialPageIndex
        self.currentSpreadIndex = ReaderSpreadDescriptor.spreadIndex(containing: initialPageIndex, in: spreads) ?? 0
        self.lastReportedPageIndex = initialPageIndex
        self.onPageChanged = onPageChanged
        self.onReaderTap = onReaderTap
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        prefetchTask?.cancel()
        controllerPrewarmWorkItem?.cancel()
        let cachedControllers = Array(controllerCache.values)
        controllerCache.removeAll()
        Task { @MainActor in
            for controller in cachedControllers {
                controller.willMove(toParent: nil)
                controller.cancelLoading()
                controller.viewIfLoaded?.removeFromSuperview()
                controller.removeFromParent()
            }
        }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    override var canBecomeFirstResponder: Bool {
        true
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .black
        flowLayout.scrollDirection = .horizontal
        flowLayout.minimumLineSpacing = 0
        flowLayout.minimumInteritemSpacing = 0

        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        // VoiceOver offers these on whatever page element has focus; they
        // follow reading order, not the screen.
        collectionView.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: pageTurnTitle(forStep: 1)) { [weak self] _ in
                self?.navigateByReadingOrder(step: 1) ?? false
            },
            UIAccessibilityCustomAction(name: pageTurnTitle(forStep: -1)) { [weak self] _ in
                self?.navigateByReadingOrder(step: -1) ?? false
            }
        ]

        observeMemoryWarningsIfNeeded()
        preparePageTurnFeedback()
        collectionView.reloadData()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
        prepareAndScrollToCurrentSpreadIfNeeded(animated: false)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        resignFirstResponder()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let viewportSize = collectionView.bounds.size
        guard viewportSize.width > 0, viewportSize.height > 0 else {
            return
        }

        if lastViewportSize != viewportSize {
            lastViewportSize = viewportSize
            let itemSize = pageItemSize(for: viewportSize)
            pageViewportSize = itemSize
            synchronizeCachedControllerViewports(to: itemSize)
            flowLayout.itemSize = itemSize
            flowLayout.invalidateLayout()
            collectionView.collectionViewLayout.invalidateLayout()
            UIView.performWithoutAnimation {
                collectionView.layoutIfNeeded()
                prepareAndScrollToCurrentSpreadIfNeeded(animated: false)
            }
        } else if pendingScrollSpreadIndex != nil {
            prepareAndScrollToCurrentSpreadIfNeeded(animated: false)
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        finishPageJumpTransition()
        isViewportTransitionInFlight = true
        coordinator.animate(alongsideTransition: { _ in
            let itemSize = self.pageItemSize(for: size)
            self.pageViewportSize = itemSize
            self.synchronizeCachedControllerViewports(to: itemSize)
            self.flowLayout.itemSize = itemSize
            self.flowLayout.invalidateLayout()
            self.collectionView.collectionViewLayout.invalidateLayout()
            UIView.performWithoutAnimation {
                self.collectionView.layoutIfNeeded()
                self.prepareAndScrollToCurrentSpreadIfNeeded(animated: false)
            }
        }, completion: { _ in
            self.isViewportTransitionInFlight = false
            self.finalizeVisibleSpread()
        })
    }

    private func pageItemSize(for viewportSize: CGSize) -> CGSize {
        // Flow layout requires the cross-axis item dimension to be strictly
        // smaller than the collection bounds. During pull-down transforms UIKit
        // reports fractional frame heights, so keep a tiny black gutter instead
        // of entering undefined layout behavior.
        CGSize(
            width: max(viewportSize.width, 1),
            height: max(viewportSize.height - 1, 1)
        )
    }

    /// Spreads count in reading order; right to left lays them out from the
    /// right, so the next spread enters from the left. The mapping is its own
    /// inverse and converts either way.
    private func mirroredIndex(_ index: Int) -> Int {
        ReaderPagingDirection.slot(
            forIndex: index,
            count: spreads.count,
            direction: layout.readingDirection
        )
    }

    private func pageTurnTitle(forStep step: Int) -> String {
        step > 0 ? String(localized: "Next Page") : String(localized: "Previous Page")
    }

    private func synchronizeCachedControllerViewports(to size: CGSize) {
        for controller in controllerCache.values {
            controller.requireViewportSize(size)
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        // Left and right arrows follow the screen; the other keys follow reading order.
        let rightArrowCommand = UIKeyCommand(
            input: UIKeyCommand.inputRightArrow,
            modifierFlags: [],
            action: #selector(handleRightArrow)
        )
        rightArrowCommand.discoverabilityTitle = pageTurnTitle(
            forStep: ReaderPagingDirection.step(forArrowPointingRight: true, direction: layout.readingDirection)
        )

        let leftArrowCommand = UIKeyCommand(
            input: UIKeyCommand.inputLeftArrow,
            modifierFlags: [],
            action: #selector(handleLeftArrow)
        )
        leftArrowCommand.discoverabilityTitle = pageTurnTitle(
            forStep: ReaderPagingDirection.step(forArrowPointingRight: false, direction: layout.readingDirection)
        )

        let nextPageDownCommand = UIKeyCommand(
            input: UIKeyCommand.inputDownArrow,
            modifierFlags: [],
            action: #selector(handleAdvance)
        )
        nextPageDownCommand.discoverabilityTitle = String(localized: "Next Page")

        let previousPageUpCommand = UIKeyCommand(
            input: UIKeyCommand.inputUpArrow,
            modifierFlags: [],
            action: #selector(handleRetreat)
        )
        previousPageUpCommand.discoverabilityTitle = String(localized: "Previous Page")

        let nextPageSpaceCommand = UIKeyCommand(
            input: " ",
            modifierFlags: [],
            action: #selector(handleAdvance)
        )
        nextPageSpaceCommand.discoverabilityTitle = String(localized: "Next Page")

        let previousPageShiftSpaceCommand = UIKeyCommand(
            input: " ",
            modifierFlags: [.shift],
            action: #selector(handleRetreat)
        )
        previousPageShiftSpaceCommand.discoverabilityTitle = String(localized: "Previous Page")

        return [
            rightArrowCommand,
            leftArrowCommand,
            nextPageDownCommand,
            previousPageUpCommand,
            nextPageSpaceCommand,
            previousPageShiftSpaceCommand
        ]
    }

    func update(
        document: ImageSequenceComicDocument,
        layout: ReaderDisplayLayout,
        requestedPageIndex: Int,
        pageJumpRequest: ReaderPageJumpRequest? = nil
    ) {
        // A request animates once, and only the change it asked for.
        let isNewPageJump = pageJumpRequest.map {
            $0.id != handledPageJumpRequestID && $0.pageIndex == requestedPageIndex
        } ?? false
        if let pageJumpRequest {
            handledPageJumpRequestID = pageJumpRequest.id
        }
        let previousLayout = self.layout
        let documentChanged = self.document.url != document.url
            || self.document.pageNames != document.pageNames
            || ObjectIdentifier(self.document.pageSource) != ObjectIdentifier(document.pageSource)
        let layoutChanged = previousLayout != layout
        var previousLayoutWithUpdatedSpacing = previousLayout
        previousLayoutWithUpdatedSpacing.pageSpacingEnabled = layout.pageSpacingEnabled
        let pageSpacingOnlyChanged = previousLayout.pageSpacingEnabled != layout.pageSpacingEnabled
            && previousLayoutWithUpdatedSpacing == layout

        self.document = document
        self.layout = layout

        if documentChanged || (layoutChanged && !pageSpacingOnlyChanged) {
            self.spreads = ReaderSpreadDescriptor.makeSpreads(pageCount: document.pageCount, layout: layout)
            staleRequestedPageIndexToIgnore = nil
            finishPageJumpTransition()
            clearControllerCache()
            collectionView.reloadData()
            displaySpread(containing: requestedPageIndex, animated: false)
            return
        }

        if pageSpacingOnlyChanged {
            for controller in controllerCache.values {
                controller.setPageSpacingEnabled(layout.pageSpacingEnabled)
            }
        }

        if let staleRequestedPageIndexToIgnore {
            if requestedPageIndex == staleRequestedPageIndexToIgnore,
               currentPageIndex != staleRequestedPageIndexToIgnore {
                return
            }

            self.staleRequestedPageIndexToIgnore = nil
        }

        guard requestedPageIndex != currentPageIndex else {
            return
        }

        if isNewPageJump {
            jumpToSpread(containing: requestedPageIndex)
            return
        }

        displaySpread(containing: requestedPageIndex, animated: false)
    }

    // MARK: - Page Jump

    /// Shows the page-jump target without scrolling through the pages in
    /// between: a snapshot of what is on screen fades out while the target
    /// pushes in from its side (or cross-fades with Reduce Motion or Prefer
    /// Cross-Fade Transitions). A newer jump snapshots the screen mid-flight
    /// and continues from there.
    private func jumpToSpread(containing pageIndex: Int) {
        guard let targetSpreadIndex = ReaderSpreadDescriptor.spreadIndex(containing: pageIndex, in: spreads) else {
            return
        }

        let transition = ReaderPageJumpTransition.resolve(
            fromSpreadIndex: currentSpreadIndex,
            toSpreadIndex: targetSpreadIndex,
            spreadCount: spreads.count,
            readingDirection: layout.readingDirection,
            reduceMotion: UIAccessibility.isReduceMotionEnabled,
            prefersCrossFade: UIAccessibility.prefersCrossFadeTransitions
        )
        // Freeze a running jump where it is on screen (its presentation
        // layers), so the snapshot below continues from there instead of
        // from the jump's end state.
        let isInterruptingJump = pageJumpAnimator != nil
        if let pageJumpAnimator {
            let collectionLayer = collectionView.layer.presentation()
            let snapshotLayer = pageJumpSnapshotView?.layer.presentation()
            pageJumpAnimator.stopAnimation(true)
            self.pageJumpAnimator = nil
            if let collectionLayer {
                collectionView.alpha = CGFloat(collectionLayer.opacity)
                collectionView.layer.transform = collectionLayer.transform
            }
            if let snapshotLayer {
                pageJumpSnapshotView?.alpha = CGFloat(snapshotLayer.opacity)
            }
        }
        let viewportWidth = collectionView.bounds.width
        guard let transition,
              viewportWidth > 0,
              view.window != nil,
              !isViewportTransitionInFlight,
              // A plain snapshot shows the last committed state, which for a
              // running jump is its end; render the frozen values first.
              let snapshot = view.snapshotView(afterScreenUpdates: isInterruptingJump)
        else {
            finishPageJumpTransition()
            displaySpread(at: targetSpreadIndex, animated: false)
            return
        }

        finishPageJumpTransition()
        snapshot.frame = view.bounds
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        view.addSubview(snapshot)
        pageJumpSnapshotView = snapshot

        displaySpread(at: targetSpreadIndex, animated: false)

        collectionView.transform = CGAffineTransform(
            translationX: transition.initialOffsetX(viewportWidth: viewportWidth),
            y: 0
        )
        collectionView.alpha = 0

        let animator = UIViewPropertyAnimator(
            duration: AppAnimation.pageJumpDuration,
            timingParameters: AppAnimation.pageJump
        )
        animator.addAnimations { [weak self, weak snapshot] in
            snapshot?.alpha = 0
            self?.collectionView.transform = .identity
            self?.collectionView.alpha = 1
        }
        animator.addCompletion { [weak self, weak snapshot] _ in
            snapshot?.removeFromSuperview()
            guard let self, self.pageJumpAnimator === animator else {
                return
            }
            self.pageJumpAnimator = nil
            self.pageJumpSnapshotView = nil
        }
        pageJumpAnimator = animator
        animator.startAnimation()
    }

    /// Ends a running page jump at its final state.
    private func finishPageJumpTransition() {
        if let pageJumpAnimator {
            pageJumpAnimator.stopAnimation(true)
            self.pageJumpAnimator = nil
        }
        pageJumpSnapshotView?.removeFromSuperview()
        pageJumpSnapshotView = nil
        collectionView.transform = .identity
        collectionView.alpha = 1
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        spreads.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        guard let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: ReaderPagedCollectionViewCell.reuseIdentifier,
            for: indexPath
        ) as? ReaderPagedCollectionViewCell else {
            return UICollectionViewCell()
        }

        guard let controller = controller(forSpreadIndex: mirroredIndex(indexPath.item)) else {
            cell.clearHostedView()
            return cell
        }

        cell.setHostedView(controller.view)
        cell.layoutHostedViewIfNeeded()
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        let spreadIndex = mirroredIndex(indexPath.item)
        guard let cell = cell as? ReaderPagedCollectionViewCell,
              let controller = controller(forSpreadIndex: spreadIndex) else {
            return
        }

        cell.setHostedView(controller.view)
        cell.layoutHostedViewIfNeeded()
        switch ReaderSpreadWillDisplayAction.resolve(
            displayedSpreadIndex: spreadIndex,
            currentSpreadIndex: currentSpreadIndex,
            animatedTransitionTargetSpreadIndex: animatedTransitionTargetSpreadIndex
        ) {
        case .preserveCurrentViewport:
            controller.refreshHostedLayout()
        case .prepareForPresentation:
            controller.prepareForPresentation()
        case .prewarmAnimatedTarget:
            ReaderPerformanceTrace.log("willDisplay spread=\(spreadIndex) using prewarm during animation")
            controller.prewarmForUpcomingPresentation()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        finalizeVisibleSpread()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            finalizeVisibleSpread()
        }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        finalizeVisibleSpread()
    }

    private func displaySpread(containing pageIndex: Int, animated: Bool) {
        guard let spreadIndex = ReaderSpreadDescriptor.spreadIndex(containing: pageIndex, in: spreads) else {
            return
        }

        displaySpread(at: spreadIndex, animated: animated)
    }

    private func displaySpread(at spreadIndex: Int, animated: Bool) {
        guard spreads.indices.contains(spreadIndex) else {
            return
        }

        if spreadIndex != currentSpreadIndex {
            onZoomStateChanged?(false)
        }
        ReaderPerformanceTrace.log(
            "displaySpread target=\(spreadIndex) animated=\(animated) loaded=\(controllerCache[spreadIndex] != nil)"
        )
        animatedTransitionTargetSpreadIndex = animated ? spreadIndex : nil
        currentSpreadIndex = spreadIndex
        currentPageIndex = spreads[spreadIndex].primaryPageIndex
        // Neighbors wait for the new spread, but prewarming them waits for
        // finalizeVisibleSpread so it stays out of the page-turn animation.
        pageLoadGate.isSuspended = controllerCache[spreadIndex]?.hasFinishedLoading != true
        if let controller = controller(forSpreadIndex: spreadIndex) {
            if animated {
                ReaderPerformanceTrace.measure("prewarmForUpcomingPresentation spread=\(spreadIndex)") {
                    controller.prewarmForUpcomingPresentation()
                }
            } else {
                ReaderPerformanceTrace.measure("prepareForPresentation spread=\(spreadIndex)") {
                    controller.prepareForPresentation()
                }
            }
        }
        scrollToSpread(spreadIndex, animated: animated)

        if !animated {
            ensureControllerHosted(forSpreadIndex: spreadIndex)
            finalizeVisibleSpread()
        }
    }

    private func scrollToSpread(_ spreadIndex: Int, animated: Bool) {
        guard collectionView.bounds.width > 0 else {
            pendingScrollSpreadIndex = spreadIndex
            return
        }

        guard collectionView.numberOfItems(inSection: 0) > spreadIndex else {
            pendingScrollSpreadIndex = spreadIndex
            return
        }

        pendingScrollSpreadIndex = nil
        let pageWidth = collectionView.bounds.width
        // Right after a reload the content size can lag behind the spread
        // count; right to left needs the far end for the first spread.
        let contentWidth = max(collectionView.contentSize.width, CGFloat(spreads.count) * pageWidth)
        let maxOffsetX = max(contentWidth - pageWidth, 0)
        let targetOffsetX = min(max(CGFloat(mirroredIndex(spreadIndex)) * pageWidth, 0), maxOffsetX)
        let targetOffset = CGPoint(x: targetOffsetX, y: collectionView.contentOffset.y)

        if animated && !isViewportTransitionInFlight {
            collectionView.setContentOffset(targetOffset, animated: true)
        } else {
            UIView.performWithoutAnimation {
                collectionView.setContentOffset(targetOffset, animated: false)
                collectionView.layoutIfNeeded()
            }
        }

        if !animated {
            collectionView.layoutIfNeeded()
        }
    }

    private func prepareAndScrollToCurrentSpreadIfNeeded(animated: Bool) {
        guard spreads.indices.contains(currentSpreadIndex) else {
            return
        }

        if animated {
            controller(forSpreadIndex: currentSpreadIndex)?.prewarmForUpcomingPresentation()
        } else {
            controller(forSpreadIndex: currentSpreadIndex)?.prepareForPresentation()
        }
        scrollToSpread(currentSpreadIndex, animated: animated)
        if !animated {
            ensureControllerHosted(forSpreadIndex: currentSpreadIndex)
        }
        updateNeighborLoading()
    }

    private func finalizeVisibleSpread() {
        guard collectionView.bounds.width > 0, !spreads.isEmpty else {
            return
        }

        let rawIndex = Int(round(collectionView.contentOffset.x / collectionView.bounds.width))
        let spreadIndex = mirroredIndex(min(max(rawIndex, 0), spreads.count - 1))
        let spread = spreads[spreadIndex]
        let previousSpreadIndex = currentSpreadIndex

        currentSpreadIndex = spreadIndex
        currentPageIndex = spread.primaryPageIndex
        animatedTransitionTargetSpreadIndex = nil
        updateNeighborLoading()
        if spreadIndex != previousSpreadIndex {
            onZoomStateChanged?(false)
            ReaderPerformanceTrace.log("finalizeVisibleSpread moved \(previousSpreadIndex) -> \(spreadIndex)")
            controller(forSpreadIndex: spreadIndex)?.prepareForPresentation()
        }
        ensureControllerHosted(forSpreadIndex: spreadIndex)
        notifyPageChangedIfNeeded(spread.primaryPageIndex)
        trimCache(around: spreadIndex)
        // Spreads the reader has left return to fit, so coming back shows the
        // whole page; the current spread keeps its zoom after a canceled turn.
        for (cachedSpreadIndex, controller) in controllerCache where cachedSpreadIndex != spreadIndex {
            controller.restorePreferredViewportState()
        }
    }

    private func ensureControllerHosted(forSpreadIndex spreadIndex: Int, remainingAttempts: Int = 2) {
        guard spreads.indices.contains(spreadIndex) else {
            return
        }

        let indexPath = IndexPath(item: mirroredIndex(spreadIndex), section: 0)
        collectionView.layoutIfNeeded()

        guard let cell = collectionView.cellForItem(at: indexPath) as? ReaderPagedCollectionViewCell,
              let controller = controller(forSpreadIndex: spreadIndex)
        else {
            guard remainingAttempts > 0 else {
                return
            }

            collectionView.reloadItems(at: [indexPath])
            DispatchQueue.main.async { [weak self] in
                self?.ensureControllerHosted(
                    forSpreadIndex: spreadIndex,
                    remainingAttempts: remainingAttempts - 1
                )
            }
            return
        }

        cell.setHostedView(controller.view)
        cell.layoutHostedViewIfNeeded()
        controller.refreshHostedLayout()
    }

    private func controller(forSpreadIndex spreadIndex: Int) -> ComicImageSpreadViewController? {
        guard spreads.indices.contains(spreadIndex) else {
            return nil
        }

        if let cachedController = controllerCache[spreadIndex] {
            if spreadIndex == currentSpreadIndex {
                cachedController.prioritizeLoading()
            }
            return cachedController
        }

        let controller = ComicImageSpreadViewController(
            spreadIndex: spreadIndex,
            spread: spreads[spreadIndex],
            document: document,
            layout: layout,
            loadGate: pageLoadGate,
            loadsWithoutGate: spreadIndex == currentSpreadIndex,
            onTapRegion: { [weak self] tapRegion in
                self?.handleTapRegion(tapRegion)
            }
        )
        controller.onZoomStateChanged = { [weak self, spreadIndex] isZoomed in
            guard let self, spreadIndex == self.currentSpreadIndex else { return }
            self.onZoomStateChanged?(isZoomed)
        }
        controller.onInteractionBegan = { [weak self, spreadIndex] in
            self?.handleInteractionBegan(on: spreadIndex)
        }
        controller.onContentShown = { [weak self, spreadIndex] in
            guard let self, spreadIndex == self.currentSpreadIndex else { return }
            self.onFirstPageShown?()
        }
        controller.onLoadFinished = { [weak self, weak controller] in
            guard let self,
                  spreadIndex == self.currentSpreadIndex,
                  self.controllerCache[spreadIndex] === controller else { return }
            self.updateNeighborLoading()
        }
        if pageViewportSize.width > 0, pageViewportSize.height > 0 {
            controller.requireViewportSize(pageViewportSize)
        }
        addChild(controller)
        controller.didMove(toParent: self)
        controllerCache[spreadIndex] = controller
        return controller
    }

    private func handleTapRegion(_ tapRegion: ReaderTapRegion) {
        ReaderPerformanceTrace.log(
            "tap region=\(tapRegion) spread=\(currentSpreadIndex) sinceTouch=\(ReaderPerformanceTrace.formatInterval(since: lastInteractionBeganUptimeNanoseconds))ms"
        )
        guard let step = ReaderPagingDirection.step(
            forTap: tapRegion,
            direction: layout.readingDirection
        ) else {
            onReaderTap(.center)
            return
        }

        if navigateByReadingOrder(step: step) {
            emitPageTurnFeedbackIfNeeded()
        } else {
            // Past the first or last page the edge keeps its reading-order
            // meaning: the "next" edge opens the next comic on either side.
            onReaderTap(ReaderPagingDirection.edgeRegion(forStep: step))
        }
    }

    /// Moves `step` spreads in reading order. Returns whether the spread changed.
    @discardableResult
    private func navigateByReadingOrder(step: Int) -> Bool {
        let previousSpreadIndex = currentSpreadIndex
        staleRequestedPageIndexToIgnore = currentPageIndex
        displaySpread(at: currentSpreadIndex + step, animated: true)
        return currentSpreadIndex != previousSpreadIndex
    }

    private func trimCache(around spreadIndex: Int) {
        let allowedRange = max(0, spreadIndex - controllerRetentionRadius)...(spreadIndex + controllerRetentionRadius)
        let obsoleteKeys = controllerCache.keys.filter { !allowedRange.contains($0) }
        for key in obsoleteKeys {
            removeCachedController(forSpreadIndex: key)
        }
    }

    private func clearControllerCache() {
        pageLoadGate.isSuspended = true
        prefetchTask?.cancel()
        prefetchTask = nil
        controllerPrewarmWorkItem?.cancel()
        controllerPrewarmWorkItem = nil
        let keys = Array(controllerCache.keys)
        for key in keys {
            removeCachedController(forSpreadIndex: key)
        }
    }

    private func removeCachedController(forSpreadIndex spreadIndex: Int) {
        guard let controller = controllerCache.removeValue(forKey: spreadIndex) else {
            return
        }

        controller.cancelLoading()
        controller.willMove(toParent: nil)
        controller.viewIfLoaded?.removeFromSuperview()
        controller.removeFromParent()
    }

    private func updateNeighborLoading() {
        let isCurrentLoadFinished = controllerCache[currentSpreadIndex]?.hasFinishedLoading == true
        pageLoadGate.isSuspended = !isCurrentLoadFinished
        guard isCurrentLoadFinished else {
            prefetchTask?.cancel()
            prefetchTask = nil
            controllerPrewarmWorkItem?.cancel()
            controllerPrewarmWorkItem = nil
            return
        }

        prefetchAround(spreadIndex: currentSpreadIndex)
        scheduleNeighborPrewarm(around: currentSpreadIndex)
    }

    private func prefetchAround(spreadIndex: Int) {
        let prefetchRange = max(0, spreadIndex - prefetchRadius)...min(spreads.count - 1, spreadIndex + prefetchRadius)
        let nearbyPageIndices = Array(Set(prefetchRange
            .flatMap { spreads[$0].displayPageIndices(for: layout.readingDirection) }
            .filter { $0 != currentPageIndex }))
            .sorted()

        guard !nearbyPageIndices.isEmpty else {
            return
        }

        let pageSource = document.pageSource
        prefetchTask?.cancel()
        ReaderPerformanceTrace.log("prefetchAround spread=\(spreadIndex) pages=\(nearbyPageIndices)")
        prefetchTask = Task(priority: .utility) {
            await pageSource.prefetchPages(at: nearbyPageIndices)
        }

        preparePageTurnFeedback()
    }

    private func scheduleNeighborPrewarm(around spreadIndex: Int) {
        guard spreads.count > 1 else {
            return
        }

        controllerPrewarmWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  spreadIndex == self.currentSpreadIndex,
                  self.controllerCache[spreadIndex]?.hasFinishedLoading == true else { return }
            self.prewarmNeighbors(around: spreadIndex)
        }
        controllerPrewarmWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func prewarmNeighbors(around spreadIndex: Int) {
        let neighborIndices = (max(0, spreadIndex - neighborPrewarmRadius)...min(spreads.count - 1, spreadIndex + neighborPrewarmRadius))
            .filter { $0 != spreadIndex }
            .sorted { lhs, rhs in
                abs(lhs - spreadIndex) < abs(rhs - spreadIndex)
            }

        ReaderPerformanceTrace.log("prewarmNeighbors around=\(spreadIndex) neighbors=\(neighborIndices)")
        for neighborIndex in neighborIndices {
            controller(forSpreadIndex: neighborIndex)?.prepareForPresentation()
        }
    }

    private func preparePageTurnFeedback() {
        pageTurnFeedbackGenerator.prepare()
    }

    private func handleInteractionBegan(on spreadIndex: Int) {
        lastInteractionBeganUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        ReaderPerformanceTrace.log("interactionBegan spread=\(spreadIndex)")
        preparePageTurnFeedback()
    }

    private func emitPageTurnFeedbackIfNeeded() {
        let now = DispatchTime.now().uptimeNanoseconds
        defer {
            lastSuccessfulPageTurnUptimeNanoseconds = now
            preparePageTurnFeedback()
        }

        guard shouldEmitPageTurnFeedback(now: now) else {
            ReaderPerformanceTrace.log(
                "pageTurnFeedback skipped after idle=\(ReaderPerformanceTrace.formatInterval(since: lastSuccessfulPageTurnUptimeNanoseconds))ms"
            )
            return
        }

        ReaderPerformanceTrace.measure("pageTurnFeedback impactOccurred") {
            pageTurnFeedbackGenerator.impactOccurred()
        }
    }

    private func shouldEmitPageTurnFeedback(now: UInt64) -> Bool {
        guard let lastSuccessfulPageTurnUptimeNanoseconds else {
            return true
        }

        return now - lastSuccessfulPageTurnUptimeNanoseconds < coldPageTurnFeedbackThresholdNanoseconds
    }

    private func observeMemoryWarningsIfNeeded() {
        guard memoryWarningObserver == nil else {
            return
        }

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryWarning()
            }
        }
    }

    private func handleMemoryWarning() {
        prefetchTask?.cancel()
        prefetchTask = nil
        controllerPrewarmWorkItem?.cancel()
        controllerPrewarmWorkItem = nil

        let keys = Array(controllerCache.keys)
        for key in keys where key != currentSpreadIndex {
            removeCachedController(forSpreadIndex: key)
        }
    }

    private func notifyPageChangedIfNeeded(_ pageIndex: Int) {
        guard lastReportedPageIndex != pageIndex else {
            return
        }

        lastReportedPageIndex = pageIndex
        DispatchQueue.main.async { [onPageChanged] in
            onPageChanged(pageIndex)
        }
    }

    @objc
    private func handleAdvance() {
        navigateByReadingOrder(step: 1)
    }

    @objc
    private func handleRightArrow() {
        navigateByReadingOrder(
            step: ReaderPagingDirection.step(forArrowPointingRight: true, direction: layout.readingDirection)
        )
    }

    @objc
    private func handleLeftArrow() {
        navigateByReadingOrder(
            step: ReaderPagingDirection.step(forArrowPointingRight: false, direction: layout.readingDirection)
        )
    }

    @objc
    private func handleRetreat() {
        navigateByReadingOrder(step: -1)
    }
}

private final class ReaderPagedCollectionViewCell: UICollectionViewCell {
    static let reuseIdentifier = "ReaderPagedCollectionViewCell"

    private weak var hostedView: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        contentView.backgroundColor = .black
        clipsToBounds = true
        contentView.clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearHostedView()
    }

    func setHostedView(_ view: UIView) {
        guard hostedView !== view else {
            return
        }

        clearHostedView()
        hostedView = view
        view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            view.topAnchor.constraint(equalTo: contentView.topAnchor),
            view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }

    func clearHostedView() {
        if let hostedView, hostedView.superview === contentView {
            hostedView.removeFromSuperview()
        }
        hostedView = nil
    }

    func layoutHostedViewIfNeeded() {
        contentView.setNeedsLayout()
        contentView.layoutIfNeeded()
        hostedView?.layoutIfNeeded()
    }
}

private struct LoadedComicPage: @unchecked Sendable {
    let index: Int
    let image: UIImage
}

@MainActor
private final class ComicImageSpreadViewController: UIViewController {
    let spreadIndex: Int

    private let spread: ReaderSpreadDescriptor
    private let document: ImageSequenceComicDocument
    private var layout: ReaderDisplayLayout
    private let zoomablePageView = ZoomableImagePageView()
    private let rotationContainerView = UIView()
    private let activityIndicator = UIActivityIndicatorView(style: .large)
    private let messageLabel = UILabel()

    private var imageViews: [UIImageView] = []
    private var loadedPages: [LoadedComicPage] = []
    private var hasStartedLoading = false
    private var hasStartedPageRead = false
    private(set) var hasFinishedLoading = false
    private var loadTask: Task<Void, Never>?
    private let loadGate: ReaderPageLoadGate
    private var loadsWithoutGate: Bool
    private var lastViewportSize: CGSize = .zero
    private var targetViewportSize: CGSize?
    private var needsViewportResetOnNextLayout = true
    private var hasReportedContentShown = false
    private let previewNamespace: String
    private var previewObserver: NSObjectProtocol?
    private let onTapRegion: (ReaderTapRegion) -> Void
    var onZoomStateChanged: ((Bool) -> Void)?
    var onInteractionBegan: (() -> Void)?
    /// Called once, when the page or its error is on screen.
    var onContentShown: (() -> Void)?
    var onLoadFinished: (() -> Void)?

    var heroPage: ReaderHeroPage? {
        guard isViewLoaded, !imageViews.isEmpty else {
            return nil
        }

        let contentRect = rotationContainerView
            .convert(rotationContainerView.bounds, to: zoomablePageView)
            .intersection(zoomablePageView.bounds)
        return ReaderHeroPage(view: zoomablePageView, contentRect: contentRect)
    }

    init(
        spreadIndex: Int,
        spread: ReaderSpreadDescriptor,
        document: ImageSequenceComicDocument,
        layout: ReaderDisplayLayout,
        loadGate: ReaderPageLoadGate,
        loadsWithoutGate: Bool,
        onTapRegion: @escaping (ReaderTapRegion) -> Void
    ) {
        self.spreadIndex = spreadIndex
        self.spread = spread
        self.document = document
        self.layout = layout
        self.loadGate = loadGate
        self.loadsWithoutGate = loadsWithoutGate
        self.previewNamespace = ReaderPageCache.namespace(for: document.url)
        self.onTapRegion = onTapRegion
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        loadTask?.cancel()
        if let previewObserver {
            NotificationCenter.default.removeObserver(previewObserver)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .black
        configureSubviews()
        loadImagesIfNeeded()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        zoomablePageView.tapEdgeRatio = preferredTapEdgeRatio()

        let viewportSize = zoomablePageView.bounds.size
        synchronizeLoadedPages(for: viewportSize)
    }

    private func configureSubviews() {
        zoomablePageView.translatesAutoresizingMaskIntoConstraints = false
        zoomablePageView.tapEdgeRatio = preferredTapEdgeRatio()
        zoomablePageView.onTapRegion = { [weak self] tapRegion in
            self?.onTapRegion(tapRegion)
        }
        zoomablePageView.onZoomStateChanged = { [weak self] isZoomed in
            self?.onZoomStateChanged?(isZoomed)
        }
        zoomablePageView.onInteractionBegan = { [weak self] in
            self?.onInteractionBegan?()
        }

        rotationContainerView.backgroundColor = .black
        zoomablePageView.contentContainerView.addSubview(rotationContainerView)

        activityIndicator.translatesAutoresizingMaskIntoConstraints = false
        activityIndicator.hidesWhenStopped = true

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.textColor = .secondaryLabel
        messageLabel.font = .preferredFont(forTextStyle: .body)
        messageLabel.numberOfLines = 0
        messageLabel.textAlignment = .center
        messageLabel.isHidden = true

        view.addSubview(zoomablePageView)
        view.addSubview(activityIndicator)
        view.addSubview(messageLabel)

        NSLayoutConstraint.activate([
            zoomablePageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            zoomablePageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            zoomablePageView.topAnchor.constraint(equalTo: view.topAnchor),
            zoomablePageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            activityIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            activityIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            messageLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            messageLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            messageLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    private func loadImagesIfNeeded() {
        guard !hasStartedLoading else {
            return
        }

        hasStartedLoading = true
        activityIndicator.startAnimating()
        messageLabel.isHidden = true
        ReaderPerformanceTrace.log(
            "spread=\(spreadIndex) loadImagesIfNeeded pages=\(spread.displayPageIndices(for: layout.readingDirection))"
        )

        let pageSource = document.pageSource
        let pageIndices = spread.displayPageIndices(for: layout.readingDirection)
        let pageNames = pageIndices.map { index in
            document.pageName(at: index) ?? String(localized: "Page \(index + 1)")
        }
        let shouldPreferFullResolution = layout.fitMode == .originalSize
        let decodeMaxPixelSize = preferredDecodeMaxPixelSize()

        observePreviewUpdates(for: pageIndices)
        applyPreviewIfAvailable(for: pageIndices, resetZoomScale: true)

        let loadGate = loadGate
        let loadsWithoutGate = loadsWithoutGate
        loadTask = Task { [weak self] in
            var holdsPermit = false
            defer {
                if holdsPermit { loadGate.signal() }
            }
            if !loadsWithoutGate {
                do {
                    try await loadGate.wait()
                    holdsPermit = true
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self?.hasStartedPageRead = true
            let loadStart = DispatchTime.now().uptimeNanoseconds
            let decodingTask = Task.detached(priority: .userInitiated) { () -> Result<[LoadedComicPage], Error> in
                do {
                    var loadedPages: [LoadedComicPage] = []
                    loadedPages.reserveCapacity(pageIndices.count)

                    for index in pageIndices {
                        try Task.checkCancellation()
                        let data = try await pageSource.dataForPage(at: index)
                        try Task.checkCancellation()
                        let image = autoreleasepool {
                            ReaderPagedImageDecoder.decodeImage(
                                from: data,
                                maxPixelSize: decodeMaxPixelSize,
                                preferFullResolution: shouldPreferFullResolution
                            )
                        }
                        guard let image else {
                            throw ReaderSpreadImageError.decodeFailed(index: index)
                        }
                        try Task.checkCancellation()

                        loadedPages.append(LoadedComicPage(index: index, image: image))
                    }

                    return .success(loadedPages)
                } catch {
                    return .failure(error)
                }
            }
            let result = await withTaskCancellationHandler {
                await decodingTask.value
            } onCancel: {
                decodingTask.cancel()
            }

            guard !Task.isCancelled, let self else {
                return
            }

            self.removePreviewObserver()
            self.activityIndicator.stopAnimating()

            switch result {
            case .success(let loadedPages):
                let shouldResetZoomScale = self.imageViews.isEmpty
                ReaderPerformanceTrace.log(
                    "spread=\(self.spreadIndex) loadSuccess pages=\(loadedPages.count) elapsed=\(ReaderPerformanceTrace.format(nanoseconds: DispatchTime.now().uptimeNanoseconds - loadStart))ms"
                )
                loadedPages.forEach { loadedPage in
                    ReaderPagePreviewStore.shared.store(
                        loadedPage.image,
                        namespace: self.previewNamespace,
                        pageIndex: loadedPage.index
                    )
                }
                self.loadedPages = loadedPages
                self.messageLabel.isHidden = true
                self.configureImageViews(with: loadedPages)
                self.synchronizeLoadedPages(
                    for: self.zoomablePageView.bounds.size,
                    forceReset: shouldResetZoomScale
                )
            case .failure(let error):
                ReaderPerformanceTrace.log(
                    "spread=\(self.spreadIndex) loadFailure elapsed=\(ReaderPerformanceTrace.format(nanoseconds: DispatchTime.now().uptimeNanoseconds - loadStart))ms error=\(AppLogSanitizer.errorDescription(error))"
                )
                let fallbackMessage = pageNames.joined(separator: ", ")
                self.presentError(
                    error.userFacingMessage.isEmpty
                        ? String(localized: "Unable to decode spread: \(fallbackMessage)")
                        : error.userFacingMessage
                )
            }
            self.hasFinishedLoading = true
            self.loadTask = nil
            self.onLoadFinished?()
        }
    }

    func prioritizeLoading() {
        guard !loadsWithoutGate else { return }
        loadsWithoutGate = true
        guard hasStartedLoading, !hasStartedPageRead, !hasFinishedLoading else { return }
        loadTask?.cancel()
        hasStartedLoading = false
        loadImagesIfNeeded()
    }

    func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
        onLoadFinished = nil
        removePreviewObserver()
    }

    private func observePreviewUpdates(for pageIndices: [Int]) {
        removePreviewObserver()

        previewObserver = NotificationCenter.default.addObserver(
            forName: .readerPagePreviewDidUpdate,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let info = readerPagePreviewUpdateInfo(from: notification)
            Task { @MainActor [weak self, info] in
                guard let self,
                      let info,
                      info.namespace == self.previewNamespace,
                      pageIndices.contains(info.pageIndex)
                else {
                    return
                }

                self.applyPreviewIfAvailable(
                    for: pageIndices,
                    resetZoomScale: self.imageViews.isEmpty
                )
            }
        }
    }

    private func removePreviewObserver() {
        if let previewObserver {
            NotificationCenter.default.removeObserver(previewObserver)
            self.previewObserver = nil
        }
    }

    private func applyPreviewIfAvailable(for pageIndices: [Int], resetZoomScale: Bool) {
        let previewPages = pageIndices.compactMap { index -> LoadedComicPage? in
            guard let image = ReaderPagePreviewStore.shared.image(
                namespace: previewNamespace,
                pageIndex: index
            ) else {
                return nil
            }

            return LoadedComicPage(index: index, image: image)
        }

        guard previewPages.count == pageIndices.count else {
            return
        }

        ReaderPerformanceTrace.log("spread=\(spreadIndex) appliedPreview pages=\(pageIndices)")
        activityIndicator.stopAnimating()
        messageLabel.isHidden = true
        loadedPages = previewPages
        configureImageViews(with: previewPages)
        synchronizeLoadedPages(
            for: zoomablePageView.bounds.size,
            forceReset: resetZoomScale
        )
    }

    private func configureImageViews(with loadedPages: [LoadedComicPage]) {
        imageViews.forEach { $0.removeFromSuperview() }
        imageViews = loadedPages.map { loadedPage in
            let imageView = UIImageView(image: loadedPage.image)
            imageView.contentMode = .scaleToFill
            imageView.backgroundColor = .black
            rotationContainerView.addSubview(imageView)
            return imageView
        }
    }

    @discardableResult
    private func synchronizeLoadedPages(
        for viewportSize: CGSize,
        forceReset: Bool = false
    ) -> Bool {
        let action = ReaderViewportLayoutAction.resolve(
            currentSize: viewportSize,
            previousSize: lastViewportSize,
            targetSize: targetViewportSize,
            resetRequired: needsViewportResetOnNextLayout || forceReset
        )
        lastViewportSize = viewportSize

        switch action {
        case .waitForTargetViewport:
            return false
        case .preserveViewport:
            return layoutLoadedPages(resetZoomScale: false)
        case .resetViewport:
            guard layoutLoadedPages(resetZoomScale: true) else {
                return false
            }

            needsViewportResetOnNextLayout = false
            if let targetViewportSize,
               ReaderViewportLayoutAction.sizesMatch(viewportSize, targetViewportSize) {
                self.targetViewportSize = nil
            }
            return true
        }
    }

    @discardableResult
    private func layoutLoadedPages(resetZoomScale: Bool) -> Bool {
        guard !loadedPages.isEmpty else {
            zoomablePageView.clearContentLayout()
            return false
        }

        let boundsSize = zoomablePageView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else {
            return false
        }

        let spacing = ReaderSpreadPageGeometry.spacing(
            pageCount: loadedPages.count,
            pageSpacingEnabled: layout.pageSpacingEnabled
        )
        let naturalSizes = loadedPages.map(\.image.size)
        let naturalContentHeight = naturalSizes.map(\.height).max() ?? 0
        let naturalContentWidth = naturalSizes.reduce(CGFloat(0)) { partialResult, size in
            partialResult + size.width
        } + CGFloat(max(0, loadedPages.count - 1)) * spacing

        guard naturalContentWidth > 0, naturalContentHeight > 0 else {
            return false
        }

        var currentX: CGFloat = 0
        for (imageView, imageSize) in zip(imageViews, naturalSizes) {
            let originY = (naturalContentHeight - imageSize.height) * 0.5
            imageView.frame = CGRect(origin: CGPoint(x: currentX, y: originY), size: imageSize)
            currentX += imageSize.width + spacing
        }

        let naturalContentSize = CGSize(width: naturalContentWidth, height: naturalContentHeight)
        let rotatedContentSize = layout.rotation.rotatedSize(for: naturalContentSize)
        let shouldSnapToPreferredViewport = resetZoomScale || zoomablePageView.isAtPreferredZoom

        rotationContainerView.transform = .identity
        rotationContainerView.frame = CGRect(origin: .zero, size: rotatedContentSize)
        rotationContainerView.bounds = CGRect(origin: .zero, size: naturalContentSize)
        rotationContainerView.center = CGPoint(
            x: rotatedContentSize.width * 0.5,
            y: rotatedContentSize.height * 0.5
        )
        rotationContainerView.transform = CGAffineTransform(rotationAngle: layout.rotation.radians)

        zoomablePageView.configureContentLayout(
            size: rotatedContentSize,
            fitMode: layout.fitMode,
            resetZoomScale: shouldSnapToPreferredViewport
        )
        reportContentShownIfNeeded()
        return true
    }

    private func reportContentShownIfNeeded() {
        guard !hasReportedContentShown else {
            return
        }

        hasReportedContentShown = true
        onContentShown?()
    }

    func setPageSpacingEnabled(_ pageSpacingEnabled: Bool) {
        guard layout.pageSpacingEnabled != pageSpacingEnabled else {
            return
        }

        layout.pageSpacingEnabled = pageSpacingEnabled
        guard isViewLoaded else {
            return
        }

        _ = synchronizeLoadedPages(for: zoomablePageView.bounds.size)
    }

    private func presentError(_ message: String) {
        loadedPages = []
        imageViews.forEach { $0.removeFromSuperview() }
        imageViews.removeAll()
        rotationContainerView.transform = .identity
        rotationContainerView.bounds = .zero
        rotationContainerView.frame = .zero
        zoomablePageView.clearContentLayout()
        reportContentShownIfNeeded()
        messageLabel.text = message
        messageLabel.isHidden = false
    }

    func requireViewportSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else {
            return
        }

        if let targetViewportSize,
           ReaderViewportLayoutAction.sizesMatch(targetViewportSize, size) {
            return
        }
        if targetViewportSize == nil,
           !needsViewportResetOnNextLayout,
           ReaderViewportLayoutAction.sizesMatch(lastViewportSize, size) {
            return
        }

        targetViewportSize = size
        needsViewportResetOnNextLayout = true

        guard let loadedView = viewIfLoaded else {
            return
        }

        // Stage detached pages at the new size without forcing every cached page
        // to relayout on each live-resize tick. Prewarm or hosting finishes it.
        if loadedView.superview == nil {
            loadedView.bounds = CGRect(origin: .zero, size: size)
        }
        loadedView.setNeedsLayout()
    }

    /// Returns a zoomed spread to fit. A spread already at fit keeps its
    /// scroll position (fit width or height can still scroll).
    func restorePreferredViewportState() {
        guard !loadedPages.isEmpty, !zoomablePageView.isAtPreferredZoom else {
            return
        }

        needsViewportResetOnNextLayout = true
        if !synchronizeLoadedPages(for: zoomablePageView.bounds.size),
           targetViewportSize == nil {
            zoomablePageView.restorePreferredViewportState()
        }
    }

    func prepareForPresentation() {
        ReaderPerformanceTrace.measure(
            "spread=\(spreadIndex) prepareForPresentation loadedPages=\(loadedPages.count)"
        ) {
            loadViewIfNeeded()
            synchronizeViewportIfNeeded()

            guard !loadedPages.isEmpty else {
                onZoomStateChanged?(false)
                return
            }
        }
    }

    // Re-hosting can follow a canceled page swipe, so do not treat user zoom as stale.
    func refreshHostedLayout() {
        ReaderPerformanceTrace.measure(
            "spread=\(spreadIndex) refreshHostedLayout loadedPages=\(loadedPages.count)"
        ) {
            loadViewIfNeeded()
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    func prewarmForUpcomingPresentation() {
        ReaderPerformanceTrace.measure(
            "spread=\(spreadIndex) prewarmForUpcomingPresentation loadedPages=\(loadedPages.count)"
        ) {
            loadViewIfNeeded()
            synchronizeViewportIfNeeded()
            guard !loadedPages.isEmpty else {
                return
            }
        }
    }

    private func synchronizeViewportIfNeeded() {
        guard targetViewportSize != nil || needsViewportResetOnNextLayout else {
            return
        }

        if view.superview == nil, let targetViewportSize {
            view.bounds = CGRect(origin: .zero, size: targetViewportSize)
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()

        if !loadedPages.isEmpty,
           targetViewportSize != nil || needsViewportResetOnNextLayout {
            synchronizeLoadedPages(for: zoomablePageView.bounds.size)
        }
    }

    private func preferredTapEdgeRatio() -> CGFloat {
        let referenceWidth = max(zoomablePageView.bounds.width, view.bounds.width)
        return referenceWidth >= AppLayout.regularReaderLayoutMinWidth ? 0.18 : 0.24
    }

    private func preferredDecodeMaxPixelSize() -> Int {
        let bounds = zoomablePageView.bounds == .zero ? view.bounds : zoomablePageView.bounds
        let baseDimension = max(bounds.width, bounds.height)
        let normalizedDimension = max(baseDimension, 720)
        let screenScale = view.window?.windowScene?.screen.scale ?? traitCollection.displayScale
        let zoomFactor = min(max(zoomablePageView.maximumZoomScale, 2.5), 3.5)
        let spreadFactor: CGFloat = spread.pageIndices.count > 1 ? 1.2 : 1.5
        let estimatedPixels = normalizedDimension * screenScale * zoomFactor * spreadFactor
        return max(1600, min(Int(estimatedPixels.rounded()), 8192))
    }
}

nonisolated enum ReaderPagedImageDecoder {
    static func decodeImage(
        from data: Data,
        maxPixelSize: Int,
        preferFullResolution: Bool
    ) -> UIImage? {
        guard !preferFullResolution else {
            return fullyDecodedImage(from: data)
        }

        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return fullyDecodedImage(from: data)
        }

        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pixelWidth = properties[kCGImagePropertyPixelWidth] as? CGFloat,
           let pixelHeight = properties[kCGImagePropertyPixelHeight] as? CGFloat {
            let maxSourceDimension = max(pixelWidth, pixelHeight)
            if maxSourceDimension <= CGFloat(maxPixelSize) * 1.1 {
                return fullyDecodedImage(from: data)
            }
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize)
        ]

        if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
            return UIImage(cgImage: thumbnail)
        }

        return fullyDecodedImage(from: data)
    }

    /// `UIImage(data:)` waits for Core Animation's first draw to decode, which would stall
    /// the page turn on the main thread, so the loading task finishes the work instead.
    private static func fullyDecodedImage(from data: Data) -> UIImage? {
        guard let image = UIImage(data: data) else {
            return nil
        }

        return image.preparingForDisplay() ?? image
    }
}

private enum ReaderSpreadImageError: LocalizedError {
    case decodeFailed(index: Int)

    var errorDescription: String? {
        switch self {
        case .decodeFailed(let index):
            return String(localized: "The image data for page \(index + 1) could not be decoded.")
        }
    }
}
