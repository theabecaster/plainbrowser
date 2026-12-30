#if canImport(UIKit)
import SwiftUI
import UIKit

/// The arrival mark of a place a Plain Team card opened (docs/ui-motion.md, "A pulse on the thing the
/// screen jumped to"): the target comes into view, then pulses once with the selection tint. Under
/// Reduce Motion the tint alone. VoiceOver moves to the target. The tint takes no touches, and a
/// second mark starts from what is on screen.
@MainActor
public enum PlaceMark {
    #if DEBUG
    /// Debug builds' UI tests: each mark leaves a probe on its target's window (`probeIdentifier`, value
    /// the place's id, label the target's identifier).
    public static var leavesProbe = false
    public static let probeIdentifier = "helpPlace.mark"
    /// The probe's label: this, then the target's identifier. Never the bare identifier: a UI test's
    /// lookup by identifier also matches labels and would find the probe.
    public static let probeTargetPrefix = "target:"
    /// Debug builds' frame strips (`-PlainAnimationSpeed`): how many times slower the window's animations
    /// run.
    public static var debugSlowdown: Double = 1
    /// Debug builds (`-PlainHelpPlaceHold <s>`): how long a target in view waits before its pulse, so a
    /// test can see it unmarked.
    public static var debugHold: Double = 0
    #else
    /// Release: no probes, nothing slowed, nothing held.
    public static let leavesProbe = false
    public static let debugSlowdown: Double = 1
    public static let debugHold: Double = 0
    #endif

    /// The probe's look while a held target waits for its pulse (`debugHold`).
    public static let heldLook = "ready"

    public static func slowed(_ animation: Animation) -> Animation {
        debugSlowdown == 1 ? animation : animation.speed(1 / debugSlowdown)
    }

    public static var tint: UIColor { Palette.pressed }

    /// Brings `target` into view, then pulses it. `marked` runs as the pulse begins with `true`, or with
    /// `false` and no pulse when the target is not in a window or `wanted` says the mark is no longer
    /// asked for (a newer Open).
    /// - Parameter scales: false for a target too wide to grow: the tint alone.
    public static func show(
        _ target: UIView, place id: String, scales: Bool = true, wanted: @escaping () -> Bool = { true },
        marked: @escaping (Bool) -> Void = { _ in }
    ) {
        reveal(target, wanted: wanted) { shown in
            guard shown else { return marked(false) }
            pulse(target, place: id, scales: scales)
            marked(true)
        }
    }

    /// Brings `target` into view in its nearest scroll view (at once under Reduce Motion), then
    /// `done(true)`; `done(false)` when it is not in a window, `wanted` turned false, or it is still not
    /// in view after the scroll.
    public static func reveal(_ target: UIView, wanted: @escaping () -> Bool = { true }, done: @escaping (Bool) -> Void) {
        guard target.window != nil, wanted() else { return done(false) }
        guard let scroll = enclosingScroll(of: target), let offset = offset(revealing: target, in: scroll) else {
            return done(isVisible(target))
        }
        Motion.animate(Motion.content, changes: {
            scroll.contentOffset = offset
        }, completion: Motion.ensured(Motion.contentSpring) {
            done(target.window != nil && wanted() && isVisible(target))
        })
    }

    /// In a window, shown by itself and every view it sits in, and at least half of it, across and down,
    /// inside every clipping view around it.
    public static func isVisible(_ target: UIView) -> Bool {
        guard let window = target.window, !target.bounds.isEmpty else { return false }
        var visible = target.convert(target.bounds, to: window)
        let whole = visible
        var next: UIView? = target
        while let view = next {
            if view.isHidden || view.alpha < 0.01 { return false }
            if view !== target, view.clipsToBounds || view is UIScrollView || view === window {
                visible = visible.intersection(view.convert(view.bounds, to: window))
            }
            next = view.superview
        }
        return !visible.isNull && visible.width >= whole.width / 2 && visible.height >= whole.height / 2
    }

    /// Whether a target is wider than `fraction` of its scroll view (else its window): it would grow past
    /// its card's margins.
    public static func isTooWideToGrow(_ target: UIView, fraction: Double) -> Bool {
        let container = enclosingScroll(of: target)?.bounds.width ?? target.window?.bounds.width ?? 0
        return container <= 0 || target.bounds.width >= container * fraction
    }

    /// A pulse playing on a target: its wash and the transform it rests at. A second pulse keeps the
    /// first's rest, so it never takes the grown size for the rest.
    private struct Playing {
        let rest: CGAffineTransform
        let wash: UIView
        let token: Int
    }

    private static var playing: [ObjectIdentifier: Playing] = [:]
    private static var pulses = 0

