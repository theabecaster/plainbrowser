#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import UIKit
import WebEngine

// `-PlainMessagesTaps "2@0;3@50;5@120;3@60d90;1@0l600"`, Debug builds: the bar's Messages button pressed by
// the app itself, each run `count@gap` (gap in ms; 0: all in one turn of the run loop), for the
// rapid-tap tests (owner, 2026-12-09: "if I press the message button fast I can end up having no
// message tab open [while] the button shows open"). After its taps a run may go on: `d<ms>` asks
// for the page back that long later, as Messages' Done and its pane's close button do; `l<ms>`
// taps a link in the chat (the address after `-PlainMessagesTapsLink`), as a bubble sends it;
// `n<ms>` and `b<ms>` open that address from a link's menu, in a new tab or in the background;
// `s<ms>` swipes Messages away (the pane's divider to the edge; Done over the window).
// `t<ms>` taps the button once more. `w<ms>` steps the pane's divider one width (wider, or
// narrower at the widest), a settle no finger holds. `D<ms>` taps Done where it is drawn (the surface still
// rising: through its shield, as a finger's touch is routed). `H<ms>` puts that finger down on
// Done and holds it; `U<ms>` lifts it (across Messages coming to rest).
// XCUITest waits for the app to be idle before every tap, so it cannot tap inside a running
// transition at a chosen gap; the script can. After each run it waits for the motion to end,
// writes what it sees, and closes Messages for the next run.
//
// The report is an element named `debug.messagesTaps`: its label is `run <n>` while run n is
// tapping (a test rotates or leaves the app then), its value one line per finished run:
// `count@gap want=1 button=1 owner=1 shown=1 page=0 mid=ok view=…`, then `done`.
//   want:   what the run's last intent asked for.
//   button: the bar's Messages button shows as selected.
//   owner:  the window's state says Messages is open (`isMessagesOpen`).
//   shown:  Messages' view is where it belongs: not hidden, opaque, taking touches, at rest, the
//           surface over the whole window to the point, the pane wholly inside it.
//   page:   a touch on the page reaches the page.
//   tabs:   how many regular tabs are open (a link opens one).
//   form:   where Messages shows here (`pane` beside the page, `surface` over the window).
//   chrome: the page's bar is on screen, opaque and in its place.
//   gone:   nothing of Messages is left on screen or still moving.
//   mid:    `ok` unless, at any frame of the run, the button's face and the state differed.
//   done:   what the last `D`, `H` or `U` did: `fired` (the shield took the touch where Done
//           rests and fired nothing, and fired Done where it is drawn), `firedInPlace` (Reduce
//           Motion), `held`, `firedAfterRest` (a held press lifted after Messages came to rest
//           still fired Done), `rest` (beside the page: Done's own action), or the step that
//           failed (`early`, `missed`, `routed`, `atRest`, `noDone`, `lost`).
//   pops:   frames at which a view of Messages jumped, or came into or went out of sight in
//           place (a flash, a pane hidden mid-slide), as drawn (`DebugDrawnMotion`), from
//           before the run's first tap. `popAt`: the first one.
//   frames: the run's frames on the main thread, how many came later than one and a half frame
//           times, and the longest wait in ms (the toggle's hitches, as the simulator shows them).
extension BrowserViewController {
    public func debugMessagesTaps(_ script: String?) {
        guard let script, !script.isEmpty else { return }
        // "3@60d40l200": 3 taps 60 ms apart, Done 40 ms later, a link 200 ms after that.
        let runs: [(name: String, count: Int, gap: Int, then: [(op: Character, after: Int)])] = script.split(separator: ";").compactMap { run in
            let parts = run.split(separator: "@")
            guard parts.count == 2, let count = Int(parts[0]) else { return nil }
            var gap = "", then: [(op: Character, after: Int)] = [], op: Character?, number = ""
            for character in parts[1] {
                if character.isNumber {
                    if op == nil { gap.append(character) } else { number.append(character) }
                } else {
                    if let op, let after = Int(number) { then.append((op, after)) }
                    op = character
                    number = ""
                }
            }
            if let op, let after = Int(number) { then.append((op, after)) }
            guard let gap = Int(gap) else { return nil }
            return (String(run), count, gap, then)
        }
        let arguments = ProcessInfo.processInfo.arguments
        let link = arguments.firstIndex(of: "-PlainMessagesTapsLink").flatMap { index in
            arguments.indices.contains(index + 1) ? URL(string: arguments[index + 1]) : nil
        }
        let report = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        report.isAccessibilityElement = true
        report.accessibilityIdentifier = "debug.messagesTaps"
        report.accessibilityValue = ""
        report.accessibilityLabel = "rest"
        report.isUserInteractionEnabled = false
        report.alpha = 0.02
        view.addSubview(report)
        Task { [weak self] in
            // Once the test's page is on screen and at rest, with Messages ready.
            for _ in 0..<400 where self?.debugReadyForTaps != true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? await Task.sleep(for: .seconds(2))
            // `-PlainMessagesTapsSpeed <share>`: the motion slowed for the frame strips from here on,
            // not from launch, so the test's page and the start screen's search came up at full speed
            // (slowed from launch under Reduce Motion, the search's field never reached the test).
            if let speed = Self.debugNumber("-PlainMessagesTapsSpeed"), let self {
                SpringDriver.debugTimeScale = speed
                view.window?.layer.speed = Float(speed)
            }
            var lines: [String] = []
            for (number, run) in runs.enumerated() {
                guard let self else { return }
                view.bringSubviewToFront(report)
                var mid = "ok"
                var done = "-"
                var frame = 0
                // Each of Messages' views, as drawn: never a jump, never in or out of sight in place.
                let surfaceMotion = DebugDrawnMotion(name: "surface")
                let paneMotion = DebugDrawnMotion(name: "pane")
                let watch = DebugFrameWatch(view: view) { [weak self] time in
                    guard let self else { return }
                    if debugMessagesButtonSelected != isMessagesOpen { mid = "differed" }
                    frame += 1
                    let root = view.layer.presentation()
                    let surface = debugDrawn(messagesUI.surface?.view, in: root)
                    surfaceMotion.add(time, surface, fade: debugFade(messagesUI.surface?.view), travel: root?.bounds.height ?? 0, frame: frame)
                    let paneView = sidePaneUI.controller?.view
                    let pane = sidePaneUI.controller?.section == .messages ? debugDrawn(paneView, in: root) : nil
                    paneMotion.add(time, pane, fade: debugFade(paneView), travel: debugPaneTravel, frame: frame)
                }
                // History before the first tap: what was drawn as the run began.
                for _ in 0..<50 where watch.frames < 3 {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                report.accessibilityLabel = "run \(number + 1)"
                var want = isMessagesOpen
                for index in 0..<run.count {
                    if index > 0, run.gap > 0 { try? await Task.sleep(for: .milliseconds(run.gap)) }
                    want.toggle()
                    debugTapMessagesButton()
                }
                for step in run.then {
                    try? await Task.sleep(for: .milliseconds(step.after))
                    if step.op == "d" {
                        want = false
                        if messagesShowsInPane { closeSidePane(animated: true) } else { hideMessagesSurface(animated: true) }
                    } else if step.op == "l", let link {
                        // A link tapped in the chat on screen, as its bubble sends it. Messages
                        // closed, there is no chat to tap in.
                        let chat = messagesShowsInPane ? sidePaneUI.controller?.messages : messagesUI.surface
                        if isMessagesOpen { chat?.onOpenLink?(link) }
                        // Over the page it gives the page back; beside it, it stays.
                        if !messagesShowsInPane { want = false }
                    } else if step.op == "s" {
                        // A swipe that sends Messages away: the pane's divider flung to the edge,
                        // as a drag does, through the divider's own gate (refused while the pane
                        // still moves: then nothing changes). Over the window Messages has no
                        // swipe of its own: Done.
                        if messagesShowsInPane {
                            if sidePaneDividerMayAct, isMessagesOpen, let divider = sidePaneUI.divider {
                                divider.move(to: .close)
                                want = false
                            }
                        } else {
                            want = false
                            hideMessagesSurface(animated: true)
                        }
                    } else if step.op == "n" || step.op == "b", let link, let tab = currentTab {
                        // A link's menu (in the post viewer over a chat): Open in New Tab gives
                        // the page back over it; Open in Background keeps Messages.
                        let opened = isMessagesOpen
                        self.tab(tab, open: link, placement: step.op == "n" ? .newTab : .backgroundTab)
                        if step.op == "n", opened, !messagesShowsInPane { want = false }
                    } else if step.op == "w" {
                        // Beside the page, the divider one width wider, as a key or VoiceOver
                        // steps it (a settle no finger holds). Nothing over the window.
                        if messagesShowsInPane, let divider = sidePaneUI.divider, !divider.step(wider: true) {
                            _ = divider.step(wider: false)
                        }
                    } else if step.op == "D" {
                        // Done tapped where it is drawn, while Messages still rises over the
                        // window: through the shield's own hit, as a finger's touch goes. At
                        // rest (or beside the page) Done's own action.
                        if !messagesShowsInPane, messagesUI.surfaceShield.superview != nil {
                            // A finger taps Done only once it is on screen: after a slow frame the
                            // rise may not have drawn yet at the step's time (tier 1, 2026-12-10:
                            // D40 found Done still below the window, `routed`). Frame by frame, a
                            // second at most; the step's time is a floor, as `U`'s is.
                            for _ in 0..<120 where !messagesUI.surfaceShield.debugDoneIsOnScreen() {
                                try? await Task.sleep(for: .milliseconds(8))
                            }
                            done = messagesUI.surfaceShield.debugTapDone()
                        } else {
                            done = isMessagesOpen ? "rest" : "closed"
                            if messagesShowsInPane { closeSidePane(animated: true) } else { hideMessagesSurface(animated: true) }
                        }
                        want = isMessagesOpen
                    } else if step.op == "H" {
                        // A finger down on Done where it is drawn while Messages rises, held
                        // (`U` lifts it). Beside the page: nothing.
                        if messagesShowsInPane {
                            done = "pane"
                        } else {
                            done = messagesUI.surfaceShield.superview != nil ? messagesUI.surfaceShield.debugPressDone() : "noShield"
                        }
                    } else if step.op == "U" {
                        // The held finger lifts, once the arrival is over (its time is a floor: a
                        // slow frame stretches the motion). Beside the page Done closes the pane.
                        for _ in 0..<100 where messagesUI.surfaceDriver.isRunning {
                            try? await Task.sleep(for: .milliseconds(50))
                        }
                        if messagesShowsInPane {
                            done = isMessagesOpen ? "rest" : "closed"
                            closeSidePane(animated: true)
                        } else {
                            done = messagesUI.surfaceShield.debugLiftDone()
                        }
                        want = isMessagesOpen
                    } else if step.op == "t" {
                        // One more tap on the button, mid-way through what the steps before began
                        // (a divider's close still settling, Messages still leaving).
                        // The button asks for the opposite of what the state says now.
                        want = !isMessagesOpen
                        debugTapMessagesButton()
                    }
                }
                // Long enough for the slowest spring to settle, at the strips' slowed speed too.
                let pace = max(SpringDriver.debugTimeScale, 0.05)
                try? await Task.sleep(for: .seconds(2 / pace))
                watch.stop()
                let pops = surfaceMotion.pops + paneMotion.pops
                let popAt = surfaceMotion.first != "-" ? surfaceMotion.first : paneMotion.first
                let wide = surfaceMotion.wide + paneMotion.wide
                report.accessibilityLabel = "rest"
                lines.append(
                    "\(run.name) want=\(want ? 1 : 0) button=\(debugMessagesButtonSelected ? 1 : 0) owner=\(isMessagesOpen ? 1 : 0) "
                        + "shown=\(debugMessagesShown ? 1 : 0) page=\(debugPageTakesTouches ? 1 : 0) mid=\(mid) pops=\(pops) popAt=\(popAt) done=\(done) "
                        + "tabs=\(session.tabs.userTabCount(private: false)) form=\(messagesShowsInPane ? "pane" : "surface") chrome=\(debugChromeShown ? 1 : 0) gone=\(debugMessagesGone ? 1 : 0) "
                        + "frames=\(watch.frames),late\(watch.late),worst\(Int((watch.worst * 1000).rounded())),wide\(wide) view=\(debugMessagesViewState)"
                )
                report.accessibilityValue = lines.joined(separator: "\n")
                if isMessagesOpen || debugMessagesShown {
                    debugTapMessagesButton()
                    try? await Task.sleep(for: .seconds(1.5 / pace))
                }
            }
            lines.append("done")
            report.accessibilityValue = lines.joined(separator: "\n")
        }
    }

    private var debugReadyForTaps: Bool {
        guard messagesModel != nil, let tab = currentTab, tab.url != nil, !tab.isLoading else { return false }
        guard !isEditingAddress, presentedViewController == nil, !isShowingGallery else { return false }
        return usesVerticalBar ? barItems[.messages] != nil : buttonBar.button(.messages).window != nil
    }

    /// The tap as the control sends it: the button's own action, the system bar item's own.
    private func debugTapMessagesButton() {
        if usesVerticalBar {
            barItems[.messages]?.primaryAction?.performWithSender(nil, target: nil)
        } else {
            buttonBar.button(.messages).sendActions(for: .primaryActionTriggered)
        }
    }

    /// What the button shows.
    private var debugMessagesButtonSelected: Bool {
        if usesVerticalBar, let item = barItems[.messages] { return item.isSelected }
        return buttonBar.button(.messages).accessibilityTraits.contains(.selected)
    }

    /// What is on screen: Messages' view where it belongs, whole, at rest and taking touches.
    /// The surface (where no pane can show): over the whole window, to the point. The pane: all
    /// of it inside the window, and no surface left over the page.
    private var debugMessagesShown: Bool {
        func there(_ candidate: UIView?) -> CGRect? {
            guard let candidate, candidate.window != nil else { return nil }
            var walk: UIView? = candidate
            while let current = walk, current !== view.superview {
                let opacity = (current.layer.presentation() ?? current.layer).opacity
                if current.isHidden || opacity < 0.99 || !current.isUserInteractionEnabled { return nil }
                if current.layer.animation(forKey: "opacity") != nil { return nil }
                walk = current.superview
            }
            return (candidate.layer.presentation() ?? candidate.layer).convert(candidate.layer.bounds, to: view.layer.presentation() ?? view.layer)
        }
        let surface = messagesUI.surface?.view
        guard messagesShowsInPane else {
            guard let frame = there(surface) else { return false }
            let window = view.bounds
            let whole = abs(frame.minX - window.minX) < 1 && abs(frame.minY - window.minY) < 1
                && abs(frame.width - window.width) < 1 && abs(frame.height - window.height) < 1
            return whole && !messagesUI.surfaceDriver.isRunning
        }
        guard surface?.isHidden != false, sidePaneUI.controller?.section == .messages,
              let frame = there(sidePaneUI.controller?.view) else { return false }
        let seen = frame.intersection(view.bounds)
        return !seen.isNull && seen.width > frame.width - 1 && seen.height > frame.height - 1 && frame.width > 100
            && !sidePaneUI.isAnimating
    }

    /// Nothing of Messages is left: its views hidden, nothing still moving.
    private var debugMessagesGone: Bool {
        let surface = messagesUI.surface?.view
        guard surface?.isHidden != false, !messagesUI.surfaceDriver.isRunning, surface?.layer.animation(forKey: "opacity") == nil,
              messagesUI.surfaceShield.superview == nil else {
            return false
        }
        // The pane: hidden in either form (over the window it must not show Messages either).
        let pane = sidePaneUI.controller
        guard pane?.section != .messages || pane?.view.isHidden != false else { return false }
        return !messagesShowsInPane || !sidePaneUI.isAnimating
    }

    /// The page's bar is there: on screen, opaque and in its place.
    private var debugChromeShown: Bool {
        let drawn = chromeGlass.layer.presentation() ?? chromeGlass.layer
        return !chromeGlass.isHidden && chromeGlass.alpha > 0.99 && drawn.opacity > 0.99
            && chromeGlass.transform.isIdentity && drawn.affineTransform().isIdentity && chromeGlass.isUserInteractionEnabled
    }

    /// Where Messages' view is, for a failed run's line: `hidden`, its opacity and its offset.
    private var debugMessagesViewState: String {
        let pane = sidePaneUI.controller?.section == .messages ? sidePaneUI.controller?.view : nil
        guard let candidate = messagesUI.surface?.view ?? pane else { return "none" }
        let layer = candidate.layer.presentation() ?? candidate.layer
        let t = layer.affineTransform()
        return "\(candidate.isHidden ? "hidden" : "there"),a\(candidate.alpha),t\(Int(t.tx)):\(Int(t.ty)),at\(Int(candidate.frame.minX)):\(Int(candidate.frame.minY))"
    }

    /// How much of Messages is on screen at this frame, 0 to 1, as drawn (presentation layers):
    /// the share of the surface or the pane inside the window, times its opacity. The pane counts
    /// only while it shows Messages.
    /// `candidate` as drawn this frame, in the root's presentation coordinates: its frame
    /// within its mask (the divider slides the pane as a card as wide as the pages, masked to
    /// its column), and its opacity down the chain. Nil when it is not drawn: hidden, or never
    /// committed (no presentation). Read from the presentation tree only: the model is what the
    /// next frame will draw, and a tap read before the frame commits once counted a pane being
    /// unhidden as fully drawn.
    private func debugDrawn(_ candidate: UIView?, in root: CALayer?) -> DebugDrawnMotion.Sample? {
        guard let candidate, candidate.window != nil, let root else { return nil }
        var opacity: CGFloat = 1
        var moved: [String] = []
        var walk: UIView? = candidate
        var depth = 0
        while let current = walk, current !== view.superview {
            guard let drawn = current.layer.presentation(), !drawn.isHidden else { return nil }
            opacity *= CGFloat(drawn.opacity)
            // For a pop's trace: which animations move the chain (depth:key).
            for key in current.layer.animationKeys() ?? [] { moved.append("\(depth):\(key.suffix(14))") }
            if let mask = current.layer.mask, let keys = mask.animationKeys(), !keys.isEmpty { moved.append("\(depth):mask") }
            walk = current.superview
            depth += 1
        }
        guard let drawn = candidate.layer.presentation() else { return nil }
        var rect = drawn.convert(drawn.bounds, to: root)
        if let mask = drawn.mask { rect = rect.intersection(drawn.convert(mask.frame, to: root)) }
        guard !rect.isNull else { return nil }
        return .init(rect: rect, opacity: opacity, root: root.bounds, moved: moved.joined(separator: "+"))
    }

    /// The crossfade `candidate` is drawn inside, hidden or not: a container's fade transition of
    /// at least 0.15 s on its chain (Reduce Motion's form of a move), as one id per fade. Nil when none.
    private func debugFade(_ candidate: UIView?) -> String? {
        var walk = candidate
        while let current = walk, current !== view.superview {
            for key in current.layer.animationKeys() ?? [] {
                if let fade = current.layer.animation(forKey: key) as? CATransition, fade.type == .fade, fade.duration >= 0.15 {
                    // Its begin time once committed; the object itself before that.
                    return fade.beginTime > 0 ? "\(key)|\(fade.beginTime)" : "\(key)|\(ObjectIdentifier(fade))"
                }
            }
            walk = current.superview
        }
        return nil
    }

    /// The farthest the pane's spring can carry it: the divider's span while the divider moves
    /// it, else its slide from the edge (its column, the fold it crosses, a margin).
    private var debugPaneTravel: CGFloat {
        if let span = sidePaneUI.divider?.activeSpan { return span.upperBound - span.lowerBound }
        guard let column = sidePaneColumnIfOpened() else { return view.bounds.width }
        return column.width + foldBefore(column) + Spacing.s
    }

    private var debugPageTakesTouches: Bool {
        let page = webContainer
        guard let window = view.window, page.window != nil else { return false }
        let center = page.convert(CGPoint(x: page.bounds.midX * 0.5, y: page.bounds.midY), to: window)
        guard let hit = window.hitTest(center, with: nil) else { return false }
        return hit.isDescendant(of: page)
    }
}

/// When a sample's frame was made. The movers on the main thread made it inside its UI update,
/// between the update's start (or its model time, if earlier: SpringDriver steps on it) and its
/// commit; Core Animation computes a presentation for the moment it is read, at the start of the
/// next update.
private struct DebugFrameTime {
    var began: CFTimeInterval
    var model: CFTimeInterval
    var committed: CFTimeInterval
    var read: CFTimeInterval
    var earliest: CFTimeInterval { min(began, model) }

