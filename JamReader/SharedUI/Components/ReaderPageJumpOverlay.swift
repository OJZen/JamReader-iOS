import SwiftUI
import UIKit

struct ReaderPageJumpOverlay: View {
    @Binding var pageNumberText: String

    let currentPageNumber: Int
    let pageCount: Int
    /// The document whose pages the drag preview shows; nil shows no preview.
    let document: ComicDocument?
    /// Right to left mirrors the slider: page 1 at the right end.
    let readingDirection: ReaderReadingDirection
    let onCancel: () -> Void
    let onJump: () -> Void

    @FocusState private var isPageFieldFocused: Bool
    @State private var keyboardOverlap: CGFloat = 0
    @State private var sliderPageNumber: Double = 1
    @State private var isDraggingSlider = false
    @State private var cardHeight: CGFloat = 300

    init(
        pageNumberText: Binding<String>,
        currentPageNumber: Int,
        pageCount: Int,
        document: ComicDocument? = nil,
        readingDirection: ReaderReadingDirection = .leftToRight,
        onCancel: @escaping () -> Void,
        onJump: @escaping () -> Void
    ) {
        self._pageNumberText = pageNumberText
        self.currentPageNumber = currentPageNumber
        self.pageCount = pageCount
        self.document = document
        self.readingDirection = readingDirection
        self.onCancel = onCancel
        self.onJump = onJump
    }

    private var maximumPageCount: Int {
        max(pageCount, 1)
    }

    private var clampedCurrentPage: Int {
        min(max(currentPageNumber, 1), maximumPageCount)
    }

    private var isValidPageNumber: Bool {
        guard let pageNumber = Int(pageNumberText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }

        return (1...maximumPageCount).contains(pageNumber)
    }

