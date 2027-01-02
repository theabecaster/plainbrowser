import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

/// A wait the server named, as far as it is believed.
struct AskedWait: Equatable {
    let time: TimeInterval
    /// Phones refused together come back over this long.
    let spread: TimeInterval

    init(_ asked: TimeInterval, isLimited: Bool) {
        let limit = FixedChoices.messagesServerWaitLimit, isCut = isLimited && asked > limit
        time = isCut ? limit : asked
        spread = isCut ? FixedChoices.messagesServerWaitLimitSpread : FixedChoices.messagesOutboxReturnSpread
    }

    /// Never before the time itself.
    func end(now: UInt64, random: Double) -> UInt64 { now + UInt64(((time + random * spread) * 1000).rounded(.up)) }
}

/// Requests the server asked to wait with (`APIError.askedWait`), all of a kind together. Kept in the
/// store too: a connect, a tap on Retry and a relaunch leave the wait as it is.
enum ServerWait: String {
    /// `POST /v1/bundles`, and what sealing one asks for.
    case bundles = "outbox.server-wait"
    case acks = "queue.ack-wait"

    /// Sends wait together after a 5xx only, acknowledgements after a 429 too.
    fileprivate func furthest(from now: UInt64) -> UInt64 {
        AskedWait(FixedChoices.messagesRetryAfterRange.upperBound, isLimited: self == .bundles).end(now: now, random: 1)
    }
}

extension Database {
    /// Nil when none runs. An end too far off was stored before this device's clock went back.
    func serverWait(_ kind: ServerWait, now: UInt64) throws -> UInt64? {
        guard let data = try engineValue(kind.rawValue), let end = try? JSONDecoder().decode(UInt64.self, from: data) else { return nil }
        return end > now && end <= kind.furthest(from: now) ? end : nil
    }

    func setServerWait(_ kind: ServerWait, until end: UInt64, now: UInt64) throws {
        guard try serverWait(kind, now: now) ?? 0 < end else { return }
        try setEngineValue(kind.rawValue, try JSONEncoder().encode(end))
    }

    fileprivate func endServerWait(_ kind: ServerWait, _ end: UInt64) throws {
        guard let data = try engineValue(kind.rawValue), try JSONDecoder().decode(UInt64.self, from: data) <= end else { return }
        try setEngineValue(kind.rawValue, nil)
    }
}

extension MessagesEngine {
    /// The server named a time. Held here at once, and stored also when the task that asked was
    /// cancelled meanwhile (a background send out of time).
    func serverAsksToWait(_ kind: ServerWait, _ asked: AskedWait, _ s: AccountSession, in store: SessionStore) async -> UInt64 {
        let now = nowMs, end = asked.end(now: now, random: config.random())
        serverWaitRuns(kind, until: end, s)
        await Task { _ = await store.attempt("messages.serverWait") { db in try db.setServerWait(kind, until: end, now: now) } }.value
        return end
    }

    /// Whether the server wants none of this kind now. What waits goes by itself when the time has come.
    func serverWantsNone(of kind: ServerWait) async -> Bool {
        guard let s = scope, let store = s.store else { return false }
        if s.serverWaits[kind] != nil { return true }
        let now = nowMs
        guard let end = try? await store.read({ db in try db.serverWait(kind, now: now) }), s.live else { return false }
        serverWaitRuns(kind, until: end, s)
        return true
    }

    /// While Plain runs its own timer ends the wait, whatever the phone's clock does meanwhile.
    private func serverWaitRuns(_ kind: ServerWait, until end: UInt64, _ s: AccountSession) {
        if kind == .bundles { s.serverHoldsSends = true }
        guard s.serverWaits[kind] ?? 0 < end else { return }
        s.serverWaits[kind] = end
        let key = s.key, wait = Double(end - min(end, nowMs)) / 1000
        Task { [weak self, sleep = config.sleep] in
            await sleep(wait)
            await self?.inSession(key) { [weak self] in await self?.serverWaitEnded(kind, end) }
        }
    }

