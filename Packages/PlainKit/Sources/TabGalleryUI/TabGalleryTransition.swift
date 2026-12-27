#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import SwiftUI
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
/// The stacking order is the resting one for the whole run (docs/research/switcher-open-motion.md):
/// the page moves over its own card and the cards before it, and in the cascade the cards after
/// it (which lie on top of it at rest) are held above the page for the run. They stand aside past
/// the page while it is large and slide back over it as it lands, instead of being drawn under it
/// and jumping over it on the last frame. The card itself (its preview and shadow) stays under
/// the page throughout; its edge is the page's for the run, drawn once. Transforms, alpha and a
/// few layer values only, set once per run step inside the spring; nothing lays out mid-flight.
///
/// Every run is interruptible: `reverse()` (or a tap on the moving page) retargets from where the
/// snapshot is on screen and keeps its velocity. `update(progress:)` and `finish(at:)` let a
/// gesture drive it (swipe up from the bar). Under Reduce Motion it is a 0.2 s crossfade.
///
/// A finger moves it directly: each gesture update sets the page, the cards and the fades to
/// one pose (`SwitcherSwipe.pose`), with no animation between the finger and the page. Its
/// release is three springs on one clock (`SwitcherSettle`) that start at the finger's pace and
/// are set once a frame from the display link, so what shows is always the value last set, in
/// every layer on the same frame (docs/research/tab-gallery-feel.md). A button or a tap runs a
/// Core Animation spring instead: nothing is under a finger, and it starts in the render server.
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

    /// The screen the card lives on: the tab gallery, or (Debug) a conversation (`CardZoomSource`).
    private let gallery: any CardZoomSource
    private let container: UIView
    private let snapshot: UIView
    private let pageFrame: CGRect
    /// How much of the page's top a floating bar covers: the card's thumbnail leaves it out, so
    /// the moving page slides it up and out of the card over the way.
    private let contentTop: CGFloat
    private var cardFrame: CGRect
    private let wrapper = UIView()
    /// Read once: a run never switches between moving and crossfading half way.
    private let crossfades: Bool
    /// The moving page fades into the card over the last stretch (Debug, Messages proofs: a
    /// card's picture is not the page, so the page dissolves into it rather than cutting to it).
    private var fadesIntoCard = false
    /// The card preview's edge (the grid's selection ring, the dark hairline): the page draws it
    /// as it lands.
    private let edgeWidth: CGFloat
    /// The cards later than this one, held above the moving page for the run (the cascade), in a
    /// view that clips them where the gallery clips its cards.
    private var held: [HeldCard] = []
    private var heldClip: UIView?
    private let completion: (End) -> Void
    private var generation = 0
    private let signpostName: StaticString
    private let signpostState: OSSignpostIntervalState
    private var signpostEnded = false
    /// `gallery.showFirstFrame` or `gallery.openTabFirstFrame`, open until the page on screen has
    /// first moved.
    private let firstFrameName: StaticString
    private var firstFrameState: OSSignpostIntervalState?
    /// The page's frame as the run starts, to see its first move.
    private var startShown: CGRect?
    /// A spring is running to an end, so the watch looks for its rest (else only for the first
    /// move, while a finger drives it).
    private var isSettling = false
    /// Samples the moving page each frame while a spring runs, to end the signpost interval when
    /// the motion has visibly settled (`visualSettle`) rather than at the spring's long tail.
    private var settleWatch: CADisplayLink?
    /// The page's frame on screen at the last settle sample.
    private var lastShown: CGRect?
    /// Where a finger has moved the page off its path (`track(translation:)`); springs back to
    /// zero when the transition runs to an end.
    private var offset: CGPoint = .zero
    private var lastProgress: CGFloat = 0
    /// The progress last laid out (`apply`): where a release's springs start.
    private var shownProgress: CGFloat = 0
    /// The finger's last translation (`track`), for the pace the release starts with.
    private var lastTranslation: CGPoint = .zero
    /// When the finger last moved (`track`).
    private var lastTrack: CFTimeInterval = 0
    /// The last `update(progress:)`: when, and how fast the progress was changing.
    private var lastUpdate: (time: CFTimeInterval, progress: CGFloat, rate: CGFloat)?
    /// A finger's release, on its way to an end: sampled and set once a frame (`stepSettle`).
    private var settle: SwitcherSettle?
    /// The page's frame at the settle's last step, for its rest.
    private var lastStep: CGRect?
    /// The time the frame being drawn will show, from the display link's last tick.
    private var frameTime: CFTimeInterval = 0
    /// The progress on screen in every frame of a finger's release (and at its end), for chrome
    /// that follows the page: one value moves the page's bar, as the finger did. Set by the
    /// gesture's owner; nil leaves the chrome to its own animation.
    public var onProgress: ((CGFloat) -> Void)?
    /// A finger moved the page, so its release reports `onProgress` every frame. False under
    /// Reduce Motion (nothing moves) and for a touch that lifted before it moved anything: those
    /// runs report nothing, and the chrome animates itself.
    public var followsFinger: Bool { !crossfades && wasTracked }
    /// A finger drove this run (`update`, `track`): its bars already follow the progress apart.
    private var wasTracked = false
    /// The gallery's bar is fading in on its own delayed spring (a button or a tap heading to the
    /// gallery): the run's end leaves that fade to finish.
    private var controlsArrive = false
    /// The run turned around mid-flight (`reverse()`, a tap on the moving page) and now heads to
    /// the given end. The shell starts its bar's handoff here, with the page, not after it lands.
    /// `staggered`: a button or a tap drives the run, so the bars hand over apart in time.
    public var onReverse: ((_ end: End, _ staggered: Bool) -> Void)?
    /// Set by an owner whose run no finger drives (the phone bar's taught swipe up): a tap on the
    /// moving page goes to it instead of turning the run around, so a tap never opens the
    /// switcher the user did not ask for.
    public var onTapWhileMoving: (() -> Void)?
    /// How the wait for the page's first moved frame ended: true once it moved, false when the
    /// run ended (or crossfades) without the page moving; nil while still waiting.
    private(set) var firstFrameMoved: Bool?

    /// A later card held above the moving page: where it rests, and where it waits beside the
    /// full-size page, both in `heldClip`'s coordinates.
    private struct HeldCard {
        let card: UIView
        let restCenter: CGPoint
        let restTransform: CGAffineTransform
        let asideCenter: CGPoint
        let asideTransform: CGAffineTransform
    }

    /// - Parameters:
    ///   - container: the view both the gallery and the page sit in; the snapshot moves in it.
    ///   - snapshot: a picture of the page, sized like `pageFrame`.
    ///   - pageFrame: the page's frame in `container`.
    ///   - start: where it starts; it heads to the other end.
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

    /// The same zoom from another screen's card (Messages: a conversation's card into a
    /// post's tab, docs/research/messages-proofs.md). `fades`: the page fades instead of moving,
    /// as under Reduce Motion (the card is gone: deleted, or the conversation with it).
    /// `signposts`: the run's interval and its first-frame interval.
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

    /// The moving page's opacity at `progress` when it fades into the card: whole for the first
    /// quarter, then the card's picture comes through as the page shrinks (so a finger dragging
    /// it back sees where it lands), gone just before landing, eased.
    private static func cardFade(_ progress: CGFloat) -> CGFloat {
        let t = min(max((progress - 0.25) / 0.7, 0), 1)
        return 1 - t * t * (3 - 2 * t)
    }

    /// - Parameter crossfades: Reduce Motion's form of the run (tests pass it; the app reads the
    ///   setting).
    /// - Parameter signposts: the run's interval names; nil is the switcher's (`gallery.show` or
    ///   `gallery.openTab`, and their first frames).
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
        // The shell may have begun the interval already, at the tap, so the gallery's set-up
        // before the first frame is inside it.
        signpostState = interval ?? Signposts.signposter.beginInterval(signpostName)
        firstFrameName = signposts?.firstFrame
            ?? (start == .page ? Signposts.galleryShowFirstFrame : Signposts.galleryOpenTabFirstFrame)
        firstFrameState = firstFrameInterval ?? Signposts.signposter.beginInterval(firstFrameName)

        gallery.prepareForTransition(to: tabID, revealFully: start == .page)
        cardFrame = gallery.thumbnailFrame(for: tabID, in: container)
            ?? CGRect(x: pageFrame.midX - 1, y: pageFrame.midY - 1, width: 2, height: 2)
        // The card stays under the moving page (its preview and shadow), so nothing about it
        // appears or vanishes in one frame when the page lands or leaves.
        gallery.setThumbnailHidden(for: nil)
        let border = gallery.thumbnailBorder(for: tabID)
        edgeWidth = border.width
        self.crossfades = crossfades
        // The card's edge lies exactly under the moving page's edge: drawn by both, it showed
        // through the page's antialiased edge by a sliver that changed with every move of the
        // finger (a border flickering in and out). The page owns the edge for the run (`apply`),
        // and the card takes it back as the page leaves (`complete`). A crossfade moves nothing:
        // the card keeps its own.
        if !crossfades { gallery.setTransitionEdgeHidden(for: tabID) }

        wrapper.clipsToBounds = true
        wrapper.layer.cornerCurve = .continuous
        wrapper.layer.borderColor = border.color ?? Palette.accent.resolvedColor(with: container.traitCollection).cgColor
        wrapper.backgroundColor = Palette.surface
        // The page keeps the page's appearance over the gallery's always-dark views: its paper is
        // the page's paper.
        wrapper.overrideUserInterfaceStyle = container.traitCollection.userInterfaceStyle
        wrapper.accessibilityElementsHidden = true
        snapshot.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        snapshot.bounds = CGRect(origin: .zero, size: pageFrame.size)
        // Full size for the whole run: the page's one scale is the wrapper's (`setFrame`).
        snapshot.transform = .identity
        wrapper.addSubview(snapshot)
        container.addSubview(wrapper)
        wrapper.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        if !crossfades {
            // The cards hold still under the page: no scroll while it runs.
            gallery.setTransitionLock(true)
            if start == .page { gallery.setControlsHeld(true) }
            holdLaterCards()
        }

        if crossfades {
            apply(progress: 1 - progress(of: start), crossfade: true)
            // Nothing moves under Reduce Motion: no first frame to wait for.
            endFirstFrame(moved: false)
        } else {
            apply(progress: progress(of: start), crossfade: false)
            startShown = wrapper.frame
            // From now on: the first moved frame may come from a finger (`track`), not a spring.
            startWatch()
        }
    }

    /// Animates to the current destination.
    public func run() {
        animate(to: destination)
    }

    /// Puts what moves (the page, the cards held above it) under `sibling`, a view of the same
    /// container: the shell's side pane, which leaves and comes back over the page.
    public func moveBelow(_ sibling: UIView) {
        guard !isFinished, sibling.superview === container else { return }
        container.insertSubview(wrapper, belowSubview: sibling)
        if let heldClip { container.insertSubview(heldClip, belowSubview: sibling) }
    }

    /// Turns around mid-flight, from where it is on screen.
    public func reverse() {
        guard !isFinished else { return }
        let end: End = destination == .page ? .gallery : .page
        animate(to: end)
        onReverse?(end, !wasTracked)
    }

    /// Follows a gesture: 0 is the page, 1 is the card.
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

    /// Ends a gesture-driven run: springs to `end` from the pace the gesture had.
    public func finish(at end: End) {
        var pace = SwitcherSwipe.Pose(progress: 0, offset: .zero)
        // A finger that stopped before lifting hands on no pace.
        if let last = lastUpdate, CACurrentMediaTime() - last.time < Self.paceAge { pace.progress = last.rate }
        animate(to: end, pace: wasTracked ? pace : nil)
    }

    /// An update older than this says nothing about the finger's pace at the release.
    private static let paceAge: CFTimeInterval = 0.1

    /// Follows a finger that drags the page up from the bar, the way the home-indicator swipe
    /// pulls an app into the app switcher: the page shrinks with the distance travelled, its
    /// bottom edge stays under the finger, it moves sideways with the finger, and the other cards
    /// slide in around it. `translation` is the finger's, in points, negative upward.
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
        // The finger has it: no spring between the finger and the page, and none left running.
        settle = nil
        offset = pose.offset
        UIView.performWithoutAnimation { apply(progress: pose.progress, crossfade: false) }
        return pose.progress
    }

    /// Ends a `track(translation:)` run. The release is projected the way a scroll view would
    /// carry it: past `SwitcherSwipe.commit` of the way, or any clear flick up, lands in the
    /// gallery; a release moving down, or short of the mark, goes back to the page. The springs
    /// start at the pace the finger gave the page (`SwitcherSwipe.poseVelocity`).
    /// - Returns: where it is heading.
    @discardableResult
    public func release(velocity: CGPoint) -> End {
        // A finger that rested before lifting has no pace: the recognizer still reports the
        // speed of its last move (measured: a page held half a second left at 320 pt/s).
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

    /// Ends at once at `end`, with no animation, wherever it was heading: a touch takes the
    /// screen from a run no finger drives (the taught swipe up).
    public func land(at end: End) {
        guard !isFinished else { return }
        generation += 1
        destination = end
        complete(at: end)
    }

    /// Ends at once where it is heading, with no animation (the gallery is going away).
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
            // Nothing moves: the page fades over or off the gallery.
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0,
                options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState],
                animations: { self.apply(progress: self.progress(of: end) == 0 ? 1 : 0, crossfade: true) },
                completion: { _ in finish() }
            )
        } else if wasTracked {
            // A finger's release, or a turn-around of one: the pose's springs, set frame by frame.
            lastProgress = progress(of: end)
            startSettle(toward: end, pace: pace)
        } else {
            animateRing(toward: end)
            lastProgress = progress(of: end)
            // A button or a tap hands the bars over apart in time: the gallery's bar leaves before
            // the page's is readable, or arrives once it has gone (`Motion.galleryChromeLeave`,
            // `galleryChromeArrive`). Each opacity has one animation, never two on one value. (A
            // finger moved the bars apart already: `apply` maps them to the progress.)
            let changes = {
                self.offset = .zero
                self.apply(progress: self.progress(of: end), crossfade: false, setsRing: false, setsControls: false, setsBackdrop: end == .gallery)
            }
            // A Core Animation spring, moving from the first frame after the tap
            // (`Motion.galleryZoomSpring`). A reversal mid-flight adds to it from where it shows,
            // as UIKit's springs do.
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
            // The backdrop on its way out has a clock of its own: inside the zoom's spring it
            // faded from the first frame, and the live page read as a gray second copy of its
            // text beside the landing card.
            if end == .page {
                UIView.animate(Motion.galleryBackdropLeave) { self.gallery.setBackdropFade(0) }
            }
            // Both ways the run ends when the motion is visibly over (`gallery.show`,
            // `gallery.openTab`), not when Core Animation finishes the spring's sub-point tail.
            watchSettle()
        }
    }

    // MARK: A finger's release

    /// Starts the pose's springs toward `end` from what is on screen. With no `pace` (a
    /// turn-around mid-flight) they keep the pace they have.
    ///
    /// The springs run on the display's clock: each step sets the pose for the time its frame
    /// shows (`targetTimestamp`), so a late or early callback moves nothing unevenly.
    private func startSettle(toward end: End, pace: SwitcherSwipe.Pose?) {
        let now = CACurrentMediaTime()
        let running = settle.map { (pose: $0.pose(at: settleClock), pace: $0.velocity(at: settleClock)) }
        // A release starts now, or at the last frame's time when that is already past (a display
        // link's callback can run after the frame time it names, as on the simulator: springs
        // started at "now" then stood still for their first frame), but never more than a frame
        // back: after a stall the last frame's time is old, and the springs would jump. A
        // turn-around starts at the time its pose was set for: from "now", the next step would
        // move the page on by part of a frame twice.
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
        // The display link already ran in this turn (before the touch that let go): the frame
        // being drawn shows the springs' first step, not the finger's last place once more.
        if frameTime > settleStep { stepSettle(to: frameTime) }
    }

    /// The springs' time at their last step: where a turn-around reads the pose and its pace.
    private var settleClock: CFTimeInterval = 0
    /// The frame time the springs' last step was set for, on the display's clock.
    private var settleStep: CFTimeInterval = 0
    /// The display's frame length, from the link's last tick (zero before the first).
    private var frameLength: CFTimeInterval = 0

    /// One frame of a finger's release: the pose at `time` (when the frame shows), set at once
    /// in every layer. Ends the run when the page is visibly at rest (`Signposts.visualSettle`).
    private func stepSettle(to time: CFTimeInterval) {
        guard let settle, !isFinished else { return }
        settleStep = time
        var at = time
        #if DEBUG
        // Frame strips (`-PlainAnimationSpeed`): the springs run at that share of their speed.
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

    /// No release takes this long: a run that has not come to rest by then ends where it heads.
    private static let longestSettle: CFTimeInterval = 2

    // MARK: The cards above the page

    /// In the cascade, the cards after this one lie on top of it. For the run they leave the
    /// scroll view for a clip view over the moving page (the same clip as the gallery's cards),
    /// at the same place on screen, so they stay on top of the page the whole way; they go back
    /// at the end, again at the same place. Each moves from beside the full-size page (clear of
    /// its right edge) to where it rests, in screen points, on the zoom's spring.
    private func holdLaterCards() {
        let stack = gallery.transitionHost
        guard gallery.transitionStacksCards, let cardsView = stack.superview else { return }
        let clip = PassThroughView(frame: cardsView.convert(cardsView.bounds, to: container))
        // The clip shares the scroll view's content coordinates (the stack is not zoomed yet), so
        // a held card keeps its center: the zoom's spring, which UIKit runs to its end even past
        // `removeAllAnimations()`, then means the same place in either view and nothing jumps
        // when the card goes back.
        clip.bounds.origin = CGPoint(x: stack.bounds.minX - stack.frame.minX, y: stack.bounds.minY - stack.frame.minY)
        clip.clipsToBounds = true
        // The gallery's traits (always dark, its text cap): a card moved in keeps its appearance,
        // so nothing about it re-renders on the tap's turn or changes while it is held. In the
        // page's appearance every held card re-resolved its colors (`applyColors`) and, in light
        // mode, lost the dark hairline until it went back (motion audit).
        clip.overrideUserInterfaceStyle = gallery.transitionView.overrideUserInterfaceStyle
        clip.maximumContentSizeCategory = gallery.transitionView.maximumContentSizeCategory
        container.addSubview(clip)
        heldClip = clip
        // The stack's zoom at the page end, applied to content points: where each card shows on
        // screen at full size, in the clip's coordinates.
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
            // Clear of the full-size page: the nearest card decides how far they all go.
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

    /// Watches the page each frame until it is visibly at rest (`Signposts.visualSettle`), then
    /// ends the run there: the spring would creep over that last half point for several hundred
    /// milliseconds more before Core Animation calls it finished, with the live page (or the
    /// gallery's touches) waiting on it.
    private func watchSettle() {
        lastShown = nil
        isSettling = true
        startWatch()
    }

    /// Samples the page each frame from here on: its first move, then its rest once a spring runs.
    private func startWatch() {
        guard !signpostEnded, settleWatch == nil else { return }
        let link = CADisplayLink(target: SettleWatchTarget(self), selector: #selector(SettleWatchTarget.tick))
        // Sampled at the rate the zoom runs at: a 60 Hz sample would see the rest up to a frame late.
        link.preferredFrameRateRange = SpringDriver.frameRateRange
        link.add(to: .main, forMode: .common)
        settleWatch = link
    }

    /// One frame of the running spring: ends the interval once the page on screen is at rest.
    fileprivate func settleTick(_ link: CADisplayLink) {
        frameTime = link.targetTimestamp
        frameLength = link.targetTimestamp - link.timestamp
        // Before this frame's step: what the last frame showed, read from the presentation layers
        // (an animation on any of them would show here as a page behind what was set).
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
        // A finger's run animates nothing: what shows is what was set, with no layer to copy.
        guard let shown = wasTracked ? wrapper.frame : wrapper.layer.presentation()?.frame else { return }
        if firstFrameState != nil, let startShown, Self.distance(shown, startShown) >= Self.firstMove {
            endFirstFrame()
            gallery.setControlsHeld(false)
        }
        // A finger drives it: nothing more to watch until a spring runs (`watchSettle`). The link
        // keeps ticking (one layer read a frame) rather than pausing: a paused link never reaches
        // its weak target's clean-up if the run is dropped without ending.
        guard isSettling else { return }
        defer { lastShown = shown }
        guard let last = lastShown else { return }
        let settle = CGFloat(Signposts.visualSettle)
        if Self.distance(shown, wrapper.frame) <= settle, Self.distance(shown, last) <= settle {
            landAtRest()
        }
    }

    /// The card's picture under the page as it shows now, in the container (`TransitionTrace`).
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

    /// The motion is visibly over: what is left of the spring is under half a point, so the
    /// layers stop at their model values (a jump the eye cannot see) and the run ends now. The
    /// spring's own completion, later, is ignored.
    private func landAtRest() {
        guard !isFinished else { return endSignpost() }
        generation += 1
        if settle != nil { onProgress?(progress(of: destination)) }
        complete(at: destination, atRest: true)
    }

    /// The largest gap between two frames' matching edges.
    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
    }

    /// The page moved on screen: the dead time before the motion is over. A run that ends (or
    /// fades, under Reduce Motion) without the page moving ends it with "none", so a trace can
    /// leave those out; a moved end has no message, as XCTOSSignpostMetric needs.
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

    /// Lays everything out for `progress` (0 = page, 1 = card). Under Reduce Motion `progress`
    /// is the page's opacity instead, and nothing moves.
    private func apply(progress: CGFloat, crossfade: Bool, setsRing: Bool = true, setsControls: Bool = true, setsBackdrop: Bool = true) {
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
        // The card's edge (the grid's selection ring, the dark hairline) grows in with the zoom,
        // so nothing pops when the real card takes over.
        // Only over the last stretch, so a page on its way to full screen never reads as a tile.
        // A spring would interpolate the width over the whole run, so `animateRing` times it then.
        if setsRing {
            wrapper.layer.removeAnimation(forKey: Self.ringKey)
            wrapper.layer.borderWidth = edgeWidth * max(0, (t - 0.7) / 0.3) / scale
        }
        wrapper.alpha = fadesIntoCard ? Self.cardFade(progress) : 1
        if let cards = content.first {
            // The other cards move with the finger too: the stack is one surface.
            cards.transform = zoomTransform(for: cards, progress: progress)
                .concatenating(CGAffineTransform(translationX: offset.x, y: offset.y))
            cards.alpha = 1
        }
        // The cards held above the page: beside it at full size, at rest over it on the card;
        // the finger moves them with the stack.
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
        // The card's shadow comes with the page as it lands.
        gallery.setTransitionShadowFade(t, for: tabID)
        // The gallery's bar comes in over the second half, after the page's bar has faded out over
        // the first third (the shell's `setChromeGalleryProgress`): two sets of controls never
        // share the bottom of the screen.
        if setsControls { for view in content.dropFirst() { view.alpha = min(1, max(0, (progress - 0.5) * 2)) } }
        // Titles stay out of the status bar while the cards are zoomed in, or lifted by the finger
        // (a swipe up holds the card high): they fade in over the last part of the way down.
        let zoomFade = min(1, max(0, (progress - 0.6) / 0.4))
        let liftFade = min(1, max(0, 1 + offset.y / Self.liftFadeDistance))
        gallery.setHeaderFade(zoomFade * liftFade)
        // The blurred backdrop comes and goes with the zoom, over the third of the way nearest
        // the page (where the moving page still covers most of what is under it): no dark edge
        // is left beside a page that has landed, and the page under never shows through for long.
        // (A tap's way to the page times it apart: `Motion.galleryBackdropLeave`.)
        if setsBackdrop { gallery.setBackdropFade(t * 3) }
    }

    private static let ringKey = "selectionRing"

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

    /// Puts the moving page at `frame` on screen. The snapshot keeps the page's shape, pinned to
    /// the top: a card shows the top of its page. The strip a floating bar covers slides out of
    /// the top with the progress, so the page lands on its card showing what the thumbnail shows.
    ///
    /// One transform scales the wrapper and the snapshot in it together: the wrapper is always the
    /// page's width in its own points, as the snapshot is, and only its height changes there. The
    /// snapshot used to scale apart from the wrapper's frame, and the springs that follow a finger
    /// move a transform and a frame on frames of their own: mid-drag the snapshot fell short of
    /// the wrapper's sides by up to 0.7 pt, so the wrapper's paper showed down one edge as a line
    /// that came and went while the finger moved and stayed put when it stopped.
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

    /// The page's scale at `frame`'s width.
    private func scale(of frame: CGRect) -> CGFloat {
        pageFrame.width > 0 ? max(frame.width, 1) / pageFrame.width : 1
    }

    /// Ends the run where it is heading. Whatever is still in flight (the zoom's last fraction
    /// of a point, or a whole spring when the run is cut short) stops at its end value first.
    /// UIKit runs a spring given as a SwiftUI `Animation` itself, with no Core Animation keys:
    /// `removeAllAnimations()` leaves it heading for its old target and snapping to the model at
    /// its end, which would move the cards after they were put back. Everything the run animates
    /// is stopped where it shows (`stopSpringsWhereShown`), then set to its end value.
    /// - Parameter atRest: the run came to rest on its own (not cut short): the gallery's bar,
    ///   still fading in on its delayed spring, finishes that fade.
    private func complete(at end: End, atRest: Bool = false) {
        isFinished = true
        settle = nil
        wrapper.layer.removeAllAnimations()
        wrapper.removeFromSuperview()
        let heldNow = held.filter { $0.card.superview === heldClip }
        // The gallery's bar still fading in on its delayed spring (a zoom turned back to the
        // switcher can rest before it ends) finishes that fade: it is heading for the end value
        // already, and stopping it here would set it to full in one frame. A run cut short stops
        // everything.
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
        // The held cards go back among the others, where they rest on screen.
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

/// Takes touches only on its subviews (the held cards), so the page under it and the gallery
/// keep theirs.
extension UIView {
    /// Stops any spring moving this view's center, transform or alpha, where it shows now.
    /// UIKit runs a spring given as a SwiftUI `Animation` itself (no Core Animation keys), and
    /// `removeAllAnimations()`, `performWithoutAnimation` or a zero-duration block animation leave
    /// it running toward its old target; a zero-length SwiftUI animation that changes the value
    /// replaces it (measured on the simulator, docs/research/switcher-open-motion.md). Plain sets
    /// after this are final. A view at rest is left as it is.
    func stopSpringsWhereShown() {
        guard let shown = layer.presentation() else { return }
        let center = shown.position, transform = shown.affineTransform(), alpha = CGFloat(shown.opacity)
        // A Core Animation spring (a tapped run's) goes with the layer's animations; a SwiftUI-driven
        // one outlives that and is replaced by the zero-length animation below. Either way the view
        // stays where it shows.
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
        transition.settleTick(link)
    }
}
#endif