    /// How far apart two frames were made, whichever mover made them: on the main thread between
    /// the earlier's commit and this one's start at least, and the earlier's start and this one's
    /// commit at most; by Core Animation, the reads' interval.
    func since(_ earlier: DebugFrameTime) -> (short: CGFloat, long: CGFloat) {
        let reads = CGFloat(read - earlier.read)
        let long = max(CGFloat(committed - earlier.earliest), reads, 0.001)
        let short = min(CGFloat(earliest - earlier.committed), reads)
        return (min(max(short, 0.001), long), long)
    }
}

/// Calls `each` once per UI update with a presentation sample of the frame the update before
/// committed, taken at the start of this update before any of its movers run, with that update's
/// start, model time and commit time. (Sampled right after its own commit, an animation added in
/// that update has not begun: the surface's per-frame hold read as no offset at all.) A
/// presentation is Core Animation's close approximation of what is on screen, not a capture of
/// the frame: the timing bounds above are what make the checks conservative.
@MainActor
private final class DebugFrameWatch: NSObject {
    private var link: UIUpdateLink?
    /// This update, from its start to its commit.
    private var building: (began: CFTimeInterval, model: CFTimeInterval)?
    /// The update committed last, sampled at the next update's start.
    private var pending: (began: CFTimeInterval, model: CFTimeInterval, committed: CFTimeInterval)?
    private var last: CFTimeInterval = 0
    private(set) var frames = 0
    private(set) var late = 0
    private(set) var worst: CFTimeInterval = 0

