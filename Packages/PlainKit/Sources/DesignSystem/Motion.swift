#if canImport(UIKit)
import SwiftUI
import UIKit

/// Plain's one spring vocabulary (docs/plan.md, section 5, motion table). UIKit and SwiftUI use the
/// same `SwiftUI.Animation` values through `UIView.animate(_:changes:completion:)` (iOS 18), so a
/// spring started from a gesture inherits its velocity.
///
/// Rules: no bounce unless a flick drives the motion; nothing blocks input; under Reduce Motion
/// movement becomes a 0.2 s crossfade.
public enum Motion {
    /// URL bar grows into the search sheet. The table's `.snappy(duration: 0.3)` with bounce 0:
    /// `.snappy` carries 0.15 bounce of its own, so this is the same duration with none.
    public static let urlFocusSpring = Spring(duration: 0.3, bounce: 0)
    public static let urlFocus = Animation.spring(urlFocusSpring)
    /// The pill growing into the search sheet and shrinking back, run frame by frame so a finger
    /// can take the sheet mid-flight. Arc Search's move, measured: no overshoot, 90% of the way
    /// in about 170 ms, at rest by 300 ms (docs/research/arc-address-expand.md).
    public static let searchSheet = Spring(duration: 0.28, bounce: 0)
    /// The opening sheet starts when the system says the keyboard is coming (`keyboardWillShow`), or
    /// this long after the first frame that follows the tap's own turn, whichever is first. Counted
    /// from that frame and not from the tap: while the main thread is held up no keyboard starts, and
    /// the sheet then waits with it. Short, because the word alone comes too late to answer a tap: 95
    /// to 126 ms after it on an iPhone 14 Pro, where the sheet's first step used to show after 57 to
    /// 85 ms.
    public static let searchSheetLongestWait: TimeInterval = 0.012
    /// The search field's border running from the finger to both ends (`FocusRim`). Its own time: the
    /// field is most of the way in 100 ms, too soon to see where the border comes from. About 0.36 s of
    /// it are seen: it starts and ends very softly.
    public static let fieldBorder: TimeInterval = 0.58
    /// `fieldBorder`'s curve: it gathers for its first tenth of a second, while the glass
    /// still springs back from the finger and stands a little outside it, and slows as it arrives.
    public static let fieldBorderCurve: (CGFloat, CGFloat, CGFloat, CGFloat) = (0.4, 0.1, 0.6, 0.95)
    /// Small state changes: a row highlight, an armed indicator.
    public static let quick = Animation.snappy(duration: 0.15)
    /// An option of the search field turning on or off (`FieldOptions`): its circle growing out of
    /// the glyph under the finger, and back. Long enough to be seen as one thing that grows, most
    /// of it done in 0.15 s; no bounce, so the circle never passes the field's edge.
    public static let optionTurn = Spring(duration: 0.35, bounce: 0)
    /// When the circle's edge passes the glyph's, half way out or back (0.09 s): the haptic plays
    /// then. At full size, 0.26 s in, it would feel late, not like an answer (0.12 s is the most).
    public static let optionTurnFelt = time(of: optionTurn, toReach: 0.5)
    /// `quick`'s curve as a Core Animation spring (`animate(spring:)`, drawn by the render server):
    /// SwiftUI's `snappy` is a spring with a bounce of 0.15. For a move that a later one may cut
    /// (the load bar).
    public static let quickSpring = Spring(duration: 0.15, bounce: 0.15)
    /// The private cover and the locked screen leaving once the private tabs may show: a short
    /// fade, no movement, so the page appears where it was (Safari's blur clears the same way).
    public static let privateUncoverDuration: TimeInterval = 0.25
    public static let privateUncover = Animation.easeOut(duration: privateUncoverDuration)
    /// Address-bar suggestions changing while typing: new rows fade in, old ones fade out where
    /// they stand, and a row that changes place crossfades there; nothing slides. A short linear
    /// crossfade, not a spring or an ease: the two opacities always add up to one, so a place
    /// never dims to empty between two texts, and they overlap for only a few frames (a spring's
    /// long tail left old text faintly visible). The next keystroke picks up from what is on
    /// screen.
    public static let suggestionFade: TimeInterval = 0.12
    /// The start screen standing whole as a finger takes the search sheet, and going under once the
    /// sheet is back: only what shows above the sheet is seen to change.
    public static let startStandsFade: TimeInterval = 0.12
    /// A screen's rows leaving before the next step's arrive (the import screen: choosing, the
    /// summary, the result), then the next fading in over `suggestionFade`. In sequence, so two
    /// steps' words never show at once; short, so the whole change is 0.2 s and the next rows
    /// answer at once.
    public static let stepFadeOut: TimeInterval = 0.08
    /// Toolbar snaps collapsed or expanded when a drag ends, from the release velocity. A spring
    /// value, not an `Animation`: `SpringDriver` runs it frame by frame so a new drag can grab it.
    public static let toolbarSnap = Spring.smooth(duration: 0.25)
    /// The pill sinking away once the reader keeps scrolling: a calmer exit than the snap, so the
    /// chrome leaves without drawing the eye. Coming back uses `toolbarSnap`: it answers the user.
    public static let toolbarHide = Spring.smooth(duration: 0.35)
    /// The tab strip coming the rest of the way out from part way under the bar's band when the
    /// bar is already out (another tab shown): no bounce, a little longer than the bar's 0.25 s
    /// snap, since it starts in the same turn as the tab switch's work and at 0.25 s its first
    /// frames read as a jump (design review, 30 fps strips). A spring value, not an `Animation`:
    /// `SpringDriver` runs it frame by frame, so a drag or a scroll that starts during it takes the
    /// strip over from where it is drawn (an additive UIKit animation carried the rest of its
    /// offset with the drag for those frames: code review).
    public static let stripRelease = Spring(duration: 0.35, bounce: 0)
    /// Tab switch by bar swipe (M2), with the gesture's velocity. Damping 0.92: the page reaches
    /// the neighbour a touch quicker than the old 0.35 s / 0.12 spring (95% of the way in
    /// ~0.18 s, was ~0.21 s) and its overshoot stays under half a point, so it is at rest in
    /// ~0.26-0.30 s on any width (device target 320 ms with the hand-off). The old
    /// spring overshot 2–3 pt on the Duo's 951 pt inner page, or after a fast flick on any width,
    /// and crept back for ~0.2 s more (docs/research/perf-gallery-swipe.md).
    public static let tabSwitch = Animation.spring(duration: 0.28, bounce: 0.08)
    /// The same spring as a value, for `SpringDriver`: the bar swipe runs frame by frame so a
    /// finger can grab the page mid-flight.
    public static let tabSwitchSpring = Spring(duration: 0.28, bounce: 0.08)
    /// Back on a link-opened tab's first page: the tab slides off toward the trailing edge, as a
    /// page pops, uncovering its opener. A button drives it, so no bounce. 0.3 s (was 0.35,
    /// 2026-11-28, motion audit): 90% of the way in ~0.19 s (was ~0.23), the opener at rest
    /// ~0.1 s sooner; still a pop's pace, not a cut (docs/research/motion-audit.md).
    public static let backToOpenerSpring = Spring(duration: 0.3, bounce: 0)
    public static let backToOpener = Animation.spring(backToOpenerSpring)
    /// How far behind the leaving page the opener starts, as a share of the pane's width: the
    /// parallax of a navigation pop, so the opener reads as the page underneath.
    public static let backToOpenerParallax: CGFloat = 0.3
    /// Page zooms into its card in the tab gallery (M2), and a card into its page: both ways, from
    /// the Tabs button, a card's tap and the swipe up's release. 0.3 s, bounce 0.1 (was 0.42 /
    /// 0.06, 2026-11-28, owner: "slow… feels closer to a lag"; docs/research/motion-audit.md):
    /// a stiffer start (the first 120 Hz frame moves 1.4% of the way, was 0.7%; 10% by 25 ms),
    /// half way by ~85 ms (was 117), 90% by ~170 ms (was 242), visibly at rest by ~0.3 s (was
    /// ~0.48). iOS's own card-to-app zoom and Safari's overview-to-page, measured the same way,
    /// reach 90% in ~150-180 ms. Damping 0.9 lands it with under a point of give on a full-screen
    /// travel: a soft, physical landing on the card, no wobble; the same spring carries a
    /// swipe's velocity.
    public static let galleryZoom = Animation.spring(duration: 0.3, bounce: 0.1)
    /// `galleryZoom` as a value: a button or a tap runs it as a Core Animation spring
    /// (`UIView.animate(springDuration:bounce:)`, the same curve), which starts in the render
    /// server at the tap's commit. Through UIKit's SwiftUI-animation bridge, stepped from the main
    /// thread, the page held still for two more frames before its first move (motion audit).
    /// A swipe's release keeps `galleryZoom`, which takes the finger's velocity on.
    public static let galleryZoomSpring = Spring(duration: 0.3, bounce: 0.1)
    /// The card's edge (selection ring, dark hairline) on the page landing on its card: it
    /// starts as `galleryZoom` passes 90% of the way and is in by the time the page rests, so the
    /// page never reads as a tile on its way and nothing pops when the card takes over. Were 0.24
    /// and 0.14 s for the 0.42 s spring.
    public static let galleryEdgeDelay: TimeInterval = 0.16
    public static let galleryEdgeIn: TimeInterval = 0.12
    /// The bars a gallery zoom hands over (the page's bar and the switcher's), when a button or a
    /// tap drives it: the leaving one is gone in ~80 ms, and only then (0.12 s) does the arriving one fade
    /// in, done about as the page lands, so two sets of controls never share the bottom of the
    /// screen. Under `galleryZoom` both opacities rode the whole 0.3 s spring from the first frame
    /// and both bars read at once for ~100 ms (design review, 2026-11-28,
    /// docs/research/motion-audit.md). A swipe keeps its own mapping (the page's bar gone by a
    /// third of the way, the switcher's from half way), already apart.
    public static let galleryChromeLeaveSpring = Spring(duration: 0.1, bounce: 0)
    public static let galleryChromeLeave = Animation.spring(galleryChromeLeaveSpring)
    public static let galleryChromeArriveSpring = Spring(duration: 0.2, bounce: 0)
    public static let galleryChromeArriveDelay: TimeInterval = 0.12
    public static let galleryChromeArrive = Animation.spring(galleryChromeArriveSpring).delay(galleryChromeArriveDelay)
    /// The switcher's blurred backdrop (and the even ground under it) as a tap zooms a card to its
    /// page: whole until the card covers two thirds of the way (`galleryZoom` is there after
    /// ~0.11 s), then gone as the page lands. The same rule a finger's own mapping follows
    /// (`TabGalleryTransition.apply`: the last third).
    public static let galleryBackdropLeaveSpring = Spring(duration: 0.15, bounce: 0)
    public static let galleryBackdropLeaveDelay: TimeInterval = 0.11
    public static let galleryBackdropLeave = Animation.spring(galleryBackdropLeaveSpring).delay(galleryBackdropLeaveDelay)
    /// A pick in a sheet over the switcher (Search Tabs): the sheet slides away at once and the
    /// card's zoom starts this long after the tap, when the sheet is mostly gone (~0.37 s to
    /// clear on an iPhone 17): the page's bar then arrives (`galleryChromeArrive`, +0.12 s) only
    /// after the sheet has left the bottom, and nothing waits for UIKit's settle of the sheet's
    /// spring, which held the zoom ~0.2 s with nothing moving (frame strips, tabfind lane).
    public static let sheetToZoomHandoff: TimeInterval = 0.28
    /// The edge leaving as a card grows into its page: at once.
    public static let galleryEdgeOut: TimeInterval = 0.08
    /// The most a page held by the swipe up goes above its resting top (into the status bar), in
    /// points: past its own top edge it resists like a scroll view's rubber band, so the page's
    /// heading never slides under the clock and the island.
    public static let galleryHeldTopOvershoot: CGFloat = 12
    /// The gallery bar's trailing glass taking the width of what it holds after a control leaves or
    /// arrives: short, no bounce, after the leaving control has faded.
    public static let barGlide = Animation.spring(duration: 0.3, bounce: 0)
    /// Cards reflowing after a close (M2).
    public static let reflow = Animation.snappy(duration: 0.3)
    /// `reflow`'s curve as a Core Animation spring (`animate(spring:)`): snappy is a spring with a
    /// bounce of 0.15. For a layout pass a later change may cut (the bar's shape beside the pill).
    public static let reflowSpring = Spring(duration: 0.3, bounce: 0.15)
    /// Sign-in opening its next part in place (the email field, the code, the profile): the room
    /// opens and the part fades in, no bounce, quick enough that the field and the keyboard
    /// arrive together (docs/research/messages-signin-flow.md, "One page that reveals itself").
    public static let reveal = Animation.spring(duration: 0.36, bounce: 0)
    /// `reveal`'s curve as a Core Animation spring (`animate(spring:)`), for a part that opens
    /// while the keyboard comes up: the two moves add up on the render server.
    public static let revealSpring = Spring(duration: 0.36, bounce: 0)
    /// The start screen stepping back for typed suggestions (`EmptyTabView.setReceded`, with
    /// `reflow`): the mark, sentence and shortcuts fade, shrink to this share of their size and
    /// drift up this far, in points. Enough to read as making room under the rows, not a zoom.
    public static let startRecedeScale: CGFloat = 0.94
    public static let startRecedeDrift: CGFloat = Spacing.l
    /// Tab gallery cards closing a gap or making room, run frame by frame so a scroll or another
    /// close can join in mid-flight. Damping 0.9: the neighbors settle with the faintest give.
    /// 0.3 s (was 0.35, 2026-11-28, motion audit): the gap closes as the thrown card clears the
    /// screen (90% in ~0.17 s, was ~0.19), at rest ~50 ms sooner (docs/research/motion-audit.md).
    public static let cardReflow = Spring(duration: 0.3, bounce: 0.1)
    /// A card that was swiped up but not far or fast enough springs back, with the release
    /// velocity. Slight bounce: momentum drives it (WWDC18, "Designing Fluid Interfaces").
    public static let cardReturn = Animation.spring(cardReturnSpring)
    /// The sidebar springing to Hidden, Rail or Expanded (M3): the tab switch's spring, with bounce
    /// only when a flick released it.
    public static func sidebarSettle(flicked: Bool) -> Animation {
        .spring(sidebarSettleSpring(flicked: flicked))
    }
    /// The sidebar and side pane's settle as a `Spring`, for frame-driven and Core Animation springs.
    public static func sidebarSettleSpring(flicked: Bool) -> Spring {
        Spring(duration: 0.35, bounce: flicked ? 0.12 : 0)
    }
    /// The sidebar's edge under the finger: tracks 1:1 and hands its velocity to the settle.
    public static let sidebarTrack = Animation.interactiveSpring
    /// The side pane's divider settling on a rest, closing the pane or handing it the whole width,
    /// frame by frame with the release velocity (`SpringDriver`), so a finger can catch it. The
    /// sidebar's settle beside it, a touch shorter since it often travels less: no bounce unless a
    /// flick drove it, and then a slight one.
    public static func sidePaneSettle(flicked: Bool) -> Spring {
        Spring(duration: 0.32, bounce: flicked ? 0.1 : 0)
    }
    /// The divider's handle and the side that would go (a dim, the bar spanning the pane) answering
    /// a line crossed while the finger is down.
    public static let sidePaneArm = Animation.spring(duration: 0.2, bounce: 0)
    /// The page sheet's popover growing out of its button on a wide screen, about the arrow's tip
    /// (`PagePopoverMotion`): the search sheet's spring, a small surface answering a tap. No
    /// bounce (a tap, not a flick); 90% of the way in ~0.17 s.
    public static let popoverOpen = Spring(duration: 0.28, bounce: 0)
    /// Where the growth ends: by 0.36 s the card is within 0.05% of its size (0.2 pt on a 400 pt
    /// card). Core Animation's own settle runs to ~0.5 s on a spring that no longer moves on
    /// screen, which only held the sheet's "at rest" back.
    public static let popoverOpenRest: TimeInterval = 0.36
    /// The popover going back into its button: faster than it came, no bounce. Leaving never
    /// keeps the user waiting.
    public static let popoverClose = Spring(duration: 0.18, bounce: 0)
    /// Where the popover's growth starts and its shrinking ends, as a share of its size: enough
    /// that it reads as coming out of the button, no more (a menu's entrance, not a zoom's; 0.6
    /// read as staged in the frame strips' design review).
    public static let popoverStartScale: CGFloat = 0.8
    public static let popoverEndScale: CGFloat = 0.8
    /// The card is solid within the first frames of its growth, so what grows is paper, not a
    /// ghost, and the content comes with it, a touch slower, in by the time the card is 70% of the
    /// way, moving its last 6 pt away from the button. A 40 ms delay for the content showed two
    /// frames of blank paper (frame strips).
    public static let popoverCardFade: TimeInterval = 0.1
    public static let popoverContentDelay: TimeInterval = 0
    public static let popoverContentFade: TimeInterval = 0.12
    public static let popoverContentSettle: CGFloat = 6
    /// The popover's paper and content fading as it shrinks back.
    public static let popoverLeaveFade: TimeInterval = 0.12
    /// The whole-window crossfade when Settings > Appearance changes the colors: one change of
    /// the whole screen, at the top of the motion table's 0.15–0.3 s range so the colors visibly
    /// settle rather than blink.
    public static let appearanceCrossfadeDuration: TimeInterval = 0.3
    /// The status items fading out with the top bar's collapse and back as it expands (the Duo's
    /// inner screen): short, so they are gone before the band's bottom rises past them.
    public static let statusItemsFade: TimeInterval = 0.2
    /// An item Hide Distracting Items takes away: it fades, shrinks to 96% and blurs at the
    /// pace of `reflow` (0.3 s, ease-out), long enough to see where it went, short enough that
    /// the next tap never waits. An item in the page's flow closes its room from a third of the
    /// way in, over 80% of that time (the page moves up rather than jumps), at rest by 0.34 s. Under
    /// Reduce Motion it only fades, over `crossfadeDuration`, and the room goes at once.
    public static let hideItemDissolve: TimeInterval = 0.3
    /// The scale an item dissolves toward (Hide Distracting Items).
    public static let hideItemDissolveScale: CGFloat = 0.96
    /// The blur (CSS px) an item dissolves into: enough to read as "going", not a smear.
    public static let hideItemDissolveBlur: CGFloat = 6
    /// The Reduce Motion replacement for any movement.
    public static let crossfadeDuration: TimeInterval = 0.2
    /// The listening microphone's one swell when nothing was heard (or its dimming, under Reduce
    /// Motion): slow enough to be a breath and not an alert.
    public static let micNudgeDuration: TimeInterval = 0.7

