#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import SwiftUI
import UIKit

/// The animator between a page and its card. Not the system `.zoom` transition: tabs are
/// re-parented web views, not pushed view controllers.
///
/// The shell puts the gallery's view in `container` (laid out at its final size) with the page
/// above it, hides the live page and hands over a snapshot of it. The transition moves that
/// snapshot and calls `completion` with where it ended; at `.page` the shell swaps the live web
/// view back in.
///
/// The stacking order is the resting one for the whole run: the page moves over its own card and
/// the cards before it, and the cascade's later cards are held above it, so none jumps over it on
/// the last frame. The card stays under the page; its edge is the page's for the run. Nothing lays
/// out mid-flight.
///
/// Every run is interruptible: `reverse()` retargets from where the snapshot is on screen and keeps
/// its velocity. Under Reduce Motion it is a crossfade.
///
/// A finger sets the page, the cards and the fades to one pose (`SwitcherSwipe.pose`) with no
/// animation between, and its release is three springs on one clock (`SwitcherSettle`) set once a
/// frame, so every layer shows the same value on the same frame. A button or a tap runs a Core
/// Animation spring instead, which starts in the render server.
@MainActor
public final class TabGalleryTransition {
    public enum End: Equatable, Sendable {
        case page
        case gallery
    }

    public let tabID: UUID
    public private(set) var destination: End
    public private(set) var isFinished = false

    /// The tab gallery, or (Debug) a conversation.
    private let gallery: any CardZoomSource
    private let container: UIView
    private let snapshot: UIView
    private let pageFrame: CGRect
    /// How much of the page's top a floating bar covers: the card's thumbnail leaves it out, so the
    /// moving page slides it out of the card over the way.
    private let contentTop: CGFloat
    private var cardFrame: CGRect
    private let wrapper = UIView()
    /// Read once: a run never switches between moving and crossfading half way.
    private let crossfades: Bool
    /// The moving page fades into the card over the last stretch, where a card's picture is not the
    /// page (Debug, Messages proofs).
    private var fadesIntoCard = false
    /// The card preview's edge, which the page draws as it lands.
    private let edgeWidth: CGFloat
    /// The cascade's later cards, held above the moving page in a view that clips them where the
    /// gallery clips its cards.
    private var held: [HeldCard] = []
    private var heldClip: UIView?
    private let completion: (End) -> Void
    private var generation = 0
    private let signpostName: StaticString
    private let signpostState: OSSignpostIntervalState
    private var signpostEnded = false
    /// Open until the page on screen has first moved.
    private let firstFrameName: StaticString
    private var firstFrameState: OSSignpostIntervalState?
    private var startShown: CGRect?
    /// A spring is running to an end, so the watch looks for its rest (else only for the first
    /// move).
    private var isSettling = false
    /// Samples the moving page each frame, to end the run when the motion has visibly settled
    /// (`visualSettle`) rather than at the spring's long tail.
    private var settleWatch: CADisplayLink?
    private var lastShown: CGRect?
    /// How far a finger has moved the page off its path; springs back to zero as the transition
    /// runs to an end.
    private var offset: CGPoint = .zero
    private var lastProgress: CGFloat = 0
    /// The progress last laid out: where a release's springs start.
    private var shownProgress: CGFloat = 0
    private var lastTranslation: CGPoint = .zero
    private var lastTrack: CFTimeInterval = 0
    private var lastUpdate: (time: CFTimeInterval, progress: CGFloat, rate: CGFloat)?
    /// A finger's release, on its way to an end.
    private var settle: SwitcherSettle?
    private var lastStep: CGRect?
    /// The time the frame being drawn will show, from the display link's last tick.
    private var frameTime: CFTimeInterval = 0
    /// The progress on screen in every frame of a finger's release (and at its end), for chrome
    /// that follows the page. Nil leaves the chrome to its own animation.
    public var onProgress: ((CGFloat) -> Void)?
    /// The release reports `onProgress` every frame. False under Reduce Motion and for a touch that
    /// lifted before it moved anything: there the chrome animates itself.
    public var followsFinger: Bool { !crossfades && wasTracked }
    private var wasTracked = false
    /// The gallery's bar is fading in on its own delayed spring: the run's end leaves that fade to
    /// finish.
    private var controlsArrive = false
    /// The run turned around mid-flight. The shell starts its bar's handoff here, with the page.
    /// `staggered`: no finger drives the run, so the bars hand over apart in time.
    public var onReverse: ((_ end: End, _ staggered: Bool) -> Void)?
    /// For a run no finger drives (the phone bar's taught swipe up): a tap on the moving page goes
    /// to the page, so it never opens the switcher the user did not ask for.
    public var onTapWhileMoving: (() -> Void)?
    /// True once the page moved, false when the run ended (or crossfades) without it moving; nil
    /// while still waiting.
    private(set) var firstFrameMoved: Bool?

