#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import QuickLook
import UIKit

/// Hidden messages in a conversation (docs/state-rules.md, "Messages: hidden messages"): the
/// covers, a tap that shows one, Show All, Hide, Unhide, Hide Again, and the visit's end.
extension ConversationViewController {
    // MARK: What shows

    /// The history as this screen shows it: covered messages as their covers.
    func shownMessages() -> [ChatMessage] {
        hiddenVisit.apply(model.messages(in: conversationID), hidesMedia: hidesMedia)
    }

    var hidesMedia: Bool { summary?.hidesMedia ?? false }

    /// The model moved: the visit catches up (a Hide or Unhide arrived, the last hidden message
    /// went), Hide Again follows, and the history to show comes back.
    func hiddenModelChanged() -> [ChatMessage] {
        let raw = model.messages(in: conversationID)
        // Nothing hidden here, nothing shown or covered before (most chats): as it is.
        if lastCovered.isEmpty, !hiddenVisit.mayShow, !hiddenVisit.showsAny, !hiddenVisit.touches(raw, hidesMedia: hidesMedia) {
            updateHideAgain(raw)
            return raw
        }
        hiddenVisit.settle(raw)
        let rehidden = hiddenVisit.coverRehidden(raw, hidesMedia: hidesMedia)
        let generation = hiddenVisit.generation
        hiddenVisit.endIfNothingHidden(raw, hidesMedia: hidesMedia)
        // Info's gallery follows the visit's change.
        if !rehidden.isEmpty || generation != hiddenVisit.generation { onHiddenVisitChange?() }
        updateHideAgain(raw)
        let shown = hiddenVisit.apply(raw, hidesMedia: hidesMedia)
        // Covered since the last look (Hide Media turned on, a Hide from another phone or window):
        // nothing of them stays on screen or open.
        let covered = Set(shown.lazy.filter(\.isCovered).map(\.id))
        let newly = covered.subtracting(lastCovered)
        lastCovered = covered
        if !newly.isEmpty { revoke(newly, animated: true) }
        return shown
    }

    /// What is open of `ids`, and what shows of them on screen, goes now: their reply or edit,
    /// their menu, a viewer, Quick Look or a post opened from them, and their rows (covered
    /// before their covered layout is measured, which can take a moment in a long chat).
    /// `quoting`: more messages whose quotes cover (what the visit showed, loaded or not).
    func revoke(_ ids: Set<UUID>, quoting: Set<UUID> = [], animated: Bool) {
        guard !ids.isEmpty || !quoting.isEmpty else { return }
        if let id = replyingTo?.id ?? editingMessage?.id, ids.contains(id) { cancelContext() }
        if let menuMessage, ids.contains(menuMessage) { collectionView.contextMenuInteraction?.dismissMenu() }
        let closing = openedHidden.intersection(ids)
        if !closing.isEmpty {
            if let viewer = presentedViewController as? MediaViewerController {
                viewer.closeNow()
            } else if presentedViewController is QLPreviewController {
                dismiss(animated: false)
            }
            host?.conversation(self, coveredAgain: closing)
            openedHidden.subtract(closing)
        }
        guard isViewLoaded else { return }
        // The rows themselves cover now, on screen or not, so a cell filled in before the new
        // layout comes (a scroll) shows the cover too; a reply quoting one reads "Hidden message".
        var changed: [Int] = []
        for index in rows.indices {
            guard case .bubble(_, let bubble) = rows[index].row else { continue }
            if ids.contains(bubble.message.id), rows[index].cover == nil {
                rows[index] = rows[index].coveredInPlace()
                if animated { coverMoves[bubble.message.id] = true }
                changed.append(index)
            } else if let quote = bubble.message.quote, ids.contains(quote.messageID) || quoting.contains(quote.messageID),
                      !HiddenMessages.isCoveredQuote(quote) {
                rows[index] = rows[index].quoteCoveredInPlace()
                changed.append(index)
            }
        }
        // Rows waiting under a message's menu cover as well: shown later, they never bring back
        // what was just covered.
        if var held = rowsAfterMenu {
            for index in held.indices {
                guard case .bubble(_, let bubble) = held[index].row else { continue }
                if ids.contains(bubble.message.id), held[index].cover == nil {
                    held[index] = held[index].coveredInPlace()
                } else if let quote = bubble.message.quote, ids.contains(quote.messageID) || quoting.contains(quote.messageID),
                          !HiddenMessages.isCoveredQuote(quote) {
                    held[index] = held[index].quoteCoveredInPlace()
                }
            }
            rowsAfterMenu = held
        }
        if !changed.isEmpty {
            reconfigureVisible()
            // A cell UIKit keeps off screen covers too, so no scroll brings the message back.
            reconfigureKept(changed)
        }
        if animated { animateNextLayout = true }
    }

