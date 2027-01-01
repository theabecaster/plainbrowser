#if canImport(UIKit)
import SwiftUI
import UIKit

/// Plain's one spring vocabulary (docs/ui-motion.md). UIKit and SwiftUI use the same
/// `SwiftUI.Animation` values, so a spring started from a gesture inherits its velocity.
///
/// Rules: no bounce unless a flick drives the motion; nothing blocks input; under Reduce Motion
/// movement becomes a 0.2 s crossfade.
public enum Motion {
    /// URL bar grows into the search sheet. Not `.snappy`, which carries 0.15 bounce of its own.
    public static let urlFocusSpring = Spring(duration: 0.3, bounce: 0)
    public static let urlFocus = Animation.spring(urlFocusSpring)
    /// The pill growing into the search sheet and shrinking back, run frame by frame so a finger
    /// can take the sheet mid-flight.
    public static let searchSheet = Spring(duration: 0.28, bounce: 0)
    /// The opening sheet starts at `keyboardWillShow`, or this long after the first frame that
    /// follows the tap's own turn, whichever is first. Counted from that frame, not the tap: while
    /// the main thread is held up no keyboard starts, and the sheet waits with it. Short, because
    /// the keyboard's word alone comes too late to answer a tap.
    public static let searchSheetLongestWait: TimeInterval = 0.012
    /// The search field's border running from the finger to both ends (`FocusRim`). Longer than the
    /// field's own move, which is too fast to see where the border comes from.
    public static let fieldBorder: TimeInterval = 0.58
    /// `fieldBorder`'s curve: a soft start, while the glass still springs back from the finger.
    public static let fieldBorderCurve: (CGFloat, CGFloat, CGFloat, CGFloat) = (0.4, 0.1, 0.6, 0.95)
    /// Small state changes: a row highlight, an armed indicator.
    public static let quick = Animation.snappy(duration: 0.15)
    /// An option of the search field turning on or off (`FieldOptions`). No bounce, so the circle
    /// never passes the field's edge.
    public static let optionTurn = Spring(duration: 0.35, bounce: 0)
    /// When the circle's edge passes the glyph's (0.09 s): the haptic plays then. At full size it
    /// feels late.
    public static let optionTurnFelt = time(of: optionTurn, toReach: 0.5)
    /// `quick`'s curve as a Core Animation spring (`snappy` has a bounce of 0.15), for a move a
    /// later one may cut (the load bar).
    public static let quickSpring = Spring(duration: 0.15, bounce: 0.15)
    /// The private cover and the locked screen leaving: a fade, no movement.
    public static let privateUncoverDuration: TimeInterval = 0.25
    public static let privateUncover = Animation.easeOut(duration: privateUncoverDuration)
    /// Address-bar suggestions changing while typing: rows crossfade in place, nothing slides.
    /// Linear, so the two opacities always add up to one; a spring's long tail leaves old text
    /// faintly visible.
    public static let suggestionFade: TimeInterval = 0.12
    /// A photo that was waited for, clearing from its preview's blur to sharp: long enough to see it
    /// come into focus, short enough to never be waited for.
    public static let unblur: TimeInterval = 0.5
    /// The light through the words under a photo on its way: one pass, then as long again with none in
    /// sight as half of it, so no pass begins where the last one ended. Slow enough for a long wait.
    public static let comingLightPeriod: TimeInterval = 3.6
    public static let comingLightPass = 2.0 / 3
    /// How far it goes, the same for every line so that several pass as one, and how wide it is.
    public static let comingLightTravel: CGFloat = 300
    public static let comingLightWidth: CGFloat = 90
    /// The start screen standing whole as a finger takes the search sheet, and going under once it
    /// is back.
    public static let startStandsFade: TimeInterval = 0.12
    /// A screen's rows leaving before the next step's arrive over `suggestionFade`, so two steps'
    /// words never show at once.
    public static let stepFadeOut: TimeInterval = 0.08
    /// Toolbar snaps when a drag ends, from the release velocity. A `Spring`, so `SpringDriver`
    /// runs it and a new drag can grab it.
    public static let toolbarSnap = Spring.smooth(duration: 0.25)
    /// The pill sinking away while reading: calmer than the snap. Coming back uses `toolbarSnap`.
    public static let toolbarHide = Spring.smooth(duration: 0.35)
    /// The tab strip coming the rest of the way out when the bar is already out. Longer than the
    /// bar's snap: it starts in the same turn as the tab switch's work, where 0.25 s reads as a
    /// jump. For `SpringDriver`, so a drag takes the strip over from where it is drawn.
    public static let stripRelease = Spring(duration: 0.35, bounce: 0)
    /// Tab switch by bar swipe, with the gesture's velocity. Damping 0.92 keeps the overshoot under
    /// half a point; more bounce overshoots 2–3 pt on a wide page and creeps back.
    public static let tabSwitch = Animation.spring(duration: 0.28, bounce: 0.08)
    /// The same spring for `SpringDriver`, so a finger can grab the page mid-flight.
    public static let tabSwitchSpring = Spring(duration: 0.28, bounce: 0.08)
    /// Back on a link-opened tab's first page: the tab slides off toward the trailing edge,
    /// uncovering its opener. A button drives it, so no bounce.
    public static let backToOpenerSpring = Spring(duration: 0.3, bounce: 0)
    public static let backToOpener = Animation.spring(backToOpenerSpring)
    /// How far behind the leaving page the opener starts, as a share of the pane's width: a
    /// navigation pop's parallax.
    public static let backToOpenerParallax: CGFloat = 0.3
    /// Page zooms into its card in the tab gallery, and a card into its page. A slower spring reads
    /// as lag. Damping 0.9 lands it with under a point of give on a full-screen travel, and carries
    /// a
    /// swipe's velocity.
    public static let galleryZoom = Animation.spring(duration: 0.3, bounce: 0.1)
    /// `galleryZoom` for a button or a tap, as a Core Animation spring that starts in the render
    /// server at the tap's commit: through UIKit's SwiftUI bridge the page holds still for two more
    /// frames. A swipe's release keeps `galleryZoom`, which takes the finger's velocity on.
    public static let galleryZoomSpring = Spring(duration: 0.3, bounce: 0.1)
    /// The card's edge (selection ring, dark hairline) on the page landing on its card: it starts
    /// as `galleryZoom` passes 90% of the way, so nothing pops when the card takes over.
    public static let galleryEdgeDelay: TimeInterval = 0.16
    public static let galleryEdgeIn: TimeInterval = 0.12
    /// The bars a tapped gallery zoom hands over: the leaving one is gone before the arriving one
    /// fades in, so two sets of controls never share the bottom of the screen. A swipe keeps its
    /// own mapping.
    public static let galleryChromeLeaveSpring = Spring(duration: 0.1, bounce: 0)
    public static let galleryChromeLeave = Animation.spring(galleryChromeLeaveSpring)
    public static let galleryChromeArriveSpring = Spring(duration: 0.2, bounce: 0)
    public static let galleryChromeArriveDelay: TimeInterval = 0.12
    public static let galleryChromeArrive = Animation.spring(galleryChromeArriveSpring).delay(galleryChromeArriveDelay)
    /// The switcher's blurred backdrop as a tap zooms a card to its page: whole until the card
    /// covers two thirds of the way, then gone as the page lands, as under a finger
    /// (`TabGalleryTransition.apply`).
    public static let galleryBackdropLeaveSpring = Spring(duration: 0.15, bounce: 0)
    public static let galleryBackdropLeaveDelay: TimeInterval = 0.11
    public static let galleryBackdropLeave = Animation.spring(galleryBackdropLeaveSpring).delay(galleryBackdropLeaveDelay)
    /// A pick in a sheet over the switcher (Search Tabs): the card's zoom starts this long after
    /// the tap, when the sheet is mostly gone. Waiting for UIKit's settle would hold it about 0.2 s
    /// with nothing moving.
    public static let sheetToZoomHandoff: TimeInterval = 0.28
    /// The edge leaving as a card grows into its page: at once.
    public static let galleryEdgeOut: TimeInterval = 0.08
    /// The most a page held by the swipe up goes above its resting top, in points, so its heading
    /// never slides under the clock and the island.
    public static let galleryHeldTopOvershoot: CGFloat = 12
    /// The gallery bar's trailing glass taking the width of what it holds.
    public static let barGlide = Animation.spring(duration: 0.3, bounce: 0)
    /// Cards reflowing after a close.
    public static let reflow = Animation.snappy(duration: 0.3)
    /// `reflow`'s curve as a Core Animation spring, for a layout pass a later change may cut.
    public static let reflowSpring = Spring(duration: 0.3, bounce: 0.15)
    /// Sign-in opening its next part in place: quick enough that the field and the keyboard arrive
    /// together.
    public static let reveal = Animation.spring(duration: 0.36, bounce: 0)
    /// `reveal` as a Core Animation spring, for a part that opens while the keyboard comes up: the
    /// two moves add up on the render server.
    public static let revealSpring = Spring(duration: 0.36, bounce: 0)
    /// The start screen stepping back for typed suggestions (`EmptyTabView.setReceded`): it shrinks
    /// to this share of its size and drifts up this far, in points.
    public static let startRecedeScale: CGFloat = 0.94
    public static let startRecedeDrift: CGFloat = Spacing.l
    /// Tab gallery cards closing a gap or making room, frame by frame so a scroll or another close
    /// can join in mid-flight.
    public static let cardReflow = Spring(duration: 0.3, bounce: 0.1)
    /// A card swiped up but not far or fast enough springs back. Slight bounce: momentum drives it.
    public static let cardReturn = Animation.spring(cardReturnSpring)
    /// The sidebar springing to Hidden, Rail or Expanded: bounce only when a flick released it.
    public static func sidebarSettle(flicked: Bool) -> Animation {
        .spring(sidebarSettleSpring(flicked: flicked))
    }
    public static func sidebarSettleSpring(flicked: Bool) -> Spring {
        Spring(duration: 0.35, bounce: flicked ? 0.12 : 0)
    }
    /// The sidebar's edge under the finger: tracks 1:1 and hands its velocity to the settle.
    public static let sidebarTrack = Animation.interactiveSpring
    /// The side pane's divider settling, frame by frame with the release velocity, so a finger can
    /// catch it. Bounce only when a flick drove it.
    public static func sidePaneSettle(flicked: Bool) -> Spring {
        Spring(duration: 0.32, bounce: flicked ? 0.1 : 0)
    }
    /// The divider's handle and the side that would go answering a line crossed while the finger is
    /// down.
    public static let sidePaneArm = Animation.spring(duration: 0.2, bounce: 0)
    /// The page sheet's popover growing out of its button on a wide screen (`PagePopoverMotion`).
    public static let popoverOpen = Spring(duration: 0.28, bounce: 0)
    /// Where the growth ends: by 0.36 s the card is within 0.05% of its size. Core Animation's own
    /// settle runs to about 0.5 s with nothing moving on screen.
    public static let popoverOpenRest: TimeInterval = 0.36
    /// The popover going back into its button: faster than it came.
    public static let popoverClose = Spring(duration: 0.18, bounce: 0)
    /// Where the popover's growth starts and its shrinking ends, as a share of its size: enough to
    /// read as coming out of the button.
    public static let popoverStartScale: CGFloat = 0.8
    public static let popoverEndScale: CGFloat = 0.8
    /// The card is solid within the first frames of its growth, so what grows is paper, not a
    /// ghost. The content comes with it: delayed, it shows frames of blank paper.
    public static let popoverCardFade: TimeInterval = 0.1
    public static let popoverContentDelay: TimeInterval = 0
    public static let popoverContentFade: TimeInterval = 0.12
    public static let popoverContentSettle: CGFloat = 6
    /// The popover's paper and content fading as it shrinks back.
    public static let popoverLeaveFade: TimeInterval = 0.12
    /// The whole-window crossfade when Settings > Appearance changes the colors.
    public static let appearanceCrossfadeDuration: TimeInterval = 0.3
    /// The status items fading with the top bar's collapse (the Duo's inner screen): gone before
    /// the band's bottom rises past them.
    public static let statusItemsFade: TimeInterval = 0.2
    /// An item Hide Distracting Items takes away: it fades, shrinks and blurs. An item in the
    /// page's flow closes its room from a third of the way in, over 80% of this time. Under Reduce
    /// Motion it only fades, over `crossfadeDuration`, and the room goes at once.
    public static let hideItemDissolve: TimeInterval = 0.3
    /// The scale an item dissolves toward (Hide Distracting Items).
    public static let hideItemDissolveScale: CGFloat = 0.96
    /// The blur (CSS px) an item dissolves into.
    public static let hideItemDissolveBlur: CGFloat = 6
    /// The Reduce Motion replacement for any movement.
    public static let crossfadeDuration: TimeInterval = 0.2
    /// The listening microphone's one swell when nothing was heard (or its dimming, under Reduce
    /// Motion).
    public static let micNudgeDuration: TimeInterval = 0.7