    /// Where a later card rests, and where it waits beside the full-size page, both in `heldClip`'s
    /// coordinates.
    private struct HeldCard {
        let card: UIView
        let restCenter: CGPoint
        let restTransform: CGAffineTransform
        let asideCenter: CGPoint
        let asideTransform: CGAffineTransform
    }

    /// `container` holds both the gallery and the page. `snapshot` is sized like `pageFrame`, which
    /// is in `container`. The run heads to the end other than `start`.
    public convenience init(
        tabID: UUID, gallery: TabGalleryViewController, container: UIView, snapshot: UIView,
        pageFrame: CGRect, contentTop: CGFloat = 0, from start: End, interval: OSSignpostIntervalState? = nil,
        firstFrameInterval: OSSignpostIntervalState? = nil,
        completion: @escaping (End) -> Void
    ) {
        self.init(
            tabID: tabID, gallery: gallery, container: container, snapshot: snapshot, pageFrame: pageFrame,
            contentTop: contentTop, from: start, interval: interval, firstFrameInterval: firstFrameInterval,
            crossfades: Motion.prefersCrossfade, completion: completion
        )
    }

    /// The same zoom from another screen's card. `fades`: the page fades instead of moving, as
    /// under Reduce Motion (the card is gone).
    public convenience init(
        itemID: UUID, source: any CardZoomSource, container: UIView, snapshot: UIView,
        pageFrame: CGRect, contentTop: CGFloat = 0, from start: End, fades: Bool,
        signposts: (run: StaticString, firstFrame: StaticString), fadesIntoCard: Bool = false,
        interval: OSSignpostIntervalState? = nil, firstFrameInterval: OSSignpostIntervalState? = nil,
        completion: @escaping (End) -> Void
    ) {
        self.init(
            tabID: itemID, gallery: source, container: container, snapshot: snapshot, pageFrame: pageFrame,
            contentTop: contentTop, from: start, interval: interval, firstFrameInterval: firstFrameInterval,
            crossfades: fades || Motion.prefersCrossfade, signposts: signposts, completion: completion
        )
        self.fadesIntoCard = fadesIntoCard
        if fadesIntoCard, !crossfades { wrapper.alpha = Self.cardFade(progress(of: start)) }
    }

    /// The moving page's opacity when it fades into the card: whole for the first quarter, gone
    /// just before landing.
    private static func cardFade(_ progress: CGFloat) -> CGFloat {
        let t = min(max((progress - 0.25) / 0.7, 0), 1)
        return 1 - t * t * (3 - 2 * t)
    }

    /// `signposts`: nil is the switcher's own names.
    init(
        tabID: UUID, gallery: any CardZoomSource, container: UIView, snapshot: UIView,
        pageFrame: CGRect, contentTop: CGFloat = 0, from start: End, interval: OSSignpostIntervalState? = nil,
        firstFrameInterval: OSSignpostIntervalState? = nil, crossfades: Bool,
        signposts: (run: StaticString, firstFrame: StaticString)? = nil,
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
        signpostName = signposts?.run ?? (start == .page ? Signposts.galleryShow : Signposts.galleryOpenTab)
        // The shell may have begun the interval already, at the tap, so the gallery's set-up before
        // the first frame is inside it.
        signpostState = interval ?? Signposts.signposter.beginInterval(signpostName)
        firstFrameName = signposts?.firstFrame
            ?? (start == .page ? Signposts.galleryShowFirstFrame : Signposts.galleryOpenTabFirstFrame)
        firstFrameState = firstFrameInterval ?? Signposts.signposter.beginInterval(firstFrameName)

        gallery.prepareForTransition(to: tabID, revealFully: start == .page)
        cardFrame = gallery.thumbnailFrame(for: tabID, in: container)
            ?? CGRect(x: pageFrame.midX - 1, y: pageFrame.midY - 1, width: 2, height: 2)
        // The card stays under the moving page, so nothing about it appears or vanishes in one
        // frame.
        gallery.setThumbnailHidden(for: nil)
        let border = gallery.thumbnailBorder(for: tabID)
        edgeWidth = border.width
        self.crossfades = crossfades
        // Drawn by both, the card's edge shows through the page's antialiased edge as a flickering
        // border:
        // the page owns it for the run, and the card takes it back in `complete`.
        if !crossfades { gallery.setTransitionEdgeHidden(for: tabID) }

        wrapper.clipsToBounds = true
        wrapper.layer.cornerCurve = .continuous
        wrapper.layer.borderColor = border.color ?? Palette.accent.resolvedColor(with: container.traitCollection).cgColor
        wrapper.backgroundColor = Palette.surface
        // The page keeps its own appearance over the gallery's always-dark views.
        wrapper.overrideUserInterfaceStyle = container.traitCollection.userInterfaceStyle
        wrapper.accessibilityElementsHidden = true
        snapshot.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        snapshot.bounds = CGRect(origin: .zero, size: pageFrame.size)
        // The page's one scale is the wrapper's (`setFrame`).
        snapshot.transform = .identity
        wrapper.addSubview(snapshot)
        container.addSubview(wrapper)
        wrapper.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        if !crossfades {
            gallery.setTransitionLock(true)
            if start == .page { gallery.setControlsHeld(true) }
            holdLaterCards()
        }

        if crossfades {
            apply(progress: 1 - progress(of: start), crossfade: true)
            endFirstFrame(moved: false)
        } else {
            apply(progress: progress(of: start), crossfade: false)
            startShown = wrapper.frame
            // The first moved frame may come from a finger, not a spring.
            startWatch()
        }
    }

