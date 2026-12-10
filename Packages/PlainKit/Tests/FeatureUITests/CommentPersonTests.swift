#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Foundation
import Messages
import Testing

/// A tap on a commenter in Site Comments (docs/decisions.md, "Site Comments: a tap on a person"):
/// where the tap goes for each reader, and what the person card offers for each relation, with
/// what reaches the server for each.
@MainActor @Suite struct CommentPersonTests {
    private static func id(_ n: Int) -> String { String(format: "00000000-0000-7000-8000-%012d", n) }

    /// Robin reads; Ana is a friend, Leo asked Robin, Mira was asked, Nadia is blocked, Jules is a
    /// stranger the server knows, Sam's account is gone.
    private func service() -> PassportFixtureService {
        let service = PassportFixtureService.signedIn(handle: "robin", name: "Robin")
        service.friends = [Friend(id: Self.id(2), handle: "ana", name: "Ana", conversationID: "conversation-ana")]
        service.requests = [
            FriendRequest(id: "conversation-leo", direction: .incoming, from: Friend(id: Self.id(4), handle: "leo"), preview: "Hi", receivedAt: Date()),
            FriendRequest(id: "conversation-mira", direction: .outgoing, from: Friend(id: Self.id(32), handle: "mira"), preview: nil, receivedAt: Date()),
        ]
        service.blockedAccountIDs = [Self.id(33)]
        service.script.people = [
            "jules": PassportCheck(friend: Friend(id: Self.id(31), handle: "jules"), verified: false, state: .new),
            "ana": PassportCheck(friend: service.friends[0], verified: false, state: .contact),
            "newbie": PassportCheck(friend: Friend(id: Self.id(40), handle: "newbie"), verified: false, state: .notReady),
        ]
        return service
    }

    private func card(_ handle: String, _ n: Int, on service: PassportFixtureService) -> PassportFoundModel {
        PassportFoundModel(commenter: Friend(id: Self.id(n), handle: handle), service: service, isOnline: { true })
    }

    // MARK: The card's action, by relation

    /// Opening a card sends nothing: no lookup, no request. It shows from the phone's own lists.
    @Test func openingACardSendsNothing() async {
        let service = service()
        for (handle, n) in [("jules", 31), ("ana", 2), ("leo", 4), ("mira", 32), ("nadia", 33), ("sam_k", 34)] {
            let card = card(handle, n, on: service)
            await card.check()
            #expect(card.action != nil, "\(handle) has a button")
        }
        #expect(service.calls.isEmpty)
    }

    @Test func aStrangerIsAddLikeAUsernameThenRequested() async {
        let service = service()
        let card = card("jules", 31, on: service)
        #expect(card.action == .add)
        #expect(card.actionTitle == "Add")
        #expect(card.shownName == "@jules")
        #expect(await card.act(n: nil) == nil)
        // The same two steps as Add by username: a lookup by username, then the ordinary request.
        #expect(service.calls == ["check:jules:link", "add:jules:-"])
        #expect(card.action == .message)
        #expect(card.subtitle == "Requested")
        // A second tap never sends a second request: Message opens the request's conversation.
        #expect(await card.act(n: nil) == "conversation-jules")
        #expect(service.calls.count == 2)
    }

    /// Accepted while the card is open: Friends' Message, no longer "Requested".
    @Test func anAcceptWhileOpenDropsRequested() async {
        let service = service()
        let card = card("jules", 31, on: service)
        _ = await card.act(n: nil)
        #expect(card.subtitle == "Requested")
        service.simulateAccepted("conversation-jules")
        #expect(card.subtitle == nil)
        #expect(card.action == .message)
    }

    @Test func requestedShowsRequestedAndNeverSendsAgain() async {
        let service = service()
        let card = card("mira", 32, on: service)
        #expect(card.action == .message)
        #expect(card.subtitle == "Requested")
        #expect(await card.act(n: nil) == "conversation-mira")
        #expect(service.calls.isEmpty)
    }

