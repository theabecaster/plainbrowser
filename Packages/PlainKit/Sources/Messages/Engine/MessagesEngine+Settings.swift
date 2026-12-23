import BrowserCore
import Foundation
import MessagesCore
import PlainShared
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
        /// The pinned chats in the order this device showed after a drag (owner, 2026-12-18).
        /// Applied to a record, the chats it names that are still pinned take its order, in the
        /// places they hold there; a chat pinned elsewhere that it does not name keeps its place,
        /// and it never pins anything. Like every operation here it is idempotent, alone and in
        /// sequence: a pass may apply the pending list more than once.
        case pinOrder([String])
        case mark(String, Bool)
        case clear(String, UInt64)
        /// The id of the conversation's latest delete (`cleared_by`, review r28).
        case clearedBy(String, String)
        /// An account's key as accepted here, and whether it was verified by its code. `basis`:
        /// what the record said when it was chosen; nil from an older build, whose choice
        /// replaces whatever is there.
        case trust(String, key: String, verified: Bool, basis: TrustBasis? = nil)
        /// An unverified friend's new key, taken by itself ("hold only verified friends"). It
        /// never replaces a key someone on the account verified: that stays the record, and the
        /// device that took the new key holds it again when it reads the record.
        case trustAuto(String, key: String)
        /// A chat's Hide Media (docs/decisions.md, "Hidden messages").
        case hideMedia(String, Bool)
        /// A message marked hidden, or unmarked: the chat's server id, the message's client id.
        case hideMessage(String, String, Bool)
        /// An item of a chat's gallery pinned or unpinned, for the user only: the chat's server id,
        /// the item's name (`MessagesEngine.galleryKey`), and when it was pinned (milliseconds
        /// since 1970, nil when unpinning or from an older build). docs/research/chat-gallery-design.md §7.
        case galleryPin(String, String, Bool, at: UInt64? = nil)
        /// A one-time moment the account has had (`taught`, owner 2026-12-16): the record keeps
        /// every topic any device of the account had; one is never taken back.
        case taught(String)
    }

    /// The entry a trust choice was made against, so a choice that reaches the record late never
    /// replaces a mark another phone made meanwhile (docs/research/messages-trust-serial.md §4).
    struct TrustBasis: Codable, Sendable, Equatable {
        /// Nil: there was no entry.
        var entry: TrustEntry?
        /// A mark this phone holds that the record lost.
        var isRepair: Bool?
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

    /// Clears cached account key / data keys (called on key change, join, replace, revoke, or pin change).
    func invalidateAccountKeyCache() {
        current.cachedAccountKey = nil
        current.dataKeys = nil
    }

    /// Reads an active private prekey from the session cache, falling back to Keychain once per id.
    func cachedPrekey(_ id: ID16) -> PrekeyPrivate? {
        guard let s = scope else { return nil }
        if let hit = s.prekeyCache[id] { return hit }
        guard let loaded = try? config.secrets.prekey(id) else { return nil }
        s.prekeyCache[id] = loaded
        return loaded
    }

    /// The keys this device opens and seals the account's data with: its account key, while it is
    /// the key of the account's list as this device pinned it.
    func accountDataKeys() -> AccountData.Keys? {
        guard let s = scope, let own = s.own else { return nil }
        let pinned = s.trust[own.account]?.head.list.accountKey
        // Fast path: cached keys already match this account and its current pinned key (no Keychain XPC).
        if let cached = s.dataKeys, cached.account == own.account {
            if let pinned {
                if cached.keyID == AccountData.keyID(accountKey: pinned) { return cached }
            } else if let cachedKey = s.cachedAccountKey, cachedKey.account == own.account,
                      cached.keyID == AccountData.keyID(accountKey: cachedKey.key.publicKey) {
                return cached
            }
        }
        guard let key = ownAccountKey(own.account) else { return nil }
        if let pinned, pinned != key.publicKey { return nil }
        let keys = AccountData.Keys(key, account: own.account)
        s.dataKeys = keys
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
            // A pin goes last; one already pinned keeps the place the person gave it (applied
            // again, it must not move to the end).
            if on, !pins.contains(conversation) { pins.append(conversation) }
            if !on { pins.removeAll { $0 == conversation } }
            // Never cut to the grid's room: a phone pins at most `messagesMaxPinned` (the list
            // refuses more), but a pending list put on a record that already has it (a lost
            // answer) can hold one more for a moment, and two phones can pin at once. Cutting
            // there unpinned the oldest chat (fix-pin-resend-drop); the list shows the rest first
            // among the rows.
            record["pins"] = pins
        case .pinOrder(let order):
            let pins = (record["pins"] as? [String]) ?? []
            record["pins"] = Self.orderedPins(pins, by: order)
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
        case .clearedBy(let conversation, let deleteID):
            var by = (record["cleared_by"] as? [String: Any]) ?? [:]
            by[conversation] = deleteID
            record["cleared_by"] = by
        case .trust(let account, let key, let verified, let basis):
            var trust = (record["trust"] as? [String: Any]) ?? [:]
            if let basis {
                let now = trustEntry(trust[account])
                let choice = TrustChoice(key: key, mark: verified ? .checked : .accepted, basis: basis.entry, isRepair: basis.isRepair ?? false)
                guard choice.applied(to: now) != now else { break }
            }
            trust[account] = ["key": key, "verified": verified]
            record["trust"] = trust
        case .trustAuto(let account, let key):
            var trust = (record["trust"] as? [String: Any]) ?? [:]
            // Nor one the person accepted for this same key.
            if let entry = trust[account] as? [String: Any], entry["verified"] as? Bool == true || entry["key"] as? String == key { break }
            trust[account] = ["key": key, "verified": false, "auto": true]
            record["trust"] = trust
        case .hideMedia(let conversation, let on):
            var chats = (record["hide_media"] as? [String]) ?? []
            chats.removeAll { $0 == conversation }
            if on { chats.append(conversation) }
            record["hide_media"] = chats
        case .hideMessage(let conversation, let message, let on):
            var hidden = (record["hidden"] as? [String: Any]) ?? [:]
            var marks = (hidden[conversation] as? [String]) ?? []
            if on {
                // Once is enough; past the record's limit a mark stays on the phone that made it
                // (`local_only`, `keepOverflow`).
                guard !marks.contains(message), Self.hiddenMarkCount(hidden) < FixedChoices.messagesHiddenSyncedMarks else { break }
                marks.append(message)
            } else {
                marks.removeAll { $0 == message }
            }
            hidden[conversation] = marks.isEmpty ? nil : marks
            record["hidden"] = hidden
        case .taught(let topic):
            var topics = (record["taught"] as? [String]) ?? []
            if !topics.contains(topic) { topics.append(topic) }
            record["taught"] = topics
        case .galleryPin(let conversation, let item, let on, let at):
            if on {
                // A pin again moves it to the newest; past the count or record size limit a new
                // one stays on the phone that made it (`local_only`, `keepOverflow`).
                _ = Self.addGalleryPin(item, in: conversation, at: at, to: &record)
            } else {
                var pins = (record["gallery_pins"] as? [String: Any]) ?? [:]
                var items = (pins[conversation] as? [String]) ?? []
                items.removeAll { $0 == item }
                pins[conversation] = items.isEmpty ? nil : items
                record["gallery_pins"] = pins
                var pinAt = (record["gallery_pin_at"] as? [String: Any]) ?? [:]
                let stillPinned = pins.values.contains { ($0 as? [String])?.contains(item) == true }
                if !stillPinned { pinAt[item] = nil }
                record["gallery_pin_at"] = pinAt.isEmpty ? nil : pinAt
            }
        }
    }

    /// A friend's entry in the record's `trust`; nil for none, or for one that names no key.
    nonisolated static func trustEntry(_ json: Any?) -> TrustEntry? {
        guard let entry = json as? [String: Any], let key = entry["key"] as? String else { return nil }
        return TrustEntry(key: key, mark: entry["verified"] as? Bool == true ? .checked : entry["auto"] as? Bool == true ? .auto : .accepted)
    }

    /// The operation that takes a choice to the account's record.
    nonisolated static func trustOp(_ choice: TrustChoice, of account: ID16) -> SettingsOp {
        guard choice.mark != .auto else { return .trustAuto(account.uuidString, key: choice.key) }
        return .trust(
            account.uuidString, key: choice.key, verified: choice.mark == .checked,
            basis: TrustBasis(entry: choice.basis, isRepair: choice.isRepair ? true : nil)
        )
    }

    /// `pins` with the chats `order` names in `order`'s order, in the places they hold in `pins`;
    /// every other pin keeps its place, and nothing is added. Idempotent.
    nonisolated static func orderedPins(_ pins: [String], by order: [String]) -> [String] {
        // The pinned chats it names, each once, in its order; they take the places those chats hold.
        let pinned = Set(pins)
        var seen = Set<String>()
        var named = order.filter { pinned.contains($0) && seen.insert($0).inserted }.makeIterator()
        return pins.map { pin in seen.contains(pin) ? (named.next() ?? pin) : pin }
    }

    /// How many hidden marks a record holds, every chat's.
    nonisolated static func hiddenMarkCount(_ hidden: [String: Any]) -> Int {
        hidden.values.reduce(0) { $0 + (($1 as? [String])?.count ?? 0) }
    }

    /// A synced gallery pin moved to `local_only` during a write because the complete record grew
    /// past `AccountData.settingsMaxBlobBytes`.
    struct EvictedGalleryPin: Sendable, Equatable {
        let conversation: String
        let item: String
        let at: UInt64?
    }

    /// The `gallery_pin_at` map from a settings record (item key to milliseconds since 1970).
    /// Entries missing or invalid are omitted (treated as unknown, older than any known time).
    nonisolated static func galleryPinTimes(in record: [String: Any]) -> [String: UInt64] {
        let boolType = type(of: NSNumber(value: true))
        return ((record["gallery_pin_at"] as? [String: Any]) ?? [:]).compactMapValues { raw -> UInt64? in
            guard let number = raw as? NSNumber, type(of: number) != boolType,
                  let value = Int64(exactly: number), value >= 0
            else { return nil }
            return UInt64(value)
        }
    }

    /// Adds (or moves to newest) `item` in `record["gallery_pins"]` and writes `at` to
    /// `record["gallery_pin_at"]` when both the synced count cap and the complete serialized
    /// record's sealed size limit allow it. Leaves `record` unchanged and returns false otherwise.
    @discardableResult
    nonisolated static func addGalleryPin(_ item: String, in conversation: String, at: UInt64?, to record: inout [String: Any]) -> Bool {
        var pins = (record["gallery_pins"] as? [String: Any]) ?? [:]
        var items = (pins[conversation] as? [String]) ?? []
        let had = items.contains(item)
        guard had || galleryPinCount(pins) < FixedChoices.messagesGalleryPinsSynced else { return false }
        items.removeAll { $0 == item }
        items.append(item)
        pins[conversation] = items
        var pinAt = (record["gallery_pin_at"] as? [String: Any]) ?? [:]
        if let at { pinAt[item] = at }
        var candidate = record
        candidate["gallery_pins"] = pins
        candidate["gallery_pin_at"] = pinAt.isEmpty ? nil : pinAt
        guard AccountData.settingsCanSeal(jsonBytes: settingsData(candidate).count) else { return false }
        record = candidate
        return true
    }

    /// Removes the newest synced gallery pin from `record` (by `gallery_pin_at`, unknown older
    /// than any known time, ties by record order) so a write that grew past the sealed limit can
    /// move it to `local_only`. Nil when `record` holds no synced gallery pins.
    nonisolated static func evictNewestGalleryPin(from record: inout [String: Any]) -> EvictedGalleryPin? {
        var pins = (record["gallery_pins"] as? [String: Any]) ?? [:]
        let times = galleryPinTimes(in: record)
        var best: (chat: String, item: String, at: UInt64?, indexInChat: Int)?
        for (chat, raw) in pins {
            guard let items = raw as? [String], !items.isEmpty else { continue }
            for (index, item) in items.enumerated() {
                let candidate = (chat: chat, item: item, at: times[item], indexInChat: index)
                if let current = best {
                    if isNewerGalleryPin(candidate, than: current) { best = candidate }
                } else {
                    best = candidate
                }
            }
        }
        guard let victim = best else { return nil }
        var items = (pins[victim.chat] as? [String]) ?? []
        items.remove(at: victim.indexInChat)
        pins[victim.chat] = items.isEmpty ? nil : items
        let hasAnyPins = pins.values.contains { ($0 as? [String])?.isEmpty == false }
        record["gallery_pins"] = pins.isEmpty ? nil : pins
        if hasAnyPins {
            var pinAt = (record["gallery_pin_at"] as? [String: Any]) ?? [:]
            let stillPinned = pins.values.contains { ($0 as? [String])?.contains(victim.item) == true }
            if !stillPinned { pinAt[victim.item] = nil }
            record["gallery_pin_at"] = pinAt.isEmpty ? nil : pinAt
        } else {
            record["gallery_pin_at"] = nil
        }
        return EvictedGalleryPin(conversation: victim.chat, item: victim.item, at: victim.at)
    }

    private nonisolated static func isNewerGalleryPin(
        _ a: (chat: String, item: String, at: UInt64?, indexInChat: Int),
        than b: (chat: String, item: String, at: UInt64?, indexInChat: Int)
    ) -> Bool {
        switch (a.at, b.at) {
        case (.some(let ta), .some(let tb)) where ta != tb: return ta > tb
        case (.some, .none): return true
        case (.none, .some): return false
        default:
            if a.indexInChat != b.indexInChat { return a.indexInChat > b.indexInChat }
            if a.chat != b.chat { return a.chat > b.chat }
            return a.item > b.item
        }
    }

    nonisolated static func settingsJSON(_ data: Data?) -> [String: Any] {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    nonisolated static func settingsData(_ record: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    func readPendingSettings() async throws -> [SettingsOp] {
        guard let store else { return [] }
        guard let data = try await store.read({ db in try db.engineValue("settings.pending") }) else { return [] }
        return try JSONDecoder().decode([SettingsOp].self, from: data)
    }

    func pendingSettings() async -> [SettingsOp] {
        (try? await readPendingSettings()) ?? []
    }

    // MARK: Local changes

    /// A change made on this device: shown here at once, kept until the account has it. Both in
    /// one transaction: a change shown here is never missing from what goes to the account (which
    /// would bring the old value back at the next read), and one that could not be kept is not
    /// shown. False when it could not be stored: a Hide the store did not take stays covered
    /// ahead (`MessagesService.settle`), an Unhide that failed ends there at once.
    @discardableResult
    ///
    /// `onlyIf`, read in the same transaction as the write: false keeps nothing and returns false
    /// (a pin whose message went while it was on its way, review code-9).
    func noteSettings(_ ops: [SettingsOp], onlyIf condition: (@Sendable (Database) throws -> Bool)? = nil) async -> Bool {
        guard !ops.isEmpty else { return true }
        // No store (signed out, or not open yet): nothing was kept, so nothing reports success.
        guard let s = scope, let store = s.store else { return false }
        let key = s.key
        let kept = await store.attempt("messages.noteSettings", { db -> Bool in
            if let condition, try !condition(db) { return false }
            try Self.keepSettings(ops, in: db)
            return true
        })
        guard kept == true, s.live else { return false }
        if ops.contains(where: { if case .readReceipts = $0 { true } else { false } }) { silencePendingReads() }
        // A hidden-messages change: the chat's open thread reads its messages again.
        for conversation in Set(ops.compactMap(\.hiddenConversation)) { emit(.messagesChanged(conversationID: conversation)) }
        await publishAll()
        _ = Self.$bound.withValue(key) { Task { await self.syncSettings() } }
        return true
    }

    /// `noteSettings`' writes, in the caller's transaction.
    nonisolated static func keepSettings(_ ops: [SettingsOp], in db: Database) throws {
        var pending = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
        for op in ops {
            // An order names every chat pinned here as it is written, so an order written later
            // names all an earlier one did: replayed together (a sync pass may put the pending
            // list on a record twice), the last one decides, as on the first pass (Codex r2).
            var op = op
            if case .pinOrder(let order) = op {
                op = .pinOrder(orderedPins(try localPins(in: db), by: order))
            }
            pending.append(op)
            try applyLocally([op], in: db)
            // A chat pinned again after an unpin still waiting goes last here; the pending list
            // put again on a record that already has it (a lost answer) would unpin and pin it
            // again, moving it behind the pins made after it (Codex on fix-pin-resend-drop). The
            // order shown here then goes with it, so a replay ends in the same order.
            if case .pin(_, true) = op, pending.dropLast().contains(where: { if case .pin(_, false) = $0 { true } else { false } }) {
                let order = try localPins(in: db)
                if order.count > 1 { pending.append(.pinOrder(order)) }
            }
        }
        try db.setEngineValue("settings.pending", try JSONEncoder().encode(pending))
    }

    /// The chats pinned on this device, in their order.
    private nonisolated static func localPins(in db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE pin_order IS NOT NULL ORDER BY pin_order")
    }

    /// The parts of an operation this device shows before the account has it.
    private nonisolated static func applyLocally(_ ops: [SettingsOp], in db: Database) throws {
        for op in ops {
            switch op {
            case .readReceipts(let on):
                try db.execute(sql: "UPDATE account SET read_receipts = ? WHERE id = 1", arguments: [on])
                // Chosen here: in force at once, before the account's record is read.
                try db.setEngineValue("settings.receipts-chosen", Data([1]))
                // Off: the `read` receipts still waiting go with the switch, never after it.
                if !on { try dropReadReceipts(in: db) }
            case .pin(let conversation, let on):
                if on {
                    let next = (try db.int("SELECT max(pin_order) FROM conversation") ?? -1) + 1
                    try db.execute(sql: "UPDATE conversation SET pin_order = coalesce(pin_order, ?) WHERE server_id = ?", arguments: [next, conversation])
                } else {
                    try db.execute(sql: "UPDATE conversation SET pin_order = NULL WHERE server_id = ?", arguments: [conversation])
                }
            case .pinOrder(let order):
                let pins = try localPins(in: db)
                let moved = orderedPins(pins, by: order)
                guard moved != pins else { break }
                // `pin_order` is unique: every pin leaves its place before any takes a new one.
                try db.execute(sql: "UPDATE conversation SET pin_order = NULL WHERE pin_order IS NOT NULL")
                for (i, c) in moved.enumerated() {
                    try db.execute(sql: "UPDATE conversation SET pin_order = ? WHERE server_id = ?", arguments: [i, c])
                }
            case .mark(let conversation, let on):
                try db.execute(sql: "UPDATE conversation SET marked_unread = ? WHERE server_id = ?", arguments: [on, conversation])
            case .hideMedia(let conversation, let on):
                try db.execute(sql: "UPDATE conversation SET hides_media = ? WHERE server_id = ?", arguments: [on, conversation])
            case .hideMessage(let conversation, let message, let on):
                if on {
                    try db.execute(sql: "INSERT OR IGNORE INTO hidden_mark (conversation, message) VALUES (?, ?)", arguments: [conversation, message])
                } else {
                    try db.execute(sql: "DELETE FROM hidden_mark WHERE conversation = ? AND message = ?", arguments: [conversation, message])
                }
            case .galleryPin(let conversation, let item, let on, let at):
                try mirrorGalleryPin(conversation, item: item, on, at: at, in: db)
            case .taught(let topic):
                try noteTaught([topic], in: db)
            case .clear, .clearedBy, .trust, .trustAuto:
                break
            }
        }
    }

    // MARK: One-time moments (owner, 2026-12-16, countdown-answers-clear)

    /// The topics this device knows the account has had, in its store (`settings.taught`).
    nonisolated static func taughtTopics(in db: Database) throws -> Set<String> {
        guard let data = try db.engineValue("settings.taught"), let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(list)
    }

    /// Adds `topics` to the store's own list (never removes one).
    nonisolated static func noteTaught(_ topics: [String], in db: Database) throws {
        let known = try taughtTopics(in: db)
        let all = known.union(topics)
        guard all != known else { return }
        try db.setEngineValue("settings.taught", try JSONEncoder().encode(all.sorted()))
    }

    func isTaught(_ topic: String) async -> Bool {
        await withSession(orElse: true) {
            guard let store else { return true }
            return (try? await store.read { db in try Self.taughtTopics(in: db).contains(topic) }) ?? true
        }
    }

    /// Notes the moment as had: on this device at once, and in the account's record for the others.
    /// The Lock Screen card learns it from the App Group (`CountdownIntroFile`) and is drawn again.
    func markTaught(_ topic: String) async {
        let changed: Bool = await withSession(orElse: false) {
            guard let store else { return false }
            let known = (try? await store.read { db in try Self.taughtTopics(in: db).contains(topic) }) ?? false
            guard !known else { return false }
            return await noteSettings([.taught(topic)])
        }
        guard changed else { return }
        await noteTaughtCards()
    }

    /// The card's first-time headline goes once the account has had the moment: the account's tag
    /// in the App Group's list, and the cards Plain started drawn again.
    func noteTaughtCards() async {
        guard let tag = await countdownAccountTag(), !tag.isEmpty else { return }
        if CountdownIntroFile.add(tag) { await countdownEffectsRunner?.redrawLiveCards() }
    }

    // MARK: The quick reactions (any-emoji-reactions, owner 2026-12-19)

    // Reaction uses never go in `settings.pending`: an older Plain reading that list fails on a
    // kind it does not know and could drop the rest with it (Codex review 1). This device's own
    // uses not yet in the record wait in `settings.reaction_unsent`; the sync puts them on the
    // record (`settingsRound`). What the row reads, `settings.reaction_uses`, is the record's
    // uses with the unsent on top, set again from each record applied, so every device of the
    // account ends on the record's value (a bounded union alone could differ by device).

    /// Uses kept under `key` (`settings.reaction_uses` or `settings.reaction_unsent`).
    nonisolated static func reactionUses(_ key: String = "settings.reaction_uses", in db: Database) throws -> ReactionUses {
        guard let data = try db.engineValue(key),
              let raw = try? JSONDecoder().decode([String: [UInt64]].self, from: data) else { return ReactionUses() }
        return ReactionUses(raw)
    }

    /// Stores what the row reads and moves the row's revision on (`publishQuickReactions`).
    nonisolated static func setReactionUses(_ uses: ReactionUses, in db: Database) throws {
        guard try uses != reactionUses(in: db) else { return }
        try db.setEngineValue("settings.reaction_uses", uses.isEmpty ? nil : try JSONEncoder().encode(uses.json))
        let revision = (try db.engineValue("settings.reaction_rev")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
        try db.setEngineValue("settings.reaction_rev", Data(String(revision + 1).utf8))
    }

    nonisolated static func reactionRevision(in db: Database) throws -> UInt64 {
        (try db.engineValue("settings.reaction_rev")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
    }

    /// A record applied: the row reads its uses, with this device's unsent on top.
    nonisolated static func adoptReactionUses(from record: [String: Any], in db: Database) throws {
        try setReactionUses(ReactionUses(json: record["reaction_uses"]).merged(reactionUses("settings.reaction_unsent", in: db)), in: db)
    }

    /// A write put `written` on the record: those uses leave the unsent (one noted meanwhile stays).
    nonisolated static func dropWrittenReactionUses(_ written: ReactionUses, in db: Database) throws {
        guard !written.isEmpty else { return }
        let left = try reactionUses("settings.reaction_unsent", in: db).removing(written)
        try db.setEngineValue("settings.reaction_unsent", left.isEmpty ? nil : try JSONEncoder().encode(left.json))
    }

    /// The quick rows for this account now, from the store, with the revision they were read at.
    nonisolated static func quickReactions(in db: Database, nowMs: UInt64) throws -> (revision: UInt64, rows: QuickReactions) {
        (try reactionRevision(in: db), try reactionUses(in: db).quickReactions(now: nowMs / 1000))
    }

    /// A reaction the person added: kept for the account, and the row shown again. Not
    /// `noteSettings`: a reaction lists no chats, so only the row is published, not every list.
    func noteReactionUse(_ emoji: String) async {
        guard let s = scope, let store = s.store, s.live, ReactionEmoji.single(emoji) != nil else { return }
        let key = s.key
        let now = nowMs
        let row = await store.attempt("messages.noteReactionUse") { db -> (revision: UInt64, rows: QuickReactions) in
            var unsent = try Self.reactionUses("settings.reaction_unsent", in: db)
            unsent.note(emoji, at: now / 1000)
            try db.setEngineValue("settings.reaction_unsent", try JSONEncoder().encode(unsent.json))
            var uses = try Self.reactionUses(in: db)
            uses.note(emoji, at: now / 1000)
            try Self.setReactionUses(uses, in: db)
            return try Self.quickReactions(in: db, nowMs: now)
        }
        guard let row, s.live, scope === s else { return }
        emitQuickReactions(row, in: s)
        _ = Self.$bound.withValue(key) { Task { await self.syncSettings() } }
    }

    /// The quick rows as the store holds them now; the defaults signed out.
    func quickReactions() async -> QuickReactions {
        await withSession(orElse: QuickReactions.defaults) {
            guard let store else { return QuickReactions.defaults }
            let now = nowMs
            return (try? await store.read { db in try Self.quickReactions(in: db, nowMs: now).rows }) ?? QuickReactions.defaults
        }
    }

    /// Publishes the quick rows as the store holds them (after a record was applied).
    func publishQuickReactions() async {
        guard let s = scope, let store = s.store, s.live else { return }
        let now = nowMs
        guard let row = try? await store.read({ db in try Self.quickReactions(in: db, nowMs: now) }), s.live, scope === s else { return }
        emitQuickReactions(row, in: s)
    }

    /// Rows read before a newer write never replace it: reads and emits interleave across awaits
    /// (Codex review 1), so each carries the revision it was read at.
    func emitQuickReactions(_ row: (revision: UInt64, rows: QuickReactions), in s: AccountSession) {
        guard row.revision >= s.quickReactionsRevision else { return }
        s.quickReactionsRevision = row.revision
        emit(.quickReactions(row.rows))
    }

    // MARK: Hidden messages

    /// Hide Media for a chat: every photo, video, file and link in it is covered until shown.
    func setHidesMedia(_ on: Bool, conversationID: String) async -> Bool {
        await withSession(orElse: false) {
            // The ids' one spelling (`ID16.uuidString`), as the store and the record keep them.
            guard let conversation = ID16(uuidString: conversationID) else { return false }
            let kept = await noteSettings([.hideMedia(conversation.uuidString, on)])
            if kept {
                if on {
                    let hiddenKeys = await hiddenCountdownKeys(in: [conversation.uuidString])
                    for key in hiddenKeys { notifyCountdownHide(key: key) }
                } else {
                    notifyCountdownSchedulePass()
                }
            }
            return kept
        }
    }

    /// Marks a message hidden, or takes the mark away. Past the account record's limit a new mark
    /// is kept on this phone only (`local_only`), never dropped.
    func setHidden(_ hidden: Bool, messageID rawMessage: String, conversationID rawConversation: String) async -> Bool {
        await withSession(orElse: false) {
            await performSetHidden(hidden, messageID: rawMessage, conversationID: rawConversation)
        }
    }

    private func performSetHidden(_ hidden: Bool, messageID rawMessage: String, conversationID rawConversation: String) async -> Bool {
        guard let conversation = ID16(uuidString: rawConversation), let message = ID16(uuidString: rawMessage), let store else { return false }
        let conversationID = conversation.uuidString, messageID = message.uuidString
        if hidden {
            var record = await knownSettings() ?? [:]
            for op in await pendingSettings() { Self.apply(op, to: &record) }
            if Self.hiddenMarkCount((record["hidden"] as? [String: Any]) ?? [:]) >= FixedChoices.messagesHiddenSyncedMarks {
                let kept = await store.attempt("messages.hideLocalOnly") { db -> Void in
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO hidden_mark (conversation, message, local_only) VALUES (?, ?, 1)", arguments: [conversationID, messageID]
                    )
                } != nil
                emit(.messagesChanged(conversationID: conversationID))
                await publishAll()
                if kept {
                    let key = await countdownKey(messageID: messageID, conversationID: conversationID)
                    if let key { notifyCountdownHide(key: key) }
                }
                return kept
            }
        } else {
            let localOnly = (try? await store.read { db in
                try db.int("SELECT local_only FROM hidden_mark WHERE conversation = ? AND message = ?", [conversationID, messageID])
            }) ?? nil
            if localOnly == 1 {
                // This phone's own mark goes; the account's, if another phone marked it since, goes
                // with the operation below (removing a mark the record lacks changes nothing).
                let removed = await store.attempt("messages.unhideLocalOnly") { db -> Void in
                    try db.execute(sql: "DELETE FROM hidden_mark WHERE conversation = ? AND message = ?", arguments: [conversationID, messageID])
                } != nil
                emit(.messagesChanged(conversationID: conversationID))
                guard removed else { return false }
            }
        }
        let kept = await noteSettings([.hideMessage(conversationID, messageID, hidden)])
        if kept {
            let key = await countdownKey(messageID: messageID, conversationID: conversationID)
            if let key {
                if hidden {
                    notifyCountdownHide(key: key)
                } else {
                    notifyCountdownSchedulePass()
                }
            }
        }
        return kept
    }

    func setPinned(_ pinned: Bool, conversationID: String) async {
        await withSession(orElse: ()) {
            guard ID16(uuidString: conversationID) != nil else { return }
            await noteSettings([.pin(conversationID, pinned)])
        }
    }

    /// The pinned chats in the order the person put them (a drag, VoiceOver's Move), on every
    /// device of the account (`SettingsOp.pinOrder`). Names of chats not pinned change nothing.
    func setPinOrder(_ conversationIDs: [String]) async {
        await withSession(orElse: ()) {
            let order = conversationIDs.filter { ID16(uuidString: $0) != nil }
            guard order.count > 1, Set(order).count == order.count else { return }
            await noteSettings([.pinOrder(order)])
        }
    }

    func setMarkedUnread(_ unread: Bool, conversationID: String) async {
        await withSession(orElse: ()) {
            guard ID16(uuidString: conversationID) != nil else { return }
            let current = (try? await store?.read { db in
                try db.int("SELECT marked_unread FROM conversation WHERE server_id = ?", [conversationID])
            }) ?? nil
            guard current.map({ ($0 == 1) != unread }) ?? false else { return }
            await noteSettings([.mark(conversationID, unread)])
        }
    }

    /// What the account's settings record says about a contact's key, with this device's changes
    /// that have not reached the server yet on top: the key the account accepted, whether someone
    /// on the account verified it, and whether it was taken by itself. For a look only: a decision
    /// reads it in its own write (`trustRecord`).
    func accountTrust(_ account: ID16) async -> (key: String, verified: Bool, auto: Bool)? {
        guard let entry = try? await trustEntries()[account] else { return nil }
        return (entry.key, entry.mark == .checked, entry.mark == .auto)
    }

    /// Every entry of `accountTrust`. Throws when the record cannot be read: that is never "nobody
    /// chose".
    func trustEntries() async throws -> [ID16: TrustEntry] {
        guard let s = scope, let store = s.store else { return [:] }
        let seen = s.seenSettings
        return try await store.read { db in Self.trustEntries(in: try Self.trustRecord(seen: seen, in: db)) }
    }

    nonisolated static func trustEntries(in record: [String: Any]) -> [ID16: TrustEntry] {
        var out = [ID16: TrustEntry]()
        for (account, value) in (record["trust"] as? [String: Any]) ?? [:] {
            if let id = ID16(uuidString: account), let entry = trustEntry(value) { out[id] = entry }
        }
        return out
    }

    // MARK: With the server

    /// Reads the record, writes this device's pending changes on top, and applies the result.
    /// A failure changes nothing; the next start, stream event or change tries again. Returns
    /// once a pass that began after the call has ended: true when that pass read the record and
    /// applied it (a mention row's tap waits for it, design §3 step 2).
    @discardableResult
    func syncSettings() async -> Bool {
        guard let s = scope else { return false }
        let key = s.key
        guard !s.settingsSyncing else {
            s.settingsAgain = true
            let pass = s.settingsPasses &+ 1
            return await withCheckedContinuation { s.settingsWaiters.append((pass: pass, done: $0)) }
        }
        s.settingsSyncing = true
        defer { s.settingsSyncing = false }
        return await Self.$bound.withValue(key) { await settingsWork(s, sync: true) }
    }

    /// The one owner of the account's settings record on this phone: sync passes and reapplies
    /// (`reapplySettings`) run here one at a time, while `settingsSyncing` is held. A reapply
    /// read the pending list and the last record, then mirrored them in a later transaction: a
    /// sync that wrote and removed operations from the list's front and adopted a newer record in
    /// between was written over by the older record (an unhide undone; Codex on ci-green-2 slice
    /// B). Each sync pass asked for meanwhile, and each reapply, follows the one under way.
    private func settingsWork(_ s: AccountSession, sync firstSync: Bool) async -> Bool {
        var read = false
        var syncNow = firstSync
        while scope === s {
            if syncNow {
                s.settingsAgain = false
                s.settingsPasses &+= 1
                read = await syncSettingsOnce()
                guard scope === s else { return false }
                let pass = s.settingsPasses
                let ended = s.settingsWaiters.filter { $0.pass <= pass }
                s.settingsWaiters.removeAll { $0.pass <= pass }
                for waiter in ended { waiter.done.resume(returning: read) }
            }
            if s.settingsReapply {
                s.settingsReapply = false
                let waiting = s.reapplyWaiters
                s.reapplyWaiters = []
                await reapplyOnce(s)
                for waiter in waiting { waiter.resume() }
            }
            guard s.settingsAgain || s.settingsReapply else { break }
            syncNow = s.settingsAgain
        }
        return read
    }

    /// True when the record was read and applied (a record left alone, a conflict that never
    /// settled or a failure: false).
    private func syncSettingsOnce() async -> Bool {
        guard let s = scope else { return false }
        for _ in 0..<3 {
            guard s.live, let startStore = s.store, let token = s.token, let keys = accountDataKeys() else { return false }
            let persisted = await pendingSettings()
            guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return false }
            let unsentUses = (try? await readStore.read { db in try Self.reactionUses("settings.reaction_unsent", in: db) }) ?? ReactionUses()
            // A device that held its Read Receipts switch Off before the account kept it: Off
            // becomes the account's (On is the default and needs no write).
            let receiptsOff = (try? await readStore.read({ db in try db.int("SELECT read_receipts FROM account WHERE id = 1") })) == 0
            let outcome = await settingsRound(
                pending: persisted, known: await newestSettings(), keys: keys, token: token, receiptsOff: receiptsOff, mayEvictPins: true,
                uses: unsentUses
            )
            guard s.live, s.token == token, let writeStore = s.store, startStore.sameLease(writeStore) else { return false }
            switch outcome {
            case .read(let record, let revision):
                // Read but not applied (a write that failed, a newer record applied meanwhile):
                // not a pass the tap can trust (design §3 step 2).
                return await adoptSettings(record, revision: revision)
            case .wrote(let record, let revision, _):
                // A hide or gallery pin from `persisted` the full record could not take stays on
                // this phone before it leaves the pending list (review round 1: the mirror would
                // drop it). Evicted pins were already persisted `local_only` before the PUT. Not
                // kept: everything stays pending and goes again (each operation is idempotent).
                guard await keepOverflow(persisted, missingFrom: record) else { return false }
                guard s.live, let pendingStore = s.store, startStore.sameLease(pendingStore) else { return false }
                // Only operations that were stored count; one added for an older device's switch
                // was not. Only what was written leaves the pending list; a change made meanwhile
                // stays.
                let count = persisted.count
                // Lost, they stay pending and are written again on top (each is idempotent).
                // The record as written is stored in the same transaction: a successor session (or a
                // reapply) never reads the older record with the written operations already gone
                // from the list (an unhide undone; Codex on ci-green-2 slice B).
                let written = Self.settingsData(record), writtenGeneration = Self.generation(record)
                noteSeenSettings(written, generation: writtenGeneration, in: s)
                let stored = await pendingStore.attempt("messages.settingsWritten") { db -> Bool in
                    // A newer record stored here (this sync built on an older one): nothing written
                    // leaves the list and nothing is adopted; the next sync writes on top of it.
                    let held = try db.engineValue("settings.record").map { Self.generation(Self.settingsJSON($0)) } ?? 0
                    guard held <= writtenGeneration else { return false }
                    var now = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
                    now.removeFirst(min(count, now.count))
                    try db.setEngineValue("settings.pending", now.isEmpty ? nil : try JSONEncoder().encode(now))
                    // The uses read for this write are on the record now (or gave way to its size).
                    try Self.dropWrittenReactionUses(unsentUses, in: db)
                    try db.setEngineValue("settings.record", written)
                    return true
                }
                guard stored == true else {
                    // A newer stored record, or the transaction failed: nothing is adopted, what was
                    // written stays pending, and the cache is read again from the stored record
                    // (Codex rounds 2-4 on B2). The next sync writes on top of it.
                    if scope === s {
                        s.lastSettings = nil
                        if stored == false { s.seenSettings = nil } else { s.seenSettings?.isRefused = true }
                    }
                    return false
                }
                if s.seenSettings?.generation == writtenGeneration { s.seenSettings = nil }
                if scope === s, Self.generation(s.lastSettings ?? [:]) <= writtenGeneration { s.lastSettings = record }
                #if DEBUG
                await afterSettingsWrittenForTests?()
                #endif
                return await adoptSettings(record, revision: revision)
            case .conflict: continue
            case .skipped: return false
            case .older:
                // The server shows an older copy than one seen here that never reached the store.
                guard s.live, let seen = s.seenSettings else { return false }
                return await adoptSettings(Self.settingsJSON(seen.data), revision: 0)
            case .failed(let error):
                handleSessionError(error, token: token)
                return false
            }
        }
        return false
    }

    enum SettingsRound {
        /// Nothing to write: the record as read, to apply.
        case read([String: Any], revision: UInt64)
        /// The operations went on top: the record as written, plus any synced gallery pins moved
        /// to `local_only` before the write so the record still seals.
        case wrote([String: Any], revision: UInt64, evictedPins: [EvictedGalleryPin] = [])
        /// Another device wrote first: read again.
        case conflict
        /// Left alone (a newer Plain's record; one this device cannot read or that is older than
        /// the one it applied, with nothing to write; too large to seal; evicted pins could not be
        /// stored locally).
        case skipped
        /// The server's copy is older than the one known here, and there is nothing to write.
        case older
        case failed(APIError)
    }

    /// One read of the account's settings record and, with operations, one write of them on top.
    /// `known`: the record as this device last applied it. Used by the sync and by a sign-out's
    /// leftovers, sent after the phone's data is gone (`flushLeftovers`).
    /// `mayEvictPins`: when true (normal sync), sealing past the blob limit evicts the newest
    /// synced gallery pins after persisting them `local_only` locally before the PUT; when false
    /// (sign-out leftovers, where no local database exists), pins in the record as read are never
    /// evicted—only leftover ops that add gallery pins are dropped to retry sealing.
    func settingsRound(
        pending persisted: [SettingsOp], known last: [String: Any]?, keys: AccountData.Keys, token: String, receiptsOff: Bool,
        mayEvictPins: Bool = true, uses: ReactionUses = ReactionUses()
    ) async -> SettingsRound {
        let read: SettingsWire.Read
        do { read = try await api.call("GET", "/v1/account/settings", token: token) } catch { return .failed(error) }
        var record: [String: Any] = [:]
        var pending = persisted
        var isServers = false
        if let blob = read.blob {
            switch keys.openSettings(blob.data) {
            case .plaintext(let json):
                record = Self.settingsJSON(json)
                isServers = true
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
                guard !pending.isEmpty || !uses.isEmpty, let last else { return .skipped }
                record = last
            }
        }
        // A record older than one this device already applied (a server serving an old
        // copy): ignored, and a change of this device's goes on top of the newer one it knows.
        let known = last.map(Self.generation) ?? 0
        if Self.generation(record) < known {
            Self.log.error("settings record older than the one applied here")
            // A copy that is missing or under another key is no older record: nothing was read.
            guard !pending.isEmpty || !uses.isEmpty, let last else { return isServers ? .older : .skipped }
            record = last
        } else if isServers, mayEvictPins, let s = scope, s.live, s.token == token {
            // A friend's key that comes while this pass writes or stores is decided with it.
            noteSeenSettings(Self.settingsData(record), generation: Self.generation(record), in: s)
        }
        if record["read_receipts"] == nil, receiptsOff, !pending.contains(where: { if case .readReceipts = $0 { true } else { false } }) {
            pending.append(.readReceipts(false))
        }
        // This device's reaction uses not yet on the record (`settings.reaction_unsent`) are a write too.
        let unsentUses = uses.removing(ReactionUses(json: record["reaction_uses"]))
        guard !pending.isEmpty || !unsentUses.isEmpty else { return .read(record, revision: read.revision) }
        // The record's own count of writes, sealed with it: a device never goes back to a
        // lower one. Set before applying ops so size-budgeted ops (gallery pins) measure the
        // exact serialized record that will be sealed.
        record["gen"] = max(Self.generation(record), known) + 1
        let baseRecord = record
        for op in pending { Self.apply(op, to: &record) }
        if !unsentUses.isEmpty { record["reaction_uses"] = ReactionUses(json: record["reaction_uses"]).merged(unsentUses).json }
        // The quick row's learning gives way first: a record at its size limit drops its reaction
        // uses (a nicety, learnt again from use) before any gallery pin leaves it (Codex review 1).
        if record["reaction_uses"] != nil, !AccountData.settingsCanSeal(jsonBytes: Self.settingsData(record).count) {
            record["reaction_uses"] = nil
        }
        var evicted = [EvictedGalleryPin]()
        let blob: Data
        do {
            blob = try keys.sealSettings(Self.settingsData(record))
        } catch AccountData.SealError.tooLarge {
            if mayEvictPins {
                var sealed: Data?
                while let victim = Self.evictNewestGalleryPin(from: &record) {
                    evicted.append(victim)
                    let data = Self.settingsData(record)
                    if AccountData.settingsCanSeal(jsonBytes: data.count) {
                        sealed = try? keys.sealSettings(data)
                        break
                    }
                }
                guard let sealed else {
                    Self.log.error("settings too large to seal")
                    return .skipped
                }
                // Persist evicted pins as `local_only` before the PUT leaves, so a lost response
                // or process exit after the server accepts the write never drops them.
                guard self.token == token, await keepEvictedGalleryPins(evicted, after: persisted.count), self.token == token else {
                    Self.log.error("could not keep \(evicted.count) evicted gallery pins locally; skipping settings write")
                    return .skipped
                }
                Self.log.error("settings too large to seal; moved \(evicted.count) gallery pins to local-only")
                blob = sealed
            } else {
                // Eviction is disallowed (sign-out leftovers: no local database to retain
                // displaced pins). Never remove pins that were in the record as read: drop only
                // leftover ops that add gallery pins (and any earlier unpin of the same item
                // superseded by a later add), re-apply the rest to the record as read, and seal.
                var lastPinOn = [String: Bool]()
                for op in pending {
                    if case .galleryPin(let c, let i, let on, _) = op { lastPinOn[c + "/" + i] = on }
                }
                let reduced = pending.filter { op in
                    guard case .galleryPin(let c, let i, let on, _) = op else { return true }
                    if on { return false }
                    return lastPinOn[c + "/" + i] == false
                }
                guard reduced.count < pending.count, !reduced.isEmpty else {
                    Self.log.error("settings too large to seal")
                    return .skipped
                }
                record = baseRecord
                for op in reduced { Self.apply(op, to: &record) }
                do {
                    blob = try keys.sealSettings(Self.settingsData(record))
                } catch {
                    Self.log.error("settings too large to seal")
                    return .skipped
                }
            }
        } catch {
            Self.log.error("settings too large to seal")
            return .skipped
        }
        do {
            let written: SettingsWire.Written = try await api.call(
                "PUT", "/v1/account/settings", token: token, body: SettingsWire.Write(base: read.revision, blob: Wire.B64(blob))
            )
            return .wrote(record, revision: written.revision, evictedPins: evicted)
        } catch {
            return error.code == "revision_conflict" ? .conflict : .failed(error)
        }
    }

    nonisolated static func generation(_ record: [String: Any]) -> UInt64 { (record["gen"] as? NSNumber)?.uint64Value ?? 0 }

    private func knownGeneration() async -> UInt64 {
        guard let last = await newestSettings() else { return 0 }
        return Self.generation(last)
    }

    /// The newest record this session has seen from the server, stored or not: what a sync builds
    /// on, so a server that goes back to an older copy never takes a choice away.
    private func newestSettings() async -> [String: Any]? { newest(await knownSettings()) }

    private func newest(_ known: [String: Any]?) -> [String: Any]? {
        guard let seen = scope?.seenSettings, seen.generation > known.map(Self.generation) ?? 0 else { return known }
        return Self.settingsJSON(seen.data)
    }

    /// A record from the server is on its way to the store: until it is there, decisions about a
    /// friend's key already read it (`trustRecord`).
    private func noteSeenSettings(_ data: Data, generation: UInt64, in s: AccountSession) {
        let seen = s.seenSettings
        if let seen, seen.generation > generation { return }
        s.seenSettings = SeenSettings(data: data, generation: generation, isRefused: seen?.isRefused ?? false)
    }

    /// The newest record this session knows, seen or applied, throwing on store read or JSON decode failure
    /// so destructive callers (such as Sign Out leftovers capture) never treat an unreadable record
    /// as absent.
    func readKnownSettings() async throws -> [String: Any]? {
        if let seen = seenRecord() { return seen }
        if let lastSettings { return newest(lastSettings) }
        guard let s = scope, let store = s.store else { return nil }
        guard let data = try await store.read({ db in try db.engineValue("settings.record") }) else { return newest(nil) }
        guard let record = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return newest(cacheKnown(record, in: s))
    }

    /// The record as this device last applied it.
    func knownSettings() async -> [String: Any]? {
        if let seen = seenRecord() ?? lastSettings { return seen }
        guard let s = scope, let store = s.store else { return nil }
        let data = try? await store.read { db in try db.engineValue("settings.record") }
        guard let data = data ?? nil else { return nil }
        #if DEBUG
        await knownSettingsReadForTests?()
        #endif
        // One that is not JSON is never cached as "nothing chosen".
        guard let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return cacheKnown(record, in: s)
    }

    /// The newest record from the server, while the store refuses it.
    private func seenRecord() -> [String: Any]? { scope?.seenSettings.flatMap { $0.isRefused ? Self.settingsJSON($0.data) : nil } }

    /// A record read from the store across an await: it fills the session's cache only while the
    /// session is still this one and nothing filled it meanwhile (a sync's adoption is newer than
    /// a read that began before it; Codex on ci-green-2 slice B).
    private func cacheKnown(_ record: [String: Any], in s: AccountSession) -> [String: Any] {
        guard scope === s else { return record }
        if let cached = s.lastSettings { return cached }
        s.lastSettings = record
        return record
    }

    /// Makes this device match the account's record (with any change still pending on top).
    /// True only when the record was stored and applied; false when it was left alone (older
    /// than the one applied here, its overflow not kept) or a write failed.
    private func adoptSettings(_ record: [String: Any], revision: UInt64) async -> Bool {
        guard let s = scope, let store = s.store else { return false }
        if Self.generation(record) < (await knownGeneration()) { return false }
        var shown = record
        let pending = await pendingSettings()
        for op in pending { Self.apply(op, to: &shown) }
        // Not kept: the record is not applied, so mirroring it never drops a mark it lacks.
        guard await keepOverflow(pending, missingFrom: shown) else { return false }
        let data = Self.settingsData(shown), generation = Self.generation(shown)
        noteSeenSettings(data, generation: generation, in: s)
        // Lost, the record is read again at the next settings sync.
        let stored = await store.attempt("messages.settingsRecord") { db -> Void in
            try db.setEngineValue("settings.record", data)
            try db.setEngineValue("settings.restored", Data([1]))
        }
        if stored != nil {
            if generation >= Self.generation(s.lastSettings ?? [:]) { s.lastSettings = shown }
            if s.seenSettings?.generation == generation { s.seenSettings = nil }
        } else if s.seenSettings?.generation == generation {
            s.seenSettings?.isRefused = true
        }
        let applied = await applySettings(shown, pendingSeen: pending)
        return stored != nil && applied
    }

    /// Applies a record to the store: every value, for the conversations this device holds. Run
    /// again when a conversation arrives. False when its transaction failed (nothing applied).
    /// - Parameter pendingSeen: the pending operations the caller put on top of `record`, as it
    ///   read them; the hides and unhides noted since go on top in the transaction.
    @discardableResult
    func applySettings(_ record: [String: Any], pendingSeen: [SettingsOp]) async -> Bool {
        guard let store else { return false }
        let recordData = Self.settingsData(record)
        let wasOn = await readReceiptsOn()
        let keys = accountDataKeys()
        let team = config.plainTeam
        let gate = teamLogGate
        let now = nowMs
        // One transaction with the words' removal from the log and the `read` receipts that may
        // no longer go. Lost, the record applies again at the next settings sync.
        let applied = await store.attempt("messages.applySettings") { db -> (
            forgot: Bool, hidden: Set<String>, deleted: Set<String>, removed: [ID16: [ID16]], receipts: Bool, cleared: Bool, trust: Data, teamHelp: Bool,
            gone: Set<String>
        ) in
            // The operations still pending go on top here, in the same transaction. The callers
            // put them on top too, but read them earlier: a change noted since (Hide Media turned
            // on while a sync or an arriving conversation applied the record) was written over,
            // and stayed so until the next sync (lane flaky-load). Applying them twice gives the
            // same record, except a hidden mark at the record's limit (one freed by a later unhide
            // would get in on the second pass), so marks stay as the caller settled them: only the
            // hides and unhides noted after the caller's read go on top, once. Before, those were
            // mirrored away until the next sync: an unhide made while a sync applied its record
            // showed the message hidden again for a round trip (lane ci-green-2, 2026-12-15).
            var record = Self.settingsJSON(recordData)
            let pending = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
            for op in pending {
                if case .hideMessage = op { continue }
                if case .galleryPin = op { continue }
                Self.apply(op, to: &record)
            }
            // A hide noted since that the record has no room for stays on this phone
            // (`local_only`), as `setHidden` keeps one past the limit; a later unhide takes it.
            var keptHere: [String: (conversation: String, message: String)] = [:]
            for op in Self.notedSince(pendingSeen, now: pending) {
                guard case .hideMessage(let conversation, let message, let on) = op else { continue }
                Self.apply(op, to: &record)
                let inRecord = (((record["hidden"] as? [String: Any])?[conversation] as? [String]) ?? []).contains(message)
                let key = conversation + "/" + message
                if on, !inRecord { keptHere[key] = (conversation, message) } else { keptHere[key] = nil }
            }
            let receipts = (record["read_receipts"] as? Bool) ?? true
            let pins = (record["pins"] as? [String]) ?? []
            let marks = Set((record["unread_marks"] as? [String]) ?? [])
            let cleared = ((record["cleared"] as? [String: Any]) ?? [:]).compactMapValues { ($0 as? NSNumber)?.uint64Value }
            let clearedBy = ((record["cleared_by"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? String }
            let hidesMedia = Set((record["hide_media"] as? [String]) ?? [])
            // Topics only ever add up: another device's, and this one's not yet written.
            try Self.noteTaught((record["taught"] as? [String]) ?? [], in: db)
            // Reaction uses: the record's, with this device's unsent on top.
            try Self.adoptReactionUses(from: record, in: db)
            let hiddenMarks = ((record["hidden"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? [String] }
            var forget = [ForgetTarget]()
            try db.execute(sql: "UPDATE account SET read_receipts = ? WHERE id = 1", arguments: [receipts])
            if !receipts { try Self.dropReadReceipts(in: db) }
            try db.execute(sql: "UPDATE conversation SET pin_order = NULL WHERE pin_order IS NOT NULL")
            for (i, c) in pins.enumerated() {
                try db.execute(sql: "UPDATE conversation SET pin_order = ? WHERE server_id = ?", arguments: [i, c])
            }
            try db.execute(sql: "UPDATE conversation SET marked_unread = 0 WHERE marked_unread = 1")
            for c in marks {
                try db.execute(sql: "UPDATE conversation SET marked_unread = 1 WHERE server_id = ?", arguments: [c])
            }
            var hiddenChanged = try Self.applyHidden(hidesMedia: hidesMedia, marks: hiddenMarks, in: db)
            for (conversation, message) in keptHere.values {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO hidden_mark (conversation, message, local_only) VALUES (?, ?, 1)", arguments: [conversation, message]
                )
                hiddenChanged.insert(conversation)
            }
            let galleryPins = ((record["gallery_pins"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? [String] }
            let galleryPinTimes = Self.galleryPinTimes(in: record)
            hiddenChanged.formUnion(try Self.applyGalleryPins(galleryPins, times: galleryPinTimes, pending: pending, in: db))
            // The chats a delete reached here (`applyClear` changes nothing at or below the
            // delete already applied).
            var deleted = Set<String>()
            var removedByConversation: [ID16: [ID16]] = [:]
            var teamHelp = false
            var gone = Set<String>()
            for (c, through) in cleared {
                guard let server = ID16(uuidString: c) else { continue }
                // The account deleted this chat, whether or not this phone holds it (a new phone).
                guard let id = try db.conversationRowID(server) else {
                    try Self.noteChatDelete(server, clearedBy[c], through: through, in: db)
                    // Before this phone held the chat: a help log it makes later is not this
                    // delete's to erase (Codex, 2026-12-17).
                    if let by = clearedBy[c] { _ = try Self.noteTeamHelpEraseSeen(by, in: db) }
                    continue
                }
                if try Self.oweTeamHelpErase(id, through: through, team: team, nowMs: now, deleteID: clearedBy[c], in: db) {
                    // Before the erase owed can be read: a help chat made before this delete
                    // never opens after it.
                    gate?.chatDeleted()
                    teamHelp = true
                }
                let stateBefore = try db.int("SELECT state FROM conversation WHERE id = ?", [id])
                let clearedBefore = try db.int("SELECT cleared_seq FROM conversation WHERE id = ?", [id])
                let clearedTargets = try Self.applyClear(id, server: server, through: through, deleteID: clearedBy[c], in: db)
                // Cleared more, or a chat started again went (a new delete at the same point).
                let stateAfter = try db.int("SELECT state FROM conversation WHERE id = ?", [id])
                if let clearedBefore, UInt64(max(0, clearedBefore)) < through || stateBefore != stateAfter {
                    deleted.insert(c)
                }
                if stateAfter == StoredConversationState.deleted.rawValue { gone.insert(c) }
                forget += clearedTargets
                let removed = clearedTargets.filter { $0.seq != nil }.map(\.client)
                if !removed.isEmpty { removedByConversation[server, default: []] += removed }
            }
            try Self.noteForget(forget, keys: keys, in: db)
            return (
                !forget.isEmpty, hiddenChanged, deleted, removedByConversation, receipts, !cleared.isEmpty,
                Self.settingsData(["trust": record["trust"] ?? [String: Any]()]), teamHelp, gone
            )
        }
        // Their drafts went with them, one the disk refused too.
        for chat in applied?.gone ?? [] { dropUnsavedDraft(conversationID: chat, through: .max) }
        if let removed = applied?.removed, !removed.isEmpty {
            emit(.messagesCommitted(
                conversationIDs: Array(removed.keys.map(\.uuidString)),
                removedMessages: Self.removedMessageUUIDs(removed)
            ))
        }
        let receipts = applied?.receipts ?? ((record["read_receipts"] as? Bool) ?? true)
        if !receipts || !wasOn { silencePendingReads() }
        if applied?.forgot == true { Task { await self.flushHistory() } }
        // Reacted on another device: this one's quick row learns it too.
        if record["reaction_uses"] != nil { await publishQuickReactions() }
        // Had on another device: this one's card stops saying it too.
        if ((record["taught"] as? [String]) ?? []).contains(FixedChoices.messagesCountdownIntroTopic) { await noteTaughtCards() }
        // Deleted on another phone: this phone's help log goes too.
        if applied?.teamHelp == true { emit(.teamChatCleared) }
        // A chat whose Hide Media or marks changed, or whose messages a delete took: its open
        // thread reads its messages again, and a mention row's tap waiting on it looks its card
        // up again (design §3 step 3).
        for conversation in (applied?.hidden ?? []).union(applied?.deleted ?? []) { emit(.messagesChanged(conversationID: conversation)) }
        if let hiddenConversations = applied?.hidden, !hiddenConversations.isEmpty {
            let hiddenKeys = await hiddenCountdownKeys(in: hiddenConversations)
            for key in hiddenKeys { notifyCountdownHide(key: key) }
            notifyCountdownSchedulePass()
        }
        if let deletedConversations = applied?.deleted, !deletedConversations.isEmpty {
            notifyCountdownDeleteConversation()
        }
        if applied?.cleared ?? !((record["cleared"] as? [String: Any]) ?? [:]).isEmpty {
            await cancelOrphanedUploads()
            await pruneGroupPhotoUploads()
            await sweepAttachmentFiles()
            // The App Group holds only what the store names now.
            await writeTrustSnapshotIfNeeded(force: true)
        }
        if wasOn, !receipts {
            // Turned off on another phone: this one stops showing typing too.
            clearTypingIn()
        }
        // Keys the person verified or accepted on another device, and keys this device holds that
        // the account never accepted (review N13; "hold only verified friends").
        // The trust as applied, with the choices still pending on top.
        await compareWithRecord(Self.trustEntries(in: applied.map { Self.settingsJSON($0.trust) } ?? record))
        await publishAll()
        return applied != nil
    }

    /// Moves synced gallery pins that a settings write is about to evict to `local_only` on this
    /// phone in one store transaction before the PUT leaves, so a lost response or process exit
    /// after the server accepts the write never loses them (review round 3). False when the write
    /// fails or no store is open.
    func keepEvictedGalleryPins(_ evicted: [EvictedGalleryPin], after persistedCount: Int) async -> Bool {
        guard !evicted.isEmpty else { return true }
        guard let store else { return false }
        let ordered = Array(evicted.reversed())
        return await store.attempt("messages.keepEvictedGalleryPins") { db -> Void in
            try Self.keepGalleryPinsLocalOnly(ordered, after: persistedCount, in: db)
        } != nil
    }

    /// Stores gallery pins as `local_only = 1` (preserving each pin's `pinned_at` and existing
    /// `pinned_order`), skipping any item with a newer `.galleryPin` operation in `settings.pending`
    /// past `persistedCount`. Idempotent.
    private nonisolated static func keepGalleryPinsLocalOnly(
        _ pins: [EvictedGalleryPin], after persistedCount: Int, in db: Database
    ) throws {
        guard !pins.isEmpty else { return }
        // A pin or unpin of the same item noted after these went (still pending) is newer:
        // it decides, not this one (review round 3: an unpin made meanwhile came back).
        let pending = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
        var newer = Set<String>()
        for op in pending.dropFirst(persistedCount) {
            if case .galleryPin(let c, let i, _, _) = op { newer.insert(c + "/" + i) }
        }
        for pin in pins where !newer.contains(pin.conversation + "/" + pin.item) {
            // One this phone shows already keeps its place (the pin made it); only a new row
            // goes to the end.
            let order = (try db.int("SELECT max(pinned_order) FROM gallery_pin") ?? 0) + 1
            try db.execute(
                sql: """
                    INSERT INTO gallery_pin (conversation, item, pinned_order, local_only, pinned_at) VALUES (?, ?, ?, 1, ?)
                    ON CONFLICT (conversation, item) DO UPDATE SET
                      local_only = 1,
                      pinned_at = coalesce(excluded.pinned_at, gallery_pin.pinned_at)
                    """,
                arguments: [pin.conversation, pin.item, order, pin.at.flatMap(Int64.init(exactly:))]
            )
        }
    }

    /// Hides and gallery pins among `ops` (the last word on each item) that `record` does not
    /// hold, because it was full: kept on this phone only (`local_only`), so mirroring the record
    /// never drops what the user hid or pinned. Also accepts any `evicted` pins idempotently.
    /// False when they could not be kept.
    func keepOverflow(_ ops: [SettingsOp], missingFrom record: [String: Any], evicted: [EvictedGalleryPin] = []) async -> Bool {
        var last: [String: (conversation: String, message: String, on: Bool)] = [:]
        for op in ops {
            if case .hideMessage(let c, let m, let on) = op { last[c + "/" + m] = (c, m, on) }
        }
        let hidden = (record["hidden"] as? [String: Any]) ?? [:]
        let missing = last.values.filter { $0.on && !((hidden[$0.conversation] as? [String])?.contains($0.message) ?? false) }
        // Gallery pins the same way (chat-gallery design §7.2).
        // With where each was made: several kept together keep the order they were pinned in
        // (review code-10: a dictionary's order took it).
        var lastPins: [String: (conversation: String, item: String, on: Bool, at: UInt64?, index: Int)] = [:]
        for (index, op) in ops.enumerated() {
            if case .galleryPin(let c, let i, let on, let at) = op { lastPins[c + "/" + i] = (c, i, on, at, index) }
        }
        let pins = (record["gallery_pins"] as? [String: Any]) ?? [:]
        let missingPins = lastPins.values.filter { $0.on && !((pins[$0.conversation] as? [String])?.contains($0.item) ?? false) }
            .sorted { $0.index < $1.index }
            .map { EvictedGalleryPin(conversation: $0.conversation, item: $0.item, at: $0.at) }
        let missingKeys = Set(missingPins.map { $0.conversation + "/" + $0.item })
        let evictedPins = Array(evicted.filter { !missingKeys.contains($0.conversation + "/" + $0.item) }.reversed())
        let localPins = missingPins + evictedPins
        guard !missing.isEmpty || !localPins.isEmpty else { return true }
        guard let store else { return false }
        return await store.attempt("messages.keepOverflow") { db -> Void in
            // An unhide noted since `ops` were read wins over their hide: the phone-only mark is
            // not made again after it was taken away (Codex round 2 on ci-green-2 slice B).
            let pending = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
            var since: [String: Bool] = [:]
            for op in Self.notedSince(ops, now: pending) {
                if case .hideMessage(let c, let m, let on) = op { since[c + "/" + m] = on }
            }
            for mark in missing where since[mark.conversation + "/" + mark.message] != false {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO hidden_mark (conversation, message, local_only) VALUES (?, ?, 1)", arguments: [mark.conversation, mark.message]
                )
            }
            try Self.keepGalleryPinsLocalOnly(localPins, after: ops.count, in: db)
        } != nil
    }

    /// Makes this phone's Hide Media and hidden marks the record's (with what is pending on top,
    /// as the caller applied it). Marks kept on this phone only stay. Returns the chats whose
    /// hidden state changed, for their threads to read again.
    nonisolated static func applyHidden(hidesMedia: Set<String>, marks: [String: [String]], in db: Database) throws -> Set<String> {
        var changed = Set<String>()
        let before = try String.fetchSet(db, sql: "SELECT server_id FROM conversation WHERE hides_media = 1")
        changed.formUnion(before.symmetricDifference(hidesMedia))
        try db.execute(sql: "UPDATE conversation SET hides_media = 0 WHERE hides_media = 1")
        for c in hidesMedia {
            try db.execute(sql: "UPDATE conversation SET hides_media = 1 WHERE server_id = ?", arguments: [c])
        }
        var had = Set<String>()
        for r in try Row.fetchAll(db, sql: "SELECT conversation, message FROM hidden_mark WHERE local_only = 0") {
            had.insert((r["conversation"] as String) + "/" + (r["message"] as String))
        }
        var now = Set<String>()
        for (c, ids) in marks { for m in ids { now.insert(c + "/" + m) } }
        for key in had.symmetricDifference(now) { changed.insert(String(key.prefix { $0 != "/" })) }
        try db.execute(sql: "DELETE FROM hidden_mark WHERE local_only = 0")
        // A mark this phone kept alone that the account's record now holds is the account's: an
        // Unhide then removes it everywhere.
        for (c, ids) in marks {
            for m in ids {
                try db.execute(sql: "INSERT OR REPLACE INTO hidden_mark (conversation, message, local_only) VALUES (?, ?, 0)", arguments: [c, m])
            }
        }
        return changed
    }

    /// A chat deleted on another phone leaves the list, unless a message of this phone is still
    /// on its way there (no `seq` yet): the chat stays so its send can be seen. The settings
    /// record and the `sync` message both come here, so either order ends the same.
    nonisolated static func hideCleared(_ id: Int64, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE conversation SET state = 3, unread_count = 0, \(refusedSQL) WHERE id = ? AND state IN (0, 1)
                  AND NOT EXISTS (SELECT 1 FROM message WHERE conversation_id = ? AND seq IS NULL)
                """,
            arguments: [id, id]
        )
    }

    /// The record as last applied, again: a conversation that just arrived gets its pin, mark and
    /// deletion.
    /// Runs in turn with the settings sync (`settingsWork`): one under way, this waits for it and
    /// runs right after.
    func reapplySettings() async {
        guard let s = scope else { return }
        s.settingsReapply = true
        guard !s.settingsSyncing else {
            await withCheckedContinuation { s.reapplyWaiters.append($0) }
            return
        }
        s.settingsSyncing = true
        defer { s.settingsSyncing = false }
        _ = await Self.$bound.withValue(s.key) { await settingsWork(s, sync: false) }
    }

    #if DEBUG
    /// Tests: reapplies waiting for the sync under way.
    var reapplyWaitingForTests: Int { scope?.reapplyWaiters.count ?? 0 }
    /// Tests: the record as last applied, as a sync left it; nil as a fresh session has it.
    func setLastSettingsForTests(_ record: [String: Any]?) { lastSettings = record }
    /// Tests: called right after a sync's written operations left the pending list.
    func setAfterSettingsWrittenForTests(_ hook: (@Sendable () async -> Void)?) { afterSettingsWrittenForTests = hook }
    /// Tests: the generation of the record as last applied (`knownSettings`), and of the cache alone.
    func knownGenerationForTests() async -> UInt64 { await knownGeneration() }
    var cachedGenerationForTests: UInt64? { lastSettings.map(Self.generation) }
    /// Tests: called when `knownSettings` has read the stored record, before it fills the cache.
    func setKnownSettingsReadForTests(_ hook: (@Sendable () async -> Void)?) { knownSettingsReadForTests = hook }
    #endif

    private func reapplyOnce(_ s: AccountSession) async {
        guard scope === s, let store = s.store else { return }
        if s.lastSettings == nil {
            let data = try? await store.read { db in try db.engineValue("settings.record") }
            guard scope === s, let data = data ?? nil else { return }
            s.lastSettings = Self.settingsJSON(data)
        }
        let pending = await pendingSettings()
        guard scope === s, var record = s.lastSettings else { return }
        for op in pending { Self.apply(op, to: &record) }
        // A pending hide the record has no room for stays on this phone, as a sync's adoption
        // keeps it (`keepOverflow`); mirrored without it, it was dropped until the next sync.
        guard await keepOverflow(pending, missingFrom: record), scope === s else { return }
        await applySettings(record, pendingSeen: pending)
    }

    /// The operations of `now` (the pending list as stored) that were not in `seen` (the list as
    /// read earlier): the list loses written operations from its front and gains new ones at its
    /// end, so what `seen` ends with and `now` begins with is the part both hold. The longest such
    /// overlap is taken: a new operation equal to an old one may count as seen, which leaves it to
    /// the next sync, as before.
    nonisolated static func notedSince(_ seen: [SettingsOp], now: [SettingsOp]) -> ArraySlice<SettingsOp> {
        for overlap in stride(from: min(seen.count, now.count), through: 0, by: -1)
        where now.prefix(overlap).elementsEqual(seen.suffix(overlap)) {
            return now.dropFirst(overlap)
        }
        return now[...]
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

    /// Turning the switch Off drops the `read` receipts still waiting to go (a group's, with its
    /// position, too), in the caller's
    /// transaction (the one that turns it off).
    nonisolated static func dropReadReceipts(in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT id, content FROM outbox WHERE kind = ?", arguments: [StoredOutboxKind.receipt.rawValue])
        for r in rows {
            guard let content = try? JSONDecoder().decode(OutboxContent.self, from: r["content"] as Data),
                  case .receipt(.read, _, _)? = try? Body.parse(content.body)
            else { continue }
            try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [r["id"] as Int64])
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
            await store.attempt("messages.profileOwed") { db -> Void in
                try db.execute(sql: "UPDATE conversation SET profile_sent = 0 WHERE server_id = ?", arguments: [row.id])
            }
            await sendProfileIfNeeded(conversation)
            guard row.group, row.title?.isEmpty == false, let chain = await chain(of: conversation),
                  chain.sendRefusal(for: own.account) == nil, chain.sendState.isAdmin(own.account)
            else { continue }
            await sendGroupName(conversation: conversation, hash: chain.sendState.hash)
        }
        // The groups' photos are not sent here: the new phone has them with the next fresh copy.
        wakeOutbox()
    }

    /// Says the group's name again (to someone added, to a member's new phone), as a
    /// `group_meta` tied to the commit it describes (protocol §9). It names the change it
    /// repeats (`of`: the order of the name this device holds), so it never stands over a newer
    /// name this device has not seen yet. A name this device holds no order for (its own, not
    /// yet back from the server) is not said again: its change is still on its way to everyone.
    /// `to`: that account's phones only (this account's own new phone); nil for the group.
    /// True when it was queued.
    @discardableResult
    func sendGroupName(conversation: ID16, hash: Bytes32, to account: ID16? = nil) async -> Bool {
        guard let store else { return false }
        let now = nowMs
        // Lost, the name goes again with the next resend to that account (`resendAccountData`).
        return await store.attempt("messages.sendGroupName") { db -> Bool in
            guard let r = try Row.fetchOne(
                db, sql: "SELECT id, title, title_seq FROM conversation WHERE server_id = ? AND state = 0", arguments: [conversation.uuidString]
            ), let title: String = r["title"], !title.isEmpty, (r["title_seq"] as Int64) > 0
            else { return false }
            let content = OutboxContent(
                body: BodyEncoder.groupMeta(commit: hash, name: title, of: UInt64(r["title_seq"] as Int64)), envelopeClass: EnvelopeClass.control.rawValue,
                audience: account == nil ? .members : .account, toAccount: account?.uuidString
            )
            try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: r["id"], messageID: nil, nowMs: now, in: db)
            return true
        } ?? false
    }
}

extension MessagesEngine.SettingsOp {
    /// The chat a hidden-messages operation is about.
    var hiddenConversation: String? {
        switch self {
        case .hideMedia(let c, _), .hideMessage(let c, _, _), .galleryPin(let c, _, _, _): c
        default: nil
        }
    }
}
