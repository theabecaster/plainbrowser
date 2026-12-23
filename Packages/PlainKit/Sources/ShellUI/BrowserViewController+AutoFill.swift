#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Foundation
import Observation
import os
import PerfSignposts
import Storage
import UIKit
import WebEngine

// MARK: - AutoFill

/// One window's AutoFill: the suggestion bar, the offer it stands for, and what was offered to
/// save this launch. One stored property on `BrowserViewController`.
final class AutoFillUIState: Observable {
    private let observation = ObservationRegistrar()
    lazy var bar = AutoFillBar()
    /// The offer the bar shows, and the tab it is for.
    private var _shown: (tab: UUID, offer: AutoFillOffer)?
    var shown: (tab: UUID, offer: AutoFillOffer)? {
        get {
            observation.access(self, keyPath: \.shown)
            return _shown
        }
        set {
            observation.withMutation(of: self, keyPath: \.shown) { _shown = newValue }
        }
    }
    /// The read of the store for the newest offer.
    var load: Task<Void, Never>?
    /// Save offers made this launch (`AutoFillRules.key`): each set of details is offered once.
    var asked = Set<String>()
    /// The bar is in the view tree with its constraints.
    var isInstalled = false
    /// Ties to the root view's keyboard guide: active only while the bar shows (an active tie to
    /// it binds the root view's layout to keyboard animations).
    var keyboardTies: [NSLayoutConstraint] = []
    /// A line the bar says in place of its suggestions for a moment.
    var note: Task<Void, Never>?
    /// The save offer on screen, and the last one answered with Save: an offer that leaves
    /// unanswered counts as passed.
    var saveOffer = 0
    var answeredSaveOffer = 0
    /// What a sent form held, while its offer waits behind a sheet or the tab switcher. Emptied
    /// when the offer is made or its time is up, so a card's number never waits in memory.
    var waitingToSave: [(capture: AutoFillCapture, replacing: UUID?)] = []
    var waitingToSaveExpiry: Task<Void, Never>?
    /// The page given room under it for the bar (`UIScrollView.autoFillBarRoom`), taken back when
    /// the bar goes.
    weak var roomedPage: UIScrollView?
    /// The keyboard is rising, falling or changing size (between `keyboardWillChangeFrame` and
    /// `keyboardDidChangeFrame`): the page and WebKit's own scroll to the field are not where
    /// they will rest, so the bar waits to measure and arrive.
    var keyboardMoving = false
    /// Some keyboard is on screen, as its last frame said.
    var keyboardUp = false
    var keyboardObservers: [any NSObjectProtocol] = []
    /// The bar's arrival (or its next reveal) waiting for the keyboard to settle, and the turn
    /// that started it: a newer offer or a hide drops an older one.
    var arrival: Task<Void, Never>?
    var arrivalTurn = 0
    /// The tab the bar is for (`shown`), to measure again when the keyboard moves.
    weak var shownTab: Tab?

    isolated deinit {
        keyboardObservers.forEach(NotificationCenter.default.removeObserver)
    }
}

extension BrowserViewController {
    var autoFillStore: any AutoFillStoring { session.stores.autoFill }

