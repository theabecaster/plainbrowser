import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A thread's order on two (or three) phones against the real server, in the conditions
/// `LiveThreadOrderTests` did not cover (tester report, 2026-12-09: "the writer's phone showed the
/// reply above their own first message, the other phone the reverse"): a phone offline while it
/// writes, phones whose clocks are wrong, a phone rebuilt from the history log, a group of three
/// with one away, what each phone shows while a request waits, edits, reactions, unsends and
/// key change rows between the messages, and a thread longer than a page.
///
/// Each phone is compared by what it shows (`MessagesEngine.messages`, the items the thread
/// screen lists in that order), not only its rows. Run as `LiveThreadOrderTests` is
/// (`server/scripts/with-local-server.sh`, `PLAIN_MESSAGES_TEST_ORDER=1`); skipped without it.
/// Lines starting `ORDER` in the log are what each phone showed, step by step.
@Suite(.serialized)
struct LiveThreadOrderCoverageTests {
    static let enabled = LiveThreadOrderTests.enabled

    /// A phone's clock, moved by a test (milliseconds; negative is behind).
    final class Skew: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        var ms: Int64 {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    struct Phone: Sendable {
        let name: String
        let device: TestDevice
        let skew: Skew
        let account: String
        var engine: MessagesEngine { device.engine }
    }

    // MARK: People

    private static func run(_ tag: String) -> String {
        tag + String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
    }

    private static func make(secrets: InMemorySecretStore = InMemorySecretStore(), skew: Skew = Skew()) async throws -> TestDevice {
        let url = try #require(LiveThreadOrderTests.url), secret = try #require(LiveThreadOrderTests.secret)
        return await TestDevice.make(
            transport: URLSessionTransport(), baseURL: url, secret: secret, secrets: secrets,
            now: { UInt64(Int64(Date().timeIntervalSince1970 * 1000) + skew.ms) }
        )
    }

    private static func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("online", seconds: 30) { await d.probe.connection == .connected }
    }

    /// A new account on its first phone, online.
    private static func person(_ who: String, _ run: String) async throws -> Phone {
        let skew = Skew()
        let d = try await make(skew: skew)
        try await LiveRoundTripTests.pacing { try await d.signUp(name: "tc_\(who)_\(run)", handle: "tc\(who)\(run)") }
        try await online(d)
        return Phone(name: who, device: d, skew: skew, account: await d.accountID)
    }