    /// The pulse alone, on a target already in view.
    public static func pulse(_ target: UIView, place id: String, scales: Bool = true) {
        guard debugHold > 0 else { return pulseNow(target, place: id, scales: scales) }
        leaveProbe(beside: target, place: id, target: target.accessibilityIdentifier, look: heldLook)
        DispatchQueue.main.asyncAfter(deadline: .now() + debugHold) { [weak target] in
            guard let target, target.window != nil else { return }
            pulseNow(target, place: id, scales: scales)
        }
    }

    private static func pulseNow(_ target: UIView, place id: String, scales: Bool) {
        let key = ObjectIdentifier(target)
        let earlier = playing[key]
        earlier?.wash.removeFromSuperview()
        let rest = earlier?.rest ?? target.transform
        pulses += 1
        let token = pulses
        let isCurrent = { playing[key]?.token == token }
        let wash = UIView(frame: target.bounds)
        wash.isUserInteractionEnabled = false
        wash.backgroundColor = tint
        wash.layer.cornerRadius = cornerRadius(of: target)
        wash.layer.cornerCurve = .continuous
        wash.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wash.alpha = 0
        wash.accessibilityElementsHidden = true
        target.addSubview(wash)
        playing[key] = Playing(rest: rest, wash: wash, token: token)
        let grows = scales && !Motion.prefersCrossfade
        let look = grows ? "tint+scale" : "tint"
        // The probe says the mark came to rest once its wash is gone and its growth is back.
        var running = grows ? 2 : 1
        let settled = {
            running -= 1
            guard running == 0, isCurrent() || playing[key] == nil else { return }
            noteRest(beside: target, look: look, rested: target.transform == rest && wash.superview == nil)
        }
        // Opacity rides its own curves under Reduce Motion too (it moves nothing).
        UIView.animate(Motion.quick, changes: { wash.alpha = 1 }, completion: Motion.ensured(Motion.quickSpring) {
            UIView.animate(Motion.content, changes: { wash.alpha = 0 }, completion: Motion.ensured(Motion.contentSpring) {
                wash.removeFromSuperview()
                if isCurrent() { playing[key] = nil }
                settled()
            })
        })
        if grows {
            UIView.animate(Motion.quick, changes: {
                target.transform = rest.scaledBy(x: Motion.pulseScale, y: Motion.pulseScale)
            }, completion: Motion.ensured(Motion.quickSpring) {
                // A later pulse owns the target now.
                guard isCurrent() || playing[key] == nil else { return }
                UIView.animate(Motion.zoomReturn, changes: { target.transform = rest }, completion: Motion.ensured(Motion.zoomReturnSpring) { settled() })
            })
        } else if earlier != nil {
            // An earlier pulse's growth stops where it is: back to rest.
            UIView.animate(Motion.zoomReturn) { target.transform = rest }
        }
        UIAccessibility.post(notification: .layoutChanged, argument: target)
        leaveProbe(beside: target, place: id, target: target.accessibilityIdentifier, look: look)
    }

    /// A place opened with nothing in it to mark (a screen, a list): the debug probe only.
    public static func noteShown(in view: UIView, place id: String) {
        leaveProbe(beside: view, place: id, target: "screen", look: "screen", rested: true)
    }

    // MARK: Menus

    /// How `markMenuItem` went.
    public enum MenuMark: Sendable {
        /// The item carries the accent.
        case marked
        /// The menu shows, without the item or with no glyph to carry the mark: the caller pulses the control
        /// instead.
        case shownWithoutItem
        /// No menu shows (it never opened, or it was closed).
        case notShown
    }

    /// Marks `identifier` in the menu `control` shows now: its glyph in the accent while the menu is
    /// open. UIKit draws menus, so the accent is the only mark an item can carry.
    @discardableResult
    public static func markMenuItem(_ identifier: String, of control: UIControl, place id: String) -> MenuMark {
        guard let interaction = control.contextMenuInteraction else { return .notShown }
        var found: String?
        var shown = false
        // UIKit calls this only while a menu is visible.
        interaction.updateVisibleMenu { menu in
            shown = true
            let (marked, title) = marking(identifier, in: menu)
            found = title
            return marked
        }
        guard shown else { return .notShown }
        guard let title = found else { return .shownWithoutItem }
        UIAccessibility.post(notification: .announcement, argument: title)
        leaveProbe(beside: control, place: id, target: identifier, look: "accent", rested: true)
        return .marked
    }

    /// Opens `control`'s menu, as a tap does, also one that opens on a long press.
    /// - Returns: whether it had a menu to open.
    @discardableResult
    public static func openMenu(of control: UIControl) -> Bool {
        guard control.menuForPlaceMark != nil else { return false }
        let wasPrimary = control.showsMenuAsPrimaryAction
        control.showsMenuAsPrimaryAction = true
        control.performPrimaryAction()
        control.showsMenuAsPrimaryAction = wasPrimary
        return true
    }

