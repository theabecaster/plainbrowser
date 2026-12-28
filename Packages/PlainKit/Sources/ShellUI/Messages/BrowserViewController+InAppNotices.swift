#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import PerfSignposts
import UIKit

/// The card for a push that arrives while Plain is in front (docs/research/in-app-notices.md), in
/// one window. The rules are `InAppNoticeRules`'; this shows, times and removes the card. Nothing
/// here exists while no notice shows: no view, no timer.
final class InAppNoticeUIState {
    var queue = InAppNoticeQueue(limit: FixedChoices.inAppNoticeWaiting)
    var card: InAppNoticeCard?
    /// Falling, thrown or fading: still on the screen, with their words.
    var leaving: [InAppNoticeCard] = []
    /// The screen it is on keeps it: a sheet that takes it along leaves nothing behind here.
    weak var held: InAppNoticeHeld?
    /// Looks at the screen under the card and ends its time; only while a notice shows or waits.
    var watch: Task<Void, Never>?
    /// The bottom of what hung under the top bar as the card came: it lies under that for all its
    /// stay, so it never jumps when the other goes.
    var hangsUnder: CGFloat = 0
    var isTouched = false
    /// The time left to read it, counted only while nothing holds it.
    var left: TimeInterval = 0
    /// How long it has shown, and how long it has waited for the caret.
    var shownFor: TimeInterval = 0
    var waited: TimeInterval = 0
    var form = InAppNoticeRules.Form.wait
    /// The app has had its message as unread: read from then on means read by the person.
    var wasUnread = false
    var hooks: InAppNoticeHooks?
    let haptics = HapticFigurePlayer()
    /// The card's arrival: its picture, then its turn to be felt and heard.
    var speech: Task<Void, Never>?
    var hasSpoken = false
    /// The last notice being made ready: they show in the order they came.
    var preparing: Task<Void, Never>?
    /// Goes up as the window leaves the screen: what was being made ready then stays away.
    var visit = 0
}

/// What the app answers for a notice.
@MainActor
public struct InAppNoticeHooks {
    /// A tap: what a tap on the notification does, in this window.
    public var open: (InAppNotice, _ sceneID: String?) -> Void
    /// Whether it still may show, and still has something to say.
    public var standing: (InAppNotice) -> InAppNoticeRules.Standing
    /// The chat is on screen, in any window.
    public var isOnScreen: (String) -> Bool

    public init(
        open: @escaping (InAppNotice, String?) -> Void, standing: @escaping (InAppNotice) -> InAppNoticeRules.Standing, isOnScreen: @escaping (String) -> Bool
    ) {
        self.open = open
        self.standing = standing
        self.isOnScreen = isOnScreen
    }
}

extension BrowserViewController {
    /// A push the rules let through, for this window (the one in front).
    public func showInAppNotice(_ notice: InAppNotice, hooks: InAppNoticeHooks) {
        let ui = inAppNoticeUI
        ui.hooks = hooks
        InAppNoticeLog.say("push \(notice.push.logName): \(ui.held != nil ? "DROPPED, a held chat is up" : whyInAppNotice(notice))")
        guard ui.held == nil, inAppNoticeForm(notice) != .nothing else { return }
        // Its picture first, decoded off the main thread, so nothing is made in a moving frame.
        let chat = inAppNoticeContent(notice, form: .full).chat, before = ui.preparing, visit = ui.visit
        ui.preparing = Task { [weak self] in
            await before?.value
            await InAppNoticeCard.prepare(chat)
            if ui.visit != visit || self == nil { InAppNoticeLog.say("push \(notice.push.logName): DROPPED, the window left the screen while its drawing parts were made") }
            guard ui.visit == visit else { return }
            self?.queueInAppNotice(notice)
        }
    }

    private func queueInAppNotice(_ notice: InAppNotice) {
        let ui = inAppNoticeUI
        // A held chat has the screen: what comes in meanwhile is the unread mark's.
        // Signed out or hidden while its picture was made: it may not take a shown card's place either.
        guard ui.held == nil, inAppNoticeForm(notice) != .nothing, ui.hooks?.standing(notice) != .gone else {
            return InAppNoticeLog.say("push \(notice.push.logName): DROPPED once its parts were ready: held \(ui.held != nil), \(whyInAppNotice(notice)), \(ui.hooks?.standing(notice) ?? .unread)")
        }
        let change = ui.queue.add(notice)
        InAppNoticeLog.say("push \(notice.push.logName): parts ready, queue says \(change), \(ui.queue.waiting.count) waiting, a card up \(ui.card != nil)")
        switch change {
        case .show: beginInAppNotice(notice)
        case .update: updateInAppNotice(notice)
        case .wait, .tooLate: break
        }
    }

