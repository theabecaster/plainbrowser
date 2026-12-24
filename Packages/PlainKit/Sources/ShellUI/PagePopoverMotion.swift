#if canImport(UIKit)
import DesignSystem
import SwiftUI
import UIKit

/// How the page sheet's popover arrives and leaves on a wide screen (owner, 2026-11-29: "needs to
/// show with a nice animation that matches our style").
///
/// It grows out of the button: the whole presentation (card, arrow and the system's shadow, which
/// is a view of its own beside the card) scales up about the arrow's tip on `Motion.popoverOpen`,
/// solid within a few frames, and its content fades in and settles a moment after the card. It
/// leaves the same way back, faster (`Motion.popoverClose`). The popover itself stays the
/// system's: its place, the tap outside, keyboard avoidance and accessibility are untouched.
///
/// Every animation is an explicit Core Animation one on a transform or an opacity: the layers'
/// own values never change (identity, 1), so UIKit can lay the popover out at any time, nothing
/// is laid out per frame, hit testing sees the popover where it rests (a tap during the growth
/// lands on what it shows), and the motion runs in the render server from the tap's own commit.
/// A close reads where the layers are on screen and leaves from there, so a tap mid-open closes
/// from where the popover is.
///
/// What moves is the presentation's container view (API), not one of UIKit's own popover views:
/// the shadow is drawn by a view beside the card, and scaling the card alone left it behind as a
/// full-size grey box for the first frames and after the close (frame strips, iPad Pro). The
/// container holds only this presentation (the popover, its shadow and an invisible dimming
/// view). The tip comes from Plain's own `PaperPopoverBackground`; without it (a bottom sheet,
/// or a popover drawn some other way) the popover fades in as the system's does (`fadeIn`) and
/// closes under the system's fade alone.
@MainActor
enum PagePopoverMotion {
    static let key = "pagePopover"

    /// What the motion moves: `card`, the presentation's container view (the whole popover with
    /// its shadow); `tip`, the arrow's tip measured from the card's anchor, the point it scales
    /// about.
    struct Parts {
        let card: UIView
        let tip: CGPoint
    }

    /// The popover around `content` in `container`, or nil when it is not the shape the motion
    /// expects: no container, `content` not in it, no `PaperPopoverBackground` in it, or no size
    /// yet. Nil as a bottom sheet.
    static func parts(of content: UIView, in container: UIView?) -> Parts? {
        guard let container, content.isDescendant(of: container) else { return nil }
        if container.bounds.isEmpty { container.layoutIfNeeded() }
        guard !container.bounds.isEmpty, let surface = paper(in: container, depth: 6) else { return nil }
        if surface.bounds.isEmpty { container.layoutIfNeeded() }
        guard !surface.bounds.isEmpty else { return nil }
        surface.layoutIfNeeded()
        let tip = container.convert(surface.arrowTip, from: surface)
        let anchor = CGPoint(
            x: container.bounds.minX + container.bounds.width * container.layer.anchorPoint.x,
            y: container.bounds.minY + container.bounds.height * container.layer.anchorPoint.y
        )
        return Parts(card: container, tip: CGPoint(x: tip.x - anchor.x, y: tip.y - anchor.y))
    }

    /// Plain's popover background within `depth` levels under `view`.
    private static func paper(in view: UIView, depth: Int) -> PaperPopoverBackground? {
        for subview in view.subviews {
            if let paper = subview as? PaperPopoverBackground { return paper }
        }
        guard depth > 0 else { return nil }
        for subview in view.subviews {
            if let paper = paper(in: subview, depth: depth - 1) { return paper }
        }
        return nil
    }

    /// What fades in when `parts` finds nothing: the container (the popover with its shadow, as
    /// the system's own fade shows it), else `content` itself.
    static func fallbackView(of content: UIView, in container: UIView?) -> UIView {
        guard let container, content.isDescendant(of: container) else { return content }
        return container
    }

    /// The system's appearance in place of the growth: a fade of `layer`, the Reduce Motion
    /// crossfade's length.
    static func fadeIn(_ layer: CALayer) {
        let appear = fade(from: 0, to: 1, duration: Motion.crossfadeDuration)
        appear.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.opacity = 1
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
        // At rest in the model, whatever a close left there (`close` sets both to 0).
        card.opacity = 1
        content.opacity = 1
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

    /// The popover shrinking back into `tip`, from wherever it is on screen, and fading. The
    /// system's own fade of the popover runs under it; these stay on the layers until the
    /// popover is gone.
    static func close(card: CALayer, content: CALayer, tip: CGPoint) {
        let shrink = spring(Motion.popoverClose, keyPath: "transform")
        shrink.fromValue = card.presentation()?.transform ?? CATransform3DIdentity
        shrink.toValue = transform(scale: Motion.popoverEndScale, about: tip)
        hold(shrink)
        card.add(shrink, forKey: key + ".transform")
        let leave = fade(from: card.presentation()?.opacity ?? 1, to: 0, duration: Motion.popoverLeaveFade)
        hold(leave)
        card.add(leave, forKey: key + ".opacity")
        // Gone in the model too: UIKit takes the held animations off a frame before it removes the
        // popover, which showed it once at full size under the system's last bit of fade (1/20
        // speed strips, iPad Pro). The container and the sheet's view leave with this
        // presentation; the next one starts from new ones.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.opacity = 0
        content.opacity = 0
        CATransaction.commit()
        // A close mid-open: the content finishes its fade in and settle from where it is, without
        // a jump.
        let appear = fade(from: content.presentation()?.opacity ?? 1, to: 1, duration: Motion.popoverLeaveFade)
        hold(appear)
        content.add(appear, forKey: key + ".opacity")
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
