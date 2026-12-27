#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit

/// The world behind an error page's sentence, and the lost page that flies in it: a handful of layers
/// with pictures made ahead, moved by one display link that lives only while the plane is in the air.
/// At rest nothing here runs.
///
/// It draws and moves; the error page decides what a touch means (`PageStateView`).
public final class LostPageView: UIView {
    public enum Phase { case resting, flying, over }

    public private(set) var phase = Phase.resting
    /// A run that waits: something covers the page, or Plain is not in front. The next tap goes on.
    public private(set) var isPaused = false
    public var score: Int { flight?.score ?? 0 }
    /// A run began or ended.
    public var phaseChanged: ((Phase) -> Void)?
    /// How far the ground has moved since the run began, in points.
    public var groundMoved: ((CGFloat) -> Void)?
    /// Whether something covers the page now. Asked each frame of a run.
    public var isCovered: () -> Bool = { false }

    private var key: LostPagePictures.Key?
    private var still: LostPagePictures.Still?
    private var stillKey: LostPagePictures.Key?
    private var run: LostPagePictures.Run?
    /// From the press to the first frame with the plane off the ground.
    private var takeOff: OSSignpostIntervalState?
    /// The pictures under way; nil once they are there.
    private var making: Task<Void, Never>?

    private var flight: LostPageFlight?
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0
    /// The strips of a new run on a wide page are still to come in.
    private var stripsEnter = false
    private var shownPose: LostPageArt.Pose?

    private let world = CALayer(), dawn = CALayer(), hillHost = CALayer(), stripHost = CALayer(), veil = CAGradientLayer(), groundHost = CALayer()
    private let plane = CALayer()
    private var strips: [(hanging: CALayer, standing: CALayer, kind: Int?)] = []
    private var grounds: [CALayer] = [], hills: [CALayer] = []
    private var hillsPlace: LostPageArt.Hills?
    /// How far the earlier runs went, so a new one goes on from there; the hills stand still with
    /// Reduce Motion.
    private var wentGround: CGFloat = 0, wentHills: CGFloat = 0
    private var hillsDrift = true
    private let scoreLabel = UILabel(), noteLabel = UILabel()