    // MARK: The screen

    /// The window now shows private tabs, or is recorded: a card with someone's words is off the
    /// screen in the same turn, not at the next look, and without a fade.
    func inAppNoticeScreenChanged() {
        let ui = inAppNoticeUI
        // Asked as the scene comes forward too, before the view is made: never the one to make it.
        if showsPrivateContent || viewIfLoaded?.window?.traitCollection.sceneCaptureState == .active { dropLeavingInAppNotices() }
        guard ui.card != nil, ui.form == .full, let notice = ui.queue.shown, inAppNoticeForm(notice) != .full else { return }
        leaveInAppNotice(.atOnce, why: "screen")
    }

    /// The window left the screen: nothing of it waits there for the return.
    func dropInAppNotices() {
        let ui = inAppNoticeUI
        ui.visit += 1
        dropLeavingInAppNotices()
        guard ui.queue.shown != nil else { return }
        endInAppNotices(.atOnce, why: "screen")
    }

    private func dropLeavingInAppNotices() {
        let cards = inAppNoticeUI.leaving
        inAppNoticeUI.leaving = []
        for card in cards { card.removeFromSuperview() }
    }

    /// For the log: the form, and what of the screen decided it.
    private func whyInAppNotice(_ notice: InAppNotice, cardFrame: CGRect? = nil) -> String {
        #if DEBUG
        guard let screen = inAppNoticeScreen(notice, cardFrame: cardFrame) else { return "nothing (no window)" }
        let why = [
            screen.isFront ? nil : "not in front (scene \(view.window?.windowScene?.activationState.rawValue ?? -9), key \(view.window?.isKeyWindow == true))",
            screen.isCovered ? "covered" : nil, screen.isFullScreen ? "full screen" : nil, screen.isPrivate ? "private" : nil,
            screen.isCaptured ? "captured" : nil, screen.showsChat ? "chat open" : nil, screen.showsList ? "chat list" : nil,
            screen.mustWait ? (isEditingAddress ? "typing an address" : "caret in its place") : nil,
        ].compactMap { $0 }
        return "\(InAppNoticeRules.form(of: notice, on: screen)) (\(why.isEmpty ? "clear" : why.joined(separator: ", ")))"
        #else
        return ""
        #endif
    }

    func inAppNoticeForm(_ notice: InAppNotice, cardFrame: CGRect? = nil) -> InAppNoticeRules.Form {
        inAppNoticeScreen(notice, cardFrame: cardFrame).map { InAppNoticeRules.form(of: notice, on: $0) } ?? .nothing
    }

    private func inAppNoticeScreen(_ notice: InAppNotice, cardFrame: CGRect?) -> InAppNoticeRules.Screen? {
        guard let window = view.window, let scene = window.windowScene else { return nil }
        var screen = InAppNoticeRules.Screen()
        screen.isFront = scene.activationState == .foregroundActive && window.isKeyWindow
        screen.isCovered = SceneCover.shared.isCovered(scene)
        screen.isFullScreen = currentTab?.isFullscreen == true
        screen.isPrivate = showsPrivateContent
        screen.isCaptured = window.traitCollection.sceneCaptureState == .active
        screen.showsChat = notice.conversation.map { inAppNoticeUI.hooks?.isOnScreen($0) == true } ?? false
        let list = messagesShowsInPane ? (isMessagesOpen ? sidePaneUI.controller?.messages : nil) : (isMessagesSurfaceOpen ? messagesUI.surface : nil)
        // A list in the pane is put away while the switcher shows.
        screen.showsList = !isShowingGallery && list?.isListShownAlone == true
        // An address or a search being typed has the screen to itself; any other field keeps its
        // caret clear.
        if isEditingAddress {
            screen.mustWait = true
        } else if let cardFrame, let caret = Self.caret(in: window) {
            screen.mustWait = caret.intersects(cardFrame.insetBy(dx: 0, dy: -Spacing.s))
        }
        return screen
    }

