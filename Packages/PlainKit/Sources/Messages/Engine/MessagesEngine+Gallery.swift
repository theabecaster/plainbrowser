import BrowserCore
import CryptoKit
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite

// A chat's gallery (docs/research/chat-gallery-design.md): every photo and video, every web
// address and every file in it, read a page at a time by kind, newest first, with the user's
// pins first. Never the whole thread: each tab has its own index, and a page reads 40 messages.

/// One item of a chat's gallery, as the store holds it.
public struct GalleryItem: Hashable, Sendable {
    public enum Content: Hashable, Sendable {
        /// A photo or a video.
        case media(MessageAttachment)
        case file(MessageAttachment)
        case link(GalleryLink)
    }

    /// The item's name in the account's pins: `<message client id>/a<position>` for a photo, a
    /// video or a file; `<message client id>/l<first 8 hex of SHA-256 of the address>` for a link.
    public let key: String
    /// The message's client id.
    public let messageID: String
    public let conversationID: String
    public var sender: MessageItem.Sender
    public var sentAt: Date
    public var content: Content
    /// The item's message carries a photo, a video, a file or a card: Hide Media covers every
    /// item of it, a link in its caption too.
    public var messageCarriesMedia: Bool
    public var isPinned: Bool
    /// Marked hidden (Hide); a page leaves these out unless asked for them.
    public var isMarkedHidden: Bool
    /// Undo Send is still open for it (the chat's rule, `MessagesEngine.canUnsend`).
    public var canUnsend: Bool
}

/// A web address in a chat: a post card's, or one in a message's words.
public struct GalleryLink: Hashable, Sendable {
    public var url: URL
    /// The card's title (a post's caption, a page's headline); nil for an address in words.
    public var title: String?
    public var isCard: Bool
    /// The card's blurred stand-in and its picture on disk, when it has them.
    public var thumb: Data?
    public var imageFile: URL?
}

/// Where the next page starts: after this message (by `sort_key`, then row) and, for links, this
/// address in it.
public struct GalleryCursor: Hashable, Sendable {
    public var sortKey: Int64
    public var messageRow: Int64
    public var position: Int64

    public init(sortKey: Int64, messageRow: Int64, position: Int64) {
        self.sortKey = sortKey
        self.messageRow = messageRow
        self.position = position
    }
}

public struct GalleryPage: Hashable, Sendable {
    public var items: [GalleryItem]
    /// Nil at the end.
    public var next: GalleryCursor?
}

public enum GalleryTab: String, Hashable, Sendable, CaseIterable {
    case media, links, files
}

extension MessagesEngine {
    /// Messages a page reads (Media and Files). A media message holds up to 10 items.
    nonisolated static let galleryPageMessages = 40
    /// Addresses a Links page reads.
    nonisolated static let galleryPageLinks = 60
    /// Messages the link finder reads in one transaction.
    nonisolated static let galleryLinkBatch = 200

    // MARK: Schema

    /// The gallery migration (design §4.1; `m20.gallery`). One partial index per kind: SQLite uses a partial
    /// index only for a query that repeats its term, so `kind IN (1, 6)` would serve neither tab.
    nonisolated static let gallerySchema = """
        CREATE INDEX message_on_media ON message(conversation_id, sort_key) WHERE kind = 1;
        CREATE INDEX message_on_file ON message(conversation_id, sort_key) WHERE kind = 6;
        CREATE TABLE gallery_link (
          message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
          position INTEGER NOT NULL,
          conversation_id INTEGER NOT NULL,
          sort_key INTEGER NOT NULL,
          url TEXT NOT NULL,
          PRIMARY KEY (message_id, position)
        ) WITHOUT ROWID;
        CREATE INDEX gallery_link_on_conversation ON gallery_link(conversation_id, sort_key, message_id, position);
        CREATE TABLE gallery_link_todo (
          message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
          conversation_id INTEGER NOT NULL
        );
        CREATE INDEX gallery_link_todo_on_conversation ON gallery_link_todo(conversation_id);
        CREATE TRIGGER gallery_link_ai AFTER INSERT ON message
          WHEN new.state != 4 AND (new.kind = 2 OR instr(new.body, '.') > 0 OR instr(new.body, '://') > 0)
        BEGIN
          INSERT OR IGNORE INTO gallery_link_todo (message_id, conversation_id) VALUES (new.id, new.conversation_id);
        END;
        CREATE TRIGGER gallery_link_au AFTER UPDATE OF body, card_url, sort_key, state, mentions ON message
        BEGIN
          INSERT OR IGNORE INTO gallery_link_todo (message_id, conversation_id)
            SELECT new.id, new.conversation_id WHERE new.state != 4 AND (
              new.kind = 2 OR instr(new.body, '.') > 0 OR instr(new.body, '://') > 0
              OR EXISTS (SELECT 1 FROM gallery_link WHERE message_id = new.id));
          DELETE FROM gallery_link WHERE message_id = new.id;
        END;
        INSERT INTO gallery_link_todo (message_id, conversation_id)
          SELECT id, conversation_id FROM message WHERE state != 4 AND (kind = 2 OR instr(body, '.') > 0 OR instr(body, '://') > 0);
        CREATE TABLE gallery_pin (
          conversation TEXT NOT NULL,
          item TEXT NOT NULL,
          pinned_order INTEGER NOT NULL,
          local_only INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (conversation, item)
        ) WITHOUT ROWID;
        CREATE TABLE gallery_pin_gone (
          conversation_id INTEGER NOT NULL,
          client_id BLOB NOT NULL,
          PRIMARY KEY (conversation_id, client_id)
        ) WITHOUT ROWID;
        CREATE TRIGGER gallery_pin_gone_unsent AFTER UPDATE OF state ON message
          WHEN new.state = 4 AND old.state != 4
            AND EXISTS (SELECT 1 FROM conversation c JOIN gallery_pin p ON p.conversation = c.server_id WHERE c.id = new.conversation_id)
        BEGIN
          INSERT OR IGNORE INTO gallery_pin_gone (conversation_id, client_id) VALUES (new.conversation_id, new.client_id);
        END;
        CREATE TRIGGER gallery_pin_gone_deleted AFTER DELETE ON message
          WHEN EXISTS (SELECT 1 FROM conversation c JOIN gallery_pin p ON p.conversation = c.server_id WHERE c.id = old.conversation_id)
        BEGIN
          INSERT OR IGNORE INTO gallery_pin_gone (conversation_id, client_id) VALUES (old.conversation_id, old.client_id);
        END;
        """