    /// A wait never makes a text "Not Delivered", so one it holds for long says so: "Waiting to send".
    nonisolated static func isLongHeld(queuedAt: Int64?, now: UInt64) -> Bool {
        guard let queuedAt else { return false }
        return Int64(now) - queuedAt >= Int64(FixedChoices.messagesOutboxGiveUpAfter * 1000)
    }

    /// Each refusal looks who is held for long now. Those told already are not told again.
    func showLongHeld() async {
        guard let s = scope, let store = s.store else { return }
        let now = nowMs
        let queued = try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT o.id, o.created_at, c.server_id FROM outbox o JOIN conversation c ON c.id = o.conversation_id WHERE o.kind = 0 AND o.state IN (1, 2)"
            ).map { (id: $0["id"] as Int64, at: $0["created_at"] as Int64, chat: $0["server_id"] as String) }
        }
        guard let queued, s.live, s.serverHoldsSends else { return }
        let held = Dictionary(uniqueKeysWithValues: queued.filter { Self.isLongHeld(queuedAt: $0.at, now: now) }.map { ($0.id, $0.chat) })
        let new = Set(held.filter { s.longHeld[$0.key] == nil }.values)
        s.longHeld = held
        await showHeld(new)
    }

    /// A send ended otherwise: what is still queued is sending again.
    func serverHoldEnded() async {
        guard let s = scope, s.serverHoldsSends else { return }
        s.serverHoldsSends = false
        let chats = Set(s.longHeld.values)
        s.longHeld = [:]
        await showHeld(chats)
    }

    /// The same for an upload: one that rests until the time of a server that failed, not one on its
    /// own ladder. It stays while a try asks again, until bytes go up (`uploadGoesUp`).
    func showHeldUploads() async {
        guard let s = scope, let store = s.store else { return }
        let now = nowMs
        let resting = try? await store.read { db -> [(id: String, chat: String)] in
            let ends = try [Self.reserveWaitsKey, Self.partWaitsKey].flatMap { key in
                try db.engineValue(key).flatMap { try? JSONDecoder().decode(ReserveWaits.self, from: $0) }?.failureEnds(now: now) ?? []
            }
            guard !ends.isEmpty else { return [] }
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT m.client_id, o.created_at, c.server_id, a.next_attempt_at FROM outbox o JOIN message m ON m.id = o.message_id
                    JOIN conversation c ON c.id = o.conversation_id JOIN attachment a ON a.message_id = m.id AND a.direction = 1 AND a.state = 10
                    WHERE o.kind = 0 AND o.state = 6
                    """
            ).compactMap { r -> (id: String, chat: String)? in
                guard Self.isLongHeld(queuedAt: r["created_at"], now: now), ends.contains(UInt64(clamping: r["next_attempt_at"] as Int64)) else { return nil }
                return ID16(blob: r["client_id"] as Data?).map { (id: $0.uuidString, chat: r["server_id"] as String) }
            }
        }
        guard let resting, s.live else { return }
        for one in resting where s.heldUploads.insert(one.id).inserted { emit(.messagesChanged(conversationID: one.chat)) }
    }

    /// Its reserve was taken, or bytes of it are there.
    func uploadGoesUp(_ message: String, in conversation: String) {
        if scope?.heldUploads.remove(message) != nil { emit(.messagesChanged(conversationID: conversation)) }
    }

    private func showHeld(_ chats: Set<String>) async {
        guard !chats.isEmpty else { return }
        await publishAll()
        for chat in chats { emit(.messagesChanged(conversationID: chat)) }
    }

    private func serverWaitEnded(_ kind: ServerWait, _ end: UInt64) async {
        guard let s = scope, s.serverWaits[kind] == end else { return }
        // Lost, the stored time ends it.
        await s.store?.attempt("messages.serverWaitEnds") { db in try db.endServerWait(kind, end) }
        guard s.live, s.serverWaits[kind] == end else { return }
        s.serverWaits[kind] = nil
        switch kind {
        case .bundles: wakeOutbox()
        case .acks: tellServer()
        }
    }
}