    #if DEBUG
    /// Frame strips, tests and speed runs (`-PlainLostPagePilot <gaps>`): the plane flies itself
    /// through that many gaps, then nobody taps any more.
    var pilotGaps = LostPageView.pilotArgument
    private static let pilotArgument: Int? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainLostPagePilot"), arguments.indices.contains(index + 1) else { return nil }
        return Int(arguments[index + 1])
    }()
    var layerCount: Int { strips.count * 2 + grounds.count + hills.count + 6 }
    var hasPictures: (still: Bool, run: Bool) { (still != nil, run != nil) }
    var isRunning: Bool { link != nil }
    var shownPlane: CGPoint { plane.position }
    #endif

    override public init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.addSublayer(world)
        for part in [dawn, hillHost, stripHost, veil, groundHost] { world.addSublayer(part) }
        dawn.contentsGravity = .resize
        world.opacity = 0
        veil.locations = [0, 0.4, 1]
        for (label, id) in [(scoreLabel, "lostPage.score"), (noteLabel, "lostPage.note")] {
            label.isHidden = true
            label.textAlignment = .center
            label.accessibilityIdentifier = id
            addSubview(label)
        }
        noteLabel.font = .preferredFont(forTextStyle: .subheadline)
        noteLabel.adjustsFontForContentSizeCategory = true
        noteLabel.textColor = Palette.ink
        noteLabel.numberOfLines = 0
        // The plane passes in front of the score, and the strips behind it.
        layer.addSublayer(plane)
        plane.opacity = 0
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self, PrivateLook.self]) { (view: LostPageView, _) in
            view.make()
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: LostPageView, _) in view.layoutLabels() }
        let center = NotificationCenter.default
        // The window's own scene: on iPad another window may stay in front.
        center.addObserver(self, selector: #selector(sceneLeaves(_:)), name: UIScene.willDeactivateNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneLeaves(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(dropSpare), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        making?.cancel()
        link?.invalidate()
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { pause() } else { make() }
    }

    // MARK: The world

    /// Where the world lies; the same again costs nothing.
    public var place: LostPageLayout? {
        didSet {
            guard place != oldValue else { return }
            if let place { flight?.setField(width: place.width, height: place.height, planeX: Double(place.planeX / place.unit)) }
            pause()
            make()
        }
    }

    /// Where the widest of the error page's words ends: no strip of a new run stands under them.
    public var wordsEnd: CGFloat = 0

    /// The top of the page is under the clock, with no bar over it: the strips fade out there.
    public var isUnderClock = false {
        didSet { veil.isHidden = !isUnderClock }
    }

    /// One quiet line under the score.
    public var note: String? {
        didSet {
            guard note != oldValue else { return }
            noteLabel.text = note
            layoutLabels()
        }
    }

    private var look: LostPageArt.Look {
        traitCollection[PrivateLook.self] ? .coal : traitCollection.userInterfaceStyle == .dark ? .night : .day
    }

    /// Makes the pictures this place needs, off the main thread: first what shows at rest, then what
    /// a run adds. The page's own paper shows until then, and the world comes up on it.
    private func make() {
        guard window != nil, let place else { return }
        let next = LostPagePictures.Key(layout: place, look: look, scale: max(1, traitCollection.displayScale))
        guard next != key else { return }
        key = next
        run = nil
        making?.cancel()
        arrange()
        let interval = Signposts.signposter.beginInterval(Signposts.lostPageMake)
        making = Task(priority: .userInitiated) { [weak self] in
            let still = await Self.drawStill(next)
            Signposts.signposter.endInterval(Signposts.lostPageMake, interval)
            guard !Task.isCancelled else { return }
            guard let still else {
                self?.making = nil
                return
            }
            self?.show(still)
            // In the background only what a run needs: made when one starts.
            guard self?.window?.windowScene?.activationState != .background else {
                self?.making = nil
                return
            }
            // Nothing holds the view while its pictures are drawn: an error page that leaves is gone.
            let strips = Signposts.signposter.beginInterval(Signposts.lostPageMakeRun)
            let run = await Self.drawRun(next)
            Signposts.signposter.endInterval(Signposts.lostPageMakeRun, strips)
            self?.take(run, for: next)
        }
    }

    @concurrent private nonisolated static func drawStill(_ key: LostPagePictures.Key) async -> LostPagePictures.Still? {
        Task.isCancelled ? nil : LostPagePictures.Still(key)
    }

    @concurrent private nonisolated static func drawRun(_ key: LostPagePictures.Key) async -> LostPagePictures.Run? {
        Task.isCancelled ? nil : LostPagePictures.Run(key)
    }

    private func take(_ made: LostPagePictures.Run?, for wanted: LostPagePictures.Key) {
        guard !Task.isCancelled, wanted == key else { return }
        making = nil
        guard let made else { return }
        run = made
        shownPose = nil
        // The first strip may be in view by now: it fades in, as at a start.
        let isLate = phase == .flying && !stripsEnter && strips.contains { !$0.hanging.isHidden && $0.hanging.contents == nil }
        for i in strips.indices { strips[i].kind = nil }
        if flight != nil { render() }
        if isLate { stripHost.add(Self.fade(from: 0, to: 1), forKey: "opacity") }
        // For the UI tests: all is drawn.
        accessibilityIdentifier = "lostPage.world"
    }

    private func show(_ still: LostPagePictures.Still) {
        self.still = still
        stillKey = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dawn.contents = still.dawn
        for hill in hills { hill.contents = still.hill }
        for ground in grounds { ground.contents = still.ground }
        if flight == nil || plane.contents == nil { plane.contents = still.plane }
        CATransaction.commit()
        guard world.opacity == 0 else { return }
        for part in [world, plane] {
            part.opacity = 1
            part.add(Self.fade(from: 0, to: 1, over: FixedChoices.lostPageWorldFade), forKey: "shows")
        }
    }

    private static func fade(from: Float, to: Float, over duration: TimeInterval = Motion.crossfadeDuration) -> CABasicAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        return fade
    }

    @objc private func sceneLeaves(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === window?.windowScene else { return }
        if notification.name == UIScene.didEnterBackgroundNotification { dropSpare() } else { pause() }
    }

    /// Not in front, or short of memory: what only a run needs goes, and is made again for the next.
    @objc private func dropSpare() {
        guard phase != .flying else { return }
        // Pictures of a run still under way would come after this; the resting page's are kept.
        if still != nil, stillKey == key {
            making?.cancel()
            making = nil
        }
        run = nil
        for i in strips.indices {
            strips[i].hanging.contents = nil
            strips[i].standing.contents = nil
            strips[i].kind = nil
        }
    }

    /// Everything's place for this layout, the plane on the ground.
    private func arrange() {
        guard let place, let key else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let page = CGRect(origin: .zero, size: place.size)
        for part in [world, dawn, hillHost, stripHost, groundHost] { part.frame = page }
        veil.frame = CGRect(x: 0, y: 0, width: page.width, height: place.ceiling + 88)
        veil.isHidden = !isUnderClock
        let paper = LostPageArt.paper(look)
        veil.colors = [0.96, 0.9, 0].compactMap { paper.copy(alpha: $0) }
        let length = LostPageArt.groundLength, count = Int((page.width / length).rounded(.up)) + 1
        let hillsPlace = LostPageArt.Hills(size: place.size, floor: place.ground)
        self.hillsPlace = hillsPlace
        Self.fill(&grounds, to: count, in: groundHost, with: still?.ground)
        Self.fill(&hills, to: hillsPlace.count, in: hillHost, with: still?.hill)
        plane.bounds.size = LostPageArt.planeSize(half: key.half)
        layoutLabels()
        showScore()
        CATransaction.commit()
        render()
    }

    private static func fill(_ layers: inout [CALayer], to count: Int, in host: CALayer, with picture: CGImage?) {
        while layers.count < count {
            let layer = CALayer()
            layer.contents = picture
            host.addSublayer(layer)
            layers.append(layer)
        }
        while layers.count > count { layers.removeLast().removeFromSuperlayer() }
    }

    private func layoutLabels() {
        guard let place else { return }
        let middle = place.ceiling + (place.size.height < 500 ? 34 : 48)
        // Only as wide as its figures need: it is drawn anew at every gap, in the middle of a run.
        let figures = min(place.size.width, 160)
        scoreLabel.frame = CGRect(x: (place.size.width - figures) / 2, y: middle - 28, width: figures, height: 56)
        let width = max(0, place.size.width - 2 * Spacing.l)
        let height = noteLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        noteLabel.frame = CGRect(x: Spacing.l, y: scoreLabel.frame.maxY, width: width, height: height)
        noteLabel.isHidden = note == nil || phase != .flying
    }

    private func showScore() {
        // The paper's own color round the figures parts them from a strip that passes behind.
        let halo = NSShadow()
        halo.shadowBlurRadius = 5
        halo.shadowColor = UIColor(cgColor: LostPageArt.paper(look))
        halo.shadowOffset = .zero
        scoreLabel.attributedText = NSAttributedString(string: score.formatted(), attributes: [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 44, weight: .bold),
            .foregroundColor: Palette.ink.resolvedColor(with: traitCollection).withAlphaComponent(0.66), .shadow: halo,
        ])
        scoreLabel.isHidden = phase == .resting
    }

    // MARK: A run

    /// The plane takes off. Every run is a new one.
    public func start(seed: UInt64 = .random(in: 1 ... .max)) {
        guard let place, phase != .flying, !isCovered() else { return }
        takeOff = Signposts.signposter.beginInterval(Signposts.lostPageTakeOff)
        (wentGround, wentHills) = (groundWay, hillsWay)
        hillsDrift = !Motion.prefersCrossfade
        flight = LostPageFlight(
            width: place.width, height: place.height, planeX: Double(place.planeX / place.unit),
            firstStrip: place.firstStrip(wordsEnd: wordsEnd), seed: seed
        )
        Signposts.signposter.emitEvent(Signposts.lostPage, "start")
        phase = .flying
        stripHost.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stripHost.opacity = place.isWide ? 0 : 1
        CATransaction.commit()
        // A phone sees the first strip's edge at most. A wide page has several in view at once: they
        // come in as paper does (`enterStrips`), with their pictures.
        stripsEnter = place.isWide
        if !place.isWide { stripHost.add(Self.fade(from: 0, to: 1), forKey: "opacity") }
        if run == nil, making == nil, let key {
            making = Task { [weak self] in
                let run = await Self.drawRun(key)
                self?.take(run, for: key)
            }
        }
        showScore()
        layoutLabels()
        // Made now, not in the frame that passes the first gap.
        Haptic.selection.prepare(in: self)
        phaseChanged?(.flying)
        setRunning(true)
    }

    /// A tap in a run: up it goes. Goes on with a run that waits.
    public func puff() {
        guard phase == .flying else { return }
        if isPaused {
            guard !isCovered() else { return }
            Signposts.signposter.emitEvent(Signposts.lostPage, "resume")
            setRunning(true)
        }
        flight?.puff()
        Signposts.signposter.emitEvent(Signposts.lostPage, "puff")
    }

    @objc public func pause() {
        guard link != nil else { return }
        setRunning(false)
        if phase == .flying {
            isPaused = true
            Signposts.signposter.emitEvent(Signposts.lostPage, "pause")
        } else {
            settle()
        }
    }

    /// Ends the fall at once: the plane lies there.
    private func settle() {
        guard phase == .over else { return }
        while let phase = flight?.phase, phase != .down { _ = flight?.advance(by: LostPageFlight.Rule.longestFrame) }
        render()
    }

    private func setRunning(_ runs: Bool) {
        link?.invalidate()
        link = nil
        isPaused = false
        guard runs else { return }
        let link = CADisplayLink(target: Ticker(self), selector: #selector(Ticker.tick(_:)))
        // The fast screens' own rate, only while the plane is in the air.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        lastFrame = 0
    }

    /// A display link keeps its target: this one keeps the view weakly.
    private final class Ticker: NSObject {
        weak var view: LostPageView?
        init(_ view: LostPageView) { self.view = view }
        @objc func tick(_ link: CADisplayLink) {
            if let view { view.step(to: link.targetTimestamp, frame: link.targetTimestamp - link.timestamp) } else { link.invalidate() }
        }
    }

    /// `frame`: how long one frame is, for the first after a start or a pause: a tap shows in it.
    private func step(to time: CFTimeInterval, frame: CFTimeInterval) {
        if isCovered() { return pause() }
        // Pictures under way (a tap at once, a turn, another paper): the plane is off at once all the
        // same, and the run waits only where a strip not drawn yet is near.
        guard run != nil || making == nil || (still != nil && flight?.isClear == true) else {
            lastFrame = time
            return
        }
        let elapsed = lastFrame == 0 ? frame : time - lastFrame
        lastFrame = time
        advance(by: elapsed)
        if let takeOff, flight?.isOffTheGround == true {
            Signposts.signposter.endInterval(Signposts.lostPageTakeOff, takeOff)
            self.takeOff = nil
        }
    }

    /// One frame of `elapsed` seconds. Tests call it without a screen.
    func advance(by elapsed: Double) {
        #if DEBUG
        if let pilotGaps, let flight, flight.score < pilotGaps, flight.wantsKick { puff() }
        #endif
        guard let events = flight?.advance(by: elapsed) else { return }
        if events.passed > 0 {
            Haptic.selection.play(in: self)
            showScore()
        }
        if events.ended { end() }
        render()
        if flight?.phase == .down { setRunning(false) }
    }

    private func end() {
        Signposts.signposter.emitEvent(Signposts.lostPage, "end")
        Haptic.close.play(in: self)
        phase = .over
        stripsEnter = false
        layoutLabels()
        // The sentence comes back to a clear page.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stripHost.opacity = 0
        CATransaction.commit()
        stripHost.add(Self.fade(from: 1, to: 0), forKey: "opacity")
        phaseChanged?(.over)
    }

    /// How far this run's ground has come, and all the runs' ground and hills.
    private var moved: CGFloat { CGFloat(flight?.travelled ?? 0) * (place?.unit ?? 1) }
    private var groundWay: CGFloat { wentGround + moved }
    private var hillsWay: CGFloat { wentHills + (hillsDrift ? moved * FixedChoices.lostPageHillSpeed : 0) }

    private func render() {
        guard let place else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let length = LostPageArt.groundLength, start = -groundWay.truncatingRemainder(dividingBy: length)
        let depth = place.size.height - place.ground + LostPageArt.groundRise
        for (i, ground) in grounds.enumerated() {
            ground.frame = CGRect(x: start + CGFloat(i) * length, y: place.ground - LostPageArt.groundRise, width: length, height: depth)
        }
        if let hillsPlace {
            let first = hillsPlace.first(moved: hillsWay)
            for (i, hill) in hills.enumerated() {
                hill.frame = CGRect(
                    x: first + CGFloat(i) * hillsPlace.length, y: hillsPlace.top, width: hillsPlace.length, height: hillsPlace.height
                )
            }
        }
        guard let flight else {
            plane.position = place.point(Double(place.planeX / place.unit), LostPageFlight.Rule.liesAt)
            plane.transform = Self.turn(LostPageFlight.Rule.liesTilt)
            if let still { plane.contents = still.plane }
            return
        }
        renderPlane(flight, in: place)
        renderStrips(flight, in: place)
        if stripsEnter, run != nil { enterStrips(in: place) }
        if phase == .flying { groundMoved?(moved) }
    }

    private func renderPlane(_ flight: LostPageFlight, in place: LostPageLayout) {
        // The rule's own place and angle, with nothing between: a kick shows in the next frame.
        plane.position = place.point(flight.planeX, flight.shownY)
        plane.transform = Self.turn(flight.tilt)
        let pose: LostPageArt.Pose = flight.phase != .flying ? .down
            : flight.lift > 0.35 ? .climb : flight.tilt > 0 ? .level : .glide
        if pose != shownPose, let run {
            plane.contents = run.planes[pose.rawValue]
            shownPose = pose
        }
    }

    private func renderStrips(_ flight: LostPageFlight, in place: LostPageLayout) {
        while strips.count < flight.strips.count {
            let pair = (hanging: CALayer(), standing: CALayer(), kind: Int?.none)
            stripHost.addSublayer(pair.hanging)
            stripHost.addSublayer(pair.standing)
            strips.append(pair)
        }
        let margin = LostPageArt.stripMargin, width = LostPageFlight.Rule.stripWidth * place.unit + 2 * margin
        let length = place.ground, size = CGSize(width: width, height: length + margin)
        for (i, pair) in strips.enumerated() {
            guard i < flight.strips.count else {
                pair.hanging.isHidden = true
                pair.standing.isHidden = true
                continue
            }
            let strip = flight.strips[i], x = CGFloat(strip.x) * place.unit - width / 2
            let isAway = x > place.size.width
            pair.hanging.isHidden = isAway
            pair.standing.isHidden = isAway
            guard !isAway else { continue }
            let top = place.point(0, strip.gapY + strip.gap / 2).y, bottom = place.point(0, strip.gapY - strip.gap / 2).y
            pair.hanging.frame = CGRect(origin: CGPoint(x: x, y: top - length), size: size)
            pair.standing.frame = CGRect(origin: CGPoint(x: x, y: bottom - margin), size: size)
            let kind = strip.id % LostPagePictures.Run.kinds
            if let run, pair.kind != kind {
                strips[i].kind = kind
                pair.hanging.contents = run.hanging[kind]
                pair.standing.contents = run.standing[kind]
            }
        }
    }

    /// The strips in view slide in, the hanging ones down from the top and the standing ones up from
    /// behind the ground, the nearest first. With Reduce Motion they are there.
    private func enterStrips(in place: LostPageLayout) {
        stripsEnter = false
        stripHost.opacity = 1
        guard !Motion.prefersCrossfade else { return }
        for (i, pair) in strips.enumerated() where !pair.hanging.isHidden {
            Self.slide(pair.hanging, from: -pair.hanging.frame.maxY, after: i)
            Self.slide(pair.standing, from: place.ground - pair.standing.frame.minY, after: i)
        }
    }

    private static func slide(_ strip: CALayer, from distance: CGFloat, after count: Int) {
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.fromValue = distance
        slide.toValue = 0
        slide.duration = 0.3
        slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
        slide.beginTime = strip.convertTime(CACurrentMediaTime(), from: nil) + Double(count) * 0.04
        slide.fillMode = .backwards
        strip.add(slide, forKey: "enters")
    }

    private static func turn(_ degrees: Double) -> CATransform3D {
        CATransform3DMakeRotation(CGFloat(-degrees * .pi / 180), 0, 0, 1)
    }

    /// Where the plane is, for VoiceOver.
    public var planeFrame: CGRect { plane.frame.insetBy(dx: 0, dy: -4) }
}
#endif
