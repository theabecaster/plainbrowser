#if canImport(UIKit)
import SwiftUI
import UIKit

/// The arrival mark of a place a Plain Team card opened (docs/research/team-friend-design.md §6.3;
/// docs/ui-motion.md §3, "A pulse on the thing the screen jumped to"): the target comes into
/// view, then pulses once, out to `Motion.pulseScale` on `quick` and back on `zoomReturn`, with
/// the selection tint (`Palette.pressed`) coming in on `quick` and fading on `content`. Never a
/// loop. Under Reduce Motion nothing scales: the tint alone, fading. VoiceOver moves to the
/// target and reads it. Transform and opacity only, laid out before the first frame, so nothing
/// else moves; a touch meanwhile goes through (the tint takes no touches), and a second mark
/// starts from what is on screen.
@MainActor
public enum PlaceMark {
    #if DEBUG
    /// Debug builds' UI tests: each mark leaves a probe on its target's window (`probeIdentifier`,
    /// value the place's id, label the target's identifier), so a test can read what was marked.
    public static var leavesProbe = false
    public static let probeIdentifier = "helpPlace.mark"
    /// The probe's label: this, then the target's identifier. Never the bare identifier, which a
    /// UI test's lookup by identifier also matches against labels (it found the probe, a 1 pt
    /// view in the window's corner, in place of the target).
    public static let probeTargetPrefix = "target:"
    /// Debug builds' frame strips (`-PlainAnimationSpeed`): how many times slower the window's
    /// animations run, so SwiftUI's marks and the waits between steps slow with them.
    public static var debugSlowdown: Double = 1
    /// Debug builds' drawn-mark tests (`-PlainHelpPlaceHold <s>`): how long a target in view
    /// waits, its probe saying "ready", before its pulse plays, so a test can see it unmarked.
    public static var debugHold: Double = 0
    #else
    /// Release: no probes, nothing slowed, nothing held.
    public static let leavesProbe = false
    public static let debugSlowdown: Double = 1
    public static let debugHold: Double = 0
    #endif

    /// The probe's look while a held target waits for its pulse (`debugHold`).
    public static let heldLook = "ready"

    /// `animation` slowed for a frame strip; itself otherwise.
    public static func slowed(_ animation: Animation) -> Animation {
        debugSlowdown == 1 ? animation : animation.speed(1 / debugSlowdown)
    }

    /// The selection tint: the pressed wash, the one Plain's rows show under a finger.
    public static var tint: UIColor { Palette.pressed }

    /// Brings `target` into view in its nearest scroll view (a `content` spring; at once under
    /// Reduce Motion), then pulses it. `marked` runs as the pulse begins with `true` (the mark is
    /// on screen), or with `false` and no pulse when the target is not in a window, before or
    /// after the scroll, or `wanted` says the mark is no longer asked for (a newer Open).
    /// - Parameter scales: false for a target too wide to grow (a full-width row's card would
    ///   overflow its margins): the tint alone, as under Reduce Motion.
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

    /// Brings `target` into view in its nearest scroll view (a `content` spring; at once under
    /// Reduce Motion), then `done(true)`; `done(false)` when it is not in a window, `wanted`
    /// turned false, or after the scroll it is still not in view (`isVisible`). A target out of
    /// view is fine before the scroll: bringing it in is the point. In view already: at once.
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

    /// In view: in a window, shown by itself and every view it sits in, and at least half of it,
    /// across and down, inside the window and every clipping view around it (a scroll view's
    /// viewport, a clipped card).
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

    /// The width a target's mark compares with: its scroll view's (a sheet's list, a popover's
    /// grid), else its window's. A target wider than `fraction` of it would grow past its card's
    /// margins: it keeps the tint alone.
    public static func isTooWideToGrow(_ target: UIView, fraction: Double) -> Bool {
        let container = enclosingScroll(of: target)?.bounds.width ?? target.window?.bounds.width ?? 0
        return container <= 0 || target.bounds.width >= container * fraction
    }

    /// A pulse playing on a target: its wash and the transform it rests at. A second pulse on the
    /// same target takes the first's place (its wash goes, its rest is kept), so a pulse that
    /// arrives mid-growth never takes the grown size for the rest and leaves the target large.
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
                // A later pulse owns the target now: it returns it to the same rest itself.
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
        /// The menu shows, without the item or with no glyph to carry the mark: the caller
        /// pulses the control instead.
        case shownWithoutItem
        /// No menu shows (it never opened, or it was closed).
        case notShown
    }

    /// Marks `identifier` in the menu `control` shows now: its glyph in the accent while the menu
    /// is open. UIKit draws menus, so an item can't move or fade; the accent is the mark it can
    /// carry. A submenu with that identifier is marked the same way. VoiceOver reads the item.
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
        // The accent is the mark the eye gets; VoiceOver gets the item's name.
        UIAccessibility.post(notification: .announcement, argument: title)
        leaveProbe(beside: control, place: id, target: identifier, look: "accent", rested: true)
        return .marked
    }

    /// Opens `control`'s menu, as a tap does (`performPrimaryAction`). A control whose menu opens
    /// on a long press (`showsMenuAsPrimaryAction` false, its tap doing something else) opens the
    /// menu the same way for this one call.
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

    /// `menu` with the item `identifier` accented, and the item's title; the title is nil when
    /// the item is not there or has no glyph to carry the accent (then `menu` is as it was).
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
            // A copy in the menu on screen: the control's own menu keeps its item as it was, so
            // the accent goes when the menu closes.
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

    /// The offset that shows all of `target` (centered when it was out of view), or nil when it
    /// is in view already.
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

    /// The probe's value: the place's id, then after `#` how the mark looked ("tint+scale",
    /// "tint", "accent", "screen") and, once it played out, "rested:" before it ("unrested:" if
    /// it stayed grown or washed). UI tests read values, not hints.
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
    /// A control's menu, where it has one (a button's).
    var menuForPlaceMark: UIMenu? { (self as? UIButton)?.menu }
}
#endif
