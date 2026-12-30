#if canImport(UIKit)
import DesignSystem
import SwiftUI
import UIKit

/// How the page sheet's popover arrives and leaves on a wide screen: it grows out of the button, about the arrow's tip, and leaves the same
/// way back, faster.
///
/// Every animation is an explicit Core Animation one: the layers' own values never change, so UIKit can lay the popover out at any time and
/// hit testing sees it where it rests.
///
/// What moves is the presentation's container view: the shadow is drawn by a view beside the card, and scaling the card alone leaves it
/// behind as a full-size grey box.
@MainActor
enum PagePopoverMotion {
    static let key = "pagePopover"

    /// `card`: the presentation's container view; `tip`: the arrow's tip measured from the card's anchor.
    struct Parts {
        let card: UIView
        let tip: CGPoint
    }

    /// Nil when the popover is not the shape the motion expects: no `PaperPopoverBackground` in it, no size yet, or a bottom sheet.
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

    /// Within `depth` levels under `view`.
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

    /// When `parts` finds nothing: the container, else `content`.
    static func fallbackView(of content: UIView, in container: UIView?) -> UIView {
        guard let container, content.isDescendant(of: container) else { return content }
        return container
    }

    static func fadeIn(_ layer: CALayer) {
        let appear = fade(from: 0, to: 1, duration: Motion.crossfadeDuration)
        appear.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.opacity = 1
        layer.add(appear, forKey: key + ".fallback")
    }

    /// `tip` is given from the layer's anchor (its `position`).
    static func transform(scale: CGFloat, about tip: CGPoint) -> CATransform3D {
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform.m41 = tip.x * (1 - scale)
        transform.m42 = tip.y * (1 - scale)
        return transform
    }

    /// `card` is the whole popover, `content` the sheet's view inside it. `rest` runs when the card is at rest (or a close replaced the
    /// motion).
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

        // The content a moment after the card.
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

    /// From wherever the popover is on screen. The system's own fade runs under it; these stay on the layers until the popover is gone.
    static func close(card: CALayer, content: CALayer, tip: CGPoint) {
        let shrink = spring(Motion.popoverClose, keyPath: "transform")
        shrink.fromValue = card.presentation()?.transform ?? CATransform3DIdentity
        shrink.toValue = transform(scale: Motion.popoverEndScale, about: tip)
        hold(shrink)
        card.add(shrink, forKey: key + ".transform")
        let leave = fade(from: card.presentation()?.opacity ?? 1, to: 0, duration: Motion.popoverLeaveFade)
        hold(leave)
        card.add(leave, forKey: key + ".opacity")
        // UIKit takes the held animations off a frame before it removes the popover, which would show it once at full size.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.opacity = 0
        content.opacity = 0
        CATransaction.commit()
        // A close mid-open: the content finishes its fade in from where it is.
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
