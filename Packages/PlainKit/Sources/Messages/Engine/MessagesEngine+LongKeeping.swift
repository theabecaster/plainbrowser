import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

/// What the server said of long keeping to this device (api §6), in `engine_value`.
struct LongKeeping: Codable, Equatable, Sendable {
    /// The device it was said to: another one starts without.
    let device: String
    /// The last answer's row life; 0 without a yes. New far windows need it.
    var grantedMs: UInt64 = 0
    /// The longest ever granted. What was promised once may still wait, so a yes taken back ends
    /// neither the keys nor the taking of old rows.
    var promisedMs: UInt64 = 0
    /// When an upload that asks was last answered, by the server's clock.
    var askedAt: UInt64?
    /// An upload that asks is on its way or its answer was lost: the server may have said yes.
    var isOpen = false
    /// By the phone's clock: when `kept` last became more than what every device has.
    var since: UInt64?

    var ahead: Keeping { Keeping(rowLifeMs: grantedMs) }
    var kept: Keeping { isOpen ? .long : Keeping(rowLifeMs: promisedMs) }
}

/// The last time this device asked for the end of its queue and took all of it, in `engine_value`.
struct QueueReadToEnd: Codable, Equatable, Sendable {
    /// By the phone's clock, as a removal's "learned" is.
    var at: UInt64
    /// By the server's, as a prekey's window is; nil when it was not known.
    var serverAt: UInt64?
}

/// How many envelopes may wait (storage S6.1).
struct HeldRoom: Sendable {
    static let absentGroups = HeldRoom(
        perConversation: FixedChoices.messagesHeldEnvelopesPerConversation, perAccount: FixedChoices.messagesHeldEnvelopesPerSender,
        whole: FixedChoices.messagesHeldEnvelopesOfAbsentGroups, headers: FixedChoices.messagesHeldMarksOfFriends
    )

    var perConversation = Int.max
    let perAccount: Int
    let whole: Int
    /// Messages whose header alone waits once there is no room for more.
    let headers: Int
}

extension AccountSession {
    /// How long rows may have waited for this device.
    var kept: Keeping { longKeeping?.kept ?? .standard }

    /// For judging a removal that has no place in the queue yet (protocol §5).
    func removalClockMs(_ nowMs: UInt64) -> UInt64 { kept.removalClockMs(nowMs: nowMs, queueReadMs: queueReadToEnd?.at, longSinceMs: longKeeping?.since) }

    var heldCommitsRoom: Int {
        kept == .standard ? FixedChoices.messagesHeldCommitsPerConversation : FixedChoices.messagesHeldCommitsPerConversationKeptLong
    }

    var heldEnvelopesRoom: Int {
        kept == .standard ? FixedChoices.messagesHeldEnvelopesPerConversation : FixedChoices.messagesHeldEnvelopesPerConversationKeptLong
    }

    /// For envelopes of chats that are here whose sender is in doubt.
    var heldForSenderRoom: HeldRoom {
        kept == .standard
            ? HeldRoom(
                perAccount: FixedChoices.messagesHeldForSenderPerAccount, whole: FixedChoices.messagesHeldForSender,
                headers: FixedChoices.messagesHeldForSenderMarks
            )
            : HeldRoom(
                perAccount: FixedChoices.messagesHeldForSenderPerAccountKeptLong, whole: FixedChoices.messagesHeldForSenderKeptLong,
                headers: FixedChoices.messagesHeldForSenderMarks
            )
    }
}

extension MessagesEngine {
    nonisolated static let longKeepingKey = "prekeys.long"
    nonisolated static let queueReadToEndKey = "queue.read-to-end"

