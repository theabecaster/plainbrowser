#if canImport(UIKit)
import UIKit

/// What `TabGalleryTransition` needs from the screen its card lives on: the tab gallery, and
/// (Debug, Messages phase 0) a conversation whose card zooms into a post's tab
/// (docs/research/messages.md §4, "Opening a shared post"). One zoom for both, not a copy.
///
/// Every requirement is the gallery's own method, under its own name; a conforming screen
/// implements each one explicitly (no defaults), so nothing the gallery does can be skipped by
/// accident.
@MainActor
public protocol CardZoomSource: AnyObject {
    /// The screen's root view: its traits (appearance, text size cap) carry to the held cards.
    var transitionView: UIView { get }
    /// Gets the card on screen and placed before the transition measures it.
    func prepareForTransition(to id: UUID, revealFully: Bool)
    /// The card's picture frame in `target`'s coordinates; nil when the card is not on screen.
    func thumbnailFrame(for id: UUID, in target: UIView) -> CGRect?
    /// Hides `id`'s picture (nil shows every one) while the moving page stands in for it.
    func setThumbnailHidden(for id: UUID?)
    /// The edge the card's picture draws, so the page lands with the same edge.
    func thumbnailBorder(for id: UUID) -> (width: CGFloat, color: CGColor?)
    /// Leaves `id`'s edge to the moving page for the run (nil: every card draws its own again).
    func setTransitionEdgeHidden(for id: UUID?)
    /// The views the transition zooms and fades: first the surface the cards are on (it zooms
    /// with the card, as one surface), then floating controls (they fade).
    var transitionContent: [UIView] { get }
    /// Holds the cards still (no scroll) while a run measures and lands on one.
    func setTransitionLock(_ locked: Bool)
    /// Leaves the floating controls undrawn until the page has moved, as the run starts from the
    /// page: they are clear then, and drawing them held the first frame up.
    func setControlsHeld(_ held: Bool)
    /// The cards' title rows, 0...1.
    func setHeaderFade(_ fade: CGFloat)
    /// The blurred backdrop behind the cards, 0...1.
    func setBackdropFade(_ fade: CGFloat)
    /// The card's shadow, 0...1, as the page lands.
    func setTransitionShadowFade(_ fade: CGFloat, for id: UUID)
    /// The run is over: the card's shadow back at rest.
    func endTransitionShadowFade(for id: UUID)
    /// Stops in-flight fades where they show, so the values set after are final.
    func stopTransitionFades()
    /// Whether cards overlap (the switcher's cascade), so the run holds the later ones above it.
    var transitionStacksCards: Bool { get }
    /// The view the cards are in, when they stack.
    var transitionHost: UIView { get }
    /// A card's width at rest, for how far held cards stand aside.
    var transitionCardWidth: CGFloat { get }
    /// Moves the cards above `id`'s into `clip` for the run.
    func holdLaterCards(above id: UUID, in clip: UIView) -> [UIView]
    /// The held cards go back.
    func returnHeldCards()
}
#endif