    /// Whether movement should become a crossfade. Read live: the user can change it any time.
    public static var prefersCrossfade: Bool { UIAccessibility.isReduceMotionEnabled || debugReducesMotion }

    #if DEBUG
    /// UI tests: `-PlainReduceMotion` stands in for the system setting, which a test can't turn on.
    /// Package tests set it for one test.
    static var debugReducesMotion = ProcessInfo.processInfo.arguments.contains("-PlainReduceMotion")
    #else
    private static let debugReducesMotion = false
    #endif

    /// Runs `changes` with `animation`. Under Reduce Motion the changes instead apply at once
    /// inside a 0.2 s crossfade of `view` (the container whose contents move), so nothing slides.
    /// Without a `view`, Reduce Motion applies the changes at once, with no movement.
    public static func animate(
        _ animation: Animation,
        crossfading view: UIView? = nil,
        changes: @escaping () -> Void,
        completion: (() -> Void)? = nil
    ) {
        if let scene = view?.window?.windowScene, scene.activationState != .foregroundActive {
            // The scene is not active (a return from the background, `sceneWillEnterForeground`;
            // Control Center or a call banner over Plain): the change is made at once, with no
            // movement and no crossfade, and `completion` runs before this returns. A SwiftUI
            // animation started there stayed open in UIKit's animation state for good
            // (EmptyTabView's recede at a return after a long time; XCUITest waited 60 s at every
            // step, -PlainIdleProbe; docs/decisions.md, "UI test idle stalls").
            UIView.performWithoutAnimation(changes)
            completion?()
        } else if prefersCrossfade, let view {
            crossfade(view, changes: changes, completion: completion)
        } else if prefersCrossfade {
            UIView.performWithoutAnimation(changes)
            completion?()
        } else {
            #if DEBUG
            // Frame strips and still-finger tests (`-PlainAnimationSpeed`): UIKit steps a SwiftUI
            // animation on its own clock, which the window layer's speed does not slow (a send's
            // rise was over 1.5 s after the tap at a tenth of the speed, at 9cefa5801).
            let animation = SpringDriver.debugTimeScale == 1 ? animation : animation.speed(SpringDriver.debugTimeScale)
            #endif
            // cosmetic completion: the bridge itself forwards its caller's completion; each caller is checked.
            UIView.animate(animation, changes: changes, completion: completion)
        }
    }

