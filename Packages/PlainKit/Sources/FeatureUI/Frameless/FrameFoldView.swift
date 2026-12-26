#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit

/// The paper frame round the page that opens as the page goes frameless, and closes on the way back
/// (docs/decisions.md, "Frameless: the frame opens").
///
/// Add it once, over the page and under the bars, filling the window. At rest it is hidden and
/// empty: no layer, no thread, no display link, only the paper kept for the next way. It takes no touches and never reads the page.
///
/// One number says where it is, `progress`: 0 the bars, 1 frameless. `move` springs it to an end from
/// where it is drawn and hands every frame's value to the shell, for the bars; `hold` puts it under a
/// finger. Where nothing folds (Reduce Motion, Low Power Mode, a hot phone) `move` is the app's 0.2 s
/// crossfade; where another paper figure is on screen the bars move alone. Paper that is not ready for a
/// way in joins it once it is made: it starts from past the window's edges, where nothing shows, and so
/// ends a little after the bars.
@available(iOSApplicationExtension, unavailable)
public final class FrameFoldView: UIView, PaperFigure {
    /// Where the way is on screen.
    public var progress: CGFloat { driver.value }
    /// The paper is made: a move now folds (where it may).
    public var isReady: Bool { paper != nil }
    public var isMoving: Bool { driver.isRunning }

    private let driver = SpringDriver(spring: FrameFold.spring(to: 1), restDistance: 0.001)
    /// The sides coming in under a finger, before the way itself starts.
    private let press = SpringDriver(spring: FrameFold.press, restDistance: 0.002)
    private let haptics = HapticFigurePlayer()
    private var paper: FrameFoldPaper?
    private var look: FrameFoldLook?
    private var renderer: FrameFoldRenderer?
    private var warming: Task<Void, Never>?
    /// `warming` works at a quiet moment's pace.
    private var warmsAtIdle = false
    /// Counts the looks asked for and what was given back, so nothing made for an earlier one is kept.
    private var asked = 0
    private var interval: OSSignpostIntervalState?
    private var movedAt = 0.0
    /// Counts the moves, so a crossfade's end acts only for its own.
    private var generation = 0

    public init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        isHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(leavesForeground), name: UIApplication.willResignActiveNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Plain's start is a paper figure too: no frame opens for as long as `opening` lives (kept weakly).
    public static func waits(for opening: AnyObject?) { PaperStage.opening = opening }

    // MARK: Ready

    /// The way in or back is near: the paper is made, off the main thread. Cheap to repeat.
    /// `atIdle`: it is only kept for a way that may come. Made slower, and the same paper asked for in
    /// earnest meanwhile goes ahead of it.
    public func prepare(private isPrivate: Bool, atIdle: Bool = false) {
        guard Motion.playsPaper else { return }
        let look = look(private: isPrivate)
        #if DEBUG
        // The pipelines only, so the push's own making takes the time it was given and no more.
        if atIdle, FrameFoldKit.debugMakesAtPush {
            Task { _ = await FrameFoldKit.load(look, at: .utility) }
            return
        }
        #endif
        guard self.look != look || paper == nil && (warming == nil || warmsAtIdle && !atIdle) else { return }
        // The same one at a quiet moment's pace goes on: whichever is there first is taken.
        if self.look != look { asked += 1 }
        let own = asked
        self.look = look
        paper = nil
        warmsAtIdle = atIdle
        TestIsolation.note("framelessPaper.asked")
        warming = Task { [weak self] in
            let paper = await FrameFoldKit.load(look, at: atIdle ? .utility : .userInitiated)
            guard let self, asked == own, self.paper == nil else { return }
            self.paper = paper
            self.warming = nil
            guard paper != nil else { return }
            TestIsolation.note("framelessPaper.made")
            joinWay()
        }
    }

    /// A way now would find no paper of this look, made or on its way.
    public func lacksPaper(private isPrivate: Bool) -> Bool {
        paper == nil && warming == nil || look != look(private: isPrivate)
    }