    /// Read once a session. False: not known now, and nothing may be deleted or refused for its age.
    @discardableResult
    func loadKeeping(_ s: AccountSession) async -> Bool {
        guard !s.keepingLoaded else { return true }
        guard let own = s.own, let store = s.store else { return false }
        guard let (keeping, read) = try? await store.read({ db in
            (
                // One that does not read may have been a promise.
                try db.engineValue(Self.longKeepingKey).map { data in
                    (try? JSONDecoder().decode(LongKeeping.self, from: data)) ?? LongKeeping(device: own.device.uuidString, isOpen: true)
                },
                try db.engineValue(Self.queueReadToEndKey).flatMap { try? JSONDecoder().decode(QueueReadToEnd.self, from: $0) }
            )
        }), s.live, store.sameLease(s.store), s.own?.device == own.device else { return false }
        guard !s.keepingLoaded else { return true }
        s.longKeeping = keeping.flatMap { $0.device == own.device.uuidString ? $0 : nil }
        s.queueReadToEnd = read
        s.keepingLoaded = true
        return true
    }

    private func keep(_ value: LongKeeping, _ s: AccountSession, in store: SessionStore) async throws {
        let data = try JSONEncoder().encode(value)
        try await store.write { db in
            try Self.requireDevice(value.device, in: db)
            try db.setEngineValue(Self.longKeepingKey, data)
        }
        if s.own?.device.uuidString == value.device { s.longKeeping = value }
    }

    /// An enrollment meanwhile gave the store another device: what was meant for this one stops.
    private nonisolated static func requireDevice(_ device: String, in db: Database) throws {
        guard try String.fetchOne(db, sql: "SELECT device_id FROM account WHERE id = 1") == device else { throw StoreWriteFailed() }
    }

    /// Only with long keeping: without, nothing asks for it.
    func noteQueueReadToEnd(at: UInt64, serverAt: UInt64?, _ s: AccountSession) async {
        guard await loadKeeping(s), s.kept != .standard, let store = s.store, let device = s.own?.device,
              let data = try? JSONEncoder().encode(QueueReadToEnd(at: at, serverAt: serverAt))
        else { return }
        let done = await store.attempt("messages.queueReadToEnd") { db -> Bool in
            try Self.requireDevice(device.uuidString, in: db)
            try db.setEngineValue(Self.queueReadToEndKey, data)
            return true
        }
        if done == true, s.live, store.sameLease(s.store), s.own?.device == device { s.queueReadToEnd = QueueReadToEnd(at: at, serverAt: serverAt) }
    }

    // MARK: Uploading

    /// Every upload asks. What the server says is stored before anything is built on it.
    func uploadPrekeys(_ prekeys: [SignedPrekey], _ s: AccountSession, device: ID16, token: String) async throws {
        guard let store = s.store else { throw StoreWriteFailed() }
        let before = s.longKeeping ?? LongKeeping(device: device.uuidString)
        if before.kept != .long {
            var asking = before
            asking.isOpen = true
            if before.kept == .standard { asking.since = nowMs }
            try await keep(asking, s, in: store)
        }
        guard s.live, s.token == token, store.sameLease(s.store) else { throw StoreWriteFailed() }
        let answer: Wire.PrekeysResponse?
        do {
            answer = try await api.callOptional("POST", "/v1/devices/me/prekeys", token: token, body: Wire.PrekeysRequest(prekeys: prekeys.map(Wire.SignedPK.init)))
        } catch {
            // Refused whole: this one gave nothing. An earlier one without an answer still may have.
            if Self.isRefusedForGood(error) || (error as? APIError)?.isFinalRefusal == true, !before.isOpen, s.live, store.sameLease(s.store), s.longKeeping != before { try? await keep(before, s, in: store) }
            throw error
        }
        guard s.live, store.sameLease(s.store) else { throw StoreWriteFailed() }
        // Taken, and the answer does not read: what it said of long keeping stays open, and the
        // question rests.
        guard let answer else {
            s.prekeysRestUntil = serverNowMs + MessagesRules.dayMs
            return
        }
        var told = s.longKeeping ?? before
        told.grantedMs = min(answer.rowLifeS ?? 0, MessagesRules.longQueueTTLMs / 1000) * 1000
        // An earlier ask without an answer may have been granted, whatever this one says.
        told.promisedMs = max(told.promisedMs, told.grantedMs, before.isOpen ? MessagesRules.longQueueTTLMs : 0)
        told.askedAt = serverNowMs
        told.isOpen = false
        try await keep(told, s, in: store)
    }

