#if canImport(UIKit)
import DesignSystem
import os
import PerfSignposts
import UIKit

/// The custom snapshot animator between a page and its card (docs/plan.md, section 5: "Open tab
/// gallery" and "Open tab"). Not the system `.zoom` transition: tabs are re-parented web views,
/// not pushed view controllers.
///
/// The shell puts the gallery's view in `container` (laid out at its final size) with the page
/// above it, hides the live page, and hands over a snapshot of it. The transition moves that
/// snapshot between the page's frame and the card's preview frame with the gallery spring, and
/// calls `completion` with where it ended. At `.page` the shell swaps the live web view back in.
///
/// The snapshot rides in the gallery's scroll view, sorted just above its own card, so the
/// stacking order is the resting one for the whole run: later cards stand aside while the page
/// is large and slide back over it as it lands, instead of being drawn under the page and
/// popping over it at the end (docs/research/switcher-open-motion.md). The card itself (its
/// preview, shadow and edge) stays under the page throughout. Transforms, alpha and a few layer
/// values only, set once per run inside the spring; nothing lays out mid-flight.
///
/// Every run is interruptible: `reverse()` (or a tap on the moving page) retargets from where the
/// snapshot is on screen and keeps its velocity. `update(progress:)` and `finish(at:)` let a
/// gesture drive it (swipe up from the bar). Under Reduce Motion it is a 0.2 s crossfade.
@MainActor
public final class TabGalleryTransition {
    public enum End: Equatable, Sendable {
        case page
        case gallery
    }

    public let tabID: UUID
    /// Where the transition is heading now.
    public private(set) var destination: End
    public private(set) var isFinished = false

    private let gallery: TabGalleryViewController
    private let container: UIView
    private let snapshot: UIView
    private let pageFrame: CGRect
    /// How much of the page's top a floating bar covers: the card's thumbnail leaves it out, so
    /// the moving page slides it up and out of the card over the way.
    private let contentTop: CGFloat
    private var cardFrame: CGRect
    private let wrapper = GalleryStandInView()
    /// Where the moving page lives: the gallery's scroll view (sorted among the cards), or the
    /// container under Reduce Motion.
    private let host: UIView
    private let crossfades: Bool
    /// The page rides in the cards' scroll view (the cascade, where cards overlap and the
    /// stacking order matters); in the grid, whose cards never overlap, and under Reduce Motion it
    /// moves over the gallery in the container, in screen points.
    private let ridesInStack: Bool
    /// The card preview's edge (the grid's selection ring, the dark hairline): the page draws it
    /// as it lands.
    private let edgeWidth: CGFloat
    /// How far the cards later than this one stand aside at the page end (scroll view points).
    private var pushDistance: CGFloat = 0
    /// The card's preview in the host's coordinates: the moving page's frame there for the whole
    /// run (zoomed with the stack).
    private var cardInHost: CGRect = .zero
    private let completion: (End) -> Void
    private var generation = 0
    private let signpostName: StaticString
    private let signpostState: OSSignpostIntervalState
    private var signpostEnded = false
    /// Samples the moving page each frame while a spring runs, to end the signpost interval when
    /// the motion has visibly settled (`visualSettle`) rather than at the spring's long tail.
    private var settleWatch: CADisplayLink?
    /// The page's frame on screen at the last settle sample.
    private var lastShown: CGRect?
    /// Where a finger has moved the page off its path (`track(translation:)`); springs back to
    /// zero when the transition runs to an end.
    private var offset: CGPoint = .zero
    private var lastProgress: CGFloat = 0

