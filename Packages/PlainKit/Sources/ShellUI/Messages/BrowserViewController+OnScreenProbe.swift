#if canImport(UIKit) && DEBUG
import BrowserCore
import FeatureUI
import Messages
import UIKit

/// `-PlainOnScreenProbe` with `-PlainMessagesFixtures`: a UI test posts "dev.plain.onScreen.arrive"
/// (Darwin) and a message comes for the chat in front, with its push, judged by the app's own rule
/// and the service's own word on what is on screen. The marker `onScreenProbe` says what each part
/// holds (`ChatOnScreenTests`).
extension BrowserViewController {
    func startOnScreenProbeIfAsked() {
        guard TestIsolation.isActive, ProcessInfo.processInfo.arguments.contains("-PlainOnScreenProbe"), OnScreenProbe.browser == nil else { return }
        OnScreenProbe.start(in: self)
    }
}

@MainActor
private enum OnScreenProbe {
    static weak var browser: BrowserViewController?
    private static let marker = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private static var arrived = 0
    private static var notices = 0

    static func start(in browser: BrowserViewController) {
        self.browser = browser
        marker.isUserInteractionEnabled = false
        marker.isAccessibilityElement = true
        marker.accessibilityIdentifier = "onScreenProbe"
        browser.view.window?.addSubview(marker)
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in DispatchQueue.main.async { MainActor.assumeIsolated { OnScreenProbe.arrive() } } },
            "dev.plain.onScreen.arrive" as CFString, nil, .deliverImmediately
        )
        Task {
            while !Task.isCancelled, Self.browser != nil {
                say()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// The one behind the screens (a run on made-up Messages may have made another before it).
    private static var service: MessagesService? { (browser?.messagesModel as? MessagesServiceModel)?.service }

    /// The chat in front, where Messages shows now; the newest one while none is open.
    private static var chat: UUID? {
        guard let browser else { return nil }
        let place = browser.messagesShowsInPane ? browser.sidePaneUI.controller?.messages : browser.messagesUI.surface
        return place?.openConversation ?? browser.messagesModel?.conversations.first?.id
    }

    fileprivate static func arrive() {
        guard let browser, let service, let chat else { return }
        let id = chat.uuidString.lowercased()
        let push = InAppPush(
            identifier: "probe-\(arrived)", category: NotificationChoices.category, title: "Ana", body: "Are you there?", sounds: true, thread: id,
            userInfo: [NotificationChoices.conversationKey: id], deliveredAt: Date()
        )
        let notice = InAppNoticeRules.notice(for: push, app: .init(account: "test", conversation: id, isOnScreen: service.isVisible(id)))
        Task {
            await service.debugPreviewArrive(in: id)
            arrived += 1
            guard let notice else { return }
            notices += 1
            browser.showInAppNotice(notice, hooks: .init(
                open: { [weak browser] notice, _ in
                    guard let browser else { return }
                    browser.openMessagesFromNotification(conversationID: notice.conversation, cause: .late(browser.sidePaneTicket(), door: "notification"))
                },
                standing: { _ in .unread }, isOnScreen: { service.isVisible($0) }
            ))
        }
    }

    private static func say() {
        guard let browser, let service, let chat else { return }
        func word(_ messages: MessagesViewController?) -> String { messages.map { $0.isShown ? "1" : "0" } ?? "-" }
        let unread = browser.messagesModel?.summary(chat)?.unreadCount ?? -1
        let place = browser.messagesShowsInPane ? browser.sidePaneUI.controller?.messages : browser.messagesUI.surface
        marker.accessibilityValue = "chat=\(place?.openConversation == nil ? 0 : 1) place=\(browser.messagesShowsInPane ? "pane" : "surface") open=\(browser.isMessagesOpen ? 1 : 0)"
            + " paneShown=\(word(browser.sidePaneUI.controller?.messages)) surfaceShown=\(word(browser.messagesUI.surface))"
            + " visible=\(service.isVisible(chat.uuidString) ? 1 : 0) arrived=\(arrived) unread=\(unread) notices=\(notices)"
    }
}
#endif