    /// The server judged the keys and stored none of them. Another status (a timeout, an app too
    /// old) says nothing of the keys.
    nonisolated static func isRefusedForGood(_ error: any Error) -> Bool { (error as? APIError)?.status == 400 }

    // MARK: The far windows

    /// `own_prekey.state` for a key that is to replace the one of its window, signed and stored but
    /// not yet taken by the server. An older build takes it for a key it holds, and never sends it.
    nonisolated static let prekeyReplacing: Int64 = 4

    /// After a connect, or at the end of a background wake (`until`): what the near upkeep
    /// (`maintainPrekeys`) leaves, one upload at a time. With long keeping the windows after the
    /// fifth and new keys for those far ahead; for every device the question itself, once a week.
    func keepPrekeysLong(until end: ContinuousClock.Instant? = nil) async {
        guard let s = scope, await loadKeeping(s), s.live, !s.keepsPrekeysLong, s.stored?.enrolled == true else { return }
        s.keepsPrekeysLong = true
        defer { s.keepsPrekeysLong = false }
        func goesOn() -> Bool { s.live && !Task.isCancelled && (end.map { ContinuousClock.now < $0 } ?? active) }
        // One round is at most 11 uploads: the question, 3 of new windows, 3 of replacements, and
        // what an earlier round left of each.
        for _ in 0..<11 {
            guard goesOn(), await textsWentFirst(s, while: goesOn), goesOn(), await farPrekeyUpload(s) else { return }
        }
    }