    /// - Parameters:
    ///   - container: the view both the gallery and the page sit in; the snapshot moves in it.
    ///   - snapshot: a picture of the page, sized like `pageFrame`.
    ///   - pageFrame: the page's frame in `container`.
    ///   - start: where it starts; it heads to the other end.
    public init(
        tabID: UUID, gallery: TabGalleryViewController, container: UIView, snapshot: UIView,
        pageFrame: CGRect, contentTop: CGFloat = 0, from start: End, interval: OSSignpostIntervalState? = nil,
        completion: @escaping (End) -> Void
    ) {
        self.contentTop = max(0, contentTop)
        self.tabID = tabID
        self.gallery = gallery
        self.container = container
        self.snapshot = snapshot
        self.pageFrame = pageFrame
        self.completion = completion
        destination = start == .page ? .gallery : .page
        signpostName = start == .page ? Signposts.galleryShow : Signposts.galleryOpenTab
        // The shell may have begun the interval already, at the tap, so the gallery's set-up
        // before the first frame is inside it.
        signpostState = interval ?? Signposts.signposter.beginInterval(signpostName)

        gallery.prepareForTransition(to: tabID, revealFully: start == .page)
        cardFrame = gallery.thumbnailFrame(for: tabID, in: container)
            ?? CGRect(x: pageFrame.midX - 1, y: pageFrame.midY - 1, width: 2, height: 2)
        // The card stays as it is under the moving page (its preview, shadow and edge), so
        // nothing about it appears or vanishes in one frame when the page lands or leaves.
        gallery.setThumbnailHidden(for: nil)
        let border = gallery.thumbnailBorder(for: tabID)
        edgeWidth = border.width
        crossfades = Motion.prefersCrossfade
        // In the cascade the page rides among the cards, sorted just above its own card: later
        // tabs, which lie on top of it at rest, stay on top of it all the way
        // (docs/research/switcher-open-motion.md). In the grid it moves over the cards, which never
        // overlap; under Reduce Motion it fades over everything in place.
        ridesInStack = !crossfades && gallery.transitionStacksCards
        host = ridesInStack ? gallery.transitionHost : container

        wrapper.clipsToBounds = true
        wrapper.layer.cornerCurve = .continuous
        wrapper.layer.borderColor = border.color ?? Palette.accent.cgColor
        wrapper.backgroundColor = Palette.surface
        // The page keeps the page's appearance inside the gallery's always-dark views: its paper
        // is the page's paper, not a dark band.
        wrapper.overrideUserInterfaceStyle = container.traitCollection.userInterfaceStyle
        wrapper.accessibilityElementsHidden = true
        snapshot.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        snapshot.bounds = CGRect(origin: .zero, size: pageFrame.size)
        wrapper.addSubview(snapshot)
        if ridesInStack { wrapper.layer.zPosition = gallery.transitionStandInZ(for: tabID) }
        host.addSubview(wrapper)
        wrapper.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        if ridesInStack {
            // The card's preview in the stack's own units (the stack is not zoomed yet).
            cardInHost = hostRect(cardFrame, zoom: .identity)
            // How far the later cards stand aside at full size: clear of the page's right edge.
            let full = zoomTransform(for: gallery.transitionHost, progress: 0)
            let page = hostRect(pageFrame, zoom: full)
            pushDistance = gallery.transitionPushDistance(for: tabID, rightEdge: page.maxX)
        }

        if crossfades {
            apply(progress: 1 - progress(of: start), crossfade: true)
        } else {
            apply(progress: progress(of: start), crossfade: false)
        }
    }

    /// Animates to the current destination.
    public func run() {
        animate(to: destination)
    }

    /// Turns around mid-flight, from where it is on screen.
    public func reverse() {
        guard !isFinished else { return }
        animate(to: destination == .page ? .gallery : .page)
    }

    /// Follows a gesture: 0 is the page, 1 is the card.
    public func update(progress: CGFloat) {
        guard !isFinished, !crossfades else { return }
        generation += 1
        let clamped = min(max(progress, -0.1), 1.1)
        lastProgress = clamped
        UIView.animate(Motion.tracking) { self.apply(progress: clamped, crossfade: false) }
    }

    /// Ends a gesture-driven run: springs to `end` with the gesture's velocity.
    public func finish(at end: End) {
        animate(to: end)
    }