    /// The tab or the theme changed: paper of another look goes at once, whether or not a new one may be made now.
    public func dropOtherLook(private isPrivate: Bool) {
        if let look, look != self.look(private: isPrivate) { discard() }
    }

    private func look(private isPrivate: Bool) -> FrameFoldLook {
        FrameFoldLook(
            sheet: isPrivate ? .coal : traitCollection.userInterfaceStyle == .dark ? .night : .day,
            isFlat: traitCollection.accessibilityContrast == .high || UIAccessibility.isReduceTransparencyEnabled
        )
    }

    /// A finger is down on the way back: the renderer and the haptics' engine wake, and
    /// the sides slide in from the window's edges, so the tap finds the frame there. Ends
    /// with `move` or `hold`, or `pressCancelled` if it was no tap: the sides slide out again.
    public func pressBegan() {
        guard Motion.playsPaper, window != nil, !isMoving else { return }
        haptics.prepare([.medium, .rigid], in: self)
        // Paper that joined late is still on its way: a tap turns it from where it is.
        guard !hasJoined else { return }
        currentMove = nil
        guard progress == 0 else {
            _ = draw(.held(Double(progress)))
            return
        }
        slide(to: FixedChoices.framelessFoldPressed)
    }

    public func pressCancelled() {
        guard !isMoving, !hasJoined else { return }
        guard progress == 0, renderer != nil else { return endPaper() }
        slide(to: 0) { [weak self] in self?.rest() }
    }

    private func slide(to end: Double, completion: (() -> Void)? = nil) {
        let begun = CACurrentMediaTime(), from = paper(at: begun)
        let speed = currentMove?.speed(at: begun) ?? 0
        press.jump(to: CGFloat(from))
        press.animate(to: CGFloat(end), velocity: CGFloat(speed), in: self, onFrame: { [weak self] _ in self?.nudge() }, completion: completion)
        guard press.isRunning else { return }
        let move = paced(FrameFold.Move(from: from, to: end, velocity: speed, spring: FrameFold.press, start: press.startsAt))
        currentMove = move
        _ = draw(.move(move))
    }

    /// Where the paper is: ahead of the bars by what a press brought in, until both are at an end.
    private func paper(at time: Double) -> Double {
        currentMove?.value(at: time) ?? FrameFold.ahead(lead, of: Double(driver.value))
    }

    /// The paper's start over the bars' under a finger.
    private var lead = 0.0

    private func paced(_ move: FrameFold.Move) -> FrameFold.Move {
        var move = move
        #if DEBUG
        move.pace = SpringDriver.debugTimeScale
        #endif
        return move
    }

    /// Memory is short, or Plain is in the background: what `prepare` made goes (256 KB; the
    /// pipelines stay, as the splash's and the Passport's do).
    public func discard() {
        asked += 1
        warming = nil
        look = nil
        paper = nil
    }

    // MARK: Moving

    /// The paper `prepare` asked for is there.
    public func isReady() async { await warming?.value }

