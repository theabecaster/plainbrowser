#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// Hidden messages in a conversation (docs/state-rules.md, "Messages: hidden messages").
extension ConversationViewController {
    // MARK: What shows

    /// Covered messages as their covers.
    func shownMessages() -> [ChatMessage] {
        hiddenVisit.apply(chatMessages(), hidesMedia: hidesMedia)
    }

    var hidesMedia: Bool { summary?.hidesMedia ?? false }

    /// The visit catches up with the model. Returns the model's own history, and how its rows that show
    /// otherwise show.
    func hiddenModelChanged() -> (messages: [ChatMessage], patches: [UUID: HiddenPatch]) {
        galleryHistoryCache = nil
        let raw = chatMessages()
        // When the model knows the history holds nothing hidden, no message is looked at.
        let lookedAt = model.holdsHidden(in: conversationID) == false ? [] : raw
        if lastCovered.isEmpty, lastCoveredQuotes.isEmpty, !hiddenVisit.mayShow, !hiddenVisit.showsAny,
           !hiddenVisit.touches(lookedAt, hidesMedia: hidesMedia) {
            updateHiddenHeader(lookedAt)
            hiddenIndexStale = true
            return (raw, [:])
        }
        // Plain Team's chat merges its rows here, so its model's answer does not describe them.
        let changes = team == nil ? model.messageChanges(in: conversationID, since: hiddenIndex.revision) : nil
        let outcome = hiddenIndex.update(
            raw, visit: &hiddenVisit, hidesMedia: hidesMedia, asking: hiddenAsking, storeHidden: summary?.hiddenMessageIDs ?? [],
            lastCovered: lastCovered, lastCoveredQuotes: lastCoveredQuotes, whole: hiddenIndexStale, changes: changes
        )
        showHiddenHeader(outcome.header, messages: raw)
        // Covered since the last look (Hide Media turned on, a Hide from another phone or window). A quote
        // too, whose message may be hidden outside what is loaded: a measure under way made with its words
        // must never show.
        lastCovered.subtract(outcome.uncovered)
        lastCovered.formUnion(outcome.newlyCovered)
        lastCoveredQuotes.subtract(outcome.uncoveredQuotes)
        lastCoveredQuotes.formUnion(outcome.newlyCoveredQuotes)
        hiddenIndexStale = false
        if !outcome.newlyCovered.isEmpty || !outcome.newlyCoveredQuotes.isEmpty {
            revoke(outcome.newlyCovered, quoting: outcome.newlyCoveredQuotes, animated: true)
        }
        return (raw, outcome.patches)
    }