    /// Runs `changes` on `spring` as a Core Animation spring (`UIView.animate(springDuration:bounce:)`,
    /// the same curve): the render server draws every frame of it at the screen's rate from the
    /// commit, where UIKit steps a SwiftUI `Animation` itself on the main thread (60 Hz on a 120 Hz
    /// phone for about its first second: docs/research/tab-gallery-feel.md). For a tap's move. It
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

    /// Makes `changes` at once and draws them on `layers` as layer animations of their own, on
    /// `spring` from what is on screen: their fill, outline and opacity, where those changed. For
    /// a cell a collection view reconfigures, inside the update's own animation: a UIKit spring
    /// started there takes on the update's slower one, and a SwiftUI `Animation` can stay open in
    /// UIKit's animation state for good (docs/decisions.md, "UI test idle stalls"). Not `animated`,
    /// or under Reduce Motion, the change shows at once and ends a fade still running.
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

    /// The name of `fade`'s animation of `key` on a layer.
    static func fadeKey(_ key: String) -> String { "plain.fade.\(key)" }

    /// `spring` for `animate(_:)`, in even steps, leaving at a finger's pace. UIKit steps a plain
    /// `Animation.spring` unevenly on a 120 Hz phone, long and short frames in turn; an
    /// interpolating spring of the same curve is even there (iPhone 14 Pro: docs/perf-log.md,
    /// "Motion audit"). For anything that crosses the screen.
    /// - Parameter velocity: the pace a finger let go at, as shares of the way left per second
    ///   (`releaseVelocity`); 0 starts from rest, as a tap does.
    public static func even(_ spring: Spring, velocity: CGFloat = 0) -> Animation {
        .interpolatingSpring(duration: spring.duration, bounce: spring.bounce, initialVelocity: Double(velocity))
    }