    /// Follows a finger that drags the page up from the bar, the way the home-indicator swipe
    /// pulls an app into the app switcher: the page shrinks with the distance travelled, its
    /// bottom edge stays under the finger, it moves sideways with the finger, and the other cards
    /// slide in around it. `translation` is the finger's, in points, negative upward.
    /// - Returns: the progress shown, 0 (the page) to 1 (the card), for chrome that fades along.
    @discardableResult
    public func track(translation: CGPoint) -> CGFloat {
        guard !isFinished else { return progress(of: destination) }
        let progress = SwitcherSwipe.progress(translationY: translation.y, pageHeight: pageFrame.height)
        // Kept under Reduce Motion too: nothing moves, but the release still decides from it.
        lastProgress = progress
        guard !crossfades else { return progress }
        generation += 1
        // The bottom edge moves with the finger's travel, from where it shows at full size (in the
        // cascade the page is its card zoomed, so its bottom is the page's less the strip the
        // thumbnail leaves out): no jump on the first move. Sideways 1:1.
        let start = ridesInStack ? pageFrame.minY + cardFrame.height * pageFrame.width / max(1, cardFrame.width) : pageFrame.maxY
        let bottom = lerp(start, cardFrame.maxY, progress)
        var offset = CGPoint(x: translation.x, y: start + min(0, translation.y) - bottom)
        // The page's top stays out of the status bar: past the page's own top edge it resists
        // like a rubber band, so the page's heading never slides under the clock and the island.
        let top = lerp(pageFrame.minY, cardFrame.minY, progress) + offset.y
        if top < pageFrame.minY {
            let overshoot = pageFrame.minY - top
            offset.y += overshoot - Self.rubberBand(overshoot, limit: Self.topOvershoot)
        }
        UIView.animate(Motion.tracking) {
            self.offset = offset
            self.apply(progress: progress, crossfade: false)
        }
        return progress
    }

    /// Ends a `track(translation:)` run. The release is projected the way a scroll view would
    /// carry it: past `SwitcherSwipe.commit` of the way, or any clear flick up, lands in the
    /// gallery; a release moving down, or short of the mark, goes back to the page. The spring
    /// continues from the finger's own motion.
    /// - Returns: where it is heading.
    @discardableResult
    public func release(velocity: CGPoint) -> End {
        let end: End = SwitcherSwipe.opensGallery(
            progress: lastProgress, velocityY: velocity.y, pageHeight: pageFrame.height
        ) ? .gallery : .page
        animate(to: end)
        return end
    }

    /// Ends at once where it is heading, with no animation (the gallery is going away).
    public func cancel() {
        guard !isFinished else { return }
        generation += 1
        complete(at: destination)
    }

    // MARK: Private

    @objc private func tapped() {
        reverse()
    }

    private func progress(of end: End) -> CGFloat {
        end == .page ? 0 : 1
    }

