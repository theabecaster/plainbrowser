import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A group's photo (protocol §9 `group_meta`, docs/decisions.md "Messages: group photos"): any
/// member sets it, the server holds only ciphertext, and every member's phones end on the same
/// picture: after changes at the same moment, an outage, a member added later (also once the
/// server's copy is gone), a member removed, a new phone and a second phone of an account.
@Suite(.serialized) struct GroupPhotoTests {
    let server = FakeServer()
    let clock = TestClock()
    static let base = URL(string: "https://fake.invalid")!
    let root = FileManager.default.temporaryDirectory.appending(path: "plain-group-photo-tests-\(UUID().uuidString)")

    /// Every phone a test made, for what they hold when a wait gives up.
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

    /// The suite's waits say what every phone holds when they give up (a photo that did not come
    /// is told apart from one that was refused).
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

    /// Another phone of the account (the account key came through iCloud Keychain), online.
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

    /// Ana's group with the others, each of whom accepted it.
    private func group(_ ana: TestDevice, _ others: TestDevice..., name: String = "Trip") async throws -> String {
        var ids: [String] = []
        for d in others { ids.append(await d.accountID) }
        let group = try await ana.engine.createGroup(name: name, memberAccountIDs: ids)
        for d in others { try await join(d, group) }
        return group
    }

    /// `d` holds the group and has accepted it (someone it never accepted added it: a request).
    private func join(_ d: TestDevice, _ group: String) async throws {
        try await eventually("the group arrives", seconds: 30) {
            let requested = await d.probe.requests.contains { $0.id == group }, listed = await d.probe.conversations.contains { $0.id == group }
            return requested || listed
        }
        if await d.probe.requests.contains(where: { $0.id == group }) { try await d.engine.accept(requestID: group) }
        try await eventually("the group is a conversation", seconds: 30) { await d.probe.conversations.contains { $0.id == group } }
    }

    /// The photo `d` shows for the group, as bytes.
    private func photo(_ d: TestDevice, of group: String) async -> Data? {
        guard let file = await d.probe.photos[ProfilePhotos.groupKey(group)] else { return nil }
        return try? Data(contentsOf: file.url)
    }

    /// The photo lines `d` shows in the group, in order: who, and "changed" or "removed".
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