    /// A finger's release as `even(_:velocity:)` takes it: `speed` (points per second toward where
    /// the move ends; negative away from it) as shares of the `distance` left. Held to the
    /// spring's own pace (2π over its duration): past it, a release close to the end would be
    /// thrown beyond it, and a spring with no bounce never passes its end below it.
    public static func releaseVelocity(speed: CGFloat, distance: CGFloat, spring: Spring) -> CGFloat {
        guard distance >= 1, spring.duration > 0 else { return 0 }
        let limit = 2 * .pi / CGFloat(spring.duration)
        return min(max(speed / distance, -limit), limit)
    }

    /// When a move on `spring` from rest (`animate(spring:)`) first covers `fraction` of its way,
    /// in seconds from its start: a part that must wait for a moving edge to pass it starts then.
    /// 0 or less: at once; 1 or more: the spring's settling duration.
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

    /// A change of mode (into private or out of it): the whole screen turns Pine to paper or
    /// back in one crossfade, nothing moving: the page area crossfades from its picture, the
    /// chrome's material and the root's ground ease with it (`modeChange`), and a tab list swaps
    /// its rows in it (docs/decisions.md, "Private mode you can't miss"; owner, 2026-12-07: "the
    /// transition when I tap leave private is too abrupt make it smoother"). 0.35 s: a touch over
    /// the Appearance change (`appearanceCrossfadeDuration`, colors only), since the screen's
    /// content changes with its colors, and under a surface's arrival (0.38 s); the field it opens
    /// with rises inside it, so nothing waits for it. Until 2026-12-07: 0.18 s for the lists, the
    /// material in `quick` and the page at once, which read as a cut. Reduce Motion keeps it: it
    /// is a crossfade already.
    public static let modeChangeDuration: TimeInterval = 0.35
    /// How long the new mode's color lies on the field's glass (`AddressPill.coverWithMode`). While the
    /// field moves or fades in, its glass draws the old tint and takes the new one in a single frame at
    /// the end: 0.49 s after the change from the switcher (film, 2026-12-24), so a good margin over that.
    public static let modeCoverHold: TimeInterval = 0.7
    /// `modeChangeDuration` as an ease in and out, for the chrome's material and the ground.
    public static let modeChange = Animation.easeInOut(duration: modeChangeDuration)

