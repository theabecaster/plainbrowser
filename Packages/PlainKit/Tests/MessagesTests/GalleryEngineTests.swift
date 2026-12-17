import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import PlainTestSupport
import Testing

/// A chat's gallery in the store (docs/research/chat-gallery-design.md §4, §7): pages by kind,
/// newest first, from their own index; the link finder; the user's pins and their record.
@Suite struct GalleryEngineTests {
    /// A store with one chat (and a second one beside it) written directly, as the engine stores
    /// what it receives.
    struct World {
        let store: MessagesStore
        let chat = ID16.random()
        let other = ID16.random()
        let me = ID16.random()
        let ana = ID16.random()
        var sortKey: Int64 = 0

        init() throws {
            store = try MessagesStore.inMemory()
        }

        /// On disk, as the app keeps it (the migration, the pragmas, a reopen).
        init(directory: URL) throws {
            store = try MessagesStore.open(directory: directory)
        }

        func setUp() async throws {
            let chat = chat, other = other, me = me, ana = ana
            try await store.write { db in
                for (i, account) in [me, ana].enumerated() {
                    try db.execute(
                        sql: "INSERT INTO contact (id, account_id, handle, display_name, updated_at) VALUES (?, ?, ?, ?, 0)",
                        arguments: [Int64(i + 1), account.uuidString, i == 0 ? "me" : "ana", i == 0 ? "Me" : "Ana"]
                    )
                }
                for (i, c) in [chat, other].enumerated() {
                    try db.execute(
                        sql: "INSERT INTO conversation (id, server_id, kind, state, last_activity_at, created_at) VALUES (?, ?, 1, 0, 0, 0)",
                        arguments: [Int64(i + 1), c.uuidString]
                    )
                }
            }
        }