    /// `menu` with the item `identifier` accented, and the item's title: nil when the item is not there
    /// or has no glyph.
    static func marking(_ identifier: String, in menu: UIMenu) -> (UIMenu, String?) {
        var found: String?
        let children = menu.children.map { element -> UIMenuElement in
            if let submenu = element as? UIMenu {
                if submenu.accessibilityIdentifier == identifier, submenu.image != nil {
                    found = submenu.title
                    return accented(submenu)
                }
                let (marked, title) = marking(identifier, in: submenu)
                found = found ?? title
                return marked
            }
            // A copy in the menu on screen, so the accent goes when the menu closes.
            if let action = element as? UIAction, action.accessibilityIdentifier == identifier, let image = action.image,
               let copy = action.copy() as? UIAction {
                found = action.title
                copy.image = accented(image)
                copy.accessibilityIdentifier = action.accessibilityIdentifier
                return copy
            }
            return element
        }
        return (found != nil ? menu.replacingChildren(children) : menu, found)
    }

    private static func accented(_ image: UIImage) -> UIImage {
        image.withTintColor(Palette.accent, renderingMode: .alwaysOriginal)
    }

    private static func accented(_ menu: UIMenu) -> UIMenu {
        let copy = UIMenu(
            title: menu.title, subtitle: menu.subtitle, image: menu.image.map(accented), identifier: menu.identifier,
            options: menu.options, preferredElementSize: menu.preferredElementSize, children: menu.children
        )
        copy.accessibilityIdentifier = menu.accessibilityIdentifier
        return copy
    }

    // MARK: Pieces

    private static func enclosingScroll(of view: UIView) -> UIScrollView? {
        var next = view.superview
        while let candidate = next {
            if let scroll = candidate as? UIScrollView, scroll.isScrollEnabled, !(scroll is UITextView) { return scroll }
            next = candidate.superview
        }
        return nil
    }

    /// The offset that shows all of `target`, or nil when it is in view already.
    private static func offset(revealing target: UIView, in scroll: UIScrollView) -> CGPoint? {
        let frame = target.convert(target.bounds, to: scroll)
        let inset = scroll.adjustedContentInset
        let visible = scroll.bounds.inset(by: inset)
        guard !visible.contains(frame.insetBy(dx: 1, dy: 1)) else { return nil }
        var offset = scroll.contentOffset
        let minY = -inset.top
        let maxY = max(minY, scroll.contentSize.height + inset.bottom - scroll.bounds.height)
        if frame.minY < visible.minY || frame.maxY > visible.maxY {
            offset.y = min(max(frame.midY - inset.top - visible.height / 2, minY), maxY)
        }
        let minX = -inset.left
        let maxX = max(minX, scroll.contentSize.width + inset.right - scroll.bounds.width)
        if frame.minX < visible.minX || frame.maxX > visible.maxX {
            offset.x = min(max(frame.midX - inset.left - visible.width / 2, minX), maxX)
        }
        return offset == scroll.contentOffset ? nil : offset
    }

    private static func cornerRadius(of view: UIView) -> CGFloat {
        if let button = view as? UIButton, let radius = button.configuration?.background.cornerRadius, radius > 0 {
            return min(radius, view.bounds.height / 2)
        }
        if view.layer.cornerRadius > 0 { return view.layer.cornerRadius }
        return Radius.large
    }

    /// The probe's value: the place's id, then after `#` how the mark looked ("tint+scale", "tint",
    /// "accent", "screen") and, once it played out, "rested:" before it ("unrested:" if it stayed grown
    /// or washed).
    private static func leaveProbe(beside view: UIView, place id: String, target: String?, look: String, rested: Bool = false) {
        #if DEBUG
        // On the window itself: a menu or a modal surface hides its siblings from accessibility.
        guard leavesProbe, let parent = view.window ?? view.superview else { return }
        let probe = parent.subviews.first { $0.accessibilityIdentifier == probeIdentifier } ?? {
            let made = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            made.isUserInteractionEnabled = false
            made.isAccessibilityElement = true
            made.accessibilityIdentifier = probeIdentifier
            made.alpha = 0.02
            parent.addSubview(made)
            return made
        }()
        probe.accessibilityValue = id + "#" + (rested ? "rested:" : "") + look
        probe.accessibilityLabel = probeTargetPrefix + (target ?? "")
        #endif
    }

    private static func noteRest(beside view: UIView, look: String, rested: Bool) {
        #if DEBUG
        guard leavesProbe, let parent = view.window ?? view.superview,
              let probe = parent.subviews.first(where: { $0.accessibilityIdentifier == probeIdentifier }) else { return }
        let id = (probe.accessibilityValue ?? "").split(separator: "#").first.map(String.init) ?? ""
        probe.accessibilityValue = id + "#" + (rested ? "rested:" : "unrested:") + look
        #endif
    }
}

private extension UIControl {
    var menuForPlaceMark: UIMenu? { (self as? UIButton)?.menu }
}
#endif