    public func run() {
        animate(to: destination)
    }

    /// Puts what moves under `sibling`, a view of the same container: the shell's side pane, which
    /// leaves and comes back over the page.
    public func moveBelow(_ sibling: UIView) {
        guard !isFinished, sibling.superview === container else { return }
        container.insertSubview(wrapper, belowSubview: sibling)
        if let heldClip { container.insertSubview(heldClip, belowSubview: sibling) }
    }

    public func reverse() {
        guard !isFinished else { return }
        let end: End = destination == .page ? .gallery : .page
        animate(to: end)
        onReverse?(end, !wasTracked)
    }

    public func update(progress: CGFloat) {
        guard !isFinished, !crossfades else { return }
        generation += 1
        wasTracked = true
        let clamped = min(max(progress, -0.1), 1.1)
        lastProgress = clamped
        // The pace, for the release: over the last two updates, halfway to the new reading.
        let now = CACurrentMediaTime()
        if let last = lastUpdate, now - last.time > 0.001 {
            let rate = (clamped - last.progress) / CGFloat(now - last.time)
            lastUpdate = (now, clamped, (last.rate + rate) / 2)
        } else if lastUpdate == nil {
            lastUpdate = (now, clamped, 0)
        }
        settle = nil
        UIView.performWithoutAnimation { apply(progress: clamped, crossfade: false) }
    }

    public func finish(at end: End) {
        var pace = SwitcherSwipe.Pose(progress: 0, offset: .zero)
        if let last = lastUpdate, CACurrentMediaTime() - last.time < Self.paceAge { pace.progress = last.rate }
        animate(to: end, pace: wasTracked ? pace : nil)
    }

    /// An update older than this says nothing about the finger's pace at the release.
    private static let paceAge: CFTimeInterval = 0.1

    /// Follows a finger that drags the page up from the bar. `translation` is in points, negative
    /// upward.
    /// - Returns: the progress shown, 0 (the page) to 1 (the card), for chrome that fades along.
    @discardableResult
    public func track(translation: CGPoint) -> CGFloat {
        guard !isFinished else { return progress(of: destination) }
        let began = TransitionTrace.isOn ? CACurrentMediaTime() : 0
        defer { TransitionTrace.touch(translation, began: began) }
        let pose = SwitcherSwipe.pose(
            translation: translation, page: pageFrame, card: cardFrame, topOvershoot: Motion.galleryHeldTopOvershoot
        )
        // Kept under Reduce Motion too: nothing moves, but the release still decides from it.
        lastProgress = pose.progress
        lastTranslation = translation
        lastTrack = CACurrentMediaTime()
        guard !crossfades else { return pose.progress }
        generation += 1
        wasTracked = true
        settle = nil
        offset = pose.offset
        UIView.performWithoutAnimation { apply(progress: pose.progress, crossfade: false) }
        return pose.progress
    }

