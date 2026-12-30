#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import PerfSignposts
import UIKit
import os


/// An answer tapped on a countdown that the bubble has not shown yet.
struct CountdownAnswerWait {
    let answer: CountdownAnswer
    let interval: OSSignpostIntervalState
    let limit: Task<Void, Never>
}

extension ConversationViewController {
    /// Answers from the bubble's capsule, a menu or VoiceOver.
    func answerCountdown(_ answer: CountdownAnswer?, on message: ChatMessage) {
        guard let c = message.countdown, !c.isMine, c.isRunning(at: Date()) else { return }
        // Taps while an answer is being taken do nothing, so they cannot pile up.
        if countdownAnswersWaiting[message.id] != nil {
            // A row not drawn since is never told, so the chat's own copy decides.
            let shown = model.messages(in: conversationID).last(where: { $0.id == message.id })?.countdown?.myAnswer != nil
            // A tap on buttons still drawn waiting does nothing, even once the answer is in; one that takes
            // the answer back goes on.
            let drawnWaiting = countdownCell(for: message.id)?.isShowingCountdownWait ?? false
            if shown { endCountdownAnswerWait(on: message.id, shown: true) }
            if !shown || drawnWaiting {
                Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswerPending, "ignored")
                return
            }
        }
        // The tapped button waits and the others step back until the bubble has the answer.
        if let answer, c.myAnswer == nil {
            beginCountdownAnswerWait(answer, on: message.id)
        }
        animateNextLayout = true
        // The one-time line fades with the buttons in the answer's own layout.
        if answer != nil { endCountdownIntro(remeasure: false) }
        model.answerCountdown(answer, on: message.id, in: conversationID)
    }

    // MARK: An answer being taken (countdown-answer-pending, owner 2026-12-19)

    private func beginCountdownAnswerWait(_ answer: CountdownAnswer, on id: UUID) {
        let interval = Signposts.signposter.beginInterval(Signposts.messagesCountdownAnswerPending, id: Signposts.signposter.makeSignpostID())
        let limit = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.messagesCountdownAnswerPendingLimit))
            guard !Task.isCancelled else { return }
            self?.endCountdownAnswerWait(on: id, shown: false)
        }
        countdownAnswersWaiting[id] = CountdownAnswerWait(answer: answer, interval: interval, limit: limit)
        countdownCell(for: id)?.showCountdownWaiting(answer)
    }

    /// Nil once the bubble has an answer: the wait ends there and the bubble's own change plays.
    func countdownAnswerWaiting(on message: ChatMessage) -> CountdownAnswer? {
        guard let wait = countdownAnswersWaiting[message.id] else { return nil }
        if let c = message.countdown, c.myAnswer != nil || !c.isRunning(at: Date()) {
            endCountdownAnswerWait(on: message.id, shown: true)
            return nil
        }
        return wait.answer
    }

    /// `shown`: the bubble has the answer, or the countdown ended. False at the limit without it: the
    /// answers come back with the failed cue.
    func endCountdownAnswerWait(on id: UUID, shown: Bool) {
        guard let wait = countdownAnswersWaiting.removeValue(forKey: id) else { return }
        wait.limit.cancel()
        // At the limit the bubble may have it after all (a row not on screen is never drawn).
        let taken = shown || model.messages(in: conversationID).last(where: { $0.id == id })?.countdown?.myAnswer == wait.answer
        guard !taken else {
            Signposts.signposter.endInterval(Signposts.messagesCountdownAnswerPending, wait.interval, "taken")
            return
        }
        Signposts.signposter.endInterval(Signposts.messagesCountdownAnswerPending, wait.interval, "refused")
        Haptic.failed.play(in: view)
        if let cell = countdownCell(for: id) {
            cell.showCountdownRefused(wait.answer)
        } else {
            countdownAnswersRefused[id] = wait.answer
        }
    }

    func takeCountdownRefusal(on id: UUID) -> CountdownAnswer? {
        countdownAnswersRefused.removeValue(forKey: id)
    }

    private func countdownCell(for id: UUID) -> ChatMessageCell? {
        collectionView.visibleCells.lazy.compactMap { $0 as? ChatMessageCell }.first { $0.message?.id == id }
    }

    // MARK: The one-time moment (owner, 2026-12-16, countdown-answers-clear)

    /// Asks once as the chat loads whether this account has had the moment. An answer or a close
    /// meanwhile wins over the read.
    func loadCountdownIntro() {
        countdownIntroCheckedAt = Date()
        Task { [weak self] in
            guard let self else { return }
            let due = await self.model.countdownIntroDue()
            guard due, !self.countdownIntroDue, !self.countdownIntroEnded else { return }
            self.countdownIntroDue = true
            self.remeasureForIntro()
        }
    }

    /// Another phone of the account may have had the moment meanwhile (read at most every
    /// `messagesCountdownIntroRecheck`): the line then goes here too, without counting as seen here.
    func recheckCountdownIntro() {
        guard countdownIntroDue, !countdownIntroEnded else { return }
        let now = Date()
        if let last = countdownIntroCheckedAt, now.timeIntervalSince(last) < FixedChoices.messagesCountdownIntroRecheck { return }
        countdownIntroCheckedAt = now
        Task { [weak self] in
            guard let self else { return }
            let due = await self.model.countdownIntroDue()
            guard !due, self.countdownIntroDue, !self.countdownIntroEnded else { return }
            self.countdownIntroEnded = true
            self.countdownIntroDue = false
            self.countdownIntroMessage = nil
            self.remeasureForIntro()
        }
    }

    private func remeasureForIntro() {
        guard !measuredMessages.isEmpty, measuredWidth > 0 else { return }
        measure(measuredMessages, patches: measuredPatches, width: measuredWidth)
    }

    /// The newest countdown in the measured window this account can answer carries the line. Never
    /// moved to a later one.
    func pickCountdownIntro(in messages: [ChatMessage], patches: [UUID: HiddenPatch] = [:]) {
        guard countdownIntroDue, !countdownIntroEnded else {
            countdownIntroMessage = nil
            return
        }
        recheckCountdownIntro()
        let now = Date()
        // As shown: a covered countdown never takes the line.
        let window = HiddenPatch.apply(patches, to: messages.suffix(FixedChoices.messagesMeasureWindow))
        if let id = countdownIntroMessage {
            if let shown = window.last(where: { $0.id == id }), Self.introEligible(shown, now: now) { return }
            countdownIntroMessage = nil
            return
        }
        guard !countdownIntroPicked else { return }
        countdownIntroMessage = window.last(where: { Self.introEligible($0, now: now) })?.id
        if countdownIntroMessage != nil { countdownIntroPicked = true }
    }

    nonisolated static func introEligible(_ message: ChatMessage, now: Date) -> Bool {
        guard let c = message.countdown, !message.isCovered else { return false }
        return !c.isMine && c.myAnswer == nil && c.isRunning(at: now)
    }

    nonisolated static func withCountdownIntro(_ messages: [ChatMessage], on id: UUID?) -> [ChatMessage] {
        guard let id, let i = messages.lastIndex(where: { $0.id == id }), messages[i].countdown != nil else { return messages }
        var out = messages
        out[i].countdown?.intro = true
        return out
    }

    /// The moment counts as seen, and its sweep plays once.
    func countdownIntroWillDisplay(_ cell: ChatMessageCell) {
        // Not under a post or a page.
        guard cell.showsCountdownIntro, isSurfaceShown, viewIfLoaded?.window != nil else { return }
        countdownIntroShown = true
        guard !countdownIntroSwept else { return }
        countdownIntroSwept = true
        cell.playIntroSweep()
    }

    /// Rows that got the line while the conversation was off screen are seen now.
    func countdownIntroOnScreen() {
        guard countdownIntroDue, isViewLoaded else { return }
        recheckCountdownIntro()
        for case let cell as ChatMessageCell in collectionView.visibleCells { countdownIntroWillDisplay(cell) }
    }

    func endCountdownIntro(remeasure: Bool = true) {
        // Also while "due" is still being read: the read then changes nothing.
        if !remeasure { countdownIntroEnded = true }
        guard countdownIntroDue, countdownIntroShown || !remeasure else { return }
        countdownIntroEnded = true
        countdownIntroDue = false
        countdownIntroMessage = nil
        model.countdownIntroSeen()
        if remeasure { remeasureForIntro() }
    }

    func changeCountdown(_ change: ChatCountdownChange, of message: ChatMessage) {
        guard let c = message.countdown, c.isMine else { return }
        model.changeCountdown(change, on: message.id, in: conversationID)
    }

    /// Puts the mentions of who said Late or nothing into the composer. Nothing is sent by itself.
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

    /// Current members who said Late or nothing, for the sender, from zero until settle. Read from the
    /// chat's members now, so it is there the moment zero passes.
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

    /// The sender's +5 Min, Cancel Countdown and Nudge; a recipient's answers while it runs.
    func countdownMenuItems(for message: ChatMessage, at now: Date = Date()) -> [UIMenuElement] {
        guard let c = message.countdown, !message.isCovered else { return [] }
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
        return items.isEmpty ? [] : [UIMenu(title: "", identifier: Self.countdownMenuIdentifier, options: .displayInline, children: items)]
    }

    static let countdownMenuIdentifier = UIMenu.Identifier("plain.chat.menu.countdown")

    /// At zero an open menu's countdown section is built again, so items that no longer apply leave it.
    /// +5 Min moves zero: the chat is read again at each zero reached.
    func watchCountdownMenu(for message: ChatMessage) {
        countdownMenuWatch?.cancel()
        countdownMenuWatch = nil
        guard let c = message.countdown, !message.isCovered, c.phase == .running else { return }
        let id = message.id
        countdownMenuWatch = Task { @MainActor [weak self] in
            var end = c.end
            while true {
                // Zero may have come between the menu's making and its showing.
                if end.timeIntervalSinceNow > 0 { try? await Task.sleep(for: .seconds(end.timeIntervalSinceNow)) }
                guard !Task.isCancelled, let self else { return }
                let latest = self.model.messages(in: self.conversationID).last { $0.id == id }
                if let next = latest?.countdown, next.isRunning(at: Date()) {
                    end = next.end
                    continue
                }
                self.collectionView.contextMenuInteraction?.updateVisibleMenu { [weak self] menu in
                    guard let self else { return menu }
                    return self.countdownMenuRefreshed(menu, for: latest ?? message, at: Date())
                }
                self.countdownMenuWatch = nil
                return
            }
        }
    }

    /// The countdown section is gone when the countdown offers nothing at `now`.
    func countdownMenuRefreshed(_ menu: UIMenu, for message: ChatMessage, at now: Date) -> UIMenu {
        guard let index = menu.children.firstIndex(where: { ($0 as? UIMenu)?.identifier == Self.countdownMenuIdentifier }) else { return menu }
        var children = menu.children
        children.replaceSubrange(index...index, with: countdownMenuItems(for: message, at: now))
        return menu.replacingChildren(children)
    }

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
        // Unanswered, the three buttons are VoiceOver's own elements.
        if !c.isMine, c.isRunning(at: now), c.myAnswer != nil {
            for answer in CountdownAnswer.allCases {
                let chosen = c.myAnswer == answer
                add(chosen ? MessagesWording.removeReaction(CountdownWording.answer(answer)) : CountdownWording.answer(answer)) { [weak self] in
                    self?.answerCountdown(chosen ? nil : answer, on: message)
                }
            }
        }
        if c.canExtend, c.isRunning(at: now) { add(CountdownWording.addFive) { [weak self] in self?.changeCountdown(.extend, of: message) } }
        if c.canCancel, c.isRunning(at: now) { add(CountdownWording.cancel) { [weak self] in self?.changeCountdown(.cancel, of: message) } }
        if !nudgeHandles(for: message).isEmpty { add(CountdownWording.nudge) { [weak self] in self?.nudge(for: message) } }
        return out
    }

    // MARK: The ticker

    /// Once a second while a countdown on screen counts or says "Now": only the text moves (the ring is
    /// Core Animation's). A row whose moment needs a new layout (settle) is measured again.
    func updateCountdownTicker(_ messages: [ChatMessage]? = nil) {
        if let messages {
            latestCountdowns = messages.compactMap(\.countdown)
        }
        // Without touching `view`, which would load it.
        guard isSurfaceShown, viewIfLoaded?.window != nil else {
            stopCountdownTicker()
            return
        }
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

    /// It settled off screen or while the chat was away: measured again, so its answers never outlive
    /// the phase that shows them.
    func remeasureIfCountdownMovedOn(_ cell: ChatMessageCell) {
        guard let layout = cell.layout, layout.countdownPhase != .none,
              ChatMeasureCache.CountdownPhase.of(layout.row, at: Date()) != layout.countdownPhase else { return }
        if heldMessage != nil {
            countdownMeasureWaits = true
        } else {
            measure(shownMessages(), width: columnWidth)
        }
    }

    /// Does not read the history again.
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
        // On the whole second, so every bubble ticks together.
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
        recheckCountdownIntro()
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
        // A scroll or a change starts it again; the history is never read every second.
        if !counting {
            stopCountdownTicker()
        }
    }

    #if DEBUG
    private static let holdProbeOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainHoldProbe")

    /// For a UI test (`-PlainHoldProbe`): the held message's countdown as drawn, as a `plainHoldProbe`
    /// element in the conversation's window and one in the menu's.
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