    /// Whether movement should become a crossfade. Read live: the user can change it any time.
    public static var prefersCrossfade: Bool { UIAccessibility.isReduceMotionEnabled || debugReducesMotion }

    #if DEBUG
    /// Tests: `-PlainReduceMotion` stands in for the system setting, which a test can't turn on.
    static var debugReducesMotion = ProcessInfo.processInfo.arguments.contains("-PlainReduceMotion")
    #else
    private static let debugReducesMotion = false
    #endif

    /// Runs `changes` with `animation`. Under Reduce Motion they apply at once inside a 0.2 s
    /// crossfade of `view` (the container whose contents move), or without a `view` with no motion
    /// at all.
    public static func animate(
        _ animation: Animation,
        crossfading view: UIView? = nil,
        changes: @escaping () -> Void,
        completion: (() -> Void)? = nil
    ) {
        if let scene = view?.window?.windowScene, scene.activationState != .foregroundActive {
            // The scene is not active: the change is made at once, and `completion` runs before
            // this returns. A SwiftUI animation started there stays open in UIKit's animation state
            // for good (docs/decisions.md, "UI test idle stalls").
            UIView.performWithoutAnimation(changes)
            completion?()
        } else if prefersCrossfade, let view {
            crossfade(view, changes: changes, completion: completion)
        } else if prefersCrossfade {
            UIView.performWithoutAnimation(changes)
            completion?()
        } else {
            #if DEBUG
            // UIKit steps a SwiftUI animation on its own clock, which the window layer's speed
            // (`-PlainAnimationSpeed`) does not slow.
            let animation = SpringDriver.debugTimeScale == 1 ? animation : animation.speed(SpringDriver.debugTimeScale)
            #endif
            // cosmetic completion: the bridge itself forwards its caller's completion; each caller is checked.
            UIView.animate(animation, changes: changes, completion: completion)
        }
    }

