import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Two accounts against a real server: the Go server run locally, or the dev server
/// (`PLAIN_MESSAGES_TEST_URL`, `PLAIN_DEV_AUTH_SECRET`). Skipped without them.
@Suite(.serialized)
struct LiveRoundTripTests {
    static let url = ProcessInfo.processInfo.environment["PLAIN_MESSAGES_TEST_URL"].flatMap(URL.init(string:))
    static let secret = ProcessInfo.processInfo.environment["PLAIN_DEV_AUTH_SECRET"]

    /// Typing over the real server: "typing" shows on the other phone, "stopped" ends it (after
    /// the gap, so the server's limit never refuses it), and a message takes the bubble's place.
    @Test(.enabled(if: url != nil && secret != nil))
    func typingReachesTheOtherPhone() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        defer {
            Task {
                await ana.engine.signOut()
                await ben.engine.signOut()
            }
        }
        try await ana.signUp(name: "ty_ana_\(run)", handle: "tyana\(run)")
        try await ben.signUp(name: "ty_ben_\(run)", handle: "tyben\(run)")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let found = try await ana.engine.lookUp(handle: "tyben\(run)")
        let conversation = try await ana.engine.openConversation(withAccount: found.id)
        _ = await ana.send("Hi Ben", in: conversation)
        try await eventually("Ben's request", seconds: 20) { await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming } }
        // A request: nothing is sent either way.
        await ana.engine.setTyping(true, conversationID: conversation)
        await ben.engine.setTyping(true, conversationID: conversation)
        try await Task.sleep(for: .seconds(2))
        #expect(await ben.probe.typingEvents.isEmpty)
        #expect(await ana.probe.typingEvents.isEmpty)
        await ana.engine.setTyping(false, conversationID: conversation)
        await ben.engine.setTyping(false, conversationID: conversation)
        // A refused signal holds the next keystroke off for the gap (TypingRules): in the app the
        // next keystroke after it asks again. Here one call stands for the typing, so the gap
        // ends before it; without this wait a fast accept made the call a no-op.
        let refusedAt = ContinuousClock.now

        try await ben.engine.accept(requestID: conversation)
        try await eventually("accepted on both phones", seconds: 30) {
            let a = await ana.probe.conversations.first { $0.id == conversation }?.isWaitingForAccept == false
            let b = await ben.probe.conversations.contains { $0.id == conversation }
            return a && b
        }
        for d in [ana, ben] { try await eventually("the settings record", seconds: 20) { await d.engine.readReceipts() } }
        try await Task.sleep(until: refusedAt + .seconds(FixedChoices.messagesTypingMinGap + 0.5))

        await ana.engine.setTyping(true, conversationID: conversation)
        try await eventually("Ben sees Ana typing", seconds: 20) { await ben.probe.typing[conversation] == ["tyana\(run)"] }
        await ana.engine.setTyping(false, conversationID: conversation)
        try await eventually("Ben's bubble leaves", seconds: 20) { await ben.probe.typing[conversation] == nil }

        await ben.engine.setTyping(true, conversationID: conversation)
        try await eventually("Ana sees Ben typing", seconds: 20) { await ana.probe.typing[conversation] == ["tyben\(run)"] }
        _ = await ben.send("Hi Ana", in: conversation)
        try await eventually("Ben's message", seconds: 20) { await ana.texts(in: conversation).last == "Hi Ana" }
        try await eventually("the bubble left with it", seconds: 5) { await ana.probe.typing[conversation] == nil }
        // Nothing was counted or kept for the signals.
        #expect(await ben.texts(in: conversation) == ["Hi Ben", "Hi Ana"])
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana.probe.stop()
        await ben.probe.stop()
    }

    @Test(.enabled(if: url != nil && secret != nil))
    func twoAccountsTalk() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        // Fresh names per run: a..z and digits only (the dev sign-in's rule), and valid handles.
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        defer {
            Task {
                await ana.engine.signOut()
                await ben.engine.signOut()
            }
        }
        try await ana.signUp(name: "mc_ana_\(run)", handle: "mcana\(run)")
        try await ben.signUp(name: "mc_ben_\(run)", handle: "mcben\(run)")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }

        // Ana finds Ben by handle and writes: Ben sees a request.
        let found = try await ana.engine.lookUp(handle: "mcben\(run)")
        #expect(found.id == (await ben.accountID))
        let conversation = try await ana.engine.openConversation(withAccount: found.id)
        let first = await ana.send("Hi Ben", in: conversation)
        // Accepted: sent, or already past it (a local server can deliver it before a poll sees "sent").
        try await eventually("Ana's message accepted", seconds: 20) {
            await [.sent, .delivered, .read].contains(ana.item("Hi Ben", in: conversation)?.delivery)
        }
        try await eventually("Ben's request", seconds: 20) { await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming } }
        try await eventually("Ben's copy", seconds: 20) { await ben.texts(in: conversation) == ["Hi Ben"] }
        try await eventually("the request's preview") { await ben.probe.requests.first?.preview == "Hi Ben" }
        #expect(await ben.probe.requests.first?.from.handle == "mcana\(run)")

        // A second message before the accept is held: "Waiting for Ben to accept."
        _ = await ana.send("Are you there?", in: conversation)
        try await eventually("held until accept", seconds: 20) { await ana.item("Are you there?", in: conversation)?.delivery == .waitingForAccept }

        // Ben accepts: the held message goes, and Ben can answer.
        try await ben.engine.accept(requestID: conversation)
        try await eventually("released after accept", seconds: 30) { await ben.texts(in: conversation) == ["Hi Ben", "Are you there?"] }
        try await eventually("Ben's list", seconds: 10) { await ben.probe.conversations.contains { $0.id == conversation } }
        let reply = await ben.send("Yes!", in: conversation, replyTo: first)
        try await eventually("Ana gets the reply", seconds: 20) { await ana.texts(in: conversation).last == "Yes!" }
        let quoted = await ana.item("Yes!", in: conversation)
        #expect(quoted?.reply?.messageID == first)
        #expect(quoted?.reply?.text == "Hi Ben")
        try await eventually("Ana's unread count") { await ana.probe.conversations.first { $0.id == conversation }?.unreadCount == 1 }

        // Delivered, then read.
        try await eventually("delivered", seconds: 20) { (await ben.item("Yes!", in: conversation)?.delivery ?? .sending) >= .delivered }
        await ana.engine.markRead(conversationID: conversation)
        try await eventually("read", seconds: 20) { await ben.item("Yes!", in: conversation)?.delivery == .read }
        try await eventually("Ana read it") { await ana.probe.conversations.first { $0.id == conversation }?.unreadCount == 0 }

        // Reaction, edit, unsend.
        try await ana.engine.react(emoji: "👍", messageID: reply, conversationID: conversation)
        try await eventually("reaction", seconds: 20) { await ben.item("Yes!", in: conversation)?.reactions.first?.emoji == "👍" }
        try await ben.engine.edit(messageID: reply, conversationID: conversation, text: "Yes, here!")
        try await eventually("edit", seconds: 20) { await ana.item("Yes, here!", in: conversation)?.editHistory == ["Yes!"] }
        try await ana.engine.unsend(messageID: first, conversationID: conversation)
        try await eventually("unsend", seconds: 20) { await ben.texts(in: conversation).first == "<unsent>" }
        try await eventually("Ana's own copy") { await ana.texts(in: conversation).first == "<unsent>" }

        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// A group on the real server: created with a name, received as a request, accepted, read
    /// and answered; then add, promote, rename, remove and leave.
    @Test(.enabled(if: url != nil && secret != nil))
    func groupLifecycle() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        try await Self.groupLifecycle(run: run) { await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret) }
    }

    /// The same group lifecycle on the scripted server, in every normal run: the live test is
    /// skipped there, so an engine change that alters what a group shows (its notice lines, the
    /// request) would otherwise break only the live run.
    @Test func groupLifecycleOnTheFakeServer() async throws {
        let server = FakeServer()
        try await Self.groupLifecycle(run: "f") { await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x") }
    }

    static func groupLifecycle(run: String, device: () async -> TestDevice) async throws {
        var people = [TestDevice]()
        for name in ["ana", "ben", "cara", "dan"] {
            let device = await device()
            try await device.signUp(name: "mg_\(name)_\(run)", handle: "mg\(name)\(run)")
            await device.engine.setActive(true)
            people.append(device)
        }
        let all = people
        let ana = all[0], ben = all[1], cara = all[2], dan = all[3]
        defer { Task { for p in all { await p.engine.signOut() } } }
        let benID = await ben.accountID, caraID = await cara.accountID, danID = await dan.accountID, anaID = await ana.accountID

        let group = try await ana.engine.createGroup(name: "Saturday", memberAccountIDs: [benID, caraID])
        try await eventually("Ana's list", seconds: 20) { await ana.probe.conversations.first { $0.id == group }?.title == "Saturday" }
        #expect(await ana.probe.conversations.first { $0.id == group }?.isAdmin == true)
        _ = await ana.send("Who is in?", in: group)

        // Ben has not accepted Ana: the group is a request from her, with its name.
        try await eventually("Ben's group request", seconds: 20) {
            await ben.probe.requests.contains { $0.id == group && $0.isGroup && $0.from.id == anaID && $0.direction == .incoming }
        }
        try await ben.engine.accept(requestID: group)
        try await eventually("Ben's group", seconds: 20) {
            let c = await ben.probe.conversations.first { $0.id == group }
            return c?.kind == .group && c?.title == "Saturday" && c?.memberCount == 3
        }
        try await eventually("Ben reads it", seconds: 20) { await ben.said(in: group) == ["Who is in?"] }
        // The group's own lines come first: they are not messages (`said` leaves them out).
        #expect(await ben.texts(in: group).prefix(2) == ["<notice:created>", "<notice:renamed(Optional(\"Saturday\"))>"])
        #expect(await ben.item("Who is in?", in: group)?.sender.handle == "mgana\(run)")
        _ = await ben.send("Me", in: group)
        try await eventually("Ana gets Ben's answer", seconds: 20) { await ana.said(in: group) == ["Who is in?", "Me"] }

        // Cara accepts too and sees both messages, each from its sender.
        try await eventually("Cara's request", seconds: 20) { await cara.probe.requests.contains { $0.id == group } }
        try await cara.engine.accept(requestID: group)
        try await eventually("Cara reads both", seconds: 20) { await cara.said(in: group) == ["Who is in?", "Me"] }
        #expect(await cara.item("Me", in: group)?.sender.handle == "mgben\(run)")
        #expect(Set(await cara.engine.members(conversationID: group).map(\.id)) == [anaID, benID, caraID])

        // Only an admin changes the group.
        await #expect(throws: MessagesError.notAllowed) { try await ben.engine.changeGroup(conversationID: group, change: .add([danID])) }
        await #expect(throws: MessagesError.notAllowed) { try await ben.engine.renameGroup(conversationID: group, name: "Mine") }

        // Add Dan, make Ben an admin, rename.
        try await ana.engine.changeGroup(conversationID: group, change: .add([danID]))
        try await eventually("Dan is added", seconds: 20) { await dan.probe.requests.contains { $0.id == group } }
        try await dan.engine.accept(requestID: group)
        try await ana.engine.changeGroup(conversationID: group, change: .promote([benID]))
        try await eventually("Ben is admin", seconds: 20) { await ben.probe.conversations.first { $0.id == group }?.isAdmin == true }
        try await ben.engine.renameGroup(conversationID: group, name: "Sunday")
        try await eventually("everyone sees the name", seconds: 20) {
            let a = await ana.probe.conversations.first { $0.id == group }?.title, c = await cara.probe.conversations.first { $0.id == group }?.title
            return a == "Sunday" && c == "Sunday"
        }
        _ = await dan.send("Hello all", in: group)
        try await eventually("everyone hears Dan", seconds: 20) {
            let a = await ana.said(in: group).last, b = await ben.said(in: group).last, c = await cara.said(in: group).last
            return a == "Hello all" && b == "Hello all" && c == "Hello all"
        }
        #expect(await ana.probe.conversations.first { $0.id == group }?.memberCount == 4)

        // Ben removes Cara: she keeps the history, read-only, and gets nothing new.
        try await ben.engine.changeGroup(conversationID: group, change: .remove([caraID]))
        try await eventually("Cara is out", seconds: 20) { await cara.probe.conversations.first { $0.id == group }?.isReadOnly == true }
        _ = await ana.send("After Cara", in: group)
        try await eventually("the rest get it", seconds: 20) {
            let b = await ben.said(in: group).last, d = await dan.said(in: group).last
            return b == "After Cara" && d == "After Cara"
        }
        #expect(await cara.said(in: group).last == "Hello all")

        // Ana leaves: the group goes from her device, and the others see three become two.
        try await ana.engine.changeGroup(conversationID: group, change: .leave)
        try await eventually("gone for Ana", seconds: 20) { await ana.probe.conversations.first { $0.id == group } == nil }
        try await eventually("two remain", seconds: 20) {
            let members = await dan.engine.members(conversationID: group)
            return Set(members.map(\.id)) == [benID, danID]
        }
        _ = await dan.send("Just us", in: group)
        try await eventually("Ben still gets messages", seconds: 20) { await ben.said(in: group).last == "Just us" }
        for p in all { await p.engine.setActive(false) }
    }

    /// A reinstall without the account key (a wiped Keychain): the same account signs in again
    /// and replaces its identity.
    @Test(.enabled(if: url != nil && secret != nil))
    func reinstallWithoutTheAccountKey() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let first = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        try await first.signUp(name: "mr_ana_\(run)", handle: "mrana\(run)")
        let account = await first.accountID
        let second = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        try await second.engine.signInForDevelopment(name: "mr_ana_\(run)")
        try await eventually("the choice", seconds: 20) { await second.probe.setupStep == .keyMissing }
        try await second.engine.replaceAccountKey()
        try await eventually("enrolled again", seconds: 20) { await second.probe.account.isReady }
        #expect(await second.accountID == account)
        await second.engine.signOut()
    }

    /// B3 on the live path, without the dev sign-in route (which grants a re-authentication by
    /// itself and hid the bug): a second phone without the account key signs in by email, waits
    /// for iCloud Keychain, is asked, and sets Messages up again under its sign-in's own fresh
    /// grant. The first phone learns why its session ended. Only the code is read from the dev
    /// server, in place of a mailbox.
    @Test(.enabled(if: url != nil && secret != nil))
    func newPhoneWithoutTheKeyOnTheLivePath() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        // The dev mailer (Resend) refuses example.com with a 422; resend.dev is its test domain and takes any tag.
        let email = "delivered+mk\(run)@resend.dev"
        let first = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret, keyWait: 1)
        try await Self.pacing { try await first.engine.emailSignInStart(email: email) }
        let firstCode = try await Self.pacing { try await first.engine.developmentEmailCode(email: email) }
        try await Self.pacing { try await first.engine.emailSignInFinish(email: email, code: firstCode) }
        try await eventually("the handle step", seconds: 20) { if case .needsHandle = await first.probe.account { true } else { false } }
        try await first.engine.setHandle("mk\(run)")
        try await eventually("first ready", seconds: 20) { await first.probe.account.isReady }
        await first.engine.setActive(true)

        // One code per address every 30 seconds.
        try await Task.sleep(for: .seconds(31))
        let second = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret, keyWait: 1)
        try await Self.pacing { try await second.engine.emailSignInStart(email: email) }
        let code = try await Self.pacing { try await second.engine.developmentEmailCode(email: email) }
        try await Self.pacing { try await second.engine.emailSignInFinish(email: email, code: code) }
        try await eventually("asked", seconds: 20) { await second.probe.setupStep == .keyMissing }
        #expect(await second.accountID == (await first.accountID))
        try await second.engine.replaceAccountKey()
        try await eventually("second ready", seconds: 20) { await second.probe.account.isReady }

        await first.engine.setActive(false)
        await first.engine.setActive(true)
        try await eventually("the first phone is told", seconds: 20) { await first.probe.sessionEnd == .replaced }
        #expect(await first.probe.account == .signInAgain)
        await first.engine.setActive(false)
        await second.engine.signOut()
    }

    /// Add Friends' Add (docs/research/add-friends-redesign.md §3.2): Add sends no message, and
    /// still reaches the other person as a request; the adder sees it as sent ("Requested"), and
    /// Accept makes them friends both ways.
    @Test(.enabled(if: url != nil && secret != nil))
    func anAddWithNoMessageIsARequest() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        try await Self.pacing { try await ana.signUp(name: "af_ana_\(run)", handle: "afana\(run)") }
        try await Self.pacing { try await ben.signUp(name: "af_ben_\(run)", handle: "afben\(run)") }
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let anaID = await ana.accountID, benID = await ben.accountID

        let check = try await ana.engine.check(handle: "afben\(run)", k: nil, scanned: false)
        #expect(check.state == .new)
        let conversation = try await ana.engine.add(check, n: nil)
        // Ben: a request from Ana, with no message in it.
        try await eventually("Ben's request", seconds: 20) {
            await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming && $0.from.id == anaID }
        }
        // Ana: sent, waiting for Ben; not a friend yet.
        try await eventually("Ana's sent request", seconds: 20) {
            await ana.probe.requests.contains { $0.id == conversation && $0.direction == .outgoing && $0.from.id == benID }
        }
        #expect(await !ana.probe.friends.contains { $0.id == benID })
        #expect(await ben.probe.requests.first { $0.id == conversation }?.preview == nil)

        try await ben.engine.accept(requestID: conversation)
        try await eventually("Ana is told", seconds: 20) {
            await !ana.probe.requests.contains { $0.id == conversation }
        }
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana.engine.signOut()
        await ben.engine.signOut()
    }

    /// Owner feedback 2026-12-07: Ana adds Ben by username and Ben accepts; each then shows the
    /// other's name, with no message written. Before the accept, Ana knows only Ben's handle and
    /// Ben only Ana's. A rename after it reaches the friend.
    @Test(.enabled(if: url != nil && secret != nil))
    func anAcceptedAddShowsNamesBothWays() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        try await Self.pacing { try await ana.signUp(name: "fn_ana_\(run)", handle: "fnana\(run)") }
        try await Self.pacing { try await ben.signUp(name: "fn_ben_\(run)", handle: "fnben\(run)") }
        try await ana.engine.setProfile(MessagesProfile(name: "Ana \(run)"))
        try await ben.engine.setProfile(MessagesProfile(name: "Ben \(run)"))
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let anaID = await ana.accountID, benID = await ben.accountID

        let check = try await ana.engine.check(handle: "fnben\(run)", k: nil, scanned: false)
        let conversation = try await ana.engine.add(check, n: nil)
        try await eventually("Ben's request", seconds: 20) {
            await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming }
        }
        try await Task.sleep(for: .seconds(1))
        #expect(await Self.name(ana, of: benID) == nil)
        #expect(await Self.name(ben, of: anaID) == nil)
        #expect(await ben.probe.requests.first { $0.id == conversation }?.from.shownName == "fnana\(run)")

        try await ben.engine.accept(requestID: conversation)
        try await eventually("Ana shows Ben's name", seconds: 30) {
            await ana.probe.conversations.first { $0.id == conversation }?.title == "Ben \(run)"
        }
        try await eventually("Ben shows Ana's name", seconds: 30) {
            await ben.probe.conversations.first { $0.id == conversation }?.title == "Ana \(run)"
        }
        try await ana.engine.setProfile(MessagesProfile(name: "Ana R \(run)"))
        try await eventually("Ben shows the new name", seconds: 30) { await Self.name(ben, of: anaID) == "Ana R \(run)" }
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana.engine.signOut()
        await ben.engine.signOut()
    }

    /// The name `d` keeps for `account` (nil: none came).
    static func name(_ d: TestDevice, of account: String) async -> String? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try String.fetchOne(db, sql: "SELECT display_name FROM contact WHERE account_id = ?", arguments: [account])
        }) ?? nil
    }

    /// The server's per-address limits (the whole suite signs in from one address): a refused
    /// call is sent again after the time the server names, at most twice.
    static func pacing<T>(_ call: () async throws -> T) async throws -> T {
        for _ in 0..<2 {
            do { return try await call() } catch MessagesError.rateLimited(let after) {
                try await Task.sleep(for: .seconds(min(after, 65) + 1))
            }
        }
        return try await call()
    }
}