    private func animate(to end: End) {
        guard !isFinished else { return }
        destination = end
        generation += 1
        let current = generation
        let finish: () -> Void = { [weak self] in
            guard let self, generation == current else { return }
            complete(at: end)
        }
        if crossfades {
            // Nothing moves: the page fades over or off the gallery.
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0,
                options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState],
                animations: { self.apply(progress: self.progress(of: end) == 0 ? 1 : 0, crossfade: true) },
                completion: { _ in finish() }
            )
        } else {
            animateRing(toward: end)
            lastProgress = progress(of: end)
            UIView.animate(Motion.galleryZoom, changes: {
                self.offset = .zero
                self.apply(progress: self.progress(of: end), crossfade: false, setsRing: false)
            }, completion: finish)
            // Both ways the run ends when the motion is visibly over (`gallery.show`,
            // `gallery.openTab`), not when Core Animation finishes the spring's sub-point tail.
            watchSettle()
        }
    }

    // MARK: Signpost

    /// Watches the page each frame until it is visibly at rest (`Signposts.visualSettle`), then
    /// ends the run there: the spring would creep over that last half point for several hundred
    /// milliseconds more before Core Animation calls it finished, with the live page (or the
    /// gallery's touches) waiting on it.
    private func watchSettle() {
        lastShown = nil
        guard !signpostEnded, settleWatch == nil else { return }
        let link = CADisplayLink(target: SettleWatchTarget(self), selector: #selector(SettleWatchTarget.tick))
        // Sampled at the rate the zoom runs at: a 60 Hz sample would see the rest up to a frame late.
        link.preferredFrameRateRange = SpringDriver.frameRateRange
        link.add(to: .main, forMode: .common)
        settleWatch = link
    }

    /// One frame of the running spring: ends the interval once the page on screen is at rest.
    /// The page's frame is in its host's units and the host zooms too, so both are read.
    fileprivate func settleTick() {
        guard let shown = shownFrame(presentation: true), let target = shownFrame(presentation: false) else { return }
        defer { lastShown = shown }
        guard let last = lastShown else { return }
        let settle = CGFloat(Signposts.visualSettle)
        if Self.distance(shown, target) <= settle, Self.distance(shown, last) <= settle {
            landAtRest()
        }
    }

    /// The moving page's frame in its host's superview: on screen as drawn (`presentation`) or
    /// where it is heading.
    private func shownFrame(presentation: Bool) -> CGRect? {
        guard let layer = presentation ? wrapper.layer.presentation() : wrapper.layer else { return nil }
        guard ridesInStack else { return layer.frame }
        guard let hostLayer = presentation ? host.layer.presentation() : host.layer else { return nil }
        return Self.map(layer.frame, through: hostLayer)
    }

    /// `rect`, in `layer`'s own coordinates, in its superlayer's (anchor in the middle, scale and
    /// translation only).
    static func map(_ rect: CGRect, through layer: CALayer) -> CGRect {
        let transform = layer.affineTransform()
        let bounds = layer.bounds
        let origin = CGPoint(x: rect.minX - bounds.midX, y: rect.minY - bounds.midY).applying(transform)
        return CGRect(
            x: layer.position.x + origin.x, y: layer.position.y + origin.y,
            width: rect.width * transform.a, height: rect.height * transform.d
        )
    }

    /// The motion is visibly over: what is left of the spring is under half a point, so the
    /// layers stop at their model values (a jump the eye cannot see) and the run ends now. The
    /// spring's own completion, later, is ignored.
    private func landAtRest() {
        guard !isFinished else { return endSignpost() }
        generation += 1
        complete(at: destination)
    }

    /// The largest gap between two frames' matching edges.
    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
    }

    private func endSignpost() {
        settleWatch?.invalidate()
        settleWatch = nil
        guard !signpostEnded else { return }
        signpostEnded = true
        Signposts.signposter.endInterval(signpostName, signpostState)
    }

    /// Lays everything out for `progress` (0 = page, 1 = card). Under Reduce Motion `progress`
    /// is the page's opacity instead, and nothing moves.
    private func apply(progress: CGFloat, crossfade: Bool, setsRing: Bool = true) {
        let content = gallery.transitionContent
        if crossfade {
            setFrame(pageFrame, progress: 0)
            wrapper.layer.cornerRadius = 0
            wrapper.layer.borderWidth = 0
            wrapper.alpha = progress
            for view in content { view.transform = .identity; view.alpha = 1 }
            // The card shows under the fading page, so there is no gap.
            gallery.setThumbnailHidden(for: nil)
            gallery.setHeaderFade(1)
            gallery.setBackdropFade(1)
            return
        }
        // The other cards move with the finger too: the stack is one surface.
        let cards = gallery.transitionHost
        let zoom = zoomTransform(for: cards, progress: progress)
            .concatenating(CGAffineTransform(translationX: offset.x, y: offset.y))
        cards.transform = zoom
        cards.alpha = 1
        let scale: CGFloat
        if ridesInStack {
            // The page is its card's rectangle in the zooming stack, the same at every progress:
            // it moves on the stack's one spring, exactly over its card, and is at rest when the
            // stack is. Zoomed to full width the card is the page less the strip its thumbnail
            // leaves out; the live page under the gallery shows that strip.
            scale = max(zoom.a, 0.0001)
            setFrame(cardInHost, progress: progress)
        } else {
            // In the grid the page moves in screen points over the cards, from its frame to its
            // card's: a card shape clamped for the grid never leaves part of the page behind.
            scale = 1
            setFrame(CGRect(
                x: lerp(pageFrame.minX, cardFrame.minX, progress) + offset.x,
                y: lerp(pageFrame.minY, cardFrame.minY, progress) + offset.y,
                width: max(1, lerp(pageFrame.width, cardFrame.width, progress)),
                height: max(1, lerp(pageFrame.height, cardFrame.height, progress))
            ), progress: progress)
        }
        let t = min(max(progress, 0), 1)
        wrapper.layer.cornerRadius = lerp(0, Radius.large, t) / scale
        // The card's edge (the grid's selection ring, the dark hairline) grows in with the zoom,
        // so nothing pops when the real card takes over.
        // Only over the last stretch, so a page on its way to full screen never reads as a tile.
        // A spring would interpolate the width over the whole run, so `animateRing` times it then.
        if setsRing {
            wrapper.layer.removeAnimation(forKey: Self.ringKey)
            wrapper.layer.borderWidth = edgeWidth * max(0, (t - 0.7) / 0.3) / scale
        }
        wrapper.alpha = 1
        // Later cards stand aside while the page is large and slide back over it as it lands
        // (and part for it as it grows): none ever covers the page at full size, and the
        // stacking order never changes.
        gallery.setTransitionPush(pushDistance * (1 - t), above: tabID)
        // The card's shadow comes with the page as it lands.
        gallery.setTransitionShadowFade(t, for: tabID)
        // The gallery's bar comes in over the second half, after the page's bar has faded out over
        // the first third (the shell's `setChromeGalleryProgress`): two sets of controls never
        // share the bottom of the screen.
        for view in content.dropFirst() { view.alpha = min(1, max(0, (progress - 0.5) * 2)) }
        // Titles stay out of the status bar while the cards are zoomed in, or lifted by the finger
        // (a swipe up holds the card high): they fade in over the last part of the way down.
        let zoomFade = min(1, max(0, (progress - 0.6) / 0.4))
        let liftFade = min(1, max(0, 1 + offset.y / Self.liftFadeDistance))
        gallery.setHeaderFade(zoomFade * liftFade)
        // The blurred backdrop comes and goes with the zoom, over the third of the way nearest
        // the page (where the moving page still covers most of what is under it): no dark edge
        // is left beside a page that has landed, and the page under never shows through for long.
        gallery.setBackdropFade(t * 3)
    }

    /// `rect` (in the container) in the host's own coordinates, with the host zoomed by `zoom`.
    private func hostRect(_ rect: CGRect, zoom: CGAffineTransform) -> CGRect {
        guard host !== container, let parent = host.superview else { return rect }
        let shown = container.convert(rect, to: parent)
        let center = host.center
        let bounds = host.bounds
        let scale = max(zoom.a, 0.0001)
        return CGRect(
            x: (shown.minX - center.x - zoom.tx) / scale + bounds.midX,
            y: (shown.minY - center.y - zoom.ty) / scale + bounds.midY,
            width: shown.width / scale, height: shown.height / scale
        )
    }

    private static let ringKey = "selectionRing"
    /// The most a held page's top goes above its resting top (into the status bar), in points.
    private static let topOvershoot: CGFloat = 12

    /// UIScrollView's rubber band: `distance` past an edge shows as at most `limit`.
    static func rubberBand(_ distance: CGFloat, limit: CGFloat) -> CGFloat {
        guard distance > 0, limit > 0 else { return 0 }
        return limit * (1 - 1 / (distance * 0.55 / limit + 1))
    }
    /// Lifted this far above its resting place, a card's title is gone.
    private static let liftFadeDistance: CGFloat = 60

    /// The whole gallery zooms with the card, as the app switcher does: at the page end, the cards
    /// are scaled up around the card so that it covers the page, and its neighbors sit just off
    /// its sides. Every card moves along with the one being opened, so they leave and return as
    /// one surface. Scale and position follow the same interpolation as the moving page, so the
    /// card under it stays exactly beneath it.
    private func zoomTransform(for cards: UIView, progress: CGFloat) -> CGAffineTransform {
        guard cardFrame.width > 1, let parent = cards.superview else { return .identity }
        let full = pageFrame.width / cardFrame.width
        let scale = lerp(full, 1, progress)
        let cardCenter = CGPoint(x: cardFrame.midX, y: cardFrame.midY)
        // Where the card's center is heading on screen at this progress, in the container.
        let target = CGPoint(
            x: lerp(pageFrame.minX + pageFrame.width / 2, cardCenter.x, progress),
            y: lerp(pageFrame.minY + cardFrame.height * full / 2, cardCenter.y, progress)
        )
        // The view scales about its own center.
        let center = parent.convert(cards.center, to: container)
        let dx = target.x - center.x - scale * (cardCenter.x - center.x)
        let dy = target.y - center.y - scale * (cardCenter.y - center.y)
        return CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
    }

    /// The card's edge grows in only as the page lands on its card, and leaves at once when a
    /// card starts growing into its page.
    private func animateRing(toward end: End) {
        let layer = wrapper.layer
        let from = layer.presentation()?.borderWidth ?? layer.borderWidth
        // At the card end the host is not zoomed, so its units are points on screen.
        let to: CGFloat = end == .gallery ? edgeWidth : 0
        let animation = CABasicAnimation(keyPath: "borderWidth")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = end == .gallery ? 0.14 : 0.08
        if end == .gallery {
            animation.beginTime = CACurrentMediaTime() + 0.24
            animation.fillMode = .backwards
        }
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.borderWidth = to
        layer.add(animation, forKey: Self.ringKey)
    }

    /// The snapshot keeps the page's shape, scaled to the wrapper's width and pinned to its top:
    /// a card shows the top of its page. The strip a floating bar covers slides out of the top
    /// with the progress, so the page lands on its card showing what the thumbnail shows.
    private func setFrame(_ frame: CGRect, progress: CGFloat) {
        wrapper.frame = frame
        let scale = pageFrame.width > 0 ? frame.width / pageFrame.width : 1
        snapshot.transform = CGAffineTransform(scaleX: scale, y: scale)
        let t = min(max(progress, 0), 1)
        snapshot.center = CGPoint(x: frame.width / 2, y: -contentTop * scale * t)
    }

    /// Ends the run where it is heading. Whatever is still in flight (the zoom's last fraction
    /// of a point, or a whole spring when the run is cut short) stops at its model value first:
    /// UIKit's springs are additive, and one left running would keep moving the cards after
    /// they were put back.
    private func complete(at end: End) {
        isFinished = true
        wrapper.layer.removeAllAnimations()
        wrapper.removeFromSuperview()
        for view in gallery.transitionContent {
            view.layer.removeAllAnimations()
            view.transform = .identity
            view.alpha = 1
        }
        gallery.endTransitionPush()
        gallery.endTransitionShadowFade(for: tabID)
        gallery.setThumbnailHidden(for: nil)
        gallery.setHeaderFade(1)
        gallery.setBackdropFade(1)
        endSignpost()
        completion(end)
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }
}

/// The page a transition moves between its frame and its card. It rides among the cards in the
/// gallery's scroll view, which lets it take a tap where it is on top.
final class GalleryStandInView: UIView {}

/// The display link's target, holding the transition weakly (a display link retains its target).
@MainActor
private final class SettleWatchTarget: NSObject {
    weak var transition: TabGalleryTransition?

    init(_ transition: TabGalleryTransition) {
        self.transition = transition
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let transition else {
            link.invalidate()
            return
        }
        transition.settleTick()
    }
}
#endif
