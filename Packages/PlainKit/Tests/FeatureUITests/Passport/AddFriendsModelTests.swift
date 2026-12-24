#if os(iOS)
import BrowserCore
import Foundation
import Messages
import Nearby
import Testing
@testable import FeatureUI

/// Add Friends' model (docs/research/add-friends-redesign.md §3): the typed username's lookup
/// and its budget, Add and Accept answered in their rows, the sections' contents, and People
/// Nearby's switch.
@MainActor
@Suite struct AddFriendsModelTests {
    let service = PassportFixtureService.signedIn()

    private func make(nearby: PassportNearby? = nil, defaults: UserDefaults? = nil) -> AddFriendsModel {
        let home = PassportHomeModel(service: service, authorizer: ScriptedAuthorizer(), environment: .dev, isOnline: { true })
        let model = AddFriendsModel(
            service: service, home: home, nearby: nearby, defaults: defaults ?? Self.defaults(), isOnline: { true }
        )
        model.lookupPause = .milliseconds(5)
        model.spinnerDelay = .milliseconds(5)
        return model
    }

    static func defaults() -> UserDefaults {
        let name = "plain.addFriendsTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private var lookups: Int { service.calls.filter { $0.hasPrefix("check:") }.count }

    // MARK: Search

    @Test func aTypedUsernameIsLookedUpAfterAPause() async {
        let model = make()
        model.setQuery("@Ben")
        #expect(model.query == "ben")
        #expect(model.search == .typed("ben"))
        await settle { if case .found = model.search { true } else { false } }
        guard case .found("ben", let check) = model.search else { Issue.record("\(model.search)"); return }
        #expect(check.friend.handle == "ben")
        #expect(model.relation(of: check.friend, state: check.state) == .none)
    }

    @Test func editingDropsTheShownResultAtOnce() async {
        let model = make()
        model.setQuery("ben")
        await settle { if case .found = model.search { true } else { false } }
        model.setQuery("bena")
        #expect(model.search == .typed("bena"), "no stale Add for the old text")
    }

    @Test func aResultForOldTextIsDropped() async {
        let model = make()
        service.script.delay = .milliseconds(60)
        model.setQuery("ben")
        model.submit()
        try? await Task.sleep(for: .milliseconds(20))
        model.setQuery("leo")
        service.script.delay = .zero
        await settle { if case .found("leo", _) = model.search { true } else { false } }
        try? await Task.sleep(for: .milliseconds(80))
        if case .found(let handle, _) = model.search { #expect(handle == "leo") } else { Issue.record("\(model.search)") }
    }

    @Test func shortNamesWaitForReturn() async {
        let model = make()
        model.setQuery("ab")
        try? await Task.sleep(for: .milliseconds(40))
        #expect(model.search == .typed("ab"))
        #expect(lookups == 0)
        model.submit()
        #expect(model.search == .invalid(.tooShort))
        #expect(lookups == 0)
    }

    @Test func returnExplainsANameThatCantBeOne() async {
        let model = make()
        model.setQuery("a..b")
        model.submit()
        #expect(model.search == .invalid(.doubleDot))
        #expect(lookups == 0)
    }

    /// At most `addFriendsAutoLookups` lookups without Return per screen (api §4's 60 an hour);
    /// Return still looks up after that, and answers come from the cache.
    @Test func automaticLookupsHaveABudget() async {
        let model = make()
        for index in 0..<FixedChoices.addFriendsAutoLookups {
            model.setQuery("person\(index)")
            await settle { model.search == .notFound("person\(index)") }
        }
        #expect(lookups == FixedChoices.addFriendsAutoLookups)
        model.setQuery("ben")
        try? await Task.sleep(for: .milliseconds(40))
        #expect(model.search == .typed("ben"))
        #expect(lookups == FixedChoices.addFriendsAutoLookups)
        model.submit()
        await settle { if case .found = model.search { true } else { false } }
        #expect(lookups == FixedChoices.addFriendsAutoLookups + 1)
        // Back to a name already looked up: no new lookup.
        model.setQuery("person0")
        #expect(model.search == .notFound("person0"))
        #expect(lookups == FixedChoices.addFriendsAutoLookups + 1)
    }

    @Test func failuresSayWhyAndWhetherToTryAgain() async {
        let model = make()
        service.script.nextFailure = .offline
        model.setQuery("ben")
        model.submit()
        await settle { if case .failed = model.search { true } else { false } }
        #expect(model.search == .failed("ben", line: MessagesWording.unreachable, canRetry: true))
        model.retry()
        await settle { if case .found = model.search { true } else { false } }
        service.script.nextFailure = .rateLimited(retryAfter: 60)
        model.setQuery("leo")
        model.submit()
        await settle { if case .failed = model.search { true } else { false } }
        #expect(model.search == .failed("leo", line: "Too many searches. Try again in a minute.", canRetry: false))
    }

    @Test func ownUsernameIsYou() async {
        let model = make()
        model.setQuery("abe")
        model.submit()
        await settle { model.search == .own("abe") }
        #expect(lookups == 0)
    }

    // MARK: Add and Accept

    /// Add answers in the row: Requested, with Message; the row is not listed again under
    /// Requested while the screen is open.
    @Test func addAnswersInTheRow() async {
        let model = make()
        model.setQuery("ben")
        model.submit()
        await settle { if case .found = model.search { true } else { false } }
        guard case .found(_, let check) = model.search else { Issue.record("not found"); return }
        await model.add(check)
        #expect(model.relation(of: check.friend, state: check.state) == .requested(conversationID: "conversation-ben"))
        #expect(service.requests.contains { $0.direction == .outgoing && $0.from.handle == "ben" })
        #expect(!model.outgoing.contains { $0.from.handle == "ben" })
        // Another screen lists Ben under Requested.
        #expect(make().outgoing.contains { $0.from.handle == "ben" })
    }

    @Test func aFailedAddSaysSoInTheRow() async {
        let model = make()
        model.setQuery("ben")
        model.submit()
        await settle { if case .found = model.search { true } else { false } }
        guard case .found(_, let check) = model.search else { Issue.record("not found"); return }
        service.script.nextFailure = .notAllowed
        await model.add(check)
        #expect(model.relation(of: check.friend, state: check.state) == .failed("Couldn't add @ben."))
        await model.add(check)
        #expect(model.relation(of: check.friend, state: check.state) == .requested(conversationID: "conversation-ben"))
    }

    /// Message on someone without a chat here: a failure shows in the row, and its Try Again makes the
    /// chat, not a request.
    @Test func aChatThatCouldNotBeMadeSaysSo() async {
        let model = make()
        model.setQuery("ben")
        model.submit()
        await settle { if case .found = model.search { true } else { false } }
        guard case .found(_, let check) = model.search else { Issue.record("not found"); return }
        service.script.nextFailure = .notAllowed
        #expect(await model.openChat(check) == nil)
        #expect(model.relation(of: check.friend, state: check.state) == .failed("Couldn't add @ben."))
        #expect(model.isChatFailed(check.friend))
        // The first tap waits in the service; the second does nothing.
        var isWaiting = false
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        service.onStep = { _ in
            guard !isWaiting else { return }
            isWaiting = true
            for await _ in gate {}
        }
        let first = Task { await model.openChat(check) }
        await settle { isWaiting }
        #expect(await model.openChat(check) == nil)
        open.finish()
        #expect(await first.value == "conversation-ben")
        service.onStep = nil
        #expect(!model.isChatFailed(check.friend))
    }

    /// Someone who already asked: their row says Accept, and Add accepts.
    @Test func addOnSomeoneWhoAskedAccepts() async {
        let model = make()
        model.setQuery("leo")
        model.submit()
        await settle { if case .found = model.search { true } else { false } }
        guard case .found(_, let check) = model.search else { Issue.record("not found"); return }
        guard case .wantsYou = model.relation(of: check.friend, state: check.state) else { Issue.record("not wantsYou"); return }
        await model.add(check)
        #expect(service.calls.contains { $0.hasPrefix("accept:") })
        #expect(!service.calls.contains { $0.hasPrefix("add:") })
        #expect(model.relation(of: check.friend, state: check.state) == .friends(conversationID: "00000000-0000-7000-8000-000000000101"))
    }

    /// An accepted request keeps its row (Friends, Message) until the screen closes: no timed
    /// removal racing a tap or VoiceOver's focus.
    @Test func anAcceptedRequestKeepsItsRow() async {
        let model = make()
        let request = model.requests[0]
        #expect(await model.accept(request))
        #expect(model.requests.contains { $0.id == request.id })
        #expect(model.isAccepted(request))
        #expect(!service.requests.contains { $0.id == request.id })
    }

    @Test func requestsShowThreeThenAll() {
        for index in 0..<3 {
            service.requests.append(FriendRequest(
                id: "r\(index)", direction: .incoming, from: Friend(id: "id-\(index)", handle: "p\(index)"), preview: nil,
                receivedAt: Date().addingTimeInterval(Double(index))
            ))
        }
        let model = make()
        #expect(model.requests.count == 5)
        #expect(model.shownRequests.count == FixedChoices.addFriendsRequestsShown)
        #expect(model.hiddenRequestCount == 2)
        model.showsAllRequests = true
        #expect(model.shownRequests.count == 5)
        #expect(model.hiddenRequestCount == 0)
    }

    @Test func friendsAreFriends() {
        let model = make()
        let ana = service.friends[0]
        #expect(model.relation(of: ana) == .friends(conversationID: "conversation-ana"))
    }

    /// The engine keeps one check at a time: an Add of a result cached before another lookup
    /// checks again first.
    @Test func anAddOfACachedResultChecksAgain() async {
        let model = make()
        model.setQuery("ben")
        model.submit()
        await settle { if case .found("ben", _) = model.search { true } else { false } }
        model.setQuery("leo")
        model.submit()
        await settle { if case .found("leo", _) = model.search { true } else { false } }
        model.setQuery("ben")
        guard case .found(_, let check) = model.search else { Issue.record("not cached"); return }
        let before = lookups
        await model.add(check)
        #expect(lookups == before + 1, "checked again before the Add")
        #expect(service.calls.last == "add:ben:-")
    }

    /// Accepted rows are kept by conversation: a group invite and a DM from the same person stay
    /// apart, and joining a group makes no one a friend.
    @Test func acceptedRowsAreKeptByConversation() async {
        let sam = Friend(id: "00000000-0000-7000-8000-000000000006", handle: "sam", name: "Sam")
        service.requests.append(FriendRequest(id: "dm-sam", direction: .incoming, from: sam, preview: "hi", receivedAt: Date()))
        let model = make()
        let group = model.requests.first { $0.isGroup }!
        #expect(await model.accept(group))
        #expect(model.isAccepted(group))
        guard case .wantsYou = model.relation(of: sam) else { Issue.record("joining a group made a friend"); return }
        let dm = model.requests.first { $0.id == "dm-sam" }!
        #expect(await model.accept(dm))
        #expect(model.isAccepted(group) && model.isAccepted(dm))
        #expect(model.relation(of: sam) == .friends(conversationID: "dm-sam"))
    }

    @Test func nearbyStaysPausedUntilEveryCoverHasGone() {
        let nearby = makeNearby()
        let session = nearby.session
        let model = make(nearby: nearby)
        model.setShown(true)
        model.setCovered(true, by: "share")
        model.setCovered(true)
        model.setCovered(false)
        #expect(!session.isOpen)
        model.setCovered(false, by: "share")
        #expect(session.isOpen)
        model.setShown(false)
    }

    // MARK: People Nearby

    private func makeNearby() -> PassportNearby {
        PassportNearby(session: NearbySession(
            transport: ScriptedNearbyTransport(authorization: .allowed, radioOnStart: .ready), directory: ScriptedNearbyDirectory(),
            me: { NearbySession.Me(name: "Abe", handle: "abe", k: nil) }, runsTimer: false
        ), service: service)
    }

    /// On by default once iOS has answered; it runs only while the screen shows, and Turn Off
    /// is kept for the next screen.
    @Test func nearbyRunsWhileShownAndTurnsOff() {
        let nearby = makeNearby()
        let session = nearby.session
        let defaults = Self.defaults()
        let model = make(nearby: nearby, defaults: defaults)
        #expect(model.nearbyOn)
        #expect(!session.isOpen)
        model.setShown(true)
        #expect(session.isOpen)
        model.setCovered(true)
        #expect(!session.isOpen, "a person card or the scanner pauses it")
        model.setCovered(false)
        #expect(session.isOpen)
        model.turnOffNearby()
        #expect(!session.isOpen)
        #expect(model.nearbyAsks)
        let next = make(nearby: makeNearby(), defaults: defaults)
        #expect(!next.nearbyOn)
        next.turnOnNearby()
        #expect(make(nearby: makeNearby(), defaults: defaults).nearbyOn)
        model.setShown(false)
    }

    /// report-gaps: someone this account blocked never shows under People Nearby, even when their
    /// phone was heard before the block (the server leaves them out of its own answers).
    @Test func aBlockedPersonNeverShowsNearby() async throws {
        let radio = ScriptedNearbyTransport(), directory = ScriptedNearbyDirectory()
        let leoID = "00000000-0000-7000-8000-000000000044"
        let broadcast = await directory.add(name: "Leo", handle: "leo.m", accountID: leoID)
        let session = NearbySession(transport: radio, directory: directory, me: PassportNearby.me(service), runsTimer: false)
        let nearby = PassportNearby(session: session, service: service)
        let model = make(nearby: nearby)
        nearby.setShown(true)
        await settle { session.phase == .starting || session.phase == .looking }
        radio.emit(.radio(.ready))
        await settle { false }
        radio.emit(.heard(broadcast: broadcast))
        session.tick()
        await settle { !session.people.isEmpty }
        #expect(model.nearbyPeople.map(\.handle) == ["leo.m"])
        service.blockedAccountIDs = [leoID.uppercased()]
        #expect(model.nearbyPeople.isEmpty)
        nearby.setShown(false)
    }
}
#endif
