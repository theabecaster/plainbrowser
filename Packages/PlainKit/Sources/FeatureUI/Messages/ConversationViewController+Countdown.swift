#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import PerfSignposts
import UIKit

// Countdowns in the conversation (docs/research/chat-timer-plan.md §4.1; docs/state-rules.md,
// "Messages: countdowns"): the answers, the sender's changes, Nudge, the ticker that moves the
// visible times once a second, and the menus.
extension ConversationViewController {
    /// Answers from the bubble's capsule, a menu or VoiceOver. The capsules fold into the face as
    /// the row is measured again (`Motion.content`, a crossfade under Reduce Motion).
    func answerCountdown(_ answer: CountdownAnswer?, on message: ChatMessage) {
        guard let c = message.countdown, !c.isMine, c.isRunning(at: Date()) else { return }
        animateNextLayout = true
        model.answerCountdown(answer, on: message.id, in: conversationID)
    }

    func changeCountdown(_ change: ChatCountdownChange, of message: ChatMessage) {
        guard let c = message.countdown, c.isMine else { return }
        model.changeCountdown(change, on: message.id, in: conversationID)
    }

    /// Nudge (§4.1, L5): the mentions of who said Late or nothing go into the composer, for the
    /// sender to finish and send. Nothing is sent by itself.
    func nudge(for message: ChatMessage) {
        let handles = nudgeHandles(for: message)
        guard !handles.isEmpty else { return }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownNudge, "\(handles.count)")
        let mentions = handles.map { "@" + $0 }.joined(separator: " ") + " "
        let current = composer.textView.text ?? ""
        composer.textView.text = current.isEmpty ? mentions : current + (current.hasSuffix(" ") ? "" : " ") + mentions
        composer.textViewDidChange(composer.textView)
        composer.textView.becomeFirstResponder()
    }

    /// Who a Nudge names (§14 L5): the sender's countdown from zero until settle, the current
    /// members who said Late or nothing. Read from the chat's members now, so it is there the moment
    /// zero passes on screen (code review 19), with the engine's list as it read it.
    func nudgeHandles(for message: ChatMessage) -> [String] {
        guard let c = message.countdown, c.isMine, c.isNow(at: Date()) else { return [] }
        let answered = Dictionary(c.answers.map { ($0.person.id, $0.answer) }, uniquingKeysWith: { a, _ in a })
        let members = model.members(of: conversationID).filter { !$0.isMe }
        let fromMembers = members.compactMap { m -> String? in
            let a = answered[m.person.id]
            return a == nil || a == .late ? m.person.handle : nil
        }
        return Array(Set(fromMembers.isEmpty ? c.nudgeHandles : fromMembers)).sorted()
    }

    /// The menu's countdown items (§4.1): the sender's +5 Min, Cancel Countdown and Nudge; a
    /// recipient's answers while it runs (checked on theirs).
    func countdownMenuItems(for message: ChatMessage) -> [UIMenuElement] {
        guard let c = message.countdown, !message.isCovered else { return [] }
        let now = Date()
        var items: [UIMenuElement] = []
        if c.isMine {
            if c.canExtend, c.isRunning(at: now) {
                let extend = UIAction(title: CountdownWording.addFive, image: UIImage(systemName: "goforward.plus")) { [weak self] _ in
                    self?.changeCountdown(.extend, of: message)
                }
                extend.accessibilityIdentifier = "chat.menu.countdown.extend"
                items.append(extend)
            }
            if c.canCancel, c.isRunning(at: now) {
                let cancel = UIAction(title: CountdownWording.cancel, image: UIImage(systemName: "timer"), attributes: .destructive) { [weak self] _ in
                    self?.changeCountdown(.cancel, of: message)
                }
                cancel.accessibilityIdentifier = "chat.menu.countdown.cancel"
                items.append(cancel)
            }
            if !nudgeHandles(for: message).isEmpty {
                let nudge = UIAction(title: CountdownWording.nudge, image: UIImage(systemName: "hand.wave")) { [weak self] _ in
                    self?.nudge(for: message)
                }
                nudge.accessibilityIdentifier = "chat.menu.countdown.nudge"
                items.append(nudge)
            }
        } else if c.isRunning(at: now) {
            for answer in CountdownAnswer.allCases {
                let action = UIAction(title: CountdownWording.answer(answer)) { [weak self] _ in
                    self?.answerCountdown(c.myAnswer == answer ? nil : answer, on: message)
                }
                action.state = c.myAnswer == answer ? .on : .off
                action.accessibilityIdentifier = "chat.menu.countdown.\(answer.rawValue)"
                items.append(action)
            }
        }
        return items.isEmpty ? [] : [UIMenu(options: .displayInline, children: items)]
    }

    /// Answers (a tap on the faces): the names by answer; a recipient changes theirs there.
    func answersMenuItems(for message: ChatMessage) -> [UIMenuElement] {
        guard let c = message.countdown else { return [] }
        Signposts.signposter.emitEvent(Signposts.messagesSeenList, "countdown")
        var sections: [UIMenuElement] = []
        for answer in CountdownAnswer.allCases {
            let people = c.answers.filter { $0.answer == answer }
            guard !people.isEmpty else { continue }
            let rows = people.map { UIAction(title: $0.person.name, subtitle: $0.person.handleLine) { _ in } }
            sections.append(UIMenu(title: CountdownWording.answer(answer), options: .displayInline, children: rows))
        }
        sections += countdownMenuItems(for: message).filter { _ in !c.isMine }
        return sections
    }

    /// VoiceOver's countdown actions (§14 A2).
    func countdownAccessibilityActions(for message: ChatMessage) -> [UIAccessibilityCustomAction] {
        guard let c = message.countdown, !message.isCovered else { return [] }
        let now = Date()
        var out: [UIAccessibilityCustomAction] = []
        func add(_ name: String, _ run: @escaping () -> Void) {
            out.append(UIAccessibilityCustomAction(name: name) { _ in
                run()
                return true
            })
        }
        if !c.isMine, c.isRunning(at: now) {
            for answer in CountdownAnswer.allCases { add(CountdownWording.answer(answer)) { [weak self] in self?.answerCountdown(answer, on: message) } }
        }
        if c.canExtend, c.isRunning(at: now) { add(CountdownWording.addFive) { [weak self] in self?.changeCountdown(.extend, of: message) } }
        if c.canCancel, c.isRunning(at: now) { add(CountdownWording.cancel) { [weak self] in self?.changeCountdown(.cancel, of: message) } }
        if !nudgeHandles(for: message).isEmpty { add(CountdownWording.nudge) { [weak self] in self?.nudge(for: message) } }
        if !c.answers.isEmpty, c.isRunning(at: now) || c.isNow(at: now) {
            // Answers' menu to VoiceOver: the names by answer, said.
            // The others by name, then the user's own: never an empty announcement.
            let spoken = ([CountdownWording.answersSpoken(c)] + [c.myAnswer.map(CountdownWording.yourAnswer)].compactMap { $0 })
                .filter { !$0.isEmpty }.joined(separator: ", ")
            if !spoken.isEmpty {
                add(CountdownWording.answers) { UIAccessibility.post(notification: .announcement, argument: spoken) }
            }
        }
        return out
    }

    // MARK: The ticker

    /// Once a second while the conversation is on screen and shows a countdown that counts or
    /// says "Now": the visible times move on (only their text; the ring is Core Animation's). A
    /// row whose moment needs a new layout (settle) is measured again. Stops with nothing to count
    /// (ui-motion §5.6: loops only on screen).
    func updateCountdownTicker(_ messages: [ChatMessage]? = nil) {
        if let messages {
            latestCountdowns = messages.compactMap(\.countdown)
        }
        // Not shown, or the view has not loaded or is not in a window: stop without touching
        // `view` (which would load it) or reading messages (Neon review B #15).
        guard isSurfaceShown, viewIfLoaded?.window != nil else {
            stopCountdownTicker()
            return
        }
        // Rows on screen whose countdown moved on while the chat was away are measured again.
        for case let cell as ChatMessageCell in collectionView.visibleCells { remeasureIfCountdownMovedOn(cell) }
        let now = Date()
        let countdowns = latestCountdowns ?? shownMessages().compactMap(\.countdown)
        let counting = countdowns.contains { $0.isRunning(at: now) || $0.isNow(at: now) }
        guard counting else {
            stopCountdownTicker()
            return
        }
        startCountdownTicker(now: now)
    }

    /// A row shown again whose countdown moved on since it was measured (it settled off screen,
    /// or while the chat was away): measured again, so its answers never outlive the phase that
    /// shows them.
    func remeasureIfCountdownMovedOn(_ cell: ChatMessageCell) {
        guard let layout = cell.layout, layout.countdownPhase != .none,
              ChatMeasureCache.CountdownPhase.of(layout.row, at: Date()) != layout.countdownPhase else { return }
        if heldMessage != nil {
            countdownMeasureWaits = true
        } else {
            measure(shownMessages(), width: columnWidth)
        }
    }

    /// Starts the ticker when a counting row scrolls onto screen, without re-reading the history.
    func startCountdownTickerIfNeeded(for countdown: ChatCountdown) {
        guard countdownTicker == nil, isSurfaceShown, viewIfLoaded?.window != nil else { return }
        let now = Date()
        guard countdown.isRunning(at: now) || countdown.isNow(at: now) else { return }
        startCountdownTicker(now: now)
    }

    func stopCountdownTicker() {
        countdownTicker?.invalidate()
        countdownTicker = nil
    }

    private func startCountdownTicker(now: Date) {
        guard countdownTicker == nil else { return }
        // On the next whole second, so every bubble ticks together and never drifts a frame.
        let timer = Timer(fire: Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970)), interval: 1, repeats: true) { [weak self] timer in
            let alive = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                self.tickCountdowns()
                return true
            }
            if !alive { timer.invalidate() }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        countdownTicker = timer
    }

    private func tickCountdowns() {
        guard isSurfaceShown, viewIfLoaded?.window != nil else {
            stopCountdownTicker()
            return
        }
        let now = Date()
        var remeasure = false
        let interval = Signposts.signposter.beginInterval(Signposts.messagesCountdownTick)
        var touched = 0
        var counting = false
        for cell in collectionView.visibleCells {
            guard let cell = cell as? ChatMessageCell, let c = cell.countdown else { continue }
            touched += 1
            if cell.tickCountdown(now: now, held: heldMessage != nil && cell.message?.id == heldMessage) { remeasure = true }
            if c.isRunning(at: now) || c.isNow(at: now) { counting = true }
            #if DEBUG
            if cell.message?.id == holdProbeMessage { holdProbeTicks += 1 }
            #endif
        }
        Signposts.signposter.endInterval(Signposts.messagesCountdownTick, interval, "\(touched)")
        #if DEBUG
        publishHoldProbe()
        #endif
        if remeasure, heldMessage != nil {
            countdownMeasureWaits = true
        } else if remeasure {
            animateNextLayout = true
            measure(shownMessages(), width: columnWidth)
        }
        refreshComposerCountdowns()
        // Nothing on screen counts: the ticker stops; a scroll or a change starts it again
        // (`startCountdownTickerIfNeeded` / `updateCountdownTicker`), never the whole history read
        // every second (code review 22).
        if !counting {
            stopCountdownTicker()
        }
    }

    #if DEBUG
    private static let holdProbeOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainHoldProbe")

    /// The held message's countdown as drawn, for a UI test (`-PlainHoldProbe`): one element in
    /// the conversation's window and one in the window the menu lifted the message into, both
    /// `plainHoldProbe`, read while the menu is up and after it closes.
    func publishHoldProbe() {
        guard Self.holdProbeOn, let id = holdProbeMessage else { return }
        let visible = collectionView.visibleCells.lazy.compactMap { $0 as? ChatMessageCell }.first { $0.message?.id == id }
        let cell = visible ?? holdProbeCell
        let value = "visible \(visible != nil ? 1 : 0) ticks \(holdProbeTicks) menu \(menuMessage == id ? 1 : 0) landed \(menuLandings) "
            + (cell?.countdownHoldProbe() ?? "time none")
        var windows: [UIWindow] = []
        for window in [view.window, cell?.liftView.window].compactMap(\.self) where !windows.contains(where: { $0 === window }) {
            windows.append(window)
        }
        holdProbeMarks.removeAll { mark in
            guard let window = mark.window, windows.contains(where: { $0 === window }) else {
                mark.removeFromSuperview()
                return true
            }
            return false
        }
        for window in windows where !holdProbeMarks.contains(where: { $0.window === window }) {
            let mark = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            mark.isUserInteractionEnabled = false
            mark.isAccessibilityElement = true
            mark.accessibilityIdentifier = "plainHoldProbe"
            mark.accessibilityLabel = "Hold probe"
            window.addSubview(mark)
            holdProbeMarks.append(mark)
        }
        for mark in holdProbeMarks { mark.accessibilityValue = value }
    }
    #endif
}
#endif
