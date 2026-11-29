#if canImport(UIKit)
import DesignSystem
import SwiftUI
import UIKit

/// How the page sheet's popover arrives and leaves on a wide screen (owner, 2026-11-29: "needs to
/// show with a nice animation that matches our style").
///
/// It grows out of the button: the whole popover (card, arrow and shadow, one layer) scales up
/// about the arrow's tip on `Motion.popoverOpen`, solid within a few frames, and its content
/// fades in and settles a moment after the card. It leaves the same way back, faster
/// (`Motion.popoverClose`). The popover itself stays the system's: its place, the tap outside,
/// keyboard avoidance and accessibility are untouched.
///
/// Every animation is an explicit Core Animation one on a transform or an opacity: the layers'
/// own values never change (identity, 1), so UIKit can lay the popover out at any time, nothing
/// is laid out per frame, and the motion runs in the render server from the tap's own commit.
/// A close reads where the layers are on screen and leaves from there, so a tap mid-open closes
/// from where the popover is.
///
/// Finding what to animate means walking UIKit's own popover views, which are not API and may
/// change. The walk only trusts what it can check (`parts`); when it finds no card, the popover
/// fades in as the system's does (`fadeIn`) and closes under the system's fade alone.
@MainActor
enum PagePopoverMotion {
    static let key = "pagePopover"

    /// What the motion moves: `card`, the system's view holding the paper background and the
    /// sheet's view (the whole popover, shadow included); `surface`, the paper; `tip`, the
    /// arrow's tip measured from the card's center, the point it scales about.
    struct Parts {
        let card: UIView
        let surface: PaperPopoverBackground
        let tip: CGPoint
    }

    /// The popover around `content`, below `container` (the presentation's container view), or
    /// nil when the views are not the shape the motion expects: no `PaperPopoverBackground`
    /// beside `content`, the container itself as the card (it holds the dimming view too), or no
    /// size yet. Nil as a bottom sheet.
    static func parts(of content: UIView, in container: UIView?) -> Parts? {
        var ancestor = content.superview
        while let card = ancestor, card !== container, !(card is UIWindow) {
            let nearby = card.subviews + card.subviews.flatMap(\.subviews)
            if let surface = nearby.lazy.compactMap({ $0 as? PaperPopoverBackground }).first {
                if surface.bounds.isEmpty || card.bounds.isEmpty { card.layoutIfNeeded() }
                guard !surface.bounds.isEmpty, !card.bounds.isEmpty else { return nil }
                surface.layoutIfNeeded()
                let tip = card.convert(surface.arrowTip, from: surface)
                return Parts(card: card, surface: surface, tip: CGPoint(x: tip.x - card.bounds.midX, y: tip.y - card.bounds.midY))
            }
            ancestor = card.superview
        }
        return nil
    }

    /// What fades in when `parts` finds nothing: the topmost view under `container` that holds
    /// `content` (the system's popover, as its own fade moves it), else `content` itself.
    static func fallbackView(of content: UIView, in container: UIView?) -> UIView {
        guard let container else { return content }
        var view = content
        while let parent = view.superview, parent !== container {
            if parent is UIWindow { return content }
            view = parent
        }
        return view.superview === container ? view : content
    }

    /// The system's appearance in place of the growth: a fade of `layer`, the Reduce Motion
    /// crossfade's length.
    static func fadeIn(_ layer: CALayer) {
        let appear = fade(from: 0, to: 1, duration: Motion.crossfadeDuration)
        appear.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(appear, forKey: key + ".fallback")
    }

    /// Scale `scale` about `tip`, a point given from the layer's anchor (its `position`).
    static func transform(scale: CGFloat, about tip: CGPoint) -> CATransform3D {
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform.m41 = tip.x * (1 - scale)
        transform.m42 = tip.y * (1 - scale)
        return transform
    }

    /// The popover growing from `tip`. `card` is the whole popover, `content` the sheet's view
    /// inside it. `rest` runs when the card is at rest (or a close replaced the motion).
    static func open(card: CALayer, content: CALayer, tip: CGPoint, rest: @escaping () -> Void) {
        CATransaction.begin()
        CATransaction.setCompletionBlock(rest)
        let grow = spring(Motion.popoverOpen, keyPath: "transform", until: Motion.popoverOpenRest)
        grow.fromValue = transform(scale: Motion.popoverStartScale, about: tip)
        grow.toValue = CATransform3DIdentity
        card.add(grow, forKey: key + ".transform")
        card.add(fade(from: 0, to: 1, duration: Motion.popoverCardFade), forKey: key + ".opacity")

        // The content a moment after the card: it fades in and settles its last few points.
        let appear = fade(from: 0, to: 1, duration: Motion.popoverContentFade)
        appear.beginTime = content.convertTime(CACurrentMediaTime(), from: nil) + Motion.popoverContentDelay
        appear.fillMode = .backwards
        content.add(appear, forKey: key + ".opacity")
        let settle = spring(Motion.popoverOpen, keyPath: "transform", until: Motion.popoverOpenRest)
        let length = max(1, hypot(tip.x, tip.y))
        settle.fromValue = CATransform3DMakeTranslation(
            tip.x / length * Motion.popoverContentSettle, tip.y / length * Motion.popoverContentSettle, 0
        )
        settle.toValue = CATransform3DIdentity
        content.add(settle, forKey: key + ".transform")
        CATransaction.commit()
    }

    /// The popover shrinking back into `tip`, from wherever it is on screen. The system's own
    /// fade of the popover runs over it; these stay on the layers until the popover is gone.
    static func close(card: CALayer, surface: CALayer, content: CALayer, tip: CGPoint) {
        let shrink = spring(Motion.popoverClose, keyPath: "transform")
        shrink.fromValue = card.presentation()?.transform ?? CATransform3DIdentity
        shrink.toValue = transform(scale: Motion.popoverEndScale, about: tip)
        hold(shrink)
        card.add(shrink, forKey: key + ".transform")
        for layer in [surface, content] {
            let leave = fade(from: layer.presentation()?.opacity ?? 1, to: 0, duration: Motion.popoverLeaveFade)
            hold(leave)
            layer.add(leave, forKey: key + ".opacity")
        }
        // A close mid-open: the content finishes its settle from where it is, without a jump.
        let settle = spring(Motion.popoverClose, keyPath: "transform")
        settle.fromValue = content.presentation()?.transform ?? CATransform3DIdentity
        settle.toValue = CATransform3DIdentity
        content.add(settle, forKey: key + ".transform")
    }

    /// A spring run to `until` at most (else Core Animation's settle, within 0.1% of rest).
    private static func spring(_ spring: Spring, keyPath: String, until: TimeInterval = .infinity) -> CASpringAnimation {
        let animation = CASpringAnimation(perceptualDuration: spring.duration, bounce: spring.bounce)
        animation.keyPath = keyPath
        animation.duration = min(animation.settlingDuration, until)
        return animation
    }

    private static func fade(from: Float, to: Float, duration: TimeInterval) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        return animation
    }

    private static func hold(_ animation: CAAnimation) {
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
    }
}
#endif