    /// Ben, a member and no admin, sets the photo and names the group: Ana and Cy see both, with
    /// one line each. The server holds only ciphertext.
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
        // Sealed: the server's copy is not the picture, and no smaller than its sealed form.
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
        // A name is not a word about the photo: it stays.
        #expect(await photo(ana, of: group) == jpeg)
        await stop(ana, ben, cy)
    }

    /// report-gaps: Ben's new name and photo for the group are Ben's own acts, so Ana can report
    /// them: her phone keeps each one's signed envelope on its line, and the report sends it as a
    /// chosen item. Ben's own phone keeps none of his own.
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
        // Ben's phone keeps Ana's naming of the group, never his own lines.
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

    /// A new photo replaces the one before on every phone; Remove takes it away. Someone changing
    /// it several times in a row is one line, the last.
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
        // Ben's two changes in a row are one line.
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
        // Removing no photo says nothing.
        try await cy.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        #expect(await lines(cy, group).count == 3)
        await stop(ana, ben, cy)
    }

    // MARK: Convergence

    /// Two members set different photos at the same moment: all three phones end on the same
    /// one (the later in the server's order), whoever saw which first.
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
        // The newest word is the last line's.
        let winner = await photo(cy, of: group)
        #expect(await lines(cy, group).last == (winner == red ? "ana changed" : "ben changed"))

        // A name and a photo changed at the same moment both stand.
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

    /// Cy is away while Ana sets a photo, Ben another, and Ana removes it and sets a third: back
    /// online, Cy ends where the others are.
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

    /// Cy is added after the server deleted the copy the group had: Ana, who adds her, uploads a
    /// fresh one from her own (Ben set the photo). Everyone keeps the photo.
    @Test func aNewMemberGetsThePhotoAfterTheServersCopyIsGone() async throws {
        await server.useClock(clock)
        // The server's 30 days, shortened to an hour so the clock need not age every prekey.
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
        // Sending it again is not changing it: no new line for those who had it.
        #expect(await lines(ana, group) == ["ben changed"])
        #expect(await lines(ben, group) == ["ben changed"])
        await stop(ana, ben, cy)
    }

    /// A request shows no group photo: Cy, added by someone she never accepted, sees it once she
    /// accepts.
    @Test func aGroupRequestShowsThePhotoOnlyOnceAccepted() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.4)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has the photo", seconds: 30) { await photo(ben, of: group) == jpeg }
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await eventually("cy's request", seconds: 30) { await cy.probe.requests.contains { $0.id == group } }
        // Her phone knows which photo the group has, and has fetched nothing of it: no
        // download, no file, nothing shown (final review, Neon minor 2).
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

    /// Ben is removed: he can't change the photo, the group's later photo never reaches him, and
    /// the others keep theirs.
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
        // Ben is out: the group's photo, with its key and file, left his phone.
        #expect(await photo(ben, of: group) == nil)
        let his = try #require(await ben.engine.store)
        #expect(try await his.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 0)
        // And the lines that said the photo and the name.
        #expect(await lines(ben, group) == [])
        await stop(ana, ben, cy)
    }

    // MARK: New phones

    /// Ana's second phone, and Ben's, come after the photo was set: both show it, from the
    /// account's history while the server keeps the copy.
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
        // A change made on the second phone reaches the first and the friend.
        let next = ProfilePhotoTests.photo(red: 0.1, green: 0.9)
        try await ana2.engine.setGroupPhoto(conversationID: group, jpeg: next)
        try await eventually("everyone has the next", seconds: 30) {
            let a = await photo(ana, of: group), b = await photo(ben, of: group), c = await photo(ben2, of: group)
            return a == next && b == next && c == next
        }
        await stop(ana, ben, ana2, ben2)
    }

    /// A phone set up after the server deleted the copy its history names (a restore, a
    /// reinstall): the photo's keepers send it again from their own, and it shows. Ana's new
    /// phone gets it from her old one or from Ben; Ben's from Ana.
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
        // Ben's first phone is gone for good; the group's photo outlives it again.
        await ben.engine.setActive(false)
        clock.advance(2 * 3_600)
        let ana2 = try await phone(of: ana, name: "ana")
        try await eventually("ana's new phone shows it", seconds: 30) { await photo(ana2, of: group) == jpeg }
        #expect(await lines(ana, group) == ["ben changed"])
        await stop(ana, ben, ben2, ana2)
    }

    /// A keeper sends the photo again before the server's copy goes (at a connect, at most every
    /// few hours), so a phone restored later still finds it. The photo and its line stay.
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

    /// Final review 3, convergence. A `group_meta` whose attachment is another picture than the
    /// hash it names is dropped, and the group then shows no photo: the one it had is not the
    /// one the newest word names, so a phone that still showed it would differ from a phone
    /// that never had it. Every phone that holds the word shows the same.
    @Test func final3_aPhotoThatFailsForGoodLeavesNoPhotoOnEveryPhone() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let honest = ProfilePhotoTests.photo(red: 0.2), other = ProfilePhotoTests.photo(red: 0.8)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: honest)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == honest }
        // Ana's phone, made to lie: a real upload of `other`, named by `honest`'s neighbour hash.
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
        // The same for a word whose ref was already gone when it came.
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: honest)
        try await eventually("ben has a photo again", seconds: 30) { await photo(ben, of: group) == honest }
        try await say(ben, group, try made(5, expires: 1), seq: 9_000, of: nil)
        await ben.engine.publishAll()
        try await eventually("ben shows none again", seconds: 30) { await photo(ben, of: group) == nil }
        await stop(ana, ben)
    }

    // MARK: Repeats, asking, deleting

    /// Posts a `group_meta` about the photo from `d`'s phone as it is given, past the engine's
    /// own rules.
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

    /// A repeat of a photo that arrives after the photo was removed undoes nothing: not for those
    /// who saw the removal, and not for Cy, added after it (whoever adds her says the newest
    /// word again, and the old repeat is ordered before it).
    @Test func aRepeatThatComesLateUndoesNothing() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.3, green: 0.6)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        let set = try await photoSeq(ana, group)
        // Ana's phone holds a repeat back (a stalled outbox): made now, posted after the removal.
        let conversation = try #require(ID16(uuidString: group))
        let again = try await ana.engine.uploadSealed(jpeg, conversation: conversation, kind: .image)
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        try await eventually("removed for ana", seconds: 30) { await photo(ana, of: group) == nil }
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await join(cy, group)
        try await post(ana, group, ref: again.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: set)
        // A name after it: once it is here, the repeat before it was applied.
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
        // An honest repeat of the photo before it, sent late, undoes nothing anywhere.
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

    /// A change that can't reach the group changes nothing on the phone that made it, and
    /// nothing waits to be sent later.
    @Test func aChangeThatCannotReachTheGroupChangesNothing() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.45)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        // The change is shown on the phone that made it when the call returns.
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

    /// Deleting the chat takes the group's photo off the phone (its row, with the key of the
    /// server's copy). The group comes back with the next message, asks, and shows it again.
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

        // A message brings the group back, with no photo: nothing asks for one. It has the
        // group's photo again with the next change (or the next fresh copy).
        _ = await ana.send("still here?", in: group)
        try await eventually("the group is back", seconds: 30) { await ben.probe.conversations.contains { $0.id == group } }
        #expect(await photo(ben, of: group) == nil)
        let next = ProfilePhotoTests.photo(red: 0.2, blue: 0.9)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: next)
        try await eventually("the next photo shows", seconds: 30) { await photo(ben, of: group) == next }
        await stop(ana, ben)
    }

    /// Deleted on one phone of an account: the photo, and the key of the server's copy, go on
    /// the account's other phone too.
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

    /// A ref no server holds, for a picture `seed` names.
    private func made(_ seed: UInt8, expires: UInt64? = nil) throws -> (ref: AttachmentRef, hash: Bytes32) {
        let hash = Crypto.sha256(Data([seed]))
        let up = MessagesEngine.Uploaded(id: .random(), key: Crypto.random32(), sha256: Crypto.sha256(Data([seed, seed])), sealedSize: 4_000, expiresAt: expires ?? clock.now + 10 * 86_400_000)
        let body = BodyEncoder.groupPhoto(commit: hash, ref: up.ref(w: 320, h: 320), hash: hash)
        guard case .groupMeta(_, .photo(let ref, _, _)) = try Body.parse(body) else { throw MessagesError.notAllowed }
        return (ref, hash)
    }

    /// Applies a word about the photo on `d`, as if it had come at `seq`.
    private func say(_ d: TestDevice, _ group: String, _ photo: (ref: AttachmentRef, hash: Bytes32)?, seq: UInt64, of: UInt64?) async throws {
        let store = try #require(await d.engine.store)
        let now = clock.now
        try await store.write { db in
            let row = try #require(try db.int("SELECT id FROM conversation WHERE server_id = ?", [group]))
            let author = try #require(try db.int("SELECT id FROM contact LIMIT 1"))
            _ = try MessagesEngine.applyGroupPhoto(photo, conversation: row, by: author, seq: seq, of: of, now: now, in: db)
        }
    }

    /// The word `d` holds: its order and the picture it names.
    private func word(_ d: TestDevice, _ group: String) async throws -> String {
        let store = try #require(await d.engine.store)
        return try await store.read { db in
            let r = try #require(try Row.fetchOne(db, sql: "SELECT photo_seq, photo_hash FROM conversation WHERE server_id = ?", arguments: [group]))
            return "\(r["photo_seq"] as Int64):\((r["photo_hash"] as Data?)?.prefix(4).map { String($0) }.joined(separator: ".") ?? "none")"
        }
    }

    /// Codex final 1. Two phones with no word get the repeats of X (set at 100) and Y (set at
    /// 200) from two ordinary members, in opposite orders: both end on Y. No change itself
    /// reaches them.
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
        // And a removal said again, against a photo said again.
        try await say(ana, group, nil, seq: 401, of: 250)
        try await say(ana, group, y, seq: 402, of: 200)
        try await say(ben, group, y, seq: 402, of: 200)
        try await say(ben, group, nil, seq: 401, of: 250)
        #expect(try await word(ana, group) == word(ben, group))
        #expect(try await photoSeq(ben, group) == 250)
        await stop(ana, ben)
    }

    /// Neon final 1. P1 was set at 10 and P2 at 20. An admin who had not yet got P2 adds Dan
    /// and repeats P1 (`of` 10, at 22); who set P2 repeats it (`of` 20, at 23). Dan ends on P2,
    /// in either order, and so does a phone that saw both changes.
    @Test func neon1_aRepeatFromALaggingAdderGivesWayToTheNewerPhoto() async throws {
        await server.useClock(clock)
        let dan = try await signUp("dan"), eve = try await signUp("eve")
        let group = try await group(dan, eve)
        let p1 = try made(1), p2 = try made(2)
        try await say(dan, group, p1, seq: 1_022, of: 1_010)
        try await say(dan, group, p2, seq: 1_023, of: 1_020)
        #expect(try await photoSeq(dan, group) == 1_020)
        // A phone that saw the changes themselves, and then the stale repeat.
        try await say(eve, group, p1, seq: 1_010, of: nil)
        try await say(eve, group, p2, seq: 1_020, of: nil)
        try await say(eve, group, p1, seq: 1_022, of: 1_010)
        try await say(eve, group, p2, seq: 1_023, of: 1_020)
        #expect(try await word(dan, group) == word(eve, group))
        await stop(dan, eve)
    }

    /// A repeat is never ordered above its own envelope, and at the same order two different
    /// pictures (only a lie about `of` makes that) still end the same on every phone.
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
        // `of` above the envelope's own `seq` counts as that `seq`.
        try await say(ana, group, x, seq: 2_010, of: 9_999_999)
        #expect(try await photoSeq(ana, group) == 2_010)
        await stop(ana, ben)
    }

    /// Neon final 3. Ben's phone misses the picture. A member answers with a ref the server
    /// will not serve, said to last for ever: it is not believed past 31 days, the refusal
    /// marks it failed, and the honest ref that comes next takes its place.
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
        // The bad ref: no such attachment, "never" expires.
        let bad = MessagesEngine.Uploaded(id: .random(), key: Crypto.random32(), sha256: Crypto.sha256(Data([9])), sealedSize: 4_000, expiresAt: clock.now + 3_650 * 86_400_000)
        try await post(ana, group, ref: bad.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: seq)
        try await eventually("the bad ref was tried and failed", seconds: 30) {
            ((try? await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND state != 0") }) ?? 0) ?? 0 >= 1
        }
        let limit = Int64(clock.now) + 32 * 86_400_000
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND expires_at > ?", [limit]) } == 0)
        // The honest one, at the same order.
        let conversation = try #require(ID16(uuidString: group))
        let good = try await ana.engine.uploadSealed(jpeg, conversation: conversation, kind: .image)
        try await post(ana, group, ref: good.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: seq)
        try await eventually("ben has the picture again", seconds: 30) { await photo(ben, of: group) == jpeg }
        #expect(try await photoSeq(ben, group) == seq)
        await stop(ana, ben)
    }

    /// Codex final 3, Neon final 8B. A change that could not be queued (the chat went while the
    /// photo was going up) leaves nothing behind: no file of the picture, no note of the upload.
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

    /// Neon final 8A. The server refuses the change: Info hears "not allowed" at once (never
    /// "still on its way"), and the picture's file is gone from the phone.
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
        // A refused name never shows either (Neon final 5A).
        await #expect(throws: MessagesError.notAllowed) { try await ben.engine.renameGroup(conversationID: group, name: "Mine") }
        await server.refuse("/v1/bundles", times: 0, status: 403, code: "not_member")
        await ben.engine.publishAll()
        #expect(await title(ben, group) == "Trip")
        await stop(ana, ben)
    }

    /// Neon final 7B. Near the end of the server's 30 days one phone uploads a new copy and
    /// tells the group; the others hear and upload nothing.
    @Test func neon7_oneFreshCopyQuietsTheOtherPhones() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.3, blue: 0.3)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben has it", seconds: 30) { await photo(ben, of: group) == jpeg }
        // Nothing is due while the copy is young.
        let young = await server.attachments.count
        await ana.engine.checkGroupPhotos()
        await ben.engine.checkGroupPhotos()
        #expect(await server.attachments.count == young)
        // As on day 25, past every phone's day: five days are left of the copy both know of.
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
        // Each phone has a day of its own for a picture, the same every time, in 16...23.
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

    /// Neon final 5. A rename shows on the phone that made it once the group has it, and a name
    /// said again late (by a phone that had not got the newer name) never undoes the newer one.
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
        // On Ben's phone when the call returns: it came back from the server.
        #expect(await title(ben, group) == "New")
        try await eventually("ana has the new name", seconds: 30) { await title(ana, group) == "New" }
        // Ana's phone, as one that had not got it: it says the old name again, as old.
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
        // Cy is added after: the add says the name again with its order, and she gets the newest.
        try await ana.engine.changeGroup(conversationID: group, change: .add([await cy.accountID]))
        try await join(cy, group)
        try await eventually("cy has the new name", seconds: 30) { await title(cy, group) == "New" }
        #expect(await title(ana, group) == "New")
        #expect(await title(ben, group) == "New")
        // Saying a name again is no line.
        let named = await ben.engine.messages(conversationID: group, limit: 500).items.filter { if case .notice(.renamed) = $0.content { true } else { false } }
        #expect(named.count <= 2)
        await stop(ana, ben, cy)
    }

    /// Neon final 6. The group is owed the photo while its picture is still coming to this
    /// phone: the debt is kept, and paid when the picture lands.
    @Test func neon6_whatIsOwedWhileThePictureComesGoesWhenItLands() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let jpeg = ProfilePhotoTests.photo(red: 0.7, green: 0.7)
        try await ben.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ana has it", seconds: 30) { await photo(ana, of: group) == jpeg }
        // Ana's phone, as while the picture was still coming.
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

    /// Neon final 9A. Leaving a group takes its photo's file off the phone at once.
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

    /// Neon final 9C. A change to the photo carries the key of the server's copy, and it is in
    /// the account's history log. Deleting the chat forgets it there like any message; and a
    /// repeat or an ask never went into the log at all.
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
        // A repeat (Cy is added) and an ask add nothing to it.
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

    /// Last round, Neon 2 and Codex 1. Two names said "again" for the same order (only a false
    /// `of` makes that): the greater one stands on every phone, whichever came first.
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
        // A lesser one for the same order, later: nothing changes anywhere.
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

    /// Final review 3, spoofing. A group's id is chosen by whoever creates it. A group whose
    /// id is a friend's account id does not put its photo in that friend's place: people's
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
        // Ben's phone, as if the group had been made with Ana's account id as its own.
        let anaID = (await ana.accountID).lowercased()
        let store = try #require(await ben.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET server_id = ? WHERE server_id = ?", arguments: [anaID, group]) }
        await ben.engine.publishAll()
        try await eventually("the group's photo is under the group's key", seconds: 30) { await ben.probe.photos[ProfilePhotos.groupKey(anaID)] != nil }
        // Where Ana's own photo would be, there is nothing of the group.
        #expect(await ben.probe.photos[anaID] == nil)
        await stop(ana, ben)
    }

    /// Final review 3, leftovers (a). Leaving a group forgets its records in the account's
    /// history log as deleting does, and the account's other phone drops the photo, its key
    /// and its file when the leave reaches it.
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

    /// Final review 3, leftovers (b), and Codex 2. A deleted chat keeps no name on disk, and a
    /// name or photo given later is ignored whole: no title, no line, no photo word, and
    /// nothing for the history log.
    @Test func final3_aDeletedChatKeepsNoNameAndIgnoresLaterNamesAndPhotos() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        try await ben.engine.deleteConversation(conversationID: group)
        let store = try #require(await ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND (title IS NOT NULL OR title_seq != 0)", [group]) } == 0)
        // The log at rest (the deletion's own record has gone up).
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
        // Ben's phone got the same envelopes (he is still a member) and kept nothing of them.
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

    /// The group_meta bodies about the photo or the name still waiting in `d`'s outbox.
    private func queuedWords(_ d: TestDevice) async throws -> Int {
        let store = try #require(await d.engine.store)
        return try await store.read { db in try Data.fetchAll(db, sql: "SELECT content FROM outbox") }
            .compactMap { try? JSONDecoder().decode(OutboxContent.self, from: $0) }
            .filter { if case .groupMeta? = try? Body.parse($0.body) { true } else { false } }
            .count
    }

    /// Final review 4. An incoming `want_photo` (a build of one day sent them) is read and
    /// ignored: nobody answers, with a photo or a name, and it is not kept for the history log.
    @Test func final4_anIncomingWantPhotoSendsNothing() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.3, green: 0.3))
        try await eventually("all have it", seconds: 30) {
            let b = await photo(ben, of: group), c = await photo(cy, of: group)
            return b != nil && c != nil
        }
        // What Ana and Ben would send stays in their outboxes, to be counted.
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
        // A name after them: once it is here, the asks before it were taken.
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

    /// Final review 4. One member alternates photos that work with photos whose ref is dead:
    /// the others send nothing because of it. No ask, no answer, no repeat.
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

    /// Final review 4. A photo's fetch that ends after its chat was deleted leaves nothing: no
    /// file in Attachments, no copy in the App Group, no row.
    @Test func final4_aFetchThatEndsAfterTheChatWasDeletedLeavesNothing() async throws {
        await server.useClock(clock)
        let files = MessagesSharedFiles(container: root.appending(path: "group-late"))
        let ana = try await signUp("ana")
        let ben = try await signUp("ben", shared: files)
        let group = try await group(ana, ben)
        // Ben's download waits at the server's door.
        await server.hold("/v1/attachments/", of: "ben")
        let jpeg = ProfilePhotoTests.photo(red: 0.7, blue: 0.2)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: jpeg)
        try await eventually("ben's fetch waits", seconds: 30) { await server.waitingCount("/v1/attachments/") >= 1 }
        try await ben.engine.deleteConversation(conversationID: group)
        await server.release("/v1/attachments/")
        let store = try #require(await ben.engine.store)
        let folder = try #require(await ben.engine.attachmentsDirectory())
        let name = TrustSnapshot.avatarFileName(jpeg)
        // The fetch has ended (nothing of it is under way), and left nothing.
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

    /// Final review 5 (1). A photo change and a name still in the outbox carry the photo's key
    /// and the name. When this account is out of the group they go with everything else, and
    /// so does the picture's file written for the change.
    @Test func final5_beingOutOfTheGroupRemovesItsQueuedWordsAndTheirFile() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await group(ana, ben)
        let conversation = try #require(ID16(uuidString: group))
        // What Ben says stays in his outbox.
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
        // The picture's file, as `setGroupPhoto` writes it once its change is queued.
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

    /// Final review 5 (2). The account deleted the chat on another phone, up to a `seq`. A
    /// message newer than that keeps the chat here, but not the name and photo given before
    /// it: the photo's row and key, its file and the name go. Given after it, they stand.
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
        // A delete that reaches below the photo's order leaves it.
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            _ = try MessagesEngine.applyClear(row, server: conversation, through: through - 1, in: db)
        }
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3") } == 1)
        // The delete made on the other phone, up to the photo.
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
        // The chat and the newer message are still there.
        #expect(await kept() == 1)
        // A photo given after the delete stands.
        let next = ProfilePhotoTests.photo(red: 0.9, green: 0.8)
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: next)
        try await eventually("the next photo shows", seconds: 30) { await photo(ben, of: group) == next }
        await stop(ana, ben)
    }

    /// Final review 5 (4). A name or photo from before a delete that only arrives after the
    /// chat is back (it waited for a key) is not applied and not kept for the history log;
    /// its record is marked to leave the log.
    @Test func final5_aWordFromBeforeADeleteIsNotKeptForTheHistoryLog() async throws {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben"), cy = try await signUp("cy")
        let group = try await group(ana, ben, cy)
        let store = try #require(await ben.engine.store)
        await ben.engine.flushHistory()
        // Ben's phone, as after a delete that reached far past now, with the chat back.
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
        // Nothing of them waits to go up to the log. (That their records are marked to leave it
        // is not checked here: the marks go as soon as the log is flushed.)
        await ben.engine.flushHistory()
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM history_out") } ?? 0 == 0)
        await stop(ana, ben, cy)
    }

    // MARK: Final review 6: what waits is not touched; an own photo that lost leaves no file

    /// A message of `conversation` that waits, opened, for a key (a row as `holdEnvelope` writes it).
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

    /// Final review 6 (1a). Ben is removed from the group while a member's earlier message
    /// waits, opened, for a key Accept. The chat stays, read-only, with its history: what
    /// waits is not touched, so the message is still there to show after the Accept. (The
    /// Accept itself is the trust tests' ground; this checks that removal leaves the row.)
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

    /// Final review 6 (1b) and 7 (2, 3). A delete made on another phone, while the chat stays
    /// visible here (a newer message), clears up to its `seq` and no further: a newer name, a
    /// newer message that waits and this phone's own unsent change are kept; a queued repeat
    /// of a word at or below it goes. When the delete leaves the chat deleted here too, the
    /// chat keeps no name or photo at all, whatever their order, and none of this phone's
    /// queued words; what waits for a key is still not touched.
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
        // In Ben's outbox: his own newer change, and a repeat of the photo the delete covers.
        await server.holdBundles(of: "ben", true)
        let jpeg = ProfilePhotoTests.photo(red: 0.8, blue: 0.1)
        let uploaded = try await ben.engine.uploadSealed(jpeg, conversation: conversation, kind: .image)
        try await post(ben, group, ref: uploaded.ref(w: 320, h: 320), hash: Crypto.sha256(jpeg), of: nil)
        let again = try await ben.engine.uploadSealed(first, conversation: conversation, kind: .image)
        try await post(ben, group, ref: again.ref(w: 320, h: 320), hash: Crypto.sha256(first), of: through)
        try await hold(ben, group, seq: Int64(through) + 50, queue: 902)
        #expect(try await queuedWords(ben) == 2)
        // The delete, up to the photo; the chat stays (the newer message).
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            _ = try MessagesEngine.applyClear(row, server: conversation, through: through, in: db)
        }
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND state = 2") } == 0)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM conversation WHERE server_id = ? AND state = 0 AND title = 'Newer' AND photo_seq = 0", [group]) } == 1)
        // The repeat of the cleared photo left the outbox; the unsent change stays.
        #expect(try await queuedWords(ben) == 1)
        #expect(try await waiting(ben, group) == 2)
        // A delete that reaches the chat's last message leaves it deleted here: no name, no
        // photo word, none of this phone's queued words; the newer name's line is handed
        // back to be forgotten in the history log.
        let last = try await store.read { db in try db.int("SELECT max(last_seq, ingest_seq) FROM conversation WHERE server_id = ?", [group]) } ?? 0
        let forgotten = try await store.write { db -> Int in
            let row = try #require(try db.conversationRowID(conversation))
            // As if the newer name's line sat above the delete's reach.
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

    /// Final review 7 (1). A picture's file is shared by its hash. One that a row names is
    /// never swept, however old and even when it was marked for removal (a group that showed
    /// the same picture left it); the mark is honoured only once nothing names the file.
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
        // Nothing names it any more: now it goes.
        try await ana.engine.setGroupPhoto(conversationID: group, jpeg: nil)
        try await eventually("removed for ben", seconds: 30) { await photo(ben, of: group) == nil }
        await ben.engine.sweepAttachmentFiles()
        try await eventually("the file is gone", seconds: 30) { !FileManager.default.fileExists(atPath: file.path) }
        await stop(ana, ben)
    }

    /// Final review 6 (2). This phone set a photo (its picture's file is written, its change
    /// queued), and when the change comes back it is not the group's word: another one stands
    /// above it. The file has no row and no queued change to name it: it goes, with the note
    /// of the upload.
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
        // While its change waits, the sweep leaves the file, however old it is.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: file.path)
        await ben.engine.sweepAttachmentFiles()
        #expect(FileManager.default.fileExists(atPath: file.path))
        // Another word takes a higher order before Ben's change is back.
        try await say(ben, group, try made(9), seq: 1_000_000, of: nil)
        await server.holdBundles(of: "ben", false)
        await ben.engine.wakeOutbox()
        try await eventually("the file of the photo that lost is gone", seconds: 30) { !FileManager.default.fileExists(atPath: file.path) }
        #expect(try await photoSeq(ben, group) == 1_000_000)
        let pendingUpload = await ben.engine.groupPhotoUploads[uploaded.id]
        #expect(pendingUpload == nil)
        // And any picture file no row and no queued change names goes at a sweep once it is old.
        let stray = folder.appending(path: MessagesEngine.avatarFile(Crypto.sha256(Data([42]))))
        try Data([1]).write(to: stray)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: stray.path)
        await ben.engine.sweepAttachmentFiles()
        #expect(!FileManager.default.fileExists(atPath: stray.path))
        await stop(ana, ben)
    }

    // MARK: Final review 8: the sweep decides and removes in one store write

    /// Final review 8. A picture's file is shared by its hash. The sweep finds a file nothing
    /// names; before it removes it, a fetch of the same bytes stores a row that names it
    /// (here: between the sweep's read and its removal, through a hook). The sweep's last
    /// check and its removal are one store write, behind the fetch's: the file stays, and no
    /// row is left without its file.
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
        // The group leaves the picture: its row goes, the file is marked, nothing names it.
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 3 AND state = 2 AND file_name = ?", [name]) } == 1)
        try await store.write { db in
            try db.execute(sql: "UPDATE conversation SET avatar_attachment_id = NULL WHERE server_id = ?", arguments: [group])
            try db.execute(sql: "DELETE FROM attachment WHERE kind = 3 AND file_name = ?", arguments: [name])
        }
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM file_removal WHERE name = ?", [name]) } == 1)
        // Between the sweep's read and its removal, a friend's fetch of the same bytes stores its row.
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
        // The same for the pass over files nothing named when it looked (an old, unmarked file).
        try await store.write { db in
            try db.execute(sql: "DELETE FROM attachment WHERE kind = 3 AND file_name = ?", arguments: [name])
            try db.execute(sql: "DELETE FROM file_removal")
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: file.path)
        await ben.engine.sweepAttachmentFiles()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await stop(ana, ben)
    }

    /// Final review 8, second line. A row that says its picture is here while the file is
    /// gone is not left broken: the photo is not shown, the row becomes "to fetch" again, and
    /// the picture comes back from the server's copy.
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

    /// The notification's and the share sheet's picture of the group: its photo is in the App
    /// Group under the name the trust snapshot gives the conversation (protocol §14), and leaves
    /// with the photo.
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