    /// Ends a `track(translation:)` run where `SwitcherSwipe.opensGallery` says, at the pace the
    /// finger gave the page.
    /// - Returns: where it is heading.
    @discardableResult
    public func release(velocity: CGPoint) -> End {
        // A finger that rested before lifting has no pace: the recognizer still reports the speed
        // of its last move.
        let velocity = lastTrack > 0 && CACurrentMediaTime() - lastTrack > Self.paceAge ? .zero : velocity
        let end: End = SwitcherSwipe.opensGallery(
            progress: lastProgress, velocityY: velocity.y, pageHeight: pageFrame.height
        ) ? .gallery : .page
        let pace = wasTracked ? SwitcherSwipe.poseVelocity(
            translation: lastTranslation, velocity: velocity, page: pageFrame, card: cardFrame,
            topOvershoot: Motion.galleryHeldTopOvershoot
        ) : nil
        animate(to: end, pace: pace)
        return end
    }

    /// Ends at once at `end`, wherever it was heading: a touch takes the screen from a run no
    /// finger drives.
    public func land(at end: End) {
        guard !isFinished else { return }
        generation += 1
        destination = end
        complete(at: end)
    }

    /// Ends at once where it is heading (the gallery is going away).
    public func cancel() {
        guard !isFinished else { return }
        generation += 1
        complete(at: destination)
    }

    // MARK: Private

    @objc private func tapped() {
        if let onTapWhileMoving { return onTapWhileMoving() }
        reverse()
    }

    private func progress(of end: End) -> CGFloat {
        end == .page ? 0 : 1
    }