    init(view: UIView, each: @escaping (DebugFrameTime) -> Void) {
        super.init()
        let link = UIUpdateLink(view: view)
        link.addAction(to: .beforeEventDispatch) { [weak self] _, info in
            guard let self else { return }
            let now = CACurrentMediaTime()
            if let pending {
                if last > 0 {
                    let waited = pending.model - last
                    frames += 1
                    if waited > 0.025 { late += 1 }
                    worst = max(worst, waited)
                }
                last = pending.model
                each(DebugFrameTime(began: pending.began, model: pending.model, committed: pending.committed, read: now))
            }
            pending = nil
            building = (now, info.modelTime)
        }
        link.addAction(to: .afterCATransactionCommit) { [weak self] _, _ in
            guard let self, let building else { return }
            pending = (building.began, building.model, CACurrentMediaTime())
            self.building = nil
        }
        link.preferredFrameRateRange = SpringDriver.frameRateRange
        link.requiresContinuousUpdates = true
        link.isEnabled = true
        self.link = link
    }

    func stop() {
        link?.isEnabled = false
        link = nil
    }
}

/// One of Messages' views, frame by frame as drawn: a pop is a frame where it jumps, or comes into
/// or goes out of sight in place.
///
/// Its geometry is each edge of its frame within its mask, held inside the window: off screen an
/// edge rests on the window's edge, so the history runs on through leaving and entering the window
/// (a view thrown off screen, or one that comes in and jumps, is a frame like any other), and what
/// lies past the window's edge (the divider's card once its mask comes off) changes nothing.
///
/// The springs that move Messages (`Motion`: 0.32 s at the fastest, ω = 2π / 0.32, no bounce or
/// 0.1 when flicked) bound each pair of frames, for a travel L (the window's height for the
/// surface; the pane's slide or the divider's span for the pane). Each frame is sampled once, at
/// the start of the UI update after the one that made it (`DebugFrameTime`): two frames lie
/// between `short` and `long` apart (`DebugFrameTime.since`), a spread of about twice an update's
/// own work (a few milliseconds when updates run on time, more when one stalls).
/// Each check takes the timing in that spread that is kindest to the motion, so a spring is never
/// flagged for when in its update it was moved or read.
/// A spring's speed grows by at most ω²·L a second (its damping only slows it), and its
/// acceleration is at most ω²·L + 2ω·v:
/// - Speed: no edge faster than ω·L over `long` (from rest a spring peaks near 0.37·ω·L).
/// - Acceleration: the range of an edge's average speed over a frame (its move over `long` to
///   its move over `short`) lies within (ω²·L + 2ω·v') · 1.1 · (long₁ + long₂) / 2 of the frame
///   before's range, plus 2 pt of rounding over each, where v' is the top of the earlier range
///   plus what ω²·L adds over both. On time, at 60 Hz, a frame that departs from a spring by δ
///   points is caught when δ is above about 0.3·L from rest (≈ 90 pt for a 300 pt pane, 200 pt for
///   a 670 pt surface), less at 120 Hz (≈ 0.05·L), with updates whose own work is short against
///   the frame; a pop the size of the view's travel is caught.
///   Motion inside the bound every frame is what a spring can do, and is not told apart from one:
///   the frame strips are the eye's check below that.
/// - Unhidden or added: it shows no deeper than a spring from rest reaches over `long`
///   (½·ω²·L·long² · 1.1 + 2 pt), unless still near transparent (a fade starts at 0); and its
///   next frame's speed starts from at most what a spring from rest reaches in that time.
/// - Hidden or removed: only where none of it shows, or as transparent as a fade at 12 a second
///   could have left it.
/// - Opacity: no faster than 12 a second over `long` (the fades run 0.2 s).
/// - A crossfade of a container on its chain (Reduce Motion's form of a move, at least 0.15 s),
///   found whether the view shows or not: the step into the update where a new one begins is
///   drawn as the dissolve, so it is not a pop, and the history starts again there. The frames
///   under the fade are its end state (its changes are made at once), and every step after that
///   one, the first after the fade included, is checked as usual.
/// A change of the window's bounds (rotation, a resize) starts the history again.
@MainActor
private final class DebugDrawnMotion {
    struct Sample {
        var rect: CGRect
        var opacity: CGFloat
        var root: CGRect
        /// The animations on its chain, for a pop's trace.
        var moved = ""
        /// How far into sight it is: the smaller side of what shows inside the window, 0 when
        /// nothing wider and taller than 2 pt does.
        var depth: CGFloat {
            let inside = rect.intersection(root)
            return !inside.isNull && inside.width > 2 && inside.height > 2 ? min(inside.width, inside.height) : 0
        }
        /// minX, maxX, minY, maxY, each held inside the window.
        var edges: [CGFloat] {
            func hold(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(value, low), high) }
            return [
                hold(rect.minX, root.minX, root.maxX), hold(rect.maxX, root.minX, root.maxX),
                hold(rect.minY, root.minY, root.maxY), hold(rect.maxY, root.minY, root.maxY),
            ]
        }
    }