    /// Runs `changes` on `spring` as a Core Animation spring: the render server draws every frame
    /// at the screen's rate, where UIKit steps a SwiftUI `Animation` on the main thread. For a
    /// tap's move. It
    /// starts from what is on screen and lets touches through. Reduce Motion: as `animate`.
    public static func animate(
        spring: Spring,
        crossfading view: UIView? = nil,
        changes: @escaping () -> Void,
        completion: (() -> Void)? = nil
    ) {
        if prefersCrossfade, let view {
            crossfade(view, changes: changes, completion: completion)
        } else if prefersCrossfade {
            UIView.performWithoutAnimation(changes)
            completion?()
        } else {
            UIView.animate(
                springDuration: spring.duration, bounce: spring.bounce, initialSpringVelocity: 0, delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction], animations: changes, completion: { _ in completion?() }
            )
        }
    }

    /// Makes `changes` at once and draws them on `layers` as layer animations of their own: their
    /// fill, outline and opacity, where those changed. For a cell a collection view reconfigures
    /// inside the update's own animation: a UIKit spring started there takes on the update's slower
    /// one, and a SwiftUI `Animation` can stay open for good (docs/decisions.md, "UI test idle
    /// stalls").
    public static func fade(_ layers: [CALayer], on spring: Spring, animated: Bool = true, changes: () -> Void) {
        let before = layers.map { layer in
            fadedKeys.map { key in (layer.presentation() ?? layer).value(forKey: key) as AnyObject? }
        }
        UIView.performWithoutAnimation(changes)
        for (layer, old) in zip(layers, before) {
            for (key, from) in zip(fadedKeys, old) {
                let to = layer.value(forKey: key) as AnyObject?
                guard animated, !prefersCrossfade, let from, let to, !from.isEqual(to) else {
                    layer.removeAnimation(forKey: fadeKey(key))
                    continue
                }
                let animation = CASpringAnimation(perceptualDuration: spring.duration, bounce: spring.bounce)
                animation.keyPath = key
                animation.fromValue = from
                animation.toValue = to
                animation.duration = animation.settlingDuration
                layer.add(animation, forKey: fadeKey(key))
            }
        }
    }

    private static let fadedKeys = ["backgroundColor", "borderColor", "borderWidth", "opacity"]

    static func fadeKey(_ key: String) -> String { "plain.fade.\(key)" }

    /// `spring` for `animate(_:)`, in even steps, leaving at a finger's pace. UIKit steps a plain
    /// `Animation.spring` unevenly on a 120 Hz phone; an interpolating spring of the same curve is
    /// even.
    /// For anything that crosses the screen.
    /// - Parameter velocity: shares of the way left per second (`releaseVelocity`); 0 starts from
    ///   rest.
    public static func even(_ spring: Spring, velocity: CGFloat = 0) -> Animation {
        .interpolatingSpring(duration: spring.duration, bounce: spring.bounce, initialVelocity: Double(velocity))
    }

    /// A finger's release as `even(_:velocity:)` takes it: `speed` (points per second toward the
    /// move's end) as shares of the `distance` left. Held to the spring's own pace (2π over its
    /// duration): past it, a release close to the end would be thrown beyond it.
    public static func releaseVelocity(speed: CGFloat, distance: CGFloat, spring: Spring) -> CGFloat {
        guard distance >= 1, spring.duration > 0 else { return 0 }
        let limit = 2 * .pi / CGFloat(spring.duration)
        return min(max(speed / distance, -limit), limit)
    }

    /// When a move on `spring` from rest first covers `fraction` of its way, in seconds from its
    /// start. 0 or less: at once; 1 or more: the spring's settling duration.
    public static func time(of spring: Spring, toReach fraction: Double) -> TimeInterval {
        guard fraction > 0 else { return 0 }
        var low = 0.0, high = spring.settlingDuration
        guard fraction < 1 else { return high }
        // Bisection: a spring with no bounce never goes back, so the first crossing is the only one.
        for _ in 0..<30 {
            let mid = (low + high) / 2
            if spring.value(target: 1.0, time: mid) < fraction { low = mid } else { high = mid }
        }
        return high
    }

    /// A change of mode (into private or out of it): the whole screen turns in one crossfade,
    /// nothing moving (docs/decisions.md, "Private mode you can't miss"). Shorter reads as a cut.
    /// Reduce Motion keeps it.
    public static let modeChangeDuration: TimeInterval = 0.35
    /// How long the new mode's color lies on the field's glass (`AddressPill.coverWithMode`): while
    /// the field moves, its glass draws the old tint and takes the new one in a single frame at the
    /// end, about 0.49 s after the change.
    public static let modeCoverHold: TimeInterval = 0.7
    public static let modeChange = Animation.easeInOut(duration: modeChangeDuration)

    /// How long the private shield's leaving counts from its start: its fade, and the latest its
    /// window can go after it.
    public static let privateShieldLeaving: TimeInterval = privateUncoverDuration + ensuredMargin

    /// Crossfades change their contents at once while the private shield leaves, in every window.
    private static let crossfadeHold = MomentHold()
    public static var crossfadesAtOnce: Bool { crossfadeHold.isOn }
    public static func holdCrossfades(for duration: TimeInterval) { crossfadeHold.start(for: duration) }

    /// Swaps `view`'s contents for another mode's in one `modeChangeDuration` crossfade.
    public static func crossfadeMode(_ view: UIView, changes: @escaping () -> Void) {
        // `UIView.transition` fades even inside `performWithoutAnimation`: the two modes' tab
        // titles would lie over each other beside a folding page.
        guard !crossfadesAtOnce, UIView.areAnimationsEnabled else { return changes() }
        UIView.transition(
            with: view, duration: modeChangeDuration,
            options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState],
            animations: changes
        )
    }

    /// The Reduce Motion form of a move that is not a `UIView` animation (a `SpringDriver`).
    public static func crossfade(_ view: UIView, changes: @escaping () -> Void, completion: (() -> Void)? = nil) {
        guard !crossfadesAtOnce else {
            changes()
            completion?()
            return
        }
        UIView.transition(
            with: view, duration: crossfadeDuration,
            options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState],
            animations: changes,
            completion: { _ in completion?() }
        )
    }

    #if DEBUG
    /// `-PlainTabCloseAfter <seconds>`: Debug builds only.
    private static let debugTabCloseAfter: TimeInterval? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainTabCloseAfter"), index + 1 < arguments.count,
              let value = Double(arguments[index + 1]), value > 0 else { return nil }
        return value
    }()
    #endif

    /// Debug only: XCUITest's tap waits for the app to go idle, so the close must start after the
    /// tap returns.
    public static func afterDebugCloseDelay(_ action: @escaping @MainActor () -> Void) {
        #if DEBUG
        if let delay = debugTabCloseAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { action() }
            return
        }
        #endif
        action()
    }
}

/// On from `start`, through the work of the turn that started it, and for a time after the main
/// thread is free again. A time, not a flag, so it always ends.
@MainActor public final class MomentHold {
    private var until: CFTimeInterval = 0
    private var turns = 0

    public init() {}

    public var isOn: Bool { turns > 0 || CACurrentMediaTime() < until }

    public func start(for duration: TimeInterval) {
        turns += 1
        DispatchQueue.main.async {
            self.turns -= 1
            self.until = max(self.until, CACurrentMediaTime() + duration)
        }
    }
}
#endif