    /// What is open of `ids` closes and what shows of them is covered now, before their covered layout
    /// is measured, which can take a moment in a long chat. `quoting`: more messages whose quotes
    /// cover, loaded or not; what is open of them closes too, so an unloaded message cannot outlive the
    /// visit.
    func revoke(_ ids: Set<UUID>, quoting: Set<UUID> = [], animated: Bool) {
        guard !ids.isEmpty || !quoting.isEmpty else { return }
        // A measure under way made with them uncovered never shows.
        coveredWhileMeasuring(ids, quoting: quoting)
        let revoked = ids.union(quoting)
        if let id = replyingTo?.id ?? editingMessage?.id, revoked.contains(id) { cancelContext() }
        // Also the menu of a reply quoting one: its preview shows the quote.
        if let menuMessage, revoked.contains(menuMessage) || menuQuotes(revoked, menuMessage) {
            collectionView.contextMenuInteraction?.dismissMenu()
        }
        // A Reduce Motion crossfade may still draw the picture from before: no frame of a shown message
        // outlives its cover.
        collectionView.layer.removeAnimation(forKey: kCATransition)
        let closing = openedHidden.intersection(revoked)
        if !closing.isEmpty {
            if let viewer = presentedViewController as? MediaViewerController {
                if !viewer.showsPicked { viewer.closeNow() }
            } else {
                closeQuickLook(of: closing)
            }
            host?.conversation(self, coveredAgain: closing)
            openedHidden.subtract(closing)
        }
        guard isViewLoaded else { return }
        let hides = hidesMedia
        func coversRow(_ message: ChatMessage) -> Bool {
            ids.contains(message.id) || (quoting.contains(message.id) && hiddenVisit.isHidden(message, hidesMedia: hides))
        }
        // Off screen too, so a cell filled in before the new layout comes shows the cover, and no picture
        // of a row on its way out shows what is covered.
        dropLeavingRows()
        var changed: [Int] = []
        for index in rows.indices {
            guard case .bubble(_, let bubble) = rows[index].row else { continue }
            if coversRow(bubble.message), rows[index].cover == nil {
                rows[index] = rows[index].coveredInPlace()
                if animated { coverMoves[bubble.message.id] = true }
                changed.append(index)
            } else if let quote = bubble.message.quote, revoked.contains(quote.messageID),
                      !HiddenMessages.isCoveredQuote(quote) {
                rows[index] = rows[index].quoteCoveredInPlace()
                changed.append(index)
            }
        }
        // Rows waiting under a message's menu cover as well: shown later, they must not bring back what
        // was just covered.
        if var held = rowsAfterMenu {
            // Held here alone, the rows change in place without a copy.
            rowsAfterMenu = nil
            for index in held.indices {
                guard case .bubble(_, let bubble) = held[index].row else { continue }
                if coversRow(bubble.message), held[index].cover == nil {
                    held[index] = held[index].coveredInPlace()
                } else if let quote = bubble.message.quote, revoked.contains(quote.messageID),
                          !HiddenMessages.isCoveredQuote(quote) {
                    held[index] = held[index].quoteCoveredInPlace()
                }
            }
            rowsAfterMenu = held
        }
        if !changed.isEmpty {
            // Plans worked out against the uncovered rows are void, and the send-tail fast path waits for the
            // new measure.
            rowsVersion += 1
            shownInputsVersion = -1
            reconfigureVisible()
            // A cell UIKit keeps off screen must cover too.
            reconfigureKept(changed)
        }
        if animated { animateNextLayout = true }
    }

    private func menuQuotes(_ ids: Set<UUID>, _ menu: UUID) -> Bool {
        guard let index = indexByMessage[menu], rows.indices.contains(index), case .bubble(_, let bubble) = rows[index].row,
              let quote = bubble.message.quote else { return false }
        return ids.contains(quote.messageID)
    }

    /// Show All while something is covered and nothing hidden shows, Hide Again while something hidden
    /// shows.
    func updateHiddenHeader(_ raw: [ChatMessage]? = nil) {
        guard isViewLoaded else { return }
        let messages = raw ?? chatMessages()
        showHiddenHeader(hiddenVisit.headerAction(messages, hidesMedia: hidesMedia), messages: messages)
    }

    func showHiddenHeader(_ action: HiddenVisit.HeaderAction, messages: [ChatMessage]) {
        guard isViewLoaded else { return }
        // The chat's Hide Media may have changed with no change of the visit.
        hiddenState.record(hiddenVisit, hidesMedia: hidesMedia)
        #if DEBUG
        publishHiddenState(messages)
        #endif
        let animated = view.window != nil
        if action != hiddenHeader {
            switch action {
            case .none:
                break
            case .showAll:
                header.retitleTrailing(MessagesWording.showAll, identifier: "chat.showAll", animated: animated) { [weak self] in
                    self?.showAllHidden()
                }
            case .hideAgain:
                header.retitleTrailing(MessagesWording.hideAgain, identifier: "chat.hideAgain", animated: animated) { [weak self] in
                    self?.endHiddenVisit("hideAgain")
                }
            }
            // VoiceOver on the word just double-tapped: the new word says what happened.
            if hiddenHeader != .none, action != .none, voiceOver.isRunning(),
               let focused = voiceOver.focused() as? UIView, focused === header.trailingControl {
                voiceOver.post(.layoutChanged, focused)
            }
            hiddenHeader = action
        }
        header.setTrailingShown(action != .none, animated: animated)
    }