    /// Another phone of `phone`'s account (the account key came by iCloud Keychain), online: it
    /// reads the history log.
    private static func newPhone(of phone: Phone, _ run: String) async throws -> Phone {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: phone.account))
        try secrets.store(try #require(try phone.device.secrets.accountKey(account)), account: account)
        return try await signIn(phone, secrets: secrets, run, as: phone.name + "2")
    }

    /// The same phone reinstalled: its own items and files are gone; the account key stays.
    private static func reinstall(_ phone: Phone, _ run: String) async throws -> Phone {
        await phone.engine.setActive(false)
        await phone.device.probe.stop()
        try phone.device.secrets.deleteDeviceItems()
        return try await signIn(phone, secrets: phone.device.secrets, run, as: phone.name + "R")
    }

    private static func signIn(_ phone: Phone, secrets: InMemorySecretStore, _ run: String, as name: String) async throws -> Phone {
        let skew = Skew()
        let d = try await make(secrets: secrets, skew: skew)
        try await LiveRoundTripTests.pacing { try await d.engine.signInForDevelopment(name: "tc_\(phone.name)_\(run)") }
        try await eventually("\(name) ready", seconds: 30) { await d.probe.account.isReady }
        try await online(d)
        return Phone(name: name, device: d, skew: skew, account: phone.account)
    }

    private static func stop(_ phones: [Phone]) async {
        for p in phones {
            await p.engine.setActive(false)
            await p.device.probe.stop()
        }
    }

    // MARK: What a phone shows

    /// One item as the thread shows it: the words (an unsent one as "<unsent>"), a line of the
    /// conversation as "<notice:…>", this phone's key change row as "<key>", and a message still
    /// waiting with its state.
    static func line(_ item: MessageItem) -> String {
        let words: String = switch item.content {
        case .text(let t): t
        case .unsent: "<unsent>"
        case .notice(.keyChanged): "<key>"
        case .notice(let n): "<notice:\(n)>"
        default: "<other>"
        }
        switch item.delivery {
        case .waitingForAccept?: return words + " (waits)"
        case .sending?: return words + " (sending)"
        case .failed?: return words + " (failed)"
        default: return words
        }
    }

    static func shown(_ p: Phone, _ conversation: String, limit: Int = 500) async -> [String] {
        await p.engine.messages(conversationID: conversation, limit: limit).items.map(line)
    }

    /// The messages alone, without their state: what must read the same on every phone.
    static func messages(_ lines: [String]) -> [String] {
        lines.filter { $0 != "<key>" && !$0.hasPrefix("<notice:") }.map { line in
            for state in [" (waits)", " (sending)", " (failed)"] where line.hasSuffix(state) { return String(line.dropLast(state.count)) }
            return line
        }
    }

    static func say(_ step: String, _ phones: [Phone], _ conversation: String) async {
        for p in phones { print("ORDER \(step) \(p.name): \(await shown(p, conversation).joined(separator: " | "))") }
    }

    /// Every distinct thing each phone shows while a scenario runs, in order: the moments
    /// between the steps (a reply that lands above a held message, then the held one going).
    actor Watch {
        private(set) var log: [String] = []
        private var last: [String: [String]] = [:]
        func note(_ name: String, _ lines: [String]) {
            guard last[name] != lines else { return }
            last[name] = lines
            log.append("\(name): \(lines.joined(separator: " | "))")
        }
    }

    static func watch(_ phones: [Phone], _ conversation: String) -> (Watch, Task<Void, Never>) {
        let w = Watch()
        let task = Task {
            while !Task.isCancelled {
                for p in phones { await w.note(p.name, await shown(p, conversation)) }
                // A poll's interval: the watch records what it sees, it orders nothing.
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        return (w, task)
    }

    /// Sends from the phone's own clock (a phone with a wrong clock dates its message wrongly,
    /// as the app does: `MessagesService` sends with the phone's `Date()`).
    @discardableResult
    static func send(_ p: Phone, _ text: String, in conversation: String) async -> String {
        let now = await p.engine.nowMs
        let id = Identifiers.makeClientID(nowMs: now).uuidString
        await p.engine.send(OutgoingMessage(text: text), id: id, sentAt: Date(timeIntervalSince1970: Double(now) / 1000), conversationID: conversation)
        return id
    }

    static func outboxEmpty(_ p: Phone) async -> Bool {
        await LiveThreadOrderTests.outbox(p.device).allSatisfy { !$0.hasPrefix("0/") }
    }

    /// `eventually`, with both phones' rows, outboxes and refused envelopes in the failure.
    static func waiting(
        _ what: String, _ phones: [Phone], _ conversation: String, seconds: Double = 30, record: Bool = true, _ condition: @Sendable () async -> Bool
    ) async throws {
        do { try await eventually(what, seconds: seconds, condition) } catch {
            var dump = ""
            for p in phones {
                let refused = (try? await p.engine.store?.read { db in
                    try Row.fetchAll(db, sql: "SELECT result, at FROM receive_failure").map { "\($0["result"] as Int64)@\($0["at"] as Int64)" }
                }) ?? []
                dump += "\(p.name) now \(await p.engine.nowMs) \(await shown(p, conversation)) rows \(await LiveThreadOrderTests.rows(p.device, conversation)) outbox \(await LiveThreadOrderTests.outbox(p.device)) refused \(refused) conn \(await p.device.probe.connection); "
            }
            if record { Issue.record("\(error): \(dump)") } else { print("ORDER \(error): \(dump)") }
            throw error
        }
    }

    /// Waits until every phone shows `count` messages, each with its server place, then checks
    /// they read the same, and returns that order.
    @discardableResult
    static func settle(_ phones: [Phone], _ conversation: String, count: Int, _ step: String, seconds: Double = 90) async throws -> [String] {
        do {
            try await eventually("\(step): every phone has every message", seconds: seconds) {
                for p in phones {
                    if messages(await shown(p, conversation)).count != count { return false }
                }
                return true
            }
            try await eventually("\(step): every message placed", seconds: 60) {
                for p in phones {
                    if await LiveThreadOrderTests.rows(p.device, conversation).contains(where: { $0.contains(" held") }) { return false }
                }
                return true
            }
        } catch {
            var dump = ""
            for p in phones { dump += "\(p.name) \(await shown(p, conversation)) rows \(await LiveThreadOrderTests.rows(p.device, conversation)); " }
            Issue.record("\(error): \(dump)")
            throw error
        }
        await say(step, phones, conversation)
        let first = messages(await shown(phones[0], conversation))
        for p in phones.dropFirst() {
            let other = messages(await shown(p, conversation))
            #expect(other == first, "\(step): \(phones[0].name) \(first), \(p.name) \(other)")
        }
        return first
    }

    /// The thread screen's pages (`MessagesThread`: 60, then 120, …; here every size from 1):
    /// each is the newest end of the whole thread, with no gap and nothing twice, and says
    /// whether more is above.
    static func pagesAgree(_ p: Phone, _ conversation: String, _ step: String) async {
        let all = await p.engine.messages(conversationID: conversation, limit: 10_000)
        let full = all.items.map(line)
        let total = messages(full).count
        let pageSize = await MessagesThread.pageSize
        for limit in Array(1...(total + 1)) + [pageSize, 2 * pageSize] {
            let page = await p.engine.messages(conversationID: conversation, limit: limit)
            let lines = page.items.map(line)
            #expect(Array(full.suffix(lines.count)) == lines, "\(step) \(p.name) limit \(limit): not the newest end: \(lines.prefix(3))…")
            #expect(Set(page.items.map(\.id)).count == page.items.count, "\(step) \(p.name) limit \(limit): an item twice")
            #expect(messages(lines).count == min(limit, total), "\(step) \(p.name) limit \(limit): \(messages(lines).count) messages")
            #expect(page.hasEarlier == (limit < total), "\(step) \(p.name) limit \(limit): hasEarlier \(page.hasEarlier)")
        }
    }

    /// Ana writes to Ben and Ben accepts: an ordinary chat.
    static func chat(_ ana: Phone, _ ben: Phone) async throws -> String {
        let conversation = try await ana.engine.openConversation(withAccount: ben.account)
        await send(ana, "hello", in: conversation)
        try await ben.device.acceptRequest(conversation)
        try await settle([ana, ben], conversation, count: 1, "chat")
        return conversation
    }

    // MARK: 1. Offline send, then back

    /// Ana writes while her phone is offline (no stream, no sending: `closeForTest`; Plain in the
    /// background still sends, `setActive(false)`); Ben writes meanwhile; Ana comes back. Ana's
    /// words wait at the end on her phone, Ben's land above them, and hers take their places
    /// after: both phones end in the server's order.
    @Test(.enabled(if: enabled)) func aWriterOfflineThenBack() async throws {
        let r = Self.run("o")
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r)
        let c = try await Self.chat(ana, ben)
        try await ana.engine.closeForTest()
        await Self.send(ana, "offline 1", in: c)
        await Self.send(ana, "offline 2", in: c)
        await Self.send(ben, "ben 1", in: c)
        await Self.send(ben, "ben 2", in: c)
        try await eventually("ben's sent", seconds: 30) { await Self.outboxEmpty(ben) }
        await Self.say("away", [ana, ben], c)
        #expect(await Self.shown(ana, c) == ["hello", "offline 1 (sending)", "offline 2 (sending)"])
        let (w, task) = Self.watch([ana, ben], c)
        try await Self.online(ana.device)
        let order = try await Self.settle([ana, ben], c, count: 5, "back")
        task.cancel()
        for l in await w.log { print("ORDER watch \(l)") }
        #expect(order == ["hello", "ben 1", "ben 2", "offline 1", "offline 2"])
        await Self.stop([ana, ben])
    }

    // MARK: 2. Clock skew

    /// Ana's clock nine minutes ahead (just inside the ten minutes a receiver and the server
    /// allow, `clockSkewAheadMs`; `aClockHoursAheadCannotSend` shows beyond): the order is the
    /// server's on both phones, whatever the clocks say; each message shows its sender's time on
    /// both phones; the list dates the chat by the server's time on both. A clock behind is
    /// recorded at the end: a sender picks the prekey whose window holds its own clock, and a
    /// device made minutes ago has none that early ("no_devices", Not Delivered).
    @Test(.enabled(if: enabled)) func wrongClocks() async throws {
        let r = Self.run("k")
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r)
        let c = try await Self.chat(ana, ben)
        ana.skew.ms = 9 * 60_000
        // Turn by turn, then both at once.
        for i in 1...2 {
            await Self.send(ana, "ana \(i)", in: c)
            try await Self.waiting("ben has ana \(i)", [ana, ben], c) { Self.messages(await Self.shown(ben, c)).last == "ana \(i)" }
            await Self.send(ben, "ben \(i)", in: c)
            try await Self.waiting("ana has ben \(i)", [ana, ben], c) { Self.messages(await Self.shown(ana, c)).last == "ben \(i)" }
        }
        for i in 3...5 {
            await Self.send(ana, "ana \(i)", in: c)
            await Self.send(ben, "ben \(i)", in: c)
        }
        let order = try await Self.settle([ana, ben], c, count: 11, "skewed")
        #expect(Array(order.prefix(5)) == ["hello", "ana 1", "ben 1", "ana 2", "ben 2"])
        // The same time under each message on both phones: the sender's.
        let a = await ana.engine.messages(conversationID: c, limit: 100).items, b = await ben.engine.messages(conversationID: c, limit: 100).items
        #expect(a.map(\.id) == b.map(\.id))
        #expect(a.map(\.sentAt) == b.map(\.sentAt))
        // The list: the server's time for the last message, on both phones.
        try await eventually("both lists agree", seconds: 30) {
            let x = await ana.device.probe.conversations.first { $0.id == c }?.lastActivity
            let y = await ben.device.probe.conversations.first { $0.id == c }?.lastActivity
            return x != nil && x == y
        }
        // Ben's clock four minutes behind, with Ana's phone made minutes ago: recorded only.
        ben.skew.ms = -4 * 60_000
        await Self.send(ben, "ben behind", in: c)
        try? await Self.waiting("ana has ben behind", [ana, ben], c, seconds: 20, record: false) {
            Self.messages(await Self.shown(ana, c)).last == "ben behind"
        }
        await Self.say("ben behind", [ana, ben], c)
        await Self.stop([ana, ben])
    }

    /// A phone whose clock is hours ahead: its message stays "sending" on it and never reaches
    /// the other phone (the server and the receiver allow ten minutes, `clockSkewAheadMs`). Not
    /// an order: the words are missing on the other phone. What follows once the clock is right
    /// again is recorded, not asserted.
    @Test(.enabled(if: enabled)) func aClockHoursAheadCannotSend() async throws {
        let r = Self.run("ka")
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r)
        let c = try await Self.chat(ana, ben)
        ana.skew.ms = 2 * 3_600_000
        await Self.send(ana, "two hours early", in: c)
        // The server refuses what a phone signs more than ten minutes from its own clock: the
        // message stays on its way here (recorded, then the clock is put right).
        try? await Self.waiting("ana's sent", [ana, ben], c, seconds: 20, record: false) { await Self.outboxEmpty(ana) }
        await Self.say("two hours ahead", [ana, ben], c)
        let store = try #require(await ben.engine.store)
        try? await Self.waiting("ben refused it", [ana, ben], c, seconds: 10, record: false) {
            ((try? await store.read { db in try db.int("SELECT count(*) FROM receive_failure") }) ?? nil).map { $0 > 0 } ?? false
        }
        await Self.say("refused", [ana, ben], c)
        #expect(!Self.messages(await Self.shown(ben, c)).contains("two hours early"))
        #expect(await Self.shown(ana, c).last == "two hours early (sending)")
        // Her clock right again: what waited goes (dated two hours ahead: Ben's phone refuses it
        // unless its own clock has caught up), then the next message.
        ana.skew.ms = 0
        await Self.send(ana, "on time", in: c)
        try? await Self.waiting("ben has it", [ana, ben], c, seconds: 60, record: false) { Self.messages(await Self.shown(ben, c)).contains("on time") }
        await Self.say("clock fixed", [ana, ben], c)
        await Self.stop([ana, ben])
    }

    // MARK: 3. A phone rebuilt from the history log

    /// The tester's chat (a request's message, words held for the accept, the reply that
    /// accepts), then a new phone of Ana's and Ben's reinstall, each rebuilt from its account's
    /// history log: every phone shows the one order.
    @Test(.enabled(if: enabled)) func aPhoneRebuiltFromTheLog() async throws {
        let r = Self.run("h")
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r)
        let c = try await ana.engine.openConversation(withAccount: ben.account)
        await Self.send(ana, "first", in: c)
        try await eventually("the request arrives", seconds: 30) { Self.messages(await Self.shown(ben, c)) == ["first"] }
        await Self.send(ana, "second", in: c)
        try await eventually("held", seconds: 30) { await Self.shown(ana, c).last == "second (waits)" }
        await Self.send(ben, "reply", in: c)
        await Self.send(ana, "third", in: c)
        let order = try await Self.settle([ana, ben], c, count: 4, "before")
        // Ana's other phone, from the log; then Ben reinstalls.
        let ana2 = try await Self.newPhone(of: ana, r)
        let ben2 = try await Self.reinstall(ben, r)
        let after = try await Self.settle([ana, ana2, ben2], c, count: 4, "rebuilt")
        #expect(after == order)
        // And the chat goes on: one more each.
        await Self.send(ben2, "after ben's reinstall", in: c)
        await Self.send(ana2, "from ana's new phone", in: c)
        try await Self.settle([ana, ana2, ben2], c, count: 6, "after")
        await Self.stop([ana, ana2, ben2])
    }

    // MARK: 4. A group of three, one away

    /// Ana's group with Ben and Cat: messages interleaved, sent together, Cat away while two
    /// more come and while she writes, a rename between. All three phones show one order, the
    /// group's own lines included.
    @Test(.enabled(if: enabled)) func aGroupOfThreeWithOneAway() async throws {
        let r = Self.run("g")
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r), cat = try await Self.person("cat", r)
        let g = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [ben.account, cat.account])
        await Self.send(ana, "a1", in: g)
        for p in [ben, cat] {
            try await eventually("\(p.name)'s request", seconds: 30) { await p.device.probe.requests.contains { $0.id == g } }
            try await p.engine.accept(requestID: g)
        }
        try await Self.settle([ana, ben, cat], g, count: 1, "accepted")
        await Self.send(ben, "b1", in: g)
        await Self.send(cat, "c1", in: g)
        await Self.send(ana, "a2", in: g)
        try await Self.settle([ana, ben, cat], g, count: 4, "together")
        try await cat.engine.closeForTest()
        await Self.send(ana, "a3", in: g)
        await Self.send(cat, "c2 away", in: g)
        await Self.send(ben, "b2", in: g)
        _ = try await ben.engine.renameGroup(conversationID: g, name: "Trip 2")
        await Self.send(ana, "a4", in: g)
        try await eventually("sent", seconds: 30) {
            let a = await Self.outboxEmpty(ana), b = await Self.outboxEmpty(ben)
            return a && b
        }
        try await Self.online(cat.device)
        let order = try await Self.settle([ana, ben, cat], g, count: 8, "cat back")
        #expect(order.firstIndex(of: "a3")! < order.firstIndex(of: "a4")!)
        // Cat's words were written while her phone was offline: the server took them when it
        // came back, after everything sent meanwhile.
        #expect(order.last == "c2 away")
        // The lines too: every phone shows the same rows in the same places.
        try await eventually("the rename's line everywhere", seconds: 30) {
            for p in [ana, ben, cat] {
                if !(await Self.shown(p, g)).contains(where: { $0.contains("Trip 2") }) { return false }
            }
            return true
        }
        let a = await Self.shown(ana, g), b = await Self.shown(ben, g), c = await Self.shown(cat, g)
        #expect(a == b, "ana \(a), ben \(b)")
        #expect(a == c, "ana \(a), cat \(c)")
        await Self.say("lines", [ana, ben, cat], g)
        await Self.stop([ana, ben, cat])
    }

    // MARK: 5. While a request waits, and the tester's scenario step by step

    /// What each phone shows while Ana's request waits (her first message delivered, her next
    /// words held), right after Ben accepts, and after his reply.
    @Test(.enabled(if: enabled)) func whatEachPhoneShowsWhileTheRequestWaits() async throws {
        let r = Self.run("w")
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r)
        let c = try await ana.engine.openConversation(withAccount: ben.account)
        await Self.send(ana, "first", in: c)
        try await eventually("the request arrives", seconds: 30) {
            let asked = await ben.device.probe.requests.contains { $0.id == c && $0.direction == .incoming }
            let said = Self.messages(await Self.shown(ben, c))
            return asked && said == ["first"]
        }
        await Self.send(ana, "second", in: c)
        try await eventually("held", seconds: 30) { await Self.shown(ana, c) == ["first", "second (waits)"] }
        await Self.say("waiting", [ana, ben], c)
        #expect(await Self.shown(ben, c) == ["first"])
        #expect(await ben.device.probe.requests.first { $0.id == c }?.preview == "first")
        try await ben.engine.accept(requestID: c)
        let accepted = try await Self.settle([ana, ben], c, count: 2, "accepted")
        #expect(accepted == ["first", "second"])
        await Self.send(ben, "reply", in: c)
        let replied = try await Self.settle([ana, ben], c, count: 3, "replied")
        #expect(replied == ["first", "second", "reply"])
        await Self.stop([ana, ben])
    }

    /// The tester's report, recorded moment by moment on both phones: Ana's request, her next
    /// words held, Ben accepts and replies at once; with Ana's phone on, with Plain in the
    /// background on it (no stream, sending goes on), and offline (neither).
    @Test(.enabled(if: enabled), arguments: ["on", "background", "offline"]) func theTestersScenarioStepByStep(mode: String) async throws {
        let away = mode != "on"
        let r = Self.run("s" + mode.prefix(2))
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r)
        let c = try await ana.engine.openConversation(withAccount: ben.account)
        let (w, task) = Self.watch([ana, ben], c)
        await Self.send(ana, "first", in: c)
        try await eventually("the request arrives", seconds: 30) {
            let asked = await ben.device.probe.requests.contains { $0.id == c && $0.direction == .incoming }
            let said = Self.messages(await Self.shown(ben, c))
            return asked && said == ["first"]
        }
        await Self.send(ana, "second", in: c)
        try await eventually("held", seconds: 30) { await Self.shown(ana, c).last == "second (waits)" }
        if mode == "background" { await ana.engine.setActive(false) }
        if mode == "offline" { try await ana.engine.closeForTest() }
        try await ben.engine.accept(requestID: c)
        await Self.send(ben, "reply", in: c)
        if away {
            try await eventually("ben's reply is sent", seconds: 30) { await Self.outboxEmpty(ben) }
            try await Self.online(ana.device)
        }
        let order = try await Self.settle([ana, ben], c, count: 3, "settled (\(mode))")
        task.cancel()
        for l in await w.log { print("ORDER watch \(mode) \(l)") }
        // Offline, Ana's held words can only go once her phone is back, after Ben's reply.
        // Otherwise either may come first (the server takes them in the order they reach it).
        if mode == "offline" { #expect(order == ["first", "reply", "second"]) }
        await Self.stop([ana, ben])
    }

    // MARK: 6. Edits, reactions, unsends and lines between

    /// Edits, reactions and an unsend move nothing; a key change row (Ben sets Messages up again)
    /// stands where Ana's phone saw it and moves nothing either; the thread goes on in order.
    @Test(.enabled(if: enabled)) func editsReactionsUnsendsAndKeyRowsMoveNothing() async throws {
        let r = Self.run("e")
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r)
        let c = try await Self.chat(ana, ben)
        var ids: [String: String] = [:]
        for (who, text) in [(ana, "a1"), (ben, "b1"), (ana, "a2"), (ben, "b2"), (ana, "a3")] {
            ids[text] = await Self.send(who, text, in: c)
            try await Self.settle([ana, ben], c, count: ids.count + 1, "wrote \(text)")
        }
        let before = try await Self.settle([ana, ben], c, count: 6, "written")
        try await ana.engine.edit(messageID: ids["a2"]!, conversationID: c, text: "a2 edited")
        try await ben.engine.react(emoji: "👍", messageID: ids["a1"]!, conversationID: c)
        try await ana.engine.react(emoji: "❤️", messageID: ids["b1"]!, conversationID: c)
        try await ana.engine.unsend(messageID: ids["a3"]!, conversationID: c)
        try await eventually("ben sees the edit and the unsend", seconds: 30) {
            let b = Self.messages(await Self.shown(ben, c))
            return b.contains("a2 edited") && b.last == "<unsent>"
        }
        // Both reactions reached both phones (each on the message it was for), so the order
        // below is read after them, not before they land.
        let liked = ids["a1"], loved = ids["b1"]
        try await eventually("both phones see both reactions", seconds: 30) {
            for p in [ana, ben] {
                let items = await p.engine.messages(conversationID: c, limit: 500).items
                func has(_ emoji: String, on id: String?) -> Bool {
                    items.first { $0.id == id }?.reactions.contains { $0.emoji == emoji } == true
                }
                guard has("👍", on: liked), has("❤️", on: loved) else { return false }
            }
            return true
        }
        let changed = try await Self.settle([ana, ben], c, count: 6, "changed")
        #expect(changed == before.map { $0 == "a2" ? "a2 edited" : $0 == "a3" ? "<unsent>" : $0 })

        // Ben sets Messages up again on a new phone (Start Fresh): Ana's phone gets its row.
        let ben2 = try await Self.replaceKey(ben, r)
        let benID = try #require(ID16(uuidString: ben.account))
        try await eventually("ana sees the change", seconds: 30) {
            _ = try? await ana.engine.refreshDevices(benID)
            return await Self.shown(ana, c).contains("<key>")
        }
        let withRow = await Self.shown(ana, c)
        #expect(withRow.last == "<key>", "\(withRow)")
        await ana.engine.acceptKeyChange(accountID: ben.account, devicesOnly: false)
        await Self.send(ana, "after the change", in: c)
        try await eventually("ben2 has it", seconds: 60) { Self.messages(await Self.shown(ben2, c)).contains("after the change") }
        await Self.send(ben2, "from ben's new phone", in: c)
        try await eventually("ana has it", seconds: 60) { Self.messages(await Self.shown(ana, c)).last == "from ben's new phone" }
        let a = await Self.shown(ana, c), b = await Self.shown(ben2, c)
        await Self.say("after the key change", [ana, ben2], c)
        // Ana: everything, the row where it was; Ben's new phone: the newest end of the same.
        #expect(Array(a.prefix(withRow.count)) == withRow)
        #expect(Self.messages(a) == changed + ["after the change", "from ben's new phone"])
        #expect(Array(Self.messages(a).suffix(Self.messages(b).count)) == Self.messages(b), "ana \(a), ben2 \(b)")
        await Self.pagesAgree(ana, c, "key row")
        await Self.stop([ana, ben2])
    }

    /// `phone`'s account set up again on a new phone without the account key (Start Fresh).
    private static func replaceKey(_ phone: Phone, _ run: String) async throws -> Phone {
        let skew = Skew()
        let d = try await make(skew: skew)
        try await LiveRoundTripTests.pacing { try await d.engine.signInForDevelopment(name: "tc_\(phone.name)_\(run)") }
        try await eventually("the choice", seconds: 30) { await d.probe.setupStep == .keyMissing }
        try await d.engine.replaceAccountKey()
        try await eventually("ready again", seconds: 30) { await d.probe.account.isReady }
        try await online(d)
        await phone.engine.setActive(false)
        await phone.device.probe.stop()
        return Phone(name: phone.name + "2", device: d, skew: skew, account: phone.account)
    }

    // MARK: 7. Longer than a page

    /// A request's message, 64 words held for the accept, Ben's reply that accepts, then both
    /// writing at once: more than two of the screen's pages. Every page size reads the newest
    /// end on both phones, without a gap or a repeat; then a message of Ana's on its way (her
    /// phone offline) sits at the end of her pages, the rest the same.
    @Test(.enabled(if: enabled)) func aThreadLongerThanAPage() async throws {
        let r = Self.run("p")
        let ana = try await Self.person("ana", r), ben = try await Self.person("ben", r)
        let c = try await ana.engine.openConversation(withAccount: ben.account)
        await Self.send(ana, "request", in: c)
        try await eventually("the request arrives", seconds: 30) {
            let asked = await ben.device.probe.requests.contains { $0.id == c && $0.direction == .incoming }
            let said = Self.messages(await Self.shown(ben, c))
            return asked && said == ["request"]
        }
        for i in 1...64 { await Self.send(ana, String(format: "held %02d", i), in: c) }
        try await eventually("all held", seconds: 60) { await Self.shown(ana, c).filter { $0.hasSuffix("(waits)") }.count == 64 }
        await Self.send(ben, "reply", in: c)
        for i in 1...30 {
            await Self.send(ana, String(format: "ana %02d", i), in: c)
            await Self.send(ben, String(format: "ben %02d", i), in: c)
        }
        // One phone's outbox sends one message at a time: 94 of Ana's take a while on a loaded Mac.
        let order = try await Self.settle([ana, ben], c, count: 126, "long", seconds: 600)
        #expect(Set(order).count == 126)
        #expect(order.filter { $0.hasPrefix("held") } == (1...64).map { String(format: "held %02d", $0) })
        await Self.pagesAgree(ana, c, "long")
        await Self.pagesAgree(ben, c, "long")
        let pageSize = await MessagesThread.pageSize
        for limit in [pageSize, 2 * pageSize] {
            let a = await Self.shown(ana, c, limit: limit), b = await Self.shown(ben, c, limit: limit)
            #expect(a == b, "limit \(limit)")
        }
        try await ana.engine.closeForTest()
        await Self.send(ana, "on its way", in: c)
        let a = await Self.shown(ana, c), b = await Self.shown(ben, c)
        #expect(a == b + ["on its way (sending)"])
        await Self.pagesAgree(ana, c, "on its way")
        await Self.stop([ana, ben])
    }
}
