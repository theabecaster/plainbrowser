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
    var held: InAppNoticeHeld?
    /// Looks at the screen under the card and ends its time; only while a notice shows or waits.
    var watch: Task<Void, Never>?
    var isTouched = false
    /// The time left to read it, counted only while nothing holds it.
    var left: TimeInterval = 0
    /// How long it has shown, and how long it has waited for the caret.
    var shownFor: TimeInterval = 0
    var waited: TimeInterval = 0
    var form = InAppNoticeRules.Form.wait
    var hooks: InAppNoticeHooks?
    /// The last notice being made ready: they show in the order they came.
    var preparing: Task<Void, Never>?
    #if DEBUG
    var look = InAppNoticeCard.Look.paper
    #endif
}

/// What the app answers for a notice.
@MainActor
public struct InAppNoticeHooks {
    /// A tap: what a tap on the notification does, in this window.
    public var open: (InAppNotice, _ sceneID: String?) -> Void
    /// The chat's unread count now (0: read, unsent or muted; nil: gone).
    public var unread: (String) -> Int?
    /// The chat is on screen, in any window.
    public var isOnScreen: (String) -> Bool

    public init(
        open: @escaping (InAppNotice, String?) -> Void, unread: @escaping (String) -> Int?, isOnScreen: @escaping (String) -> Bool
    ) {
        self.open = open
        self.unread = unread
        self.isOnScreen = isOnScreen
    }
}

extension BrowserViewController {
    /// A push the rules let through, for this window (the one in front).
    public func showInAppNotice(_ notice: InAppNotice, hooks: InAppNoticeHooks) {
        let ui = inAppNoticeUI
        ui.hooks = hooks
        guard ui.held == nil, inAppNoticeForm(notice) != .nothing else { return }
        // Its picture first, decoded off the main thread, so nothing is made in a moving frame.
        let chat = inAppNoticeContent(notice, form: .full).chat, before = ui.preparing
        ui.preparing = Task { [weak self] in
            await before?.value
            await InAppNoticeCard.prepare(chat)
            self?.queueInAppNotice(notice)
        }
    }

    private func queueInAppNotice(_ notice: InAppNotice) {
        let ui = inAppNoticeUI
        // A held chat has the screen: what comes in meanwhile is the unread mark's.
        guard ui.held == nil, inAppNoticeForm(notice) != .nothing else { return }
        switch ui.queue.add(notice) {
        case .show: beginInAppNotice(notice)
        case .update: updateInAppNotice(notice)
        case .wait: break
        }
    }

    // MARK: The screen