    // MARK: Show

    /// A cover's tap (`FixedChoices.messagesHiddenTapShowsAll`). The first show while nothing hidden
    /// shows asks; later ones don't.
    func showHidden(_ id: UUID) {
        if FixedChoices.messagesHiddenTapShowsAll { return showAllHidden(at: id) }
        Signposts.signposter.emitEvent(Signposts.messagesHiddenShow)
        withOwner(always: false) { [weak self] in self?.reveal([id], at: id, all: false) }
    }

    /// Every hidden message loaded at the tap, here and in the gallery (`alsoLoaded`). What arrives or
    /// pages in later, even during the ask, comes covered. `anchor`: the cover that keeps its place.
    func showAllHidden(at anchor: UUID? = nil, alsoLoaded: Set<UUID> = []) {
        Signposts.signposter.emitEvent(Signposts.messagesHiddenShowAll)
        let ids = chatMessages().filter { hiddenVisit.isHidden($0, hidesMedia: hidesMedia) }.map(\.id)
        withOwner(always: false) { [weak self] in self?.reveal(ids, at: anchor, all: true, elsewhere: alsoLoaded) }
    }

    /// How every item the gallery has loaded stands now: the whole set each time, empty when it closes.
    /// One hidden again since, or gone, covers again with its quotes here; one no longer hidden stops
    /// keeping the chat open.
    func noteGalleryItems(_ items: [(id: UUID, isHidden: Bool, carriesMedia: Bool)]) {
        let hides = hidesMedia
        galleryHidden = [:]
        for item in items where item.isHidden || (hides && item.carriesMedia) {
            galleryHidden[item.id] = (marked: item.isHidden, byChat: hides && item.carriesMedia)
        }
        let raw = chatMessages()
        // Those loaded here are the history's own to judge.
        let loaded = Set(raw.lazy.map(\.id))
        if isViewLoaded {
            galleryHistoryCache = (loaded: loaded, quoted: Set(raw.lazy.compactMap { $0.quote?.messageID }))
        }
        let knewHidden = hiddenVisit.hiddenElsewhere
        let covering = hiddenVisit.noteElsewhere(
            items.filter { !loaded.contains($0.id) }.map { ($0.id, $0.isHidden, hides && $0.carriesMedia) }, loadedHere: loaded
        )
        if !covering.isEmpty {
            revoke(covering, quoting: covering, animated: isShowing && view.window != nil)
            measure(shownMessages(), width: columnWidth)
        } else if hiddenVisit.hiddenElsewhere != knewHidden {
            measure(shownMessages(), width: columnWidth)
        }
        if !hiddenAsking { hiddenVisit.closeIfNothingShows(raw, hidesMedia: hides) }
        updateHiddenHeader(raw)
    }

    /// Built once per history change, so gallery notes never scan the whole history.
    private func currentGalleryHistoryCache() -> (loaded: Set<UUID>, quoted: Set<UUID>) {
        if let cache = galleryHistoryCache, isViewLoaded { return cache }
        let raw = chatMessages()
        let cache = (loaded: Set(raw.lazy.map(\.id)), quoted: Set(raw.lazy.compactMap { $0.quote?.messageID }))
        if isViewLoaded { galleryHistoryCache = cache }
        return cache
    }