    /// Texts go before far keys, but not for ever: one upload goes beside a text that hangs, and
    /// none waits for an outbox that rests (as `holdsHistory`).
    private func textsWentFirst(_ s: AccountSession, while goesOn: () -> Bool) async -> Bool {
        let limit = ContinuousClock.now + .seconds(config.historyHoldLimit)
        while ContinuousClock.now < limit, let store = s.store {
            guard goesOn() else { return false }
            guard s.draining || (s.outboxWoken && s.outboxTask != nil) else { return true }
            var waits = s.isSending
            if !waits { waits = await isTextDue(in: store) }
            guard waits else { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return true
    }

    private struct FarPrekey: Sendable {
        let id: ID16, notBefore: UInt64, notAfter: UInt64, state: Int64, signed: SignedPrekey?
        /// When the server took it, as far as this store knows.
        let takenAt: UInt64?
    }

    private enum FarUpload { case question, pending, fresh, replacing }

    /// The next upload that is due. False: nothing is, or it did not work out now.
    private func farPrekeyUpload(_ s: AccountSession) async -> Bool {
        // Windows and ages are judged by the server's clock: by a wrong one of this phone's a key
        // would be asked for a week the server does not take.
        guard let now = sampledServerNowMs, s.prekeysRestUntil.map({ now >= $0 }) ?? true, !s.prekeyUpkeep, s.enrollTask == nil,
              let store = s.store, let own = s.own, let token = s.token
        else { return false }
        s.prekeyUpkeep = true
        defer { s.prekeyUpkeep = false }
        do {
            let held = try await farPrekeys(at: now, in: store)
            guard s.live, s.token == token, store.sameLease(s.store) else { return false }
            let ahead = s.longKeeping?.ahead ?? .standard
            func send(_ kind: FarUpload, _ keys: [SignedPrekey]) async throws -> Bool {
                try await sendFar(kind, keys, at: now, s, device: own.device, token: token)
                return true
            }

            // Sent again whole: the server stored all of it or nothing.
            let replacing = held.filter { $0.state == Self.prekeyReplacing }.compactMap(\.signed)
            if !replacing.isEmpty { return try await send(.replacing, replacing) }
            if ahead != .standard {
                let pending = held.filter { $0.state == Self.prekeyPending }.compactMap(\.signed)
                if !pending.isEmpty { return try await send(.pending, Array(pending.prefix(MessagesRules.maxPrekeyUpload))) }
                let windows = PrekeyRules.windowsToCreate(liveUntil: held.filter { $0.state != Self.prekeyReplacing }.map(\.notAfter), nowMs: now, windows: ahead.prekeyWindows)
                if !windows.isEmpty {
                    let keys = try await makeFarPrekeys(Array(windows.prefix(MessagesRules.maxPrekeyUpload)), state: Self.prekeyPending, s, own: own, token: token, in: store)
                    return try await send(.fresh, keys)
                }
                let old = held.filter {
                    $0.state == 0 && $0.notBefore > now + MessagesRules.prekeyReplaceAheadMs && ($0.takenAt ?? now) + MessagesRules.prekeyReplaceAgeMs <= now
                }
                if !old.isEmpty {
                    let keys = try await makeFarPrekeys(old.prefix(MessagesRules.maxPrekeyUpload).map(\.notBefore), state: Self.prekeyReplacing, s, own: own, token: token, in: store)
                    return try await send(.replacing, keys)
                }
            }
            // A key the server holds, as it holds it: to the server it is the question alone.
            if s.longKeeping?.askedAt.map({ max($0, now) - min($0, now) >= MessagesRules.prekeyWindowMs }) ?? true,
               let known = held.last(where: { $0.state == 0 && $0.signed != nil })?.signed
            {
                return try await send(.question, [known])
            }
            return false
        } catch {
            // Answered, and not for the time being: the same upload would meet it at every connect.
            if let status = (error as? APIError)?.status, (400..<500).contains(status), ![401, 408, 429].contains(status) {
                s.prekeysRestUntil = now + MessagesRules.dayMs
            }
            handleSessionError(error, token: token)
            Self.logFailure("messages.farPrekeys", error)
            return false
        }
    }

    /// The keys of windows that have not ended, in order. A key from before `taken_at` was kept
    /// counts as new from here on.
    private func farPrekeys(at now: UInt64, in store: SessionStore) async throws -> [FarPrekey] {
        let (rows, isOld) = try await store.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT prekey_id, not_before, not_after, state, signed_pk, signed_sig, taken_at FROM own_prekey WHERE not_after > ? AND state != 2 ORDER BY not_before, state",
                arguments: [Int64(now)]
            )
            return (rows.compactMap { r -> FarPrekey? in
                guard let id = ID16(r["prekey_id"] as Data) else { return nil }
                let pk = r["signed_pk"] as Data?, sig = r["signed_sig"] as Data?
                return FarPrekey(
                    id: id, notBefore: UInt64(r["not_before"] as Int64), notAfter: UInt64(r["not_after"] as Int64), state: r["state"],
                    signed: pk.flatMap { pk in sig.flatMap { try? SignedPrekey(pk: pk, sig: $0) } }, takenAt: (r["taken_at"] as Int64?).map { UInt64($0) }
                )
            }, rows.contains { ($0["state"] as Int64) == 0 && ($0["taken_at"] as Int64?) == nil })
        }
        if isOld {
            try await store.write { db in try db.execute(sql: "UPDATE own_prekey SET taken_at = ? WHERE state = 0 AND taken_at IS NULL", arguments: [Int64(now)]) }
        }
        return rows
    }

    /// The private halves are in the Keychain before a row names them, and both before anything is
    /// sent. One at a time: each is a Keychain write, and the engine serves others between them.
    private func makeFarPrekeys(
        _ windows: [UInt64], state: Int64, _ s: AccountSession, own: OwnIdentity, token: String, in store: SessionStore
    ) async throws -> [SignedPrekey] {
        var made = [SignedPrekey]()
        do {
            for notBefore in windows {
                // A sign-out, an erase or an enrollment meanwhile took this device's keys: nothing
                // is awaited between this and the write, so none is made after it.
                guard s.live, s.token == token, s.enrollTask == nil, store.sameLease(s.store), s.own?.device == own.device, let key = s.deviceKey else { throw StoreWriteFailed() }
                made.append(try makePrekey(account: own.account, device: own.device, listVersion: s.trust[own.account]?.head.list.version ?? 1, key: key, notBefore: notBefore))
                await Task.yield()
            }
            let keys = made, deleteAfter = s.kept.prekeyHardDeleteMs
            try await store.write { db in
                try Self.requireDevice(own.device.uuidString, in: db)
                try Self.storePrekeys(keys, state: state, deleteAfterMs: deleteAfter, in: db)
            }
            return made
        } catch {
            forgetPrivate(made.map(\.prekey.prekeyID), s)
            throw error
        }
    }

