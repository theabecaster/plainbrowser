import Foundation
@testable import Messages
import MessagesCore
import Testing

/// What a push that arrives while Plain is in front shows in the app's card: never more than the
/// push itself would have.
@Suite struct InAppNoticeRulesTests {
    private let chat = "00000000-0000-7000-8000-000000000021"

    private func push(
        id: String = "a", category: String = NotificationChoices.category, body: String = "See you at 7", conversation: String? = nil,
        account: String? = nil, seq: Int? = nil, delivered: Date = Date(timeIntervalSince1970: 100)
    ) -> InAppPush {
        var info: [AnyHashable: Any] = [:]
        if let seq { info["p"] = ["k": "m", "r": "ref", "s": seq, "rs": 0, "n": 1, "w": 0, "f": 9] }
        info[NotificationChoices.conversationKey] = conversation
        info[NotificationChoices.originAccountKey] = account
        return InAppPush(
            identifier: id, category: category, title: "Ana", body: body, sounds: true, thread: "ref", userInfo: info,
            deliveredAt: delivered
        )
    }

    private func known(_ muted: Bool = false, group: Bool = false, unread: Int = 1, title: String = "Ana", blocked: Bool = false, hiding: NotificationRows.Hiding = .init(media: false, marks: []))
        -> InAppNoticeRules.Chat {
        .init(title: title, isGroup: group, isMuted: muted, unread: unread, hiding: hiding, isBlocked: blocked)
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
        #expect(InAppNoticeRules.notice(for: mine, app: .init(account: "me", activeSince: Date(timeIntervalSince1970: 101), conversation: chat, chat: known())) == nil)
    }

    @Test func theSystemKeepsItsOwn() {
        let app = InAppNoticeRules.App(account: "me")
        #expect(InAppNoticeRules.notice(for: push(id: CountdownNotifications.reminderPrefix + "x", conversation: chat), app: app) == nil)
        #expect(InAppNoticeRules.notice(for: push(body: ""), app: app) == nil)
    }

    /// Titled "Plain" on the lock screen. Over a private page it says nothing: it names a site.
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

    // MARK: A push the extension could not open

    private let itsID = ID16(uuidString: "00000000-0000-7000-8000-0000000000a1")!
    private let otherID = ID16(uuidString: "00000000-0000-7000-8000-0000000000a2")!

    private func unopened(_ message: PushedMessage, chat known: InAppNoticeRules.Chat?, title: String = "") -> InAppNotice? {
        var push = push(body: NotificationChoices.genericBody, seq: 7)
        push.title = title
        #expect(push.isUnopened && push.seq == 7)
        return InAppNoticeRules.notice(for: push, app: .init(account: "me", conversation: chat, chat: known, message: message))
    }

    /// Not there yet, or without words: the chat's name and "New message", whatever else is unread
    /// in the chat.
    @Test func anUnopenedPushShowsItsOwnMessageOrTheChatsName() throws {
        let its = try #require(unopened(.message(itsID, line: "Its line", carriesMedia: false), chat: known(unread: 3)))
        #expect(its.title == "Ana" && its.body == "Its line" && !its.awaitsWords)
        for unread in [0, 3] {
            for message in [PushedMessage.missing, .unnamed] {
                let notice = try #require(unopened(message, chat: known(unread: unread)))
                #expect(notice.title == "Ana" && notice.body == NotificationChoices.genericBody && notice.awaitsWords)
            }
        }
        for line in [nil, ""] as [String?] {
            #expect(unopened(.message(itsID, line: line, carriesMedia: false), chat: known())?.body == NotificationChoices.genericBody)
        }
    }

    @Test func anUnopenedPushShowsNothingForWhatIsReadOrBlockedOrUnknown() {
        #expect(unopened(.over, chat: known()) == nil)
        #expect(unopened(.missing, chat: known(blocked: true)) == nil)
        #expect(unopened(.missing, chat: nil) == nil)
        // It names no message: only while something is unread.
        let unnamed = push(body: NotificationChoices.genericBody)
        #expect(InAppNoticeRules.notice(for: unnamed, app: .init(account: "me", conversation: chat, chat: known(unread: 0))) == nil)
        #expect(InAppNoticeRules.notice(for: unnamed, app: .init(account: "me", conversation: chat, chat: known()))?.body == NotificationChoices.genericBody)
    }

    @Test func aHideHoldsBackOnlyItsOwnMessage() {
        let text = PushedMessage.message(itsID, line: "Its line", carriesMedia: false), photo = PushedMessage.message(itsID, line: "Photo", carriesMedia: true)
        let generic = NotificationChoices.genericBody
        #expect(unopened(text, chat: known(hiding: .init(media: true, marks: [])))?.body == "Its line")
        #expect(unopened(text, chat: known(hiding: .init(media: false, marks: [otherID])))?.body == "Its line")
        #expect(unopened(text, chat: known(hiding: .init(media: false, marks: [itsID])))?.body == generic)
        #expect(unopened(photo, chat: known(hiding: .init(media: true, marks: [])))?.body == generic)
        #expect(unopened(photo, chat: known(hiding: .init(media: false, marks: [otherID])))?.body == "Photo")
        let opened = InAppNoticeRules.notice(for: push(conversation: chat), app: .init(account: "me", conversation: chat, chat: known(hiding: .init(media: false, marks: [otherID]))))
        #expect(opened?.body == generic)
    }

    @Test func aChatWithoutANameTakesThePushsTitle() {
        #expect(unopened(.missing, chat: known(title: ""), title: "Ana")?.title == "Ana")
        #expect(InAppNoticeRules.notice(for: push(conversation: chat), app: .init(account: "me", conversation: chat, chat: known(title: "")))?.title == "Ana")
    }

    /// Never bring back one that left, or push aside a newer one.
    @Test func lateWordsOnlyTakeTheirOwnPlace() throws {
        func notice(_ id: String, _ chat: String, late: Bool = false) throws -> InAppNotice {
            var n = try #require(InAppNoticeRules.notice(for: push(id: id, body: late ? "Its line" : "New message", conversation: chat), app: .init(account: "me", conversation: chat)))
            n.isLate = late
            return n
        }
        var queue = InAppNoticeQueue(limit: 2)
        #expect(try queue.add(notice("a", "one", late: true)) == .tooLate)
        #expect(queue.shown == nil)
        _ = try queue.add(notice("a", "one"))
        _ = try queue.add(notice("b", "two"))
        #expect(try queue.add(notice("b", "two", late: true)) == .wait)
        #expect(queue.waiting.map(\.body) == ["Its line"])
        #expect(try queue.add(notice("a", "one", late: true)) == .update)
        #expect(queue.shown?.body == "Its line")
        _ = try queue.add(notice("c", "one"))
        #expect(try queue.add(notice("a", "one", late: true)) == .tooLate)
        #expect(queue.shown?.push.identifier == "c")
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

    /// Another account or a hide takes its words away; a muted group's mention stays.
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
        let photo = try #require(unopened(.message(itsID, line: "Photo", carriesMedia: true), chat: known()))
        #expect(InAppNoticeRules.standing(of: photo, account: "me", chat: known(hiding: .init(media: true, marks: []))) == .gone)
        #expect(InAppNoticeRules.standing(of: photo, account: "me", chat: known(hiding: .init(media: false, marks: [itsID]))) == .gone)
        #expect(InAppNoticeRules.standing(of: photo, account: "me", chat: known(hiding: .init(media: false, marks: [otherID]))) == .unread)
    }
}