    /// The caret (or the selection's end) of whatever is being typed in, a page's field included.
    private static func caret(in window: UIWindow) -> CGRect? {
        guard let field = window.inAppNoticeFirstResponder as? (UIView & UITextInput), let range = field.selectedTextRange else { return nil }
        let rect = field.caretRect(for: range.end)
        guard !rect.isNull, !rect.isInfinite, !rect.isEmpty || rect.height > 0 else { return nil }
        return field.convert(rect, to: window)
    }

    /// Under the clock and, where the chrome is on top, under its band: the page's own strip, so
    /// it never covers a control, the Dynamic Island or the Duo's clock corner.
    func placeInAppNotice(_ card: InAppNoticeCard, in window: UIWindow) -> CGRect {
        var safe = window.bounds.inset(by: window.safeAreaInsets)
        // In the middle of the page, as all that floats over it (`TopBarLayout.overlayCenter`):
        // beside a side pane, a sidebar or the Duo's side bar, of what is left for the page. The
        // switcher has the whole window.
        if !isMessagesSurfaceOpen, !isShowingGallery {
            let page = chromeOnTop ? view.convert(duo.chromeLane.layoutFrame, to: window) : panes.view.convert(panes.view.bounds, to: window)
            let area = page.intersection(safe)
            if area.width > 0 { (safe.origin.x, safe.size.width) = (area.minX, area.width) }
        }
        var top = safe.minY + Spacing.m
        if chromeOnTop, !isMessagesSurfaceOpen { top = max(top, view.convert(CGPoint(x: 0, y: duo.top.bandHeight.constant), to: window).y + Spacing.s) }
        let width = min(safe.width - 2 * Spacing.s, CGFloat(FixedChoices.inAppNoticeMaxWidth))
        let height = card.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        // The page's question about its appearance is read and answered first (seen on the open
        // Duo in dark, 2026-12-23: the card lay over its words). At the largest text there may be
        // no room under it.
        if inAppNoticeUI.card == nil { inAppNoticeUI.hangsUnder = darkPagesQuestionBottom(in: window) }
        let under = inAppNoticeUI.hangsUnder + Spacing.s
        if inAppNoticeUI.hangsUnder > top, under + height < safe.maxY { top = under }
        return CGRect(x: (safe.midX - width / 2).rounded(), y: top, width: width, height: height)
    }

    // MARK: The card