    func updateHideAgain(_ raw: [ChatMessage]? = nil) {
        guard isViewLoaded else { return }
        let messages = raw ?? model.messages(in: conversationID)
        header.setTrailingShown(hiddenVisit.offersHideAgain(messages, hidesMedia: hidesMedia), animated: view.window != nil)
    }

    // MARK: Show

    /// A cover's tap: that one. The visit's first show asks; later ones don't.
    func showHidden(_ id: UUID) {
        Signposts.signposter.emitEvent(Signposts.messagesHiddenShow)
        withOwner(always: false) { [weak self] in self?.reveal([id]) }
    }

    /// Show All: every hidden message here at the tap. What arrives later, even during the ask,
    /// comes covered.
    func showAllHidden() {
        Signposts.signposter.emitEvent(Signposts.messagesHiddenShowAll)
        let ids = model.messages(in: conversationID).filter { hiddenVisit.isHidden($0, hidesMedia: hidesMedia) }.map(\.id)
        withOwner(always: false) { [weak self] in self?.reveal(ids) }
    }

    /// Hide: covered at once, here and on the account's other devices. No ask: covering never
    /// shows anything.
    func hide(_ message: ChatMessage) {
        Signposts.signposter.emitEvent(Signposts.messagesHiddenHide)
        let id = message.id
        hiddenVisit.hide(id)
        lastCovered.insert(id)
        revoke([id], animated: true)
        coverMoves[id] = true
        animateNextLayout = true
        measure(shownMessages(), width: columnWidth)
        updateHideAgain()
        Haptic.tap.play(in: view)
        model.setHidden(true, message: id, in: conversationID)
        onHiddenVisitChange?()
    }