    let name: String
    private(set) var pops = 0
    /// Frames it moved in whose timing spread was too wide to judge closely (`short` under half of
    /// `long`): reported, so a loaded run says how much of it was resolved.
    private(set) var wide = 0
    /// The first pop: what, at which frame, and the numbers.
    private(set) var first = "-"
    private var last: (time: DebugFrameTime, sample: Sample?)?
    /// The crossfade the last frame was drawn inside, if any.
    private var lastFade: String?
    /// The last frames, for the first pop's trace: its model time (ms) and its update's length to
    /// the read, edges, opacity, the animations on its chain.
    private var recent: [String] = []
    /// The edges' moves between the last two frames and the interval's `long` and `short`; or,
    /// the frame after it came into sight, the most a spring from rest could have reached.
    private var speed: (moved: [CGFloat], long: CGFloat, short: CGFloat)?
    private var speedFromRest: (bound: CGFloat, long: CGFloat)?
    private var opacityRate = DebugOpacityRate()
    private static let omega = 2 * CGFloat.pi / 0.32
    private static let slack: CGFloat = 1.1

    init(name: String) {
        self.name = name
    }

    /// - Parameter fade: the crossfade it is drawn inside this frame (`debugFade`), if any.
    func add(_ time: DebugFrameTime, _ sample: Sample?, fade: String?, travel: CGFloat, frame: Int) {
        let previous = last
        last = (time, sample)
        let fadeBegan = fade != nil && fade != lastFade
        lastFade = fade
        let stamp = "f\(frame)@\(Int((time.model * 1000).truncatingRemainder(dividingBy: 100_000)))+\(Int(((time.read - time.earliest) * 1000).rounded()))"
        recent.append(
            sample.map { now in
                let e = now.edges.map { String(Int($0.rounded())) }.joined(separator: ",")
                return stamp + "[\(e)]o\(Self.text(now.opacity))\(now.moved.isEmpty ? "" : "{" + now.moved + "}")"
            } ?? stamp + "nil"
        )
        if recent.count > 5 { recent.removeFirst() }
        guard let previous else { return }
        if fadeBegan {
            // A crossfade began with this update: the change it carries (shown, hidden, moved at
            // once) is drawn as the dissolve, so this one step is not a pop. The frames under the
            // fade show where it ends, and the first after it is checked against them.
            speed = nil
            speedFromRest = nil
            opacityRate.reset()
            if let sample { _ = opacityRate.add(sample.opacity, long: 0) }
            return
        }
        // How far apart the two frames were made: at most `long`, at least `short`.
        let (short, long) = time.since(previous.time)
        let omega = Self.omega, slack = Self.slack, pull = omega * omega * travel
        switch (previous.sample, sample) {
        case (nil, nil):
            speed = nil
            speedFromRest = nil
            opacityRate.reset()
        case (nil, let now?):
            speed = nil
            speedFromRest = (pull * slack * long, long)
            opacityRate.reset()
            _ = opacityRate.add(now.opacity, long: long)
            let reach = 0.5 * pull * long * long * slack + 2
            if now.depth > reach, now.opacity > 0.05 + 12 * long {
                pop("in,f\(frame),d\(Int(now.depth)),max\(Int(reach)),o\(Self.text(now.opacity))")
            }
        case (let before?, nil):
            speed = nil
            speedFromRest = nil
            opacityRate.reset()
            if before.depth > 0, before.opacity > 0.05 + 12 * long {
                pop("out,f\(frame),d\(Int(before.depth)),o\(Self.text(before.opacity))")
            }
        case (let before?, let now?):
            guard before.root.size == now.root.size else {
                speed = nil
                speedFromRest = nil
                opacityRate.reset()
                _ = opacityRate.add(now.opacity, long: long)
                return
            }
            if opacityRate.isEmpty { _ = opacityRate.add(before.opacity, long: long) }
            if opacityRate.add(now.opacity, long: long) {
                pop("opacity,f\(frame),\(Self.text(before.opacity))>\(Self.text(now.opacity))")
            }
            let moved = zip(now.edges, before.edges).map { $0 - $1 }
            if short < long / 2, moved.contains(where: { abs($0) > 2 }) { wide += 1 }
            for index in moved.indices {
                let move = moved[index]
                let cap = omega * travel + 2 / long
                if abs(move) / long > cap {
                    pop("fast,f\(frame),e\(index),\(Int(move / long)),max\(Int(cap))")
                    break
                }
                // This frame's average speed: between its move over `long` and over `short`.
                let nowRange = Self.range(move / long, move / short)
                let wasRange: (low: CGFloat, high: CGFloat), earlier: CGFloat
                if let speed {
                    wasRange = Self.range(speed.moved[index] / speed.long, speed.moved[index] / speed.short)
                    earlier = speed.long
                } else if let speedFromRest {
                    wasRange = (-speedFromRest.bound, speedFromRest.bound)
                    earlier = speedFromRest.long
                } else {
                    continue
                }
                // The least change of speed any timing in the spread allows.
                let change = max(0, nowRange.low - wasRange.high, wasRange.low - nowRange.high)
                let start = max(abs(wasRange.low), abs(wasRange.high))
                let span = (earlier + long) / 2
                // The speed over both intervals is at most the start's plus what the pull adds.
                let within = start + pull * slack * (earlier + long)
                let allowed = (pull + 2 * omega * within) * slack * span + 2 / long + 2 / earlier
                if change > allowed {
                    pop("jump,f\(frame),e\(index),\(Int(change)),max\(Int(allowed))")
                    break
                }
            }
            speed = (moved, long, short)
            speedFromRest = nil
        }
    }

