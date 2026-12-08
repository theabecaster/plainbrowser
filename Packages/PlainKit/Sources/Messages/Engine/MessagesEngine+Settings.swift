import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// The account's settings record (docs/messages-account-data.md §3, protocol §9B, api §4B): Read
// Receipts, pins, "marked unread", deleted conversations, verified and accepted keys. What a
// person chooses on one device holds on every device of the account, and comes back on a new one.
// A device keeps its changes as operations until the server takes a write, then applies the
// whole record.
extension MessagesEngine {
    /// One change to the settings. Pending ones are written on top of whatever the server has.
    enum SettingsOp: Codable, Sendable, Equatable {
        case readReceipts(Bool)
        case pin(String, Bool)
        case mark(String, Bool)
        case clear(String, UInt64)
        /// An account's key as accepted here, and whether it was verified by its code.
        case trust(String, key: String, verified: Bool)
        /// An unverified friend's new key, taken by itself ("hold only verified friends"). It
        /// never replaces a key someone on the account verified: that stays the record, and the
        /// device that took the new key holds it again when it reads the record.
        case trustAuto(String, key: String)
        /// A message deleted for me (MS-212): conversation, the message's key (`deletedKey`), its
        /// `seq` (0 while it has none) and the day it was deleted.
        case deleteMessage(String, key: String, seq: UInt64, day: UInt64)
    }

    enum SettingsWire {
        struct Read: Decodable, Sendable {
            let revision: UInt64
            let blob: Wire.B64?
        }

        struct Write: Encodable, Sendable {
            let base: UInt64
            let blob: Wire.B64
        }

        struct Written: Decodable, Sendable { let revision: UInt64 }
    }

    /// The keys this device opens and seals the account's data with: its account key, while it is
    /// the key of the account's list as this device pinned it.
    func accountDataKeys() -> AccountData.Keys? {
        guard let own, let key = (try? config.secrets.accountKey(own.account)).flatMap({ $0 }) else { return nil }
        if let pinned = trust[own.account]?.head.list.accountKey, pinned != key.publicKey { return nil }
        if let cached = dataKeys, cached.account == own.account, cached.keyID == AccountData.keyID(accountKey: key.publicKey) { return cached }
        let keys = AccountData.Keys(key, account: own.account)
        dataKeys = keys
        return keys
    }

    // MARK: The record as JSON

    /// Applies one operation to the record's JSON. Unknown members stay as they are.
    nonisolated static func apply(_ op: SettingsOp, to record: inout [String: Any]) {
        switch op {
        case .readReceipts(let on):
            record["read_receipts"] = on
        case .pin(let conversation, let on):
            var pins = (record["pins"] as? [String]) ?? []
            pins.removeAll { $0 == conversation }
            if on { pins.append(conversation) }
            record["pins"] = Array(pins.suffix(FixedChoices.messagesMaxPinned))
        case .mark(let conversation, let on):
            var marks = (record["unread_marks"] as? [String]) ?? []
            marks.removeAll { $0 == conversation }
            if on { marks.append(conversation) }
            record["unread_marks"] = marks
        case .clear(let conversation, let through):
            var cleared = (record["cleared"] as? [String: Any]) ?? [:]
            let before = (cleared[conversation] as? NSNumber)?.uint64Value ?? 0
            cleared[conversation] = max(before, through)
            record["cleared"] = cleared
            // A deletion the cleared range covers says nothing more.
            if var deleted = record["deleted"] as? [String: Any], var entries = deleted[conversation] as? [String: Any] {
                entries = entries.filter { _, value in
                    let seq = Self.deletedValue(value)?.seq ?? 0
                    return seq == 0 || seq > max(before, through)
                }
                deleted[conversation] = entries.isEmpty ? nil : entries
                record["deleted"] = deleted
            }
        case .trust(let account, let key, let verified):
            var trust = (record["trust"] as? [String: Any]) ?? [:]
            trust[account] = ["key": key, "verified": verified]
            record["trust"] = trust
        case .trustAuto(let account, let key):
            var trust = (record["trust"] as? [String: Any]) ?? [:]
            if let entry = trust[account] as? [String: Any], entry["verified"] as? Bool == true { break }
            trust[account] = ["key": key, "verified": false, "auto": true]
            record["trust"] = trust
        case .deleteMessage(let conversation, let key, let seq, let day):
            let cleared = ((record["cleared"] as? [String: Any])?[conversation] as? NSNumber)?.uint64Value ?? 0
            if seq > 0, seq <= cleared { break }
            var deleted = (record["deleted"] as? [String: Any]) ?? [:]
            var entries = (deleted[conversation] as? [String: Any]) ?? [:]
            let before = entries[key].flatMap(Self.deletedValue)
            entries[key] = [max(seq, before?.seq ?? 0), before.map { min($0.day, day) } ?? day]
            deleted[conversation] = entries
            record["deleted"] = deleted
            trimDeleted(&record, keep: FixedChoices.messagesDeletedForMeKept)
        }
    }

