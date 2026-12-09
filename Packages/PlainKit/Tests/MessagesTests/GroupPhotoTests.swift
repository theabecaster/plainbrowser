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

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore(), shared: MessagesSharedFiles? = nil) async -> TestDevice {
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
        guard let file = await d.probe.photos[group.lowercased()] else { return nil }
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
                    "SELECT server_id, kind, state, avatar_attachment_id, photo_pending_id, photo_seq, photo_hash IS NOT NULL AS h, photo_by, photo_repeat FROM conversation",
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
        async let a: Void = ana.engine.setGroupPhoto(conversationID: group, jpeg: red)
        async let b: Void = ben.engine.setGroupPhoto(conversationID: group, jpeg: blue)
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
        async let n: Void = ana.engine.renameGroup(conversationID: group, name: "Both")
        async let p: Void = ben.engine.setGroupPhoto(conversationID: group, jpeg: ProfilePhotoTests.photo(red: 0.5, green: 0.9))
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
        // The photo reached her phone and is not shown.
        let store = try #require(await cy.engine.store)
        try await eventually("the photo is on cy's phone", seconds: 30) {
            (try? await store.read { db in try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND avatar_attachment_id IS NOT NULL", [group]) }) ?? nil != nil
        }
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
        // Ben keeps what he had: the photo from while he was in.
        #expect(await photo(ben, of: group) == before)
        #expect(await lines(ben, group) == ["ana changed"])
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

    /// A `group_meta` whose attachment is another picture than the hash it names is dropped: the
    /// group keeps the photo it had.
    @Test func aPhotoThatIsNotTheOneNamedIsDropped() async throws {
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
        #expect(await photo(ben, of: group) == honest)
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