    func forgetPrivate(_ ids: [ID16], _ s: AccountSession) {
        for id in ids {
            s.prekeyCache.removeValue(forKey: id)
            try? config.secrets.delete(.prekey(id))
        }
    }

    nonisolated static func storePrekeys(_ keys: [SignedPrekey], state: Int64, deleteAfterMs: UInt64, in db: Database) throws {
        for p in keys {
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO own_prekey (prekey_id, public_key, not_before, not_after, state, delete_by, signed_pk, signed_sig)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    p.prekey.prekeyID.bytes, p.prekey.prekeyPub.raw, Int64(p.prekey.notBefore), Int64(p.prekey.notAfter), state,
                    Int64(p.prekey.notAfter + deleteAfterMs), p.pk, p.sig,
                ]
            )
        }
    }

    /// The server holds them. Their signed bytes stay: sent again as they are, they ask for long
    /// keeping and change nothing else.
    nonisolated static func confirmPrekeys(_ keys: [SignedPrekey], at now: UInt64, in db: Database) throws {
        for p in keys {
            try db.execute(
                sql: "UPDATE own_prekey SET state = 0, taken_at = ? WHERE prekey_id = ? AND state IN (?, ?)",
                arguments: [Int64(now), p.prekey.prekeyID.bytes, prekeyPending, prekeyReplacing]
            )
        }
    }

    private func sendFar(_ kind: FarUpload, _ keys: [SignedPrekey], at now: UInt64, _ s: AccountSession, device: ID16, token: String) async throws {
        guard let store = s.store else { throw StoreWriteFailed() }
        let windows = Set(keys.map { Int64($0.prekey.notBefore) }), ids = Set(keys.map(\.prekey.prekeyID))
        do { try await uploadPrekeys(keys, s, device: device, token: token) } catch {
            // What the server took once is never `bad_window` again. Any other refusal says nothing
            // of an earlier try whose answer was lost: both keys stay, and the new one goes again later.
            guard (error as? APIError)?.code == "bad_window", kind == .fresh || kind == .replacing, s.live, store.sameLease(s.store) else { throw error }
            // None was taken. New windows are made again another day; an old key goes on serving
            // its window, and a new one is tried for it in a week.
            try await store.write { db in
                for id in ids { try db.execute(sql: "DELETE FROM own_prekey WHERE prekey_id = ? AND state IN (?, ?)", arguments: [id.bytes, Self.prekeyPending, Self.prekeyReplacing]) }
                if kind == .replacing {
                    for w in windows { try db.execute(sql: "UPDATE own_prekey SET taken_at = ? WHERE not_before = ? AND state = 0", arguments: [Int64(now), w]) }
                }
            }
            forgetPrivate(Array(ids), s)
            throw error
        }
        guard s.live, store.sameLease(s.store) else { throw StoreWriteFailed() }
        // In one write, then the private halves: cut off between the two, no row names them and the
        // near upkeep deletes them.
        let replaced = try await store.write { db -> [ID16] in
            try Self.requireDevice(device.uuidString, in: db)
            var replaced = [ID16]()
            if kind == .replacing {
                for w in windows {
                    for id in try Data.fetchAll(db, sql: "SELECT prekey_id FROM own_prekey WHERE not_before = ?", arguments: [w]).compactMap({ ID16($0) }) where !ids.contains(id) {
                        try db.execute(sql: "DELETE FROM own_prekey WHERE prekey_id = ?", arguments: [id.bytes])
                        replaced.append(id)
                    }
                }
            }
            try Self.confirmPrekeys(keys, at: now, in: db)
            return replaced
        }
        guard s.live else { return }
        forgetPrivate(replaced, s)
    }
}
