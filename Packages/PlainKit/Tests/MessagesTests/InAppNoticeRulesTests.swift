import Foundation
@testable import Messages
import Testing

/// What a push that arrives while Plain is in front shows in the app's card
/// (docs/research/in-app-notices.md): never more than the push itself would have.
@Suite struct InAppNoticeRulesTests {
    private let chat = "00000000-0000-7000-8000-000000000021"

    private func push(
        id: String = "a", category: String = NotificationChoices.category, body: String = "See you at 7", conversation: String? = nil,
        account: String? = nil, delivered: Date = Date(timeIntervalSince1970: 100)
    ) -> InAppPush {
        var info: [AnyHashable: Any] = [:]
        info[NotificationChoices.conversationKey] = conversation
        info[NotificationChoices.originAccountKey] = account
        return InAppPush(
            identifier: id, category: category, title: "Ana", body: body, sounds: true, thread: "ref", userInfo: info,
            deliveredAt: delivered
        )
    }

    private func known(_ muted: Bool = false, group: Bool = false, unread: Int = 1, preview: String? = "Stored line", hiding: NotificationRows.Hiding = .init(media: false, marks: []))
        -> InAppNoticeRules.Chat {
        .init(title: "Ana", isGroup: group, isMuted: muted, unread: unread, preview: preview, hiding: hiding)
    }

    @Test func aMessageShowsWithThePushsOwnWords() {
        let notice = InAppNoticeRules.notice(for: push(conversation: chat), app: .init(account: "me", conversation: chat, chat: known()))
        #expect(notice?.title == "Ana")
        #expect(notice?.body == "See you at 7")
    }

    @Test func nothingShowsForWhatIsAlreadySaid() {
        let mine = push(conversation: chat, account: "me")
        #expect(InAppNoticeRules.notice(for: mine, app: .init(account: "me", conversation: chat, chat: known(), isOnScreen: true)) == nil)
        #expect(InAppNoticeRules.notice(for: mine, app: .init(account: "me", conversation: chat, chat: known(true))) == nil)
        #expect(InAppNoticeRules.notice(for: mine, app: .init(account: "other", conversation: chat, chat: known())) == nil)
        #expect(InAppNoticeRules.notice(for: mine, app: .init(account: nil, conversation: chat, chat: known())) == nil)
        #expect(InAppNoticeRules.notice(for: mine, app: .init(account: "me", alertsOff: true, conversation: chat, chat: known())) == nil)
        // Delivered before this return to Plain.
        #expect(InAppNoticeRules.notice(for: mine, app: .init(account: "me", activeSince: Date(timeIntervalSince1970: 101), conversation: chat, chat: known())) == nil)
    }

    @Test func theSystemKeepsItsOwn() {
        let app = InAppNoticeRules.App(account: "me")
        #expect(InAppNoticeRules.notice(for: push(id: CountdownNotifications.reminderPrefix + "x", conversation: chat), app: app) == nil)
        #expect(InAppNoticeRules.notice(for: push(body: ""), app: app) == nil)
    }

    /// Titled "Plain" on the lock screen; the card leaves the app's name out, and keeps the site for
    /// its tap. Over a private page it says nothing: it names a site.
    @Test func aSiteClaimSaysItsWordsWithoutTheAppsName() throws {
        let claim = InAppPush(
            identifier: "a", category: "", title: "Plain", body: "nytimes.com is yours to manage.", sounds: true, thread: "",
            userInfo: ["site": "nytimes.com"], deliveredAt: Date(timeIntervalSince1970: 100)
        )
        let notice = try #require(InAppNoticeRules.notice(for: claim, app: .init(account: "me")))
        #expect(notice.title.isEmpty && notice.body == claim.body)
        #expect(notice.push.site == "nytimes.com" && notice.key == "nytimes.com")
        var screen = InAppNoticeRules.Screen()
        screen.isPrivate = true
        #expect(InAppNoticeRules.form(of: notice, on: screen) == .nothing)
    }

