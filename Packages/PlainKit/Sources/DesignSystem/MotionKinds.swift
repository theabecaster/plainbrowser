#if canImport(UIKit)
import SwiftUI
import UIKit

/// Motion by kind of change (docs/ui-motion.md, "Motion tokens"): the springs a new screen picks
/// from. Never a second spring for a kind listed here.
extension Motion {
    // MARK: Reduce Motion, for SwiftUI

    public static let crossfadeAnimation = Animation.easeInOut(duration: crossfadeDuration)

    /// `animation`, or the crossfade's curve under Reduce Motion. It swaps the curve only: under
    /// Reduce Motion the caller also gives positions and sizes their end at once and uses
    /// `.opacity` transitions (docs/ui-motion.md).
    public static func orCrossfade(_ animation: Animation) -> Animation {
        orCrossfade(animation, reduced: prefersCrossfade)
    }

    static func orCrossfade(_ animation: Animation, reduced: Bool) -> Animation {
        reduced ? crossfadeAnimation : animation
    }

    // MARK: Content: rows and parts of a screen

    /// Content changing size or place inside a screen: a message arriving, a section opening, a gap
    /// closing. No bounce: nothing threw it.
    public static let contentSpring = Spring(duration: 0.32, bounce: 0)
    public static let content = Animation.spring(contentSpring)
    /// How far a new message rises as it arrives from the composer, in points: under a line's
    /// height.
    public static let rowRise: CGFloat = 18
    // A row leaving: its ink goes first in `stepFadeOut`, then its room closes on `content`.

    // MARK: Selection: a pill or a segment moving to the new choice

    /// A selection pill sliding and resizing to the chosen segment, the segments' widths and glyphs
    /// with it.
    public static let selectionSpring = contentSpring
    public static let selection = content
    /// The leaving word goes first and fast, so its shrinking segment never cuts it.
    public static let selectionLabelOut: TimeInterval = 0.06
    /// The arriving word waits until the pill has nearly its width: sooner, it shows on the track
    /// ahead of the pill or against its moving end.
    public static let selectionLabelInDelay: TimeInterval = 0.2
    public static let selectionLabelIn: TimeInterval = 0.12

    // MARK: Surfaces: screens and panes that cover the page

    /// A screen rising over the page (Messages from the page sheet).
    public static let surfaceArriveSpring = Spring(duration: 0.38, bounce: 0)
    public static let surfaceArrive = Animation.spring(surfaceArriveSpring)
    public static let surfaceLeaveSpring = Spring(duration: 0.32, bounce: 0)
    public static let surfaceLeave = Animation.spring(surfaceLeaveSpring)

    // MARK: Shared elements: one object growing into its screen

    /// A thing growing into its full view and back (a photo into the viewer, a post card into its
    /// tab). A button or a tap runs `zoomSpring` in Core Animation; a swipe's release runs `zoom`
    /// with the finger's velocity.
    public static let zoomSpring = galleryZoomSpring
    public static let zoom = galleryZoom
    /// A swipe to dismiss that did not commit, back where it was.
    public static let zoomReturnSpring = cardReturnSpring
    public static let zoomReturn = cardReturn

    // MARK: Waiting: someone is typing

    /// A typing bubble's three dots: each rises `typingDotLift` and comes to full ink in turn, one
    /// wave every `typingDotPeriod`, the dots `typingDotStagger` apart, resting at `typingDotRest`.
    /// Opacity and transform only, run by Core Animation. Under Reduce Motion the dots stand still
    /// at `typingDotStill`.
    public static let typingDotPeriod: TimeInterval = 1.2
    public static let typingDotStagger: TimeInterval = 0.16
    /// A dot's own rise and fall inside the period; the rest of it the dot rests.
    public static let typingDotActive: TimeInterval = 0.56
    public static let typingDotLift: CGFloat = 3
    public static let typingDotRest: CGFloat = 0.35
    public static let typingDotStill: CGFloat = 0.6

    // MARK: Waiting: an answer being taken

    /// A countdown answer tapped in the chat until the bubble shows it: the tapped emoji breathes
    /// between full ink and `answerWaitRest`, the other answers step back to `answerWaitCalm`.
    /// Opacity only.
    /// Under Reduce Motion the emoji stands at `typingDotStill`.
    public static let answerWaitPeriod: TimeInterval = typingDotPeriod
    public static let answerWaitRest: CGFloat = typingDotRest
    public static let answerWaitCalm: CGFloat = 0.45

    // MARK: Moments

    /// A moment the user earned (an account made, the first friend added): the one bounce no flick
    /// drives, at most one per flow, with `Haptic.success`. Under Reduce Motion a crossfade.
    public static let celebrateSpring = Spring(duration: 0.5, bounce: 0.15)
    public static let celebrate = Animation.spring(celebrateSpring)
    /// A press on something that answers on release, in `quick` both ways.
    public static let pressScale: CGFloat = 0.97
    /// A pulse on a thing the screen jumped to: out on `quick`, back on `cardReturn`. Once, never
    /// on a loop.
    public static let pulseScale: CGFloat = 1.04

    // MARK: Closing

    /// Every close in Plain (a tab, a sidebar row, a card, the page) shrinks to this share of its
    /// size while it fades. Smaller reads as a zoom.
    public static let closeScale: CGFloat = 0.9
}
#endif