    /// Springs to frameless (`true`) or back, from where it is drawn and at its speed.
    ///
    /// - Parameters:
    ///   - velocity: a finger's, at its release, in ways per second.
    ///   - withPaper: false where the bars go and come alone, unless its paper is on screen already.
    ///   - felt: false for an end nobody asked for by hand, and a release already announced.
    ///   - host: the view whose contents crossfade where nothing folds.
    ///   - alongside: the bars at a progress, 0 to 1; every frame, and once with the end.
    ///   - completion: at rest; not when another move, a finger or `jump` took over.
    public func move(
        toFrameless entering: Bool, withPaper: Bool = true, velocity: CGFloat? = nil, felt: Bool = true, crossfading host: UIView,
        alongside: @escaping (CGFloat) -> Void, completion: @escaping () -> Void
    ) {
        let start = Signposts.signposter.beginInterval(Signposts.framelessFoldStart)
        defer { Signposts.signposter.endInterval(Signposts.framelessFoldStart, start) }
        let begun = CACurrentMediaTime()
        generation += 1
        let own = generation, end: CGFloat = entering ? 1 : 0
        haptics.cancel()
        if interval == nil {
            interval = Signposts.signposter.beginInterval(Signposts.framelessFold, "\(entering ? "in" : "back", privacy: .public)")
        }
        guard Motion.playsPaper, window != nil else {
            driver.jump(to: end)
            rest()
            if felt { haptics.play(FrameFold.crossfadeFigure(in: entering), in: self, from: begun) }
            // At once: what a transition's changes move would slide under the fade.
            Motion.crossfade(host, changes: { UIView.performWithoutAnimation { alongside(end) } }, completion: { [weak self] in
                if self?.generation == own { completion() }
            })
            return
        }
        // Where they are now, not at the last frame.
        let from = isMoving ? barsMove?.value(at: begun) ?? Double(driver.value) : Double(driver.value)
        let speed = velocity.map(Double.init) ?? (isMoving ? Double(driver.velocity) : 0)
        hasJoined = false
        awaitsPaper = false
        let paperFrom = paper(at: begun), paperSpeed = velocity.map(Double.init) ?? currentMove?.speed(at: begun) ?? 0
        press.stop()
        lead = 0
        if isMoving { driver.shift(to: CGFloat(from)) }
        let spring = FrameFold.spring(to: Double(end))
        driver.animate(to: end, velocity: CGFloat(speed), spring: spring, in: self, onFrame: { [weak self] value in
            self?.nudge()
            alongside(value)
        }, completion: { [weak self] in
            // Paper that joined late goes on to its own end.
            if let self {
                awaitsPaper = false
                if !hasJoined { rest() }
            }
            completion()
        })
        guard isMoving else { return }
        barsMove = paced(FrameFold.Move(from: from, to: Double(end), velocity: speed, spring: spring, start: driver.startsAt))
        let move = paced(FrameFold.Move(from: paperFrom, to: Double(end), velocity: paperSpeed, spring: spring, start: driver.startsAt))
        currentMove = move
        movedAt = begun
        let folds = (withPaper || renderer != nil) && draw(.move(move))
        awaitsPaper = entering && withPaper && !folds && paper == nil
        if felt {
            let figure = folds ? FrameFold.figure(for: move) : FrameFold.crossfadeFigure(in: entering)
            if let figure { haptics.play(figure, in: self, from: move.start) }
        }
        let drawn = folds ? "paper" : !withPaper ? "alone" : paper == nil ? "notReady" : "occupied"
        TestIsolation.note((entering ? "framelessFold.in." : "framelessFold.back.") + drawn)
        FrameFoldKit.logger.debug("fold start: \(entering ? "in" : "back", privacy: .public) \(drawn, privacy: .public) main \((CACurrentMediaTime() - begun) * 1000, format: .fixed(precision: 2), privacy: .public) ms")
    }

    /// The bars are on their way in and the paper is still being made.
    private var awaitsPaper = false
    /// The paper came after the bars had left, and is on a way of its own.
    private(set) var hasJoined = false

    /// The paper is made with the way in under way: it goes its whole way, from past the window's edges.
    private func joinWay() {
        guard awaitsPaper, isMoving, renderer == nil else { return }
        awaitsPaper = false
        let bars = currentMove, spring = FrameFold.spring(to: 1)
        press.jump(to: 0)
        press.animate(to: 1, velocity: 0, spring: spring, in: self, onFrame: { [weak self] _ in self?.nudge() }, completion: { [weak self] in
            guard let self else { return }
            hasJoined = false
            if !isMoving { rest() }
        })
        guard press.isRunning else { return }
        let move = paced(FrameFold.Move(from: 0, to: 1, velocity: 0, spring: spring, start: press.startsAt))
        currentMove = move
        guard draw(.move(move)) else {
            press.stop()
            currentMove = bars
            return
        }
        hasJoined = true
        movedAt = CACurrentMediaTime()
        TestIsolation.note("framelessFold.in.joined")
    }