    private var selectedPageNumber: Int {
        min(max(Int(sliderPageNumber.rounded()), 1), maximumPageCount)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()

                // Tapping outside the card closes it, keyboard included.
                ReaderPageJumpKeyboardDismissLayer(onTapOutside: onCancel)
                    .ignoresSafeArea()

                // Anchored to the bottom, which leaves the room above the
                // card to the drag preview.
                VStack(spacing: Self.previewSpacing) {
                    dragPreview(in: proxy.size)
                    card
                }
                .padding(.bottom, bottomInset)
                .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isDraggingSlider)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.95)))
    }

    private static let previewSpacing: CGFloat = Spacing.sm
    /// Below this width the preview is too small to read and is left out.
    private static let minimumPreviewWidth: CGFloat = 120

    /// Above the keyboard while typing, otherwise inside the bottom safe area.
    private var bottomInset: CGFloat {
        max(keyboardOverlap, ReaderPageJumpWindow.safeAreaInsets.bottom) + Spacing.md
    }

    /// The bottom bar's floating preview, shown only while the slider is dragged.
    @ViewBuilder
    private func dragPreview(in size: CGSize) -> some View {
        if isDraggingSlider, let document {
            // Sized for where the card rests once the keyboard is gone, so
            // the preview keeps one size while the card settles.
            let safeAreaInsets = ReaderPageJumpWindow.safeAreaInsets
            let availableHeight = size.height
                - safeAreaInsets.top
                - safeAreaInsets.bottom
                - cardHeight
                - Self.previewSpacing
                - Spacing.md * 2
            let previewWidth = min(
                ReaderFloatingPagePreview.previewWidth(forAvailableWidth: size.width),
                (availableHeight - ReaderFloatingPagePreview.chromeHeight) / 1.42
            )
            if previewWidth >= Self.minimumPreviewWidth {
                ReaderFloatingPagePreview(
                    document: document,
                    pageIndex: selectedPageNumber - 1,
                    previewWidth: previewWidth
                )
                .allowsHitTesting(false)
                .transition(.scale(scale: 0.92, anchor: .bottom).combined(with: .opacity))
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Go to Page")
                    .font(AppFont.headline())
                    .foregroundStyle(.primary)

                Text("Page \(clampedCurrentPage) of \(maximumPageCount)")
                    .font(AppFont.footnote(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            TextField("Page", text: $pageNumberText)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(AppFont.title3(.semibold).monospacedDigit())
                .padding(.horizontal, Spacing.md)
                .frame(height: 48)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.lg, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.lg, style: .continuous)
                        .stroke(
                            isPageFieldFocused ? Color.appReaderAccent.opacity(0.5) : Color.black.opacity(0.08),
                            lineWidth: isPageFieldFocused ? 1.5 : 1
                        )
                )
                .focused($isPageFieldFocused)

            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(spacing: Spacing.sm) {
                    Text("Selected")
                        .font(AppFont.footnote(.medium))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text("\(selectedPageNumber) / \(maximumPageCount)")
                        .font(AppFont.footnote(.medium).monospacedDigit())
                        .foregroundStyle(.primary)
                }

                Slider(
                    value: $sliderPageNumber,
                    in: 1...Double(maximumPageCount),
                    step: 1
                ) { editing in
                    if editing {
                        isPageFieldFocused = false
                    }
                    isDraggingSlider = editing
                }
                .tint(.appReaderAccent)
                // Mirrors the track and its fill; the value stays a page number.
                .environment(
                    \.layoutDirection,
                    readingDirection == .rightToLeft ? .rightToLeft : .leftToRight
                )
                .onChange(of: sliderPageNumber) { _, newValue in
                    let pageNumber = min(max(Int(newValue.rounded()), 1), maximumPageCount)
                    let updatedText = "\(pageNumber)"
                    guard pageNumberText != updatedText else {
                        return
                    }

                    pageNumberText = updatedText
                }
            }

            HStack(spacing: Spacing.sm) {
                Button("Cancel", action: onCancel)
                    .pageJumpButtonStyle(prominent: false)
                    .controlSize(.large)

                Button("OK", action: onJump)
                    .pageJumpButtonStyle(prominent: true)
                    .tint(.appJam)
                    .controlSize(.large)
                    .disabled(!isValidPageNumber)
            }
        }
        .padding(Spacing.lg)
        .frame(maxWidth: 320)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.xl, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CornerRadius.xl, style: .continuous)
                .stroke(Color.black.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.2), radius: 20, y: 8)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            cardHeight = height
        }
        .padding(.horizontal, Spacing.xl)
        .overlayTransition(true)
        // The field is not focused on open, so the keyboard stays down until
        // the user taps it; the slider is usually enough.
        .onAppear {
            synchronizeSliderSelection(with: pageNumberText)
        }
        .onChange(of: pageNumberText) { _, newValue in
            synchronizeSliderSelection(with: newValue)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            updateKeyboardOverlap(from: notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { notification in
            updateKeyboardOverlap(from: notification)
        }
    }

    private func updateKeyboardOverlap(from notification: Notification) {
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
            return
        }

        // The window, not the screen: iPad multitasking and iPhone Duo windows
        // are smaller than the screen. Without a window there is nothing to lift.
        guard let windowHeight = ReaderPageJumpWindow.current?.bounds.height else {
            return
        }
        let overlap = max(0, windowHeight - endFrame.minY)
        let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25

        withAnimation(.easeOut(duration: duration)) {
            keyboardOverlap = overlap
        }
    }

    private func synchronizeSliderSelection(with text: String) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pageNumber = Int(trimmedText), (1...maximumPageCount).contains(pageNumber) else {
            return
        }

        let targetValue = Double(pageNumber)
        guard sliderPageNumber != targetValue else {
            return
        }

        sliderPageNumber = targetValue
    }
}

/// The overlay ignores the safe area, so it reads the window's own insets.
private enum ReaderPageJumpWindow {
    static var current: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: \.isKeyWindow)
    }

    static var safeAreaInsets: UIEdgeInsets {
        current?.safeAreaInsets ?? .zero
    }
}

private extension View {
    /// Liquid Glass buttons from iOS 26; bordered buttons before it.
    @ViewBuilder
    func pageJumpButtonStyle(prominent: Bool) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else if prominent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
    }
}

private struct ReaderPageJumpKeyboardDismissLayer: UIViewRepresentable {
    let onTapOutside: () -> Void

    func makeUIView(context: Context) -> ReaderKeyboardDismissView {
        let view = ReaderKeyboardDismissView()
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ uiView: ReaderKeyboardDismissView, context: Context) {
        uiView.onBackgroundTap = { [weak uiView] in
            uiView?.window?.endEditing(true)
            onTapOutside()
        }
    }
}

final class ReaderKeyboardDismissView: UIView, UIGestureRecognizerDelegate {
    var onBackgroundTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap))
        tapGesture.cancelsTouchesInView = false
        tapGesture.delegate = self
        addGestureRecognizer(tapGesture)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc
    private func handleBackgroundTap() {
        onBackgroundTap?()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let touchedView = touch.view else {
            return true
        }

        var currentView: UIView? = touchedView
        while let view = currentView {
            if view is UIControl {
                return false
            }

            currentView = view.superview
        }

        return true
    }
}