    private static func range(_ a: CGFloat, _ b: CGFloat) -> (low: CGFloat, high: CGFloat) { (min(a, b), max(a, b)) }

    private func pop(_ what: String) {
        pops += 1
        if first == "-" { first = name + ":" + what + " trace=" + recent.joined(separator: ";") }
    }

    private static func text(_ value: CGFloat) -> String { String(format: "%.2f", value) }
}

/// `DebugDrawnMotion`'s opacity rule: no step faster than 12 a second over its `long`. One
/// sample read a frame late is let through with its catch-up: the frame before moved less than
/// half the trend's step and never against the step, the catch-up goes the trend's way, both
/// frames together stay under the limit, and together they move no more than two of the trend's
/// steps (a 20 % margin): a late read only shifts a step, it adds none (17-motion probe,
/// 2026-12-11: .63, .64, .86 at even progress). A step against the trend, a fast one with no lag
/// before it, or a jump bigger than the steps it caught up (.20, .30, .30, .70: Codex r73) is
/// still a pop.
struct DebugOpacityRate {
    static let limit: CGFloat = 12
    /// The last three frames' opacities, and the `long` of the step into each.
    private var opacities: [CGFloat] = []
    private var longs: [CGFloat] = []

    var isEmpty: Bool { opacities.isEmpty }

    mutating func reset() {
        opacities = []
        longs = []
    }

    /// Adds a frame drawn `long` (at most) after the last one; true when its step is a pop.
    mutating func add(_ opacity: CGFloat, long: CGFloat) -> Bool {
        defer {
            opacities.append(opacity)
            longs.append(long)
            if opacities.count > 3 {
                opacities.removeFirst()
                longs.removeFirst()
            }
        }
        guard let before = opacities.last, long > 0 else { return false }
        let step = opacity - before
        guard abs(step) / long > Self.limit else { return false }
        guard opacities.count == 3 else { return true }
        let lag = before - opacities[1], trend = opacities[1] - opacities[0]
        let lagged = trend * step > 0 && lag * step >= 0 && abs(lag) < abs(trend) / 2
        let together = abs(opacity - opacities[1])
        let caughtUp = together <= 2 * abs(trend) * 1.2
        return !(lagged && caughtUp && together / (long + longs[2]) <= Self.limit)
    }
}
#endif
