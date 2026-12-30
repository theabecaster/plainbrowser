import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A group's photo (protocol §9 `group_meta`): any member sets it, the server holds only
/// ciphertext, and every member's phones end on the same picture.
@Suite(.serialized) struct GroupPhotoTests {
    let server = FakeServer()
    let clock = TestClock()
    static let base = URL(string: "https://fake.invalid")!
    let root = FileManager.default.temporaryDirectory.appending(path: "plain-group-photo-tests-\(UUID().uuidString)")

    /// For what they hold when a wait gives up.
    private final class Made: @unchecked Sendable {
        private let lock = NSLock()
        private var devices: [TestDevice] = []
        func add(_ d: TestDevice) { lock.withLock { devices.append(d) } }
        var all: [TestDevice] { lock.withLock { devices } }
    }
    private let made = Made()

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore(), shared: MessagesSharedFiles? = nil) async -> TestDevice {
        let d = await makeDevice(secrets, shared: shared)
        made.add(d)
        return d
    }

    /// Says what every phone holds when it gives up, so a photo that did not come is told from one
    /// that was refused.
    private func eventually(_ what: String, seconds: Double = 30, _ check: @Sendable () async -> Bool) async throws {
        do { try await MessagesTests.eventually(what, seconds: seconds, check) } catch {
            var held = "attachments=\(await server.attachments.count) downloads=\(await server.downloads.count)"
            for d in made.all { held += " || " + (await dump(d)) }
            print("DUMP \(what): \(held)")
            throw error
        }
    }

    private func makeDevice(_ secrets: InMemorySecretStore, shared: MessagesSharedFiles?) async -> TestDevice {
        let clock = clock
        return await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: root.appending(path: UUID().uuidString),
            sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }, now: { clock.now }, shared: shared
        )
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 30) { await d.probe.connection == .connected }
    }

    private func signUp(_ name: String, shared: MessagesSharedFiles? = nil) async throws -> TestDevice {
        let d = await device(shared: shared)
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    private func phone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await device(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("ready", seconds: 30) { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    private func group(_ ana: TestDevice, _ others: TestDevice..., name: String = "Trip") async throws -> String {
        var ids: [String] = []
        for d in others { ids.append(await d.accountID) }
        let group = try await ana.engine.createGroup(name: name, memberAccountIDs: ids)
        for d in others { try await join(d, group) }
        return group
    }

    private func join(_ d: TestDevice, _ group: String) async throws {
        try await eventually("the group arrives", seconds: 30) {
            let requested = await d.probe.requests.contains { $0.id == group }, listed = await d.probe.conversations.contains { $0.id == group }
            return requested || listed
        }
        if await d.probe.requests.contains(where: { $0.id == group }) { try await d.engine.accept(requestID: group) }
        try await eventually("the group is a conversation", seconds: 30) { await d.probe.conversations.contains { $0.id == group } }
    }

    private func photo(_ d: TestDevice, of group: String) async -> Data? {
        guard let file = await d.probe.photos[ProfilePhotos.groupKey(group)] else { return nil }
        return try? Data(contentsOf: file.url)
    }

    private func lines(_ d: TestDevice, _ group: String) async -> [String] {
        await d.engine.messages(conversationID: group, limit: 500).items.compactMap { item in
            if case .notice(.photoChanged(let removed)) = item.content { "\(item.sender.handle ?? "?") \(removed ? "removed" : "changed")" } else { nil }
        }
    }

    private func title(_ d: TestDevice, _ group: String) async -> String? {
        await d.probe.conversations.first { $0.id == group }?.title
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func reconnect(_ devices: TestDevice...) async throws {
        await server.dropStreams()
        for d in devices { try await eventually("reconnected", seconds: 30) { await d.probe.connection == .connected } }
    }

    private func dump(_ devices: TestDevice...) async -> String {
        var out = "attachments=\(await server.attachments.count)"
        for d in devices {
            let store = await d.engine.store
            let rows: [String] = (try? await store?.read { db -> [String] in
                var lines: [String] = []
                for sql in [
                    "SELECT server_id, kind, state, avatar_attachment_id, photo_pending_id, photo_seq, photo_hash IS NOT NULL AS h, photo_by, photo_repeat, photo_fresh_until FROM conversation",
                    "SELECT id, kind, state, server_id, file_name, expires_at FROM attachment", "SELECT kind, state, last_error FROM outbox",
                    "SELECT result, hex(client_id) FROM receive_failure",
                    "SELECT seq, kind, state, author_id, CAST(card_data AS TEXT) AS d FROM message ORDER BY seq",
                ] {
                    for r in try Row.fetchAll(db, sql: sql) { lines.append("\(r)") }
                }
                return lines
            }) ?? []
            out += " | conn=\(await d.probe.connection) \(rows)"
        }
        return out
    }

    // MARK: Any member, sealed

    /// Ben is no admin.
    @Test func anyMemberSetsThePhotoAndTheName() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        #expect(await ben.probe.conversations.first { $0.id == group }?.isAdmin == false)
        let jpeg = ProfilePhotoTests.photo(red: 0.8)
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        do {
            try await eventually("everyone shows the photo", seconds: 30) {
                let a = await photo(ana, of: group), b = await photo(ben, of: group), c = await photo(cy, of: group)
                return a == jpeg && b == jpeg && c == jpeg
            }
        } catch {
            print("DUMP \(await dump(ana, ben, cy))")
            throw error
        }
        let uploaded = await server.uploadedBytes
        #expect(uploaded.count == 1)
        #expect(uploaded.allSatisfy { $0 != jpeg && $0.count >= jpeg.count && $0.range(of: jpeg.prefix(64)) == nil })
        try await eventually("one line, on every phone", seconds: 30) {
            let a = await lines(ana, group), b = await lines(ben, group), c = await lines(cy, group)
            return a == ["ben changed"] && a == b && a == c
        }

        try await ben.engine.renameGroup(conversationID: group, name: "Sunday")
        try await eventually("everyone has Ben's name for it", seconds: 30) {
            let a = await title(ana, group), c = await title(cy, group)
            return a == "Sunday" && c == "Sunday"
        }
        #expect(await photo(ana, of: group) == jpeg)
        await stop(ana, ben, cy)
    }

    /// Ana's phone keeps each one's signed envelope on its line, and the report sends it as a
    /// chosen item.
    @Test func aNameAndAPhotoAreReportedByTheirOwnEnvelopes() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        try await ben.engine.renameGroup(conversationID: group, name: "A rude name")
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.3))
        let benID = await ben.accountID
        @Sendable func benLines() async -> [MessageItem] {
            await ana.engine.messages(conversationID: group, limit: 500).items.filter { item in
                guard item.sender.accountID.lowercased() == benID.lowercased() else { return false }
                switch item.content {
                case .notice(.renamed), .notice(.photoChanged): return true
                default: return false
                }
            }
        }
        try await eventually("Ana shows both of Ben's lines") { await benLines().count == 2 }
        let lines = await benLines()
        try await eventually("Ana keeps both envelopes") {
            await ana.engine.reportableNoticeIDs(in: group) == Set(lines.map(\.id))
        }
        #expect(await ben.engine.reportableNoticeIDs(in: group).isDisjoint(with: lines.map(\.id)), "never one's own")
        await server.fail("/v1/reports", times: 1)
        let sent = try await ana.engine.report(
            conversationID: group, category: 2, note: "", reportedAccountIDs: [benID], chosenMessageIDs: lines.map(\.id),
            contextMessageIDs: [], seenThroughSeq: nil
        )
        #expect(sent == false)
        let store = try #require(await ana.engine.store)
        let bytes = try #require(try await store.read { db in try Data.fetchOne(db, sql: "SELECT request FROM report_outbox") })
        let request = try Wire.decode(Wire.ReportRequest.self, from: bytes)
        #expect(request.items.count == 2 && request.items.allSatisfy { $0.role == .chosen })
        var said: [String] = []
        for item in request.items {
            guard case .groupMeta(_, let change) = try Body.parse(item.body.data) else {
                Issue.record("not a group_meta")
                continue
            }
            switch change {
            case .name(let name, nil): said.append(name)
            case .photo(_, _, nil): said.append("photo")
            default: Issue.record("not a change: \(change)")
            }
        }
        #expect(Set(said) == ["A rude name", "photo"])
        await stop(ana, ben)
    }

    /// Several changes in a row by one person are one line, the last.
    @Test func changeAndRemoveReachEveryone() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        let first = ProfilePhotoTests.photo(red: 0.1), second = ProfilePhotoTests.photo(red: 0.5), third = ProfilePhotoTests.photo(red: 0.9)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: first)
        try await eventually("the first", seconds: 30) { await photo(cy, of: group) == first }
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: second)
        try await eventually("the second", seconds: 30) {
            let a = await photo(ana, of: group), c = await photo(cy, of: group)
            return a == second && c == second
        }
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: third)
        try await eventually("the third", seconds: 30) {
            let a = await photo(ana, of: group), c = await photo(cy, of: group)
            return a == third && c == third
        }
        try await eventually("the lines", seconds: 30) {
            let a = await lines(ana, group), b = await lines(ben, group), c = await lines(cy, group)
            return a == ["ana changed", "ben changed"] && a == b && a == c
        }
        try await cy.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        try await eventually("removed everywhere", seconds: 30) {
            let a = await photo(ana, of: group), b = await photo(ben, of: group), c = await photo(cy, of: group)
            return a == nil && b == nil && c == nil
        }
        try await eventually("the remove line", seconds: 30) {
            let a = await lines(ana, group), b = await lines(ben, group)
            return a == ["ana changed", "ben changed", "cy removed"] && a == b
        }
        try await cy.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        #expect(await lines(cy, group).count == 3)
        await stop(ana, ben, cy)
    }

    // MARK: Convergence

    /// The later one in the server's order wins, whoever saw which first.
    @Test func changesAtTheSameMomentConverge() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        let red = ProfilePhotoTests.photo(red: 0.9), blue = ProfilePhotoTests.photo(red: 0.1, blue: 0.9)
        async let a: Bool = ana.engine.setGroupPhoto(conversationID: group, jpeg: red)
        async let b: Bool = ben.engine.setGroupPhoto(conversationID: group, jpeg: blue)
        _ = try await (a, b)
        do {
            try await eventually("everyone ends on one photo", seconds: 30) {
                let a = await photo(ana, of: group), b = await photo(ben, of: group), c = await photo(cy, of: group)
                let la = await lines(ana, group), lb = await lines(ben, group), lc = await lines(cy, group)
                return a != nil && a == b && a == c && la.count == 2 && la == lb && la == lc
            }
        } catch {
            print("DUMP \(await dump(ana, ben, cy))")
            throw error
        }
        let winner = await photo(cy, of: group)
        #expect(await lines(cy, group).last == (winner == red ? "ana changed" : "ben changed"))

        async let n: Bool = ana.engine.renameGroup(conversationID: group, name: "Both")
        async let p: Bool = ben.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.5, green: 0.9))
        _ = try await (n, p)
        try await eventually("both stand", seconds: 30) {
            let ta = await title(ana, group), tb = await title(ben, group), tc = await title(cy, group)
            let a = await photo(ana, of: group), b = await photo(ben, of: group), c = await photo(cy, of: group)
            return ta == "Both" && tb == "Both" && tc == "Both" && a != winner && a == b && a == c
        }
        await stop(ana, ben, cy)
    }

    /// Ana sets a photo, Ben another, and Ana removes it and sets a third.
    @Test func aPhoneThatWasAwayCatchesUp() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        await cy.engine.setActive(false)
        let last = ProfilePhotoTests.photo(red: 0.3, green: 0.8)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.9))
        try await eventually("ben has the first", seconds: 30) { await photo(ben, of: group) != nil }
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.6))
        try await eventually("ana has the second", seconds: 30) { await lines(ana, group).count == 2 }
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: last)
        try await eventually("ben has the last", seconds: 30) { await photo(ben, of: group) == last }
        try await online(cy)
        try await eventually("cy catches up", seconds: 30) { await photo(cy, of: group) == last }
        try await eventually("the same lines", seconds: 30) {
            let a = await lines(ana, group), c = await lines(cy, group)
            return a == ["ana changed", "ben changed", "ana changed"] && a == c
        }
        await stop(ana, ben, cy)
    }

    // MARK: Members added and removed

    /// Ana, who adds her, uploads a fresh copy from her own.
    @Test func aNewMemberGetsThePhotoAfterTheServersCopyIsGone() async throws {
        await server.useClock(clock)
        // Shortened to an hour, so the clock need not age every prekey.
        await server.setAttachmentLife(3_600)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.7, blue: 0.9)
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ana has the photo", seconds: 30) { await photo(ana, of: group) == jpeg }
        let first = try #require(await server.attachments.keys.first)

        clock.advance(2 * 3_600)
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await join(cy, group)
        do {
            try await eventually("cy has the photo", seconds: 30) { await photo(cy, of: group) == jpeg }
        } catch {
            print("DUMP \(await dump(ana, ben, cy))")
            throw error
        }
        #expect(await server.attachments[first]?.expiresAt ?? .max < clock.now)
        #expect(await photo(ana, of: group) == jpeg)
        #expect(await photo(ben, of: group) == jpeg)
        #expect(await lines(ana, group) == ["ben changed"])
        #expect(await lines(ben, group) == ["ben changed"])
        await stop(ana, ben, cy)
    }

    /// Someone she never accepted added her.
    @Test func aGroupRequestShowsThePhotoOnlyOnceAccepted() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.4)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has the photo", seconds: 30) { await photo(ben, of: group) == jpeg }
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await eventually("cy's request", seconds: 30) { await cy.probe.requests.contains { $0.id == group } }
        // Her phone knows which photo the group has, and has fetched nothing of it.
        let store = try #require(await cy.engine.store)
        try await eventually("the word is on cy's phone", seconds: 30) {
            (try? await store.read { db in try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND photo_hash IS NOT NULL", [group]) }) ?? nil != nil
        }
        await cy.engine.checkGroupPhotos()
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND state = 2 AND id IN (SELECT avatar_attachment_id FROM conversation WHERE kind = 1)") } == 0)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND avatar_attachment_id IS NOT NULL", [group]) } == 0)
        await cy.engine.publishAll()
        #expect(await photo(cy, of: group) == nil)
        try await cy.engine.accept(requestID: group)
        try await eventually("shown once accepted", seconds: 30) { await photo(cy, of: group) == jpeg }
        await stop(ana, ben, cy)
    }

    @Test func aRemovedMemberChangesNothingAndGetsNothing() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        let before = ProfilePhotoTests.photo(red: 0.2), after = ProfilePhotoTests.photo(red: 0.95)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: before)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == before }
        try await ana.engine.changeGroup(conversationID: group, change: .remove([await ben.accountID]))
        try await eventually("ben knows he is out", seconds: 30) { await ben.probe.conversations.first { $0.id == group }?.isReadOnly == true }
        await #expect(throws: MessagesError.self) { try await ben.engine.setGroupPhoto(conversationID: group, jpeg: after) }
        await #expect(throws: MessagesError.self) { try await ben.engine.setGroupPhoto(conversationID: group, jpeg: nil) }
        await #expect(throws: MessagesError.self) { try await ben.engine.renameGroup(conversationID: group, name: "Mine") }
        #expect(await photo(ana, of: group) == before)
        #expect(await photo(cy, of: group) == before)

        try await cy.engine.setGroupPhoto(conversationID: group, jpeg: after)
        try await eventually("ana has the new one", seconds: 30) { await photo(ana, of: group) == after }
        try await reconnect(ben)
        #expect(await photo(ben, of: group) == nil)
        let his = try #require(await ben.engine.store)
        #expect(try await his.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 0)
        #expect(await lines(ben, group) == [])
        await stop(ana, ben, cy)
    }

    // MARK: New phones

    /// From the account's history, while the server keeps the copy.
    @Test func aSecondPhoneOfAnAccountShowsThePhoto() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.6, green: 0.1)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let ana2 = try await phone(of: ana, name: "ana")
        let ben2 = try await phone(of: ben, name: "ben")
        do {
            try await eventually("both new phones show it", seconds: 30) {
                let a = await photo(ana2, of: group), b = await photo(ben2, of: group)
                return a == jpeg && b == jpeg
            }
        } catch {
            print("DUMP \(await dump(ana, ben, ana2, ben2))")
            throw error
        }
        let next = ProfilePhotoTests.photo(red: 0.1, green: 0.9)
        try await ana2.engine.setGroupPhoto(conversationID: group, jpeg: next)
        try await eventually("everyone has the next", seconds: 30) {
            let a = await photo(ana, of: group), b = await photo(ben, of: group), c = await photo(ben2, of: group)
            return a == next && b == next && c == next
        }
        await stop(ana, ben, ana2, ben2)
    }

    /// The members who hold the photo send it again from their own copy.
    @Test func aRestoredPhoneGetsThePhotoAfterTheServersCopyIsGone() async throws {
        await server.useClock(clock)
        await server.setAttachmentLife(3_600)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.35, blue: 0.7)
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ana has it", seconds: 30) { await photo(ana, of: group) == jpeg }
        clock.advance(2 * 3_600)
        #expect(await server.attachments.values.allSatisfy { ($0.expiresAt ?? .max) < clock.now })

        let ben2 = try await phone(of: ben, name: "ben")
        do {
            try await eventually("ben's new phone shows it", seconds: 30) { await photo(ben2, of: group) == jpeg }
        } catch {
            print("DUMP \(await dump(ana, ben, ben2))")
            throw error
        }
        await ben.engine.setActive(false)
        clock.advance(2 * 3_600)
        let ana2 = try await phone(of: ana, name: "ana")
        try await eventually("ana's new phone shows it", seconds: 30) { await photo(ana2, of: group) == jpeg }
        #expect(await lines(ana, group) == ["ben changed"])
        await stop(ana, ben, ben2, ana2)
    }

    /// Sent at a connect, at most every few hours, so a phone restored later still finds it.
    @Test func thePhotoIsSentAgainBeforeItExpires() async throws {
        await server.useClock(clock)
        // Two days: inside the 7-day margin from the start.
        await server.setAttachmentLife(2 * 86_400)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.3)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let uploads = await server.attachments.count
        clock.advance(7 * 3_600)
        try await reconnect(ana, ben)
        try await eventually("a fresh copy went up", seconds: 30) { await server.attachments.count > uploads }
        try await eventually("ben keeps the photo", seconds: 30) { await photo(ben, of: group) == jpeg }
        #expect(await lines(ben, group) == ["ana changed"])
        await stop(ana, ben)
    }

    // MARK: A ref that lies, and the extensions

    /// The attachment is another picture than the hash it names. Showing the earlier photo instead
    /// would differ from a phone that never had it.
    @Test func final3_aPhotoThatFailsForGoodLeavesNoPhotoOnEveryPhone() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let honest = ProfilePhotoTests.photo(red: 0.2), other = ProfilePhotoTests.photo(red: 0.8)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: honest)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == honest }
        let conversation = try #require(ID16(uuidString: group))
        let uploaded = try await ana.engine.uploadSealed(other, conversation: conversation, kind: .image)
        let chain = try #require(await ana.engine.chain(of: conversation))
        let lie = Crypto.sha256(Data("not the picture".utf8))
        let store = try #require(await ana.engine.store)
        let now = clock.now
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            let content = OutboxContent(
                body: BodyEncoder.groupPhoto(commit: chain.sendState.hash, ref: uploaded.ref(w: 320, h: 320), hash: lie),
                envelopeClass: EnvelopeClass.control.rawValue, audience: .members
            )
            try MessagesEngine.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
        }
        await ana.engine.wakeOutbox()
        let benStore = try #require(await ben.engine.store)
        try await eventually("ben dropped it", seconds: 30) {
            (try? await benStore.read { db in try db.int("SELECT 1 FROM attachment WHERE kind = 3 AND state = 3") }) ?? nil != nil
        }
        try await eventually("ben shows none", seconds: 30) { await photo(ben, of: group) == nil }
        try await eventually("ana shows none", seconds: 30) { await photo(ana, of: group) == nil }
        #expect(try await benStore.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND avatar_attachment_id IS NOT NULL", [group]) } == 0)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: honest)
        try await eventually("ben has a photo again", seconds: 30) { await photo(ben, of: group) == honest }
        try await say(ben, group, try made(5, expires: 1), seq: 9_000, of: nil)
        await ben.engine.publishAll()
        try await eventually("ben shows none again", seconds: 30) { await photo(ben, of: group) == nil }
        await stop(ana, ben)
    }

    // MARK: Repeats, asking, deleting

    /// Past the engine's own rules.
    private func post(_ d: TestDevice, _ group: String, ref: Data?, hash: Bytes32?, of: UInt64?) async throws {
        let conversation = try #require(ID16(uuidString: group))
        let chain = try #require(await d.engine.chain(of: conversation))
        let store = try #require(await d.engine.store)
        let now = clock.now
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            let content = OutboxContent(
                body: BodyEncoder.groupPhoto(commit: chain.sendState.hash, ref: ref, hash: hash, of: of), envelopeClass: EnvelopeClass.control.rawValue,
                audience: .members
            )
            try MessagesEngine.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
        }
        await d.engine.wakeOutbox()
    }

    private func photoSeq(_ d: TestDevice, _ group: String) async throws -> UInt64 {
        let store = try #require(await d.engine.store)
        return UInt64(try await store.read { db in try db.int("SELECT photo_seq FROM conversation WHERE server_id = ?", [group]) } ?? 0)
    }

    /// Not for those who saw the removal, and not for Cy, added after it.
    @Test func aRepeatThatComesLateUndoesNothing() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.3, green: 0.6)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let set = try await photoSeq(ana, group)
        let conversation = try #require(ID16(uuidString: group))
        let again = try await ana.engine.uploadSealed(jpeg, conversation: conversation, kind: .image)
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        try await eventually("removed for ana", seconds: 30) { await photo(ana, of: group) == nil }
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await join(cy, group)
        try await post(ana, group, ref: again.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: set)
        // Once this name is here, the repeat before it was applied.
        try await ana.engine.renameGroup(conversationID: group, name: "After")
        try await eventually("the name after the repeat", seconds: 30) {
            let b = await title(ben, group), c = await title(cy, group)
            return b == "After" && c == "After"
        }
        var stores: [SessionStore] = []
        for d in [ana, ben, cy] { stores.append(try #require(await d.engine.store)) }
        let all = stores
        try await eventually("no photo to fetch anywhere", seconds: 30) {
            for store in all {
                let busy = (try? await store.read { db in
                    try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND (photo_pending_id IS NOT NULL OR photo_hash IS NOT NULL)", [group]) ?? 1
                }) ?? 1
                if busy != 0 { return false }
            }
            return true
        }
        #expect(await photo(ana, of: group) == nil)
        #expect(await photo(ben, of: group) == nil)
        #expect(await photo(cy, of: group) == nil)
        #expect(await lines(ana, group) == ["ana changed", "ben removed"])
        #expect(await lines(ben, group) == ["ana changed", "ben removed"])
        await stop(ana, ben, cy)
    }

    /// Final review, Neon 2. A repeat's `of` is a claim nobody can check. Ben's phone, made to
    /// lie, says "again" a photo nobody set, as newer than everything. The rule is one order
    /// for every phone, so the lie can't split the group: the phones that saw the real changes
    /// and Cy, who came later, all end on the same word. (That a member can change the photo
    /// this way without a line is the known limit: he may change it anyway.)
    @Test func neon2_aMadeUpRepeatLeavesEveryoneOnOnePhoto() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.5, green: 0.2), planted = ProfilePhotoTests.photo(red: 0.1, blue: 0.9)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await join(cy, group)
        try await eventually("cy has it", seconds: 30) { await photo(cy, of: group) == jpeg }
        let conversation = try #require(ID16(uuidString: group))
        let uploaded = try await ben.engine.uploadSealed(planted, conversation: conversation, kind: .image)
        try await post(ben, group, ref: uploaded.ref(w: 320, h: 320), hash: Crypto.sha256(planted), of: 1_000_000)
        try await eventually("everyone ends on the same photo", seconds: 30) {
            let a = await photo(ana, of: group), b = await photo(ben, of: group), c = await photo(cy, of: group)
            return a == planted && b == planted && c == planted
        }
        let a = try await photoSeq(ana, group), b = try await photoSeq(ben, group), c = try await photoSeq(cy, group)
        #expect(a == b && b == c)
        let old = try await ana.engine.uploadSealed(jpeg, conversation: conversation, kind: .image)
        try await post(ana, group, ref: old.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: 1)
        try await ana.engine.renameGroup(conversationID: group, name: "After")
        try await eventually("the name after it", seconds: 30) {
            let b = await title(ben, group), c = await title(cy, group)
            return b == "After" && c == "After"
        }
        #expect(await photo(ana, of: group) == planted)
        #expect(await photo(ben, of: group) == planted)
        #expect(await photo(cy, of: group) == planted)
        // The made-up repeat made no line.
        #expect(await lines(ana, group) == ["ana changed"])
        await stop(ana, ben, cy)
    }

    /// Nor does anything wait to be sent later.
    @Test func aChangeThatCannotReachTheGroupChangesNothing() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.45)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        #expect(await photo(ana, of: group) == jpeg)

        await ana.engine.setActive(false)
        try await eventually("ana is offline", seconds: 30) { await ana.probe.connection != .connected }
        await #expect(throws: MessagesError.offline) { try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.9)) }
        await #expect(throws: MessagesError.offline) { try await ana.engine.setGroupPhoto(conversationID: group, jpeg: nil) }
        #expect(await photo(ana, of: group) == jpeg)
        let store = try #require(await ana.engine.store)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM outbox") } == 0)

        try await online(ana)
        try await ana.engine.renameGroup(conversationID: group, name: "Back")
        try await eventually("ben has the name", seconds: 30) { await title(ben, group) == "Back" }
        #expect(await photo(ben, of: group) == jpeg)
        #expect(await lines(ben, group) == ["ana changed"])
        await stop(ana, ben)
    }

    @Test func deletingTheChatDropsItsPhoto() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.75, blue: 0.3)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        try await ben.engine.deleteConversation(conversationID: group)
        let store = try #require(await ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 0)
        await ben.engine.publishAll()
        #expect(await photo(ben, of: group) == nil)

        // No photo comes with it: the group has one again at the next change or fresh copy.
        _ = await ana.send("still here?", in: group)
        try await eventually("the group is back", seconds: 30) { await ben.probe.conversations.contains { $0.id == group } }
        #expect(await photo(ben, of: group) == nil)
        let next = ProfilePhotoTests.photo(red: 0.2, blue: 0.9)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: next)
        try await eventually("the next photo shows", seconds: 30) { await photo(ben, of: group) == next }
        await stop(ana, ben)
    }

    /// The key of the server's copy goes too.
    @Test func deletingTheChatOnOnePhoneDropsThePhotoOnTheOther() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.35, blue: 0.8)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let ben2 = try await phone(of: ben, name: "ben")
        try await eventually("ben's other phone has it", seconds: 30) { await photo(ben2, of: group) == jpeg }
        try await ben.engine.deleteConversation(conversationID: group)
        let store = try #require(await ben2.engine.store)
        try await eventually("gone on the other phone", seconds: 30) {
            let rows = try? await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") }
            let word = try? await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE photo_seq != 0 OR avatar_attachment_id IS NOT NULL") }
            return rows == 0 && word == 0
        }
        await stop(ana, ben, ben2)
    }

    // MARK: The final review's cases (2026-12-09), one test for each numbered finding

    private func made(_ seed: UInt8, expires: UInt64? = nil) throws -> (ref: AttachmentRef, hash: Bytes32) {
        let hash = Crypto.sha256(Data([seed]))
        let up = MessagesEngine.Uploaded(id: .random(), key: Crypto.random32(), sha256: Crypto.sha256(Data([seed, seed])), sealedSize: 4_000, expiresAt: expires ?? clock.now + 10 * 86_400_000)
        let body = BodyEncoder.groupPhoto(commit: hash, ref: up.ref(w: 320, h: 320), hash: hash)
        guard case .groupMeta(_, .photo(let ref, _, _)) = try Body.parse(body) else { throw MessagesError.notAllowed }
        return (ref, hash)
    }

    private func say(_ d: TestDevice, _ group: String, _ photo: (ref: AttachmentRef, hash: Bytes32)?, seq: UInt64, of: UInt64?) async throws {
        let store = try #require(await d.engine.store)
        let now = clock.now
        try await store.write { db in
            let row = try #require(try db.int("SELECT id FROM conversation WHERE server_id = ?", [group]))
            let author = try #require(try db.int("SELECT id FROM contact LIMIT 1"))
            _ = try MessagesEngine.applyGroupPhoto(photo, conversation: row, by: author, seq: seq, of: of, now: now, in: db)
        }
    }

    private func word(_ d: TestDevice, _ group: String) async throws -> String {
        let store = try #require(await d.engine.store)
        return try await store.read { db in
            let r = try #require(try Row.fetchOne(db, sql: "SELECT photo_seq, photo_hash FROM conversation WHERE server_id = ?", arguments: [group]))
            return "\(r["photo_seq"] as Int64):\((r["photo_hash"] as Data?)?.prefix(4).map { String($0) }.joined(separator: ".") ?? "none")"
        }
    }

    /// Two phones with no word get the repeats of X (set at 100) and Y (set at 200) in opposite
    /// orders: both end on Y.
    @Test func codex1_repeatsInOppositeOrdersEndOnTheSamePhoto() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let x = try made(1), y = try made(2)
        try await say(ana, group, x, seq: 301, of: 100)
        try await say(ana, group, y, seq: 302, of: 200)
        try await say(ben, group, y, seq: 302, of: 200)
        try await say(ben, group, x, seq: 301, of: 100)
        #expect(try await word(ana, group) == word(ben, group))
        #expect(try await photoSeq(ana, group) == 200)
        try await say(ana, group, nil, seq: 401, of: 250)
        try await say(ana, group, y, seq: 402, of: 200)
        try await say(ben, group, y, seq: 402, of: 200)
        try await say(ben, group, nil, seq: 401, of: 250)
        #expect(try await word(ana, group) == word(ben, group))
        #expect(try await photoSeq(ben, group) == 250)
        await stop(ana, ben)
    }

    /// P1 was set at 10 and P2 at 20. An admin who had not yet got P2 adds Dan and repeats P1; who
    /// set P2 repeats it. Dan ends on P2, in either order.
    @Test func neon1_aRepeatFromALaggingAdderGivesWayToTheNewerPhoto() async throws {
        await server.useClock(clock)
        let dan = try await signUp("dan"), eve = try await signUp("eve")
        let group = try await group(dan, eve)
        let p1 = try made(1), p2 = try made(2)
        try await say(dan, group, p1, seq: 1_022, of: 1_010)
        try await say(dan, group, p2, seq: 1_023, of: 1_020)
        #expect(try await photoSeq(dan, group) == 1_020)
        try await say(eve, group, p1, seq: 1_010, of: nil)
        try await say(eve, group, p2, seq: 1_020, of: nil)
        try await say(eve, group, p1, seq: 1_022, of: 1_010)
        try await say(eve, group, p2, seq: 1_023, of: 1_020)
        #expect(try await word(dan, group) == word(eve, group))
        await stop(dan, eve)
    }

    /// A repeat is never ordered above its own envelope, and two pictures at one order still end
    /// the same everywhere.
    @Test func aLieAboutTheOrderStillConverges() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let x = try made(1), y = try made(2)
        try await say(ana, group, x, seq: 2_000, of: nil)
        try await say(ana, group, y, seq: 2_005, of: 2_000)
        try await say(ben, group, y, seq: 2_005, of: 2_000)
        try await say(ben, group, x, seq: 2_000, of: nil)
        #expect(try await word(ana, group) == word(ben, group))
        try await say(ana, group, x, seq: 2_010, of: 9_999_999)
        #expect(try await photoSeq(ana, group) == 2_010)
        await stop(ana, ben)
    }

    /// The bad ref says it lasts for ever: it is not believed past 31 days, the refusal marks it
    /// failed, and the honest one that comes next takes its place.
    @Test func neon3_aRefTheServerRefusesDoesNotWedgeThePhone() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.55, green: 0.35)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let store = try #require(await ben.engine.store)
        let seq = try await photoSeq(ben, group)
        try await store.write { db in
            try db.execute(sql: "UPDATE conversation SET avatar_attachment_id = NULL, photo_pending_id = NULL")
            try db.execute(sql: "DELETE FROM attachment WHERE kind = 3")
        }
        let bad = MessagesEngine.Uploaded(id: .random(), key: Crypto.random32(), sha256: Crypto.sha256(Data([9])), sealedSize: 4_000, expiresAt: clock.now + 3_650 * 86_400_000)
        try await post(ana, group, ref: bad.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: seq)
        try await eventually("the bad ref was tried and failed", seconds: 30) {
            ((try? await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND state != 0") }) ?? 0) ?? 0 >= 1
        }
        let limit = Int64(clock.now) + 32 * 86_400_000
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND expires_at > ?", [limit]) } == 0)
        let conversation = try #require(ID16(uuidString: group))
        let good = try await ana.engine.uploadSealed(jpeg, conversation: conversation, kind: .image)
        try await post(ana, group, ref: good.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: seq)
        try await eventually("ben has the picture again", seconds: 30) { await photo(ben, of: group) == jpeg }
        #expect(try await photoSeq(ben, group) == seq)
        await stop(ana, ben)
    }

    /// The chat went while the photo was going up: no file and no note of the upload stay.
    @Test func codex3_neon8_aChangeThatCouldNotBeQueuedLeavesNothing() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let store = try #require(await ben.engine.store)
        // Gone in the store, while the phone still holds the group's members in memory.
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET state = 3 WHERE server_id = ?", arguments: [group]) }
        await #expect(throws: MessagesError.self) { try await ben.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.9, green: 0.9)) }
        let folder = try #require(await ben.engine.attachmentsDirectory())
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("avatar-") }
        #expect(files.isEmpty)
        #expect(await ben.engine.groupPhotoUploads.isEmpty)
        #expect(await ben.engine.groupChangesWaiting.isEmpty)
        await stop(ana, ben)
    }

    /// Info hears "not allowed" at once, never "still on its way".
    @Test func neon8_aRefusedChangeSaysSoAndLeavesNoFile() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        await server.refuse("/v1/bundles", times: 100, status: 403, code: "not_member")
        let started = ContinuousClock().now
        await #expect(throws: MessagesError.notAllowed) { try await ben.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.8, blue: 0.8)) }
        #expect(ContinuousClock().now - started < .seconds(10))
        let folder = try #require(await ben.engine.attachmentsDirectory())
        try await eventually("the picture's file is gone", seconds: 30) {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("avatar-") }.isEmpty
        }
        #expect(await ben.engine.groupPhotoUploads.isEmpty)
        #expect(await photo(ben, of: group) == nil)
        await #expect(throws: MessagesError.notAllowed) { try await ben.engine.renameGroup(conversationID: group, name: "Mine") }
        await server.refuse("/v1/bundles", times: 0, status: 403, code: "not_member")
        await ben.engine.publishAll()
        #expect(await title(ben, group) == "Trip")
        await stop(ana, ben)
    }

    /// Near the end of the server's 30 days.
    @Test func neon7_oneFreshCopyQuietsTheOtherPhones() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.3, blue: 0.3)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let young = await server.attachments.count
        await ana.engine.checkGroupPhotos()
        await ben.engine.checkGroupPhotos()
        #expect(await server.attachments.count == young)
        // Past every phone's day, with five days left of the copy both know of.
        let left = Int64(clock.now) + 5 * 86_400_000
        for d in [ana, ben] {
            let store = try #require(await d.engine.store)
            try await store.write { db in
                try db.execute(sql: "UPDATE attachment SET expires_at = ? WHERE kind = 3", arguments: [left])
                try db.execute(sql: "UPDATE conversation SET photo_fresh_until = ?", arguments: [left])
            }
        }
        await ana.engine.checkGroupPhotos()
        try await eventually("ana uploaded a new copy", seconds: 30) { await server.attachments.count == young + 1 }
        let store = try #require(await ben.engine.store)
        let soon = Int64(clock.now) + 20 * 86_400_000
        try await eventually("ben heard of it", seconds: 30) {
            ((try? await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND photo_fresh_until > ?", [group, soon]) }) ?? 0) == 1
        }
        await ben.engine.checkGroupPhotos()
        #expect(await server.attachments.count == young + 1)
        #expect(await photo(ben, of: group) == jpeg)
        #expect(await lines(ben, group) == ["ana changed"])
        // Spread over days 16 to 23, so the phones do not all upload at once.
        let hash = Crypto.sha256(jpeg)
        var leads = Set<UInt64>()
        for _ in 0..<64 {
            let device = ID16.random()
            let lead = MessagesEngine.groupPhotoRefreshLead(device: device, photo: hash)
            #expect(lead == MessagesEngine.groupPhotoRefreshLead(device: device, photo: hash))
            #expect(lead >= 7 * 86_400_000 && lead <= 14 * 86_400_000)
            leads.insert(lead)
        }
        #expect(leads.count > 1)
        await stop(ana, ben)
    }

    /// Said by a phone that had not got the newer name.
    @Test func neon5_aNameSaidAgainNeverUndoesANewerName() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben)
        let store = try #require(await ana.engine.store)
        try await eventually("the first name has its order", seconds: 30) {
            ((try? await store.read { db in try db.int("SELECT title_seq FROM conversation WHERE server_id = ?", [group]) }) ?? 0) ?? 0 > 0
        }
        let old = UInt64(try await store.read { db in try db.int("SELECT title_seq FROM conversation WHERE server_id = ?", [group]) } ?? 0)
        #expect(try await ben.engine.renameGroup(conversationID: group, name: "New"))
        #expect(await title(ben, group) == "New")
        try await eventually("ana has the new name", seconds: 30) { await title(ana, group) == "New" }
        let conversation = try #require(ID16(uuidString: group))
        let chain = try #require(await ana.engine.chain(of: conversation))
        let now = clock.now
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            let content = OutboxContent(
                body: BodyEncoder.groupMeta(commit: chain.sendState.hash, name: "Trip", of: old), envelopeClass: EnvelopeClass.control.rawValue, audience: .members
            )
            try MessagesEngine.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
        }
        await ana.engine.wakeOutbox()
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await join(cy, group)
        try await eventually("cy has the new name", seconds: 30) { await title(cy, group) == "New" }
        #expect(await title(ana, group) == "New")
        #expect(await title(ben, group) == "New")
        let named = await ben.engine.messages(conversationID: group, limit: 500).items.filter { if case .notice(.renamed) = $0.content { true } else { false } }
        #expect(named.count <= 2)
        await stop(ana, ben, cy)
    }

    /// The debt is kept, and paid when the picture lands.
    @Test func neon6_whatIsOwedWhileThePictureComesGoesWhenItLands() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.7, green: 0.7)
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ana has it", seconds: 30) { await photo(ana, of: group) == jpeg }
        let store = try #require(await ana.engine.store)
        let pending = try await store.write { db -> Int64 in
            let id = try #require(try db.int("SELECT avatar_attachment_id FROM conversation WHERE server_id = ?", [group]))
            try db.execute(sql: "UPDATE attachment SET state = 0, file_name = NULL WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE conversation SET avatar_attachment_id = NULL, photo_pending_id = ? WHERE server_id = ?", arguments: [id, group])
            return id
        }
        let conversation = try #require(ID16(uuidString: group))
        await ana.engine.repeatGroupPhoto(conversation)
        #expect(try await store.read { db in try db.int("SELECT photo_repeat FROM conversation WHERE server_id = ?", [group]) } == 1)
        await ana.engine.fetchProfilePhoto(pending)
        try await eventually("paid once it landed", seconds: 30) {
            ((try? await store.read { db in try db.int("SELECT photo_repeat FROM conversation WHERE server_id = ? AND avatar_attachment_id IS NOT NULL", [group]) }) ?? 1) == 0
        }
        await stop(ana, ben)
    }

    @Test func neon9_leavingAGroupRemovesItsPhotoFileAtOnce() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.15, blue: 0.75))
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) != nil }
        let folder = try #require(await ben.engine.attachmentsDirectory())
        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("avatar-") }
        #expect(files.isEmpty)
        let store = try #require(await ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 0)
        await stop(ana, ben)
    }

    /// A change carries the key of the server's copy, so it must leave the log. A repeat or an ask
    /// never goes in.
    @Test func neon9_deletingAGroupForgetsItsPhotoChangesInTheHistoryLog() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben)
        try await eventually("the log is quiet", seconds: 30) { await ben.engine.flushHistory(); return true }
        let before = await server.historyCount("ben")
        let jpeg = ProfilePhotoTests.photo(red: 0.5, blue: 0.5)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        try await eventually("the change is in ben's log", seconds: 30) {
            await ben.engine.flushHistory()
            return await server.historyCount("ben") > before
        }
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await join(cy, group)
        try await eventually("cy has it", seconds: 30) { await photo(cy, of: group) == jpeg }
        #expect(MessagesEngine.isRecorded(try Body.parse(BodyEncoder.groupPhoto(commit: Crypto.sha256(jpeg), ref: nil, hash: nil, of: 4)), met: false) == false)
        #expect(MessagesEngine.isRecorded(try Body.parse(BodyEncoder.groupPhotoWanted(commit: Crypto.sha256(jpeg))), met: false) == false)
        #expect(MessagesEngine.isRecorded(try Body.parse(BodyEncoder.groupMeta(commit: Crypto.sha256(jpeg), name: "x", of: 4)), met: false) == false)
        #expect(MessagesEngine.isRecorded(try Body.parse(BodyEncoder.groupPhoto(commit: Crypto.sha256(jpeg), ref: nil, hash: nil)), met: false))
        // The photo's line names the device that said it: what forgetting goes by.
        let store = try #require(await ben.engine.store)
        #expect(try await store.read { db in
            try db.int("SELECT count(*) FROM message WHERE kind = 3 AND author_device IS NULL AND instr(CAST(card_data AS TEXT), '\"photo\":') > 0")
        } == 0)
        try await ben.engine.deleteConversation(conversationID: group)
        try await eventually("the change left ben's log", seconds: 30) {
            await ben.engine.flushHistory()
            return await server.historyCount("ben") <= before
        }
        await stop(ana, ben, cy)
    }

    // MARK: The last review round's cases

    /// The greater one stands on every phone, whichever came first.
    @Test func final_neon2_twoNamesAtOneOrderEndTheSameEverywhere() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        let store = try #require(await ana.engine.store)
        try await eventually("the name has its order", seconds: 30) {
            ((try? await store.read { db in try db.int("SELECT title_seq FROM conversation WHERE server_id = ?", [group]) }) ?? 0) ?? 0 > 0
        }
        let order = UInt64(try await store.read { db in try db.int("SELECT title_seq FROM conversation WHERE server_id = ?", [group]) } ?? 0)
        func say(_ d: TestDevice, _ name: String) async throws {
            let conversation = try #require(ID16(uuidString: group))
            let chain = try #require(await d.engine.chain(of: conversation))
            let own = try #require(await d.engine.store)
            let now = clock.now
            try await own.write { db in
                let row = try #require(try db.conversationRowID(conversation))
                let content = OutboxContent(
                    body: BodyEncoder.groupMeta(commit: chain.sendState.hash, name: name, of: order), envelopeClass: EnvelopeClass.control.rawValue,
                    audience: .members
                )
                try MessagesEngine.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
            }
            await d.engine.wakeOutbox()
        }
        try await say(ben, "Zebra")
        try await eventually("everyone has the greater name", seconds: 30) {
            let a = await title(ana, group), b = await title(ben, group), c = await title(cy, group)
            return a == "Zebra" && b == "Zebra" && c == "Zebra"
        }
        try await say(cy, "Apple")
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.6, green: 0.6))
        try await eventually("what came after it is applied", seconds: 30) {
            let b = await photo(ben, of: group), c = await photo(cy, of: group)
            return b != nil && c != nil
        }
        #expect(await title(ana, group) == "Zebra")
        #expect(await title(ben, group) == "Zebra")
        #expect(await title(cy, group) == "Zebra")
        await stop(ana, ben, cy)
    }

    // MARK: Final review 3

    /// A group's id is chosen by whoever creates it, so it may be a friend's account id: people's
    /// and groups' photos never share a key.
    @Test func final3_aGroupNeverTakesTheKeyOfAPersonsPhoto() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.9, blue: 0.1)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        #expect(await ben.probe.photos[group.lowercased()] == nil)
        #expect(ProfilePhotos.groupKey(group) != group.lowercased())
        let anaID = (await ana.accountID).lowercased()
        let store = try #require(await ben.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET server_id = ? WHERE server_id = ?", arguments: [anaID, group]) }
        await ben.engine.publishAll()
        try await eventually("the group's photo is under the group's key", seconds: 30) { await ben.probe.photos[ProfilePhotos.groupKey(anaID)] != nil }
        #expect(await ben.probe.photos[anaID] == nil)
        await stop(ana, ben)
    }

    @Test func final3_leavingForgetsTheRecordsAndTheOtherPhoneDropsThePhoto() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        await ben.engine.flushHistory()
        let jpeg = ProfilePhotoTests.photo(red: 0.45, green: 0.15)
        let before = await server.historyCount("ben")
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        try await eventually("the change is in ben's log", seconds: 30) {
            await ben.engine.flushHistory()
            return await server.historyCount("ben") > before
        }
        let ben2 = try await phone(of: ben, name: "ben")
        try await eventually("ben's other phone has it", seconds: 30) { await photo(ben2, of: group) == jpeg }
        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        try await eventually("the records left ben's log", seconds: 30) {
            await ben.engine.flushHistory()
            return await server.historyCount("ben") <= before
        }
        let other = try #require(await ben2.engine.store)
        try await eventually("the other phone dropped the photo", seconds: 30) {
            let rows = try? await other.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") }
            return rows == 0
        }
        await ben2.engine.publishAll()
        try await eventually("and shows none", seconds: 30) { await photo(ben2, of: group) == nil }
        let folder = try #require(await ben2.engine.attachmentsDirectory())
        try await eventually("its file is gone", seconds: 30) {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("avatar-") }.isEmpty
        }
        await stop(ana, ben, ben2)
    }

    /// They are ignored whole: no title, no line, no photo word, and nothing for the history log.
    @Test func final3_aDeletedChatKeepsNoNameAndIgnoresLaterNamesAndPhotos() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        try await ben.engine.deleteConversation(conversationID: group)
        let store = try #require(await ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND (title IS NOT NULL OR title_seq != 0)", [group]) } == 0)
        // The deletion's own record has gone up.
        var before = -1
        for _ in 0..<100 {
            await ben.engine.flushHistory()
            try await Task.sleep(for: .milliseconds(300))
            let count = await server.historyCount("ben")
            if count == before { break }
            before = count
        }
        let waiting = try await store.read { db in try db.int("SELECT count(*) FROM history_out") } ?? 0
        try await ana.engine.renameGroup(conversationID: group, name: "Later")
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.33, green: 0.66))
        try await eventually("cy has both", seconds: 30) {
            let t = await title(cy, group), p = await photo(cy, of: group)
            return t == "Later" && p != nil
        }
        // He is still a member, so his phone got the same envelopes.
        let conversation = try #require(ID16(uuidString: group))
        let reached = try #require(await cy.engine.chain(of: conversation)).lastRowSeq
        try await eventually("ben's queue is past them", seconds: 30) {
            (((try? await store.read { db in try db.int("SELECT ingest_seq FROM conversation WHERE server_id = ?", [group]) }) ?? 0) ?? 0) >= Int64(reached)
        }
        #expect(try await store.read { db in
            try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND (title IS NOT NULL OR title_seq != 0 OR photo_seq != 0 OR photo_hash IS NOT NULL)", [group])
        } == 0)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM message") } == 0)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 0)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM history_out") } ?? 0 == waiting)
        await ben.engine.flushHistory()
        #expect(await server.historyCount("ben") == before)
        await stop(ana, ben, cy)
    }

    // MARK: Final review 4: no asks; nothing left when a fetch ends after a delete

    private func queuedWords(_ d: TestDevice) async throws -> Int {
        let store = try #require(await d.engine.store)
        return try await store.read { db in try Data.fetchAll(db, sql: "SELECT content FROM outbox") }
            .compactMap { try? JSONDecoder().decode(OutboxContent.self, from: $0) }
            .filter { if case .groupMeta? = try? Body.parse($0.body) { true } else { false } }
            .count
    }

    /// Some builds sent them.
    @Test func final4_anIncomingWantPhotoSendsNothing() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.3, green: 0.3))
        try await eventually("all have it", seconds: 30) {
            let b = await photo(ben, of: group), c = await photo(cy, of: group)
            return b != nil && c != nil
        }
        await server.holdBundles(of: "ana", true)
        await server.holdBundles(of: "ben", true)
        let conversation = try #require(ID16(uuidString: group))
        let chain = try #require(await cy.engine.chain(of: conversation))
        let store = try #require(await cy.engine.store)
        let now = clock.now
        for _ in 0..<5 {
            try await store.write { db in
                let row = try #require(try db.conversationRowID(conversation))
                let content = OutboxContent(body: BodyEncoder.groupPhotoWanted(commit: chain.sendState.hash), envelopeClass: EnvelopeClass.control.rawValue, audience: .members)
                try MessagesEngine.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
            }
        }
        await cy.engine.wakeOutbox()
        // Once this name is here, the asks before it were taken.
        try await cy.engine.renameGroup(conversationID: group, name: "After")
        try await eventually("ana and ben are past the asks", seconds: 30) {
            let a = await title(ana, group), b = await title(ben, group)
            return a == "After" && b == "After"
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await queuedWords(ana) == 0)
        #expect(try await queuedWords(ben) == 0)
        #expect(MessagesEngine.isRecorded(try Body.parse(BodyEncoder.groupPhotoWanted(commit: chain.sendState.hash)), met: false) == false)
        await server.holdBundles(of: "ana", false)
        await server.holdBundles(of: "ben", false)
        await stop(ana, ben, cy)
    }

    @Test func final4_alternatingValidAndDeadPhotoBodiesSendNothingFromVictims() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        try await eventually("named everywhere", seconds: 30) {
            let b = await title(ben, group), c = await title(cy, group)
            return b == "Trip" && c == "Trip"
        }
        await server.holdBundles(of: "ben", true)
        await server.holdBundles(of: "cy", true)
        for round in 0..<4 {
            let jpeg = ProfilePhotoTests.photo(red: 0.1 + 0.2 * CGFloat(round), blue: 0.5)
            try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
            try await eventually("the victims show it", seconds: 30) {
                let b = await photo(ben, of: group), c = await photo(cy, of: group)
                return b == jpeg && c == jpeg
            }
            let dead = MessagesEngine.Uploaded(id: .random(), key: Crypto.random32(), sha256: Crypto.sha256(Data([UInt8(round)])), sealedSize: 4_000, expiresAt: 1)
            try await post(ana, group, ref: dead.ref(w: 320, h: 320), hash: Crypto.sha256(Data([UInt8(100 + round)])), of: nil)
            try await eventually("the victims show none", seconds: 30) {
                let b = await photo(ben, of: group), c = await photo(cy, of: group)
                return b == nil && c == nil
            }
            await ben.engine.checkGroupPhotos()
            await cy.engine.checkGroupPhotos()
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await queuedWords(ben) == 0)
        #expect(try await queuedWords(cy) == 0)
        await server.holdBundles(of: "ben", false)
        await server.holdBundles(of: "cy", false)
        await stop(ana, ben, cy)
    }

    @Test func final4_aFetchThatEndsAfterTheChatWasDeletedLeavesNothing() async throws {
        await server.useClock(clock)
        let files = MessagesSharedFiles(container: root.appending(path: "group-late"))
        let ana = try await signUp("ana")
        let ben = try await signUp("ben", shared: files)
        let group = try await group(ana, ben)
        await server.hold("/v1/attachments/", of: "ben")
        let jpeg = ProfilePhotoTests.photo(red: 0.7, blue: 0.2)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben's fetch waits", seconds: 30) { await server.waitingCount("/v1/attachments/") >= 1 }
        try await ben.engine.deleteConversation(conversationID: group)
        await server.release("/v1/attachments/")
        let store = try #require(await ben.engine.store)
        let folder = try #require(await ben.engine.attachmentsDirectory())
        let name = TrustSnapshot.avatarFileName(jpeg)
        try await eventually("the fetch ended", seconds: 30) { await ben.engine.photoFetches.isEmpty }
        try await eventually("nothing is left", seconds: 30) {
            let onDisk = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("avatar-") }
            let rows = (try? await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") }) ?? 1
            return onDisk.isEmpty && rows == 0 && files.avatar(named: name) == nil
        }
        try await Task.sleep(for: .milliseconds(400))
        #expect(files.avatar(named: name) == nil)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("avatar-") }.isEmpty)
        await stop(ana, ben)
    }

    // MARK: Final review 5: one list of what a group's name and photo leave, one place that removes it

    /// They carry the photo's key and the name.
    @Test func final5_beingOutOfTheGroupRemovesItsQueuedWordsAndTheirFile() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let conversation = try #require(ID16(uuidString: group))
        await server.holdBundles(of: "ben", true)
        let jpeg = ProfilePhotoTests.photo(red: 0.61, green: 0.27)
        let uploaded = try await ben.engine.uploadSealed(jpeg, conversation: conversation, kind: .image)
        let hash = Crypto.sha256(jpeg)
        try await post(ben, group, ref: uploaded.ref(w: 320, h: 320), hash: hash, of: nil)
        let store = try #require(await ben.engine.store)
        let chain = try #require(await ben.engine.chain(of: conversation))
        let now = clock.now
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            let content = OutboxContent(body: BodyEncoder.groupMeta(commit: chain.sendState.hash, name: "Secret"), envelopeClass: EnvelopeClass.control.rawValue, audience: .members)
            try MessagesEngine.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
        }
        // As `setGroupPhoto` writes it once its change is queued.
        let folder = try #require(await ben.engine.attachmentsDirectory())
        let file = folder.appending(path: MessagesEngine.avatarFile(hash))
        try jpeg.write(to: file)
        #expect(try await queuedWords(ben) == 2)
        try await ana.engine.changeGroup(conversationID: group, change: .remove([await ben.accountID]))
        try await eventually("ben is out", seconds: 30) { await ben.probe.conversations.first { $0.id == group }?.isReadOnly == true }
        #expect(try await queuedWords(ben) == 0)
        try await eventually("the picture's file is gone", seconds: 30) { !FileManager.default.fileExists(atPath: file.path) }
        await server.holdBundles(of: "ben", false)
        await stop(ana, ben)
    }

    /// The delete reaches up to a `seq`: what was given before it goes, what came after stands.
    @Test func final5_aDeleteFromAnotherPhoneClearsTheNameAndPhotoEvenWhenTheChatStays() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let conversation = try #require(ID16(uuidString: group))
        let jpeg = ProfilePhotoTests.photo(red: 0.12, green: 0.34)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let through = try await photoSeq(ben, group)
        _ = await ana.send("after the photo", in: group)
        let store = try #require(await ben.engine.store)
        @Sendable func kept() async -> Int64 {
            ((try? await store.read { db in try db.int("SELECT count(*) FROM message WHERE kind = 0 AND seq IS NOT NULL") }) ?? 0) ?? 0
        }
        try await eventually("ben has the message", seconds: 30) { await kept() == 1 }
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            _ = try MessagesEngine.applyClear(row, server: conversation, through: through - 1, in: db)
        }
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 1)
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            _ = try MessagesEngine.applyClear(row, server: conversation, through: through, in: db)
        }
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 0)
        #expect(try await store.read { db in
            try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND state = 0 AND title IS NULL AND title_seq = 0 AND photo_seq = 0 AND photo_hash IS NULL AND avatar_attachment_id IS NULL", [group])
        } == 1)
        await ben.engine.sweepAttachmentFiles()
        await ben.engine.publishAll()
        let folder = try #require(await ben.engine.attachmentsDirectory())
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("avatar-") }.isEmpty)
        try await eventually("no photo shows", seconds: 30) { await photo(ben, of: group) == nil }
        #expect(await kept() == 1)
        let next = ProfilePhotoTests.photo(red: 0.9, green: 0.8)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: next)
        try await eventually("the next photo shows", seconds: 30) { await photo(ben, of: group) == next }
        await stop(ana, ben)
    }

    /// It waited for a key and arrives once the chat is back. Its record is marked to leave the
    /// log.
    @Test func final5_aWordFromBeforeADeleteIsNotKeptForTheHistoryLog() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        let store = try #require(await ben.engine.store)
        await ben.engine.flushHistory()
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET cleared_seq = 1000000 WHERE server_id = ?", arguments: [group]) }
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.77, green: 0.11))
        try await ana.engine.renameGroup(conversationID: group, name: "Before")
        try await eventually("cy has both", seconds: 30) {
            let t = await title(cy, group), p = await photo(cy, of: group)
            return t == "Before" && p != nil
        }
        let conversation = try #require(ID16(uuidString: group))
        let reached = try #require(await cy.engine.chain(of: conversation)).lastRowSeq
        try await eventually("ben's queue is past them", seconds: 30) {
            (((try? await store.read { db in try db.int("SELECT ingest_seq FROM conversation WHERE server_id = ?", [group]) }) ?? 0) ?? 0) >= Int64(reached)
        }
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND (photo_seq != 0 OR photo_hash IS NOT NULL)", [group]) } == 0)
        #expect(await title(ben, group) == "Trip")
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 0)
        // The marks themselves go as soon as the log is flushed, so they are not checked here.
        await ben.engine.flushHistory()
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM history_out") } ?? 0 == 0)
        await stop(ana, ben, cy)
    }

    // MARK: Final review 6: what waits is not touched; an own photo that lost leaves no file

    /// As `holdEnvelope` writes it.
    private func hold(_ d: TestDevice, _ conversation: String, seq: Int64, queue: Int64) async throws {
        let store = try #require(await d.engine.store)
        let now = Int64(clock.now)
        try await store.write { db in
            try db.execute(
                sql: """
                    INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at)
                    VALUES (?, ?, ?, ?, ?, ?, 2, ?, ?)
                    """,
                arguments: [queue, seq, conversation, ID16.random().uuidString, ID16.random().uuidString, ID16.random().bytes, Data([1, 2, 3]), now]
            )
            try db.execute(
                sql: "INSERT INTO history_inbox (record_id, conversation_server_id, seq, record, received_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [Data([UInt8(truncatingIfNeeded: queue), 9, 9]), conversation, seq, Data([4, 5, 6]), now]
            )
        }
    }

    private func waiting(_ d: TestDevice, _ conversation: String) async throws -> Int {
        let store = try #require(await d.engine.store)
        let held = try await store.read { db in try db.int("SELECT count(*) FROM held_envelope WHERE conversation_server_id = ?", [conversation]) } ?? 0
        let inbox = try await store.read { db in try db.int("SELECT count(*) FROM history_inbox WHERE conversation_server_id = ?", [conversation]) } ?? 0
        return Int(held + inbox)
    }

    /// The chat stays, read-only, so the message must still be there to show after the Accept. The
    /// Accept itself is the trust tests' ground.
    @Test func final6_beingRemovedKeepsAMessageThatWaitsForAnAccept() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.2, blue: 0.2))
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) != nil }
        try await hold(ben, group, seq: 3, queue: 901)
        try await ana.engine.changeGroup(conversationID: group, change: .remove([await ben.accountID]))
        try await eventually("ben is out", seconds: 30) { await ben.probe.conversations.first { $0.id == group }?.isReadOnly == true }
        let store = try #require(await ben.engine.store)
        try await eventually("the photo left", seconds: 30) {
            ((try? await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") }) ?? 1) == 0
        }
        #expect(try await waiting(ben, group) == 2)
        await stop(ana, ben)
    }

    /// While the chat stays visible here, the delete clears up to its `seq` and no further. When it
    /// leaves the chat deleted here too, no name, photo or queued word stays, whatever its order.
    /// What waits for a key is not touched either way.
    @Test func final7_aDeleteFromAnotherPhoneIsBoundedWhileTheChatStaysAndCompleteWhenItGoes() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let conversation = try #require(ID16(uuidString: group))
        let first = ProfilePhotoTests.photo(red: 0.3, blue: 0.6)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: first)
        try await eventually("ben has the photo", seconds: 30) { await photo(ben, of: group) == first }
        let through = try await photoSeq(ben, group)
        try await ana.engine.renameGroup(conversationID: group, name: "Newer")
        try await eventually("ben has the newer name", seconds: 30) { await title(ben, group) == "Newer" }
        _ = await ana.send("a newer message", in: group)
        let store = try #require(await ben.engine.store)
        try await eventually("ben has the message", seconds: 30) {
            (((try? await store.read { db in try db.int("SELECT last_seq FROM conversation WHERE server_id = ?", [group]) }) ?? 0) ?? 0) > Int64(through)
        }
        await server.holdBundles(of: "ben", true)
        let jpeg = ProfilePhotoTests.photo(red: 0.8, blue: 0.1)
        let uploaded = try await ben.engine.uploadSealed(jpeg, conversation: conversation, kind: .image)
        try await post(ben, group, ref: uploaded.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: nil)
        let again = try await ben.engine.uploadSealed(first, conversation: conversation, kind: .image)
        try await post(ben, group, ref: again.ref(w: 320, h: 320), hash: Crypto.sha256(first), of: through)
        try await hold(ben, group, seq: Int64(through) + 50, queue: 902)
        #expect(try await queuedWords(ben) == 2)
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            _ = try MessagesEngine.applyClear(row, server: conversation, through: through, in: db)
        }
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND state = 2") } == 0)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND state = 0 AND title = 'Newer' AND photo_seq = 0", [group]) } == 1)
        #expect(try await queuedWords(ben) == 1)
        #expect(try await waiting(ben, group) == 2)
        // The delete reaches the chat's last message. The newer name's line is handed back, to be
        // forgotten in the history log.
        let last = try await store.read { db in try db.int("SELECT max(last_seq, ingest_seq) FROM conversation WHERE server_id = ?", [group]) } ?? 0
        let forgotten = try await store.write { db -> Int in
            let row = try #require(try db.conversationRowID(conversation))
            // As if that line sat above the delete's reach.
            try db.execute(sql: "UPDATE message SET seq = ? WHERE conversation_id = ? AND kind = 3", arguments: [last + 10, row])
            try db.execute(sql: "UPDATE conversation SET title_seq = ? WHERE id = ?", arguments: [last + 10, row])
            return try MessagesEngine.applyClear(row, server: conversation, through: UInt64(last), in: db).count
        }
        #expect(forgotten >= 1)
        #expect(try await store.read { db in try db.int("SELECT state FROM conversation WHERE server_id = ?", [group]) } == StoredConversationState.deleted.rawValue)
        #expect(try await store.read { db in
            try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND title IS NULL AND title_seq = 0 AND photo_seq = 0 AND photo_hash IS NULL", [group])
        } == 1)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM message") } == 0)
        #expect(try await queuedWords(ben) == 0)
        #expect(try await waiting(ben, group) == 2)
        await server.holdBundles(of: "ben", false)
        await stop(ana, ben)
    }

    /// A picture's file is shared by its hash: a mark for removal counts only once nothing names
    /// the file.
    @Test func final7_theSweepNeverRemovesAFileSomethingNames() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.52, green: 0.48)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let store = try #require(await ben.engine.store)
        let folder = try #require(await ben.engine.attachmentsDirectory())
        let name = MessagesEngine.avatarFile(Crypto.sha256(jpeg))
        let file = folder.appending(path: name)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: file.path)
        try await store.write { db in try db.execute(sql: "INSERT OR IGNORE INTO file_removal (name) VALUES (?)", arguments: [name]) }
        await ben.engine.sweepAttachmentFiles()
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(await photo(ben, of: group) == jpeg)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        try await eventually("removed for ben", seconds: 30) { await photo(ben, of: group) == nil }
        await ben.engine.sweepAttachmentFiles()
        try await eventually("the file is gone", seconds: 30) { !FileManager.default.fileExists(atPath: file.path) }
        await stop(ana, ben)
    }

    /// When this phone's change comes back, another word stands above it, so no row and no queued
    /// change names the file.
    @Test func final6_anOwnPhotoThatLostTheOrderLeavesNoFile() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let conversation = try #require(ID16(uuidString: group))
        await server.holdBundles(of: "ben", true)
        let mine = ProfilePhotoTests.photo(red: 0.95, green: 0.55)
        let hash = Crypto.sha256(mine)
        let uploaded = try await ben.engine.uploadSealed(mine, conversation: conversation, kind: .image)
        try await post(ben, group, ref: uploaded.ref(w: 320, h: 320), hash: hash, of: nil)
        let folder = try #require(await ben.engine.attachmentsDirectory())
        let file = folder.appending(path: MessagesEngine.avatarFile(hash))
        try mine.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: file.path)
        await ben.engine.sweepAttachmentFiles()
        #expect(FileManager.default.fileExists(atPath: file.path))
        try await say(ben, group, try made(9), seq: 1_000_000, of: nil)
        await server.holdBundles(of: "ben", false)
        await ben.engine.wakeOutbox()
        try await eventually("the file of the photo that lost is gone", seconds: 30) { !FileManager.default.fileExists(atPath: file.path) }
        #expect(try await photoSeq(ben, group) == 1_000_000)
        let pendingUpload = await ben.engine.groupPhotoUploads[uploaded.id]
        #expect(pendingUpload == nil)
        let stray = folder.appending(path: MessagesEngine.avatarFile(Crypto.sha256(Data([42]))))
        try Data([1]).write(to: stray)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: stray.path)
        await ben.engine.sweepAttachmentFiles()
        #expect(!FileManager.default.fileExists(atPath: stray.path))
        await stop(ana, ben)
    }

    // MARK: Final review 8: the sweep decides and removes in one store write

    /// The fetch stores its row between the sweep's read and its removal. The sweep's last check
    /// and its removal are one store write, behind the fetch's, so the file stays.
    @Test func final8_aSweepAndAFetchOfTheSameBytesNeverLeaveARowWithoutItsFile() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.41, green: 0.59)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let store = try #require(await ben.engine.store)
        let folder = try #require(await ben.engine.attachmentsDirectory())
        let name = MessagesEngine.avatarFile(Crypto.sha256(jpeg))
        let file = folder.appending(path: name)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND state = 2 AND file_name = ?", [name]) } == 1)
        try await store.write { db in
            try db.execute(sql: "UPDATE conversation SET avatar_attachment_id = NULL WHERE server_id = ?", arguments: [group])
            try db.execute(sql: "DELETE FROM attachment WHERE kind = 3 AND file_name = ?", arguments: [name])
        }
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM file_removal WHERE name = ?", [name]) } == 1)
        let now = Int64(clock.now)
        await ben.engine.setSweepHook {
            _ = try? await store.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO attachment (message_id, server_id, kind, direction, byte_size, sha256, key, mime, width, height, state, expires_at, updated_at, file_name)
                        VALUES (NULL, ?, 3, 0, ?, ?, ?, ?, 320, 320, 2, ?, ?, ?)
                        """,
                    arguments: [ID16.random().uuidString, 4_000, Crypto.sha256(Data([7])).raw, Crypto.random32(), "image/jpeg", now + 86_400_000, now, name]
                )
            }
        }
        await ben.engine.sweepAttachmentFiles()
        await ben.engine.setSweepHook(nil)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND state = 2 AND file_name = ?", [name]) } == 1)
        // The same for the pass over old, unmarked files.
        try await store.write { db in
            try db.execute(sql: "DELETE FROM attachment WHERE kind = 3 AND file_name = ?", arguments: [name])
            try db.execute(sql: "DELETE FROM file_removal")
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: file.path)
        await ben.engine.sweepAttachmentFiles()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await stop(ana, ben)
    }

    /// The row becomes "to fetch" again, and the picture comes back from the server's copy.
    @Test func final8_aPhotoWhoseFileIsMissingIsFetchedAgain() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.66, green: 0.22)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let folder = try #require(await ben.engine.attachmentsDirectory())
        let file = folder.appending(path: MessagesEngine.avatarFile(Crypto.sha256(jpeg)))
        let fetched = await server.downloads.values.reduce(0, +)
        try FileManager.default.removeItem(at: file)
        await ben.engine.publishAll()
        try await eventually("the picture was fetched again", seconds: 30) { await server.downloads.values.reduce(0, +) > fetched }
        try await eventually("the file is back and the photo shows", seconds: 30) {
            let shown = await photo(ben, of: group)
            return FileManager.default.fileExists(atPath: file.path) && shown == jpeg
        }
        let store = try #require(await ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND avatar_attachment_id IS NOT NULL AND photo_pending_id IS NULL", [group]) } == 1)
        await stop(ana, ben)
    }

    /// The photo is in the App Group under that name (protocol §14), for the notification and the
    /// share sheet.
    @Test func theSnapshotNamesTheGroupsPhoto() async throws {
        await server.useClock(clock)
        let files = MessagesSharedFiles(container: root.appending(path: "group"))
        let ana = try await signUp("ana")
        let ben = try await signUp("ben", shared: files)
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.2, blue: 0.6)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let name = TrustSnapshot.avatarFileName(jpeg)
        try await eventually("the snapshot names it", seconds: 30) {
            guard let session = MessagesSessionFile.read(files.session), let snapshot = files.snapshot(secrets: ben.secrets, session: session) else { return false }
            return snapshot.conversations.first { $0.id.uuidString == group }?.avatar == name
        }
        #expect(files.avatar(named: name) == jpeg)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        try await eventually("the copy is gone", seconds: 30) { files.avatar(named: name) == nil }
        await stop(ana, ben)
    }
}