    /// - Parameter pace: a finger's release: how fast the pose was changing under it.
    private func animate(to end: End, pace: SwitcherSwipe.Pose? = nil) {
        guard !isFinished else { return }
        destination = end
        generation += 1
        let current = generation
        let finish: () -> Void = { [weak self] in
            guard let self, generation == current else { return }
            complete(at: end, atRest: true)
        }
        if crossfades {
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0,
                options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState],
                animations: { self.apply(progress: self.progress(of: end) == 0 ? 1 : 0, crossfade: true) },
                completion: { _ in finish() }
            )
        } else if wasTracked {
            lastProgress = progress(of: end)
            startSettle(toward: end, pace: pace)
        } else {
            animateRing(toward: end)
            lastProgress = progress(of: end)
            // A button or a tap hands the bars over apart in time: one leaves before the other is
            // readable. Each opacity has one animation, never two on one value.
            let changes = {
                self.offset = .zero
                self.apply(progress: self.progress(of: end), crossfade: false, setsRing: false, setsControls: false, setsBackdrop: end == .gallery)
            }
            // A reversal mid-flight adds to this spring from where it shows, as UIKit's springs do.
            let spring = Motion.galleryZoomSpring
            UIView.animate(
                springDuration: spring.duration, bounce: spring.bounce, initialSpringVelocity: 0, delay: 0,
                options: [.allowUserInteraction, .beginFromCurrentState], animations: changes,
                completion: { _ in finish() }
            )
            controlsArrive = end == .gallery
            let controls = gallery.transitionContent.dropFirst()
            let alpha: CGFloat = end == .page ? 0 : 1
            UIView.animate(end == .page ? Motion.galleryChromeLeave : Motion.galleryChromeArrive) {
                for view in controls { view.alpha = alpha }
            }
            // The backdrop leaves on its own clock: inside the zoom's spring the live page read as
            // a second copy of its text beside the landing card.
            if end == .page {
                UIView.animate(Motion.galleryBackdropLeave) { self.gallery.setBackdropFade(0) }
            }
            // The run ends when the motion is visibly over, not when Core Animation finishes the
            // spring's sub-point tail.
            watchSettle()
        }
    }

    // MARK: A finger's release

    /// Starts the pose's springs toward `end` from what is on screen. With no `pace` (a turn-around
    /// mid-flight) they keep the pace they have.
    ///
    /// They run on the display's clock: each step sets the pose for the time its frame shows
    /// (`targetTimestamp`), so a late or early callback moves nothing unevenly.
    private func startSettle(toward end: End, pace: SwitcherSwipe.Pose?) {
        let now = CACurrentMediaTime()
        let running = settle.map { (pose: $0.pose(at: settleClock), pace: $0.velocity(at: settleClock)) }
        // A release starts now, or at the last frame's time when that is already past: a display
        // link's callback can run after the frame time it names, and springs started at "now" stand
        // still for their first frame. Never more than a frame back, or they would jump after a
        // stall. A turn-around starts at the time its pose was set for, else the page moves on by
        // part of a frame twice.
        let start = running == nil ? max(min(now, frameTime), now - frameLength) : settleStep
        settle = SwitcherSettle(
            spring: Motion.galleryZoomSpring, start: start,
            from: running?.pose ?? SwitcherSwipe.Pose(progress: shownProgress, offset: offset),
            end: progress(of: end),
            velocity: pace ?? running?.pace ?? SwitcherSwipe.Pose(progress: 0, offset: .zero)
        )
        settleStep = start
        settleClock = start
        lastStep = nil
        startWatch()
        // The display link already ran in this turn: the frame being drawn shows the springs' first
        // step, not the finger's last place once more.
        if frameTime > settleStep { stepSettle(to: frameTime) }
    }

    /// The springs' time at their last step: where a turn-around reads the pose and its pace.
    private var settleClock: CFTimeInterval = 0
    /// The frame time the last step was set for, on the display's clock.
    private var settleStep: CFTimeInterval = 0
    /// From the link's last tick (zero before the first).
    private var frameLength: CFTimeInterval = 0

    /// One frame of a finger's release. Ends the run when the page is visibly at rest
    /// (`Signposts.visualSettle`).
    private func stepSettle(to time: CFTimeInterval) {
        guard let settle, !isFinished else { return }
        settleStep = time
        var at = time
        #if DEBUG
        // `-PlainAnimationSpeed`: the springs run at that share of their speed.
        at = settle.start + (time - settle.start) * SpringDriver.debugTimeScale
        #endif
        settleClock = at
        let pose = settle.pose(at: at)
        offset = pose.offset
        UIView.performWithoutAnimation { apply(progress: pose.progress, crossfade: false) }
        onProgress?(pose.progress)
        let frame = wrapper.frame
        defer { lastStep = frame }
        let rest = destination == .page ? pageFrame : cardFrame
        let limit = CGFloat(Signposts.visualSettle)
        if let lastStep, Self.distance(frame, rest) <= limit, Self.distance(frame, lastStep) <= limit {
            landAtRest()
        } else if at - settle.start > Self.longestSettle {
            landAtRest()
        }
    }

    /// A run that has not come to rest by then ends where it heads.
    private static let longestSettle: CFTimeInterval = 2

    // MARK: The cards above the page

    /// For the run, the cascade's later cards leave the scroll view for a clip view over the moving
    /// page, at the same place on screen, and go back at the end. Each moves from beside the
    /// full-size page to where it rests, on the zoom's spring.
    private func holdLaterCards() {
        let stack = gallery.transitionHost
        guard gallery.transitionStacksCards, let cardsView = stack.superview else { return }
        let clip = PassThroughView(frame: cardsView.convert(cardsView.bounds, to: container))
        // The clip shares the scroll view's content coordinates, so a held card keeps its center:
        // the zoom's spring, which UIKit runs to its end even past `removeAllAnimations()`, then
        // means the same place in either view, and nothing jumps when the card goes back.
        clip.bounds.origin = CGPoint(x: stack.bounds.minX - stack.frame.minX, y: stack.bounds.minY - stack.frame.minY)
        clip.clipsToBounds = true
        // The gallery's traits (always dark, its text cap): in the page's appearance every held
        // card resolves its colors again on the tap's turn and, in light mode, loses its hairline
        // until it goes back.
        clip.overrideUserInterfaceStyle = gallery.transitionView.overrideUserInterfaceStyle
        clip.maximumContentSizeCategory = gallery.transitionView.maximumContentSizeCategory
        container.addSubview(clip)
        heldClip = clip
        // The stack's zoom at the page end: where each card shows at full size, in the clip's
        // coordinates.
        let full = zoomTransform(for: stack, progress: 0)
        let stackCenter = stack.center
        let contentMid = CGPoint(x: stack.bounds.midX, y: stack.bounds.midY)
        let pageRight = container.convert(CGPoint(x: pageFrame.maxX, y: 0), to: clip).x
        let scale = pageFrame.width / max(1, cardFrame.width)
        let clearance = gallery.transitionCardWidth * FixedChoices.switcherStandAsideClearance * scale
        var aside: CGFloat = 0
        var cards: [(UIView, CGPoint, CGAffineTransform, CGPoint)] = []
        for card in gallery.holdLaterCards(above: tabID, in: clip) {
            let rest = card.center
            let zoomed = CGPoint(
                x: stackCenter.x + full.a * (rest.x - contentMid.x) + full.tx + clip.bounds.minX,
                y: stackCenter.y + full.d * (rest.y - contentMid.y) + full.ty + clip.bounds.minY
            )
            // The nearest card decides how far they all go, clear of the full-size page.
            let halfWidth = card.bounds.width * card.transform.a * full.a / 2
            aside = max(aside, pageRight + clearance - (zoomed.x - halfWidth))
            cards.append((card, rest, card.transform, zoomed))
        }
        held = cards.map { card, rest, transform, zoomed in
            HeldCard(
                card: card, restCenter: rest, restTransform: transform,
                asideCenter: CGPoint(x: zoomed.x + aside, y: zoomed.y),
                asideTransform: transform.concatenating(CGAffineTransform(scaleX: full.a, y: full.d))
            )
        }
    }

    // MARK: Signpost

    /// Ends the run once the page is visibly at rest: the spring creeps over its last half point
    /// for several hundred milliseconds more, with the live page (or the gallery's touches) waiting
    /// on it.
    private func watchSettle() {
        lastShown = nil
        isSettling = true
        startWatch()
    }

    private func startWatch() {
        guard !signpostEnded, settleWatch == nil else { return }
        let link = CADisplayLink(target: SettleWatchTarget(self), selector: #selector(SettleWatchTarget.tick))
        // Sampled at the rate the zoom runs at: a 60 Hz sample would see the rest up to a frame late.
        link.preferredFrameRateRange = SpringDriver.frameRateRange
        link.add(to: .main, forMode: .common)
        settleWatch = link
    }

    fileprivate func settleTick(_ link: CADisplayLink) {
        frameTime = link.targetTimestamp
        frameLength = link.targetTimestamp - link.timestamp
        // Before this frame's step: what the last frame showed.
        if TransitionTrace.isOn {
            TransitionTrace.frame(
                link: link, settling: isSettling || settle != nil, progress: shownProgress, model: wrapper.frame,
                shown: wrapper.layer.presentation()?.frame ?? wrapper.frame, under: cardShown()
            )
        }
        if settle != nil {
            stepSettle(to: link.targetTimestamp)
            guard !isFinished else { return }
        }
        // A finger's run animates nothing: what shows is what was set.
        guard let shown = wasTracked ? wrapper.frame : wrapper.layer.presentation()?.frame else { return }
        if firstFrameState != nil, let startShown, Self.distance(shown, startShown) >= Self.firstMove {
            endFirstFrame()
            gallery.setControlsHeld(false)
        }
        // The link keeps ticking rather than pausing: a paused link never reaches its weak target's
        // clean-up if the run is dropped without ending.
        guard isSettling else { return }
        defer { lastShown = shown }
        guard let last = lastShown else { return }
        let settle = CGFloat(Signposts.visualSettle)
        if Self.distance(shown, wrapper.frame) <= settle, Self.distance(shown, last) <= settle {
            landAtRest()
        }
    }

    private func cardShown() -> CGRect {
        guard let cards = gallery.transitionContent.first, let parent = cards.superview,
              let shown = cards.layer.presentation()?.affineTransform()
        else { return .null }
        let center = parent.convert(cards.center, to: container)
        return CGRect(
            x: center.x + shown.a * (cardFrame.minX - center.x) + shown.tx,
            y: center.y + shown.d * (cardFrame.minY - center.y) + shown.ty,
            width: cardFrame.width * shown.a, height: cardFrame.height * shown.d
        )
    }

    /// The motion is visibly over: the layers stop at their model values, a jump the eye cannot
    /// see. The
    /// spring's own completion, later, is ignored.
    private func landAtRest() {
        guard !isFinished else { return endSignpost() }
        generation += 1
        if settle != nil { onProgress?(progress(of: destination)) }
        complete(at: destination, atRest: true)
    }

    /// The largest gap between matching edges.
    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
    }

    /// A run that ends (or fades, under Reduce Motion) without the page moving ends with "none", so
    /// a trace can leave it out; a moved end has no message, as XCTOSSignpostMetric needs.
    private func endFirstFrame(moved: Bool = true) {
        guard let state = firstFrameState else { return }
        firstFrameState = nil
        firstFrameMoved = moved
        if moved {
            Signposts.signposter.endInterval(firstFrameName, state)
        } else {
            Signposts.signposter.endInterval(firstFrameName, state, "none")
        }
    }

    /// The least move that counts as the motion's first frame, in points.
    private static let firstMove: CGFloat = 0.25

    private func endSignpost() {
        endFirstFrame(moved: false)
        settleWatch?.invalidate()
        settleWatch = nil
        guard !signpostEnded else { return }
        signpostEnded = true
        Signposts.signposter.endInterval(signpostName, signpostState)
    }

    /// 0 = page, 1 = card. Under Reduce Motion `progress` is the page's opacity instead, and
    /// nothing moves.
    private func apply(progress: CGFloat, crossfade: Bool, setsRing: Bool = true, setsControls: Bool = true, setsBackdrop: Bool = true) {
        let content = gallery.transitionContent
        if crossfade {
            setFrame(pageFrame, progress: 0)
            wrapper.layer.cornerRadius = 0
            wrapper.layer.borderWidth = 0
            wrapper.alpha = progress
            for view in content { view.transform = .identity; view.alpha = 1 }
            gallery.setThumbnailHidden(for: nil)
            gallery.setHeaderFade(1)
            gallery.setBackdropFade(1)
            return
        }
        shownProgress = progress
        let frame = CGRect(
            x: lerp(pageFrame.minX, cardFrame.minX, progress) + offset.x,
            y: lerp(pageFrame.minY, cardFrame.minY, progress) + offset.y,
            width: max(1, lerp(pageFrame.width, cardFrame.width, progress)),
            height: max(1, lerp(pageFrame.height, cardFrame.height, progress))
        )
        let scale = setFrame(frame, progress: progress)
        let t = min(max(progress, 0), 1)
        // The wrapper's own lengths are drawn at its scale: divided by it, they show as given.
        wrapper.layer.cornerRadius = lerp(0, Radius.large, t) / scale
        // Only over the last stretch, so a page on its way to full screen never reads as a tile. A
        // spring would interpolate the width over the whole run, so `animateRing` times it then.
        if setsRing {
            wrapper.layer.removeAnimation(forKey: Self.ringKey)
            wrapper.layer.borderWidth = edgeWidth * max(0, (t - 0.7) / 0.3) / scale
        }
        wrapper.alpha = fadesIntoCard ? Self.cardFade(progress) : 1
        if let cards = content.first {
            cards.transform = zoomTransform(for: cards, progress: progress)
                .concatenating(CGAffineTransform(translationX: offset.x, y: offset.y))
            cards.alpha = 1
        }
        // A card whose tab left the list mid-run went back to the gallery: it is not moved here.
        for card in held where card.card.superview === heldClip {
            card.card.center = CGPoint(
                x: lerp(card.asideCenter.x, card.restCenter.x, progress) + offset.x,
                y: lerp(card.asideCenter.y, card.restCenter.y, progress) + offset.y
            )
            card.card.transform = CGAffineTransform(
                a: lerp(card.asideTransform.a, card.restTransform.a, progress), b: 0, c: 0,
                d: lerp(card.asideTransform.d, card.restTransform.d, progress), tx: 0, ty: 0
            )
        }
        gallery.setTransitionShadowFade(t, for: tabID)
        // Over the second half, after the page's bar has faded out: two sets of controls never
        // share the bottom of the screen.
        if setsControls { for view in content.dropFirst() { view.alpha = min(1, max(0, (progress - 0.5) * 2)) } }
        // Titles stay out of the status bar while the cards are zoomed in or lifted.
        let zoomFade = min(1, max(0, (progress - 0.6) / 0.4))
        let liftFade = min(1, max(0, 1 + offset.y / Self.liftFadeDistance))
        gallery.setHeaderFade(zoomFade * liftFade)
        // Over the third of the way nearest the page: no dark edge is left beside a page that has
        // landed, and the page under never shows through for long.
        if setsBackdrop { gallery.setBackdropFade(t * 3) }
    }

    private static let ringKey = "selectionRing"

    /// Lifted this far above its resting place, a card's title is gone.
    private static let liftFadeDistance: CGFloat = 60

    /// The whole gallery zooms with the card: at the page end the cards are scaled up around it so
    /// that it covers the page. Scale and position follow the same interpolation as the moving
    /// page, so the card stays exactly beneath it.
    private func zoomTransform(for cards: UIView, progress: CGFloat) -> CGAffineTransform {
        guard cardFrame.width > 1, let parent = cards.superview else { return .identity }
        let full = pageFrame.width / cardFrame.width
        let scale = lerp(full, 1, progress)
        let cardCenter = CGPoint(x: cardFrame.midX, y: cardFrame.midY)
        let target = CGPoint(
            x: lerp(pageFrame.minX + pageFrame.width / 2, cardCenter.x, progress),
            y: lerp(pageFrame.minY + cardFrame.height * full / 2, cardCenter.y, progress)
        )
        let center = parent.convert(cards.center, to: container)
        let dx = target.x - center.x - scale * (cardCenter.x - center.x)
        let dy = target.y - center.y - scale * (cardCenter.y - center.y)
        return CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
    }

    /// The edge grows in only as the page lands on its card, and leaves at once when a card starts
    /// growing into its page.
    private func animateRing(toward end: End) {
        let layer = wrapper.layer
        let from = layer.presentation()?.borderWidth ?? layer.borderWidth
        // In the wrapper's own points, at the card's scale.
        let to: CGFloat = end == .gallery ? edgeWidth / scale(of: cardFrame) : 0
        let animation = CABasicAnimation(keyPath: "borderWidth")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = end == .gallery ? Motion.galleryEdgeIn : Motion.galleryEdgeOut
        if end == .gallery {
            animation.beginTime = CACurrentMediaTime() + Motion.galleryEdgeDelay
            animation.fillMode = .backwards
        }
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.borderWidth = to
        layer.add(animation, forKey: Self.ringKey)
    }

    /// Puts the moving page at `frame` on screen, pinned to the top. The strip a floating bar
    /// covers slides out of the top with the progress, so the page lands showing what the thumbnail
    /// shows.
    ///
    /// One transform scales the wrapper and the snapshot together: springs move a transform and a
    /// frame on frames of their own, and a snapshot scaled apart shows the wrapper's paper as a
    /// line down one edge.
    /// - Returns: the scale.
    @discardableResult
    private func setFrame(_ frame: CGRect, progress: CGFloat) -> CGFloat {
        let scale = self.scale(of: frame)
        wrapper.transform = CGAffineTransform(scaleX: scale, y: scale)
        wrapper.bounds = CGRect(x: 0, y: 0, width: pageFrame.width, height: frame.height / scale)
        wrapper.center = CGPoint(x: frame.midX, y: frame.midY)
        let t = min(max(progress, 0), 1)
        snapshot.center = CGPoint(x: pageFrame.width / 2, y: -contentTop * t)
        return scale
    }

    private func scale(of frame: CGRect) -> CGFloat {
        pageFrame.width > 0 ? max(frame.width, 1) / pageFrame.width : 1
    }

    /// Ends the run where it is heading. UIKit runs a spring given as a SwiftUI `Animation` itself,
    /// with no Core Animation keys, and `removeAllAnimations()` leaves it heading for its old
    /// target; so everything is stopped where it shows (`stopSpringsWhereShown`), then set to its
    /// end value.
    /// - Parameter atRest: the run came to rest on its own, so the gallery's bar finishes its
    ///   delayed fade.
    private func complete(at end: End, atRest: Bool = false) {
        isFinished = true
        settle = nil
        wrapper.layer.removeAllAnimations()
        wrapper.removeFromSuperview()
        let heldNow = held.filter { $0.card.superview === heldClip }
        // The gallery's bar still fading in is heading for the end value already; stopping it here
        // would set it to full in one frame. A run cut short stops everything.
        let content = gallery.transitionContent
        let stopped = atRest && controlsArrive && end == .gallery ? Array(content.prefix(1)) : content
        for view in stopped { view.stopSpringsWhereShown() }
        for card in heldNow { card.card.stopSpringsWhereShown() }
        gallery.stopTransitionFades()
        for view in stopped {
            view.transform = .identity
            view.alpha = 1
        }
        for card in heldNow {
            card.card.center = card.restCenter
            card.card.transform = card.restTransform
        }
        gallery.endTransitionShadowFade(for: tabID)
        gallery.setHeaderFade(1)
        gallery.setBackdropFade(1)
        gallery.returnHeldCards()
        held = []
        heldClip?.removeFromSuperview()
        heldClip = nil
        gallery.setControlsHeld(false)
        gallery.setTransitionLock(false)
        gallery.setThumbnailHidden(for: nil)
        // In the same frame the page leaves: at the gallery it had grown the same edge.
        gallery.setTransitionEdgeHidden(for: nil)
        endSignpost()
        TransitionTrace.end(end == .page ? "page" : "gallery", in: container)
        completion(end)
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }
}

extension UIView {
    /// Stops any spring moving this view's center, transform or alpha, where it shows now. UIKit
    /// runs a spring given as a SwiftUI `Animation` itself, so `removeAllAnimations()`,
    /// `performWithoutAnimation` or a zero-duration block leave it running toward its old target; a
    /// zero-length SwiftUI animation that changes the value replaces it. Plain sets after this are
    /// final.
    func stopSpringsWhereShown() {
        guard let shown = layer.presentation() else { return }
        let center = shown.position, transform = shown.affineTransform(), alpha = CGFloat(shown.opacity)
        // This ends a Core Animation spring; a SwiftUI-driven one outlives it and is replaced
        // below.
        layer.removeAllAnimations()
        guard center != self.center || transform != self.transform || abs(alpha - self.alpha) > 0.0001 else { return }
        UIView.animate(Animation.linear(duration: 0)) {
            self.center = center
            self.transform = transform
            self.alpha = alpha
        }
    }
}

private final class PassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Holds the transition weakly: a display link retains its target.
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
        transition.settleTick(link)
    }
}
#endif
