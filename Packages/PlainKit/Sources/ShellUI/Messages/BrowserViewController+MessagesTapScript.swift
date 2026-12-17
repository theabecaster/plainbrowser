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
// `c<ms>` sends that address as a Site Comments link does (`openLink(from: .comments)`: iOS is asked first).
// `m<ms>` taps a comment mention card in the chat, as `messagesOpenPost` opens one: Site Comments over a new tab on that address (the card's page).
// `n<ms>` and `b<ms>` open that address from a link's menu, in a new tab or in the background;
// `s<ms>` swipes Messages away (the pane's divider to the edge; Done over the window).
// `t<ms>` taps the button once more. `w<ms>` steps the pane's divider one width (wider, or
// narrower at the widest), a settle no finger holds. `h<ms>` switches the side pane to History,
// as its section picker does (leaving Messages). `F<ms>` (beside the page only) waits until the
// pane is at rest, toggles Full Width (`toggleSidePaneTakeOver`), and waits for the settle to end
// (does not change `want`). `D<ms>` taps Done where it is drawn (the surface still
// rising: through its shield, as a finger's touch is routed). `H<ms>` puts that finger down on
// Done and holds it; `U<ms>` lifts it (across Messages coming to rest). `L<ms>` puts a finger on
// the list's first row once Messages is within 1 pt of its place (its spring may still run);
// `M<ms>` does so at once (Messages leaving). Both report where the window sent it in `done`.
// XCUITest waits for the app to be idle before every tap, so it cannot tap inside a running
// transition at a chosen gap; the script can. After each run it waits for the motion to end,
// writes what it sees, and closes Messages for the next run.
//
// The report is an element named `debug.messagesTaps`: its label is `run <n>` while run n is
// tapping (a test rotates or leaves the app then), `settle <n>` during its settle wait, and
// `rest` after the run; its value is one line per finished run:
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
//   cut:    1 when the scene entered the background or the window's bounds size changed between
//           the run's first tap and the start of its settle wait, else 0.
//   away:   1 when a side pane slide was still in flight as the scene came back from the
//           background (it comes back already over and lands in one frame), 0 when none, `-` if
//           the scene never came back during the run.
//   w:      1 when every `w` moved the divider and it was still settling when the next step
//           began, 0 when not, `-` if the run has no `w`.
//   full:   1 when the pane had the whole width at the report, 0 when not, `-` if the run has
//           no `F`.
//   section: the pane's section at the report (`reader`, `find`, `history`, `messages`), or `-`
//           when closed.
//   links:  `<started>/<answered>` link checks started and answered by `openWebLink` during the
//           run (settle waits up to 10 s for started checks to answer).
//   frames: the run's frames on the main thread, how many came later than one and a half frame
//           times, and the longest wait in ms (the toggle's hitches, as the simulator shows them).
//   uncommitted: surface samples skipped while `plain.messagesSurface.offset` was still uncommitted (`beginTime == 0`).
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
            // Once the test's page is on screen and at rest, with Messages ready. The runs never
            // start without it: a simulator idle stall can hold the test's typing for minutes
            // (iPad keyboard, 2026-12-12), and runs with no page read as a page that takes no
            // touches. Not ready by the tests' own allowance: the report says so and nothing runs.
            for _ in 0..<6000 where self?.debugReadyForTaps == false {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard self?.debugReadyForTaps == true else {
                report.accessibilityValue = "not ready: the test's page never came to rest\ndone"
                return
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
                var sawF = false
                var frame = 0
                var uncommitted = 0
                var cut = 0
                var awayFlight = -1
                var sawW = false
                var wSettling = true
                var awaitingDividerNext = false
                var tapping = false
                var startSize = view.bounds.size
                let linksStartedBefore = messagesUI.debugLinkCheckStarts
                let linksAnsweredBefore = messagesUI.debugLinkCheckAnswers
                // Each of Messages' views, as drawn: never a jump, never in or out of sight in place.
                let surfaceMotion = DebugDrawnMotion(name: "surface")
                let paneMotion = DebugDrawnMotion(name: "pane")
                messagesUI.debugFades = DebugFadeCheck()
                let watch = DebugFrameWatch(view: view) { [weak self] time in
                    guard let self else { return }
                    if debugMessagesButtonSelected != isMessagesOpen { mid = "differed" }
                    if tapping, view.bounds.size != startSize { cut = 1 }
                    frame += 1
                    let root = view.layer.presentation()
                    if let begin = messagesUI.surface?.view.layer.animation(forKey: "opacity")?.beginTime {
                        messagesUI.debugFades?.began(at: begin)
                    }
                    // The open ran outside an update (the script's Task, or late work) after the
                    // last commit and was still uncommitted when the next update sampled it: the
                    // surface read unhidden with its offset hold at beginTime 0, at rest, a state
                    // the render server never draws (testALinkAnsweredLateLeavesMessagesAsLastAsked,
                    // pops=2 surface:in d402, 2026-12-14). Not flushed: that would change the timing
                    // being measured (Codex).
                    if messagesUI.surface?.view.layer.animation(forKey: "plain.messagesSurface.offset")?.beginTime == 0 {
                        uncommitted += 1
                    } else {
                        let surface = debugDrawn(messagesUI.surface?.view, in: root)
                        surfaceMotion.add(time, surface, fade: debugFade(messagesUI.surface?.view), travel: root?.bounds.height ?? 0, frame: frame)
                        if let surface, let layer = messagesUI.surface?.view.layer {
                            messagesUI.debugFades?.drawn(surface.opacity, at: layer.convertTime(time.read, from: nil))
                        }
                    }
                    messagesUI.debugFades?.frame(wanted: isMessagesSurfaceOpen)
                    let paneView = sidePaneUI.controller?.view
                    let pane = sidePaneUI.controller?.section == .messages ? debugDrawn(paneView, in: root) : nil
                    paneMotion.add(time, pane, fade: debugFade(paneView), travel: debugPaneTravel, frame: frame)
                }
                // History before the first tap: what was drawn as the run began.
                for _ in 0..<50 where watch.frames < 3 {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                report.accessibilityLabel = "run \(number + 1)"
                startSize = view.bounds.size
                tapping = true
                let background = DebugBackgroundObserver(scene: view.window?.windowScene) { [weak self] in
                    guard let self else { return }
                    if self.sidePaneUI.isAnimating { awayFlight = 1 } else if awayFlight < 0 { awayFlight = 0 }
                }
                var want = isMessagesOpen
                for index in 0..<run.count {
                    if index > 0, run.gap > 0 { try? await Task.sleep(for: .milliseconds(run.gap)) }
                    want.toggle()
                    debugTapMessagesButton()
                }
                for step in run.then {
                    try? await Task.sleep(for: .milliseconds(step.after))
                    if awaitingDividerNext {
                        awaitingDividerNext = false
                        if sidePaneUI.divider?.isActive != true { wSettling = false }
                    }
                    if step.op == "d" {
                        want = false
                        if messagesShowsInPane { closeSidePane(animated: true, cause: .user) } else { hideMessagesSurface(animated: true, cause: .user) }
                    } else if step.op == "l", let link {
                        // A link tapped in the chat on screen, as its bubble sends it. Messages
                        // closed, there is no chat to tap in.
                        let chat = messagesShowsInPane ? sidePaneUI.controller?.messages : messagesUI.surface
                        if isMessagesOpen { chat?.onOpenLink?(link) }
                        // Over the page it gives the page back; beside it, it stays.
                        if !messagesShowsInPane { want = false }
                    } else if step.op == "m", let link {
                        // A mention card tapped in the chat on screen, as `messagesOpenPost` opens one:
                        // the page gets its room, then the thread opens over a new tab on the card's page.
                        // The host is the scripted thread's (`-PlainTestCommentsHost`), else the link's.
                        if isMessagesOpen {
                            let arguments = ProcessInfo.processInfo.arguments
                            let hostIndex = arguments.firstIndex(of: "-PlainTestCommentsHost").map { $0 + 1 }
                            let host = hostIndex.flatMap { arguments.indices.contains($0) ? arguments[$0] : nil } ?? link.host() ?? ""
                            let comment = UUID(uuidString: "00000000-0000-7000-8000-0000000000cc")
                            givePageItsRoom(for: .outside, animated: false, cause: .user)
                            openSiteComments(host: host, comment: comment, mention: (link, CommentMentionSignpost(source: "card")))
                        }
                        if !messagesShowsInPane { want = false }
                    } else if step.op == "c", let link {
                        // A link sent as Site Comments sends it: asks iOS first, then opens a tab.
                        let ticket = sidePaneUI.ticket()
                        Task { await self.openLink(link, from: .comments, cause: .late(ticket, door: "debug.commentsLink")) }
                    } else if step.op == "s" {
                        // A swipe that sends Messages away: the pane's divider flung to the edge,
                        // as a drag does, through the divider's own gate (refused while the pane
                        // still moves: then nothing changes). Over the window Messages has no
                        // swipe of its own: Done.
                        if messagesShowsInPane {
                            if sidePaneDividerMayAct, isMessagesOpen, let divider = sidePaneUI.divider {
                                divider.move(to: .close, cause: .user)
                                want = false
                            }
                        } else {
                            want = false
                            hideMessagesSurface(animated: true, cause: .user)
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
                        sawW = true
                        let moved = messagesShowsInPane && (sidePaneUI.divider.map { $0.step(wider: true, cause: .user) || $0.step(wider: false, cause: .user) } ?? false)
                        if moved {
                            awaitingDividerNext = true
                        } else {
                            wSettling = false
                        }
                    } else if step.op == "h" {
                        // Beside the page, the pane switches to History, as its section picker does
                        // (`showSidePaneSection` -> `SidePaneUIState.set`). Nothing over the window.
                        if messagesShowsInPane, sidePaneUI.isRequested {
                            showSidePaneSection(.history, cause: .user)
                            want = false
                        }
                    } else if step.op == "F" {
                        // Beside the page, wait until the pane is at rest, then take the whole
                        // width (`toggleSidePaneTakeOver`) and wait for the settle to end. Does
                        // not change `want`. Nothing over the window.
                        sawF = true
                        if messagesShowsInPane {
                            for _ in 0..<120 where sidePaneUI.isAnimating || !sidePaneUI.isRequested
                                || sidePaneUI.controller?.view.isHidden != false || sidePaneUI.divider?.isActive == true {
                                try? await Task.sleep(for: .milliseconds(8))
                            }
                            if !sidePaneUI.takesOver { toggleSidePaneTakeOver(cause: .user) }
                            for _ in 0..<120 where !sidePaneUI.takesOver || sidePaneUI.divider?.isActive == true {
                                try? await Task.sleep(for: .milliseconds(8))
                            }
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
                            if messagesShowsInPane { closeSidePane(animated: true, cause: .user) } else { hideMessagesSurface(animated: true, cause: .user) }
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
                            closeSidePane(animated: true, cause: .user)
                        } else {
                            done = messagesUI.surfaceShield.debugLiftDone()
                        }
                        want = isMessagesOpen
                    } else if step.op == "L" {
                        // A finger on the list's first row where it is drawn, once Messages is
                        // within 1 pt of its place over the window, while its spring may still run:
                        // `list` when the row takes it, `shield` when the arrival's shield does.
                        // "Late" when the spring had already stopped (nothing was proven).
                        if messagesShowsInPane {
                            done = "pane"
                        } else {
                            for _ in 0..<250 where (1 - messagesUI.surfaceDriver.value) * view.bounds.height >= 1 {
                                try? await Task.sleep(for: .milliseconds(4))
                            }
                            let running = messagesUI.surfaceDriver.isRunning
                            done = debugTouchOnFirstRow() + (running ? "" : "Late")
                        }
                    } else if step.op == "M" {
                        // A finger on the list's first row where it rests, now (Messages leaving):
                        // `list` when the list takes it, which it never may while it moves away.
                        // "Late" when nothing moved any more (nothing was proven).
                        if messagesShowsInPane {
                            done = "pane"
                        } else {
                            let moving = messagesUI.surfaceDriver.isRunning
                            done = debugTouchOnFirstRow() + (moving ? "" : "Late")
                        }
                    } else if step.op == "t" {
                        // One more tap on the button, mid-way through what the steps before began
                        // (a divider's close still settling, Messages still leaving).
                        // The button asks for the opposite of what the state says now.
                        want = !isMessagesOpen
                        debugTapMessagesButton()
                    }
                }
                tapping = false
                if background.entered || view.bounds.size != startSize { cut = 1 }
                let w = !sawW ? "-" : (wSettling && !awaitingDividerNext ? "1" : "0")
                report.accessibilityLabel = "settle \(number + 1)"
                // Long enough for the slowest spring to settle, at the strips' slowed speed too.
                let pace = max(SpringDriver.debugTimeScale, 0.05)
                try? await Task.sleep(for: .seconds(2 / pace))
                // Wait (up to 10 s) until every link check started in this run has answered.
                let linksDeadline = ContinuousClock.now + .seconds(10)
                var waitedForLinks = false
                while (messagesUI.debugLinkCheckAnswers - linksAnsweredBefore) < (messagesUI.debugLinkCheckStarts - linksStartedBefore),
                      ContinuousClock.now < linksDeadline {
                    waitedForLinks = true
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if waitedForLinks {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                watch.stop()
                background.stop()
                let fades = messagesUI.debugFades?.issues ?? []
                let unseen = messagesUI.debugFades?.unseen ?? 0
                messagesUI.debugFades = nil
                let pops = surfaceMotion.pops + paneMotion.pops + fades.count
                let popAt = surfaceMotion.first != "-" ? surfaceMotion.first : paneMotion.first != "-" ? paneMotion.first : fades.first.map { "fade:" + $0 } ?? "-"
                let wide = surfaceMotion.wide + paneMotion.wide
                let startedLinks = messagesUI.debugLinkCheckStarts - linksStartedBefore
                let answeredLinks = messagesUI.debugLinkCheckAnswers - linksAnsweredBefore
                let section = sidePaneUI.isRequested ? sidePaneUI.section.rawValue : "-"
                let full = !sawF ? "-" : (messagesShowsInPane && sidePaneUI.isRequested && sidePaneUI.takesOver && sidePaneUI.divider?.isActive != true ? "1" : "0")
                report.accessibilityLabel = "rest"
                lines.append(
                    "\(run.name) want=\(want ? 1 : 0) button=\(debugMessagesButtonSelected ? 1 : 0) owner=\(isMessagesOpen ? 1 : 0) "
                        + "shown=\(debugMessagesShown ? 1 : 0) page=\(debugPageTakesTouches ? 1 : 0) mid=\(mid) pops=\(pops) popAt=\(popAt) unseen=\(unseen) cut=\(cut) away=\(awayFlight < 0 ? "-" : String(awayFlight)) w=\(w) full=\(full) section=\(section) links=\(startedLinks)/\(answeredLinks) done=\(done) "
                        + "tabs=\(session.tabs.userTabCount(private: false)) form=\(messagesShowsInPane ? "pane" : "surface") chrome=\(debugChromeShown ? 1 : 0) gone=\(debugMessagesGone ? 1 : 0) "
                        + "frames=\(watch.frames),late\(watch.late),worst\(Int((watch.worst * 1000).rounded())),wide\(wide) uncommitted=\(uncommitted) view=\(debugMessagesViewState)"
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

    /// Where a finger on the list's first row lands, routed by the window as a touch is: `list`
    /// (that row), `shield` (the arrival's shield), `inside` (something else of Messages), `page`
    /// (the page under it), `other` (anything else), or `noRow`.
    private func debugTouchOnFirstRow() -> String {
        guard let window = view.window, let surface = messagesUI.surface?.view,
              let row = Self.debugFirst(in: surface, identifier: "messages.row") else { return "noRow" }
        let point = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: window)
        guard let hit = window.hitTest(point, with: nil) else { return "page" }
        if hit is MessagesSurfaceShield { return "shield" }
        if hit.isDescendant(of: row) { return "list" }
        if hit.isDescendant(of: surface) { return "inside" }
        return hit.isDescendant(of: webContainer) ? "page" : "other"
    }

    private static func debugFirst(in view: UIView, identifier: String) -> UIView? {
        if view.accessibilityIdentifier == identifier, !view.isHidden { return view }
        for child in view.subviews { if let found = debugFirst(in: child, identifier: identifier) { return found } }
        return nil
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
        var opacityAnimated = false
        var opacityAnimation: String?
        var moved: [String] = []
        var walk: UIView? = candidate
        var depth = 0
        while let current = walk, current !== view.superview {
            guard let drawn = current.layer.presentation(), !drawn.isHidden else { return nil }
            opacity *= CGFloat(drawn.opacity)
            // For a pop's trace: which animations move the chain (depth:key).
            for key in current.layer.animationKeys() ?? [] {
                moved.append("\(depth):\(key.suffix(14))")
                if !opacityAnimated, let animation = current.layer.animation(forKey: key), Self.debugAnimatesOpacity(animation) {
                    opacityAnimated = true
                    opacityAnimation = animation.beginTime > 0
                        ? "\(key)|\(animation.beginTime)"
                        : "\(key)|\(ObjectIdentifier(animation))"
                }
            }
            if let mask = current.layer.mask, let keys = mask.animationKeys(), !keys.isEmpty { moved.append("\(depth):mask") }
            walk = current.superview
            depth += 1
        }
        guard let drawn = candidate.layer.presentation() else { return nil }
        var rect = drawn.convert(drawn.bounds, to: root)
        if let mask = drawn.mask { rect = rect.intersection(drawn.convert(mask.frame, to: root)) }
        guard !rect.isNull else { return nil }
        return .init(
            rect: rect, opacity: opacity, root: root.bounds,
            moved: moved.joined(separator: "+"), opacityAnimated: opacityAnimated,
            opacityAnimation: opacityAnimation
        )
    }

    /// True when `animation` can change a layer's opacity: an opacity property animation,
    /// a group containing one, or any transition.
    private static func debugAnimatesOpacity(_ animation: CAAnimation) -> Bool {
        if animation is CATransition { return true }
        if let property = animation as? CAPropertyAnimation { return property.keyPath == "opacity" }
        if let group = animation as? CAAnimationGroup {
            return group.animations?.contains { debugAnimatesOpacity($0) } == true
        }
        return false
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

/// Records whether the run's window scene entered the background while the run was tapping, and
/// calls `onReturn` when it comes back to the foreground.
@MainActor
private final class DebugBackgroundObserver: NSObject {
    private(set) var entered = false
    private let onReturn: @MainActor () -> Void

    init(scene: UIScene?, onReturn: @escaping @MainActor () -> Void = {}) {
        self.onReturn = onReturn
        super.init()
        guard let scene else { return }
        NotificationCenter.default.addObserver(
            self, selector: #selector(didEnterBackground),
            name: UIScene.didEnterBackgroundNotification, object: scene
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(willEnterForeground),
            name: UIScene.willEnterForegroundNotification, object: scene
        )
    }

    @objc private func didEnterBackground() {
        entered = true
    }

    @objc private func willEnterForeground() {
        onReturn()
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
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
/// - Opacity, as drawn: a coarse backstop only (`DebugOpacityBackstop`); the fades are checked
///   as the app asks for them (`DebugFadeCheck`).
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
        /// Some layer on its chain carries an animation that can change opacity.
        var opacityAnimated = false
        /// Id of the first opacity-changing animation on the chain (key plus beginTime), or nil.
        var opacityAnimation: String?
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
    private var opacityBackstop = DebugOpacityBackstop()
    private var steadyOpacity = DebugSteadyOpacity()
    private var opacityReversal = DebugOpacityReversal()
    private var opacityEdges = DebugOpacityEdges()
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
            opacityBackstop.reset()
            steadyOpacity.reset()
            opacityReversal.reset()
            opacityEdges.reset()
            return
        }
        // How far apart the two frames were made: at most `long`, at least `short`.
        let (short, long) = time.since(previous.time)
        let omega = Self.omega, slack = Self.slack, pull = omega * omega * travel
        switch (previous.sample, sample) {
        case (nil, nil):
            speed = nil
            speedFromRest = nil
            opacityBackstop.reset()
            steadyOpacity.reset()
            opacityReversal.reset()
            opacityEdges.reset()
        case (nil, let now?):
            speed = nil
            speedFromRest = (pull * slack * long, long)
            opacityBackstop.reset()
            steadyOpacity.reset()
            opacityReversal.reset()
            opacityEdges.reset()
            let reach = 0.5 * pull * long * long * slack + 2
            if now.depth > reach, now.opacity > 0.05 + 12 * long {
                pop("in,f\(frame),d\(Int(now.depth)),max\(Int(reach)),o\(Self.text(now.opacity))")
            }
        case (let before?, nil):
            speed = nil
            speedFromRest = nil
            opacityBackstop.reset()
            steadyOpacity.reset()
            opacityReversal.reset()
            opacityEdges.reset()
            if before.depth > 0, before.opacity > 0.05 + 12 * long {
                pop("out,f\(frame),d\(Int(before.depth)),o\(Self.text(before.opacity))")
            }
        case (let before?, let now?):
            guard before.root.size == now.root.size else {
                speed = nil
                speedFromRest = nil
                opacityBackstop.reset()
                steadyOpacity.reset()
                opacityReversal.reset()
                opacityEdges.reset()
                return
            }
            if steadyOpacity.isEmpty { _ = steadyOpacity.add(before.opacity, animated: before.opacityAnimated, at: previous.time.read) }
            if steadyOpacity.add(now.opacity, animated: now.opacityAnimated, at: time.read) {
                pop("snap,f\(frame),\(Self.text(before.opacity))>\(Self.text(now.opacity))")
            }
            if before.opacityAnimated || now.opacityAnimated {
                if opacityBackstop.isEmpty { _ = opacityBackstop.add(before.opacity, at: previous.time.read) }
                if opacityBackstop.add(now.opacity, at: time.read) {
                    pop("opacity,f\(frame),\(Self.text(before.opacity))>\(Self.text(now.opacity))")
                }
            } else {
                opacityBackstop.reset()
            }
            if opacityReversal.isEmpty { _ = opacityReversal.add(before.opacity, animation: before.opacityAnimation) }
            if opacityReversal.add(now.opacity, animation: now.opacityAnimation) {
                pop("reverse,f\(frame),\(Self.text(before.opacity))>\(Self.text(now.opacity))")
            }
            if opacityEdges.isEmpty { _ = opacityEdges.add(before.opacity, animation: before.opacityAnimation, at: previous.time.read) }
            if opacityEdges.add(now.opacity, animation: now.opacityAnimation, at: time.read) {
                pop("edge,f\(frame),\(Self.text(before.opacity))>\(Self.text(now.opacity))")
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

/// The coarse check on opacity as drawn, a backstop only: no change larger than 0.75 between
/// samples at most 50 ms apart (a fade at the 12-a-second limit moves at most 0.6 in that time,
/// Reduce Motion's 0.43). Samples further apart are not compared: a slow or dropped update is no
/// pop (Codex r75). What the app asks of the opacity is checked as asked (`DebugFadeCheck`); a
/// sample read a frame late is no pop here (17-motion probe, 2026-12-11: .63, .64, .86).
/// Samples are dated by when they were read (a frame read late shows the opacity at its read,
/// 17-motion 2026-12-12: 0.28 then 0.96 read 100 ms later).
struct DebugOpacityBackstop {
    static let most: CGFloat = 0.75
    static let window: CFTimeInterval = 0.05
    private var samples: [(opacity: CGFloat, time: CFTimeInterval)] = []

    var isEmpty: Bool { samples.isEmpty }

    mutating func reset() { samples = [] }

    /// Adds a frame's opacity, drawn at `time`; true when it is a pop.
    mutating func add(_ opacity: CGFloat, at time: CFTimeInterval) -> Bool {
        samples.removeAll { time - $0.time > Self.window + 0.001 }
        defer { samples.append((opacity, time)) }
        return samples.contains { abs(opacity - $0.opacity) > Self.most }
    }
}

/// Opacity with no opacity animation on the chain must stay steady: any step over 0.02 between two
/// un-animated frames is a snap, regardless of read timing.
/// - Catches flashes during an ordinary spring (e.g. 1 -> 0.5 -> 1) below the backstop's 0.75 (Codex SR31).
/// - Catches discrete snaps even when a read stall expires the read-dated backstop (Codex r78).
/// - Reserves the relaxed backstop for actual opacity animations, pairing with `DebugFadeCheck`'s post-background check (Codex r78).
/// - When an opacity animation disappears, a step over 12/s * interval + 0.02 is a snap (premature fade end, Codex r79).
struct DebugSteadyOpacity {
    static let most: CGFloat = 0.02
    private var last: (opacity: CGFloat, animated: Bool, time: CFTimeInterval)?

    var isEmpty: Bool { last == nil }

    mutating func reset() { last = nil }

    /// Adds a frame's opacity, whether an opacity animation was on the chain, and its read time; true when it is a snap.
    mutating func add(_ opacity: CGFloat, animated: Bool, at time: CFTimeInterval) -> Bool {
        defer { last = (opacity, animated, time) }
        guard let last, !animated else { return false }
        if !last.animated { return abs(opacity - last.opacity) > Self.most }
        let interval = max(time - last.time, 1.0 / 60)
        return abs(opacity - last.opacity) > DebugFadeCheck.limit * CGFloat(interval) + Self.most
    }
}

/// Opacity must not reverse direction mid-fade (or while un-animated): while the opacity animation
/// id stays the same (including `nil`), once opacity moves by more than 0.01 it sets a direction,
/// and any later move against that direction by more than 0.03 from the extreme reached since is a
/// pop. A new animation id resets the check.
struct DebugOpacityReversal {
    static let step: CGFloat = 0.01
    static let reversal: CGFloat = 0.03
    private var state: (animation: String?, anchor: CGFloat, direction: Int, extreme: CGFloat)?

    var isEmpty: Bool { state == nil }

    mutating func reset() { state = nil }

    /// Adds a frame's drawn opacity and opacity-animation id; true when it reverses.
    mutating func add(_ opacity: CGFloat, animation: String?) -> Bool {
        guard var current = state, current.animation == animation else {
            state = (animation, opacity, 0, opacity)
            return false
        }
        if current.direction == 0 {
            let delta = opacity - current.anchor
            if abs(delta) > Self.step {
                current.direction = delta > 0 ? 1 : -1
                current.extreme = opacity
                state = current
            }
            return false
        }
        if current.direction > 0 {
            if opacity > current.extreme {
                current.extreme = opacity
                state = current
                return false
            }
            if current.extreme - opacity > Self.reversal {
                current.direction = -1
                current.extreme = opacity
                state = current
                return true
            }
            return false
        } else {
            if opacity < current.extreme {
                current.extreme = opacity
                state = current
                return false
            }
            if opacity - current.extreme > Self.reversal {
                current.direction = 1
                current.extreme = opacity
                state = current
                return true
            }
            return false
        }
    }
}

/// Opacity across an opacity-animation boundary (none->A, A->B, A->none) must stay continuous:
/// whenever `opacityAnimation` changes between two samples, the new opacity must be within
/// `12 * max(readInterval, 1/60) + 0.02` of the previous sample, else it pops (second round 33:
/// catches a flash masked by back-to-back opacity animations).
struct DebugOpacityEdges {
    static let slack: CGFloat = 0.02
    private var last: (opacity: CGFloat, animation: String?, time: CFTimeInterval)?

    var isEmpty: Bool { last == nil }

    mutating func reset() { last = nil }

    /// Adds a frame's drawn opacity, opacity-animation id, and read time; true when an animation-id
    /// boundary jumps past the allowed rate.
    mutating func add(_ opacity: CGFloat, animation: String?, at time: CFTimeInterval) -> Bool {
        defer { last = (opacity, animation, time) }
        guard let last, animation != last.animation else { return false }
        let interval = max(time - last.time, 1.0 / 60)
        return abs(opacity - last.opacity) > DebugFadeCheck.limit * CGFloat(interval) + Self.slack
    }
}

/// What the app asked of the surface's opacity (Reduce Motion's fade), checked as asked, not as
/// sampled: each fade's from and to values, duration and timing, and the state it was asked for.
/// - `fast`: the fade's curve at its steepest moves faster than 12 a second.
/// - `against`: it heads away from what the state wants, when asked or, while it is the surface's
///   last move, at any two frames running.
/// - `jump`: a fade that turns another around starts away from where the one before had the
///   opacity at that time (more than one frame at the limit), in the layer's own time, from when
///   Core Animation began it (its `beginTime` once committed, read the next frame: Codex r75). One
///   replaced before it began never moved: it is where it started. A limit: a fade replaced after
///   it began but before a frame read its begin is taken as never begun (Codex r76, non-blocking).
/// - `drawn`: while a committed fade runs (`[start, start + duration + 1/60]`), the drawn opacity
///   left the fade's curve by more than 0.25 (a fade cut short or a mid-fade dip; at most once per
///   fade: Codex r79, second round 32).
/// A fade asked while the app is in the background (`seen` false) is not judged for `jump` and
/// starts no timeline: what is drawn once the app is back is judged frame by frame
/// (testLeavingTheAppMidWay on 17-motion, 2026-12-12: four `jump,from1.00,was0.00`).
struct DebugFadeCheck {
    struct Fade {
        /// When Core Animation began it, in the layer's time (a slowed window keeps its pace);
        /// nil until it is committed (`began(at:)`).
        var start: CFTimeInterval?
        var from: CGFloat
        var to: CGFloat
        var duration: CFTimeInterval
        /// Its timing's control points; nil: linear.
        var timing: (CGPoint, CGPoint)?
    }

    static let limit: CGFloat = 12
    private(set) var issues: [String] = []
    private(set) var unseen = 0
    private var last: Fade?
    /// The last fade is the surface's last move (no draw without a fade came after it).
    private var current = false
    private var previousCurrent = false
    private var againstFrames = 0
    /// Whether a `drawn` issue was already recorded for the current fade.
    private var flaggedDrawn = false
    /// The last opacity drawn on screen for the surface, in the layer's time.
    private var lastDrawn: (opacity: CGFloat, time: CFTimeInterval)?

    /// The surface was drawn again for a change: what follows (a fade, or none) is its move now.
    mutating func rendered() {
        previousCurrent = current
        current = false
    }

    /// What the surface drew on a frame, in the layer's time: re-establishes continuity for the
    /// first fade after the background when no fade timeline is left (Codex r78), and checks an
    /// active committed fade against its own curve (Codex r79, second round 32).
    mutating func drawn(_ opacity: CGFloat, at time: CFTimeInterval) {
        lastDrawn = (opacity, time)
        guard current, !flaggedDrawn, let last, let start = last.start,
              time >= start, time <= start + last.duration + 1.0 / 60 else { return }
        let expected = Self.value(of: last, at: time)
        if abs(opacity - expected) > 0.25 {
            flaggedDrawn = true
            issues.append("drawn,o\(Self.text(opacity)),want\(Self.text(expected))")
        }
    }

    /// A fade asked for at `now` (the layer's time), its `start` nil until it begins.
    mutating func requested(_ fade: Fade, at now: CFTimeInterval, wanted: Bool, seen: Bool) {
        let end: CGFloat = wanted ? 1 : 0
        if fade.to != end { issues.append("against,to\(Self.text(fade.to)),want\(wanted ? 1 : 0)") }
        let rate = fade.duration > 0 ? abs(fade.to - fade.from) / CGFloat(fade.duration) * Self.steepest(fade.timing) : .infinity
        if rate > Self.limit { issues.append("fast,\(Self.text(rate))") }
        guard seen else {
            unseen += 1
            last = nil
            current = false
            previousCurrent = false
            againstFrames = 0
            flaggedDrawn = false
            lastDrawn = nil
            return
        }
        if let last, previousCurrent {
            let expected = Self.value(of: last, at: now)
            if abs(fade.from - expected) > Self.limit / 60 {
                issues.append("jump,from\(Self.text(fade.from)),was\(Self.text(expected))")
            }
        } else if let drawn = lastDrawn {
            if abs(fade.from - drawn.opacity) > Self.limit * CGFloat(max(now - drawn.time, 0)) + Self.limit / 60 {
                issues.append("jump,from\(Self.text(fade.from)),drawn\(Self.text(drawn.opacity))")
            }
        }
        last = fade
        current = true
        againstFrames = 0
        flaggedDrawn = false
    }

    /// The surface's opacity animation as committed: its `beginTime` (0 until it is) dates the
    /// last fade asked for.
    mutating func began(at beginTime: CFTimeInterval) {
        guard beginTime > 0, current, last?.start == nil else { return }
        last?.start = beginTime
    }

    /// One frame: what the state wants of the surface now.
    mutating func frame(wanted: Bool) {
        guard current, let last else { return }
        againstFrames = last.to != (wanted ? 1 : 0) ? againstFrames + 1 : 0
        if againstFrames == 2 { issues.append("against,frames,to\(Self.text(last.to)),want\(wanted ? 1 : 0)") }
    }

    /// The opacity the fade asks for at `time` (its layer's time).
    static func value(of fade: Fade, at time: CFTimeInterval) -> CGFloat {
        guard let start = fade.start else { return fade.from }
        guard fade.duration > 0 else { return fade.to }
        let x = CGFloat(min(max((time - start) / fade.duration, 0), 1))
        return fade.from + (fade.to - fade.from) * progress(at: x, fade.timing)
    }

    /// The curve's progress at the share `x` of its time.
    static func progress(at x: CGFloat, _ timing: (CGPoint, CGPoint)?) -> CGFloat {
        guard let (p1, p2) = timing else { return x }
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<40 {
            let t = (low + high) / 2
            if bezier(t, p1.x, p2.x) < x { low = t } else { high = t }
        }
        return bezier((low + high) / 2, p1.y, p2.y)
    }

    /// The curve's steepest slope (progress over the share of time): 1 when linear, about 1.72
    /// for ease in and out.
    static func steepest(_ timing: (CGPoint, CGPoint)?) -> CGFloat {
        guard let (p1, p2) = timing else { return 1 }
        var most: CGFloat = 0
        let steps = 400
        for index in 0..<steps {
            let a = CGFloat(index) / CGFloat(steps), b = CGFloat(index + 1) / CGFloat(steps)
            let dx = bezier(b, p1.x, p2.x) - bezier(a, p1.x, p2.x)
            if dx > 0 { most = max(most, (bezier(b, p1.y, p2.y) - bezier(a, p1.y, p2.y)) / dx) }
        }
        return most
    }

    /// The timing's control points.
    static func points(_ timing: CAMediaTimingFunction?) -> (CGPoint, CGPoint)? {
        guard let timing else { return nil }
        var one: [Float] = [0, 0], two: [Float] = [0, 0]
        timing.getControlPoint(at: 1, values: &one)
        timing.getControlPoint(at: 2, values: &two)
        return (CGPoint(x: CGFloat(one[0]), y: CGFloat(one[1])), CGPoint(x: CGFloat(two[0]), y: CGFloat(two[1])))
    }

    private static func bezier(_ t: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
        3 * (1 - t) * (1 - t) * t * a + 3 * (1 - t) * t * t * b + t * t * t
    }

    private static func text(_ value: CGFloat) -> String { String(format: "%.2f", value) }
}
#endif