    private func inAppNoticeForm(_ notice: InAppNotice, cardFrame: CGRect? = nil) -> InAppNoticeRules.Form {
        guard let window = view.window, let scene = window.windowScene else { return .nothing }
        var screen = InAppNoticeRules.Screen()
        screen.isFront = scene.activationState == .foregroundActive && window.isKeyWindow
        screen.isCovered = SceneCover.shared.isCovered(scene)
        screen.isFullScreen = currentTab?.isFullscreen == true
        screen.isPrivate = showsPrivateContent
        screen.isCaptured = window.traitCollection.sceneCaptureState == .active
        screen.showsChat = notice.conversation.map { inAppNoticeUI.hooks?.isOnScreen($0) == true } ?? false
        let list = messagesShowsInPane ? (isMessagesOpen ? sidePaneUI.controller?.messages : nil) : (isMessagesSurfaceOpen ? messagesUI.surface : nil)
        screen.showsList = list?.isListShownAlone == true
        if let cardFrame, let caret = Self.caret(in: window) { screen.isTypingUnderCard = caret.intersects(cardFrame.insetBy(dx: 0, dy: -Spacing.s)) }
        return InAppNoticeRules.form(of: notice, on: screen)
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
    private func placeInAppNotice(_ card: InAppNoticeCard, in window: UIWindow) -> CGRect {
        let safe = window.bounds.inset(by: window.safeAreaInsets)
        var top = safe.minY + Spacing.xs
        if chromeOnTop, !isMessagesSurfaceOpen { top = max(top, view.convert(CGPoint(x: 0, y: duo.top.bandHeight.constant), to: window).y + Spacing.s) }
        let width = min(safe.width - 2 * Spacing.s, CGFloat(FixedChoices.inAppNoticeMaxWidth))
        let height = card.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGRect(x: (safe.midX - width / 2).rounded(), y: top, width: width, height: height)
    }

    // MARK: The card

    private func beginInAppNotice(_ notice: InAppNotice) {
        let ui = inAppNoticeUI
        ui.form = .wait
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
        card.show(inAppNoticeContent(notice, form: ui.form))
        let frame = placeInAppNotice(card, in: window)
        Motion.animate(spring: Motion.contentSpring) {
            card.bounds.size = frame.size
            card.center = CGPoint(x: frame.midX, y: frame.midY)
            card.layoutIfNeeded()
        }
        ui.left = Self.readingTime(notice)
        Signposts.signposter.emitEvent(Signposts.inAppNotice, "update")
    }

    private func inAppNoticeContent(_ notice: InAppNotice, form: InAppNoticeRules.Form) -> InAppNoticeCard.Content {
        if form == .neutral { return .init(title: "", subtitle: "", body: notice.neutralBody ?? "", chat: nil) }
        let chat = notice.push.kind == .request ? nil : notice.conversation.flatMap(UUID.init(uuidString:)).flatMap { messagesModel?.summary($0) }
        return .init(title: notice.title, subtitle: notice.subtitle, body: notice.body, chat: chat)
    }

    private static func readingTime(_ notice: InAppNotice) -> TimeInterval {
        if UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning { return FixedChoices.inAppNoticeVoiceOverDuration }
        return notice.body.count > FixedChoices.inAppNoticeLongText ? FixedChoices.inAppNoticeLongDuration : FixedChoices.inAppNoticeDuration
    }

    private func tickInAppNotice(_ step: TimeInterval) {
        let ui = inAppNoticeUI
        guard let notice = ui.queue.shown, let window = view.window else { return endInAppNotices(.time, why: "screen") }
        // Read, unsent or muted somewhere else: the card has nothing left to say.
        if step > 0, let id = notice.conversation, notice.push.kind != .request, let hooks = ui.hooks, (hooks.unread(id) ?? 0) == 0 {
            return leaveInAppNotice(.time, why: "screen")
        }
        let isPrivate = showsPrivateContent
        let card = ui.card ?? makeInAppNoticeCard(isPrivate: isPrivate)
        if ui.card == nil { card.show(inAppNoticeContent(notice, form: inAppNoticeForm(notice))) }
        let form = inAppNoticeForm(notice, cardFrame: placeInAppNotice(card, in: window))
        switch form {
        case .nothing:
            leaveInAppNotice(.time, why: "screen")
        case .wait where ui.card == nil:
            ui.waited += step
            if ui.waited >= FixedChoices.inAppNoticeTypingWait { leaveInAppNotice(.time, why: "screen") }
        case .wait:
            // The caret came to it: it goes, and nothing covers what is being typed.
            leaveInAppNotice(.time, why: "screen")
        case .neutral, .full:
            if ui.card == nil {
                presentInAppNotice(card, notice: notice, form: form, in: window)
            } else if form != ui.form {
                ui.form = form
                card.show(inAppNoticeContent(notice, form: form))
            }
            guard !ui.isTouched, !card.accessibilityElementIsFocused() else { return }
            ui.left -= step
            ui.shownFor += step
            let givesWay = !ui.queue.waiting.isEmpty && ui.shownFor >= FixedChoices.inAppNoticeMinimum
            if ui.left <= 0 || givesWay { leaveInAppNotice(.time, why: "time") }
        }
    }

    private func makeInAppNoticeCard(isPrivate: Bool) -> InAppNoticeCard {
        #if DEBUG
        InAppNoticeCard(look: inAppNoticeUI.look, isPrivate: isPrivate)
        #else
        InAppNoticeCard(isPrivate: isPrivate)
        #endif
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
        card.onTouch = { [weak ui] in ui?.isTouched = $0 }
        window.addSubview(card)
        card.frame = placeInAppNotice(card, in: window)
        card.park()
        // One turn of the run loop out of sight, so the card is drawn before it moves.
        DispatchQueue.main.async { [weak self] in
            DispatchQueue.main.async { self?.arriveInAppNotice(card, notice: notice) }
        }
    }

    private func arriveInAppNotice(_ card: InAppNoticeCard, notice: InAppNotice) {
        guard inAppNoticeUI.card === card else { return }
        card.arrive()
        // Felt only when its push would have been heard: the first of a run, never each one.
        if notice.push.sounds { Haptic.tap.play(in: card) }
        if let label = card.accessibilityLabel {
            // After what VoiceOver is saying, as the system's own notices are.
            UIAccessibility.post(notification: .announcement, argument: NSAttributedString(
                string: label, attributes: [.accessibilitySpeechQueueAnnouncement: true]
            ))
        }
        Signposts.signposter.emitEvent(Signposts.inAppNotice, "show")
    }

    /// The card goes, and the next chat's comes.
    private func leaveInAppNotice(_ how: InAppNoticeCard.Leaving, why: StaticString) {
        let ui = inAppNoticeUI
        if let card = ui.card {
            card.leave(how) { card.removeFromSuperview() }
            Signposts.signposter.emitEvent(Signposts.inAppNotice, "\(why, privacy: .public)")
        }
        ui.card = nil
        ui.isTouched = false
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
              var top = view.window?.rootViewController, let messages = makeMessagesController(style: .held)
        else { return openInAppNotice() }
        while let next = top.presentedViewController { top = next }
        guard !top.isBeingDismissed, !top.isBeingPresented else { return openInAppNotice() }
        let held = InAppNoticeHeld(messages: messages, model: model, conversation: id, from: card.frame, isPrivate: showsPrivateContent)
        // A link or a post leaves the held chat for the page, as it does from Messages.
        messages.onOpenLink = { [weak self, weak held] url in held?.close { self?.openInAppNoticeLink(url) } }
        messages.onOpenPost = { [weak self, weak held] post in held?.close { self?.openInAppNoticeLink(post.card.url) } }
        held.onOpen = { [weak self] in
            self?.inAppNoticeUI.hooks?.open(notice, self?.view.window?.windowScene?.session.persistentIdentifier)
        }
        held.onClosed = { [weak ui] in ui?.held = nil }
        ui.held = held
        // Its own reply field takes the keyboard when it is tapped; the page's goes down now.
        view.window?.endEditing(true)
        top.present(held, animated: false)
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
    /// `-PlainInAppNotices <paper|glass|fold>` with `-PlainMessagesDesign`: a UI test posts
    /// "dev.plain.inAppNotice.<n>" (Darwin) and the n-th chat's last message arrives as a notice.
    func startInAppNoticeTestsIfAsked() {
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.isActive, let index = arguments.firstIndex(of: "-PlainInAppNotices") else { return }
        if index + 1 < arguments.count, let look = InAppNoticeCard.Look(rawValue: arguments[index + 1]) { inAppNoticeUI.look = look }
        InAppNoticeTestHook.browser = self
        for n in 0..<6 {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, name, _, _ in
                    guard let n = name.flatMap({ ($0.rawValue as String).last?.wholeNumberValue }) else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { InAppNoticeTestHook.arrive(n) } }
                }, "dev.plain.inAppNotice.\(n)" as CFString, nil, .deliverImmediately
            )
        }
    }
}