    /// Settings > AutoFill reads and writes the app's one store.
    func installAutoFill() {
        sheets.autoFillModel = AutoFillSettingsModel(store: autoFillStore)
        // The keyboard's moves, one notification each (never per frame): the bar measures the
        // page only once it rests (`arriveAutoFillBar`).
        let center = NotificationCenter.default
        autoFillUI.keyboardObservers = [
            center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
                let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                MainActor.assumeIsolated { self?.keyboardMovedForAutoFill(to: end, moving: true) }
            },
            center.addObserver(forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
                let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                MainActor.assumeIsolated { self?.keyboardMovedForAutoFill(to: end, moving: false) }
            },
        ]
        #if DEBUG
        // `-PlainAutoFillKeychainProbe` (the device check, `AutoFillDeviceTests`): the real
        // Keychain's answers to a test card and address, shown as one label the test reads.
        if ProcessInfo.processInfo.arguments.contains("-PlainAutoFillKeychainProbe") {
            Task { [weak self] in
                let report = await KeychainAutoFillStore.probe()
                guard let self else { return }
                let label = UILabel()
                label.numberOfLines = 0
                label.font = .preferredFont(forTextStyle: .caption2)
                label.text = report
                label.accessibilityIdentifier = "autoFill.probe"
                label.frame = CGRect(x: 16, y: 80, width: 300, height: 160)
                view.addSubview(label)
            }
        }
        #endif
    }

    /// The name the user set in the Passport, when there is one: where a first address starts.
    var autoFillSuggestedName: String? {
        guard let name = MessagesEntry.service?.profile.name.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        return name
    }

    /// The offers the user let pass in a row, kept across launches: three and Plain stops asking
    /// (`FixedChoices.autoFillSaveOffersBeforeQuiet`). A count, nothing about what was offered.
    private static let passedKey = "autoFill.saveOffersPassed"

    private var canShowAutoFill: Bool {
        !isShowingGallery && !isEditingAddress && privateLockUI.shield == nil && !isShowingReader
            && (presentedViewController == nil || presentedViewController?.isBeingDismissed == true)
    }

    // MARK: The suggestion bar

    /// A recognized field of a page took the keyboard, or gave it up. The store is read off the
    /// main thread; the bar shows only if the offer is still the tab's when the read returns.
    public func tab(_ tab: Tab, offersAutoFill offer: AutoFillOffer?) {
        autoFillUI.load?.cancel()
        guard let offer, tab === currentTab || isShownInOtherPane(tab.id), canShowAutoFill else {
            // Another tab's field losing focus says nothing about the bar on screen.
            if autoFillUI.shown?.tab == tab.id { hideAutoFillBar() }
            return
        }
        let store = autoFillStore
        let isPrivate = tab.isPrivate
        autoFillUI.load = Task { [weak self, weak tab] in
            let suggestions = await Self.suggestions(for: offer, store: store, offersAdding: !isPrivate)
            guard let self, let tab, !Task.isCancelled, tab.autoFillOffer == offer, canShowAutoFill else { return }
            guard !suggestions.isEmpty else { return hideAutoFillBar() }
            showAutoFillBar(suggestions, offer: offer, tab: tab)
        }
    }

    /// One suggestion per saved address or card. With no card saved, a card field offers to add
    /// one (never in a private tab, which saves nothing); with no address saved, nothing: the
    /// keyboard's own suggestions are there, and a sent form offers to save.
    static func suggestions(for offer: AutoFillOffer, store: any AutoFillStoring, offersAdding: Bool) async -> [AutoFillBar.Suggestion] {
        switch offer.group {
        case .address:
            let addresses = (try? await store.addresses()) ?? []
            let titles = addresses.map(\.title)
            return addresses.filter { !$0.isEmpty }.map { address in
                // Two addresses under one name are told apart by their street.
                let shared = titles.filter { $0 == address.title }.count > 1
                return AutoFillBar.Suggestion(
                    action: .address(address.id), glyph: .address, title: address.title,
                    detail: shared && !address.summary.isEmpty ? address.summary : nil,
                    accessibilityLabel: AutoFillRules.addressLabel(
                        address, detail: shared && !address.summary.isEmpty ? address.summary : nil
                    )
                )
            }
        case .card:
            guard await store.canKeepCards() else { return [] }
            let cards = (try? await store.cards()) ?? []
            if cards.isEmpty {
                guard offersAdding else { return [] }
                let scans = AutoFillAddCardSheet.canScan
                let title = scans ? AutoFillRules.scanCardTitle : AutoFillRules.addCardTitle
                return [AutoFillBar.Suggestion(
                    action: .addCard, glyph: scans ? .scanCard : .card, title: title, detail: nil, accessibilityLabel: title
                )]
            }
            return cards.map { card in
                AutoFillBar.Suggestion(
                    action: .card(card.id), glyph: .card, title: cards.count > 1 ? card.title : card.shortTitle,
                    // Another site's frame: the suggestion says where the card goes.
                    detail: offer.frameSite, accessibilityLabel: AutoFillRules.cardLabel(card, site: offer.frameSite)
                )
            }
        }
    }

    func showAutoFillBar(_ suggestions: [AutoFillBar.Suggestion], offer: AutoFillOffer, tab: Tab) {
        let bar = autoFillUI.bar
        if !autoFillUI.isInstalled {
            autoFillUI.isInstalled = true
            bar.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bar)
            // Over the keyboard's top edge; with no keyboard on screen (a hardware one), where a
            // toast sits, clear of the bar. Active only while the bar shows: a tie to the root
            // view's keyboard guide binds the root view's layout to keyboard animations.
            let rides = bar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -Spacing.s)
            rides.priority = .defaultHigh
            autoFillUI.keyboardTies = [
                bar.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Spacing.s),
                rides,
            ]
            // Rests at the safe area's bottom while hidden and untied so layout is never ambiguous.
            let rest = bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.s)
            rest.priority = .defaultLow
            NSLayoutConstraint.activate([
                // Over the pages, not the whole window: clear of the Duo's bar down the side.
                bar.centerXAnchor.constraint(equalTo: panes.view.centerXAnchor),
                bar.widthAnchor.constraint(lessThanOrEqualTo: panes.view.widthAnchor, constant: -Spacing.l * 2),
                bar.bottomAnchor.constraint(lessThanOrEqualTo: tabsUI.toast.bottomAnchor),
                rest,
            ])
            bar.didHide = { [weak self] in
                guard let self, self.autoFillUI.shown == nil else { return }
                NSLayoutConstraint.deactivate(self.autoFillUI.keyboardTies)
            }
        }
        NSLayoutConstraint.activate(autoFillUI.keyboardTies)
        autoFillUI.note?.cancel()
        autoFillUI.shown = (tab.id, offer)
        autoFillUI.shownTab = tab
        placeLowToast()
        bar.onPick = { [weak self, weak tab] action in
            guard let self, let tab else { return }
            pickAutoFill(action, offer: offer, in: tab)
        }
        bar.set(suggestions)
        bar.setPrivate(tab.isPrivate)
        bar.isBusy = false
        view.bringSubviewToFront(bar)
        arriveAutoFillBar(for: tab)
    }

    /// Brings the bar in, or keeps it, with the page moved so the bar covers neither the focused
    /// field nor the control after it nor the form's submit button, at any moment: the page is
    /// measured only once the keyboard rests (before, WebKit's own scroll to the field and the
    /// visual viewport are still on their way), and the page and the bar then move in one
    /// animation, the bar rising from behind the keyboard by as much as the page moves, so the
    /// two keep their distance throughout.
    private func arriveAutoFillBar(for tab: Tab) {
        autoFillUI.arrival?.cancel()
        autoFillUI.arrivalTurn &+= 1
        let turn = autoFillUI.arrivalTurn
        // With no keyboard yet the field's focus is ahead of it: a moment for it to start rising
        // (a hardware keyboard may never show one).
        let waitsForKeyboard = autoFillUI.keyboardMoving || !autoFillUI.keyboardUp
        autoFillUI.arrival = Task { [weak self, weak tab] in
            if waitsForKeyboard {
                // `keyboardSettledForAutoFill` ends the wait early; at most this long.
                try? await Task.sleep(for: FixedChoices.autoFillKeyboardWait)
            }
            guard let self, let tab, !Task.isCancelled, autoFillUI.arrivalTurn == turn else { return }
            await revealForAutoFillBar(tab, turn: turn)
        }
    }

    /// Only this window's keyboard counts: the one over this view, while this window holds the
    /// keys (on an iPad another window's keyboard says nothing about this page).
    private func keyboardMovedForAutoFill(to end: CGRect?, moving: Bool) {
        guard let window = view.window, window.isKeyWindow else { return }
        autoFillUI.keyboardMoving = moving
        if let end {
            let frame = view.convert(end, from: window.screen.coordinateSpace)
            autoFillUI.keyboardUp = end.height > 0 && frame.intersects(view.bounds)
        }
        if moving {
            // A measure taken now would be of a page still moving: it is dropped, and the bar
            // (or its next reveal) waits for the keyboard to rest again.
            if autoFillUI.shown != nil, let tab = autoFillUI.shownTab { arriveAutoFillBar(for: tab) }
        } else {
            keyboardSettledForAutoFill()
        }
    }

    /// The keyboard came to rest: a bar waiting for it arrives now, and a bar on screen keeps the
    /// field clear after the keyboard changed size (a number pad after a text field, a rotation).
    private func keyboardSettledForAutoFill() {
        guard let shown = autoFillUI.shown, let tab = autoFillUI.shownTab, tab.id == shown.tab, autoFillUI.keyboardUp else { return }
        autoFillUI.arrival?.cancel()
        autoFillUI.arrivalTurn &+= 1
        let turn = autoFillUI.arrivalTurn
        autoFillUI.arrival = Task { [weak self, weak tab] in
            guard let self, let tab, !Task.isCancelled else { return }
            await revealForAutoFillBar(tab, turn: turn)
        }
    }

    private func revealForAutoFillBar(_ tab: Tab, turn: Int) async {
        let bar = autoFillUI.bar
        view.layoutIfNeeded()
        let page = session.pool.scrollView(for: tab)
        if autoFillUI.roomedPage !== page { autoFillUI.roomedPage?.autoFillBarRoom = 0 }
        // The page can scroll its end clear of the bar (`autoFillBarRoom`), set before the
        // measure so the move can use it. Never less while the bar shows: a page moved into the
        // room stays where it is.
        if let page { page.autoFillBarRoom = max(page.autoFillBarRoom, bar.bounds.height + Spacing.s * 2) }
        autoFillUI.roomedPage = page
        // Where the bar rests (its center, not its frame: an arrival's or a leave's transform is
        // not its place) and the keyboard's top, in the page's own coordinates, a small gap left
        // above the bar. The engine knows the visible page's top.
        guard let page else { return }
        let barTop = bar.center.y - bar.bounds.height / 2
        let keyboardTop = view.keyboardLayoutGuide.layoutFrame.minY
        let band = AutoFillRevealBand(
            bottom: page.convert(CGPoint(x: 0, y: barTop - Spacing.xs), from: view).y,
            keyboard: page.convert(CGPoint(x: 0, y: keyboardTop), from: view).y
        )
        // nil: the focus moved on while the page was measured; its own offer measures again.
        guard let offer = autoFillUI.shown?.offer, autoFillUI.shown?.tab == tab.id,
              let target = await tab.autoFillRevealOffset(for: offer, band: band), !Task.isCancelled,
              autoFillUI.arrivalTurn == turn, autoFillUI.shown?.tab == tab.id, session.pool.scrollView(for: tab) === page
        else { return }
        let lift = max(0, target - page.contentOffset.y)
        // A page too short to scroll that far (a checkout's last step) gets the rest as room
        // under it too, while the bar shows.
        let end = page.contentSize.height + page.adjustedContentInset.bottom - page.bounds.height
        // Never more room than the page's visible height, however often it asks.
        if target > end + 0.5 { page.autoFillBarRoom = min(page.autoFillBarRoom + target - end, page.bounds.height) }
        let move: (() -> Void)? = lift > 0.5 ? { page.contentOffset.y = target } : nil
        if bar.isShowing {
            if let move { Motion.animate(Motion.reflow, changes: move) }
        } else {
            bar.show(rising: lift, alongside: move)
        }
    }

    func hideAutoFillBar(animated: Bool = true) {
        autoFillUI.load?.cancel()
        autoFillUI.note?.cancel()
        autoFillUI.arrival?.cancel()
        autoFillUI.arrivalTurn &+= 1
        autoFillUI.shown = nil
        placeLowToast()
        autoFillUI.roomedPage?.autoFillBarRoom = 0
        autoFillUI.roomedPage = nil
        if autoFillUI.isInstalled {
            autoFillUI.bar.hide(animated: animated)
            // If hidden before `bar.show` ran, `hide` returns early with no fade to wait for.
            if autoFillUI.bar.isHidden {
                NSLayoutConstraint.deactivate(autoFillUI.keyboardTies)
            }
        }
    }

    /// The bar goes when its page is no longer what is on screen: another tab, the switcher, the
    /// search field, a sheet, the private lock. Called from `updateButtons`.
    func endAutoFillIfLeft() {
        guard let shown = autoFillUI.shown else { return }
        let stays = (currentTab?.id == shown.tab || isShownInOtherPane(shown.tab)) && canShowAutoFill
        if !stays { hideAutoFillBar() }
    }

    /// The bar says one line in place of its suggestions, then goes: a fill that could not
    /// happen is said where the user tapped (a toast would sit under the keyboard).
    private func noteInAutoFillBar(_ message: String) {
        autoFillUI.bar.say(message)
        autoFillUI.note?.cancel()
        autoFillUI.note = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.toastDuration)
            guard !Task.isCancelled else { return }
            self?.hideAutoFillBar()
        }
    }

    // MARK: A tap on a suggestion

    private func pickAutoFill(_ action: AutoFillBar.Suggestion.Action, offer: AutoFillOffer, in tab: Tab) {
        let store = autoFillStore
        switch action {
        case .address(let id):
            let interval = Signposts.signposter.beginInterval(Signposts.autoFillTap)
            Task { [weak self, weak tab] in
                let address = (try? await store.addresses())?.first { $0.id == id }
                guard let self, let tab, let address else {
                    return Signposts.signposter.endInterval(Signposts.autoFillTap, interval, "address gone")
                }
                let outcome = await tab.fill(.address(address), for: offer)
                Signposts.signposter.endInterval(Signposts.autoFillTap, interval, "address \(outcome.filled)")
                if outcome.filled == 0 { noteInAutoFillBar(AutoFillRules.nothingFilledMessage) } else { hideAutoFillBar() }
            }
        case .card(let id):
            // The system's ask can take the keyboard, and the focus with it: the engine keeps
            // the form for the answer.
            guard tab.holdAutoFill(offer) else { return hideAutoFillBar() }
            let interval = Signposts.signposter.beginInterval(Signposts.autoFillTap)
            autoFillUI.bar.isBusy = true
            Task { [weak self, weak tab] in
                let summary = (try? await store.cards())?.first { $0.id == id }
                do {
                    guard let summary else { throw AutoFillStoreError.notFound }
                    // The Keychain asks for Face ID, Touch ID or the passcode here, every time.
                    let card = try await store.card(id, reason: AutoFillRules.fillReason(summary))
                    guard let self, let tab else {
                        return Signposts.signposter.endInterval(Signposts.autoFillTap, interval, "left")
                    }
                    let outcome = await tab.fill(.card(card), for: offer)
                    Signposts.signposter.endInterval(Signposts.autoFillTap, interval, "card \(outcome.filled)")
                    if outcome.filled == 0 { noteInAutoFillBar(AutoFillRules.nothingFilledMessage) } else { hideAutoFillBar() }
                } catch AutoFillStoreError.cancelled {
                    // The user said no: the suggestion is still there.
                    Signposts.signposter.endInterval(Signposts.autoFillTap, interval, "cancelled")
                    self?.autoFillUI.bar.isBusy = false
                } catch AutoFillStoreError.notFound {
                    Signposts.signposter.endInterval(Signposts.autoFillTap, interval, "gone")
                    self?.noteInAutoFillBar(AutoFillRules.cardGoneMessage)
                } catch {
                    Signposts.signposter.endInterval(Signposts.autoFillTap, interval, "failed")
                    guard let self else { return }
                    Haptic.failed.play(in: view)
                    noteInAutoFillBar(AutoFillRules.notConfirmedMessage)
                }
            }
        case .addCard:
            hideAutoFillBar()
            present(
                sheets.addCard(startsScanning: AutoFillAddCardSheet.canScan) { _ in },
                signpost: Signposts.autoFillSettings
            )
        }
    }

    // MARK: The offer to save

    /// A form the user filled by hand was sent and its page moved on. One toast asks, once per
    /// set of details per launch; never for a private tab (the engine never reports one), and
    /// not at all once the user has let three offers pass.
    public func tab(_ tab: Tab, sent captures: [AutoFillCapture]) {
        guard FixedChoices.autoFillSavesInPrivate || !tab.isPrivate,
              tab === currentTab || isShownInOtherPane(tab.id) else { return }
        let store = autoFillStore
        let passed = TestIsolation.defaults.integer(forKey: Self.passedKey)
        let asked = autoFillUI.asked
        // The offer is about the page that was just sent: it is made while that tab is still on
        // screen and soon, or not at all. What the form held is dropped with it.
        let deadline = ContinuousClock.now + FixedChoices.autoFillSaveOfferWait
        let tabID = tab.id
        Task { [weak self] in
            let addresses = (try? await store.addresses()) ?? []
            let cards = (try? await store.cards()) ?? []
            let canKeepCards = await store.canKeepCards()
            var offers: [(capture: AutoFillCapture, replacing: UUID?)] = []
            for capture in captures {
                let decision = AutoFillRules.saveDecision(
                    for: capture, addresses: addresses, cards: cards, canKeepCards: canKeepCards, passed: passed, asked: asked
                )
                if case .offer(let replacing) = decision { offers.append((capture, replacing)) }
            }
            guard let self, !offers.isEmpty else { return }
            offers.forEach { autoFillUI.asked.insert(AutoFillRules.key($0.capture)) }
            autoFillUI.waitingToSave = offers
            autoFillUI.waitingToSaveExpiry?.cancel()
            autoFillUI.waitingToSaveExpiry = Task { [weak self] in
                try? await Task.sleep(until: deadline)
                guard !Task.isCancelled else { return }
                self?.autoFillUI.waitingToSave = []
            }
            showToastWhenFree { [weak self] in
                guard let self else { return }
                let offers = autoFillUI.waitingToSave
                autoFillUI.waitingToSave = []
                autoFillUI.waitingToSaveExpiry?.cancel()
                guard !offers.isEmpty, ContinuousClock.now < deadline, currentTab?.id == tabID || isShownInOtherPane(tabID)
                else { return }
                offerToSave(offers)
            }
        }
    }

    private func offerToSave(_ offers: [(capture: AutoFillCapture, replacing: UUID?)]) {
        Signposts.signposter.emitEvent(Signposts.autoFillSave, "shown")
        autoFillUI.saveOffer += 1
        let number = autoFillUI.saveOffer
        // VoiceOver needs the time to reach the question and its button.
        let duration = FixedChoices.autoFillSaveOfferDuration * (UIAccessibility.isVoiceOverRunning ? 4 : 1)
        tabsUI.toast.show(
            AutoFillRules.saveQuestion(offers.map(\.capture)), button: AutoFillRules.saveButton,
            duration: duration
        ) { [weak self] in
            self?.autoFillUI.answeredSaveOffer = number
            self?.save(offers)
        }
        // Let pass: counted, so three in a row end the offers.
        Task { [weak self] in
            try? await Task.sleep(for: duration + .seconds(1))
            guard let self, autoFillUI.answeredSaveOffer != number else { return }
            Signposts.signposter.emitEvent(Signposts.autoFillSave, "passed")
            let defaults = TestIsolation.defaults
            defaults.set(defaults.integer(forKey: Self.passedKey) + 1, forKey: Self.passedKey)
        }
    }

    private func save(_ offers: [(capture: AutoFillCapture, replacing: UUID?)]) {
        let store = autoFillStore
        TestIsolation.defaults.set(0, forKey: Self.passedKey)
        Task { [weak self] in
            var saved = true
            for offer in offers {
                do {
                    switch offer.capture {
                    case .address(let address):
                        try await store.save(address)
                    case .card(var card):
                        // A renewed card takes the old one's place.
                        if let replacing = offer.replacing { card.id = replacing }
                        try await store.save(card)
                    }
                } catch {
                    saved = false
                }
            }
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.autoFillSave, "\(saved ? "saved" : "failed", privacy: .public)")
            // The save shows nowhere else on screen: the toast says where it went.
            showToastWhenFree(isFailure: !saved) { [weak self] in
                self?.tabsUI.toast.show(
                    saved ? AutoFillRules.savedMessage : AutoFillRules.saveFailedMessage, haptic: saved ? .success : .failed,
                    duration: saved ? FixedChoices.toastDuration : FixedChoices.toastInstructionDuration
                )
            }
        }
    }
}
#endif
