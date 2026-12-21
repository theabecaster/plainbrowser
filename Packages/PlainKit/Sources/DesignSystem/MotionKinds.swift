#if canImport(UIKit)
import SwiftUI
import UIKit

/// Motion by kind of change (docs/ui-motion.md, "Motion tokens"): the springs a new screen picks
/// from, so Messages and every screen after it move like the browser. Each is a `Spring` value
/// (for `SpringDriver` and tests) and the same spring as an `Animation`. They extend `Motion`'s
/// vocabulary and reuse its values where a kind already has one (`quick`, `reflow`,
/// `galleryZoom`, `cardReturn`); never a second spring for a kind listed here.
extension Motion {
    // MARK: Reduce Motion, for SwiftUI

    /// The Reduce Motion crossfade as a SwiftUI animation (`crossfadeDuration`, ease in and out).
    public static let crossfadeAnimation = Animation.easeInOut(duration: crossfadeDuration)

    /// `animation`, or the crossfade's curve under Reduce Motion. It swaps the curve only: an ease
    /// still moves what changes place, so under Reduce Motion the caller also gives positions and
    /// sizes their end at once and uses `.opacity` transitions (docs/ui-motion.md §4.4). Read
    /// live, as `prefersCrossfade` is.
    public static func orCrossfade(_ animation: Animation) -> Animation {
        orCrossfade(animation, reduced: prefersCrossfade)
    }

    static func orCrossfade(_ animation: Animation, reduced: Bool) -> Animation {
        reduced ? crossfadeAnimation : animation
    }

    // MARK: Content: rows and parts of a screen

    /// Content changing size or place inside a screen: a message arriving, a card folding into a
    /// line, a section opening, a row's neighbours closing its gap. No bounce: nothing threw it.
    /// 0.32 s, the length three Messages changes already used.
    public static let contentSpring = Spring(duration: 0.32, bounce: 0)
    public static let content = Animation.spring(contentSpring)
    /// How far a new message rises as it arrives from the composer, in points: enough to read
    /// as coming from the field, under a line's height.
    public static let rowRise: CGFloat = 18
    // A row leaving: its ink goes first in `stepFadeOut`, then its room closes on `content`.

    // MARK: Selection: a pill or a segment moving to the new choice

    /// A selection pill sliding and resizing to the chosen segment (the side pane's picker), the
    /// segments' widths and glyphs following on the same spring: `content`'s spring, since it is
    /// content changing place in a control. No bounce: a tap, not a flick. A tap mid-flight
    /// retargets from where it is.
    public static let selectionSpring = contentSpring
    public static let selection = content
    /// The leaving word goes first and fast, so its shrinking segment never cuts it.
    public static let selectionLabelOut: TimeInterval = 0.06
    /// The arriving word waits until the pill has nearly its width, then fades in, so it is never
    /// seen on the track ahead of the pill or against its moving end. At 0.1 s "History" showed
    /// beside the pill (+102 ms); at 0.16 s the end of "Messages" still touched the growing
    /// pill's round end (frame strips and design review, 2026-12-07).
    public static let selectionLabelInDelay: TimeInterval = 0.2
    public static let selectionLabelIn: TimeInterval = 0.12

    // MARK: Surfaces: screens and panes that cover the page

    /// A screen rising over the page (Messages from the page sheet, a page opened from a thread
    /// coming out from under the pane): no bounce, a touch longer than a sheet, since it covers the whole window.
    public static let surfaceArriveSpring = Spring(duration: 0.38, bounce: 0)
    public static let surfaceArrive = Animation.spring(surfaceArriveSpring)
    /// The same screen going: quicker than it came. Leaving never keeps the user waiting.
    public static let surfaceLeaveSpring = Spring(duration: 0.32, bounce: 0)
    public static let surfaceLeave = Animation.spring(surfaceLeaveSpring)

    // MARK: Shared elements: one object growing into its screen

    /// A thing growing into its full view and back (a photo's bubble into the viewer, a row into
    /// its card, a post card into its tab): the tab gallery's zoom, so every zoom in Plain lands
    /// the same way. A button or a tap runs `zoomSpring` in Core Animation; a swipe's release
    /// runs `zoom` with the finger's velocity.
    public static let zoomSpring = galleryZoomSpring
    public static let zoom = galleryZoom
    /// A swipe to dismiss that did not commit, back where it was: `cardReturn`, whose slight
    /// bounce the finger's momentum earns.
    public static let zoomReturnSpring = cardReturnSpring
    public static let zoomReturn = cardReturn

    // MARK: Waiting: someone is typing

    /// A typing bubble's three dots: each rises `typingDotLift` and comes to full ink in turn,
    /// one wave every `typingDotPeriod`, the dots `typingDotStagger` apart, resting at
    /// `typingDotRest` between waves. The one loop in a conversation: a wait with no known end,
    /// shown only while its bubble is on screen. Opacity and transform only, run by Core
    /// Animation, so it costs the app nothing per frame at 120 Hz. Slow enough to read as a
    /// person writing, not as loading. Under Reduce Motion the dots stand still at
    /// `typingDotStill`: the bubble itself says someone is typing.
    public static let typingDotPeriod: TimeInterval = 1.2
    public static let typingDotStagger: TimeInterval = 0.16
    /// A dot's own rise and fall inside the period; the rest of it the dot rests.
    public static let typingDotActive: TimeInterval = 0.56
    public static let typingDotLift: CGFloat = 3
    public static let typingDotRest: CGFloat = 0.35
    public static let typingDotStill: CGFloat = 0.6

    // MARK: Waiting: an answer being taken

    /// A countdown answer tapped in the chat until the bubble shows it (countdown-answer-pending,
    /// owner 2026-12-19): the tapped button holds the press's tint and its emoji breathes between
    /// full ink and `answerWaitRest`, one breath every `answerWaitPeriod` (the typing dots' pace:
    /// the conversation's one waiting rhythm). Opacity only, by Core Animation. The other answers
    /// step back to `answerWaitCalm`. Under Reduce Motion the emoji stands at `typingDotStill`.
    public static let answerWaitPeriod: TimeInterval = typingDotPeriod
    public static let answerWaitRest: CGFloat = typingDotRest
    public static let answerWaitCalm: CGFloat = 0.45

    // MARK: Moments

    /// A moment the user earned (an account made, the first friend added, the Passport printed):
    /// the one bounce no flick drives, at most one per flow, with `Haptic.success`. Under Reduce
    /// Motion it is a crossfade and the haptic stays.
    public static let celebrateSpring = Spring(duration: 0.5, bounce: 0.15)
    public static let celebrate = Animation.spring(celebrateSpring)
    /// A press on something that answers on release (a bubble, a tile): it gives this much, in
    /// `quick`, and comes back on `quick`.
    public static let pressScale: CGFloat = 0.97
    /// A pulse on a thing the screen jumped to (the quoted message): out on `quick`, back on
    /// `cardReturn`. Once, never on a loop.
    public static let pulseScale: CGFloat = 1.04

    // MARK: Closing

    /// Every close in Plain (a strip tab, a sidebar row, a gallery card, the page on screen)
    /// shrinks to this share of its size while it fades, so a close reads as the thing going away,
    /// one close language everywhere; not smaller, which reads as a zoom.
    public static let closeScale: CGFloat = 0.9
}
#endif