    /// Unhide: a lasting change, so it always asks, even with the visit's shows granted.
    func unhide(_ message: ChatMessage) {
        let id = message.id
        withOwner(always: true, reason: MessagesWording.unhideReason) { [weak self] in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.messagesHiddenUnhide)
            let covered = self.hiddenVisit.isCovered(message, hidesMedia: self.hidesMedia)
            self.hiddenVisit.unhide(id)
            self.lastCovered.remove(id)
            if covered {
                self.coverMoves[id] = false
                self.animateNextLayout = true
            }
            self.measure(self.shownMessages(), width: self.columnWidth)
            self.updateHideAgain()
            self.model.setHidden(false, message: id, in: self.conversationID)
        }
    }

    private func reveal(_ ids: [UUID]) {
        let raw = model.messages(in: conversationID)
        let covered = Set(raw.filter { hiddenVisit.isCovered($0, hidesMedia: hidesMedia) }.map(\.id)).intersection(ids)
        guard !covered.isEmpty else { return }
        hiddenVisit.show(covered, in: raw, hidesMedia: hidesMedia)
        lastCovered.subtract(covered)
        for id in covered { coverMoves[id] = false }
        animateNextLayout = true
        measure(shownMessages(), width: columnWidth)
        updateHideAgain(raw)
        onHiddenVisitChange?()
    }

    /// Runs `granted` once the device's owner is confirmed: at once while the visit may show
    /// (unless `always`), or with no passcode to ask for. An answer that comes after the visit
    /// ended, or after the screen left, is dropped. Cancel says nothing; a failure buzzes.
    private func withOwner(always: Bool, reason: String = MessagesWording.showReason, granted: @escaping @MainActor () -> Void) {
        guard !hiddenAsking else { return }
        if hiddenVisit.mayShow, !always { return granted() }
        let owner = DeviceOwner.shared
        guard owner.availability().canAsk else {
            hiddenVisit.confirm()
            granted()
            onHiddenVisitChange?()
            return
        }
        hiddenAsking = true
        let generation = hiddenVisit.generation
        let interval = Signposts.signposter.beginInterval(Signposts.messagesHiddenAsk)
        Task { [weak self] in
            let outcome = await owner.ask(reason: reason)
            Signposts.signposter.endInterval(Signposts.messagesHiddenAsk, interval, "\(String(describing: outcome))")
            guard let self else { return }
            self.hiddenAsking = false
            guard generation == self.hiddenVisit.generation, self.isShowing else { return }
            switch outcome {
            case .confirmed:
                self.hiddenVisit.confirm()
                granted()
                self.onHiddenVisitChange?()
            case .cancelled:
                break
            case .failed:
                Haptic.failed.play(in: self.view)
            }
        }
    }

    // MARK: The visit's end

    /// Everything covers again and the next show asks: Hide Again, the screen leaving, the
    /// window going to the background. What was opened from a hidden message closes.
    func endHiddenVisit(_ why: StaticString) {
        let shown = hiddenVisit.shown
        guard hiddenVisit.mayShow || !shown.isEmpty || hiddenAsking || galleryShowAllThrough != nil else { return }
        Signposts.signposter.emitEvent(Signposts.messagesHiddenCover, "\(why)")
        hiddenVisit.end()
        galleryShowAllThrough = nil
        let raw = model.messages(in: conversationID)
        // Every hidden message covers: what is open of them closes, and their rows cover now. On
        // screen (Hide Again) the covers then close over their messages; off it, at once.
        let hidden = Set(raw.lazy.filter { self.hiddenVisit.isHidden($0, hidesMedia: self.hidesMedia) }.map(\.id))
        lastCovered.formUnion(hidden)
        let animated = isShowing && view.window != nil
        // What was shown, loaded or not: a reply quoting it covers its quote too.
        revoke(hidden, quoting: shown, animated: animated)
        measure(shownMessages(), width: columnWidth)
        updateHideAgain(raw)
        onHiddenVisitChange?()
    }

    // MARK: Info's gallery (chat-gallery design §6.2: the gallery is part of this visit)
    // Interim: lane hidden-rework adds the visit's own per-item answer, Show All scope and change
    // signal; these three then call it (`ChatGalleryBridge` is the one file that changes).

    /// The visit covers this item now: hidden by its mark (this visit's Hide or Unhide first) or
    /// by Hide Media, and neither shown in this visit nor inside a Show All's scope.
    func galleryIsCovered(_ item: ChatGalleryCoverQuery) -> Bool {
        let marked = hiddenVisit.marks[item.message] ?? item.isMarked
        guard marked || (hidesMedia && item.carriesMedia) else { return false }
        if hiddenVisit.shown.contains(item.message) { return false }
        if let through = galleryShowAllThrough, item.date <= through { return false }
        return true
    }

    var galleryShowsAll: Bool { galleryShowAllThrough != nil }

    /// The gallery's Show All: every hidden message of the chat that exists at the tap, loaded or
    /// not (the chat's loaded ones uncover too); the visit's ask, once per visit.
    func galleryShowAll() {
        Signposts.signposter.emitEvent(Signposts.messagesHiddenShowAll, "gallery")
        let at = Date()
        let ids = model.messages(in: conversationID).filter { hiddenVisit.isHidden($0, hidesMedia: hidesMedia) }.map(\.id)
        withOwner(always: false) { [weak self] in
            guard let self else { return }
            self.galleryShowAllThrough = at
            self.reveal(ids)
            self.onHiddenVisitChange?()
        }
    }

    /// A message's content opened over the conversation (Quick Look, a post): it closes if the
    /// message covers while it is open, whether it was hidden then or not.
    func noteOpened(_ message: ChatMessage) {
        openedHidden.insert(message.id)
    }

    // MARK: The app switcher

    func startHiddenObservers() {
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ act: @escaping @MainActor (ConversationViewController) -> Void) -> any NSObjectProtocol {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                // Only this window's scene: the Duo's other window keeps its own visit.
                let scene = (note.object as? UIScene).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let scene, let mine = self.view.window?.windowScene, ObjectIdentifier(mine) == scene else { return }
                    act(self)
                }
            }
        }
        sceneObservers = [
            observe(UIScene.willDeactivateNotification) { $0.raiseSwitcherCover() },
            observe(UIScene.didActivateNotification) { $0.lowerSwitcherCover() },
            observe(UIScene.didEnterBackgroundNotification) { $0.endHiddenVisit("background") },
        ]
    }

    /// The app is leaving the screen's front (the app switcher, Control Center): while something
    /// hidden shows, or may show without asking, a cover hides the conversation from the
    /// switcher's picture.
    func raiseSwitcherCover() {
        guard FixedChoices.messagesHiddenCoverInSwitcher, switcherCover == nil, isShowing,
              hiddenVisit.mayShow || hiddenVisit.showsAny, let window = view.window else { return }
        // Over the whole window, above anything presented (the viewer, Quick Look, a share sheet,
        // a post): the switcher's picture shows none of it.
        let cover = UIView(frame: window.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        Paper.apply(to: cover)
        cover.isAccessibilityElement = false
        cover.accessibilityElementsHidden = true
        window.addSubview(cover)
        switcherCover = cover
    }

    func lowerSwitcherCover() {
        guard let cover = switcherCover else { return }
        switcherCover = nil
        Motion.animate(Motion.quick) {
            cover.alpha = 0
        } completion: {
            cover.removeFromSuperview()
        }
    }

    // MARK: Menus

    /// A cover's menu: Show All, Unhide when it is marked, then what its send allows. Nothing
    /// that reads, copies, opens or answers what it holds.
    func coverMenu(for message: ChatMessage) -> UIMenu {
        var actions: [UIMenuElement] = []
        let showAll = UIAction(title: MessagesWording.showAll, image: UIImage(systemName: "eye")) { [weak self] _ in
            self?.showAllHidden()
        }
        // Next to Unhide, which lasts: this one does not (design review 1).
        showAll.subtitle = MessagesWording.untilYouLeave
        showAll.accessibilityIdentifier = "chat.menu.showAll"
        actions.append(showAll)
        if let unhide = unhideAction(for: message) { actions.append(unhide) }
        if message.delivery == .failed {
            actions.append(UIAction(title: retryTitle(for: message), image: UIImage(glyph: .retry)) { [weak self] _ in
                self?.retry(message)
            })
        }
        var sections: [UIMenuElement] = [UIMenu(options: .displayInline, children: actions)]
        if let send = sendActions(for: message) { sections.append(send) }
        return UIMenu(children: sections)
    }

    /// Hide on a shown message, or Unhide on one shown in this visit.
    func hideAction(for message: ChatMessage) -> UIAction? {
        guard HiddenMessages.canHide(message), !HiddenMessages.isHiddenByChat(message, hidesMedia: hidesMedia) else { return nil }
        if message.isHidden { return unhideAction(for: message) }
        let hide = UIAction(title: MessagesWording.hide, image: UIImage(systemName: "eye.slash")) { [weak self] _ in
            self?.hide(message)
        }
        hide.accessibilityIdentifier = "chat.menu.hide"
        return hide
    }

    private func unhideAction(for message: ChatMessage) -> UIAction? {
        // A cover holds nothing of its media: whether the chat hides it is read from the model.
        let source = message.isCovered ? model.messages(in: conversationID).first { $0.id == message.id } ?? message : message
        guard message.isHidden, !HiddenMessages.isHiddenByChat(source, hidesMedia: hidesMedia) else { return nil }
        let unhide = UIAction(title: MessagesWording.unhide, image: UIImage(systemName: "eye")) { [weak self] _ in
            self?.unhide(message)
        }
        // It lasts, unlike Show All (design review 2).
        unhide.subtitle = MessagesWording.onAllYourDevices
        unhide.accessibilityIdentifier = "chat.menu.unhide"
        return unhide
    }

    #if DEBUG
    /// `-PlainHiddenWalk`: Debug builds only. Hidden messages' motions run by themselves on a
    /// schedule (XCUITest can't sample frames mid-animation), with the window's animations at
    /// `-PlainAnimationSpeed` of their speed and `-PlainMediaWalkLead <s>` before the start, for the
    /// frame strips of `HiddenMessagesCaptureTests`: at 2 s Hide covers the newest shown text, at
    /// 8 s the newest cover is shown (the ask answers by `-PlainPrivateLockAnswer`), at 15 s Hide
    /// Again covers everything.
    func startHiddenWalkIfAsked() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-PlainHiddenWalk"), !Self.hiddenWalked else { return }
        Self.hiddenWalked = true
        func value(_ flag: String) -> Double? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil }
        }
        let lead = max(0, value("-PlainMediaWalkLead") ?? 0)
        let speed = value("-PlainAnimationSpeed")
        view.accessibilityValue = String(Date().timeIntervalSince1970 + lead)
        func at(_ seconds: Double, _ step: @escaping @MainActor (ConversationViewController) -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + lead + seconds) { [weak self] in
                guard let self else { return }
                step(self)
            }
        }
        at(0) { if let speed, speed > 0 { $0.view.window?.layer.speed = Float(speed) } }
        at(2) { controller in
            let shown = controller.shownMessages().last { !$0.isCovered && $0.kind == .message && $0.media.isEmpty && !$0.text.isEmpty }
            if let shown { controller.hide(shown) }
        }
        at(8) { controller in
            if let cover = controller.shownMessages().last(where: \.isCovered) { controller.showHidden(cover.id) }
        }
        at(15) { $0.endHiddenVisit("hideAgain") }
    }

    private static var hiddenWalked = false
    #endif
}

#endif