    /// `noteGalleryItems` with only what changed since the last note. `notedHidesMedia`: the chat's
    /// Hide Media when Info queued this note, which may be older than the chat's own by now.
    func noteGalleryItems(changed: [(id: UUID, isHidden: Bool, carriesMedia: Bool)], removed: Set<UUID>, hidesMedia notedHidesMedia: Bool) {
        guard !changed.isEmpty || !removed.isEmpty else { return }
        let hides = notedHidesMedia
        for id in removed { galleryHidden.removeValue(forKey: id) }
        for item in changed {
            let byChat = hides && item.carriesMedia
            if item.isHidden || byChat {
                galleryHidden[item.id] = (marked: item.isHidden, byChat: byChat)
            } else {
                galleryHidden.removeValue(forKey: item.id)
            }
        }
        let cache = currentGalleryHistoryCache()
        let couldAffectShowing = !hiddenVisit.grantedElsewhere.isEmpty && (
            changed.contains { hiddenVisit.grantedElsewhere.contains($0.id) }
            || removed.contains { hiddenVisit.grantedElsewhere.contains($0) }
        )
        var wasHidden = Set<UUID>()
        if !cache.quoted.isEmpty {
            for item in changed where cache.quoted.contains(item.id) && !cache.loaded.contains(item.id) {
                if hiddenVisit.markedElsewhere.contains(item.id) || hiddenVisit.mediaElsewhere.contains(item.id) {
                    wasHidden.insert(item.id)
                }
            }
        }
        let covering = hiddenVisit.noteElsewhereChanges(
            changed: changed.map { ($0.id, $0.isHidden, hides && $0.carriesMedia) },
            removed: removed,
            isLoadedHere: cache.loaded.contains
        )
        let affectsOpened = !openedHidden.isEmpty && !openedHidden.isDisjoint(with: covering)
        let affectsCoveredQuotes = !cache.quoted.isEmpty && !cache.quoted.isDisjoint(with: covering)
        if affectsOpened || affectsCoveredQuotes {
            revoke(covering, quoting: covering, animated: isShowing && view.window != nil)
            measure(shownMessages(), width: columnWidth)
        } else if !wasHidden.isEmpty, wasHidden.contains(where: { !hiddenVisit.markedElsewhere.contains($0) && !hiddenVisit.mediaElsewhere.contains($0) }) {
            measure(shownMessages(), width: columnWidth)
        }
        if couldAffectShowing {
            let raw = chatMessages()
            if !hiddenAsking { hiddenVisit.closeIfNothingShows(raw, hidesMedia: hidesMedia) }
            updateHiddenHeader(raw)
        }
    }

    /// No ask: covering shows nothing.
    func hide(_ message: ChatMessage) {
        Signposts.signposter.emitEvent(Signposts.messagesHiddenHide)
        let id = message.id
        #if DEBUG
        HiddenTrace.begin("hide", target: id, in: self)
        #endif
        hiddenVisit.hide(id)
        hiddenVisit.closeIfNothingShows(chatMessages(), hidesMedia: hidesMedia)
        lastCovered.insert(id)
        lastCoveredQuotes.insert(id)
        revoke([id], animated: true)
        coverMoves[id] = true
        hiddenAnchor = id
        animateNextLayout = true
        measure(shownMessages(), width: columnWidth)
        updateHiddenHeader()
        Haptic.tap.play(in: view)
        model.setHidden(true, message: id, in: conversationID)
    }