    // MARK: Item names

    nonisolated static func galleryKey(message: ID16, attachment position: Int64) -> String {
        message.uuidString + "/a\(position)"
    }

    nonisolated static func galleryKey(message: ID16, link url: String) -> String {
        let digest = SHA256.hash(data: Data(url.utf8))
        return message.uuidString + "/l" + digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// The message a pin names.
    nonisolated static func galleryMessage(ofKey key: String) -> ID16? {
        ID16(uuidString: String(key.prefix { $0 != "/" }))
    }

    // MARK: The link finder

    /// Finds the addresses of messages still to be read (`gallery_link_todo`): the chat's first
    /// when `conversationRow` is given, else any. One transaction per batch; returns how many
    /// messages it read.
    @discardableResult
    nonisolated static func findGalleryLinks(conversationRow: Int64?, limit: Int = galleryLinkBatch, in db: Database) throws -> Int {
        try scanGalleryLinks(conversationRow: conversationRow, limit: limit, in: db).read
    }

    /// `findGalleryLinks`, with the unpins it noted: a pinned link an edit took out of its
    /// message is unpinned, so it stops taking a place in the account's 200 with no item left to
    /// unpin it from (independent review 7).
    nonisolated static func scanGalleryLinks(
        conversationRow: Int64?, onlyMessage: Int64? = nil, limit: Int = galleryLinkBatch, in db: Database
    ) throws -> (read: Int, unpinned: [SettingsOp]) {
        var filters = [String]()
        var values = [Int64]()
        if let conversationRow {
            filters.append("t.conversation_id = ?")
            values.append(conversationRow)
        }
        if let onlyMessage {
            filters.append("t.message_id = ?")
            values.append(onlyMessage)
        }
        values.append(Int64(limit))
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT t.message_id, m.conversation_id, m.sort_key, m.kind, m.state, m.body, m.card_url, m.mentions, m.client_id, c.server_id
                FROM gallery_link_todo t
                JOIN message m ON m.id = t.message_id
                LEFT JOIN conversation c ON c.id = m.conversation_id
                \(filters.isEmpty ? "" : "WHERE " + filters.joined(separator: " AND "))
                LIMIT ?
                """,
            arguments: StatementArguments(values)
        )
        var unpinned = [SettingsOp]()
        for r in rows {
            let id: Int64 = r["message_id"]
            try db.execute(sql: "DELETE FROM gallery_link WHERE message_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM gallery_link_todo WHERE message_id = ?", arguments: [id])
            guard (r["state"] as Int64) != StoredMessageState.unsent.rawValue else { continue }
            var seen = Set<String>()
            var addresses = [String]()
            if (r["kind"] as Int64) == StoredMessageKind.card.rawValue, let card = r["card_url"] as String?, seen.insert(card).inserted {
                addresses.append(card)
            }
            if let body = r["body"] as String? {
                // The bubble's own links: a bare address a mention covers is the person's name
                // (a member called "robin.dev"), never a link (`MentionDisplay.make`).
                let mentions = StoredMentions.ranges(r["mentions"], for: body)
                for link in MessageMentions.links(in: body)
                where !mentions.contains(where: { NSIntersectionRange($0.nsRange, link.range).length > 0 }) && seen.insert(link.url.absoluteString).inserted {
                    addresses.append(link.url.absoluteString)
                }
            }
            for (position, url) in addresses.enumerated() {
                try db.execute(
                    sql: "INSERT INTO gallery_link (message_id, position, conversation_id, sort_key, url) VALUES (?, ?, ?, ?, ?)",
                    arguments: [id, Int64(position), r["conversation_id"] as Int64, r["sort_key"] as Int64, url]
                )
            }
            // Its pinned links that are no longer in it (an edit) go from the pins.
            if let server = r["server_id"] as String?, let blob = r["client_id"] as Data?, let client = ID16(blob: blob) {
                let now = Set(addresses.map { galleryKey(message: client, link: $0) })
                // The message's link pins by a range of the primary key ("<id>/l…" sorts between
                // "<id>/l" and "<id>/m"): only its own are read, never the chat's (review code-12).
                let pinned = try Row.fetchAll(
                    db, sql: galleryLinkPinsSQL, arguments: [server, client.uuidString + "/l", client.uuidString + "/m"]
                ).map { $0["item"] as String }
                unpinned += pinned.filter { !now.contains($0) }.map { .galleryPin(server, $0, false) }
            }
        }
        if !unpinned.isEmpty { try keepSettings(unpinned, in: db) }
        // A todo row whose message went meanwhile cascades; one the join could not see is dropped.
        return (rows.count, unpinned)
    }

    /// One message's link pins: the chat (server id), then the range "<id>/l" to "<id>/m".
    nonisolated static let galleryLinkPinsSQL = "SELECT item FROM gallery_pin WHERE conversation = ? AND item >= ? AND item < ?"

    /// The unpins a scan noted: the chats show it, and the account's record takes it.
    private func syncUnpinned(_ ops: [SettingsOp]) {
        guard !ops.isEmpty else { return }
        for chat in Set(ops.compactMap(\.hiddenConversation)) { emit(.messagesChanged(conversationID: chat)) }
        Task { await self.syncSettings() }
    }

    /// Reads every waiting message of the chat, then returns (the Links tab's first page waits
    /// for it). Off the main thread, in batches.
    func findGalleryLinks(conversationID: String) async {
        guard let store, let conversation = ID16(uuidString: conversationID) else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesGalleryLinks)
        defer { Signposts.signposter.endInterval(Signposts.messagesGalleryLinks, interval) }
        while true {
            let scan = await store.attempt("messages.galleryLinks") { db -> (read: Int, unpinned: [SettingsOp]) in
                guard let row = try db.conversationRowID(conversation) else { return (0, []) }
                return try Self.scanGalleryLinks(conversationRow: row, in: db)
            }
            syncUnpinned(scan?.unpinned ?? [])
            guard let read = scan?.read, read > 0 else { return }
        }
    }

    /// Every chat's waiting messages, one batch at a time with a pause between, while Plain is in
    /// front; one pass per activation.
    func findGalleryLinksInBackground() async {
        guard !galleryLinksRunning else { return }
        galleryLinksRunning = true
        defer { galleryLinksRunning = false }
        while active, let store {
            let scan = await store.attempt("messages.galleryLinksBackground") { db -> (read: Int, unpinned: [SettingsOp]) in
                try Self.scanGalleryLinks(conversationRow: nil, in: db)
            }
            syncUnpinned(scan?.unpinned ?? [])
            guard let read = scan?.read, read > 0 else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: Pages

    /// One page of a tab, newest first, after `cursor`. Marked messages are left out unless
    /// `includeHidden`, and the page is topped up so it still holds a page's worth.
    func galleryPage(_ tab: GalleryTab, conversationID: String, after cursor: GalleryCursor?, includeHidden: Bool) async -> GalleryPage {
        guard let store, let own, let conversation = ID16(uuidString: conversationID) else { return GalleryPage(items: [], next: nil) }
        if tab == .links { await findGalleryLinks(conversationID: conversationID) }
        let directory = attachmentsFolder()
        let me = own.account.uuidString
        let now = nowMs
        let page = try? await store.read { db in
            try Self.galleryPage(
                tab, conversation: conversation, after: cursor, includeHidden: includeHidden, me: me, nowMs: now, directory: directory, in: db
            )
        }
        return page ?? GalleryPage(items: [], next: nil)
    }

    /// One item as the store has it now, its message read alone: nil when the message is gone
    /// (unsent, deleted, cleared) or no longer holds it (an address an edit took out). The
    /// gallery's gate asks this for the item an action names (lead, review code-10): its cost does
    /// not grow with what the gallery has loaded.
    func galleryItem(key: String, conversationID: String) async -> GalleryItem? {
        guard let store, let own, let conversation = ID16(uuidString: conversationID), let message = Self.galleryMessage(ofKey: key) else { return nil }
        // An address waits for its own message's read (an edit since), that message alone
        // (review code-11): never the chat's whole scan.
        if Self.isLinkKey(key) {
            let scan = await store.attempt("messages.galleryItemLinks") { db -> (read: Int, unpinned: [SettingsOp]) in
                guard let row = try db.conversationRowID(conversation),
                      let id = try Int64.fetchOne(
                          db, sql: "SELECT id FROM message WHERE conversation_id = ? AND client_id = ? ORDER BY id LIMIT 1", arguments: [row, message.bytes]
                      )
                else { return (0, []) }
                return try Self.scanGalleryLinks(conversationRow: row, onlyMessage: id, in: db)
            }
            syncUnpinned(scan?.unpinned ?? [])
        }
        let directory = attachmentsFolder()
        let me = own.account.uuidString
        let now = nowMs
        let item = try? await store.read { db in
            try Self.galleryItem(key: key, conversation: conversation, me: me, nowMs: now, directory: directory, in: db)
        }
        return item ?? nil
    }

    nonisolated static func isLinkKey(_ key: String) -> Bool {
        key.drop { $0 != "/" }.dropFirst().hasPrefix("l")
    }

    nonisolated static func galleryItem(
        key: String, conversation: ID16, me: String, nowMs: UInt64, directory: URL?, in db: Database
    ) throws -> GalleryItem? {
        guard let message = galleryMessage(ofKey: key), let conversationRow = try db.conversationRowID(conversation) else { return nil }
        guard let found = try Row.fetchOne(
            db, sql: "SELECT id, state, kind FROM message WHERE conversation_id = ? AND client_id = ? ORDER BY id LIMIT 1",
            arguments: [conversationRow, message.bytes]
        ) else { return nil }
        guard (found["state"] as Int64) != StoredMessageState.unsent.rawValue else { return nil }
        let kind: Int64 = found["kind"]
        let tab: GalleryTab
        if isLinkKey(key) {
            tab = .links
        } else if kind == StoredMessageKind.media.rawValue {
            tab = .media
        } else if kind == StoredMessageKind.file.rawValue {
            tab = .files
        } else {
            return nil
        }
        let chat = conversation.uuidString
        // That message's mark and pins alone: the read does not grow with the chat.
        let marks = try String.fetchSet(
            db, sql: "SELECT message FROM hidden_mark WHERE conversation = ? AND message = ?", arguments: [chat, message.uuidString]
        )
        let pins = try String.fetchSet(
            db, sql: "SELECT item FROM gallery_pin WHERE conversation = ? AND item > ? AND item < ?",
            arguments: [chat, message.uuidString + "/", message.uuidString + "0"]
        )
        let units = try galleryBatch(
            tab, conversationRow: conversationRow, chat: chat, after: nil, onlyMessage: found["id"] as Int64, marks: marks, pins: pins, me: me,
            nowMs: nowMs, directory: directory, in: db
        ).units
        return units.joined().first { $0.key == key }
    }

    nonisolated static func galleryPage(
        _ tab: GalleryTab, conversation: ID16, after cursor: GalleryCursor?, includeHidden: Bool, me: String, nowMs: UInt64, directory: URL?,
        in db: Database
    ) throws -> GalleryPage {
        guard let conversationRow = try db.conversationRowID(conversation) else { return GalleryPage(items: [], next: nil) }
        let chat = conversation.uuidString
        let marks = try String.fetchSet(db, sql: "SELECT message FROM hidden_mark WHERE conversation = ?", arguments: [chat])
        let pins = try String.fetchSet(db, sql: "SELECT item FROM gallery_pin WHERE conversation = ?", arguments: [chat])
        var items = [GalleryItem]()
        var next = cursor
        var reachedEnd = false
        let wanted = tab == .links ? galleryPageLinks : galleryPageMessages
        // Topped up past marked messages; a chat of nothing but hidden ones ends.
        var visibleUnits = 0
        while visibleUnits < wanted, !reachedEnd {
            let batch = try galleryBatch(
                tab, conversationRow: conversationRow, chat: chat, after: next, marks: marks, pins: pins, me: me, nowMs: nowMs,
                directory: directory, in: db
            )
            reachedEnd = batch.next == nil
            next = batch.next ?? next
            for unit in batch.units {
                let shown = unit.filter { includeHidden || !$0.isMarkedHidden }
                if !shown.isEmpty { visibleUnits += 1 }
                items += shown
            }
        }
        return GalleryPage(items: items, next: reachedEnd ? nil : next)
    }

    /// One read of `wanted` messages (or addresses) after `cursor`: their items grouped by message
    /// (an address is its own unit), and the cursor after the last, nil at the end.
    private nonisolated static func galleryBatch(
        _ tab: GalleryTab, conversationRow: Int64, chat: String, after cursor: GalleryCursor?, onlyMessage: Int64? = nil, marks: Set<String>,
        pins: Set<String>, me: String, nowMs: UInt64, directory: URL?, in db: Database
    ) throws -> (units: [[GalleryItem]], next: GalleryCursor?) {
        switch tab {
        case .media, .files:
            let after = cursor ?? GalleryCursor(sortKey: .max, messageRow: .max, position: 0)
            let rows = try Row.fetchAll(
                db, sql: gallerySQL(tab, onlyMessage: onlyMessage),
                arguments: [conversationRow, after.sortKey, after.sortKey, after.messageRow, galleryPageMessages]
            )
            let attachments = try attachments(of: rows.map { $0["id"] as Int64 }, directory: directory, in: db)
            var units = [[GalleryItem]]()
            for r in rows {
                guard let client = ID16(blob: r["client_id"] as Data) else { continue }
                let sender = sender(r, me: me)
                let sentAt = UInt64(r["sent_at"] as Int64)
                let canUnsend = sender.isMe && canUnsend(age: nowMs - min(nowMs, sentAt), confirmed: (r["seq"] as Int64?) != nil)
                let unit = (attachments[r["id"]] ?? []).compactMap { attachment -> GalleryItem? in
                    let isFile = attachment.kind == .file
                    guard isFile == (tab == .files) else { return nil }
                    let key = galleryKey(message: client, attachment: Int64(attachment.index))
                    return GalleryItem(
                        key: key, messageID: client.uuidString, conversationID: chat, sender: sender, sentAt: date(sentAt),
                        content: isFile ? .file(attachment) : .media(attachment), messageCarriesMedia: true, isPinned: pins.contains(key),
                        isMarkedHidden: marks.contains(client.uuidString), canUnsend: canUnsend
                    )
                }
                units.append(unit)
            }
            let next = rows.count < galleryPageMessages ? nil : rows.last.map { GalleryCursor(sortKey: $0["sort_key"], messageRow: $0["id"], position: 0) }
            return (units, next)
        case .links:
            let after = cursor ?? GalleryCursor(sortKey: .max, messageRow: .max, position: .max)
            let rows = try Row.fetchAll(
                db, sql: gallerySQL(.links, onlyMessage: onlyMessage),
                // One message's own (a pin's): every address it holds, past a page's 60 too.
                arguments: [conversationRow, after.sortKey, after.messageRow, after.position, onlyMessage == nil ? galleryPageLinks : Int.max]
            )
            var units = [[GalleryItem]]()
            for r in rows {
                guard let client = ID16(blob: r["client_id"] as Data), let url = URL(string: r["url"] as String) else { continue }
                let address: String = r["url"]
                let isCard = (r["kind"] as Int64) == StoredMessageKind.card.rawValue && (r["card_url"] as String?) == address
                let extras = isCard ? (r["card_data"] as Data?).flatMap { try? JSONDecoder().decode(StoredCardData.self, from: $0) } : nil
                let sender = sender(r, me: me)
                let sentAt = UInt64(r["sent_at"] as Int64)
                let key = galleryKey(message: client, link: address)
                units.append([GalleryItem(
                    key: key, messageID: client.uuidString, conversationID: chat, sender: sender, sentAt: date(sentAt),
                    content: .link(GalleryLink(
                        url: url, title: isCard ? (r["card_title"] as String?) ?? (r["card_caption"] as String?) : nil, isCard: isCard,
                        thumb: extras?.thumb, imageFile: isCard ? (r["card_file"] as String?).flatMap { directory?.appending(path: $0) } : nil
                    )),
                    messageCarriesMedia: [StoredMessageKind.media.rawValue, StoredMessageKind.card.rawValue, StoredMessageKind.file.rawValue]
                        .contains(r["kind"] as Int64),
                    isPinned: pins.contains(key), isMarkedHidden: marks.contains(client.uuidString),
                    canUnsend: sender.isMe && canUnsend(age: nowMs - min(nowMs, sentAt), confirmed: (r["seq"] as Int64?) != nil)
                )])
            }
            let next = rows.count < galleryPageLinks
                ? nil : rows.last.map { GalleryCursor(sortKey: $0["sort_key"], messageRow: $0["message_id"], position: $0["position"]) }
            return (units, next)
        }
    }

    /// A tab's page query. Media and Files name their kind as a literal, the partial index's own
    /// term, so SQLite searches `message_on_media` / `message_on_file`; Links search
    /// `gallery_link_on_conversation`. `GalleryEngineTests` asserts each plan.
    nonisolated static func gallerySQL(_ tab: GalleryTab, onlyMessage: Int64? = nil) -> String {
        let only = onlyMessage.map { "AND m.id = \($0)" } ?? ""
        switch tab {
        case .media, .files:
            let kind = tab == .media ? StoredMessageKind.media : StoredMessageKind.file
            return """
                SELECT m.id, m.client_id, m.seq, m.sort_key, m.sent_at, a.account_id, a.handle, a.display_name
                FROM message m JOIN contact a ON a.id = m.author_id
                WHERE m.conversation_id = ? AND m.kind = \(kind.rawValue) AND m.state != 4 AND m.sort_key <= ?
                  AND (m.sort_key < ? OR m.id < ?) \(only)
                ORDER BY m.sort_key DESC, m.id DESC LIMIT ?
                """
        case .links:
            return """
                SELECT l.message_id, l.position, l.url, l.sort_key, m.client_id, m.seq, m.kind, m.card_url, m.card_title, m.card_caption,
                  m.card_data, m.sent_at, a.account_id, a.handle, a.display_name,
                  (SELECT f.file_name FROM attachment f WHERE f.message_id = m.id AND f.kind = 2 AND f.state = 2) AS card_file
                FROM gallery_link l JOIN message m ON m.id = l.message_id JOIN contact a ON a.id = m.author_id
                WHERE l.conversation_id = ? AND (l.sort_key, l.message_id, l.position) < (?, ?, ?) AND m.state != 4 \(only)
                ORDER BY l.sort_key DESC, l.message_id DESC, l.position DESC LIMIT ?
                """
        }
    }

    private nonisolated static func sender(_ r: Row, me: String) -> MessageItem.Sender {
        let account: String = r["account_id"]
        return MessageItem.Sender(accountID: account, handle: r["handle"], name: r["display_name"], isMe: account == me)
    }

    private nonisolated static func date(_ ms: UInt64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    // MARK: Pins

    /// The tab's pinned items, newest pin first. A pin whose message is not here yet (a new phone
    /// still reading the log) shows nothing until it is; one whose message was unsent or deleted
    /// for me is dropped from the account's pins.
    func galleryPinned(_ tab: GalleryTab, conversationID: String, includeHidden: Bool) async -> [GalleryItem] {
        guard let store, let own, let conversation = ID16(uuidString: conversationID) else { return [] }
        if tab == .links { await findGalleryLinks(conversationID: conversationID) }
        let directory = attachmentsFolder()
        let me = own.account.uuidString
        let now = nowMs
        let read = try? await store.read { db in
            try Self.galleryPinned(tab, conversation: conversation, includeHidden: includeHidden, me: me, nowMs: now, directory: directory, in: db)
        }
        guard let read else { return [] }
        if !read.gone.isEmpty {
            await noteSettings(read.gone.map { .galleryPin(conversation.uuidString, $0, false) })
        }
        return read.items
    }

    nonisolated static func galleryPinned(
        _ tab: GalleryTab, conversation: ID16, includeHidden: Bool, me: String, nowMs: UInt64, directory: URL?, in db: Database
    ) throws -> (items: [GalleryItem], gone: [String]) {
        let chat = conversation.uuidString
        guard let conversationRow = try db.conversationRowID(conversation) else { return ([], []) }
        let pins = try Row.fetchAll(
            db, sql: "SELECT item FROM gallery_pin WHERE conversation = ? ORDER BY pinned_at DESC, pinned_order DESC", arguments: [chat]
        ).map { $0["item"] as String }
        guard !pins.isEmpty else { return ([], []) }
        let marks = try String.fetchSet(db, sql: "SELECT message FROM hidden_mark WHERE conversation = ?", arguments: [chat])
        let pinSet = Set(pins)
        var items = [String: GalleryItem]()
        var gone = [String]()
        var messages = [ID16: (row: Int64, state: Int64, kind: Int64)?]()
        for key in pins {
            guard let message = galleryMessage(ofKey: key) else { continue }
            if messages[message] == nil {
                let r = try Row.fetchOne(
                    db, sql: "SELECT id, state, kind FROM message WHERE conversation_id = ? AND client_id = ? ORDER BY id LIMIT 1",
                    arguments: [conversationRow, message.bytes]
                )
                messages[message] = r.map { ($0["id"] as Int64, $0["state"] as Int64, $0["kind"] as Int64) }
            }
            guard let found = messages[message] ?? nil else {
                // Deleted for me (its name is kept), or not here yet (kept).
                let deleted = try db.int(
                    "SELECT 1 FROM message_deleted WHERE substr(target, 33, 16) = ? AND substr(target, 1, 16) = ?",
                    [message.bytes, conversation.bytes]
                )
                if deleted != nil { gone.append(key) }
                continue
            }
            if found.state == StoredMessageState.unsent.rawValue {
                gone.append(key)
                continue
            }
            let wantedKind: StoredMessageKind? = switch tab {
            case .media: .media
            case .files: .file
            case .links: nil
            }
            if let wantedKind, found.kind != wantedKind.rawValue { continue }
            if items.keys.contains(key) { continue }
            // Read through the tab's own page of that one message.
            let units = try galleryBatch(
                tab, conversationRow: conversationRow, chat: chat, after: nil, onlyMessage: found.row, marks: marks, pins: pinSet, me: me, nowMs: nowMs,
                directory: directory, in: db
            ).units
            for item in units.joined() where pinSet.contains(item.key) && item.messageID == message.uuidString {
                items[item.key] = item
            }
        }
        let ordered = pins.compactMap { items[$0] }.filter { includeHidden || !$0.isMarkedHidden }
        return (ordered, gone)
    }

    /// Monotonic unix milliseconds for pins made on this device, so two pins made in the same
    /// millisecond keep their order.
    func nextGalleryPinMs() -> UInt64 {
        let t = max(nowMs, lastGalleryPinMs &+ 1)
        lastGalleryPinMs = t
        return t
    }

    /// Pins an item for the user, on every device of the account. Past the account record's limit
    /// a new pin is kept on this phone only (`local_only`), as a hidden mark is.
    @discardableResult
    func setGalleryPinned(_ pinned: Bool, key: String, conversationID: String) async -> Bool {
        await withSession(orElse: false) { await performSetGalleryPinned(pinned, key: key, conversationID: conversationID) }
    }

    private func performSetGalleryPinned(_ pinned: Bool, key: String, conversationID: String) async -> Bool {
        guard let conversation = ID16(uuidString: conversationID), let message = Self.galleryMessage(ofKey: key), let store else { return false }
        let chat = conversation.uuidString
        // A pin on this phone names a message here: one gone meanwhile (a menu chosen as it went,
        // a history cleared) takes no place (review, code-8). Read again inside each write that
        // keeps the pin, so nothing between this first look and the write can leave one behind
        // (code-9); once kept, the store's triggers note a later removal (`gallery_pin_gone`).
        let stillHere: @Sendable (Database) throws -> Bool = { db in try Self.galleryPinStillHere(chat: chat, message: message, key: key, in: db) }
        var pinAt: UInt64?
        if pinned {
            // A link's message read again first when an edit is waiting, so the pin is judged on
            // its words as they are (independent review 9).
            if Self.isGalleryLinkKey(key) {
                let scan = await store.attempt("messages.galleryPinLinks") { db -> (read: Int, unpinned: [SettingsOp]) in
                    guard let row = try Self.galleryMessageRow(chat: chat, message: message, in: db) else { return (0, []) }
                    return try Self.scanGalleryLinks(conversationRow: nil, onlyMessage: row, in: db)
                }
                syncUnpinned(scan?.unpinned ?? [])
            }
            guard (try? await store.read(stillHere)) == true else { return false }
            // Pins of messages gone since free their places first.
            await dropGonePins()
            var record = await knownSettings() ?? [:]
            record["gen"] = Self.generation(record) + 1
            for op in await pendingSettings() { Self.apply(op, to: &record) }
            let currentPins = (record["gallery_pins"] as? [String: Any]) ?? [:]
            let alreadySynced = (currentPins[chat] as? [String])?.contains(key) == true
            #if DEBUG
            if let hook = galleryPinBeforeClockForTest { await hook() }
            #endif
            let now = nextGalleryPinMs()
            pinAt = now
            if !alreadySynced && !Self.addGalleryPin(key, in: chat, at: now, to: &record) {
                let kept = await store.attempt("messages.galleryPinLocalOnly") { db -> Bool in
                    guard try stillHere(db) else { return false }
                    let order = (try db.int("SELECT max(pinned_order) FROM gallery_pin") ?? 0) + 1
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO gallery_pin (conversation, item, pinned_order, local_only, pinned_at) VALUES (?, ?, ?, 1, ?)",
                        arguments: [chat, key, order, Int64(exactly: now)]
                    )
                    return true
                }
                guard kept == true else { return false }
                // Pending as well, so it keeps its order among the unpins on their way (review
                // round 3); the record refuses it while full, and `keepOverflow` keeps it here.
                return await noteSettings([.galleryPin(chat, key, true, at: now)], onlyIf: stillHere)
            }
        } else {
            let localOnly = (try? await store.read { db in
                try db.int("SELECT local_only FROM gallery_pin WHERE conversation = ? AND item = ?", [chat, key])
            }) ?? nil
            #if DEBUG
            if let hook = galleryPinAfterLookupForTest { await hook() }
            #endif
            if localOnly == 1 {
                let removed = await store.attempt("messages.galleryUnpinLocalOnly") { db -> Void in
                    try db.execute(sql: "DELETE FROM gallery_pin WHERE conversation = ? AND item = ?", arguments: [chat, key])
                } != nil
                emit(.messagesChanged(conversationID: chat))
                guard removed else { return false }
            }
        }
        return await noteSettings([.galleryPin(chat, key, pinned, at: pinAt)], onlyIf: pinned ? stillHere : nil)
    }

    /// A link's key ("<message>/l<hash>"), not an attachment's.
    nonisolated static func isGalleryLinkKey(_ key: String) -> Bool {
        key.drop { $0 != "/" }.hasPrefix("/l")
    }

    /// The row of a chat's message, unsent or not.
    nonisolated static func galleryMessageRow(chat: String, message: ID16, in db: Database) throws -> Int64? {
        try db.int(
            "SELECT m.id FROM message m JOIN conversation c ON c.id = m.conversation_id WHERE c.server_id = ? AND m.client_id = ?",
            [chat, message.bytes]
        )
    }

    /// The attachment position encoded by an attachment key (`<message>/a<position>`), or nil for
    /// any other format.
    nonisolated static func galleryAttachmentPosition(ofKey key: String, message: ID16) -> Int64? {
        let prefix = message.uuidString + "/a"
        guard key.hasPrefix(prefix) else { return nil }
        let rest = key.dropFirst(prefix.count)
        guard let position = Int64(rest), position >= 0, galleryKey(message: message, attachment: position) == key else { return nil }
        return position
    }

    /// Whether a pin of `key` names an item here now: its message, not unsent; for a link, its
    /// address still in the message's words as last read, with no edit waiting to be read (an
    /// edit that took it out would otherwise leave a pin no item can unpin, independent review 9);
    /// for an attachment, a matching media or file attachment row at that position.
    /// Asked again inside each write that keeps a pin.
    nonisolated static func galleryPinStillHere(chat: String, message: ID16, key: String, in db: Database) throws -> Bool {
        guard let found = try Row.fetchOne(
            db,
            sql: "SELECT m.id, m.kind FROM message m JOIN conversation c ON c.id = m.conversation_id WHERE c.server_id = ? AND m.client_id = ? AND m.state != 4",
            arguments: [chat, message.bytes]
        ) else { return false }
        let row: Int64 = found["id"]
        if isGalleryLinkKey(key) {
            guard try db.int("SELECT 1 FROM gallery_link_todo WHERE message_id = ?", [row]) == nil else { return false }
            let urls = try Row.fetchAll(db, sql: "SELECT url FROM gallery_link WHERE message_id = ?", arguments: [row]).map { $0["url"] as String }
            return urls.contains { galleryKey(message: message, link: $0) == key }
        }
        guard let position = galleryAttachmentPosition(ofKey: key, message: message) else { return false }
        let kind: Int64 = found["kind"]
        if kind == StoredMessageKind.media.rawValue {
            return try db.int(
                "SELECT 1 FROM attachment WHERE message_id = ? AND position = ? AND kind IN (?, ?)",
                [row, position, StoredAttachmentKind.photo.rawValue, StoredAttachmentKind.video.rawValue]
            ) != nil
        }
        if kind == StoredMessageKind.file.rawValue {
            return try db.int(
                "SELECT 1 FROM attachment WHERE message_id = ? AND position = ? AND kind = ?",
                [row, position, StoredAttachmentKind.file.rawValue]
            ) != nil
        }
        return false
    }

    /// Unpins the pins of messages unsent or deleted since (`gallery_pin_gone`, filled by the
    /// store's triggers on every path that removes a message), so they stop taking places in the
    /// account's 200 (review round 3). Run before a pin and when Plain comes to the front; the
    /// gallery's pinned read drops its own as well.
    func dropGonePins() async {
        guard let store else { return }
        let ops = await store.attempt("messages.galleryGonePins") { db -> [SettingsOp] in
            let ops = try Self.gonePins(in: db)
            if !ops.isEmpty { try Self.keepSettings(ops, in: db) }
            return ops
        } ?? []
        guard !ops.isEmpty else { return }
        for chat in Set(ops.compactMap(\.hiddenConversation)) { emit(.messagesChanged(conversationID: chat)) }
        Task { await self.syncSettings() }
    }

    /// The unpins for the messages the triggers noted, and the notes cleared. A message written
    /// again under the same id (still here, not unsent) keeps its pins.
    nonisolated static func gonePins(in db: Database) throws -> [SettingsOp] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT g.conversation_id, g.client_id, c.server_id FROM gallery_pin_gone g LEFT JOIN conversation c ON c.id = g.conversation_id"
        )
        guard !rows.isEmpty else { return [] }
        try db.execute(sql: "DELETE FROM gallery_pin_gone")
        var ops = [SettingsOp]()
        for r in rows {
            guard let server = r["server_id"] as String?, let client = ID16(blob: r["client_id"] as Data) else { continue }
            let conversationRow: Int64 = r["conversation_id"]
            if try db.int("SELECT 1 FROM message WHERE conversation_id = ? AND client_id = ? AND state != 4", [conversationRow, client.bytes]) != nil {
                continue
            }
            let prefix = client.uuidString + "/"
            let items = try Row.fetchAll(
                db, sql: "SELECT item FROM gallery_pin WHERE conversation = ? AND substr(item, 1, ?) = ?", arguments: [server, prefix.count, prefix]
            ).map { $0["item"] as String }
            ops += items.map { .galleryPin(server, $0, false) }
        }
        return ops
    }

    /// This phone's copy of a pin or an unpin: a pin goes to the newest place (a pin kept on this
    /// phone alone stays so), an unpin goes.
    nonisolated static func mirrorGalleryPin(_ conversation: String, item: String, _ on: Bool, at: UInt64? = nil, in db: Database) throws {
        if on {
            let order = (try db.int("SELECT max(pinned_order) FROM gallery_pin") ?? 0) + 1
            let pinnedAt = at.flatMap(Int64.init(exactly:))
            try db.execute(
                sql: """
                    INSERT INTO gallery_pin (conversation, item, pinned_order, pinned_at) VALUES (?, ?, ?, ?)
                    ON CONFLICT (conversation, item) DO UPDATE SET
                      pinned_order = excluded.pinned_order,
                      pinned_at = coalesce(excluded.pinned_at, gallery_pin.pinned_at)
                    """,
                arguments: [conversation, item, order, pinnedAt]
            )
        } else {
            try db.execute(sql: "DELETE FROM gallery_pin WHERE conversation = ? AND item = ?", arguments: [conversation, item])
        }
    }

    /// A clear takes the account's pins of the messages it removes, and of ones deleted for me
    /// whose names it retires, with them (review round 1: a cleared chat's pins kept places in
    /// the record's 200 for good, as nothing named them gone any more). In the clear's
    /// transaction, before its rows and names go; the unpins sync with the next settings round.
    nonisolated static func unpinCleared(_ id: Int64, server: ID16, through: UInt64, in db: Database) throws {
        let chat = server.uuidString
        let items = try Row.fetchAll(db, sql: "SELECT item FROM gallery_pin WHERE conversation = ?", arguments: [chat]).map { $0["item"] as String }
        var gone = [SettingsOp]()
        for item in items {
            guard let message = galleryMessage(ofKey: item) else { continue }
            let cleared = try db.int(
                "SELECT 1 FROM message WHERE conversation_id = ? AND client_id = ? AND seq IS NOT NULL AND seq <= ?", [id, message.bytes, Int64(through)]
            ) != nil
            let deleted = try db.int(
                "SELECT 1 FROM message_deleted WHERE substr(target, 33, 16) = ? AND substr(target, 1, 16) = ?", [message.bytes, server.bytes]
            ) != nil
            if cleared || deleted { gone.append(.galleryPin(chat, item, false)) }
        }
        if !gone.isEmpty { try keepSettings(gone, in: db) }
    }

    nonisolated static func galleryPinCount(_ pins: [String: Any]) -> Int {
        pins.values.reduce(0) { $0 + (($1 as? [String])?.count ?? 0) }
    }

    /// Makes this phone's pins the record's, preserving chronological order across synced and
    /// phone-only pins by `pinned_at` (unknown times older than any known time, ties by the
    /// record's order and this phone's prior order). The pins and unpins still `pending` go back on
    /// top, as this phone showed them (review round 1: an older record applied meanwhile took a new
    /// pin away until the next sync); mirrored, not applied to the record: at its limit a pin is
    /// this phone's alone, and `keepOverflow` settles that once the record answers. Returns the
    /// chats whose pins changed.
    nonisolated static func applyGalleryPins(
        _ pins: [String: [String]], times: [String: UInt64] = [:], pending: [SettingsOp] = [], in db: Database
    ) throws -> Set<String> {
        struct PinKey: Hashable {
            let chat: String
            let item: String
        }
        struct PinSnapshot: Equatable {
            let item: String
            let localOnly: Bool
            let pinnedAt: UInt64?
        }
        // In chronological order, oldest first: read both synced and phone-only rows before
        // replacing so each pin keeps its stored time and relative place on ties.
        var beforeByChat = [String: [PinSnapshot]]()
        var oldOrder = [PinKey: Int64]()
        var localsByChat = [String: [(item: String, order: Int64, at: UInt64?)]]()
        for r in try Row.fetchAll(db, sql: "SELECT conversation, item, pinned_order, local_only, pinned_at FROM gallery_pin ORDER BY pinned_at ASC, pinned_order ASC") {
            let chat: String = r["conversation"]
            let item: String = r["item"]
            let order: Int64 = r["pinned_order"]
            let localOnly = (r["local_only"] as Int64) == 1
            let at = (r["pinned_at"] as Int64?).flatMap { $0 >= 0 ? UInt64($0) : nil }
            oldOrder[PinKey(chat: chat, item: item)] = order
            beforeByChat[chat, default: []].append(PinSnapshot(item: item, localOnly: localOnly, pinnedAt: at))
            if localOnly {
                localsByChat[chat, default: []].append((item, order, at))
            }
        }

        struct MergedPin: Comparable {
            let chat: String
            let item: String
            let localOnly: Bool
            let pinnedAt: UInt64?
            let rank: Int64
            let indexInChat: Int

            static func < (lhs: MergedPin, rhs: MergedPin) -> Bool {
                switch (lhs.pinnedAt, rhs.pinnedAt) {
                case (.none, .some): return true
                case (.some, .none): return false
                case (.some(let a), .some(let b)) where a != b: return a < b
                default: break
                }
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                if lhs.localOnly != rhs.localOnly { return !lhs.localOnly }
                if lhs.chat != rhs.chat { return lhs.chat < rhs.chat }
                return lhs.indexInChat < rhs.indexInChat
            }
        }
        var merged = [MergedPin]()
        for chat in Set(pins.keys).union(localsByChat.keys).sorted() {
            let synced = pins[chat] ?? []
            let syncedSet = Set(synced)
            // A pin this phone kept alone that the record now holds is the account's.
            let locals = (localsByChat[chat] ?? []).filter { !syncedSet.contains($0.item) }
            // Keep the record's order for synced pins that share the same timestamp (including
            // unknown = nil): each pin's rank within its timestamp is at least its predecessor's
            // and uses its prior local order when known (0 for an unseen remote pin).
            var unknownFloor: Int64 = 0
            var knownFloor = [UInt64: Int64]()
            for (index, item) in synced.enumerated() {
                let at = times[item]
                let prior = oldOrder[PinKey(chat: chat, item: item)] ?? 0
                let rank: Int64
                if let at {
                    rank = max(knownFloor[at] ?? 0, prior)
                    knownFloor[at] = rank
                } else {
                    rank = max(unknownFloor, prior)
                    unknownFloor = rank
                }
                merged.append(MergedPin(chat: chat, item: item, localOnly: false, pinnedAt: at, rank: rank, indexInChat: index))
            }
            for (index, local) in locals.enumerated() {
                merged.append(MergedPin(chat: chat, item: local.item, localOnly: true, pinnedAt: local.at, rank: local.order, indexInChat: index))
            }
        }
        merged.sort()
        var afterByChat = [String: [PinSnapshot]]()
        for entry in merged {
            afterByChat[entry.chat, default: []].append(PinSnapshot(item: entry.item, localOnly: entry.localOnly, pinnedAt: entry.pinnedAt))
        }
        var changed = Set<String>()
        for chat in Set(beforeByChat.keys).union(afterByChat.keys) {
            if beforeByChat[chat] ?? [] != afterByChat[chat] ?? [] {
                changed.insert(chat)
            }
        }

        try db.execute(sql: "DELETE FROM gallery_pin")
        for (offset, entry) in merged.enumerated() {
            try db.execute(
                sql: "INSERT OR REPLACE INTO gallery_pin (conversation, item, pinned_order, local_only, pinned_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [entry.chat, entry.item, Int64(offset + 1), entry.localOnly ? 1 : 0, entry.pinnedAt.flatMap(Int64.init(exactly:))]
            )
        }
        for op in pending {
            guard case .galleryPin(let chat, let item, let on, let at) = op else { continue }
            // In the order they were made: a pin kept on this phone alone is pending too.
            try mirrorGalleryPin(chat, item: item, on, at: at, in: db)
        }
        return changed
    }
}
