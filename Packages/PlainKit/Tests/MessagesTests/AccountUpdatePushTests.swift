#if os(iOS)
import Foundation
@testable import Messages
import Testing
import UserNotifications

/// The one moderation push (docs/messages-api.md §12b): a plain alert with no category and no
/// `p`. The extension shows only Plain's generic words; a tap opens Notices.
@MainActor
@Suite struct AccountUpdatePushTests {
    @Test func theExtensionShowsOnlyTheGenericWords() async {
        let content = UNMutableNotificationContent()
        content.title = "@ana"
        content.subtitle = "example.com"
        content.body = "Plain removed your comment for Spam and scams"
        let shown = await NotificationPresenter.process(content)
        #expect(shown.body == NotificationChoices.accountUpdateBody)
        #expect(shown.title.isEmpty && shown.subtitle.isEmpty && shown.attachments.isEmpty)
    }

    @Test func aMessagesPushIsNeverTakenForTheAccountUpdate() {
        #expect(!NotificationChoices.isAccountUpdate(category: NotificationChoices.category, userInfo: [:]))
        #expect(!NotificationChoices.isAccountUpdate(category: "", userInfo: ["p": ["k": "m"]]))
        #expect(NotificationChoices.isAccountUpdate(category: "", userInfo: ["aps": ["alert": ["body": "An update about your account"]]]))
    }

    @Test func aTapOnTheAccountUpdateOpensNotices() async {
        var notices = 0
        var opened: [String] = []
        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { opened.append($0) }, openNotices: { notices += 1 }
        )
        await delegate.respond(to: .init(category: "", action: UNNotificationDefaultActionIdentifier))
        #expect(notices == 1 && opened.isEmpty)
        // A dismissal opens nothing.
        await delegate.respond(to: .init(category: "", action: UNNotificationDismissActionIdentifier))
        #expect(notices == 1)
        // A message's tap still opens its chat, never Notices.
        await delegate.respond(to: .init(
            category: NotificationChoices.category, userInfo: [NotificationChoices.conversationKey: "c1"], action: UNNotificationDefaultActionIdentifier
        ))
        #expect(notices == 1 && opened == ["c1"])
    }
}
#endif