    private func beginInAppNotice(_ notice: InAppNotice) {
        let ui = inAppNoticeUI
        ui.form = .wait
        ui.wasUnread = false
        ui.hasSpoken = false
        ui.waited = 0
        tickInAppNotice(0)
        guard ui.queue.shown != nil, ui.watch == nil else { return }
        ui.watch = Task { [weak self] in
            let step = FixedChoices.inAppNoticeCheck
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(step))
                guard !Task.isCancelled, let self else { return }
                self.tickInAppNotice(step)
            }
        }
    }

    private func updateInAppNotice(_ notice: InAppNotice) {
        let ui = inAppNoticeUI
        guard let card = ui.card, let window = view.window else { return }
        let form = inAppNoticeForm(notice)
        ui.wasUnread = false
        // Its words may no longer show here.
        guard form == ui.form else { return tickInAppNotice(0) }
        card.show(inAppNoticeContent(notice, form: form))
        let frame = placeInAppNotice(card, in: window)
        Motion.animate(spring: Motion.contentSpring) {
            card.bounds.size = frame.size
            card.center = CGPoint(x: frame.midX, y: frame.midY)
            card.layoutIfNeeded()
        }
        ui.left = Self.readingTime(notice)
        // Heard as the first one was; until that one is spoken, it is the newer words' turn.
        // The words of the one just heard are not a second one.
        if ui.hasSpoken, !notice.isLate { announceInAppNotice(card) }
        Signposts.signposter.emitEvent(Signposts.inAppNotice, "update")
    }

    private func inAppNoticeContent(_ notice: InAppNotice, form: InAppNoticeRules.Form) -> InAppNoticeCard.Content {
        if form == .neutral { return .init(title: "", body: notice.neutralBody ?? "", chat: nil) }
        let isRequest = notice.push.kind == .request
        let chat = isRequest ? nil : notice.conversation.flatMap(UUID.init(uuidString:)).flatMap { messagesModel?.summary($0) }
        // A claim's tap opens the site's comments, so it has their symbol.
        let symbol = isRequest ? "person.fill.badge.plus" : notice.push.site != nil ? "text.bubble" : "message.fill"
        return .init(title: notice.title, body: notice.body, chat: chat, symbol: symbol)
    }

    private static func readingTime(_ notice: InAppNotice) -> TimeInterval {
        if UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning { return FixedChoices.inAppNoticeVoiceOverDuration }
        return notice.body.count > FixedChoices.inAppNoticeLongText ? FixedChoices.inAppNoticeLongDuration : FixedChoices.inAppNoticeDuration
    }

    private func tickInAppNotice(_ step: TimeInterval) {
        let ui = inAppNoticeUI
        guard let notice = ui.queue.shown, let window = view.window else { return endInAppNotices(.atOnce, why: "screen") }
        // Read, unsent or muted somewhere else: the card has nothing left to say.
        let standing = ui.hooks?.standing(notice) ?? .unread
        if standing != .unread { InAppNoticeLog.say("look at \(notice.push.logName): \(standing)") }
        switch standing {
        case .gone: return leaveInAppNotice(.atOnce, why: "screen")
        case .over: return leaveInAppNotice(.hurried, why: "screen")
        case .read where ui.wasUnread: return leaveInAppNotice(.hurried, why: "screen")
        case .read: break
        case .unread: ui.wasUnread = true
        }
        let isPrivate = showsPrivateContent
        let card = ui.card ?? makeInAppNoticeCard(isPrivate: isPrivate)
        if ui.card == nil { card.show(inAppNoticeContent(notice, form: inAppNoticeForm(notice))) }
        let place = placeInAppNotice(card, in: window), form = inAppNoticeForm(notice, cardFrame: place)
        if form == .nothing || form == .wait { InAppNoticeLog.say("look at \(notice.push.logName): \(whyInAppNotice(notice, cardFrame: place)), a card up \(ui.card != nil)") }
        switch form {
        case .nothing:
            leaveInAppNotice(.hurried, why: "screen")
        case .wait where ui.card == nil:
            ui.waited += step
            if ui.waited >= FixedChoices.inAppNoticeTypingWait { leaveInAppNotice(.hurried, why: "screen") }
        case .wait:
            // The caret came to it: it goes, and nothing covers what is being typed.
            leaveInAppNotice(.hurried, why: "screen")
        case .neutral, .full:
            if ui.card == nil {
                // The one before it still hangs by a corner there.
                guard !ui.leaving.contains(where: \.holdsOn) else { return }
                presentInAppNotice(card, notice: notice, form: form, in: window)
            } else if form != ui.form {
                guard ui.form != .full else { return leaveInAppNotice(.atOnce, why: "screen") }
                ui.form = form
                card.show(inAppNoticeContent(notice, form: form))
            } else if !ui.isTouched, card.bounds.size != place.size || card.center != CGPoint(x: place.midX, y: place.midY) {
                // A turn, a fold, a pane: where it belongs now.
                card.bounds.size = place.size
                card.center = CGPoint(x: place.midX, y: place.midY)
                card.moved()
            }
            guard !ui.isTouched, !card.accessibilityElementIsFocused() else { return card.freshen() }
            guard !card.isAging else {
                if card.isAgingTooLong { leaveInAppNotice(.atOnce, why: "time") }
                return
            }
            ui.left -= step
            ui.shownFor += step
            // A sticker ages in the last part of its time, then says so itself (`onAged`).
            func isOver(in more: TimeInterval) -> Bool {
                ui.left <= more || (!ui.queue.waiting.isEmpty && ui.shownFor + more >= FixedChoices.inAppNoticeMinimum)
            }
            if isOver(in: InAppNoticeCard.dries), card.age() { return }
            if isOver(in: 0) { leaveInAppNotice(.time, why: "time") }
        }
    }

    private func makeInAppNoticeCard(isPrivate: Bool) -> InAppNoticeCard {
        InAppNoticeCard(isPrivate: isPrivate)
    }

    private func presentInAppNotice(_ card: InAppNoticeCard, notice: InAppNotice, form: InAppNoticeRules.Form, in window: UIWindow) {
        let ui = inAppNoticeUI
        ui.card = card
        ui.form = form
        ui.left = Self.readingTime(notice)
        ui.shownFor = 0
        card.show(inAppNoticeContent(notice, form: form))
        card.onTap = { [weak self] in self?.openInAppNotice() }
        card.onLift = { [weak self] in self?.liftInAppNotice() }
        card.onThrow = { [weak self] velocity in self?.leaveInAppNotice(.thrown(velocity: velocity), why: "swipe") }
        card.onTouch = { [weak ui] in
            ui?.isTouched = $0
            // Let go, it is there a moment longer: a finger pressed it on again.
            if !$0, let left = ui?.left { ui?.left = max(left, FixedChoices.inAppNoticeMinimum) }
        }
        card.onAged = { [weak self, weak card] in
            guard let self, let card, self.inAppNoticeUI.card === card else { return }
            // VoiceOver came to it since the last look.
            if self.inAppNoticeUI.isTouched || card.accessibilityElementIsFocused() { return card.freshen() }
            self.leaveInAppNotice(.time, why: "time")
        }
        card.onCapture = { [weak self] in self?.inAppNoticeScreenChanged() }
        window.addSubview(card)
        card.frame = placeInAppNotice(card, in: window)
        ui.speech = Task { [weak self] in
            await card.prepareToArrive()
            self?.arriveInAppNotice(card, notice: notice)
        }
    }

    private func arriveInAppNotice(_ card: InAppNoticeCard, notice: InAppNotice) {
        let ui = inAppNoticeUI
        guard ui.card === card else { return }
        // The screen, the account and the chat as they are now, not as they were before its drawing.
        tickInAppNotice(0)
        if ui.card !== card { InAppNoticeLog.say("NOT SHOWN \(notice.push.logName): its card went as its picture was drawn") }
        guard ui.card === card else { return }
        // Its time starts now, not with the drawing of its picture.
        ui.left = Self.readingTime(notice)
        ui.shownFor = 0
        card.onArrive = { [weak self, weak card] press, began in
            #if DEBUG
            // From then on a tap is for it: what a UI test's tap waits on.
            if let card {
                DispatchQueue.main.asyncAfter(deadline: .now() + max(card.stillAt - CACurrentMediaTime(), 0)) { [weak self, weak card] in
                    if let card, self?.inAppNoticeUI.card === card { TestIsolation.note("noticeRests") }
                }
            }
            #endif
            if let card { self?.speakInAppNotice(card, notice: notice, press: press, began: began) }
        }
        card.arrive()
        InAppNoticeLog.say("SHOWS \(notice.push.logName)")
        Signposts.signposter.emitEvent(Signposts.inAppNotice, "show")
    }

    /// What is felt and spoken as a card arrives, in one place: a toast that is speaking has its
    /// moment first (docs/state-rules.md, "The in-app notice"), and by then the press is over, so
    /// one light tap stands for it.
    private func speakInAppNotice(_ card: InAppNoticeCard, notice: InAppNotice, press: HapticFigure?, began: CFTimeInterval) {
        let ui = inAppNoticeUI
        guard ui.card === card else { return }
        // Felt only when its push would have been heard: the first of a run, never each one.
        guard ToastView.speaksUntil > .now else {
            if notice.push.sounds {
                if let press { ui.haptics.play(press, in: card, from: began) } else { Haptic.tap.play(in: card) }
            }
            return announceInAppNotice(card)
        }
        ui.speech = Task { [weak self, weak card] in
            while ToastView.speaksUntil > .now {
                try? await Task.sleep(until: ToastView.speaksUntil, clock: .continuous)
                if Task.isCancelled { return }
            }
            guard let card, self?.inAppNoticeUI.card === card else { return }
            if notice.push.sounds { Haptic.tap.play(in: card) }
            self?.announceInAppNotice(card)
        }
    }

    private func announceInAppNotice(_ card: InAppNoticeCard) {
        inAppNoticeUI.hasSpoken = true
        guard let label = card.accessibilityLabel else { return }
        ToastView.speaksUntil = .now + ToastView.speech(of: label)
        // After what VoiceOver is saying, as the system's own notices are.
        UIAccessibility.post(notification: .announcement, argument: NSAttributedString(
            string: label, attributes: [.accessibilitySpeechQueueAnnouncement: true]
        ))
    }

    /// The card goes, and the next chat's comes.
    private func leaveInAppNotice(_ how: InAppNoticeCard.Leaving, why: StaticString) {
        let ui = inAppNoticeUI
        InAppNoticeLog.say("leaves \(ui.queue.shown?.push.logName ?? "-"): \(how) (\(why)), a card up \(ui.card != nil), shown \(String(format: "%.2f", ui.shownFor)) s")
        if let card = ui.card {
            ui.leaving.append(card)
            card.leave(how) { [weak ui] in
                card.removeFromSuperview()
                ui?.leaving.removeAll { $0 === card }
            }
            Signposts.signposter.emitEvent(Signposts.inAppNotice, "\(why, privacy: .public)")
        }
        ui.card = nil
        ui.isTouched = false
        ui.speech?.cancel()
        ui.speech = nil
        ui.haptics.cancel()
        if let next = ui.queue.next() {
            beginInAppNotice(next)
        } else {
            ui.watch?.cancel()
            ui.watch = nil
        }
    }

    private func endInAppNotices(_ how: InAppNoticeCard.Leaving, why: StaticString) {
        inAppNoticeUI.queue.removeAll()
        leaveInAppNotice(how, why: why)
    }

    // MARK: What it does

    private func openInAppNotice() {
        guard let notice = inAppNoticeUI.queue.shown else { return }
        endInAppNotices(.opened, why: "tap")
        inAppNoticeUI.hooks?.open(notice, view.window?.windowScene?.session.persistentIdentifier)
    }

    /// Held or pulled down: the chat itself, grown out of the card. A notice with no chat (a
    /// request, a row Plain wrote) opens as a tap does.
    private func liftInAppNotice() {
        let ui = inAppNoticeUI
        guard let notice = ui.queue.shown, let card = ui.card, let model = messagesModel, notice.push.kind != .request,
              let id = notice.conversation.flatMap(UUID.init(uuidString:)), model.summary(id) != nil,
              let window = view.window, let messages = makeMessagesController(style: .held)
        else { return openInAppNotice() }
        let held = InAppNoticeHeld(messages: messages, model: model, conversation: id, from: card.frame, isPrivate: showsPrivateContent)
        // A link or a post leaves the held chat for the page, as it does from Messages.
        let open: (URL) -> Void = { [weak self, weak held] url in
            guard let self else { return }
            let ticket = self.sidePaneUI.ticket()
            held?.close { self.messagesOpenLink(url, cause: .late(ticket, door: "inAppNotice.link")) }
        }
        messages.onOpenLink = open
        messages.onOpenPost = { open($0.card.url) }
        held.onOpen = { [weak self] in
            self?.inAppNoticeUI.hooks?.open(notice, self?.view.window?.windowScene?.session.persistentIdentifier)
        }
        held.onClosed = { [weak ui] in ui?.held = nil }
        ui.held = held
        // Its own reply field takes the keyboard when it is tapped; the page's goes down now.
        window.endEditing(true)
        guard held.show(over: self) else {
            ui.held = nil
            return openInAppNotice()
        }
        endInAppNotices(.opened, why: "hold")
    }
}