    // MARK: Deleted for me (MS-212)

    /// A message deleted for me, as the record names it: `deleted` maps a conversation id to
    /// `{ base64url(author account id || client id): [seq, day] }`.
    struct DeletedEntry: Sendable, Hashable {
        let conversation: ID16
        let author: ID16
        let client: ID16
        let seq: UInt64
        let day: UInt64

        /// The message's name in the store (`message_deleted.target`).
        var target: Data { MessagesEngine.historyTarget(conversation, author, client) }
    }

    nonisolated static func deletedKey(author: ID16, client: ID16) -> String { Base64URL.encode(author.bytes + client.bytes) }

    nonisolated static func deletedValue(_ value: Any) -> (seq: UInt64, day: UInt64)? {
        guard let pair = value as? [Any], pair.count >= 2, let seq = (pair[0] as? NSNumber)?.uint64Value,
              let day = (pair[1] as? NSNumber)?.uint64Value
        else { return nil }
        return (seq, day)
    }

    /// The record's deletions. A malformed entry is skipped (and kept, like any unknown member).
    nonisolated static func deletedEntries(_ record: [String: Any]) -> [DeletedEntry] {
        var out = [DeletedEntry]()
        for (c, value) in (record["deleted"] as? [String: Any]) ?? [:] {
            guard let conversation = ID16(uuidString: c), let entries = value as? [String: Any] else { continue }
            for (key, v) in entries {
                guard let bytes = Base64URL.decode(key), bytes.count == 32, let author = ID16(blob: bytes.prefix(16)),
                      let client = ID16(blob: bytes.suffix(16)), let (seq, day) = deletedValue(v)
                else { continue }
                out.append(DeletedEntry(conversation: conversation, author: author, client: client, seq: seq, day: day))
            }
        }
        return out
    }

    /// Keeps the newest `keep` deletions (by day, then by name, so every phone drops the same).
    nonisolated static func trimDeleted(_ record: inout [String: Any], keep: Int) {
        guard var deleted = record["deleted"] as? [String: Any] else { return }
        var all = [(conversation: String, key: String, day: UInt64)]()
        for (c, value) in deleted {
            guard let entries = value as? [String: Any] else { continue }
            for (key, v) in entries { all.append((c, key, deletedValue(v)?.day ?? 0)) }
        }
        guard all.count > keep else { return }
        all.sort { ($0.day, $0.conversation, $0.key) < ($1.day, $1.conversation, $1.key) }
        for old in all.prefix(all.count - max(keep, 0)) {
            guard var entries = deleted[old.conversation] as? [String: Any] else { continue }
            entries[old.key] = nil
            deleted[old.conversation] = entries.isEmpty ? nil : entries
        }
        record["deleted"] = deleted.isEmpty ? nil : deleted
    }

