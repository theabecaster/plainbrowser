import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

@Suite struct MessagesStoreTests {
    /// The schema in code is the spec's block, byte for byte.
    @Test func schemaIsTheSpecs() throws {
        let docs = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../../../docs/messages-storage.md").standardizedFileURL
        let text = try String(contentsOf: docs, encoding: .utf8)
        let start = try #require(text.range(of: "### Tables"))
        let open = try #require(text.range(of: "```sql\n", range: start.upperBound..<text.endIndex))
        let close = try #require(text.range(of: "\n```", range: open.upperBound..<text.endIndex))
        #expect(String(text[open.upperBound..<close.lowerBound]) == MessagesSchema.initial)
    }

    @Test func migrationsApplyInOrderAndOnce() async throws {
        let store = try MessagesStore.inMemory()
        let applied = try await store.read { db in try MessagesStore.migrator.appliedMigrations(db) }
        #expect(applied == ["m1.initial", "m2.engine", "m3.groups", "m4.pending_prekeys", "m4.trust", "m4.account-data", "m5.key-notice", "m6.history-wait", "m5.key-notice-quiet", "m7.name-versions", "m8.profile-photos", "m9.media-send", "m10.deleted-for-me", "m11.accept-proof", "m12.hidden", "m13.group-photo", "m14.mentions", "m15.list-time", "m16.comment-mentions", "m17.comment-mention-client-at-enqueue", "m18.gallery", "m19.gallery-pin-time"])
        // Every table of the spec exists, and the engine's own.
        let tables = try await store.read { db in try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
        for name in ["account", "contact", "contact_list", "contact_device", "own_prekey", "conversation", "member", "membership_change",
                     "message", "message_evidence", "message_edit", "reaction", "pending_effect", "draft", "attachment", "outbox", "replay",
                     "held_envelope", "receive_failure", "report_outbox", "block", "trust_state", "engine_value", "held_commit", "message_exclusion",
                     "hidden_mark", "comment_mention", "comment_retraction", "comment_mention_removed"] {
            #expect(tables.contains(name), "missing table \(name)")
        }
        // Running the migrator again changes nothing.
        try MessagesStore.migrator.migrate(store.writer)
        #expect(try await store.read { db in try MessagesStore.migrator.appliedMigrations(db) } == applied)
    }

    /// Review C1 item 10: a dev database from m16 keeps every reservation; only rows that never
    /// had a card lose the id minted at Post (each gets a fresh one at enqueue).
    @Test func test10d_c1_10_m17KeepsTheRowsAndClearsIdsOfCardsNeverQueued() throws {
        let db = try InMemoryDatabase()
        try MessagesStore.migrator.migrate(db, upTo: "m16.comment-mentions")
        let minted = Identifiers.makeClientID(nowMs: 1_000).bytes
        try db.bootstrapWrite { db in
            for (account, state) in [("a", 0), ("b", 1), ("c", 2), ("d", 3), ("e", 4)] {
                try db.execute(
                    sql: """
                        INSERT INTO comment_mention (comment_id, host, page, created_at, last_attempt_at, recipient_account, client_id, state, post_unknown)
                        VALUES ('x', 'nytimes.com', NULL, 1, 2, ?, ?, ?, 1)
                        """,
                    arguments: [account, minted, state]
                )
            }
        }
        try MessagesStore.migrator.migrate(db)
        let rows = try db.bootstrapRead { db in
            try Row.fetchAll(db, sql: "SELECT recipient_account, client_id, state, post_unknown FROM comment_mention ORDER BY recipient_account")
                .map { (account: $0["recipient_account"] as String, client: $0["client_id"] as Data?, state: $0["state"] as Int64, unknown: $0["post_unknown"] as Int64) }
        }
        #expect(rows.map(\.account) == ["a", "b", "c", "d", "e"])
        #expect(rows.map(\.client) == [nil, nil, minted, nil, minted])
        #expect(rows.map(\.state) == [0, 1, 2, 3, 4] && rows.allSatisfy { $0.unknown == 1 })
        // A new reservation has no id; the index is back.
        try db.bootstrapWrite { db in
            try db.execute(sql: "INSERT INTO comment_mention (comment_id, host, created_at, last_attempt_at, recipient_account, state) VALUES ('y', 'h', 1, 1, 'a', 0)")
        }
        #expect(try db.bootstrapRead { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'comment_mention_on_recipient'") } == 1)
    }

    /// Upgrading from dev's last migration (`m17.comment-mention-client-at-enqueue`) applies
    /// `m18.gallery` and `m19.gallery-pin-time` once, creates `gallery_pin` with `pinned_at`,
    /// and preserves pre-existing rows.
    @Test func upgradesFromDevsLastMigrationToTheGalleryOnes() throws {
        let db = try InMemoryDatabase(label: "Plain.Messages") { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        try MessagesStore.migrator.migrate(db, upTo: "m17.comment-mention-client-at-enqueue")
        let before = try db.bootstrapRead { db in try MessagesStore.migrator.appliedMigrations(db) }
        #expect(before.last == "m17.comment-mention-client-at-enqueue")
        #expect(!before.contains("m18.gallery") && !before.contains("m19.gallery-pin-time"))
        let conversation = ID16.random().uuidString
        try db.bootstrapWrite { db in
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 0, 0, 123, 456)",
                arguments: [conversation]
            )
        }
        try MessagesStore.migrator.migrate(db)
        let after = try db.bootstrapRead { db in try MessagesStore.migrator.appliedMigrations(db) }
        #expect(after == before + ["m18.gallery", "m19.gallery-pin-time"])
        // Running the full migrator again changes nothing: the gallery migrations apply once.
        try MessagesStore.migrator.migrate(db)
        #expect(try db.bootstrapRead { db in try MessagesStore.migrator.appliedMigrations(db) } == after)
        let hasGalleryPin = try db.bootstrapRead { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'gallery_pin'")
        }
        #expect(hasGalleryPin == 1)
        let columns = try db.bootstrapRead { db in
            try Row.fetchAll(db, sql: "PRAGMA table_info(gallery_pin)").map { $0["name"] as String }
        }
        #expect(columns.contains("pinned_at"))
        let item = MessagesEngine.galleryKey(message: .random(), attachment: 0)
        try db.bootstrapWrite { db in
            try db.execute(
                sql: "INSERT INTO gallery_pin (conversation, item, pinned_order, local_only, pinned_at) VALUES (?, ?, 1, 0, 789)",
                arguments: [conversation, item]
            )
        }
        let pinnedAt = try db.bootstrapRead { db in
            try Int64.fetchOne(db, sql: "SELECT pinned_at FROM gallery_pin WHERE conversation = ? AND item = ?", arguments: [conversation, item])
        }
        #expect(pinnedAt == 789)
        let kept = try db.bootstrapRead { db in
            try Row.fetchOne(db, sql: "SELECT server_id, kind, state, last_activity_at, created_at FROM conversation WHERE server_id = ?", arguments: [conversation]).map {
                (
                    serverID: $0["server_id"] as String, kind: $0["kind"] as Int64, state: $0["state"] as Int64,
                    lastActivityAt: $0["last_activity_at"] as Int64, createdAt: $0["created_at"] as Int64
                )
            }
        }
        #expect(kept?.serverID == conversation)
        #expect(kept?.kind == 0 && kept?.state == 0 && kept?.lastActivityAt == 123 && kept?.createdAt == 456)
    }