@MainActor
private enum InAppNoticeTestHook {
    static weak var browser: BrowserViewController?

    static func arrive(_ n: Int) {
        guard let browser, let model = browser.messagesModel, model.conversations.indices.contains(n) else { return }
        let chat = model.conversations[n]
        let id = chat.id.uuidString.lowercased()
        let push = InAppPush(
            identifier: "test-\(n)", category: NotificationChoices.category, title: chat.title, subtitle: "", body: chat.preview,
            sounds: true, thread: id, userInfo: [NotificationChoices.conversationKey: id], deliveredAt: Date()
        )
        guard let notice = InAppNoticeRules.notice(for: push, app: .init(account: "test", conversation: id)) else { return }
        browser.showInAppNotice(notice, hooks: .init(
            open: { [weak browser] notice, _ in
                guard let browser else { return }
                browser.openMessagesFromNotification(conversationID: notice.conversation, cause: .late(browser.sidePaneTicket(), door: "notification"))
            },
            unread: { _ in 1 }, isOnScreen: { [weak browser] id in
                guard let browser, browser.isMessagesOpen else { return false }
                let shown = browser.messagesShowsInPane ? browser.sidePaneUI.controller?.messages : browser.messagesUI.surface
                return shown?.openConversation?.uuidString.lowercased() == id
            }
        ))
    }
}
#endif
#endif