    @Test func anUnopenedPushTakesTheAppsLineOrShowsNothing() {
        let generic = push(body: NotificationChoices.genericBody)
        #expect(generic.isUnopened)
        #expect(InAppNoticeRules.notice(for: generic, app: .init(account: "me")) == nil)
        #expect(InAppNoticeRules.notice(for: generic, app: .init(account: "me", conversation: chat, chat: known(unread: 0))) == nil)
        #expect(InAppNoticeRules.notice(for: generic, app: .init(account: "me", conversation: chat, chat: known()))?.body == "Stored line")
        let hidden = known(hiding: .init(media: true, marks: []))
        #expect(InAppNoticeRules.notice(for: generic, app: .init(account: "me", conversation: chat, chat: hidden))?.body == NotificationChoices.genericBody)
    }

    @Test func theScreenDecidesTheForm() throws {
        var notice = try #require(InAppNoticeRules.notice(for: push(conversation: chat), app: .init(account: "me", conversation: chat, chat: known())))
        var screen = InAppNoticeRules.Screen()
        #expect(InAppNoticeRules.form(of: notice, on: screen) == .full)
        screen.mustWait = true
        #expect(InAppNoticeRules.form(of: notice, on: screen) == .wait)
        screen = .init()
        screen.isPrivate = true
        #expect(InAppNoticeRules.form(of: notice, on: screen) == .neutral)
        screen = .init()
        screen.isCaptured = true
        #expect(InAppNoticeRules.form(of: notice, on: screen) == .neutral)
        for path in [\InAppNoticeRules.Screen.isCovered, \.isFullScreen, \.showsChat, \.showsList] {
            screen = .init()
            screen[keyPath: path] = true
            #expect(InAppNoticeRules.form(of: notice, on: screen) == .nothing)
        }
        screen = .init()
        screen.isFront = false
        #expect(InAppNoticeRules.form(of: notice, on: screen) == .nothing)
        notice.alwaysNeutral = true
        #expect(InAppNoticeRules.form(of: notice, on: .init()) == .neutral)
    }

    @Test func oneCardAChatAndTheRestFollow() throws {
        func notice(_ n: Int, _ body: String) throws -> InAppNotice {
            let id = "chat-\(n)"
            return try #require(InAppNoticeRules.notice(for: push(body: body, conversation: id), app: .init(account: "me", conversation: id, chat: known())))
        }
        var queue = InAppNoticeQueue(limit: 2)
        #expect(try queue.add(notice(1, "one")) == .show)
        #expect(try queue.add(notice(1, "two")) == .update)
        #expect(queue.shown?.body == "two")
        for n in 2...4 { #expect(try queue.add(notice(n, "x")) == .wait) }
        #expect(queue.waiting.map(\.key) == ["chat-3", "chat-4"])
        #expect(queue.next()?.key == "chat-3")
        #expect(queue.next()?.key == "chat-4")
        #expect(queue.next() == nil)
        #expect(queue.shown == nil)
    }

    /// A card that waits or shows is asked again: another account or a hide takes its words away,
    /// a muted group's mention stays.
    @Test func aNoticeKeepsItsStandingOnlyWhileItsWordsMayShow() throws {
        let notice = try #require(InAppNoticeRules.notice(for: push(conversation: chat), app: .init(account: "me", conversation: chat, chat: known())))
        #expect(InAppNoticeRules.standing(of: notice, account: "me", chat: known()) == .unread)
        #expect(InAppNoticeRules.standing(of: notice, account: nil, chat: known()) == .gone)
        #expect(InAppNoticeRules.standing(of: notice, account: "other", chat: known()) == .gone)
        #expect(InAppNoticeRules.standing(of: notice, account: "me", chat: known(unread: 0)) == .read)
        #expect(InAppNoticeRules.standing(of: notice, account: "me", chat: nil) == .read)
        #expect(InAppNoticeRules.standing(of: notice, account: "me", chat: known(true)) == .over)
        var mention = notice
        mention.push.kind = .mention
        #expect(InAppNoticeRules.standing(of: mention, account: "me", chat: known(true, group: true)) == .unread)
        let unopened = try #require(InAppNoticeRules.notice(for: push(), app: .init(account: "me", conversation: chat, chat: known())))
        #expect(InAppNoticeRules.standing(of: unopened, account: "me", chat: known(hiding: .init(media: true, marks: []))) == .gone)
    }
}
