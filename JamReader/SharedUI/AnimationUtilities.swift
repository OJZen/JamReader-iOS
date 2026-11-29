import SwiftUI
import UIKit

// MARK: - Chrome Toggle

extension View {
    /// Fades reader chrome (top/bottom bars) in and out with consistent animation.
    func chromeVisibility(_ isVisible: Bool) -> some View {
        self
            .opacity(isVisible ? 1 : 0)
            .animation(AppAnimation.chromeToggle, value: isVisible)
            .allowsHitTesting(isVisible)
    }
}

// MARK: - Sheet Transition

extension View {
    /// Applies a slide + fade transition for bottom sheets and overlays.
    func sheetTransition(_ isPresented: Bool, edge: Edge = .bottom) -> some View {
        self
            .transition(.move(edge: edge).combined(with: .opacity))
            .animation(AppAnimation.sheetPresent, value: isPresented)
    }
}

// MARK: - Overlay Pop

extension View {
    /// Scale-and-fade pop transition for contextual overlays (page jump, thumbnails).
    func overlayTransition(_ isVisible: Bool) -> some View {
        self
            .scaleEffect(isVisible ? 1 : 0.85)
            .opacity(isVisible ? 1 : 0)
            .animation(AppAnimation.overlayPop, value: isVisible)
    }
}

// MARK: - State Change

extension View {
    /// Rolls the digits that changed; a cross-fade with Reduce Motion.
    /// Animates only inside an animated transaction (`AppAnimation.stateChange`).
    func stateChangeNumericText() -> some View {
        modifier(StateChangeNumericTextModifier())
    }
}

extension View {
    /// Outline ↔ filled symbol replace (bookmark, Save Folder pin); a
    /// cross-fade with Reduce Motion, where the system replace still scales.
    func stateChangeSymbolReplace() -> some View {
        modifier(StateChangeSymbolReplaceModifier())
    }
}

private struct StateChangeSymbolReplaceModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    func body(content: Content) -> some View {
        content.contentTransition(accessibilityReduceMotion ? .opacity : .symbolEffect(.replace))
    }
}

private struct StateChangeNumericTextModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    func body(content: Content) -> some View {
        content.contentTransition(accessibilityReduceMotion ? .opacity : .numericText())
    }
}

extension AnyTransition {
    /// A status symbol (favorite star, task result icon) appearing or
    /// disappearing; a cross-fade with Reduce Motion.
    static func stateSymbol(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : AnyTransition(.symbolEffect(.appear)).combined(with: .opacity)
    }

    /// A task's progress card: fades where its result card appears.
    static var taskProgress: AnyTransition { .opacity }

    /// A task's result card: fades in over the finished progress, then
    /// slides down out of view when dismissed; fades only with Reduce Motion.
    static func taskResult(reduceMotion: Bool) -> AnyTransition {
        .asymmetric(
            insertion: .opacity,
            removal: reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity)
        )
    }
}

extension UIView {
    /// Cross-fades whatever this view's layer shows next (text, image,
    /// visibility of sublayers). Core Animation, so it also runs inside
    /// `UIView.performWithoutAnimation` cell reconfiguration.
    func addStateChangeCrossFade() {
        let transition = CATransition()
        transition.type = .fade
        transition.duration = AppAnimation.stateChangeDuration
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(transition, forKey: "jamreader.stateChange")
    }
}

extension UIImageView {
    /// Shows a status symbol, or hides the view for `nil`. With `animated`
    /// the symbol appears, replaces or disappears through its symbol effect,
    /// or cross-fades with Reduce Motion. `wasVisible` is what the view
    /// showed before this update (cells reset before configuring).
    func setStateSymbol(
        _ systemImage: String?,
        tintColor: UIColor?,
        animated: Bool,
        wasVisible: Bool
    ) {
        let reducesMotion = UIAccessibility.isReduceMotionEnabled
        // A reused cell must not keep, or later finish, the last item's fade.
        layer.removeAnimation(forKey: Self.stateFadeKey)
        guard let systemImage, let image = UIImage(systemName: systemImage) else {
            guard animated, wasVisible else {
                removeAllSymbolEffects(animated: false)
                isHidden = true
                return
            }
            isHidden = false
            if reducesMotion {
                fadeLayerOpacity(from: 1, to: 0) { [weak self] in
                    self?.isHidden = true
                }
                return
            }
            addSymbolEffect(.disappear) { [weak self] context in
                guard context.isFinished, let self else {
                    return
                }
                self.isHidden = true
                self.removeAllSymbolEffects(animated: false)
            }
            return
        }

        self.tintColor = tintColor
        isHidden = false
        guard animated else {
            removeAllSymbolEffects(animated: false)
            self.image = image
            return
        }
        if reducesMotion {
            removeAllSymbolEffects(animated: false)
            if wasVisible {
                addStateChangeCrossFade()
                self.image = image
            } else {
                self.image = image
                fadeLayerOpacity(from: 0, to: 1, completion: nil)
            }
        } else if wasVisible {
            setSymbolImage(image, contentTransition: .replace)
        } else {
            self.image = image
            addSymbolEffect(.disappear, animated: false)
            addSymbolEffect(.appear)
        }
    }

    private static let stateFadeKey = "jamreader.stateFade"
    private static let stateFadeTokenKey = "jamreader.stateFadeToken"

    /// Core Animation fade, so it also runs inside `performWithoutAnimation`.
    /// The completion runs only if this fade is still the view's current one.
    private func fadeLayerOpacity(from: Float, to: Float, completion: (() -> Void)?) {
        let token = UUID()
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self,
                  let current = self.layer.animation(forKey: Self.stateFadeKey),
                  current.value(forKey: Self.stateFadeTokenKey) as? UUID == token else {
                return
            }
            self.layer.removeAnimation(forKey: Self.stateFadeKey)
            completion?()
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = AppAnimation.stateChangeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        fade.setValue(token, forKey: Self.stateFadeTokenKey)
        layer.add(fade, forKey: Self.stateFadeKey)
        CATransaction.commit()
    }
}

// MARK: - Skeleton Loading

struct SkeletonView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    var cornerRadius: CGFloat = CornerRadius.md

    @State private var shimmerOffset: CGFloat = -1

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(Color(.systemGray5))
            .overlay {
                if !accessibilityReduceMotion {
                    GeometryReader { geometry in
                        let width = geometry.size.width
                        LinearGradient(
                            colors: [.clear, Color.white.opacity(0.25), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: width * 0.6)
                        .offset(x: shimmerOffset * width)
                        .onAppear {
                            withAnimation(
                                .linear(duration: 1.2)
                                .repeatForever(autoreverses: false)
                            ) {
                                shimmerOffset = 1.4
                            }
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

extension View {
    /// Overlays a shimmer skeleton when loading; reveals content when done.
    func skeleton(isLoading: Bool) -> some View {
        self
            .opacity(isLoading ? 0 : 1)
            .overlay(
                Group {
                    if isLoading {
                        SkeletonView()
                    }
                }
            )
            .animation(AppAnimation.standard, value: isLoading)
    }
}