        /// A message; returns its row and client id.
        @discardableResult
        mutating func message(
            kind: StoredMessageKind, body: String? = nil, card: String? = nil, author: Int64 = 2, conversation: Int64 = 1,
            state: StoredMessageState = .received, sentAt: Int64 = 1_700_000_000_000
        ) async throws -> (row: Int64, client: ID16) {
            sortKey += 10
            let key = sortKey, client = ID16.random()
            let row = try await store.write { db -> Int64 in
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, kind, state, body, card_url, card_title)
                        VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [conversation, author, client.bytes, key, key, sentAt + key, kind.rawValue, state.rawValue, body, card, card.map { _ in "A post" }]
                )
                return db.lastInsertedRowID
            }
            return (row, client)
        }

        func attach(_ row: Int64, kind: StoredAttachmentKind, position: Int64, state: StoredAttachmentState = .stored, name: String? = nil) async throws {
            try await store.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO attachment (message_id, position, kind, direction, byte_size, state, file_name, width, height, title, mime, updated_at)
                        VALUES (?, ?, ?, 0, 1000, ?, ?, 400, 300, ?, ?, 0)
                        """,
                    arguments: [row, position, kind.rawValue, state.rawValue, "f\(row)-\(position)", name, kind == .file ? "application/pdf" : "image/jpeg"]
                )
            }
        }

        func page(_ tab: GalleryTab, after: GalleryCursor? = nil, includeHidden: Bool = false) async throws -> GalleryPage {
            let chat = chat, me = me
            return try await store.read { db in
                try MessagesEngine.galleryPage(
                    tab, conversation: chat, after: after, includeHidden: includeHidden, me: me.uuidString, nowMs: 1_800_000_000_000, directory: nil, in: db
                )
            }
        }

        /// A page as `page` reads it, with the instructions the read took on the store's thread
        /// (nil on a host that does not count them).
        func pageCost(_ tab: GalleryTab, after: GalleryCursor? = nil) async throws -> (page: GalleryPage, instructions: Double?) {
            let chat = chat, me = me
            return try await store.read { db in
                try ThreadInstructions.measure {
                    try MessagesEngine.galleryPage(
                        tab, conversation: chat, after: after, includeHidden: false, me: me.uuidString, nowMs: 1_800_000_000_000, directory: nil, in: db
                    )
                }
            }
        }

        /// One item as `item` reads it, with the instructions the read took on the store's thread.
        func itemCost(_ key: String) async throws -> (item: GalleryItem?, instructions: Double?) {
            let chat = chat, me = me
            return try await store.read { db in
                try ThreadInstructions.measure {
                    try MessagesEngine.galleryItem(key: key, conversation: chat, me: me.uuidString, nowMs: 1_800_000_000_000, directory: nil, in: db)
                }
            }
        }

        /// One item as the store has it now (the gallery's gate).
        func item(_ key: String) async throws -> GalleryItem? {
            let chat = chat, me = me
            return try await store.read { db in
                try MessagesEngine.galleryItem(key: key, conversation: chat, me: me.uuidString, nowMs: 1_800_000_000_000, directory: nil, in: db)
            }
        }

        /// Every page of a tab, in order.
        func all(_ tab: GalleryTab, includeHidden: Bool = false) async throws -> [GalleryItem] {
            var items = [GalleryItem]()
            var cursor: GalleryCursor?
            repeat {
                let page = try await page(tab, after: cursor, includeHidden: includeHidden)
                items += page.items
                cursor = page.next
            } while cursor != nil
            return items
        }

        func findLinks() async throws {
            try await store.write { db in
                while try MessagesEngine.findGalleryLinks(conversationRow: nil, in: db) > 0 {}
            }
        }

        func pinned(_ tab: GalleryTab, includeHidden: Bool = false) async throws -> (items: [GalleryItem], gone: [String]) {
            let chat = chat, me = me
            return try await store.read { db in
                try MessagesEngine.galleryPinned(
                    tab, conversation: chat, includeHidden: includeHidden, me: me.uuidString, nowMs: 1_800_000_000_000, directory: nil, in: db
                )
            }
        }

        func pin(_ key: String) async throws {
            let chat = chat
            try await store.write { db in try MessagesEngine.keepSettings([.galleryPin(chat.uuidString, key, true)], in: db) }
        }
    }

    // MARK: Pages

    @Test func mediaPagesNewestFirstWithNoRepeatAndNoOtherKind() async throws {
        var world = try World()
        try await world.setUp()
        var expected = [String]()
        for i in 0..<150 {
            let m = try await world.message(kind: .media)
            // Every third message holds two pictures, a video second.
            try await world.attach(m.row, kind: .photo, position: 0)
            expected.append(MessagesEngine.galleryKey(message: m.client, attachment: 0))
            if i % 3 == 0 {
                try await world.attach(m.row, kind: .video, position: 1)
                expected.append(MessagesEngine.galleryKey(message: m.client, attachment: 1))
            }
            try await world.message(kind: .text, body: "between \(i)")
            if i % 10 == 0 {
                let f = try await world.message(kind: .file)
                try await world.attach(f.row, kind: .file, position: 0, name: "doc\(i).pdf")
            }
        }
        // The other chat's never show.
        let elsewhere = try await world.message(kind: .media, conversation: 2)
        try await world.attach(elsewhere.row, kind: .photo, position: 0)

        let first = try await world.page(.media)
        #expect(first.next != nil)
        let items = try await world.all(.media)
        // Newest message first, its items in their order.
        var newestFirst = [String]()
        var group = [String]()
        var lastMessage: String?
        for key in expected {
            let message = String(key.prefix { $0 != "/" })
            if message != lastMessage, !group.isEmpty {
                newestFirst.insert(contentsOf: group, at: 0)
                group = []
            }
            group.append(key)
            lastMessage = message
        }
        newestFirst.insert(contentsOf: group, at: 0)
        #expect(items.map(\.key) == newestFirst)
        #expect(Set(items.map(\.key)).count == items.count)
        #expect(items.allSatisfy { if case .media = $0.content { true } else { false } })
        #expect(try await world.all(.files).count == 15)
    }

    @Test func unsentAndDeletedNeverShow() async throws {
        var world = try World()
        try await world.setUp()
        let kept = try await world.message(kind: .media)
        try await world.attach(kept.row, kind: .photo, position: 0)
        let unsent = try await world.message(kind: .media, state: .unsent)
        try await world.attach(unsent.row, kind: .photo, position: 0)
        let deleted = try await world.message(kind: .media)
        try await world.attach(deleted.row, kind: .photo, position: 0)
        try await world.store.write { db in try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [deleted.row]) }
        #expect(try await world.all(.media).map(\.messageID) == [kept.client.uuidString])
    }

    @Test func markedMessagesStayOutUnlessAskedAndThePageIsToppedUp() async throws {
        var world = try World()
        try await world.setUp()
        var hidden = [ID16]()
        for i in 0..<(MessagesEngine.galleryPageMessages + 10) {
            let m = try await world.message(kind: .media)
            try await world.attach(m.row, kind: .photo, position: 0)
            // The newest 20 are marked hidden.
            if i >= MessagesEngine.galleryPageMessages - 10 { hidden.append(m.client) }
        }
        let chat = world.chat, marked = hidden
        try await world.store.write { db in
            for id in marked {
                try db.execute(sql: "INSERT INTO hidden_mark (conversation, message) VALUES (?, ?)", arguments: [chat.uuidString, id.uuidString])
            }
        }
        let first = try await world.page(.media)
        #expect(first.items.count == MessagesEngine.galleryPageMessages - 10, "every message left that is not hidden, in one page")
        #expect(first.items.allSatisfy { !hidden.map(\.uuidString).contains($0.messageID) })
        let all = try await world.all(.media, includeHidden: true)
        #expect(all.count == MessagesEngine.galleryPageMessages + 10)
        #expect(all.filter(\.isMarkedHidden).count == hidden.count)
    }

    /// Each tab's page searches its own index, never the chat's whole run of messages.
    @Test func everyPageSearchesItsOwnIndex() async throws {
        let world = try World()
        try await world.setUp()
        for (tab, index) in [(GalleryTab.media, "message_on_media"), (.files, "message_on_file"), (.links, "gallery_link_on_conversation")] {
            let sql = MessagesEngine.gallerySQL(tab)
            let plan = try await world.store.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: [1, Int64.max, Int64.max, Int64.max, 40]).map { $0["detail"] as String }
            }
            #expect(plan.contains { $0.contains("USING INDEX \(index)") || $0.contains("USING COVERING INDEX \(index)") }, "\(tab): \(plan)")
            #expect(!plan.contains { $0.contains("message_on_conversation_sort") }, "\(tab): \(plan)")
        }
    }

    // MARK: Links

    @Test func linksAreFoundInWordsAndCardsOnceEachNewestFirst() async throws {
        var world = try World()
        try await world.setUp()
        let card = try await world.message(kind: .card, body: "look https://example.com/post/1 and www.example.org", card: "https://example.com/post/1")
        try await world.message(kind: .text, body: "no address here. none at all")
        let words = try await world.message(kind: .text, body: "see https://apple.com/iphone, and http://old.example.org too")
        try await world.message(kind: .text, body: "a mail me@example.com and ftp://files.example.com stay out")
        try await world.findLinks()
        let links = try await world.all(.links)
        // By host and path: the system's detector picks the scheme for a bare address (http on
        // one Mac, https on another; tier 1, 2026-12-11).
        let urls = links.compactMap { if case .link(let l) = $0.content { (l.url.host() ?? "") + l.url.path() } else { nil } }
        #expect(urls == ["old.example.org", "apple.com/iphone", "www.example.org", "example.com/post/1"])
        let cardItem = links.first { $0.messageID == card.client.uuidString && { if case .link(let l) = $0.content { l.isCard } else { false } }($0) }
        if case .link(let l)? = cardItem?.content { #expect(l.title == "A post") } else { Issue.record("the card's address is a link") }
        #expect(links.filter { $0.messageID == words.client.uuidString }.count == 2)
        // Hide Media covers every link of a card's message, the one in its words too; a text
        // message's links it does not (review round 4).
        let cardLinks = links.filter { $0.messageID == card.client.uuidString }
        #expect(cardLinks.allSatisfy { $0.messageCarriesMedia })
        #expect(links.filter { $0.messageID == words.client.uuidString }.allSatisfy { !$0.messageCarriesMedia })
    }

    @Test func anEditAnUnsendAndADeleteChangeTheLinks() async throws {
        var world = try World()
        try await world.setUp()
        let edited = try await world.message(kind: .text, body: "https://one.example.com")
        let unsent = try await world.message(kind: .text, body: "https://two.example.com")
        let deleted = try await world.message(kind: .text, body: "https://three.example.com")
        try await world.findLinks()
        #expect(try await world.all(.links).count == 3)
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET body = ? WHERE id = ?", arguments: ["now https://four.example.com", edited.row])
            try db.execute(sql: "UPDATE message SET state = 4, body = NULL WHERE id = ?", arguments: [unsent.row])
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [deleted.row])
        }
        // The edit's old address is gone at once; its new one is found on the next pass.
        #expect(try await world.all(.links).isEmpty)
        try await world.findLinks()
        let urls = try await world.all(.links).compactMap { if case .link(let l) = $0.content { l.url.host() } else { nil } }
        #expect(urls == ["four.example.com"])
    }

    /// A member named like a site ("www.robin.org") mentioned in a message is the person, as the
    /// bubble draws it, never a link; the same words with no mention are a link. A change of
    /// the mentions alone (a caption's ranges trimmed to fit) reads the message again. The name
    /// starts with www.: the system's detector does not take "robin.dev" alone (tier 1,
    /// 2026-12-11), so a mention could not cover it.
    @Test func aMentionNamedLikeASiteIsNoLink() async throws {
        var world = try World()
        try await world.setUp()
        let body = "thanks www.robin.org see https://apple.com"
        let mentioned = try await world.message(kind: .text, body: body)
        let ana = world.ana
        let start = (body as NSString).range(of: "www.robin.org").location
        let stored = try #require(StoredMentions.bind([MentionRange(account: ana, start: start, length: 13)], to: body))
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET mentions = ? WHERE id = ?", arguments: [stored, mentioned.row])
        }
        try await world.message(kind: .text, body: "www.robin.org is a site")
        try await world.findLinks()
        let found = try await world.all(.links).map { item -> String in
            guard case .link(let l) = item.content else { return "" }
            return item.messageID + " " + (l.url.host() ?? "")
        }
        #expect(found.filter { $0.hasPrefix(mentioned.client.uuidString) } == [mentioned.client.uuidString + " apple.com"])
        #expect(found.contains { $0.hasSuffix(" www.robin.org") }, "unmentioned, the words are a link")
        // The mention taken away (the ranges alone change): the next pass finds the address.
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET mentions = NULL WHERE id = ?", arguments: [mentioned.row])
        }
        try await world.findLinks()
        let after = try await world.all(.links).filter { $0.messageID == mentioned.client.uuidString }
        #expect(after.count == 2)
    }

    @Test func theMigrationFindsWhatWasThereBefore() async throws {
        // Messages stored before the gallery: the migration queued them (`gallery_link_todo`).
        var world = try World()
        try await world.setUp()
        try await world.message(kind: .text, body: "https://before.example.com")
        let waiting = try await world.store.read { db in try db.int("SELECT count(*) FROM gallery_link_todo") }
        #expect(waiting == 1)
        try await world.findLinks()
        #expect(try await world.all(.links).count == 1)
        let left = try await world.store.read { db in try db.int("SELECT count(*) FROM gallery_link_todo") }
        #expect(left == 0)
    }

    // MARK: Pins

    @Test func pinsShowFirstNewestPinFirstAndOnlyInTheirTab() async throws {
        var world = try World()
        try await world.setUp()
        let a = try await world.message(kind: .media)
        try await world.attach(a.row, kind: .photo, position: 0)
        try await world.attach(a.row, kind: .photo, position: 1)
        let b = try await world.message(kind: .media)
        try await world.attach(b.row, kind: .video, position: 0)
        let link = try await world.message(kind: .text, body: "https://pinned.example.com")
        try await world.findLinks()
        let first = MessagesEngine.galleryKey(message: a.client, attachment: 1)
        let second = MessagesEngine.galleryKey(message: b.client, attachment: 0)
        let address = MessagesEngine.galleryKey(message: link.client, link: "https://pinned.example.com")
        try await world.pin(first)
        try await world.pin(address)
        try await world.pin(second)
        #expect(try await world.pinned(.media).items.map(\.key) == [second, first])
        #expect(try await world.pinned(.links).items.map(\.key) == [address])
        #expect(try await world.pinned(.files).items.isEmpty)
        #expect(try await world.all(.media).filter(\.isPinned).map(\.key).sorted() == [first, second].sorted())
        // A pin again moves it to the newest.
        try await world.pin(first)
        #expect(try await world.pinned(.media).items.map(\.key) == [first, second])
    }

    @Test func aPinBeforeItsMessageWaitsAndAGoneOneIsDropped() async throws {
        var world = try World()
        try await world.setUp()
        let early = ID16.random()
        try await world.pin(MessagesEngine.galleryKey(message: early, attachment: 0))
        let waiting = try await world.pinned(.media)
        #expect(waiting.items.isEmpty && waiting.gone.isEmpty, "not here yet: kept, nothing shown")

        let unsent = try await world.message(kind: .media)
        try await world.attach(unsent.row, kind: .photo, position: 0)
        let unsentKey = MessagesEngine.galleryKey(message: unsent.client, attachment: 0)
        try await world.pin(unsentKey)
        try await world.store.write { db in try db.execute(sql: "UPDATE message SET state = 4 WHERE id = ?", arguments: [unsent.row]) }

        let deleted = try await world.message(kind: .media, author: 2)
        try await world.attach(deleted.row, kind: .photo, position: 0)
        let deletedKey = MessagesEngine.galleryKey(message: deleted.client, attachment: 0)
        try await world.pin(deletedKey)
        let target = MessagesEngine.historyTarget(world.chat, world.ana, deleted.client)
        try await world.store.write { db in
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [deleted.row])
            try db.execute(sql: "INSERT INTO message_deleted (target, seq, at) VALUES (?, 1, 1)", arguments: [target])
        }
        let read = try await world.pinned(.media)
        #expect(read.items.isEmpty)
        #expect(Set(read.gone) == [unsentKey, deletedKey])
    }

    @Test func theRecordCarriesPinsPerChatUpToItsLimit() {
        let chat = ID16.random().uuidString
        var record: [String: Any] = [:]
        let keys = (0..<FixedChoices.messagesGalleryPinsSynced).map { MessagesEngine.galleryKey(message: .random(), attachment: Int64($0 % 3)) }
        for key in keys { MessagesEngine.apply(.galleryPin(chat, key, true), to: &record) }
        #expect(MessagesEngine.galleryPinCount((record["gallery_pins"] as? [String: Any]) ?? [:]) == keys.count)
        // Full: one more stays out (the phone keeps it); a pin again still moves to the newest.
        MessagesEngine.apply(.galleryPin(chat, MessagesEngine.galleryKey(message: .random(), attachment: 0), true), to: &record)
        MessagesEngine.apply(.galleryPin(chat, keys[0], true), to: &record)
        let list = ((record["gallery_pins"] as? [String: Any])?[chat] as? [String]) ?? []
        #expect(list.count == keys.count && list.last == keys[0])
        // Unpin removes; the last one of a chat removes the chat.
        for key in keys { MessagesEngine.apply(.galleryPin(chat, key, false), to: &record) }
        #expect(((record["gallery_pins"] as? [String: Any]) ?? [:]).isEmpty)
    }

    /// The record with every list at its limit still seals (64 KiB): 200 pins over 20 chats, 500
    /// hidden marks over 20 chats, 300 people's keys.
    @Test func aFullRecordStillSeals() throws {
        var record: [String: Any] = ["read_receipts": true, "gen": 123_456]
        let pinChats = (0..<20).map { _ in ID16.random().uuidString }
        for i in 0..<FixedChoices.messagesGalleryPinsSynced {
            let key = i % 2 == 0
                ? MessagesEngine.galleryKey(message: .random(), attachment: Int64(i % 10))
                : MessagesEngine.galleryKey(message: .random(), link: "https://example.com/\(i)")
            MessagesEngine.apply(.galleryPin(pinChats[i % 20], key, true), to: &record)
        }
        let markChats = (0..<20).map { _ in ID16.random().uuidString }
        for i in 0..<FixedChoices.messagesHiddenSyncedMarks {
            MessagesEngine.apply(.hideMessage(markChats[i % 20], ID16.random().uuidString, true), to: &record)
        }
        for _ in 0..<300 {
            MessagesEngine.apply(.trust(ID16.random().uuidString, key: String(repeating: "k", count: 22), verified: true), to: &record)
        }
        for _ in 0..<9 { MessagesEngine.apply(.pin(ID16.random().uuidString, true), to: &record) }
        let keys = AccountData.Keys(AccountKey(), account: .random())
        let data = MessagesEngine.settingsData(record)
        // Seals, or the test throws.
        _ = try keys.sealSettings(data)
        // The pins' share, for the design's budget (§7.2).
        let pinsOnly = MessagesEngine.settingsData(["gallery_pins": record["gallery_pins"] ?? [:]]).count
        #expect(pinsOnly < 14_000, "200 pins: \(pinsOnly) bytes")
    }

    @Test func settingsCanSealMatchesSealSettingsBoundary() throws {
        let keys = AccountData.Keys(AccountKey(), account: .random())
        #expect(!AccountData.settingsCanSeal(jsonBytes: -1))
        #expect(AccountData.settingsCanSeal(jsonBytes: 0))
        _ = try keys.sealSettings(Data())
        let maxJSON = 64_507
        #expect(AccountData.settingsCanSeal(jsonBytes: maxJSON))
        #expect(try keys.sealSettings(Data(count: maxJSON)).count <= AccountData.settingsMaxBlobBytes)
        #expect(!AccountData.settingsCanSeal(jsonBytes: maxJSON + 1))
        #expect(throws: AccountData.SealError.tooLarge) { _ = try keys.sealSettings(Data(count: maxJSON + 1)) }
    }

    /// `gallery_pin_at` tracks when each synced pin was pinned, removes entries on unpin, treats
    /// missing times from older records as older than any known time, and breaks ties by record
    /// order across synced and local-only pins.
    @Test func galleryPinTimesOrderAcrossKindsWithUnknownOldestAndRecordOrderOnTies() async throws {
        var world = try World()
        try await world.setUp()
        let m1 = try await world.message(kind: .media)
        let m2 = try await world.message(kind: .media)
        let m3 = try await world.message(kind: .media)
        let m4 = try await world.message(kind: .media)
        for m in [m1, m2, m3, m4] { try await world.attach(m.row, kind: .photo, position: 0) }
        let kLegacy = MessagesEngine.galleryKey(message: m1.client, attachment: 0)
        let kLocal = MessagesEngine.galleryKey(message: m2.client, attachment: 0)
        let kTieOlder = MessagesEngine.galleryKey(message: m3.client, attachment: 0)
        let kTieNewer = MessagesEngine.galleryKey(message: m4.client, attachment: 0)
        let chat = world.chat.uuidString

        var record: [String: Any] = [:]
        MessagesEngine.apply(.galleryPin(chat, kLegacy, true), to: &record)
        MessagesEngine.apply(.galleryPin(chat, kTieOlder, true, at: 2_000), to: &record)
        MessagesEngine.apply(.galleryPin(chat, kTieNewer, true, at: 2_000), to: &record)
        let times = MessagesEngine.galleryPinTimes(in: record)
        #expect(times[kLegacy] == nil)
        #expect(times[kTieOlder] == 2_000 && times[kTieNewer] == 2_000)

        let synced = ((record["gallery_pins"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? [String] }
        try await world.store.write { db in
            try db.execute(
                sql: "INSERT INTO gallery_pin (conversation, item, pinned_order, local_only, pinned_at) VALUES (?, ?, 50, 1, 1500)",
                arguments: [chat, kLocal]
            )
            _ = try MessagesEngine.applyGalleryPins(synced, times: times, in: db)
        }
        // Newest first: tied remote pins at 2000 in record order (kTieNewer before kTieOlder),
        // then local-only at 1500, then legacy unknown-time pin last.
        #expect(try await world.pinned(.media).items.map(\.key) == [kTieNewer, kTieOlder, kLocal, kLegacy])

        // Unpin removes the item from `gallery_pin_at` as well.
        MessagesEngine.apply(.galleryPin(chat, kTieOlder, false), to: &record)
        let timesAfter = MessagesEngine.galleryPinTimes(in: record)
        #expect(timesAfter[kTieOlder] == nil && timesAfter[kTieNewer] == 2_000)
    }

    @Test func applyingTheRecordMirrorsItsPinsAndKeepsThisPhonesOwn() async throws {
        var world = try World()
        try await world.setUp()
        let a = try await world.message(kind: .media)
        try await world.attach(a.row, kind: .photo, position: 0)
        let b = try await world.message(kind: .media)
        try await world.attach(b.row, kind: .photo, position: 0)
        let ka = MessagesEngine.galleryKey(message: a.client, attachment: 0)
        let kb = MessagesEngine.galleryKey(message: b.client, attachment: 0)
        let chat = world.chat.uuidString
        try await world.store.write { db in
            try db.execute(sql: "INSERT INTO gallery_pin (conversation, item, pinned_order, local_only) VALUES (?, ?, 5, 1)", arguments: [chat, kb])
        }
        let changed = try await world.store.write { db in try MessagesEngine.applyGalleryPins([chat: [ka]], in: db) }
        #expect(changed == [chat])
        // The account's first, this phone's own after it (newest last).
        #expect(try await world.pinned(.media).items.map(\.key) == [kb, ka])
        // Another phone unpinned it: gone here too; this phone's own stays.
        _ = try await world.store.write { db in try MessagesEngine.applyGalleryPins([:], in: db) }
        #expect(try await world.pinned(.media).items.map(\.key) == [kb])
    }

    /// A pin still on its way stays through a record read before it (review round 1), and an
    /// unpin on its way keeps it away.
    @Test func pendingPinsStayOnTopOfAnOlderRecord() async throws {
        var world = try World()
        try await world.setUp()
        let a = try await world.message(kind: .media)
        try await world.attach(a.row, kind: .photo, position: 0)
        let b = try await world.message(kind: .media)
        try await world.attach(b.row, kind: .photo, position: 0)
        let ka = MessagesEngine.galleryKey(message: a.client, attachment: 0)
        let kb = MessagesEngine.galleryKey(message: b.client, attachment: 0)
        let chat = world.chat.uuidString
        _ = try await world.store.write { db in try MessagesEngine.applyGalleryPins([chat: [kb]], in: db) }
        let pending: [MessagesEngine.SettingsOp] = [.galleryPin(chat, ka, true), .galleryPin(chat, kb, false)]
        _ = try await world.store.write { db in try MessagesEngine.applyGalleryPins([chat: [kb]], pending: pending, in: db) }
        #expect(try await world.pinned(.media).items.map(\.key) == [ka])
    }

    /// A clear takes the pins of the messages it removes, and of ones deleted for me before it,
    /// out of the account's pins; a pin of a message not here yet stays (review round 1).
    @Test func aClearUnpinsWhatItRemoves() async throws {
        var world = try World()
        try await world.setUp()
        let old = try await world.message(kind: .media)
        try await world.attach(old.row, kind: .photo, position: 0)
        let deleted = try await world.message(kind: .media)
        let newer = try await world.message(kind: .media)
        try await world.attach(newer.row, kind: .photo, position: 0)
        let keys = [old, deleted, newer].map { MessagesEngine.galleryKey(message: $0.client, attachment: 0) }
        let early = MessagesEngine.galleryKey(message: .random(), attachment: 0)
        for key in keys + [early] { try await world.pin(key) }
        let target = MessagesEngine.historyTarget(world.chat, world.ana, deleted.client)
        try await world.store.write { db in
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [deleted.row])
            try db.execute(sql: "INSERT INTO message_deleted (target, seq, at) VALUES (?, 1, 1)", arguments: [target])
            try db.execute(sql: "DELETE FROM engine_value WHERE key = 'settings.pending'")
        }
        let chat = world.chat
        let through: UInt64 = 10 // the first message's seq (sort keys go up by 10)
        try await world.store.write { db in try MessagesEngine.unpinCleared(1, server: chat, through: through, in: db) }
        let pending = try await world.store.read { db in
            (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: $0) } ?? []
        }
        #expect(Set(pending.compactMap { op -> String? in
            if case .galleryPin(_, let item, false, _) = op { return item }
            return nil
        }) == [keys[0], keys[1]])
        let left = try await world.store.read { db in try Row.fetchAll(db, sql: "SELECT item FROM gallery_pin").map { $0["item"] as String } }
        #expect(Set(left) == [keys[2], early])
    }

    /// An unsend or a delete, on any path, frees its pins' places: the store's triggers note the
    /// message and the next drain unpins it; a message written again under its id keeps its pin
    /// (review round 3).
    @Test func unsentAndDeletedPinsAreDroppedWithoutOpeningTheGallery() async throws {
        var world = try World()
        try await world.setUp()
        let unsent = try await world.message(kind: .media)
        let deleted = try await world.message(kind: .media)
        let rewritten = try await world.message(kind: .media)
        let keys = [unsent, deleted, rewritten].map { MessagesEngine.galleryKey(message: $0.client, attachment: 0) }
        for key in keys { try await world.pin(key) }
        let chat = world.chat.uuidString
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET state = 4 WHERE id = ?", arguments: [unsent.row])
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [deleted.row])
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [rewritten.row])
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, kind, state)
                    VALUES (1, 2, ?, 999, 999, 0, 0, 1, 2)
                    """,
                arguments: [rewritten.client.bytes]
            )
        }
        let ops = try await world.store.write { db in try MessagesEngine.gonePins(in: db) }
        #expect(Set(ops.compactMap { op -> String? in
            if case .galleryPin(chat, let item, false, _) = op { return item }
            return nil
        }) == [keys[0], keys[1]])
        // Drained: nothing left to note.
        let again = try await world.store.write { db in try MessagesEngine.gonePins(in: db) }
        #expect(again.isEmpty)
    }

    /// A pinned link an edit takes out of its message is unpinned when the message is read
    /// again, so it stops taking a place in the account's 200 with no item left to unpin it
    /// from; a pinned link the edit keeps stays (independent review 7).
    @Test func anEditThatDropsAPinnedLinkUnpinsIt() async throws {
        var world = try World()
        try await world.setUp()
        let message = try await world.message(kind: .text, body: "https://one.example.com and https://two.example.com")
        try await world.findLinks()
        var byHost = [String: String]()
        for item in try await world.all(.links) {
            if case .link(let link) = item.content, let host = link.url.host() { byHost[host] = item.key }
        }
        let one = try #require(byHost["one.example.com"]), two = try #require(byHost["two.example.com"])
        try await world.pin(one)
        try await world.pin(two)
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET body = ? WHERE id = ?", arguments: ["just https://two.example.com", message.row])
        }
        let chat = world.chat.uuidString
        let scan = try await world.store.write { db in try MessagesEngine.scanGalleryLinks(conversationRow: nil, in: db) }
        #expect(scan.unpinned.compactMap { op -> String? in
            if case .galleryPin(chat, let item, false, _) = op { return item }
            return nil
        } == [one])
        #expect(try await world.pinned(.links).items.map(\.key) == [two])
        // Noted for the account's record, as any unpin.
        let pending = try await world.store.read { db in try db.engineValue("settings.pending") }
        let ops = try JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: try #require(pending))
        #expect(ops.contains { if case .galleryPin(chat, one, false, _) = $0 { true } else { false } })
        // Its last link edited into plain words (no "." or "://" left): it is still read again,
        // as it had links, and that pin goes too (reviews code-11, indep-8).
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET body = ? WHERE id = ?", arguments: ["never mind", message.row])
        }
        let last = try await world.store.write { db in try MessagesEngine.scanGalleryLinks(conversationRow: nil, in: db) }
        #expect(last.unpinned.compactMap { op -> String? in
            if case .galleryPin(chat, let item, false, _) = op { return item }
            return nil
        } == [two])
        #expect(try await world.pinned(.links).items.isEmpty)
        #expect(try await world.all(.links).isEmpty)
        // A message with no links that stays without (a typo fixed) is not queued.
        let plain = try await world.message(kind: .text, body: "hello")
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET body = ? WHERE id = ?", arguments: ["hello there", plain.row])
        }
        let queued = try await world.store.read { db in try Int64.fetchOne(db, sql: "SELECT count(*) FROM gallery_link_todo") }
        #expect(queued == 0)
    }

    /// A link's pin is kept only while its address is in the message as it is now: an edit
    /// waiting to be read, or read, that took it out refuses the pin (independent review 9).
    @Test func aLinkAnEditTookOutCannotBePinned() async throws {
        var world = try World()
        try await world.setUp()
        let message = try await world.message(kind: .text, body: "https://one.example.com and https://two.example.com")
        try await world.findLinks()
        var byHost = [String: String]()
        for item in try await world.all(.links) {
            if case .link(let link) = item.content, let host = link.url.host() { byHost[host] = item.key }
        }
        let one = try #require(byHost["one.example.com"]), two = try #require(byHost["two.example.com"])
        let chat = world.chat.uuidString, client = message.client, store = world.store
        func here(_ key: String) async throws -> Bool {
            try await store.read { db in try MessagesEngine.galleryPinStillHere(chat: chat, message: client, key: key, in: db) }
        }
        #expect(try await here(one))
        #expect(try await here(two))
        #expect(MessagesEngine.isGalleryLinkKey(one) && !MessagesEngine.isGalleryLinkKey(MessagesEngine.galleryKey(message: client, attachment: 0)))
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET body = ? WHERE id = ?", arguments: ["just https://two.example.com", message.row])
        }
        // The edit is waiting to be read: neither is pinned on the old words.
        #expect(try await !here(one))
        #expect(try await !here(two))
        try await world.store.write { db in _ = try MessagesEngine.scanGalleryLinks(conversationRow: nil, onlyMessage: message.row, in: db) }
        #expect(try await !here(one), "the address the edit took out")
        #expect(try await here(two), "the one still there")
    }

    /// The gate's one-item read of a link reads that message's waiting addresses alone: the
    /// chat's other waiting messages stay waiting (review code-11).
    @Test func oneLinkReadScansOnlyItsOwnMessage() async throws {
        var world = try World()
        try await world.setUp()
        let mine = try await world.message(kind: .text, body: "see https://mine.example.com")
        let other = try await world.message(kind: .text, body: "and https://other.example.com")
        let scan = try await world.store.write { db in
            try MessagesEngine.scanGalleryLinks(conversationRow: 1, onlyMessage: mine.row, in: db)
        }
        #expect(scan.read == 1)
        let waiting = try await world.store.read { db in try Int64.fetchAll(db, sql: "SELECT message_id FROM gallery_link_todo") }
        #expect(waiting == [other.row])
        // Its pins are read by their key's range, not by a scan of the chat's (review code-12).
        let plan = try await world.store.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + MessagesEngine.galleryLinkPinsSQL, arguments: ["c", "a/l", "a/m"])
                .map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("PRIMARY KEY (conversation=? AND item>? AND item<?)") }, "\(plan)")
    }

    /// On disk: a pin and a page survive closing and opening the store again (a relaunch).
    @Test func pinsAndPagesSurviveAReopenOnDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-gallery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var world = try World(directory: directory)
        try await world.setUp()
        let m = try await world.message(kind: .media)
        try await world.attach(m.row, kind: .photo, position: 0)
        let key = MessagesEngine.galleryKey(message: m.client, attachment: 0)
        try await world.pin(key)
        world.store.close()
        let reopened = try MessagesStore.open(directory: directory)
        let chat = world.chat, me = world.me
        let pinned = try await reopened.read { db in
            try MessagesEngine.galleryPinned(.media, conversation: chat, includeHidden: true, me: me.uuidString, nowMs: 1_800_000_000_000, directory: nil, in: db)
        }
        #expect(pinned.items.map(\.key) == [key])
        let page = try await reopened.read { db in
            try MessagesEngine.galleryPage(.media, conversation: chat, after: nil, includeHidden: true, me: me.uuidString, nowMs: 1_800_000_000_000, directory: nil, in: db)
        }
        #expect(page.items.count == 1)
        reopened.close()
    }

    // MARK: A large chat

    /// The 3,000-item chat (design §9): each page reads in a few milliseconds wherever it starts.
    /// The gate's one-item read answers the item as the store has it now: each tab's kind, and
    /// nothing for an unsent or deleted message or a key it never had.
    @Test func oneItemReadsAsTheStoreHasIt() async throws {
        var world = try World()
        try await world.setUp()
        let photo = try await world.message(kind: .media)
        try await world.attach(photo.row, kind: .photo, position: 0)
        let file = try await world.message(kind: .file)
        try await world.attach(file.row, kind: .file, position: 0, name: "plan.pdf")
        try await world.message(kind: .text, body: "see https://example.com/a")
        let gone = try await world.message(kind: .media)
        try await world.attach(gone.row, kind: .photo, position: 0)
        let deleted = try await world.message(kind: .media)
        try await world.attach(deleted.row, kind: .photo, position: 0)
        try await world.findLinks()
        let media = try await world.all(.media)
        let link = try #require(try await world.all(.links).first)
        let fileItem = try #require(try await world.all(.files).first)
        let photoKey = MessagesEngine.galleryKey(message: photo.client, attachment: 0)
        #expect(try await world.item(photoKey)?.key == photoKey)
        #expect(try await world.item(fileItem.key)?.key == fileItem.key)
        #expect(try await world.item(link.key)?.key == link.key)
        #expect(media.count == 3)
        // Unsent, deleted, and a position the message never had.
        try await world.store.write { db in
            try db.execute(sql: "UPDATE message SET state = ? WHERE id = ?", arguments: [StoredMessageState.unsent.rawValue, gone.row])
            try db.execute(sql: "DELETE FROM attachment WHERE message_id = ?", arguments: [deleted.row])
            try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [deleted.row])
        }
        #expect(try await world.item(MessagesEngine.galleryKey(message: gone.client, attachment: 0)) == nil)
        #expect(try await world.item(MessagesEngine.galleryKey(message: deleted.client, attachment: 0)) == nil)
        #expect(try await world.item(MessagesEngine.galleryKey(message: photo.client, attachment: 5)) == nil)
        #expect(try await world.item("not a key") == nil)
    }

    @Test func aLargeChatPagesQuickly() async throws {
        var world = try World()
        try await world.setUp()
        try await Self.fill(&world, rounds: 1_200)
        let clock = ContinuousClock()
        let started = clock.now
        try await world.findLinks()
        let linkPass = clock.now - started
        var times = [Duration]()
        var pageWork = [Double]()
        var count = 0
        var cursor: GalleryCursor?
        repeat {
            let t0 = clock.now
            let (page, work) = try await world.pageCost(.media, after: cursor)
            times.append(clock.now - t0)
            if let work { pageWork.append(work) }
            count += page.items.count
            cursor = page.next
        } while cursor != nil
        #expect(count == 2_400)
        let slowest = times.max() ?? .zero
        print("gallery 3000: \(times.count) media pages, slowest \(slowest), link finder first pass over 7,400 messages \(linkPass)")
        #expect(slowest < .milliseconds(150), "a page: \(slowest)")
        // The gate reads one item, whatever is loaded: each tab's, from the newest to the oldest.
        // Its cost is the instructions of the read itself (wall time measured the store's queue on
        // a loaded Mac: 8.6 to 16.7 ms against an 8 ms bound in 3 of 12 full runs, 2026-12-15),
        // and it must not grow with the chat: the heaviest item here against the heaviest in a
        // chat 100 times smaller. One item that read like a page, or a pass over the tab, would
        // cost 10 to 300 times more here; a read of that one message costs the same in both. (A
        // bound of a tenth of a page's instructions sat at the iOS simulator's own ratio, 9.8 to
        // 10.4, and failed the gate on b97 with no change to the read, 2026-12-17.)
        let large = try await Self.itemReads(world)
        var small = try World()
        try await small.setUp()
        try await Self.fill(&small, rounds: 12)
        try await small.findLinks()
        let few = try await Self.itemReads(small)
        let slowestItem = large.times.max() ?? .zero
        try #require(
            !pageWork.isEmpty && pageWork.count == times.count && large.work.count == large.times.count && few.work.count == few.times.count,
            "this host counts a thread's instructions"
        )
        let pageMedian = pageWork.sorted()[pageWork.count / 2]
        let heaviestItem = large.work.max() ?? .infinity, heaviestSmall = few.work.max() ?? .infinity
        print(
            "gallery 3000 gate: \(large.times.count) single-item reads, slowest \(slowestItem); work: heaviest item \(heaviestItem)M instructions "
                + "(\(few.times.count) in a chat of 12 rounds: \(heaviestSmall)M), median page \(pageMedian)M"
        )
        #expect(heaviestItem < 1.5 * heaviestSmall, "one item: \(heaviestItem)M instructions in the large chat against \(heaviestSmall)M in a small one")
        // And a fixed cost: one item stays well under a page (about a tenth on the simulator, a
        // twelfth on macOS); a fifth leaves room for the counts' few percent.
        #expect(heaviestItem * 5 < pageMedian, "one item: \(heaviestItem)M instructions against \(pageMedian)M for a page of the tab")
        #expect(try await world.all(.links).count == 400)
        #expect(try await world.all(.files).count == 200)
    }

    /// `rounds` rounds of a busy chat: two media items each (every fifth a video), a link every
    /// third, a file every sixth, and four lines of chatter.
    static func fill(_ world: inout World, rounds: Int) async throws {
        for i in 0..<rounds {
            let m = try await world.message(kind: .media)
            try await world.attach(m.row, kind: i % 5 == 0 ? .video : .photo, position: 0)
            try await world.attach(m.row, kind: .photo, position: 1)
            if i % 3 == 0 { try await world.message(kind: .text, body: "https://example.com/\(i) and more words. then some") }
            if i % 6 == 0 {
                let f = try await world.message(kind: .file)
                try await world.attach(f.row, kind: .file, position: 0, name: "file\(i).pdf")
            }
            for j in 0..<4 { try await world.message(kind: .text, body: "chatter \(i) \(j)") }
        }
    }

    /// The gate's single-item reads over each tab, about 20 per tab from the newest to the
    /// oldest: each read's wall time and instructions (none on a host that does not count them).
    static func itemReads(_ world: World) async throws -> (times: [Duration], work: [Double]) {
        let clock = ContinuousClock()
        var times = [Duration](), work = [Double]()
        for tab in [GalleryTab.media, .links, .files] {
            let items = try await world.all(tab)
            for item in stride(from: 0, to: items.count, by: max(1, items.count / 20)).map({ items[$0] }) {
                let t0 = clock.now
                let (read, instructions) = try await world.itemCost(item.key)
                times.append(clock.now - t0)
                if let instructions { work.append(instructions) }
                #expect(read?.key == item.key)
            }
        }
        return (times, work)
    }

    /// `.messagesCommitted` advances `galleryRevisions` (by lowercased conversation id) before
    /// `.messagesChanged` arrives after the network acknowledgement, so open galleries and their
    /// gate never trust a stale applied list after an unsend has committed.
    @MainActor @Test func messagesCommittedBumpsGalleryRevisionsBeforeMessagesChanged() {
        let service = MessagesService.preview()
        let chat = ID16.random().uuidString.uppercased()
        let key = chat.lowercased()
        #expect(service.galleryRevisions[key] == nil)
        #expect(service.messageChangeCount(for: chat) == 0)

        service.apply(.messagesCommitted(conversationIDs: [chat]))
        #expect(service.messageChangeCount(for: chat) == 1)
        #expect(service.galleryRevisions[key] == 1, "galleryRevisions bumps on .messagesCommitted before .messagesChanged")

        service.apply(.messagesChanged(conversationID: chat))
        #expect(service.messageChangeCount(for: chat) == 2)
        #expect(service.galleryRevisions[key] == 2)
    }
}