    /// The paper's move, and the bars': the same spring, the paper from where a press brought it.
    private(set) var currentMove: FrameFold.Move?
    private var barsMove: FrameFold.Move?

    /// Under a finger: stays at `progress` until the next call. The caller places its bars itself.
    public func hold(at progress: CGFloat) {
        generation += 1
        haptics.cancel()
        hasJoined = false
        awaitsPaper = false
        let progress = min(max(progress, 0), 1)
        if currentMove != nil {
            // Taken over by the finger: the paper stays where it is and goes on from there.
            lead = FrameFold.lead(of: paper(at: CACurrentMediaTime()), over: Double(progress))
            currentMove = nil
            barsMove = nil
            press.stop()
        }
        driver.jump(to: progress)
        guard Motion.playsPaper, window != nil else { return }
        _ = draw(.held(FrameFold.ahead(lead, of: Double(progress))))
    }

    /// At an end at once: no motion, nothing felt, no callback.
    public func jump(toFrameless entering: Bool) {
        generation += 1
        haptics.cancel()
        driver.jump(to: entering ? 1 : 0)
        rest()
    }

    /// The private fold or the cards' turn starts: the bars go on alone.
    public func yieldPaper() { endPaper() }

    // MARK: Paper

    /// False: there is no paper to draw (not ready, or another figure's turn).
    private func draw(_ drive: FrameFoldRenderer.Drive) -> Bool {
        if let renderer {
            renderer.set(drive)
            return true
        }
        guard let paper, PaperStage.take(self) else { return false }
        let renderer = FrameFoldRenderer(paper: paper, scale: traitCollection.displayScale, drive: drive)
        self.renderer = renderer
        isHidden = false
        // In a transaction of its own, so nobody else's completion is replaced: the renderer starts
        // once the layer is on its way to the screen.
        CATransaction.begin()
        CATransaction.setCompletionBlock { renderer.start() }
        layer.addSublayer(renderer.layer)
        placeLayer()
        CATransaction.commit()
        return true
    }

    /// The paper's link falls silent where nothing else on screen changes (seen in the simulator, with
    /// the bars already away): a change nobody can see, once a frame, keeps it coming.
    private func nudge() {
        guard let layer = renderer?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = layer.opacity == 1 ? 0.999 : 1
        CATransaction.commit()
    }

    private func placeLayer() {
        guard let layer = renderer?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = bounds
        layer.drawableSize = CGSize(width: (bounds.width * layer.contentsScale).rounded(), height: (bounds.height * layer.contentsScale).rounded())
        CATransaction.commit()
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        placeLayer()
    }

    override public func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { endPaper() }
    }

    private func rest() {
        hasJoined = false
        awaitsPaper = false
        currentMove = nil
        barsMove = nil
        lead = 0
        press.stop()
        endPaper()
        guard let interval else { return }
        self.interval = nil
        Signposts.signposter.endInterval(Signposts.framelessFold, interval, "\(self.drawn, privacy: .public)")
    }

    /// What the last paper drew, for the signpost.
    private var drawn = ""

    private func endPaper() {
        guard let renderer else { return }
        self.renderer = nil
        renderer.stop()
        renderer.layer.removeFromSuperlayer()
        isHidden = true
        let r = renderer.record
        drawn = String(
            format: "frames=%d late=%d gapMs=%.1f firstMs=%.1f encodeMs=%.2f/%.2f gpuMs=%.2f", r.frames, r.late, r.gap * 1000,
            (r.first - movedAt) * 1000, r.encodeSum / Double(max(r.frames, 1)) * 1000, r.encodeMost * 1000, r.gpuMost * 1000
        )
        FrameFoldKit.logger.debug("fold drawn: \(self.drawn, privacy: .public)")
    }

    /// The GPU is not ours in the background: the motion ends where it was going.
    @objc private func leavesForeground() {
        haptics.cancel()
        driver.complete()
        if press.isRunning || renderer != nil { rest() }
    }
}
#endif