    @Test func theyAskedIsAccept() async {
        let service = service()
        let card = card("leo", 4, on: service)
        #expect(card.action == .accept)
        #expect(await card.act(n: nil) == nil)
        #expect(service.calls == ["accept:conversation-leo"])
        #expect(card.action == .message)
        #expect(card.subtitle == "Friends")
    }

    @Test func aFriendIsMessageWithTheirName() async {
        let service = service()
        let card = card("ana", 2, on: service)
        #expect(card.action == .message)
        #expect(card.shownName == "Ana")
        #expect(card.subtitle == "@ana")
        #expect(await card.act(n: nil) == "conversation-ana")
        #expect(service.calls.isEmpty)
    }

    /// Blocked wins over everything, a request from them too: Unblock, never a request.
    @Test func blockedIsUnblockThenAdd() async {
        let service = service()
        service.requests.append(FriendRequest(id: "conversation-nadia", direction: .incoming,
                                              from: Friend(id: Self.id(33), handle: "nadia"), preview: "Hey", receivedAt: Date()))
        let card = card("nadia", 33, on: service)
        #expect(card.action == .unblock)
        #expect(card.line == "You blocked @nadia.")
        #expect(await card.act(n: nil) == nil)
        #expect(service.calls == ["unblock"])
        // Unblocked: their request is there to accept.
        #expect(card.action == .accept)
    }

    /// A block made while the card is open shows at once.
    @Test func aBlockElsewhereShowsAtOnce() {
        let service = service()
        let card = card("jules", 31, on: service)
        #expect(card.action == .add)
        service.blockedAccountIDs.insert(Self.id(31).uppercased())
        #expect(card.action == .unblock)
    }

    /// An account gone since the thread loaded: a calm line, no button.
    @Test func aGoneAccountIsCalm() async {
        let service = service()
        let card = card("sam_k", 34, on: service)
        #expect(card.action == .add)
        #expect(await card.act(n: nil) == nil)
        #expect(card.actionTitle == nil)
        #expect(card.line == "No account found for @sam_k.")
        #expect(!card.offersInvite)
        #expect(!service.calls.contains { $0.hasPrefix("add:") })
    }

    /// A username that now belongs to another account is never added.
    @Test func aUsernameThatChangedHandsIsRefused() async {
        let service = service()
        service.script.people["jules"] = PassportCheck(friend: Friend(id: Self.id(77), handle: "jules"), verified: false, state: .new)
        let card = card("jules", 31, on: service)
        #expect(await card.act(n: nil) == nil)
        #expect(service.calls == ["check:jules:link"])
        #expect(card.line == "No account found for @jules.")
    }

    @Test func notReadySaysSo() async {
        let service = service()
        let card = card("newbie", 40, on: service)
        _ = await card.act(n: nil)
        #expect(card.line == "@newbie can't get messages yet.")
        #expect(!service.calls.contains { $0.hasPrefix("add:") })
    }

    /// The server's limits answer in their own words: the lookup's 60 an hour, the requests' day.
    @Test func limitsSayTheirWait() async {
        let service = service()
        let card = card("jules", 31, on: service)
        service.script.nextFailure = .rateLimited(retryAfter: 1800)
        _ = await card.act(n: nil)
        #expect(card.line == "Too many searches. Try again in 30 minutes.")
        #expect(card.action == .add)
    }

    // MARK: Where the tap goes

    private func comment(_ handle: String?, author: String? = "a", own: Bool = false, state: SiteComment.State = .visible,
                         pending: Bool = false) -> SiteComment {
        SiteComment(authorID: author, handle: handle, isOwn: own, body: "Hi", created: Date(), state: state, isPending: pending)
    }

    private func model(_ account: SiteCommentsAccount, comments: [SiteComment] = [], service: PassportFixtureService? = nil) -> SiteCommentsModel {
        let client = SiteCommentsModelTests.Client()
        client.pages[nil] = SiteCommentsPage(comments: comments)
        let model = SiteCommentsModel(host: "example.com", account: account, client: client)
        let service = service ?? self.service()
        model.makePerson = { comment in
            guard let id = comment.authorID, let handle = comment.handle else { return nil }
            return PassportFoundModel(commenter: Friend(id: id, handle: handle), service: service, isOnline: { true })
        }
        model.onOpenPassport = {}
        return model
    }

