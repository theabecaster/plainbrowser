#if os(iOS)
import Foundation
@testable import Messages
import Testing
import UserNotifications

/// The one moderation push (docs/messages-api.md §12b): a plain alert with no category and no `p`,
/// whose `loc-key` is its English words.
@MainActor
@Suite struct AccountUpdatePushTests {
    /// As server/internal/notices/outbox.go sends it: the key, never a body.
    static let userInfo: [AnyHashable: Any] = ["aps": ["alert": ["loc-key": NotificationChoices.accountUpdateKey]]]

    /// Off the main actor, as the extension runs it: UNMutableNotificationContent is not Sendable,
    /// so it goes to `process` whole.
    @Test nonisolated func theExtensionShowsOnlyTheGenericWords() async {
        let content = UNMutableNotificationContent()
        content.title = "@ana"
        content.subtitle = "example.com"
        content.body = "anything the payload carried"
        content.userInfo = ["aps": ["alert": ["loc-key": NotificationChoices.accountUpdateKey]]]
        let shown = await NotificationPresenter.process(content)
        #expect(shown.body == NotificationChoices.accountUpdateKey)
        #expect(shown.title.isEmpty && shown.subtitle.isEmpty && shown.attachments.isEmpty)
        // The report alert has no category either.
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
        // Plain's own local rows ("Reply not sent") and the report push have no category and no
        // key; the same words as a body are not the key.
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
        await delegate.respond(to: .init(category: "", userInfo: Self.userInfo, action: UNNotificationDismissActionIdentifier))
        #expect(notices == 1)
        await delegate.respond(to: .init(
            category: NotificationChoices.category, userInfo: [NotificationChoices.conversationKey: "c1"], action: UNNotificationDefaultActionIdentifier
        ))
        #expect(notices == 1 && opened == ["c1"])
    }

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