    /// A message deleted for me on this phone (`deleteLocally`) or on another phone of the account
    /// (the record): the row goes with what waited for it, and its name stays, so neither the
    /// queue, the history log nor a placeholder brings it back. Returns its words to forget.
    nonisolated static func deleteForMe(_ entry: DeletedEntry, in db: Database) throws -> ForgetTarget? {
        try db.execute(
            sql: "INSERT INTO message_deleted (target, seq, day) VALUES (?, ?, ?) ON CONFLICT(target) DO UPDATE SET seq = max(seq, excluded.seq)",
            arguments: [entry.target, Int64(entry.seq), Int64(entry.day)]
        )
        guard let conversationRow = try db.conversationRowID(entry.conversation),
              let authorRow = try db.int("SELECT id FROM contact WHERE account_id = ?", [entry.author.uuidString])
        else { return nil }
        try db.execute(
            sql: "DELETE FROM pending_effect WHERE conversation_id = ? AND target_author_id = ? AND target_client_id = ?",
            arguments: [conversationRow, authorRow, entry.client.bytes]
        )
        guard let row = try Row.fetchOne(
            db, sql: "SELECT id, seq, author_device FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?",
            arguments: [conversationRow, authorRow, entry.client.bytes]
        ) else { return nil }
        try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [row["id"] as Int64])
        try recountUnread(conversationRow, in: db)
        return ForgetTarget(
            conversation: entry.conversation, seq: (row["seq"] as Int64?).map { UInt64($0) }, author: entry.author,
            device: (row["author_device"] as String?).flatMap(ID16.init(uuidString:)), client: entry.client
        )
    }

    /// Whether a message was deleted for me on a phone of this account.
    nonisolated static func isDeletedForMe(_ conversation: ID16, _ author: ID16, _ client: ID16, in db: Database) throws -> Bool {
        try db.int("SELECT 1 FROM message_deleted WHERE target = ?", [historyTarget(conversation, author, client)]) != nil
    }

    nonisolated static func settingsJSON(_ data: Data?) -> [String: Any] {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    nonisolated static func settingsData(_ record: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    func pendingSettings() async -> [SettingsOp] {
        guard let store else { return [] }
        let data = try? await store.read { db in try db.engineValue("settings.pending") }
        return (data ?? nil).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
    }

    // MARK: Local changes

    /// A change made on this device: shown here at once, kept until the account has it.
    func noteSettings(_ ops: [SettingsOp]) async {
        guard let store, !ops.isEmpty else { return }
        _ = try? await store.write { db in
            var pending = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
            pending += ops
            try db.setEngineValue("settings.pending", try JSONEncoder().encode(pending))
        }
        await applyLocally(ops)
        Task { await self.syncSettings() }
    }

    /// The parts of an operation this device shows before the account has it.
    private func applyLocally(_ ops: [SettingsOp]) async {
        guard let store else { return }
        _ = try? await store.write { db in
            for op in ops {
                switch op {
                case .readReceipts(let on):
                    try db.execute(sql: "UPDATE account SET read_receipts = ? WHERE id = 1", arguments: [on])
                    // Chosen here: in force at once, before the account's record is read.
                    try db.setEngineValue("settings.receipts-chosen", Data([1]))
                case .pin(let conversation, let on):
                    if on {
                        let next = (try db.int("SELECT max(pin_order) FROM conversation") ?? -1) + 1
                        try db.execute(sql: "UPDATE conversation SET pin_order = coalesce(pin_order, ?) WHERE server_id = ?", arguments: [next, conversation])
                    } else {
                        try db.execute(sql: "UPDATE conversation SET pin_order = NULL WHERE server_id = ?", arguments: [conversation])
                    }
                case .mark(let conversation, let on):
                    try db.execute(sql: "UPDATE conversation SET marked_unread = ? WHERE server_id = ?", arguments: [on, conversation])
                case .clear, .trust, .trustAuto, .deleteMessage:
                    break
                }
            }
        }
        await publishAll()
    }

    func setPinned(_ pinned: Bool, conversationID: String) async {
        guard ID16(uuidString: conversationID) != nil else { return }
        await noteSettings([.pin(conversationID, pinned)])
    }

    func setMarkedUnread(_ unread: Bool, conversationID: String) async {
        guard ID16(uuidString: conversationID) != nil else { return }
        let current = (try? await store?.read { db in
            try db.int("SELECT marked_unread FROM conversation WHERE server_id = ?", [conversationID])
        }) ?? nil
        guard current.map({ ($0 == 1) != unread }) ?? false else { return }
        await noteSettings([.mark(conversationID, unread)])
    }

    /// The account's choice about a contact's key, after the person verified it or accepted a
    /// change: the account's other devices follow. `automatic`: an unverified friend's new key
    /// taken by itself, which never overwrites a verified mark (`trustAuto`).
    func noteTrustChoice(_ account: ID16, automatic: Bool = false) async {
        guard let t = await pin(of: account), t.state != .changed else { return }
        let key = Base64URL.encode(t.pinnedKey.raw)
        let verified = t.state == .verified
        if let stored = await accountTrust(account), stored.key == key, stored.verified == verified, automatic || !stored.auto { return }
        await noteSettings([automatic && !verified ? .trustAuto(account.uuidString, key: key) : .trust(account.uuidString, key: key, verified: verified)])
    }

    /// What the account's settings record says about a contact's key, with this device's changes
    /// that have not reached the server yet on top: the key the account accepted, whether someone
    /// on the account verified it, and whether it was taken by itself.
    func accountTrust(_ account: ID16) async -> (key: String, verified: Bool, auto: Bool)? {
        var record = await knownSettings() ?? [:]
        for op in await pendingSettings() { Self.apply(op, to: &record) }
        guard let entry = (record["trust"] as? [String: Any])?[account.uuidString] as? [String: Any], let key = entry["key"] as? String
        else { return nil }
        return (key, entry["verified"] as? Bool ?? false, entry["auto"] as? Bool ?? false)
    }

    // MARK: With the server

    /// Reads the record, writes this device's pending changes on top, and applies the result.
    /// A failure changes nothing; the next start, stream event or change tries again.
    func syncSettings() async {
        guard !settingsSyncing else {
            settingsAgain = true
            return
        }
        settingsSyncing = true
        defer { settingsSyncing = false }
        repeat {
            settingsAgain = false
            await syncSettingsOnce()
        } while settingsAgain
    }

    private func syncSettingsOnce() async {
        for _ in 0..<3 {
            guard let store, let token, let keys = accountDataKeys() else { return }
            let persisted = await pendingSettings()
            // A device that held its Read Receipts switch Off before the account kept it: Off
            // becomes the account's (On is the default and needs no write).
            let receiptsOff = (try? await store.read({ db in try db.int("SELECT read_receipts FROM account WHERE id = 1") })) == 0
            let outcome = await settingsRound(pending: persisted, known: await knownSettings(), keys: keys, token: token, receiptsOff: receiptsOff)
            guard self.token == token else { return }
            switch outcome {
            case .read(let record, let revision):
                await adoptSettings(record, revision: revision)
                return
            case .wrote(let record, let revision):
                // Only operations that were stored count; one added for an older device's switch
                // was not. Only what was written leaves the pending list; a change made meanwhile
                // stays.
                let count = persisted.count
                _ = try? await store.write { db in
                    var now = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
                    now.removeFirst(min(count, now.count))
                    try db.setEngineValue("settings.pending", now.isEmpty ? nil : try JSONEncoder().encode(now))
                }
                await adoptSettings(record, revision: revision)
                return
            case .conflict: continue
            case .skipped: return
            case .failed(let error):
                handleSessionError(error, token: token)
                return
            }
        }
    }

    enum SettingsRound {
        /// Nothing to write: the record as read, to apply.
        case read([String: Any], revision: UInt64)
        /// The operations went on top: the record as written.
        case wrote([String: Any], revision: UInt64)
        /// Another device wrote first: read again.
        case conflict
        /// Left alone (a newer Plain's record; one this device cannot read or that is older than
        /// the one it applied, with nothing to write; too large to seal).
        case skipped
        case failed(APIError)
    }

    /// One read of the account's settings record and, with operations, one write of them on top.
    /// `known`: the record as this device last applied it. Used by the sync and by a sign-out's
    /// leftovers, sent after the phone's data is gone (`flushLeftovers`).
    func settingsRound(
        pending persisted: [SettingsOp], known last: [String: Any]?, keys: AccountData.Keys, token: String, receiptsOff: Bool
    ) async -> SettingsRound {
        let read: SettingsWire.Read
        do { read = try await api.call("GET", "/v1/account/settings", token: token) } catch { return .failed(error) }
        var record: [String: Any] = [:]
        var pending = persisted
        if let blob = read.blob {
            switch keys.openSettings(blob.data) {
            case .plaintext(let json): record = Self.settingsJSON(json)
            case .newerVersion:
                // A newer Plain wrote it: left alone; this device keeps its own choices.
                return .skipped
            case .otherKey:
                // Sealed under a key the account replaced (§6): no record for this key.
                Self.log.error("settings record under another key; written anew")
            case .unreadable:
                // Never taken as "nothing chosen": this device keeps what it has until a
                // change of its own writes a readable record.
                Self.log.error("settings record unreadable")
                guard !pending.isEmpty, let last else { return .skipped }
                record = last
            }
        }
        // A record older than one this device already applied (a server serving an old
        // copy): ignored, and a change of this device's goes on top of the newer one it knows.
        let known = last.map(Self.generation) ?? 0
        if Self.generation(record) < known {
            Self.log.error("settings record older than the one applied here")
            guard !pending.isEmpty, let last else { return .skipped }
            record = last
        }
        if record["read_receipts"] == nil, receiptsOff, !pending.contains(where: { if case .readReceipts = $0 { true } else { false } }) {
            pending.append(.readReceipts(false))
        }
        guard !pending.isEmpty else { return .read(record, revision: read.revision) }
        for op in pending { Self.apply(op, to: &record) }
        // The record's own count of writes, sealed with it: a device never goes back to a
        // lower one.
        record["gen"] = max(Self.generation(record), known) + 1
        var blob = try? keys.sealSettings(Self.settingsData(record))
        // Too large: the oldest deletions go first (they are what grows), until it fits.
        var keep = Self.deletedEntries(record).count
        while blob == nil, keep > 0 {
            keep = keep * 3 / 4
            Self.trimDeleted(&record, keep: keep)
            blob = try? keys.sealSettings(Self.settingsData(record))
        }
        guard let blob else {
            Self.log.error("settings too large to seal")
            return .skipped
        }
        do {
            let written: SettingsWire.Written = try await api.call(
                "PUT", "/v1/account/settings", token: token, body: SettingsWire.Write(base: read.revision, blob: Wire.B64(blob))
            )
            return .wrote(record, revision: written.revision)
        } catch {
            return error.code == "revision_conflict" ? .conflict : .failed(error)
        }
    }

    nonisolated static func generation(_ record: [String: Any]) -> UInt64 { (record["gen"] as? NSNumber)?.uint64Value ?? 0 }

    private func knownGeneration() async -> UInt64 {
        guard let last = await knownSettings() else { return 0 }
        return Self.generation(last)
    }

    /// The record as this device last applied it.
    func knownSettings() async -> [String: Any]? {
        if let lastSettings { return lastSettings }
        let data = try? await store?.read { db in try db.engineValue("settings.record") }
        guard let data = data ?? nil else { return nil }
        lastSettings = Self.settingsJSON(data)
        return lastSettings
    }

    /// Makes this device match the account's record (with any change still pending on top).
    private func adoptSettings(_ record: [String: Any], revision: UInt64) async {
        guard let store else { return }
        if Self.generation(record) < (await knownGeneration()) { return }
        var shown = record
        for op in await pendingSettings() { Self.apply(op, to: &shown) }
        lastSettings = shown
        let data = Self.settingsData(shown)
        _ = try? await store.write { db in
            try db.setEngineValue("settings.record", data)
            try db.setEngineValue("settings.restored", Data([1]))
        }
        await applySettings(shown)
    }

    /// Applies a record to the store: every value, for the conversations this device holds. Run
    /// again when a conversation arrives.
    func applySettings(_ record: [String: Any]) async {
        guard let store else { return }
        let receipts = (record["read_receipts"] as? Bool) ?? true
        let pins = (record["pins"] as? [String]) ?? []
        let marks = Set((record["unread_marks"] as? [String]) ?? [])
        let cleared = ((record["cleared"] as? [String: Any]) ?? [:]).compactMapValues { ($0 as? NSNumber)?.uint64Value }
        let deleted = Self.deletedEntries(record)
        let wasOn = await readReceiptsOn()
        let forget = (try? await store.write { db -> [ForgetTarget] in
            var forget = [ForgetTarget]()
            try db.execute(sql: "UPDATE account SET read_receipts = ? WHERE id = 1", arguments: [receipts])
            try db.execute(sql: "UPDATE conversation SET pin_order = NULL WHERE pin_order IS NOT NULL")
            for (i, c) in pins.enumerated() {
                try db.execute(sql: "UPDATE conversation SET pin_order = ? WHERE server_id = ?", arguments: [i, c])
            }
            try db.execute(sql: "UPDATE conversation SET marked_unread = 0 WHERE marked_unread = 1")
            for c in marks {
                try db.execute(sql: "UPDATE conversation SET marked_unread = 1 WHERE server_id = ?", arguments: [c])
            }
            for (c, through) in cleared {
                guard let server = ID16(uuidString: c), let id = try db.conversationRowID(server) else { continue }
                forget += try Self.applyClear(id, server: server, through: through, in: db)
            }
            // Messages deleted for me: the new ones go here too. The table mirrors the record
            // (with this phone's deletions not written yet), so it stays as small as the record.
            let had = Set(try Data.fetchAll(db, sql: "SELECT target FROM message_deleted"))
            var wanted = Set(deleted.map(\.target))
            let pending = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
            for case .deleteMessage(let c, let key, _, _) in pending {
                guard let conversation = ID16(uuidString: c), let bytes = Base64URL.decode(key), bytes.count == 32,
                      let author = ID16(blob: bytes.prefix(16)), let client = ID16(blob: bytes.suffix(16))
                else { continue }
                wanted.insert(Self.historyTarget(conversation, author, client))
            }
            for entry in deleted where !had.contains(entry.target) {
                if let target = try Self.deleteForMe(entry, in: db) {
                    forget.append(target)
                }
            }
            for target in had.subtracting(wanted) {
                try db.execute(sql: "DELETE FROM message_deleted WHERE target = ?", arguments: [target])
            }
            return forget
        }) ?? []
        await self.forget(forget)
        if !cleared.isEmpty || !forget.isEmpty {
            await cancelOrphanedUploads()
            await sweepAttachmentFiles()
        }
        if wasOn, !receipts {
            await dropReadReceipts()
            // Turned off on another phone: this one stops showing typing too.
            clearTypingIn()
        }
        // Keys the person verified or accepted on another device, and keys this device holds that
        // the account never accepted (review N13; "hold only verified friends").
        for (account, value) in (record["trust"] as? [String: Any]) ?? [:] {
            guard let a = ID16(uuidString: account), a != own?.account, let entry = value as? [String: Any], let key = entry["key"] as? String
            else { continue }
            await reconcileTrust(a, key: key, verified: entry["verified"] as? Bool ?? false, auto: entry["auto"] as? Bool ?? false)
        }
        await publishAll()
    }

    /// A chat deleted on another phone leaves the list, unless a message of this phone is still
    /// on its way there (no `seq` yet): the chat stays so its send can be seen. The settings
    /// record and the `sync` message both come here, so either order ends the same.
    nonisolated static func hideCleared(_ id: Int64, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE conversation SET state = 3, unread_count = 0 WHERE id = ? AND state IN (0, 1)
                  AND NOT EXISTS (SELECT 1 FROM message WHERE conversation_id = ? AND seq IS NULL)
                """,
            arguments: [id, id]
        )
    }

    /// The record as last applied, again: a conversation that just arrived gets its pin, mark and
    /// deletion.
    func reapplySettings() async {
        guard let store else { return }
        if lastSettings == nil {
            let data = try? await store.read { db in try db.engineValue("settings.record") }
            guard let data = data ?? nil else { return }
            lastSettings = Self.settingsJSON(data)
        }
        guard var record = lastSettings else { return }
        for op in await pendingSettings() { Self.apply(op, to: &record) }
        await applySettings(record)
    }

    // MARK: Read Receipts (M18)

    /// Read receipts go out, and others' Read shows, only with the switch On, and only once this
    /// device has read the account's choice or the person chose here (a new phone never sends
    /// one before it knows). The Read Receipts row shows the same value (sync minors).
    func readReceiptsOn() async -> Bool {
        guard let store else { return false }
        return (try? await store.read { db in try Self.readReceiptsOn(db) }) ?? false
    }

    nonisolated static func readReceiptsOn(_ db: Database) throws -> Bool {
        guard try db.int("SELECT read_receipts FROM account WHERE id = 1") == 1 else { return false }
        return try db.engineValue("settings.restored") != nil || db.engineValue("settings.receipts-chosen") != nil
    }

    /// Turning the switch Off drops the `read` receipts still waiting to go.
    func dropReadReceipts() async {
        guard let store else { return }
        _ = try? await store.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, content FROM outbox WHERE kind = ?", arguments: [StoredOutboxKind.receipt.rawValue])
            for r in rows {
                guard let content = try? JSONDecoder().decode(OutboxContent.self, from: r["content"] as Data),
                      case .receipt(.read, _)? = try? Body.parse(content.body)
                else { continue }
                try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [r["id"] as Int64])
            }
        }
    }

    // MARK: Names to friends' new devices (M25)

    /// Sends this account's name again to every conversation with `account`, and the name of each
    /// named group this account administers there: a device the friend added, or a key change the
    /// person accepted, never heard them.
    func resendAccountData(to account: ID16) async {
        guard let store, let own else { return }
        let rows: [(id: String, group: Bool, title: String?)] = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT v.server_id, v.kind, v.title FROM conversation v JOIN member m ON m.conversation_id = v.id
                    JOIN contact c ON c.id = m.contact_id WHERE v.state = 0 AND m.left_version IS NULL AND c.account_id = ?
                    """,
                arguments: [account.uuidString]
            ).map { (id: $0["server_id"] as String, group: ($0["kind"] as Int64) == 1, title: $0["title"] as String?) }
        }) ?? []
        for row in rows {
            guard let conversation = ID16(uuidString: row.id) else { continue }
            _ = try? await store.write { db in
                try db.execute(sql: "UPDATE conversation SET profile_sent = 0 WHERE server_id = ?", arguments: [row.id])
            }
            await sendProfileIfNeeded(conversation)
            guard row.group, let title = row.title, !title.isEmpty, let chain = await chain(of: conversation),
                  chain.sendRefusal(for: own.account) == nil, chain.sendState.isAdmin(own.account)
            else { continue }
            await sendGroupName(title, conversation: conversation, hash: chain.sendState.hash)
        }
        wakeOutbox()
    }

    /// Queues the group's name as a `group_meta` tied to the commit it describes (protocol §9).
    func sendGroupName(_ name: String, conversation: ID16, hash: Bytes32) async {
        guard let store else { return }
        let now = nowMs
        _ = try? await store.write { db in
            guard let row = try db.conversationRowID(conversation) else { return }
            let content = OutboxContent(
                body: BodyEncoder.groupMeta(commit: hash, name: name), envelopeClass: EnvelopeClass.control.rawValue, audience: .members
            )
            try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
        }
    }
}