private extension UIView {
    /// Looked for only while a card shows or waits.
    var inAppNoticeFirstResponder: UIResponder? {
        if isFirstResponder { return self }
        for view in subviews where !view.isHidden {
            if let found = view.inAppNoticeFirstResponder { return found }
        }
        return nil
    }
}

#if DEBUG
extension BrowserViewController {
    /// `-PlainInAppNotices` with `-PlainMessagesDesign`: a UI test posts
    /// "dev.plain.inAppNotice.<n>" (Darwin) and the n-th push of `InAppNoticeTestHook` arrives;
    /// 99 takes the card away, 98 shows a toast.
    func startInAppNoticeTestsIfAsked() {
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.isActive, arguments.contains("-PlainInAppNotices") else { return }
        InAppNoticeTestHook.browser = self
        if InAppNoticeLog.isOn, let window = view.window {
            let log = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            log.isUserInteractionEnabled = false
            log.isAccessibilityElement = true
            log.accessibilityIdentifier = "plainNoticeLog"
            window.addSubview(log)
            InAppNoticeLog.changed = { [weak log] in log?.accessibilityValue = InAppNoticeLog.lines.joined(separator: "\n") }
            InAppNoticeLog.say("listening")
        }
        for n in Array(InAppNoticeTestHook.pushes.indices) + [98, 99] {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, name, _, _ in
                    guard let n = name.flatMap({ Int(($0.rawValue as String).split(separator: ".").last ?? "") }) else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { InAppNoticeTestHook.arrive(n) } }
                }, "dev.plain.inAppNotice.\(n)" as CFString, nil, .deliverImmediately
            )
        }
    }

    fileprivate func clearInAppNoticeForTest() { endInAppNotices(.hurried, why: "test") }
}

