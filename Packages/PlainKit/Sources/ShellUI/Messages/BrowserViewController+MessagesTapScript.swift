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
//   pops:   frames at which Messages moved against the state: more of it on screen than the
//           frame before while the state says closed, or less while it says open (a flash, or
//           a pane that leaves and comes back), other than carrying on, no faster, the way it
//           already moved (a spring's speed past a turn). `popAt`: the first one, traced.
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
                var pops = 0
                var done = "-"
                // The first pop: its frame, the state, the share before and after, what was
                // moving (A: the pane's spring, D: the divider, S: the surface, H: pane hidden),
                // then the next frames' shares.
                var popAt = "-", traceLeft = 0, frame = 0
                var lastMoved: CGFloat?
                var before: (open: Bool, seen: CGFloat)?
                let watch = DebugFrameWatch { [weak self] in
                    guard let self else { return }
                    if debugMessagesButtonSelected != isMessagesOpen { mid = "differed" }
                    let now = (open: isMessagesOpen, seen: debugMessagesSeen)
                    frame += 1
                    let share = { (value: CGFloat) in String(format: "%.2f", value) }
                    if traceLeft > 0 {
                        popAt += ">" + share(now.seen)
                        traceLeft -= 1
                    }
                    // A frame where Messages moves against the state, unless it only carries on
                    // the way it already went, no faster: a spring's speed past a turn, slowing.
                    // A fresh reversal or a jump is a pop (a flash, or the pane thrown back to the
                    // edge by a reopen), across a turn too.
                    if let before {
                        let moved = now.seen - before.seen
                        let against = now.open ? -moved : moved
                        let carrying = lastMoved.map { $0 * moved > 0 && abs(moved) <= abs($0) + 0.005 } ?? false
                        lastMoved = moved
                        if against > 0.02, !carrying {
                            pops += 1
                            if popAt == "-" {
                                let moving = (sidePaneUI.isAnimating ? "A" : "") + (sidePaneUI.divider?.isActive == true ? "D" : "")
                                    + (messagesUI.surfaceDriver.isRunning ? "S" : "")
                                    + (sidePaneUI.controller?.view.isHidden == true ? "H" : "")
                                popAt = "f\(frame),open\(now.open ? 1 : 0),\(moving.isEmpty ? "-" : moving),"
                                    + "\(share(before.seen))>\(share(now.seen))"
                                traceLeft = 4
                            }
                        }
                    }
                    before = now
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
                        // The held finger lifts. Beside the page Done closes the pane.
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
                try? await Task.sleep(for: .seconds(2))
                watch.stop()
                report.accessibilityLabel = "rest"
                lines.append(
                    "\(run.name) want=\(want ? 1 : 0) button=\(debugMessagesButtonSelected ? 1 : 0) owner=\(isMessagesOpen ? 1 : 0) "
                        + "shown=\(debugMessagesShown ? 1 : 0) page=\(debugPageTakesTouches ? 1 : 0) mid=\(mid) pops=\(pops) popAt=\(popAt) done=\(done) "
                        + "tabs=\(session.tabs.userTabCount(private: false)) form=\(messagesShowsInPane ? "pane" : "surface") chrome=\(debugChromeShown ? 1 : 0) gone=\(debugMessagesGone ? 1 : 0) "
                        + "frames=\(watch.frames),late\(watch.late),worst\(Int((watch.worst * 1000).rounded())) view=\(debugMessagesViewState)"
                )
                report.accessibilityValue = lines.joined(separator: "\n")
                if isMessagesOpen || debugMessagesShown {
                    debugTapMessagesButton()
                    try? await Task.sleep(for: .seconds(1.5))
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
    /// How much of the window Messages covers as drawn this frame: the surface or the pane
    /// showing Messages, its visible area (inside the window, and inside its mask: the divider
    /// slides the pane as a card as wide as the pages, masked to its column) over the window's,
    /// times its opacity. Read from the presentation tree only, hidden included: the model is
    /// what the next frame will draw, not this one (a tap that unhides the pane, read before
    /// the frame commits, once counted the pane as fully drawn).
    private var debugMessagesSeen: CGFloat {
        let root = view.layer.presentation() ?? view.layer
        let window = view.bounds
        guard window.width > 0, window.height > 0 else { return 0 }
        func seen(_ candidate: UIView?) -> CGFloat {
            guard let candidate, candidate.window != nil else { return 0 }
            var opacity: CGFloat = 1
            var walk: UIView? = candidate
            while let current = walk, current !== view.superview {
                let drawn = current.layer.presentation() ?? current.layer
                if drawn.isHidden { return 0 }
                opacity *= CGFloat(drawn.opacity)
                walk = current.superview
            }
            let drawn = candidate.layer.presentation() ?? candidate.layer
            var visible = drawn.convert(drawn.bounds, to: root).intersection(window)
            if let mask = drawn.mask { visible = visible.intersection(drawn.convert(mask.frame, to: root)) }
            guard !visible.isNull, visible.width > 0, visible.height > 0 else { return 0 }
            return opacity * (visible.width * visible.height) / (window.width * window.height)
        }
        let pane = sidePaneUI.controller?.section == .messages ? seen(sidePaneUI.controller?.view) : 0
        return max(seen(messagesUI.surface?.view), pane)
    }

    private var debugPageTakesTouches: Bool {
        let page = webContainer
        guard let window = view.window, page.window != nil else { return false }
        let center = page.convert(CGPoint(x: page.bounds.midX * 0.5, y: page.bounds.midY), to: window)
        guard let hit = window.hitTest(center, with: nil) else { return false }
        return hit.isDescendant(of: page)
    }
}

/// Calls `each` once per frame until stopped.
@MainActor
private final class DebugFrameWatch: NSObject {
    private var link: CADisplayLink?
    private let each: () -> Void
    private var last: CFTimeInterval = 0
    private(set) var frames = 0
    private(set) var late = 0
    private(set) var worst: CFTimeInterval = 0

    init(each: @escaping () -> Void) {
        self.each = each
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        if last > 0 {
            let waited = link.timestamp - last
            frames += 1
            if waited > link.duration * 1.5 { late += 1 }
            worst = max(worst, waited)
        }
        last = link.timestamp
        each()
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}
#endif
