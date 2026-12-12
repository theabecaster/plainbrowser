#if os(iOS)
import Foundation
@testable import Messages
import Testing
import UserNotifications

/// The one moderation push (docs/messages-api.md §12b): a plain alert with no category and no
/// `p`, whose `loc-key` is its English words. The extension shows only Plain's generic words; a
/// tap opens Notices.
@MainActor
@Suite struct AccountUpdatePushTests {
    /// What the server sends (server/internal/notices/outbox.go): the key, never a body.
    static let userInfo: [AnyHashable: Any] = ["aps": ["alert": ["loc-key": NotificationChoices.accountUpdateKey]]]

    /// Off the main actor, as the extension runs it: the content goes to `process` whole
    /// (UNMutableNotificationContent is not Sendable).
    @Test nonisolated func theExtensionShowsOnlyTheGenericWords() async {
        let content = UNMutableNotificationContent()
        content.title = "@ana"
        content.subtitle = "example.com"
        content.body = "anything the payload carried"
        content.userInfo = ["aps": ["alert": ["loc-key": NotificationChoices.accountUpdateKey]]]
        let shown = await NotificationPresenter.process(content)
        #expect(shown.body == NotificationChoices.accountUpdateKey)
        #expect(shown.title.isEmpty && shown.subtitle.isEmpty && shown.attachments.isEmpty)
        // Another push without a category (the owner's report alert) is left as sent.
        let report = UNMutableNotificationContent()
        report.body = "New report"
        #expect(await NotificationPresenter.process(report).body == "New report")
    }

    @Test func aMessagesPushIsNeverTakenForTheAccountUpdate() {
        let key = Self.userInfo
        #expect(!NotificationChoices.isAccountUpdate(category: NotificationChoices.category, userInfo: key))
        var withP = key
        withP["p"] = ["k": "m"]
        #expect(!NotificationChoices.isAccountUpdate(category: "", userInfo: withP))
        // Plain's own local rows ("Reply not sent") and the owner's report push have no category
        // either, and no key; the same words as a body are not the key.
        #expect(!NotificationChoices.isAccountUpdate(category: "", userInfo: [:]))
        #expect(!NotificationChoices.isAccountUpdate(category: "", userInfo: ["aps": ["alert": ["body": "New report"]]]))
        #expect(!NotificationChoices.isAccountUpdate(category: "", userInfo: ["aps": ["alert": ["body": NotificationChoices.accountUpdateKey]]]))
        #expect(!NotificationChoices.isAccountUpdate(category: "", userInfo: ["aps": ["alert": ["loc-key": "NEW_MESSAGE"]]]))
        #expect(NotificationChoices.isAccountUpdate(category: "", userInfo: key))
    }

    @Test func aTapOnTheAccountUpdateOpensNotices() async {
        var notices = 0
        var opened: [String] = []
        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { opened.append($0) }, openNotices: { notices += 1 }
        )
        await delegate.respond(to: .init(category: "", userInfo: Self.userInfo, action: UNNotificationDefaultActionIdentifier))
        #expect(notices == 1 && opened.isEmpty)
        // A dismissal opens nothing.
        await delegate.respond(to: .init(category: "", userInfo: Self.userInfo, action: UNNotificationDismissActionIdentifier))
        #expect(notices == 1)
        // A message's tap still opens its chat, never Notices.
        await delegate.respond(to: .init(
            category: NotificationChoices.category, userInfo: [NotificationChoices.conversationKey: "c1"], action: UNNotificationDefaultActionIdentifier
        ))
        #expect(notices == 1 && opened == ["c1"])
    }

    /// The account update while Plain is in front shows no banner and has Notices read again;
    /// any other push does not.
    @Test func theAccountUpdateInFrontReadsNoticesAgain() {
        var reads = 0
        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { _ in }, accountUpdated: { reads += 1 }
        )
        delegate.presented(isAccountUpdate: true)
        delegate.presented(isAccountUpdate: false)
        #expect(reads == 1)
    }
}
#endif