    @Test func theTapByReader() {
        let other = comment("ana", author: Self.id(2))
        let own = comment("robin", author: Self.id(1), own: true)
        #expect(model(.signedOut).authorTap(other) == .signIn)
        #expect(model(.settingUp).authorTap(other) == .setup)
        #expect(model(.banned(rule: 6)).authorTap(other) == .none)
        #expect(model(.signedIn(handle: "robin", hasConversations: false)).authorTap(other) == .person)
        #expect(model(.signedIn(handle: "robin", hasConversations: false)).authorTap(own) == .own)
    }

    @Test func nothingToTapOnADeletedPendingOrNamelessComment() {
        let model = model(.signedIn(handle: "robin", hasConversations: false))
        #expect(model.authorTap(comment(nil, author: nil, state: .deleted)) == .none)
        #expect(model.authorTap(comment("robin", own: true, pending: true)) == .none)
        #expect(model.authorTap(comment("ana", author: nil)) == .none)
        model.makePerson = nil
        #expect(model.authorTap(comment("ana", author: Self.id(2))) == .none)
    }

    @Test func aTapOpensTheirCardAndOnlyOne() {
        let model = model(.signedIn(handle: "robin", hasConversations: false))
        let ana = comment("ana", author: Self.id(2))
        model.openAuthor(ana)
        #expect(model.person?.comment.id == ana.id)
        #expect(model.person?.card.action == .message)
        let first = model.person?.id
        model.openAuthor(comment("jules", author: Self.id(31)))
        #expect(model.person?.id == first)
    }

    @Test func ownAndSetupOpenThePassport() {
        var opened = 0
        let reader = model(.signedIn(handle: "robin", hasConversations: false))
        reader.onOpenPassport = { opened += 1 }
        reader.openAuthor(comment("robin", author: Self.id(1), own: true))
        let settingUp = model(.settingUp)
        settingUp.onOpenPassport = { opened += 1 }
        settingUp.openAuthor(comment("ana", author: Self.id(2)))
        #expect(opened == 2)
        #expect(reader.person == nil && settingUp.person == nil)
    }

    /// Signed out: the sign-in first, then the card the tap asked for.
    @Test func signedOutSignsInThenOpensTheCard() async {
        let ana = comment("ana", author: Self.id(2))
        let model = model(.signedOut, comments: [ana])
        await model.load()
        var asked: SiteCommentsIntent?
        model.onNeedsPassport = { asked = $0 }
        model.openAuthor(ana)
        #expect(asked == .person(ana.id))
        #expect(model.person == nil)
        model.signedIn(as: .signedIn(handle: "robin", hasConversations: false), resuming: asked)
        #expect(model.person?.comment.id == ana.id)
    }

    /// Report… on the card reports the comment, on its own sheet, once the card has gone.
    @Test func reportFromTheCardOpensTheCommentsReport() {
        let model = model(.signedIn(handle: "robin", hasConversations: false))
        let jules = comment("jules", author: Self.id(31))
        model.openAuthor(jules)
        guard let shown = model.person else {
            Issue.record("no card")
            return
        }
        model.reportFromCard(shown)
        #expect(model.reporting == nil)
        model.personClosed()
        #expect(model.reporting?.id == jules.id)
    }

    /// The menu's Add opens the same card, never a second surface.
    @Test func theMenusAddOpensTheCard() {
        let model = model(.signedIn(handle: "robin", hasConversations: false))
        var addFriends = 0
        model.onAddFriend = { _ in addFriends += 1 }
        let jules = comment("jules", author: Self.id(31))
        #expect(model.canAddFriend(jules))
        model.openAuthor(jules)
        #expect(model.person != nil)
        #expect(addFriends == 0)
    }
}
#endif
