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
        hiddenVisit.apply(chatMessages(), hidesMedia: hidesMedia)
    }

    var hidesMedia: Bool { summary?.hidesMedia ?? false }

    /// The model moved: the visit catches up (a Hide or Unhide arrived, the last hidden message
    /// went), Hide Again follows, and the history to show comes back: the model's own, and how
    /// its rows that show otherwise show (`HiddenPatch`, applied where the rows are made: `measure`).
    func hiddenModelChanged() -> (messages: [ChatMessage], patches: [UUID: HiddenPatch]) {
        galleryHistoryCache = nil
        let raw = chatMessages()
        // Nothing hidden here, nothing shown or covered before (most chats): as it is.
        // The model may know from its read that the history holds nothing hidden: then only the
        // chat's own state (Hide Media, marks) is looked at, not each message.
        let lookedAt = model.holdsHidden(in: conversationID) == false ? [] : raw
        if lastCovered.isEmpty, lastCoveredQuotes.isEmpty, !hiddenVisit.mayShow, !hiddenVisit.showsAny,
           !hiddenVisit.touches(lookedAt, hidesMedia: hidesMedia) {
            // The header's word looks at the same messages: none of them can be hidden here (no
            // Hide Media, no marks, nothing shown), so a history the model read as holding nothing
            // hidden is not walked on each arrival (after the merge of dev at cabc7917e it was).
            updateHiddenHeader(lookedAt)
            hiddenIndexStale = true
            return (raw, [:])
        }
        // The visit catches up and the rows to show come back from the index, which judges only
        // the rows the change touched (a message coming in, an edit, a mark from another device),
        // or the history whole after anything else, with the same answers as passes over all of
        // it (`HiddenIndexTests`).
        // What the model says changed since the rows the index last saw: only those are compared.
        // Plain Team's chat merges its rows here, so its model's answer does not describe them.
        let changes = team == nil ? model.messageChanges(in: conversationID, since: hiddenIndex.revision) : nil
        let outcome = hiddenIndex.update(
            raw, visit: &hiddenVisit, hidesMedia: hidesMedia, asking: hiddenAsking, storeHidden: summary?.hiddenMessageIDs ?? [],
            lastCovered: lastCovered, lastCoveredQuotes: lastCoveredQuotes, whole: hiddenIndexStale, changes: changes
        )
        showHiddenHeader(outcome.header, messages: raw)
        // Covered since the last look (Hide Media turned on, a Hide from another phone or window):
        // nothing of them stays on screen or open. A quote too, whose message was hidden where
        // the screen cannot see it (outside what is loaded): only the quote changes, and a measure
        // under way made with its words must never show (Codex review on 3ed2fb811).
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

    /// What is open of `ids`, and what shows of them on screen, goes now: their reply or edit,
    /// their menu, a viewer, Quick Look or a post opened from them, and their rows (covered
    /// before their covered layout is measured, which can take a moment in a long chat).
    /// `quoting`: more messages whose quotes cover (what the visit showed, loaded or not); their
    /// composer reply/edit context, menu, open viewer/post, and any displayed or held rows that
    /// still show a revealed hidden message are revoked too so an unloaded message shown in the
    /// visit cannot outlive it.
    func revoke(_ ids: Set<UUID>, quoting: Set<UUID> = [], animated: Bool) {
        guard !ids.isEmpty || !quoting.isEmpty else { return }
        // A measure under way made with them uncovered never shows.
        coveredWhileMeasuring(ids, quoting: quoting)
        let revoked = ids.union(quoting)
        if let id = replyingTo?.id ?? editingMessage?.id, revoked.contains(id) { cancelContext() }
        // The menu of a covered message, or of a reply quoting one (its preview shows the quote).
        if let menuMessage, revoked.contains(menuMessage) || menuQuotes(revoked, menuMessage) {
            collectionView.contextMenuInteraction?.dismissMenu()
        }
        // Under Reduce Motion a crossfade of the history may still be drawing the picture from
        // before: it goes now, so no frame of a shown message outlives its cover.
        collectionView.layer.removeAnimation(forKey: kCATransition)
        let closing = openedHidden.intersection(revoked)
        if !closing.isEmpty {
            if let viewer = presentedViewController as? MediaViewerController {
                // A picked one over the chat is not of those messages.
                if !viewer.showsPicked { viewer.closeNow() }
            } else if presentedViewController is QLPreviewController {
                dismiss(animated: false)
            }
            host?.conversation(self, coveredAgain: closing)
            openedHidden.subtract(closing)
        }
        guard isViewLoaded else { return }
        let hides = hidesMedia
        func coversRow(_ message: ChatMessage) -> Bool {
            ids.contains(message.id) || (quoting.contains(message.id) && hiddenVisit.isHidden(message, hidesMedia: hides))
        }
        // The rows themselves cover now, on screen or not, so a cell filled in before the new
        // layout comes (a scroll) shows the cover too; a reply quoting one reads "Hidden message".
        // No picture of a row on its way out shows what is covered now.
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
        // Rows waiting under a message's menu cover as well: shown later, they never bring back
        // what was just covered.
        if var held = rowsAfterMenu {
            // Held here alone, the rows cover in place without a copy of them all.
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
            // A plan worked out against the rows before their covers is worked out again, and the
            // send-tail fast path waits until the replacement measure lands.
            rowsVersion += 1
            shownInputsVersion = -1
            reconfigureVisible()
            // A cell UIKit keeps off screen covers too, so no scroll brings the message back.
            reconfigureKept(changed)
        }
        if animated { animateNextLayout = true }
    }

    /// The message whose menu is open quotes one of `ids`.
    private func menuQuotes(_ ids: Set<UUID>, _ menu: UUID) -> Bool {
        guard let index = indexByMessage[menu], rows.indices.contains(index), case .bubble(_, let bubble) = rows[index].row,
              let quote = bubble.message.quote else { return false }
        return ids.contains(quote.messageID)
    }

    /// The header's one word for hidden messages: Show All while something is covered and
    /// nothing hidden shows, Hide Again while something hidden shows, nothing in a chat with
    /// nothing hidden (docs/research/hidden-rework.md).
    func updateHiddenHeader(_ raw: [ChatMessage]? = nil) {
        guard isViewLoaded else { return }
        let messages = raw ?? chatMessages()
        showHiddenHeader(hiddenVisit.headerAction(messages, hidesMedia: hidesMedia), messages: messages)
    }

    /// The header's word, `action`, worked out already (`HiddenIndex` keeps what it needs).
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
            // VoiceOver on the word (the user just double-tapped it): it reads the new word,
            // which says what happened (Show All became Hide Again, or back).
            if hiddenHeader != .none, action != .none, voiceOver.isRunning(),
               let focused = voiceOver.focused() as? UIView, focused === header.trailingControl {
                voiceOver.post(.layoutChanged, focused)
            }
            hiddenHeader = action
        }
        header.setTrailingShown(action != .none, animated: animated)
    }

    // MARK: Show

    /// A cover's tap: that one (`FixedChoices.messagesHiddenTapShowsAll`), opening where it is.
    /// The first show while nothing hidden shows asks; later ones don't.
    func showHidden(_ id: UUID) {
        if FixedChoices.messagesHiddenTapShowsAll { return showAllHidden(at: id) }
        Signposts.signposter.emitEvent(Signposts.messagesHiddenShow)
        withOwner(always: false) { [weak self] in self?.reveal([id], at: id, all: false) }
    }

    /// Show All (the header, a cover's menu, the chat's gallery): every hidden message loaded at
    /// the tap, here and, from the gallery, the ones it has loaded (`alsoLoaded`). What arrives or
    /// pages in later, even during the ask, comes covered, and its cover offers Show All again.
    /// From a cover's menu that cover keeps its place; from the header the history keeps its
    /// (`apply`).
    func showAllHidden(at anchor: UUID? = nil, alsoLoaded: Set<UUID> = []) {
        Signposts.signposter.emitEvent(Signposts.messagesHiddenShowAll)
        let ids = chatMessages().filter { hiddenVisit.isHidden($0, hidesMedia: hidesMedia) }.map(\.id)
        withOwner(always: false) { [weak self] in self?.reveal(ids, at: anchor, all: true, elsewhere: alsoLoaded) }
    }

    /// The chat's gallery tells how every item it has loaded stands now (`isHidden`: its mark as
    /// the store has it, or `ChatSummary.hiddenMessageIDs`; `carriesMedia`), the whole set each
    /// time it reads them, and an empty one when it closes: one this visit showed that was hidden
    /// again since, or that is gone, covers again with its quotes here, and one no longer hidden
    /// stops keeping the chat open.
    func noteGalleryItems(_ items: [(id: UUID, isHidden: Bool, carriesMedia: Bool)]) {
        let hides = hidesMedia
        galleryHidden = [:]
        for item in items where item.isHidden || (hides && item.carriesMedia) {
            galleryHidden[item.id] = (marked: item.isHidden, byChat: hides && item.carriesMedia)
        }
        let raw = chatMessages()
        // Those loaded here are the history's own to judge (`coverRehidden`).
        let loaded = Set(raw.lazy.map(\.id))
        if isViewLoaded {
            galleryHistoryCache = (loaded: loaded, quoted: Set(raw.lazy.compactMap { $0.quote?.messageID }))
        }
        let knewHidden = hiddenVisit.hiddenElsewhere
        let covering = hiddenVisit.noteElsewhere(
            items.filter { !loaded.contains($0.id) }.map { ($0.id, $0.isHidden, hides && $0.carriesMedia) }, loadedHere: loaded
        )
        if !covering.isEmpty {
            // Quotes of them here read "Hidden message" now, and anything open of them closes.
            revoke(covering, quoting: covering, animated: isShowing && view.window != nil)
            measure(shownMessages(), width: columnWidth)
        } else if hiddenVisit.hiddenElsewhere != knewHidden {
            // One told unhidden: its quotes here read again (Codex round 51).
            measure(shownMessages(), width: columnWidth)
        }
        if !hiddenAsking { hiddenVisit.closeIfNothingShows(raw, hidesMedia: hides) }
        updateHiddenHeader(raw)
    }

    /// Cached ids of messages loaded in this conversation and the message ids they quote; built
    /// lazily once per history change so incremental gallery notes never scan the whole history.
    private func currentGalleryHistoryCache() -> (loaded: Set<UUID>, quoted: Set<UUID>) {
        if let cache = galleryHistoryCache, isViewLoaded { return cache }
        let raw = chatMessages()
        let cache = (loaded: Set(raw.lazy.map(\.id)), quoted: Set(raw.lazy.compactMap { $0.quote?.messageID }))
        if isViewLoaded { galleryHistoryCache = cache }
        return cache
    }

    /// Incremental form of `noteGalleryItems`: updates `galleryHidden` and the visit only for
    /// items added, changed or removed since the last note, so main-thread work is proportional
    /// to what changed even with Hide Media on over a large gallery.
    /// `notedHidesMedia`: the chat's Hide Media when Info queued this note, which may be older
    /// than the chat's own by now (a quick off and on); each note is judged by its own.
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
            // Quotes of them here read "Hidden message" now, and anything open of them closes.
            revoke(covering, quoting: covering, animated: isShowing && view.window != nil)
            measure(shownMessages(), width: columnWidth)
        } else if !wasHidden.isEmpty, wasHidden.contains(where: { !hiddenVisit.markedElsewhere.contains($0) && !hiddenVisit.mediaElsewhere.contains($0) }) {
            // One told unhidden whose quote is loaded here: its quotes read again (Codex round 51).
            measure(shownMessages(), width: columnWidth)
        }
        if couldAffectShowing {
            let raw = chatMessages()
            if !hiddenAsking { hiddenVisit.closeIfNothingShows(raw, hidesMedia: hidesMedia) }
            updateHiddenHeader(raw)
        }
    }

    /// Hide: covered at once, here and on the account's other devices. No ask: covering never
    /// shows anything.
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

    /// Unhide: a lasting change, so it always asks, even with the visit's shows granted.
    func unhide(_ message: ChatMessage) {
        let id = message.id
        withOwner(always: true, reason: MessagesWording.unhideReason) { [weak self] in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.messagesHiddenUnhide)
            let covered = self.hiddenVisit.isCovered(message, hidesMedia: self.hidesMedia)
            self.hiddenVisit.unhide(id)
            // The ask was for this lasting change, not for the chat: with nothing hidden on show
            // the chat stays closed, so the next cover still asks (Codex code round 3).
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
    ///   - all: Show All (the trace's name for the run, even with one hidden message).
    ///   - elsewhere: hidden messages Show All found loaded outside this history (the gallery's).
    private func reveal(_ ids: [UUID], at anchor: UUID?, all: Bool, elsewhere: Set<UUID> = []) {
        let raw = chatMessages()
        // What the tap found, here or in the gallery, loaded here now (a gallery item may have
        // paged in during the ask: Codex round 39).
        let covered = Set(raw.filter { hiddenVisit.isCovered($0, hidesMedia: hidesMedia) }.map(\.id)).intersection(Set(ids).union(elsewhere))
        // The gallery's, not loaded here and still there and hidden as it last told (one deleted
        // or unhidden during the ask is not: Codex rounds 43 and 44): shown as they are, the
        // history has nothing to move.
        let othersIDs = elsewhere.intersection(galleryHidden.keys).subtracting(raw.lazy.map(\.id)).subtracting(hiddenVisit.shown).subtracting(hiddenVisit.sentHere)
        let others = galleryHidden.filter { othersIDs.contains($0.key) }
        guard !covered.isEmpty || !others.isEmpty else {
            // What was asked for went during the ask (unsent, deleted): the answer opens nothing,
            // so the chat stays covered and the next show asks (Codex UX round 1).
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

    /// Runs `granted` once the device's owner is confirmed: at once while the visit may show
    /// (unless `always`), or with no passcode to ask for. An answer that comes after the visit
    /// ended, or after the screen left, is dropped. Cancel says nothing; a failure buzzes.
    private func withOwner(always: Bool, reason: String = MessagesWording.showReason, granted: @escaping @MainActor () -> Void) {
        guard !hiddenAsking else { return }
        if hiddenVisit.mayShow, !always { return granted() }
        let owner = DeviceOwner.shared
        // No passcode on the device: nothing can ask, the cover is a privacy screen only. Any
        // other reason the ask is unavailable asks anyway, and a failure keeps the covers.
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

    /// An ask that ended without a yes: what the model did meanwhile (the last shown message
    /// went) closes the chat now, so the next show asks.
    private func closeIfNothingShows() {
        let raw = chatMessages()
        hiddenVisit.closeIfNothingShows(raw, hidesMedia: hidesMedia)
        updateHiddenHeader(raw)
    }

    #if DEBUG
    /// `-PlainHiddenState`, isolated test runs only: how many of the history's messages the visit
    /// shows and how many it covers, and how many message menus have landed (their close reported
    /// over, not the rows' fallback), as the value of this conversation's own hidden accessibility
    /// element (`plainHiddenState`),
    /// gone when the conversation leaves the screen. A UI test proves a tap opened exactly one
    /// message wherever the rows moved, and reads the screen only once the lifted message has
    /// landed (Codex rounds 24 to 26).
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

    /// Of `ids`, the one highest on screen, whole or in part (`HiddenTrace`).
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

    /// Everything covers again and the next show asks: Hide Again, the screen leaving, the
    /// window going to the background. What was opened from a hidden message closes.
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
        // Every hidden message covers: what is open of them closes, and their rows cover now. On
        // screen (Hide Again) the covers then close over their messages; off it, at once.
        let hidden = Set(raw.lazy.filter { self.hiddenVisit.isHidden($0, hidesMedia: self.hidesMedia) }.map(\.id))
        lastCovered.formUnion(hidden)
        // Their quotes, and those of what was shown, cover with them here (`revoke`'s `quoting`).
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
            observe(UIScene.didEnterBackgroundNotification) {
                // Under Hide Media a picked one closes too, as a shown one does.
                if $0.hidesMedia, $0.viewsPicked { ($0.presentedViewController as? MediaViewerController)?.closeNow() }
                $0.endHiddenVisit("background")
            },
        ]
    }

    /// The app is leaving the screen's front (the app switcher, Control Center): while something
    /// hidden shows, or may show without asking, a cover hides the conversation from the
    /// switcher's picture.
    func raiseSwitcherCover() {
        guard FixedChoices.messagesHiddenCoverInSwitcher, switcherCover == nil, isShowing,
              hiddenVisit.mayShow || hiddenVisit.showsAny || (hidesMedia && viewsPicked), let window = view.window else { return }
        // Over the whole window, above anything presented (the viewer, Quick Look, a share sheet,
        // a post): the switcher's picture shows none of it.
        let cover = UIView(frame: window.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        Paper.apply(to: cover)
        // The window's only element while it is up, a silent one: VoiceOver reads nothing under it.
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

    /// A cover's menu: Show All, Unhide when it is marked, then what its send allows. Nothing
    /// that reads, copies, opens or answers what it holds.
    func coverMenu(for message: ChatMessage) -> UIMenu {
        var actions: [UIMenuElement] = []
        let showAll = UIAction(title: MessagesWording.showAll, image: UIImage(systemName: "eye")) { [weak self] _ in
            self?.showAllHidden(at: message.id)
        }
        // Next to Unhide, which lasts: this one does not (design review 1).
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
        let source = message.isCovered ? chatMessages().first { $0.id == message.id } ?? message : message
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
    /// Again covers everything. `-PlainHiddenWalk reveal` and `interrupt`: below.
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
            // The reveal strips (hidden-rework): the cover highest on screen shown alone, then
            // Show All, then Hide Again.
            at(2) { controller in
                let covered = Set(controller.shownMessages().filter(\.isCovered).map(\.id))
                if let id = controller.firstOnScreen(covered) { controller.showHidden(id) }
            }
            at(8) { $0.showAllHidden() }
            at(15) { $0.endHiddenVisit("hideAgain") }
            return
        }
        if let index = arguments.firstIndex(of: "-PlainHiddenWalk"), arguments.indices.contains(index + 1), arguments[index + 1] == "interrupt" {
            // The interruption strips (hidden-rework, ui-motion §4.3): a captioned photo shown,
            // its caption edited longer while the cover still opens; later Hide Again, and the
            // same photo shown again while its cover still closes.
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