    /// How long the private shield's leaving counts from its start: its fade, and the latest its
    /// window can go after it (`ensured(within:)`).
    public static let privateShieldLeaving: TimeInterval = privateUncoverDuration + ensuredMargin

    /// Crossfades change their contents at once while it is on: as the private shield leaves
    /// (`BrowserViewController.isUnderPrivateShield`), in every window.
    private static let crossfadeHold = MomentHold()
    public static var crossfadesAtOnce: Bool { crossfadeHold.isOn }
    public static func holdCrossfades(for duration: TimeInterval) { crossfadeHold.start(for: duration) }

    /// Swaps `view`'s contents for another mode's in one `modeChangeDuration` crossfade.
    public static func crossfadeMode(_ view: UIView, changes: @escaping () -> Void) {
        // `UIView.transition` fades even inside `performWithoutAnimation`: beside a folding page the
        // two modes' tab titles lay over each other.
        guard !crossfadesAtOnce, UIView.areAnimationsEnabled else { return changes() }
        UIView.transition(
            with: view, duration: modeChangeDuration,
            options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState],
            animations: changes
        )
    }

    /// Applies `changes` at once inside a 0.2 s crossfade of `view`: the Reduce Motion form of a
    /// move, for motion that is not a `UIView` animation (a `SpringDriver`).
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
    /// `-PlainTabCloseAfter <seconds>`: Debug builds only; delays user tab-close actions for the
    /// tab-close frame strips.
    private static let debugTabCloseAfter: TimeInterval? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainTabCloseAfter"), index + 1 < arguments.count,
              let value = Double(arguments[index + 1]), value > 0 else { return nil }
        return value
    }()
    #endif

    /// Debug only, for the tab-close frame strips: XCUITest's tap waits for the app to go idle, so
    /// the close must start after the tap returns.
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

/// On from `start`, through the work of the turn that started it however long that takes, and for
/// a time after the main thread is free again. A time, not a flag, so it always ends: no animation,
/// view or window has to report anything.
@MainActor public final class MomentHold {
    private var until: CFTimeInterval = 0
    private var turns = 0

    public init() {}

    public var isOn: Bool { turns > 0 || CACurrentMediaTime() < until }

    public func start(for duration: TimeInterval) {
        turns += 1
        // Held by the block itself, which the main queue always runs.
        DispatchQueue.main.async {
            self.turns -= 1
            self.until = max(self.until, CACurrentMediaTime() + duration)
        }
    }
}
#endif