    /// Storage S4.3: the file is opened with `synchronous = FULL` and `secure_delete = ON`, and
    /// a second open finds the first one's data.
    @Test func fileStoreKeepsItsPragmasAndData() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var store = try MessagesStore.open(directory: directory)
        // The writer's values, read on the writer.
        let pragmas = try await store.write { db in
            (try Int.fetchOne(db, sql: "PRAGMA synchronous"), try Int.fetchOne(db, sql: "PRAGMA secure_delete"), try String.fetchOne(db, sql: "PRAGMA journal_mode"))
        }
        #expect(pragmas.0 == 2)
        #expect(pragmas.1 == 1)
        #expect(pragmas.2 == "wal")
        try await store.write { db in try db.setEngineValue("k", Data([1, 2, 3])) }
        store.close()
        store = try MessagesStore.open(directory: directory)
        #expect(try await store.read { db in try db.engineValue("k") } == Data([1, 2, 3]))
        store.close()
    }

    /// The search index follows the message's text and forgets it when it is erased (S10.4).
    @Test func searchIndexFollowsText() async throws {
        let store = try MessagesStore.inMemory()
        try await store.write { db in
            let contact = try db.contactID(ID16.random(), nowMs: 1)
            try db.execute(sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES ('c', 0, 0, 1, 1)")
            try db.execute(
                sql: "INSERT INTO message (conversation_id, author_id, client_id, sort_key, membership_version, sent_at, kind, state, body) VALUES (1, ?, ?, 1, 1, 1, 0, 3, 'the quick brown fox')",
                arguments: [contact, ID16.random().bytes]
            )
        }
        let hits = { try await store.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM message_search WHERE message_search MATCH 'quick'") } }
        #expect(try await hits() == 1)
        try await store.write { db in try MessagesEngine.eraseMessage(1, in: db) }
        #expect(try await hits() == 0)
    }
}

@Suite struct BodyEncoderTests {
    /// Every body this device writes is one MessagesCore reads back as the same thing.
    @Test func bodiesRoundTrip() throws {
        let a = ID16.random(), b = ID16.random()
        #expect(try Body.parse(BodyEncoder.text("hi @ben", mentions: [b])) == .text(text: "hi @ben", mentions: [b]))
        #expect(try Body.parse(BodyEncoder.reaction(target: a, targetAuthor: b, emoji: "👍", remove: false)) == .reaction(target: a, targetAuthor: b, emoji: "👍", remove: false))
        #expect(try Body.parse(BodyEncoder.editText(target: a, text: "new")) == .editText(target: a, text: "new"))
        #expect(try Body.parse(BodyEncoder.unsend(target: a, targetSeq: 7)) == .unsend(target: a, targetSeq: 7, previous: nil))
        #expect(try Body.parse(BodyEncoder.receipt(.read, targets: [a, b])) == .receipt(state: .read, targets: [a, b], seq: nil))
        #expect(try Body.parse(BodyEncoder.receipt(.read, targets: [a], seq: 9)) == .receipt(state: .read, targets: [a], seq: 9))
        #expect(try Body.parse(BodyEncoder.profile(name: "Ana")) == .profile(name: "Ana", photo: .unchanged))
        #expect(try Body.parse(BodyEncoder.profile(name: "Ana", photo: .none)) == .profile(name: "Ana", photo: .none))
        let ref = try JSONSerialization.data(withJSONObject: [
            "id": a.uuidString, "key": Base64URL.encode(Crypto.random32()), "sha256": Base64URL.encode(Crypto.random32()), "size": 1000,
            "type": "image/jpeg", "w": 320, "h": 320, "expires_at": 1_900_000_000_000,
        ])
        guard case .profile("Ana", .photo(let avatar)) = try Body.parse(BodyEncoder.profile(name: "Ana", photo: .photo(ref))) else {
            Issue.record("no photo")
            return
        }
        #expect(avatar.id == a && avatar.w == 320 && avatar.type == .jpeg)
        #expect(try Body.parse(BodyEncoder.syncPrefs(readReceipts: false)) == .sync(.prefs(readReceipts: false)))
        #expect(try Body.parse(BodyEncoder.syncDeleteConversation(a, throughSeq: 9)) == .sync(.deleteConversation(conversation: a, throughSeq: 9)))
        guard case .card(let card, let text) = try Body.parse(
            BodyEncoder.card(.init(url: "https://www.youtube.com/watch?v=x", title: "T", caption: "C", author: "A", handle: "h", video: true, durationMs: 4000), text: "look")
        ) else {
            Issue.record("not a card")
            return
        }
        #expect(card.url == "https://www.youtube.com/watch?v=x" && card.title == "T" && card.caption == "C" && card.author == "A")
        #expect(card.handle == "h" && card.video == true && card.durationMs == 4000 && text == "look")
        // `met` is a kind MessagesCore does not know; its `n` reads back.
        let n = Base64URL.encode(Crypto.random32().prefix(16))
        #expect(try Body.parse(BodyEncoder.met(n: n)) == .unknown(kind: "met"))
        #expect(BodyEncoder.metNonce(BodyEncoder.met(n: n)) == n)
        // Controls the protocol strips never reach a body.
        #expect(try Body.parse(BodyEncoder.text("a\u{202E}b\u{0007}c")) == .text(text: "abc", mentions: []))
    }
}

@Suite struct MessagesRulesOfTheLoopsTests {
    @Test func reconnectLadderWithJitter() {
        // api §6 rule 6: 0.5, 1, 2, 5, 15, 30 s (then 30 s), each ±20 %.
        let ladder = [0.5, 1, 2, 5, 15, 30, 30, 30]
        for (i, base) in ladder.enumerated() {
            #expect(MessagesEngine.reconnectDelay(failures: i + 1, random: 0.5) == base)
            #expect(abs(MessagesEngine.reconnectDelay(failures: i + 1, random: 0) - base * 0.8) < 1e-9)
            #expect(MessagesEngine.reconnectDelay(failures: i + 1, random: 0.999) < base * 1.2)
        }
        #expect(MessagesEngine.outboxDelay(attempts: 1) == 0.5)
        #expect(MessagesEngine.outboxDelay(attempts: 99) == 30)
    }

    @Test func serverByBuild() {
        typealias Server = FixedChoices.MessagesServer
        #expect(Server.resolve(bundleID: "dev.abrahamgonzalez.plainbrowser", isDebugBuild: false) == .prod)
        #expect(Server.resolve(bundleID: "dev.abrahamgonzalez.plainbrowser.dev", isDebugBuild: false) == .dev)
        #expect(Server.resolve(bundleID: "dev.abrahamgonzalez.plainbrowser.dev.share", isDebugBuild: false) == .dev)
        #expect(Server.resolve(bundleID: "dev.abrahamgonzalez.plainbrowser.share", isDebugBuild: false) == .prod)
        #expect(Server.resolve(bundleID: "dev.abrahamgonzalez.plainbrowser", isDebugBuild: true) == .dev)
        #expect(Server.dev.storeName != Server.prod.storeName)
        #expect(Server.prod.apiBaseURL.absoluteString == "https://api.plainbrowser.com")
        #expect(Server.dev.apiBaseURL.absoluteString == "https://api.dev.plainbrowser.com")
    }
}

@Suite(.serialized) struct MessagesEngineTests {
    /// A message is sealed on one device and opened on the other, through both stores; the
    /// server only ever holds ciphertext; a relaunch finds everything again and still receives.
    @Test func cryptoRoundTripThroughTheStore() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        let benSecrets = InMemorySecretStore()
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: benSecrets, directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let conversation = try await ana.engine.openConversation(withAccount: await ben.accountID)
        let secret = "the launch code is 4471"
        _ = await ana.send(secret, in: conversation)
        try await eventually("Ben has it") { await ben.texts(in: conversation) == [secret] }
        try await eventually("Ana's is sent") { await ana.item(secret, in: conversation)?.delivery ?? .sending >= .sent }
        // Nothing the server saw holds the text.
        for ct in await server.ciphertexts { #expect(ct.range(of: Data(secret.utf8)) == nil) }
        #expect(await server.ciphertexts.count >= 2)  // Ben's envelope and Ana's own copy

        // Relaunch Ben: the same folder and Keychain, a new engine.
        await ben.engine.setActive(false)
        await ben.probe.stop()
        let back = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: benSecrets, directory: directory)
        try await eventually("Ben is back") { await back.probe.account.isReady }
        #expect(await back.texts(in: conversation) == [secret])
        // The list is published after the account state (`addContinuation`), so it is waited for.
        try await eventually("Ben's list shows Ana") { await back.probe.conversations.first?.title == "ana" }
        await back.engine.setActive(true)
        _ = await ana.send("second", in: conversation)
        try await eventually("Ben still receives") { await back.texts(in: conversation) == [secret, "second"] }
        _ = await back.send("and answers", in: conversation)
        try await eventually("Ana gets the answer") { await ana.texts(in: conversation).last == "and answers" }
        await ana.engine.setActive(false)
        await back.engine.setActive(false)
    }

    /// No answer from the server: the outbox waits 0.5, 1, 2 s and sends the same bundle again
    /// until it is taken. One message arrives.
    @Test func outboxRetriesWithBackoff() async throws {
        #expect((1...3).map { MessagesEngine.outboxDelay(attempts: $0) } == [0.5, 1, 2])
        let pair = try await Pair.make()
        await pair.server.fail("/v1/bundles", times: 3)
        _ = await pair.ana.send("eventually", in: pair.conversation)
        #expect(await pair.ana.item("eventually", in: pair.conversation)?.delivery == .sending)
        try await eventually("delivered after the retries") { await pair.ben.texts(in: pair.conversation) == ["eventually"] }
        try await eventually("sent") { await pair.ana.item("eventually", in: pair.conversation)?.delivery ?? .sending >= .sent }
        // The outbox's own waits, in order. Real time passing between scheduling and waiting (and the
        // other device advancing the shared clock) only shortens recorded waits, so each step uses a
        // downward-tolerant window.
        let sleeps = pair.sleeps.all
        let first = try #require(sleeps.firstIndex { $0 > 0.05 && $0 <= 0.55 }, "expected a 0.5s backoff wait in \(sleeps)")
        let second = try #require(sleeps.firstIndex { $0 > 0.55 && $0 <= 1.05 }, "expected a 1s backoff wait in \(sleeps)")
        let third = try #require(sleeps.firstIndex { $0 > 1.55 && $0 <= 2.05 }, "expected a 2s backoff wait in \(sleeps)")
        #expect(first < second && second < third, "expected 0.5s, 1s, 2s backoff waits in order in \(sleeps)")
        #expect(await pair.server.count("POST /v1/bundles") >= 4)
        #expect(await pair.ana.probe.unsent == 0)
        await pair.stop()
    }

    /// The server took the bundle and the answer was lost: the identical bundle goes again, the
    /// server answers `duplicate`, and the other side has the message once.
    @Test func lostAnswerSendsOnce() async throws {
        let pair = try await Pair.make()
        await pair.server.loseAnswer("/v1/bundles", times: 1)
        _ = await pair.ana.send("once", in: pair.conversation)
        try await eventually("sent") { await pair.ana.item("once", in: pair.conversation)?.delivery ?? .sending >= .sent }
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["once"] }
        // Either the resent bundle answered `duplicate`, or Ana's own copy came back through her
        // queue first (api §6 rule 8): both ways the message exists once on each side.
        _ = await pair.ana.send("next", in: pair.conversation)
        try await eventually("the next one") { await pair.ben.texts(in: pair.conversation) == ["once", "next"] }
        #expect(await pair.ana.texts(in: pair.conversation) == ["once", "next"])
        await pair.stop()
    }

    /// A refusal that is final marks the message "Not Delivered"; Retry sends it.
    @Test func finalRefusalFailsAndRetryDelivers() async throws {
        let pair = try await Pair.make()
        await pair.server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        let id = await pair.ana.send("try me", in: pair.conversation)
        try await eventually("failed") { await pair.ana.item("try me", in: pair.conversation)?.delivery == .failed }
        #expect(await pair.ben.texts(in: pair.conversation).isEmpty)
        await pair.ana.engine.retry(messageID: id, conversationID: pair.conversation)
        try await eventually("delivered") { await pair.ben.texts(in: pair.conversation) == ["try me"] }
        await pair.stop()
    }

    /// The other side has not accepted: the item is held, then released by `request_accepted`.
    @Test func requestPendingHolds() async throws {
        let pair = try await Pair.make()
        await pair.server.refuse("/v1/bundles", times: 1, status: 403, code: "request_pending")
        _ = await pair.ana.send("waiting", in: pair.conversation)
        try await eventually("held") { await pair.ana.item("waiting", in: pair.conversation)?.delivery == .waitingForAccept }
        try await eventually("listed as waiting") { await pair.ana.probe.conversations.first?.isWaitingForAccept == true }
        #expect(await pair.ana.probe.requests.contains { $0.direction == .outgoing })
        await pair.stop()
    }

    /// A dropped stream comes back by itself and nothing sent meanwhile is lost; a `rollover`
    /// reconnects at once, with no backoff.
    @Test func streamReconnects() async throws {
        let pair = try await Pair.make()
        let before = await pair.server.streamConnects
        await pair.server.dropStreams()
        _ = await pair.ana.send("while you were out", in: pair.conversation)
        try await eventually("Ben catches up") { await pair.ben.texts(in: pair.conversation) == ["while you were out"] }
        try await eventually("both streams again") {
            let a = await pair.ana.probe.connection, b = await pair.ben.probe.connection
            return a == .connected && b == .connected
        }
        #expect(await pair.server.streamConnects >= before + 2)
        // The first reconnect wait is the ladder's first step, with its jitter.
        #expect(pair.sleeps.all.contains { $0 >= 0.4 && $0 <= 0.6 })

        let sleepsBefore = pair.sleeps.all.count
        let connects = await pair.server.streamConnects
        await pair.server.endStreams(with: "rollover")
        try await eventually("reconnected after rollover") { await pair.server.streamConnects >= connects + 2 }
        // No reconnect wait was asked for (rule 2).
        #expect(!pair.sleeps.all.dropFirst(sleepsBefore).contains { $0 >= 0.4 && $0 <= 36 && $0 != 10 })
        _ = await pair.ben.send("still here", in: pair.conversation)
        try await eventually("Ana receives after rollover") { await pair.ana.texts(in: pair.conversation).last == "still here" }
        await pair.stop()
    }

    /// `revoked` for a session that ended: no reconnect, and the account asks to sign in again
    /// (the status call confirms the session is gone).
    @Test func revokedStreamSignsOut() async throws {
        let pair = try await Pair.make()
        let connects = await pair.server.streamConnects
        await pair.server.expireSessions(of: "ana")
        await pair.server.endStreams(with: "revoked")
        try await eventually("sign in again") { await pair.ana.probe.account == .signInAgain }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await pair.server.streamConnects == connects)
        await pair.stop()
    }

    /// The same envelope delivered twice (a new queue number, the same sender, device and client
    /// id) is stored once: the replay record is the one idempotency key.
    @Test func duplicateDeliveryIsStoredOnce() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("only once", in: pair.conversation)
        try await eventually("first copy") { await pair.ben.texts(in: pair.conversation) == ["only once"] }
        await pair.server.replayLastEnvelope(to: "ben")
        _ = await pair.ana.send("after", in: pair.conversation)
        try await eventually("the next message") { await pair.ben.texts(in: pair.conversation).last == "after" }
        #expect(await pair.ben.texts(in: pair.conversation) == ["only once", "after"])
        // The list's event follows the store by a moment.
        try await eventually("two unread") { await pair.ben.probe.conversations.first?.unreadCount == 2 }
        await pair.stop()
    }

    /// Edit: own text only, 15 minutes, 5 edits, history kept; the other side shows the same.
    @Test func editRules() async throws {
        let pair = try await Pair.make()
        let mine = await pair.ana.send("v0", in: pair.conversation)
        // Ben knows the conversation once its first message reaches him.
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["v0"] }
        let theirs = await pair.ben.send("ben's", in: pair.conversation)
        try await eventually("both delivered") {
            let a = await pair.ana.texts(in: pair.conversation), b = await pair.ben.texts(in: pair.conversation)
            return a.count == 2 && b.count == 2
        }
        // Someone else's message cannot be edited.
        await #expect(throws: MessagesError.notAllowed) { try await pair.ana.engine.edit(messageID: theirs, conversationID: pair.conversation, text: "x") }
        await #expect(throws: MessagesError.tooLong) {
            try await pair.ana.engine.edit(messageID: mine, conversationID: pair.conversation, text: String(repeating: "a", count: 4001))
        }
        for i in 1...5 { try await pair.ana.engine.edit(messageID: mine, conversationID: pair.conversation, text: "v\(i)") }
        // The sixth is refused.
        await #expect(throws: MessagesError.tooLate) { try await pair.ana.engine.edit(messageID: mine, conversationID: pair.conversation, text: "v6") }
        let own = try #require(await pair.ana.item("v5", in: pair.conversation))
        #expect(own.editCount == 5 && own.editHistory == ["v0", "v1", "v2", "v3", "v4"] && !own.canEdit)
        try await eventually("Ben sees the last edit") {
            let item = await pair.ben.item("v5", in: pair.conversation)
            return item?.editCount == 5 && item?.editHistory == ["v0", "v1", "v2", "v3", "v4"]
        }
        // After 15 minutes the window is closed.
        let late = await pair.ana.send("late", in: pair.conversation)
        try await eventually("sent") { await pair.ana.item("late", in: pair.conversation)?.delivery ?? .sending >= .sent }
        pair.clock.advance(15 * 60 + 1)
        #expect(await pair.ana.item("late", in: pair.conversation)?.canEdit == false)
        await #expect(throws: MessagesError.tooLate) { try await pair.ana.engine.edit(messageID: late, conversationID: pair.conversation, text: "x") }
        await pair.stop()
    }

    /// Unsend: own messages, 2 minutes (as in iMessage, owner 2026-12-07); the text leaves both
    /// stores; effects on it are gone.
    @Test func unsendRules() async throws {
        let pair = try await Pair.make()
        let mine = await pair.ana.send("regret", in: pair.conversation)
        // Ben knows the conversation once its first message reaches him.
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["regret"] }
        let theirs = await pair.ben.send("fine", in: pair.conversation)
        try await eventually("both delivered") {
            let a = await pair.ana.texts(in: pair.conversation), b = await pair.ben.texts(in: pair.conversation)
            let sent = await pair.ana.item("regret", in: pair.conversation)?.delivery ?? .sending
            return a.count == 2 && b.count == 2 && sent >= .sent
        }
        try await pair.ben.engine.react(emoji: "😂", messageID: mine, conversationID: pair.conversation)
        try await eventually("reaction") { await pair.ana.item("regret", in: pair.conversation)?.reactions.isEmpty == false }
        await #expect(throws: MessagesError.notAllowed) { try await pair.ana.engine.unsend(messageID: theirs, conversationID: pair.conversation) }
        try await pair.ana.engine.unsend(messageID: mine, conversationID: pair.conversation)
        try await eventually("Ben's copy is unsent") { await pair.ben.texts(in: pair.conversation).contains("<unsent>") }
        for device in [pair.ana, pair.ben] {
            let items = await device.engine.messages(conversationID: pair.conversation, limit: 50).items
            let unsent = try #require(items.first { $0.id == mine })
            #expect(unsent.content == .unsent && unsent.reactions.isEmpty && !unsent.canUnsend && !unsent.canEdit)
            // The words are gone from the file, the search index included.
            let store = try #require(await device.engine.store)
            let left = try await store.read { db in
                (try Int.fetchOne(db, sql: "SELECT count(*) FROM message WHERE body LIKE '%regret%'") ?? 0)
                    + (try Int.fetchOne(db, sql: "SELECT count(*) FROM message_search WHERE message_search MATCH 'regret'") ?? 0)
            }
            #expect(left == 0)
        }
        // A reaction or an edit on an unsent message is refused.
        await #expect(throws: MessagesError.notAllowed) { try await pair.ben.engine.react(emoji: "👍", messageID: mine, conversationID: pair.conversation) }
        await #expect(throws: MessagesError.notAllowed) { try await pair.ana.engine.edit(messageID: mine, conversationID: pair.conversation, text: "x") }

        // After 2 minutes the window is closed; Undo Send is gone from the message too.
        let old = await pair.ana.send("old", in: pair.conversation)
        try await eventually("sent") { await pair.ana.item("old", in: pair.conversation)?.delivery ?? .sending >= .sent }
        pair.clock.advance(100)
        #expect(await pair.ana.item("old", in: pair.conversation)?.canUnsend == true)
        pair.clock.advance(21)
        #expect(await pair.ana.item("old", in: pair.conversation)?.canUnsend == false)
        await #expect(throws: MessagesError.tooLate) { try await pair.ana.engine.unsend(messageID: old, conversationID: pair.conversation) }
        await pair.stop()
    }

    /// A message that never left the device is simply removed, and nothing is sent for it.
    @Test func unsendBeforeItLeft() async throws {
        let pair = try await Pair.make()
        await pair.server.fail("/v1/bundles", times: 1000)
        let id = await pair.ana.send("never mind", in: pair.conversation)
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        // Gone at once; where an attempt had begun, it shows as unsent until the server settles it.
        #expect(await pair.ana.texts(in: pair.conversation).allSatisfy { $0 == "<unsent>" })
        await pair.server.fail("/v1/bundles", times: 0)
        _ = await pair.ana.send("this one", in: pair.conversation)
        try await eventually("only the second arrives") {
            let ben = await pair.ben.texts(in: pair.conversation), store = await pair.ana.engine.store
            let waiting = (try? await store?.read { db in try Int64.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind IN (0, 2)") ?? 0 }) ?? 1
            return ben.filter { $0 != "<unsent>" } == ["this one"] && waiting == 0
        }
        #expect(await pair.ana.texts(in: pair.conversation).contains("never mind") == false)
        await pair.stop()
    }

    /// Unsent while it was being sealed, then another message: the first is never sent, and the
    /// second, whose outbox row and message row take the numbers the first left free, goes as
    /// itself. (The seal used to write the first one's bundle into the second one's row.)
    @Test func unsendWhileSealingSendsNeither() async throws {
        let pair = try await Pair.make()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        // Ben's keys are over an hour old: the seal asks the server again, and waits there.
        pair.clock.advance(2 * 3600)
        let devices = "/v1/accounts/\(ben.uuidString)/devices"
        await pair.server.hold(devices)
        let id = await pair.ana.send("never mind", in: pair.conversation)
        try await eventually("sealing") { await pair.server.waitingCount(devices) > 0 }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        _ = await pair.ana.send("this one", in: pair.conversation)
        await pair.server.release(devices)
        try await eventually("the second arrives") { await pair.ben.texts(in: pair.conversation) == ["this one"] }
        try await eventually("sent") { await pair.ana.item("this one", in: pair.conversation)?.delivery ?? .sending >= .sent }
        #expect(await pair.ana.texts(in: pair.conversation) == ["this one"])
        #expect(await pair.ben.texts(in: pair.conversation) == ["this one"])
        await pair.stop()
    }

    /// An incoming unsend bumps `MessagesService.galleryRevisions` on `.messagesCommitted`, before
    /// the queue acknowledgement returns and `.messagesChanged` fires, so an open gallery's gate
    /// cannot act on the stale applied list while acknowledgement is delayed.
    @Test func unsendCommittedBumpsGalleryRevisionBeforeMessagesChanged() async throws {
        let pair = try await Pair.make()
        let ack = "POST /v1/queue"
        do {
            let service = await MainActor.run { MessagesService(backend: pair.ben.engine) }
            try await eventually("Ben's service is ready") { await service.account.isReady }
            let thread = await MainActor.run { service.thread(for: pair.conversation) }
            try await eventually("Ben's thread loaded initial empty window") { await thread.isLoaded }

            let text = "https://example.com/secret"
            let mine = await pair.ana.send(text, in: pair.conversation)
            try await eventually("Ben received and acknowledged the message") {
                let inThread = await MainActor.run { thread.messages.contains { $0.id == mine } }
                let delivered = await pair.ana.item(text, in: pair.conversation)?.delivery ?? .sending
                let queued = await pair.server.queuedEnvelopes("ben")
                return inThread && delivered >= .delivered && queued == 0
            }

            let chatKey = pair.conversation.lowercased()
            let (revisionBefore, changesBefore) = await MainActor.run {
                (service.galleryRevisions[chatKey] ?? 0, service.messageChangeCount(for: pair.conversation))
            }

            // Delay Ben's queue acknowledgement so `.messagesCommitted` lands before `.messagesChanged`.
            await pair.server.hold(ack, of: "ben")
            try await pair.ana.engine.unsend(messageID: mine, conversationID: pair.conversation)
            try await eventually("Ben committed the unsend while ack is held") {
                let waitingAck = await pair.server.waitingCount(ack) > 0
                let committed = await pair.ben.texts(in: pair.conversation) == ["<unsent>"]
                let changes = await service.messageChangeCount(for: pair.conversation)
                return waitingAck && committed && changes > changesBefore
            }

            let (revisionAtCommit, threadStillHasOriginal) = await MainActor.run {
                (
                    service.galleryRevisions[chatKey] ?? 0,
                    thread.messages.contains { $0.id == mine && $0.content != .unsent }
                )
            }
            #expect(threadStillHasOriginal, "thread reload still waits for .messagesChanged")
            #expect(revisionAtCommit > revisionBefore, "galleryRevisions bumps on .messagesCommitted before .messagesChanged")

            await pair.server.release(ack)
            try await eventually("Ben's thread reloads and galleryRevisions advances on .messagesChanged") {
                let (revisionAfter, isUnsent) = await MainActor.run {
                    (
                        service.galleryRevisions[chatKey] ?? 0,
                        thread.messages.first { $0.id == mine }?.content == .unsent
                    )
                }
                return revisionAfter > revisionAtCommit && isUnsent
            }
            await pair.stop()
        } catch {
            await pair.server.release(ack)
            await pair.stop()
            throw error
        }
    }

    /// Reactions: one per person, replaced and removed; drafts stay on the device.
    @Test func reactionsAndDrafts() async throws {
        let pair = try await Pair.make()
        let id = await pair.ana.send("react to me", in: pair.conversation)
        try await eventually("delivered") { await pair.ben.texts(in: pair.conversation) == ["react to me"] }
        try await pair.ben.engine.react(emoji: "👍", messageID: id, conversationID: pair.conversation)
        try await pair.ben.engine.react(emoji: "❤️", messageID: id, conversationID: pair.conversation)
        try await eventually("replaced") { await pair.ana.item("react to me", in: pair.conversation)?.reactions.map(\.emoji) == ["❤️"] }
        // Ben's reaction to Ana's message tells her (`quiet`).
        #expect(await pair.server.messageNotifies.last.map { !$0.isEmpty && $0.allSatisfy { $0 == "quiet" } } == true)
        #expect(await pair.ben.item("react to me", in: pair.conversation)?.reactions.first?.includesMe == true)
        try await pair.ana.engine.react(emoji: "❤️", messageID: id, conversationID: pair.conversation)
        try await eventually("two people") { await pair.ben.item("react to me", in: pair.conversation)?.reactions.first?.count == 2 }
        try await pair.ben.engine.react(emoji: nil, messageID: id, conversationID: pair.conversation)
        try await eventually("removed") { await pair.ana.item("react to me", in: pair.conversation)?.reactions.first?.count == 1 }
        // His removal pushes nothing.
        #expect(await pair.server.messageNotifies.last.map { !$0.isEmpty && $0.allSatisfy { $0 == "none" } } == true)

        await pair.ana.engine.setDraft("half a thought", conversationID: pair.conversation)
        #expect(await pair.ana.engine.draft(conversationID: pair.conversation) == "half a thought")
        try await eventually("draft in the list") { await pair.ana.probe.conversations.first?.draft == "half a thought" }
        #expect(await pair.ben.engine.draft(conversationID: pair.conversation) == "")
        // Sending clears it.
        _ = await pair.ana.send("the whole thought", in: pair.conversation)
        #expect(await pair.ana.engine.draft(conversationID: pair.conversation) == "")
        await pair.stop()
    }

    /// Delivered and read states only move forward; reading clears the unread count.
    @Test func deliveryAndReadStates() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("one", in: pair.conversation)
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("delivered") { await pair.ana.item("two", in: pair.conversation)?.delivery == .delivered }
        try await eventually("unread") { await pair.ben.probe.conversations.first?.unreadCount == 2 }
        await pair.ben.engine.markRead(conversationID: pair.conversation)
        try await eventually("read") {
            let a = await pair.ana.item("one", in: pair.conversation)?.delivery, b = await pair.ana.item("two", in: pair.conversation)?.delivery
            return a == .read && b == .read
        }
        try await eventually("unread cleared") { await pair.ben.probe.conversations.first?.unreadCount == 0 }
        #expect(await pair.server.count("/read") >= 1)
        // With read receipts off, reading tells the sender nothing.
        try await pair.ben.engine.setReadReceipts(false)
        _ = await pair.ana.send("three", in: pair.conversation)
        try await eventually("delivered") { await pair.ana.item("three", in: pair.conversation)?.delivery == .delivered }
        await pair.ben.engine.markRead(conversationID: pair.conversation)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await pair.ana.item("three", in: pair.conversation)?.delivery == .delivered)
        await pair.stop()
    }

    /// Sign-out removes the store's data, the session and the device's keys; the account key stays.
    @Test func signOutErasesTheDevice() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("gone soon", in: pair.conversation)
        try await eventually("sent") { await pair.ana.item("gone soon", in: pair.conversation)?.delivery ?? .sending >= .sent }
        let account = try #require(ID16(uuidString: await pair.ana.accountID))
        try await pair.ana.engine.signOut()
        try await eventually("signed out") { await pair.ana.probe.account == .signedOut }
        try await eventually("lists emptied") { await pair.ana.probe.conversations.isEmpty }
        #expect(try pair.ana.secrets.read(.session) == nil)
        #expect(try pair.ana.secrets.deviceKey() == nil)
        #expect(try pair.ana.secrets.prekeyIDs().isEmpty)
        #expect(try pair.ana.secrets.accountKey(account) != nil)
        await pair.stop()
    }

    /// What the extensions read: the session file, the trust snapshot; and the Share extension's
    /// record imported once under its own id.
    @Test func sharedFilesAndHandoff() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "msgcore-shared-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = MessagesSharedFiles(container: folder)
        let pair = try await Pair.make(shared: files)
        let account = try #require(ID16(uuidString: await pair.ana.accountID))
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        let conversation = try #require(ID16(uuidString: pair.conversation))

        let session = try #require(MessagesSessionFile.read(files.session))
        #expect(session.signedIn && session.accountID == account && session.deviceID != nil)
        try await eventually("the snapshot") {
            guard let snapshot = files.snapshot(secrets: pair.ana.secrets, session: session) else { return false }
            return snapshot.conversation(conversation)?.members.count == 2 && snapshot.contact(ben)?.handle == "ben"
        }

        // The record's id is the message's id; a second import of it adds nothing.
        let id = Identifiers.makeClientID(nowMs: pair.clock.now).uuidString
        let shared = OutgoingMessage(text: "from the share sheet", card: MessageCard(url: URL(string: "https://example.com/a")!, title: "A"))
        #expect(await pair.ana.engine.enqueueHandoff(clientID: id, message: shared, conversationID: pair.conversation, createdAt: Date()))
        #expect(await pair.ana.engine.enqueueHandoff(clientID: id, message: shared, conversationID: pair.conversation, createdAt: Date()))
        try await eventually("Ben gets it once") { await pair.ben.texts(in: pair.conversation) == ["card:https://example.com/a:from the share sheet"] }
        #expect(await pair.ana.engine.enqueueHandoff(clientID: id, message: shared, conversationID: pair.conversation, createdAt: Date()))
        #expect(await pair.ana.texts(in: pair.conversation).count == 1)
        #expect(await pair.ana.engine.messages(conversationID: pair.conversation, limit: 10).items.first?.id == id)
        // A conversation this device does not know keeps the record.
        #expect(await pair.ana.engine.enqueueHandoff(clientID: Identifiers.makeClientID(nowMs: pair.clock.now).uuidString, message: shared, conversationID: ID16.random().uuidString, createdAt: Date()) == false)

        try await pair.ana.engine.signOut()
        let after = try #require(MessagesSessionFile.read(files.session))
        #expect(!after.signedIn && after.generation > session.generation && after.accountID == nil)
        #expect(!FileManager.default.fileExists(atPath: files.trustSnapshot.path))
        await pair.stop()
    }
}