@MainActor
private enum InAppNoticeTestHook {
    static weak var browser: BrowserViewController?

    /// One push of each kind, in the words the notification extension gives it
    /// (`NotificationComposer`): the chat's title among the made-up ones, and the row's body.
    enum Kind { case message, request, neutral, site, late }
    static let pushes: [(chat: String, body: String, kind: Kind)] = [
        ("Ana Reyes", "Are you at the station yet?", .message),
        ("Ana Reyes", "I got us the table by the window for eight, but they only hold it for ten minutes, so text me when you are on the train", .message),
        ("Ana Reyes", String(localized: "Photo"), .message),
        ("Ana Reyes", String(localized: "Sent a link"), .message),
        ("Run club", "Sam Okafor: Route for Sunday is up. 14k, flat, coffee at the end", .message),
        ("Run club", "Ivy Tran: @Abe can you bring the bibs?", .message),
        ("Run club", "Noor Haddad: Same here, see you at seven", .message),
        ("Ana Reyes", String(localized: "Reacted \("❤️") to your message"), .message),
        ("", NotificationChoices.requestBody(name: "Ben Ortiz", handle: "ben"), .request),
        ("Leo Park", "Leaving the house in 10 min", .message),
        ("Mia Chen", NotificationChoices.commentMentionBody(host: "nytimes.com", caption: "Mia is right about the bridge"), .message),
        ("Ana Reyes", "", .neutral),
        ("Ana Reyes", "Platform 4, by the stairs", .message),
        ("Leo Park", "Did you see the score?", .message),
        ("Alexandria Montgomery-Okonkwo y Fernández", "On my way", .message),
        ("Plain", "nytimes.com is yours to manage.", .site),
        ("Ana Reyes", "The table is by the window, and they only hold it for ten minutes", .late),
    ]