    /// A lasting change, so it always asks, even with the visit's shows granted.
    func unhide(_ message: ChatMessage) {
        let id = message.id
        withOwner(always: true, reason: MessagesWording.unhideReason) { [weak self] in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.messagesHiddenUnhide)
            let covered = self.hiddenVisit.isCovered(message, hidesMedia: self.hidesMedia)
            self.hiddenVisit.unhide(id)
            // The ask was for this change, not for the chat: with nothing hidden on show, the next cover still
            // asks.
            self.hiddenVisit.closeIfNothingShows(self.model.messages(in: self.conversationID), hidesMedia: self.hidesMedia)
            self.lastCovered.remove(id)
            self.lastCoveredQuotes.remove(id)
            if covered {
                self.coverMoves[id] = false
                self.hiddenAnchor = id
                self.animateNextLayout = true
            }
            self.measure(self.shownMessages(), width: self.columnWidth)
            self.updateHiddenHeader()
            self.model.setHidden(false, message: id, in: self.conversationID)
        }
    }

    /// - Parameters:
    ///   - anchor: the message the user acted on: it opens where it is (`apply`).
    ///   - elsewhere: hidden messages Show All found loaded outside this history (the gallery's).
    private func reveal(_ ids: [UUID], at anchor: UUID?, all: Bool, elsewhere: Set<UUID> = []) {
        let raw = chatMessages()
        // A gallery item may have paged in during the ask.
        let covered = Set(raw.filter { hiddenVisit.isCovered($0, hidesMedia: hidesMedia) }.map(\.id)).intersection(Set(ids).union(elsewhere))
        // The gallery's, not loaded here and still hidden as it last told: one deleted or unhidden during
        // the ask is not.
        let othersIDs = elsewhere.intersection(galleryHidden.keys).subtracting(raw.lazy.map(\.id)).subtracting(hiddenVisit.shown).subtracting(hiddenVisit.sentHere)
        let others = galleryHidden.filter { othersIDs.contains($0.key) }
        guard !covered.isEmpty || !others.isEmpty else {
            // All of it went during the ask (unsent, deleted): the chat stays covered and the next show asks.
            hiddenVisit.closeIfNothingShows(raw, hidesMedia: hidesMedia)
            updateHiddenHeader(raw)
            return
        }
        #if DEBUG
        HiddenTrace.begin(all ? "showAll" : "showOne", target: anchor.flatMap { covered.contains($0) ? $0 : nil } ?? firstOnScreen(covered), in: self)
        #endif
        hiddenVisit.show(covered, in: raw, hidesMedia: hidesMedia)
        if !others.isEmpty { hiddenVisit.showElsewhere(others) }
        lastCovered.subtract(covered)
        lastCoveredQuotes.subtract(covered)
        for id in covered { coverMoves[id] = false }
        hiddenAnchor = anchor
        animateNextLayout = true
        measure(shownMessages(), width: columnWidth)
        updateHiddenHeader(raw)
    }

    /// Runs `granted` once the device's owner is confirmed: at once while the visit may show (unless
    /// `always`), or with no passcode to ask for. An answer after the visit ended or the screen left is
    /// dropped.
    private func withOwner(always: Bool, reason: String = MessagesWording.showReason, granted: @escaping @MainActor () -> Void) {
        guard !hiddenAsking else { return }
        if hiddenVisit.mayShow, !always { return granted() }
        let owner = DeviceOwner.shared
        // No passcode: nothing can ask. Any other reason the ask is unavailable asks anyway, and a failure
        // keeps the covers.
        if !owner.availability().canAsk, owner.lacksPasscode() {
            hiddenVisit.confirm()
            return granted()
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
            case .cancelled:
                self.closeIfNothingShows()
            case .failed:
                self.closeIfNothingShows()
                Haptic.failed.play(in: self.view)
            }
        }
    }

    /// After an ask without a yes: the last shown message may have gone meanwhile.
    private func closeIfNothingShows() {
        let raw = chatMessages()
        hiddenVisit.closeIfNothingShows(raw, hidesMedia: hidesMedia)
        updateHiddenHeader(raw)
    }

    #if DEBUG
    /// `-PlainHiddenState`, isolated test runs only: how many messages the visit shows and covers, and
    /// how many message menus have landed, as the value of a hidden accessibility element
    /// (`plainHiddenState`).
    func publishHiddenState(_ messages: [ChatMessage]? = nil) {
        guard Self.hiddenStateOn else { return }
        guard isShowing, let window = view.window else {
            hiddenStateMark?.removeFromSuperview()
            return
        }
        let messages = messages ?? chatMessages()
        let hidden = messages.filter { hiddenVisit.isHidden($0, hidesMedia: hidesMedia) }
        let covered = hidden.filter { hiddenVisit.isCovered($0, hidesMedia: hidesMedia) }.count
        let mark = hiddenStateMark ?? {
            let mark = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            mark.isUserInteractionEnabled = false
            mark.isAccessibilityElement = true
            mark.accessibilityIdentifier = "plainHiddenState"
            mark.accessibilityLabel = "Hidden state"
            hiddenStateMark = mark
            return mark
        }()
        if mark.window !== window { window.addSubview(mark) }
        mark.accessibilityValue = "shown \(hidden.count - covered) covered \(covered) landed \(menuLandings)"
    }

    private static let hiddenStateOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainHiddenState")

    private func firstOnScreen(_ ids: Set<UUID>) -> UUID? {
        let visible = collectionView.indexPathsForVisibleItems.map(\.item).sorted()
        return visible.lazy.compactMap { index -> UUID? in
            guard self.rows.indices.contains(index), case .bubble(_, let bubble) = self.rows[index].row, ids.contains(bubble.message.id),
                  let frame = self.layout.frame(at: index), frame.maxY > self.collectionView.bounds.minY else { return nil }
            return bubble.message.id
        }.first
    }
    #endif

    // MARK: The visit's end

    /// Everything covers again, what was opened from a hidden message closes, and the next show asks.
    func endHiddenVisit(_ why: StaticString) {
        let shown = hiddenVisit.shown
        guard hiddenVisit.mayShow || hiddenVisit.showsAny || !hiddenVisit.sentHere.isEmpty || hiddenAsking else { return }
        Signposts.signposter.emitEvent(Signposts.messagesHiddenCover, "\(why)")
        endingVisit = switch "\(why)" {
        case "hideAgain": .hideAgain
        case "background": .background
        default: .left
        }
        hiddenVisit.end()
        endingVisit = nil
        let raw = chatMessages()
        // On screen (Hide Again) the covers close over their messages; off it, at once.
        let hidden = Set(raw.lazy.filter { self.hiddenVisit.isHidden($0, hidesMedia: self.hidesMedia) }.map(\.id))
        lastCovered.formUnion(hidden)
        lastCoveredQuotes.formUnion(hidden.union(shown))
        let animated = isShowing && view.window != nil
        #if DEBUG
        if animated { HiddenTrace.begin("hideAgain", target: firstOnScreen(hidden), in: self) }
        #endif
        // What was shown, loaded or not: a reply quoting it covers its quote too.
        revoke(hidden, quoting: shown, animated: animated)
        hiddenAnchor = nil
        measure(shownMessages(), width: columnWidth)
        updateHiddenHeader(raw)
    }

    /// Opened over the conversation (Quick Look, a post): it closes if the message covers while it is
    /// open.
    func noteOpened(_ message: ChatMessage) {
        openedHidden.insert(message.id)
    }

    // MARK: The app switcher

    func startHiddenObservers() {
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ act: @escaping @MainActor (ConversationViewController) -> Void) -> any NSObjectProtocol {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                // Another window keeps its own visit.
                let scene = (note.object as? UIScene).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let scene, let mine = self.shownWindow?.windowScene, ObjectIdentifier(mine) == scene else { return }
                    act(self)
                }
            }
        }
        sceneObservers = [
            observe(UIScene.willDeactivateNotification) { $0.raiseSwitcherCover() },
            observe(UIScene.didActivateNotification) { $0.lowerSwitcherCover() },
            observe(UIScene.didEnterBackgroundNotification) {
                // Under Hide Media a picked one closes too.
                if $0.hidesMedia, $0.viewsPicked { ($0.presentedViewController as? MediaViewerController)?.closeNow() }
                $0.endHiddenVisit("background")
            },
        ]
    }

    /// Hides the conversation from the app switcher's picture while something hidden shows, or may show
    /// without asking.
    func raiseSwitcherCover() {
        guard FixedChoices.messagesHiddenCoverInSwitcher, switcherCover == nil, isShowing || isUnderSheet,
              hiddenVisit.mayShow || hiddenVisit.showsAny || (hidesMedia && viewsPicked)
                // A file sent on this visit may be open.
                || (isUnderSheet && !hiddenVisit.sentHere.isEmpty), let window = shownWindow else { return }
        // Over the whole window, above anything presented.
        let cover = UIView(frame: window.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        Paper.apply(to: cover)
        // A silent element, the window's only one: VoiceOver reads nothing under it.
        cover.isAccessibilityElement = true
        cover.accessibilityLabel = ""
        cover.accessibilityTraits = .none
        cover.accessibilityViewIsModal = true
        window.addSubview(cover)
        switcherCover = cover
    }

    func lowerSwitcherCover() {
        guard let cover = switcherCover else { return }
        switcherCover = nil
        Motion.animate(Motion.quick, changes: {
            cover.alpha = 0
        }, completion: Motion.ensured(Motion.quickSpring) {
            cover.removeFromSuperview()
        })
    }

    // MARK: Menus

    /// Nothing in it reads, copies, opens or answers what the cover holds.
    func coverMenu(for message: ChatMessage) -> UIMenu {
        var actions: [UIMenuElement] = []
        let showAll = UIAction(title: MessagesWording.showAll, image: UIImage(systemName: "eye")) { [weak self] _ in
            self?.showAllHidden(at: message.id)
        }
        showAll.subtitle = MessagesWording.untilYouLeave
        showAll.accessibilityIdentifier = "chat.menu.showAll"
        actions.append(showAll)
        if let unhide = unhideAction(for: message) { actions.append(unhide) }
        if message.delivery == .failed, takesRetries {
            actions.append(UIAction(title: retryTitle(for: message), image: UIImage(glyph: .retry)) { [weak self] _ in
                self?.retry(message)
            })
        }
        var sections: [UIMenuElement] = [UIMenu(options: .displayInline, children: actions)]
        if let send = sendActions(for: message) { sections.append(send) }
        return UIMenu(children: sections)
    }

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
        // A cover holds nothing of its media, so the model's own message is asked.
        let source = message.isCovered ? chatMessages().first { $0.id == message.id } ?? message : message
        guard message.isHidden, !HiddenMessages.isHiddenByChat(source, hidesMedia: hidesMedia) else { return nil }
        let unhide = UIAction(title: MessagesWording.unhide, image: UIImage(systemName: "eye")) { [weak self] _ in
            self?.unhide(message)
        }
        unhide.subtitle = MessagesWording.onAllYourDevices
        unhide.accessibilityIdentifier = "chat.menu.unhide"
        return unhide
    }

    #if DEBUG
    /// `-PlainHiddenWalk` (Debug builds): hidden messages' motions run on a schedule for
    /// `HiddenMessagesCaptureTests`, as XCUITest can't sample frames mid-animation. At 2 s Hide covers
    /// the newest shown text, at 8 s the newest cover is shown, at 15 s Hide Again covers everything;
    /// `reveal` and `interrupt` below. Speed: `-PlainAnimationSpeed`; delay: `-PlainMediaWalkLead <s>`.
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
        if let index = arguments.firstIndex(of: "-PlainHiddenWalk"), arguments.indices.contains(index + 1), arguments[index + 1] == "reveal" {
            // `reveal`: the cover highest on screen shown alone, then Show All, then Hide Again.
            at(2) { controller in
                let covered = Set(controller.shownMessages().filter(\.isCovered).map(\.id))
                if let id = controller.firstOnScreen(covered) { controller.showHidden(id) }
            }
            at(8) { $0.showAllHidden() }
            at(15) { $0.endHiddenVisit("hideAgain") }
            return
        }
        if let index = arguments.firstIndex(of: "-PlainHiddenWalk"), arguments.indices.contains(index + 1), arguments[index + 1] == "interrupt" {
            // `interrupt`: a photo's caption is edited longer while its cover still opens; later it is shown
            // again while its cover still closes.
            func photo(_ controller: ConversationViewController) -> UUID? {
                let captioned = Set(controller.model.messages(in: controller.conversationID).filter { !$0.text.isEmpty && !$0.media.isEmpty }.map(\.id))
                return controller.firstOnScreen(captioned) ?? captioned.first
            }
            at(2) { controller in if let id = photo(controller) { controller.showHidden(id) } }
            at(3) { controller in
                guard let id = photo(controller) else { return }
                let model = controller.model, conversation = controller.conversationID
                Task { _ = await model.edit(id, text: "The view from the top, and the long way down the ridge to the lake after", mentions: [], in: conversation) }
            }
            at(9) { $0.endHiddenVisit("hideAgain") }
            at(10) { controller in if let id = photo(controller) { controller.showHidden(id) } }
            return
        }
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
