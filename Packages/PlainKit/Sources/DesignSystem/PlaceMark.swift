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
    /// Debug builds' frame strips (`-PlainAnimationSpeed`): how many times slower the window's
    /// animations run, so SwiftUI's marks and the waits between steps slow with them.
    public static var debugSlowdown: Double = 1
    #else
    /// Release: no probes, nothing slowed.
    public static let leavesProbe = false
    public static let debugSlowdown: Double = 1
    #endif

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
    /// Reduce Motion), then `done(true)`; `done(false)` when it is not in a window before or
    /// after the scroll, or `wanted` turned false meanwhile. A target in view: `done` at once.
    public static func reveal(_ target: UIView, wanted: @escaping () -> Bool = { true }, done: @escaping (Bool) -> Void) {
        guard target.window != nil, wanted() else { return done(false) }
        guard let scroll = enclosingScroll(of: target), let offset = offset(revealing: target, in: scroll) else { return done(true) }
        Motion.animate(Motion.content, changes: {
            scroll.contentOffset = offset
        }, completion: {
            done(target.window != nil && wanted())
        })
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
        // Opacity rides its own curves under Reduce Motion too (it moves nothing).
        UIView.animate(Motion.quick, changes: { wash.alpha = 1 }, completion: {
            UIView.animate(Motion.content, changes: { wash.alpha = 0 }, completion: {
                wash.removeFromSuperview()
                if isCurrent() { playing[key] = nil }
            })
        })
        if scales, !Motion.prefersCrossfade {
            UIView.animate(Motion.quick, changes: {
                target.transform = rest.scaledBy(x: Motion.pulseScale, y: Motion.pulseScale)
            }, completion: {
                // A later pulse owns the target now: it returns it to the same rest itself.
                guard isCurrent() || playing[key] == nil else { return }
                UIView.animate(Motion.zoomReturn) { target.transform = rest }
            })
        } else if earlier != nil {
            // An earlier pulse's growth stops where it is: back to rest.
            UIView.animate(Motion.zoomReturn) { target.transform = rest }
        }
        UIAccessibility.post(notification: .layoutChanged, argument: target)
        leaveProbe(beside: target, place: id, target: target.accessibilityIdentifier)
    }

    /// A place opened with nothing in it to mark (a screen, a list): the debug probe only.
    public static func noteShown(in view: UIView, place id: String) {
        leaveProbe(beside: view, place: id, target: "screen")
    }

    // MARK: Menus

    /// Marks `identifier` in the menu `control` shows now: its glyph in the accent while the menu
    /// is open. UIKit draws menus, so an item can't move or fade; the accent is the mark it can
    /// carry. A submenu with that identifier is marked the same way. VoiceOver reads the item.
    /// Returns whether the item was in the menu with a glyph to carry the mark; false (an item
    /// with no glyph, nothing would change) leaves the caller to pulse the control instead.
    @discardableResult
    public static func markMenuItem(_ identifier: String, of control: UIControl, place id: String) -> Bool {
        guard let interaction = control.contextMenuInteraction else { return false }
        var found: String?
        interaction.updateVisibleMenu { menu in
            let (marked, title) = marking(identifier, in: menu)
            found = title
            return marked
        }
        guard let title = found else { return false }
        // The accent is the mark the eye gets; VoiceOver gets the item's name.
        UIAccessibility.post(notification: .announcement, argument: title)
        leaveProbe(beside: control, place: id, target: identifier)
        return true
    }

    /// Opens `control`'s menu, as a tap does (`performPrimaryAction`). A control whose menu opens
    /// on a long press (`showsMenuAsPrimaryAction` false, its tap doing something else) opens the
    /// menu the same way for this one call.
    public static func openMenu(of control: UIControl) {
        guard control.menuForPlaceMark != nil else { return }
        let wasPrimary = control.showsMenuAsPrimaryAction
        control.showsMenuAsPrimaryAction = true
        control.performPrimaryAction()
        control.showsMenuAsPrimaryAction = wasPrimary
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

    private static func leaveProbe(beside view: UIView, place id: String, target: String?) {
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
        probe.accessibilityValue = id
        probe.accessibilityLabel = target ?? ""
        #endif
    }
}

private extension UIControl {
    /// A control's menu, where it has one (a button's).
    var menuForPlaceMark: UIMenu? { (self as? UIButton)?.menu }
}
#endif