    static func arrive(_ n: Int) {
        InAppNoticeLog.say("post \(n) heard")
        guard let browser else { return InAppNoticeLog.say("post \(n) DROPPED: no browser") }
        if n == 99 { return browser.clearInAppNoticeForTest() }
        if n == 98 { return browser.tabsUI.toast.show(String(localized: "Link copied")) }
        guard let model = browser.messagesModel, pushes.indices.contains(n) else { return InAppNoticeLog.say("post \(n) DROPPED: no Messages") }
        let push = pushes[n]
        guard let chat = model.conversations.first(where: { $0.title == push.chat }) ?? model.conversations.first(where: { !$0.isGroup })
        else { return InAppNoticeLog.say("post \(n) DROPPED: no chat") }
        let id = chat.id.uuidString.lowercased()
        let isRequest = push.kind == .request, isSite = push.kind == .site
        let arrived = InAppPush(
            identifier: "test-\(n)", category: isSite ? "" : isRequest ? NotificationChoices.requestCategory : NotificationChoices.category, title: push.chat,
            body: push.body.isEmpty ? NotificationChoices.genericBody : push.body, sounds: true, thread: id,
            userInfo: isSite ? ["site": "nytimes.com"] : isRequest ? [:] : [NotificationChoices.conversationKey: id], deliveredAt: Date()
        )
        guard var notice = InAppNoticeRules.notice(
            for: arrived, app: .init(account: "test", previewsOff: push.kind == .neutral, conversation: isRequest || isSite ? nil : id)
        ) else { return InAppNoticeLog.say("post \(n) DROPPED: the rules") }
        let hooks = InAppNoticeHooks(
            open: { [weak browser] notice, _ in
                guard let browser else { return }
                browser.openMessagesFromNotification(conversationID: notice.conversation, cause: .late(browser.sidePaneTicket(), door: "notification"))
            },
            standing: { _ in .unread }, isOnScreen: { [weak browser] id in
                guard let browser, browser.isMessagesOpen else { return false }
                let shown = browser.messagesShowsInPane ? browser.sidePaneUI.controller?.messages : browser.messagesUI.surface
                return shown?.openConversation?.uuidString.lowercased() == id
            }
        )
        if push.kind == .late {
            // Its message is not here yet, then is.
            var late = notice
            late.isLate = true
            notice.body = NotificationChoices.genericBody
            notice.awaitsWords = true
            Task { [weak browser] in
                try? await Task.sleep(for: .seconds(2.5))
                browser?.showInAppNotice(late, hooks: hooks)
            }
        }
        browser.showInAppNotice(notice, hooks: hooks)
    }
}
#endif
#endif
