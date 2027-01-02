import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

// The one path that changes a pin. A caller fetches first and hands over events, never pins. One
// call runs at a time; one transaction reads the pin, the account's record and the changes still
// pending, asks `TrustRule`, and writes the pin, its rows and its choice. Memory follows the
// commit.

/// A session's pins in memory. Only this file changes one.
struct TrustCache: Sendable {
    /// A pin as the store has it, and the hash of the bytes it was read from: a write compares the
    /// hash instead of decoding, which would check every signature again.
    fileprivate struct Pin: Sendable {
        var value: ContactTrust?
        var bytes: Bytes32?
        /// The account was deleted before anything here pinned it.
        var isDeleted = false
    }

    /// A list or an entry that ends in a hold, kept until the store takes it. Never a person's act:
    /// that one is stored in the call that made it, or it failed.
    fileprivate struct Kept: Sendable {
        let id: UUID
        let account: ID16
        var event: TrustEvent
        /// Its own call runs now: another call leaves it alone.
        var isUnderWay: Bool
    }

    /// A pin held in memory only. It ends when this same change is settled, and by nothing else.
    fileprivate struct Hold: Sendable {
        enum Cause: Equatable, Sendable {
            case list(Bytes32)
            case record

            init?(_ event: TrustEvent) {
                switch event {
                case .list(let list, _, _): self = .list(list.listHash)
                case .record: self = .record
                default: return nil
                }
            }
        }

        var pin: ContactTrust
        var cause: Cause
        /// The newest list of the change that waits.
        var change: Bytes32
        var version: UInt64
        /// The stored pin held that list already, trusted: finding it there says nothing.
        var wasTaken: Bool

        init?(_ pin: ContactTrust, over before: ContactTrust?, cause: Cause) {
            guard let head = pin.candidate?.head else { return nil }
            let change = head.listHash
            self.pin = pin
            version = head.list.version
            self.cause = cause
            self.change = change
            wasTaken = before.map { Self.holds(change, $0.history + $0.chain) } ?? false
        }

        private static func holds(_ change: Bytes32, _ lists: [SignedDeviceList]) -> Bool { lists.contains { $0.listHash == change } }

        /// The pin just stored is on this change: held by it or by one that came after it, taken,
        /// or of a deleted account, to which nothing is sent.
        func isSettled(by stored: ContactTrust) -> Bool {
            if stored.deleted { return true }
            if stored.state == .changed { return stored.candidate.map { Self.holds(change, $0.chain) } ?? false }
            return !wasTaken && Self.holds(change, stored.history + stored.chain)
        }
    }

    fileprivate struct Comparison: Equatable, Sendable {
        var head: Bytes32
        var state: KeyState
        var entry: TrustEntry
    }

    /// Another cache took this one's place: a call that began on this one stops, also when the
    /// store it began with is back.
    fileprivate private(set) var id = UUID()
    fileprivate var pins: [ID16: Pin] = [:]
    /// Holds the store refused, oldest first: memory may be stricter than the store, never more
    /// trusting.
    fileprivate var holds: [ID16: [Hold]] = [:]
    fileprivate var kept: [Kept] = []
    fileprivate var compared: [ID16: Comparison] = [:]

    subscript(account: ID16) -> ContactTrust? { holds[account]?.last?.pin ?? pins[account]?.value }

    /// The store already says this account was deleted, and there is no pin to say it.
    func isMarkedDeleted(_ account: ID16) -> Bool { pins[account]?.isDeleted ?? false }

    /// Something the store refused waits for another try.
    var owes: Bool { kept.contains { !$0.isUnderWay } }

    /// Before the session gets another store for a while: a call still waiting for its turn finds
    /// that store and stops, so what it had to do is kept.
    func interrupted() -> TrustCache {
        var out = self
        out.id = UUID()
        for i in out.kept.indices { out.kept[i].isUnderWay = false }
        return out
    }

    /// For the next session of the same account on the same store: what that store lacks. The pins
    /// themselves are read from it again.
    func owed() -> TrustCache {
        var out = TrustCache()
        out.holds = holds
        out.kept = kept
        return out.interrupted()
    }

    /// Nil: no room for another (`FixedChoices.messagesKeptTrustEvents`).
    fileprivate mutating func keep(_ event: TrustEvent, of account: ID16, underWay: Bool) -> UUID? {
        guard kept.count(where: { $0.account == account }) < FixedChoices.messagesKeptTrustEvents else { return nil }
        let id = UUID()
        kept.append(Kept(id: id, account: account, event: event, isUnderWay: underWay))
        return id
    }

    fileprivate mutating func drop(_ id: UUID?) {
        if let id { kept.removeAll { $0.id == id } }
    }

    fileprivate mutating func hold(_ account: ID16, _ hold: Hold) {
        holds[account, default: []].removeAll { $0.change == hold.change && $0.cause == hold.cause }
        holds[account, default: []].append(hold)
    }
}

struct TrustItem: Sendable {
    let account: ID16
    var event: TrustEvent
}

enum TrustAnswer: Sendable {
    case decided(TrustDecision)
    /// Nothing changed, but a hold counts in memory and is tried again.
    case notStored
    /// The server did not answer for lists it needed.
    case noAnswer(APIError)

    /// What was decided, or what a caller that must wait throws.
    func get() throws(APIError) -> TrustDecision {
        switch self {
        case .decided(let decision): return decision
        case .notStored: throw .notStored
        case .noAnswer(let error): throw error
        }
    }
}

/// The newest record from the server, until the store has it.
struct SeenSettings: Sendable {
    var data: Data
    var generation: UInt64
    /// The store refused it: whatever asks for the record reads this one.
    var isRefused = false
}

/// Where a decision's transaction finds the record as it is by then, not as it was when asked for.
final class SeenSettingsBox: Sendable {
    private let held = Mutex<SeenSettings?>(nil)
    var value: SeenSettings? {
        get { held.withLock { $0 } }
        set { held.withLock { $0 = newValue } }
    }
}

/// Never "nobody checked". The next sync replaces the record.
private struct TrustRecordUnreadable: Error {}
/// The stored pin is not the one in memory.
private struct TrustPinMoved: Error { let account: ID16 }

private struct TrustJob: Sendable {
    struct Work: Sendable {
        /// Its place in the caller's list; nil for a kept one.
        var index: Int?
        var id: UUID?
        var account: ID16
        var event: TrustEvent
    }

    var work: [Work]
    var pins: [ID16: TrustCache.Pin]
    var own: ID16?
    var nowMs: UInt64
    var signed: CheckedSignatures
    var seen: SeenSettingsBox
}

private struct TrustLanded: Sendable {
    /// By place in the job; nil: an earlier event of the account needs lists first, or the record
    /// could not be read.
    var decisions: [TrustDecision?] = []
    var pins: [ID16: TrustCache.Pin] = [:]
    var compared: [ID16: TrustCache.Comparison] = [:]
    var noted: [String] = []
    var retriesHistory = false
    var hasChoices = false
    var isRecordUnreadable = false
}

extension TrustEvent {
    var isPersons: Bool {
        switch self {
        case .accept, .code, .add: true
        default: false
        }
    }

    /// Whether a refused write of it is kept when it ends in a hold. A queue row comes again by
    /// itself; a person's act failed.
    fileprivate var mayBeKept: Bool {
        switch self {
        case .record, .list(_, .outOfBand, _): true
        default: false
        }
    }

    fileprivate var lists: [SignedDeviceList] {
        func all(_ e: TrustEvidence) -> [SignedDeviceList] {
            [e.between, e.full].flatMap { if case .lists(let l) = $0 { l } else { [SignedDeviceList]() } }
        }
        return switch self {
        case .list(let list, _, let e), .add(let list, let e): [list] + all(e)
        case .record(let e): all(e)
        case .code(_, let list, _), .deleted(let list): list.map { [$0] } ?? []
        case .earlierLists(let lists): lists
        case .enrolled(let list): [list]
        case .accept, .look: []
        }
    }

    fileprivate func answered(_ need: TrustDecision.Need, _ lists: FetchedLists) -> TrustEvent {
        func with(_ e: TrustEvidence) -> TrustEvidence {
            var e = e
            switch need {
            case .lists(let after):
                e.between = lists
                e.after = after
            case .fullChain: e.full = lists
            }
            return e
        }
        return switch self {
        case .list(let list, let source, let e): .list(list, source: source, evidence: with(e))
        case .record(let e): .record(evidence: with(e))
        case .add(let list, let e): .add(list, evidence: with(e))
        default: self
        }
    }
}

extension MessagesEngine {
    // MARK: Reading

    /// From the cache, else read back from its stored record exactly as it was saved. Nothing is
    /// replayed through the list rules, so an accepted key change stays accepted across a relaunch.
    /// A pin with no record is rebuilt from its stored chain, taken as accepted.
    /// Nil too when the store cannot be read.
    @discardableResult
    func pin(of account: ID16) async -> ContactTrust? { try? await storedPin(of: account) }

    /// Nil only when the store holds no pin. Throws when it cannot be read, or the session ended.
    func storedPin(of account: ID16) async throws -> ContactTrust? {
        guard let s = scope else { throw StoreRetired() }
        if let t = s.trust[account] { return t }
        guard let store = s.store else { throw StoreRetired() }
        let read = try await readPin(of: account, from: store)
        // A decision or another read may have put a newer one here meanwhile.
        guard scope === s, store.sameLease(s.store) else { throw StoreRetired() }
        if s.trust.pins[account] == nil, read.value != nil || read.isDeleted { s.trust.pins[account] = read }
        return s.trust[account]
    }

    private func readPin(of account: ID16, from store: SessionStore) async throws -> TrustCache.Pin {
        struct Loaded: Sendable {
            var record: Data?
            var lists: [Data]
            var keyState: Int64
            var deleted: Bool
            var candidate: Data?
            var removed: Set<String>
        }
        let loaded = try await store.read { db -> Loaded? in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT id, key_state, state, candidate_list, trust_record FROM contact WHERE account_id = ?", arguments: [account.uuidString]
            )
            else { return nil }
            let id: Int64 = row["id"]
            let lists = try Data.fetchAll(db, sql: "SELECT list FROM contact_list WHERE contact_id = ? AND current_chain = 1 ORDER BY version", arguments: [id])
            let removed = try String.fetchSet(db, sql: "SELECT device_id FROM contact_device WHERE contact_id = ? AND removed != 0", arguments: [id])
            return Loaded(record: row["trust_record"], lists: lists, keyState: row["key_state"], deleted: (row["state"] as Int64) == 3,
                          candidate: row["candidate_list"], removed: removed)
        }
        guard let loaded else { return TrustCache.Pin() }
        let bytes = loaded.record.map(Crypto.sha256)
        if let record = loaded.record, let t = try? ContactTrust(record: record), t.accountID == account {
            return TrustCache.Pin(value: t, bytes: bytes, isDeleted: loaded.deleted)
        }
        let chain = loaded.lists.compactMap { blob -> SignedDeviceList? in
            guard let (dl, sig) = SignedBlob.decode(blob) else { return nil }
            return try? SignedDeviceList(dl: dl, sig: sig)
        }
        let state: KeyState = switch loaded.keyState { case 1: .verified; case 2: .changed; default: .tofu }
        guard chain.first?.list.accountID == account,
              var t = try? ContactTrust(storedChain: chain, state: state == .changed ? .tofu : state, removed: Set(loaded.removed.compactMap(ID16.init(uuidString:))))
        else { return TrustCache.Pin(bytes: bytes, isDeleted: loaded.deleted) }
        if state == .changed {
            // An identity change the user has not accepted stays a change across a relaunch: the
            // candidate is offered again, and without it the pin is held until a list is.
            if let blob = loaded.candidate, let (dl, sig) = SignedBlob.decode(blob), let list = try? SignedDeviceList(dl: dl, sig: sig) {
                _ = t.offer([list], source: .outOfBand(nowMs: 0))
            }
            if t.state != .changed { t.holdAsChanged() }
        }
        if loaded.deleted { t.markDeleted() }
        return TrustCache.Pin(value: t, bytes: bytes)
    }

    /// `account` holds exactly this list already, and nothing about it is on its way.
    func holdsList(_ list: SignedDeviceList, of account: ID16) -> Bool {
        guard let s = scope, let t = quietPin(of: account, in: s) else { return false }
        return t.head.listHash == list.listHash || t.candidate?.head.listHash == list.listHash
    }

    /// A cached pin that no decision under way or kept event can move.
    private func quietPin(of account: ID16, in s: AccountSession) -> ContactTrust? {
        guard !s.isDecidingTrust, s.trust.holds[account] == nil, !s.trust.kept.contains(where: { $0.account == account }) else { return nil }
        return s.trust.pins[account]?.value
    }

    /// Whether an entry of the account's record still has something to say about the pin.
    func needsComparison(_ account: ID16, _ entry: TrustEntry) async -> Bool {
        guard await pin(of: account) != nil, let s = scope else { return false }
        guard let t = quietPin(of: account, in: s) else { return true }
        if s.trust.compared[account] == TrustCache.Comparison(head: t.head.listHash, state: t.state, entry: entry) { return false }
        return !TrustRule.agrees(t, with: entry)
    }

    // MARK: Deciding

    /// Decides, fetching what the rule asks for: at most three rounds, and every round reads
    /// everything again, so what changed during a fetch counts. The answers stand in the order of
    /// `items`. `also` runs once, in the transaction of the final answer; only with one item.
    /// `retrying`: accounts whose kept events run though no new one came.
    @discardableResult
    func settleTrust(
        _ items: [TrustItem], retrying: Set<ID16> = [], also: (@Sendable (Database) throws -> Void)? = nil
    ) async -> [TrustAnswer] {
        assert(also == nil || items.count == 1)
        var items = items
        var answers = [TrustAnswer?](repeating: nil, count: items.count)
        guard let s = scope, let store = s.store else { return items.map { _ in .notStored } }
        // Every round is for the store and the cache the call began with.
        let cache = s.trust.id
        func isCurrent() -> Bool { scope === s && s.trust.id == cache && store.sameLease(s.store) }
        for round in 0...3 {
            let open = items.indices.filter { answers[$0] == nil }
            guard !open.isEmpty || !retrying.isEmpty, isCurrent() else { break }
            let out = await decide(open.map { items[$0] }, retrying: retrying, in: s, on: store, also: also)
            guard out.isStored else { break }
            for (place, i) in open.enumerated() {
                if let decision = out.decisions[place], decision.need == nil { answers[i] = .decided(decision) }
            }
            guard round < 3, !retrying.isEmpty || open.contains(where: { answers[$0] == nil }) else { break }
            var fetches = false
            for (id, account, need) in out.keptNeeds {
                guard case .success(let lists) = await fetchFor(need, of: account), isCurrent() else { continue }
                if let k = s.trust.kept.firstIndex(where: { $0.id == id }) {
                    s.trust.kept[k].event = s.trust.kept[k].event.answered(need, lists)
                    fetches = true
                }
            }
            for (place, i) in open.enumerated() {
                guard let need = out.decisions[place]?.need else { continue }
                switch await fetchFor(need, of: items[i].account) {
                case .success(let lists): items[i].event = items[i].event.answered(need, lists)
                case .failure(let error):
                    // The record's entry is judged without the chain, as when the server refuses: a
                    // checked friend's pin waits for the person, never for the network.
                    if case .record = items[i].event {
                        items[i].event = items[i].event.answered(need, .refused)
                    } else {
                        answers[i] = .noAnswer(error)
                        continue
                    }
                }
                fetches = true
            }
            guard fetches else { break }
        }
        if scope === s, s.live, s.trust.owes { retryOwedWritesLater() }
        let compared = zip(items, answers).compactMap { item, answer -> TrustItem? in
            guard case .decided(let d)? = answer, d.comparesRecord else { return nil }
            return TrustItem(account: item.account, event: .record(evidence: .init()))
        }
        if !compared.isEmpty { await followTrust(settleTrust(compared), of: compared.map(\.account)) }
        return answers.map { $0 ?? .notStored }
    }

    private func fetchFor(_ need: TrustDecision.Need, of account: ID16) async -> Result<FetchedLists, APIError> {
        let after: UInt64 = switch need { case .lists(let version): version; case .fullChain: 0 }
        do { return .success(.lists(try await fetchListHistory(account, after: after))) } catch {
            return error.isFinalRefusal ? .success(.refused) : .failure(error)
        }
    }

    private struct Decided {
        var isStored = false
        /// In the order of the items; nil: an earlier event of the account needs lists first, or the
        /// record could not be read.
        var decisions: [TrustDecision?] = []
        var keptNeeds: [(id: UUID, account: ID16, need: TrustDecision.Need)] = []
    }

    /// The accounts' kept events, oldest first, then `items`, in one transaction.
    private func decide(
        _ items: [TrustItem], retrying: Set<ID16>, in s: AccountSession, on store: SessionStore, also: (@Sendable (Database) throws -> Void)?
    ) async -> Decided {
        let cache = s.trust.id
        // Kept before the wait and the write: a session that ends in the middle passes them on.
        let ids = items.map { also == nil && $0.event.mayBeKept ? s.trust.keep($0.event, of: $0.account, underWay: true) : nil }
        await takeTrustTurn(s)
        defer { endTrustTurn(s) }
        // The session or its store ended meanwhile: this memory is another store's now, and what
        // was kept went on with it.
        func isCurrent() -> Bool { s.live && s.trust.id == cache && store.sameLease(s.store) }
        guard isCurrent() else { return Decided() }

        let accounts = retrying.union(items.map(\.account))
        var work = s.trust.kept.filter { !$0.isUnderWay && accounts.contains($0.account) }
            .map { TrustJob.Work(index: nil, id: $0.id, account: $0.account, event: $0.event) }
        for (i, item) in items.enumerated() { work.append(.init(index: i, id: ids[i], account: item.account, event: item.event)) }
        guard !work.isEmpty else { return Decided(isStored: true) }

        var job = TrustJob(work: work, pins: [:], own: s.own?.account, nowMs: nowMs, signed: CheckedSignatures(work.flatMap(\.event.lists)), seen: s.seenBox)
        let heard = TrustHeard()
        var landed: Result<TrustLanded, any Error> = .failure(StoreWriteFailed())
        for attempt in 0..<2 {
            // An attempt that never reached the rule says nothing about a hold.
            heard.reset()
            do {
                for account in Set(work.map(\.account)) where job.pins[account] == nil {
                    if let known = s.trust.pins[account] { job.pins[account] = known; continue }
                    let read = try await readPin(of: account, from: store)
                    guard isCurrent() else { return Decided() }
                    if read.value != nil || read.isDeleted { s.trust.pins[account] = read }
                    job.pins[account] = read
                }
            } catch {
                guard isCurrent() else { return Decided() }
                landed = .failure(error)
                break
            }
            job.own = s.own?.account
            let ready = job
            landed = await store.attemptReporting("messages.trust") { db in
                heard.reset()
                let out = try Self.runTrust(ready, heard: heard, in: db)
                // Never with a request for lists: a queue row is not done before it is decided.
                if let also, out.decisions.allSatisfy({ $0 != nil && $0?.need == nil }) { try also(db) }
                return out
            }
            guard isCurrent() else {
                guard case .success(let out) = landed else {
                    passOn(heard.all, job: job, from: store)
                    return Decided()
                }
                return answer(out, job: job)
            }
            guard case .failure(let error) = landed, let moved = error as? TrustPinMoved, attempt == 0 else { break }
            Self.log.error("a stored pin was not the one in memory; read again")
            s.trust.pins[moved.account] = nil
            job.pins[moved.account] = nil
        }
        switch landed {
        case .success(let out): return finish(out, job: job, s)
        case .failure:
            keepRefused(heard.all, job: job, s)
            return Decided()
        }
    }

    private func answer(_ out: TrustLanded, job: TrustJob) -> Decided {
        let count = job.work.count(where: { $0.index != nil })
        var decided = Decided(isStored: true, decisions: Array(repeating: nil, count: count))
        for (work, decision) in zip(job.work, out.decisions) {
            if let index = work.index { decided.decisions[index] = decision }
        }
        return decided
    }

    /// Memory after the commit, before the next turn; then what needs no order is started.
    private func finish(_ out: TrustLanded, job: TrustJob, _ s: AccountSession) -> Decided {
        var decided = answer(out, job: job)
        var after = [(account: ID16, answer: TrustAnswer)]()
        for (work, decision) in zip(job.work, out.decisions) {
            // A list the server did not explain is no answer about the change that waits.
            let isFinal = decision.map { $0.need == nil && $0.row != "L8" } ?? false
            if isFinal, let cause = TrustCache.Hold.Cause(work.event) { s.trust.holds[work.account]?.removeAll { $0.cause == cause } }
            if let decision, decision.tookChange, work.event.isPersons, let taken = decision.pin?.head.list.version {
                // The person answered: what waited on a list before theirs, or in its place, waits
                // no more. This takes nothing: that list, offered again, is judged anew.
                s.trust.holds[work.account]?.removeAll { $0.version <= taken }
            }
            if case .enrolled = work.event, isFinal {
                // This phone just signed or read its own list: nothing before it counts.
                s.trust.holds[work.account] = nil
                s.trust.kept.removeAll { $0.account == work.account }
            }
            if work.index != nil {
                s.trust.drop(work.id)
            } else if let decision, let id = work.id {
                if let need = decision.need {
                    decided.keptNeeds.append((id, work.account, need))
                } else {
                    s.trust.drop(id)
                    after.append((work.account, .decided(decision)))
                }
            }
        }
        for (account, pin) in out.pins {
            if pin.isDeleted { s.trust.holds[account] = nil }
            if let stored = pin.value { s.trust.holds[account]?.removeAll { $0.isSettled(by: stored) } }
        }
        for account in Set(job.work.map(\.account)) where s.trust.holds[account]?.isEmpty == true { s.trust.holds[account] = nil }
        for (account, pin) in out.pins {
            s.trust.pins[account] = pin
            s.trust.compared[account] = nil
            if account == s.own?.account, let cached = s.cachedAccountKey, cached.key.publicKey != pin.value?.head.list.accountKey {
                s.cachedAccountKey = nil
                s.dataKeys = nil
            }
        }
        for (account, mark) in out.compared { s.trust.compared[account] = mark }
        for conversation in Set(out.noted) { emit(.messagesChanged(conversationID: conversation)) }
        Self.$bound.withValue(s.key) {
            if out.isRecordUnreadable {
                Self.log.error("settings record unreadable; decisions that need it wait for a sync")
                Task { await self.syncSettings() }
            }
            if out.retriesHistory { Task { await self.readHistory() } }
            if out.hasChoices {
                Task {
                    await self.publishAll()
                    await self.syncSettings()
                }
            }
            if !after.isEmpty {
                let done = after
                Task { await self.followTrust(done.map(\.answer), of: done.map(\.account)) }
            }
        }
        return decided
    }

    /// The store refused the turn. What ended in a hold counts as held, and stays kept unless its
    /// row brings it again. The rest comes with the next fetch, and a person's act failed.
    private func keepRefused(_ heard: [TrustDecision?], job: TrustJob, _ s: AccountSession) {
        var before = job.pins.mapValues(\.value)
        for (i, work) in job.work.enumerated() where !work.event.isPersons {
            var holds = false
            if i < heard.count, let decision = heard[i], decision.need == nil {
                let known = before[work.account] ?? nil
                if let pin = decision.pin, pin.state == .changed, pin != known, let cause = TrustCache.Hold.Cause(work.event),
                   let hold = TrustCache.Hold(pin, over: job.pins[work.account]?.value, cause: cause)
                {
                    holds = true
                    s.trust.hold(work.account, hold)
                }
                before[work.account] = decision.pin
            }
            guard work.index != nil, let id = work.id, let k = s.trust.kept.firstIndex(where: { $0.id == id }) else { continue }
            if holds { s.trust.kept[k].isUnderWay = false } else { s.trust.kept.remove(at: k) }
        }
    }

    /// The store refused the turn of a session that ended meanwhile: what ended in a hold holds in
    /// the next one on the same store, unless the pin moved there.
    private func passOn(_ heard: [TrustDecision?], job: TrustJob, from store: SessionStore) {
        let next = current
        guard next.live, next.store?.base === store.base else { return }
        var before = job.pins.mapValues(\.value)
        for (work, decision) in zip(job.work, heard) where !work.event.isPersons {
            guard let decision, decision.need == nil else { continue }
            let known = before[work.account] ?? nil, isSame = next.trust.pins[work.account].map { $0.bytes == job.pins[work.account]?.bytes } ?? true
            if isSame, let pin = decision.pin, pin.state == .changed, pin != known, let cause = TrustCache.Hold.Cause(work.event),
               let hold = TrustCache.Hold(pin, over: job.pins[work.account]?.value, cause: cause)
            {
                next.trust.hold(work.account, hold)
            }
            before[work.account] = decision.pin
        }
    }

    /// Decisions may be made inside queue processing: a change taken is followed once the queue is
    /// done.
    func followTrust(_ answers: [TrustAnswer], of accounts: [ID16]) async {
        var publishes = false
        for (account, answer) in zip(accounts, answers) {
            guard case .decided(let decision) = answer else { continue }
            if decision.tookChange {
                followAccept(account)
            } else if case .changed = decision.outcome {
                publishes = true
            } else if decision.row == "L9" {
                // An account left out of sends while the server showed an older list published again.
                await resendExcluded(to: account)
            }
        }
        if publishes { await publishAll() }
    }

    // MARK: Turns

    /// Turns run in the order they were asked for.
    private func takeTrustTurn(_ s: AccountSession) async {
        guard s.isDecidingTrust else {
            s.isDecidingTrust = true
            return
        }
        await withCheckedContinuation { s.trustTurns.append($0) }
    }

    private func endTrustTurn(_ s: AccountSession) {
        if s.trustTurns.isEmpty { s.isDecidingTrust = false } else { s.trustTurns.removeFirst().resume() }
    }

    /// Waits for the decisions under way.
    func settleTrustTurns() async {
        guard let s = scope else { return }
        await takeTrustTurn(s)
        endTrustTurn(s)
    }

    func settleKeptTrust() async {
        guard let s = scope else { return }
        // The ones under way first: what they leave refused is tried here too.
        await settleTrustTurns()
        let accounts = Set(s.trust.kept.filter { !$0.isUnderWay }.map(\.account))
        if !accounts.isEmpty { await settleTrust([], retrying: accounts) }
    }

    // MARK: In the transaction

    /// What the rule said, for a turn whose transaction then failed.
    fileprivate final class TrustHeard: Sendable {
        private let list = Mutex<[TrustDecision?]>([])
        var all: [TrustDecision?] { list.withLock { $0 } }
        func reset() { list.withLock { $0 = [] } }
        func note(_ decision: TrustDecision?) { list.withLock { $0.append(decision) } }
    }

    private nonisolated static func runTrust(_ job: TrustJob, heard: TrustHeard, in db: Database) throws -> TrustLanded {
        var out = TrustLanded()
        var record: [String: Any]?
        var choices = [SettingsOp]()
        var pins = [ID16: ContactTrust?]()
        /// An earlier event of theirs needs lists: everything after it waits. One that only wants
        /// for the record holds no person's act up.
        var blocked = Set<ID16>(), unread = Set<ID16>()
        var deleted = Set(job.pins.filter { $0.value.isDeleted }.keys)
        // Everything is decided before anything is written: when a write fails, every hold of the
        // turn is known and counts in memory.
        var writes = [(work: TrustJob.Work, before: ContactTrust?, decision: TrustDecision)]()
        // Read once for every event of the turn, and only when a row asks.
        func entry(_ account: ID16) throws -> TrustEntry? {
            let known = try record ?? trustRecord(seen: job.seen.value, in: db)
            record = known
            return trustEntry((known["trust"] as? [String: Any])?[account.uuidString])
        }
        for work in job.work {
            let account = work.account, isPersons = work.event.isPersons
            guard !blocked.contains(account), isPersons || !unread.contains(account) else {
                heard.note(nil)
                out.decisions.append(nil)
                continue
            }
            if pins[account] == nil {
                let known = job.pins[account]
                let stored = try Data.fetchOne(db, sql: "SELECT trust_record FROM contact WHERE account_id = ? AND trust_record IS NOT NULL", arguments: [account.uuidString])
                guard stored.map(Crypto.sha256) == known?.bytes else { throw TrustPinMoved(account: account) }
                pins[account] = .some(known?.value)
            }
            let before = pins[account] ?? nil
            let context = TrustContext(
                isOwn: account == job.own, nowMs: job.nowMs, signed: job.signed,
                entry: {
                    do { return try entry(account) } catch let error as TrustRecordUnreadable {
                        // It was read and says nothing: a person's act goes on as if nobody had
                        // chosen, which never replaces another phone's check. A list does not.
                        guard isPersons else { throw error }
                        out.isRecordUnreadable = true
                        return trustEntry((try pendingTrust(in: db)["trust"] as? [String: Any])?[account.uuidString])
                    }
                },
                sharesActiveChat: { try sharesActiveChat(account, in: db) }
            )
            var decision: TrustDecision
            do { decision = try TrustRule.decide(pin: before, event: work.event, context: context) } catch is TrustRecordUnreadable {
                out.isRecordUnreadable = true
                unread.insert(account)
                heard.note(nil)
                out.decisions.append(nil)
                continue
            }
            if case .deleted = work.event { deleted.insert(account) }
            if deleted.contains(account), decision.pin?.deleted == false { decision.pin?.markDeleted() }
            heard.note(decision)
            out.decisions.append(decision)
            guard decision.need == nil else {
                blocked.insert(account)
                continue
            }
            writes.append((work, before, decision))
            if let pin = decision.pin { pins[account] = .some(pin) }
            if let choice = decision.choice {
                let op = trustOp(choice, of: account)
                choices.append(op)
                if var known = record {
                    apply(op, to: &known)
                    record = known
                }
            }
            if decision.isCompared, let pin = decision.pin, let entry = try entry(account) {
                out.compared[account] = TrustCache.Comparison(head: pin.head.listHash, state: pin.state, entry: entry)
            } else {
                out.compared[account] = nil
            }
        }
        for (work, before, decision) in writes {
            let account = work.account
            if let pin = decision.pin, pin != before || decision.notice != nil {
                let written = try writePin(pin, before: before, notice: decision.notice, nowMs: job.nowMs, in: db)
                out.noted += written.noted
                out.retriesHistory = out.retriesHistory || written.retriesHistory
                if let bytes = written.bytes { out.pins[account] = TrustCache.Pin(value: pin, bytes: bytes) }
            }
            if case .deleted = work.event, decision.pin == nil {
                // No list of theirs ever came here: the mark waits for one, also over a relaunch.
                try db.execute(sql: "UPDATE contact SET state = 3 WHERE id = ? AND state != 3", arguments: [try db.contactID(account, nowMs: job.nowMs)])
                out.pins[account] = TrustCache.Pin(bytes: job.pins[account]?.bytes, isDeleted: true)
            }
            if case .code = work.event, !decision.isStale, decision.pin?.state == .verified {
                try db.execute(
                    sql: "UPDATE contact SET verified_at = ?, verified_method = 1 WHERE account_id = ? AND key_state = 1",
                    arguments: [Int64(job.nowMs), account.uuidString]
                )
            }
        }
        if !choices.isEmpty {
            try keepSettings(choices, in: db)
            out.hasChoices = true
        }
        return out
    }

    /// With the changes still pending on top, all read here: the stored record, or a newer one the
    /// store refused.
    nonisolated static func trustRecord(seen: SeenSettings?, in db: Database) throws -> [String: Any] {
        let data = try db.engineValue("settings.record")
        var stored = try data.map { data in
            (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        if let seen, generation((stored ?? nil) ?? [:]) <= seen.generation { stored = .some(settingsJSON(seen.data)) }
        if let stored, stored == nil { throw TrustRecordUnreadable() }
        return try pendingTrust(on: (stored ?? nil)?["trust"], in: db)
    }

    /// This phone's trust choices the server does not have yet, on top of `trust`.
    private nonisolated static func pendingTrust(on trust: Any? = nil, in db: Database) throws -> [String: Any] {
        var record: [String: Any] = [:]
        record["trust"] = trust
        if let data = try db.engineValue("settings.pending") {
            do {
                for op in try JSONDecoder().decode([SettingsOp].self, from: data) {
                    switch op {
                    case .trust, .trustAuto: apply(op, to: &record)
                    default: break
                    }
                }
            } catch { log.error("pending settings unreadable; set aside") }
        }
        return record
    }

    private nonisolated static func sharesActiveChat(_ account: ID16, in db: Database) throws -> Bool {
        try db.int(
            """
            SELECT 1 FROM conversation c JOIN contact p ON p.account_id = ?
            WHERE c.state = ? AND (c.peer_contact_id = p.id
              OR EXISTS (SELECT 1 FROM member m WHERE m.conversation_id = c.id AND m.contact_id = p.id AND m.left_version IS NULL))
            LIMIT 1
            """,
            [account.uuidString, StoredConversationState.active.rawValue]
        ) != nil
    }

    /// Writes a contact's pin as one record, and beside it the accepted chain, its devices and the
    /// key state that the snapshot and the lists read, with the rows a change leaves in the
    /// conversations. `bytes`: the hash of the record as stored; nil when the pin itself did not
    /// change.
    private nonisolated static func writePin(
        _ t: ContactTrust, before: ContactTrust?, notice: TrustDecision.Notice?, nowMs now: UInt64, in db: Database
    ) throws -> (noted: [String], retriesHistory: Bool, bytes: Bytes32?) {
        let contact = try db.contactID(t.accountID, nowMs: now)
        let keyNotice = notice.map { KeyNotice(quiet: $0.isQuiet, devicesOnly: $0.isDevicesOnly) }
        var bytes: Bytes32?
        var retry = false
        if t != before {
            let keyState: Int64 = switch t.state { case .tofu: 0; case .verified: 1; case .changed: 2 }
            let head = t.head, live = Set(head.list.devices.map(\.deviceID)), record = t.record()
            bytes = Crypto.sha256(record)
            try Self.forgetAbilities(of: t.accountID, except: live, in: db)
            try db.execute(
                sql: """
                    UPDATE contact SET account_key = ?, key_state = ?, device_list_version = ?, device_list = ?, candidate_list = ?,
                      trust_record = ?, state = CASE WHEN ? THEN 3 ELSE state END, updated_at = ?,
                      verified_at = CASE WHEN ? = 1 THEN verified_at END, verified_method = CASE WHEN ? = 1 THEN verified_method END
                    WHERE id = ?
                    """,
                arguments: [
                    t.pinnedKey.raw, keyState, Int64(head.list.version), SignedBlob.encode(head.dl, head.sig),
                    t.candidate.map { SignedBlob.encode($0.head.dl, $0.head.sig) }, record, t.deleted, Int64(now), keyState, keyState, contact,
                ]
            )
            try db.execute(sql: "DELETE FROM contact_list WHERE contact_id = ?", arguments: [contact])
            for list in t.chain {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO contact_list (contact_id, list_hash, version, list, current_chain) VALUES (?, ?, ?, ?, 1)",
                    arguments: [contact, list.listHash.raw, Int64(list.list.version), SignedBlob.encode(list.dl, list.sig)]
                )
            }
            for (device, key) in t.knownDevices {
                var removedAt: Int64?, learnedAt: Int64?
                switch t.removed[device] {
                case .atQueue(let place): removedAt = Int64(place.number)
                case .pending(let at): learnedAt = Int64(at)
                case nil: break
                }
                try db.execute(
                    sql: """
                        INSERT INTO contact_device (contact_id, device_id, signing_key, added_in, removed, removed_at_q, removal_learned_at)
                        VALUES (?, ?, ?, 0, ?, ?, ?)
                        ON CONFLICT(contact_id, device_id) DO UPDATE SET signing_key = excluded.signing_key, removed = excluded.removed,
                          removed_at_q = excluded.removed_at_q, removal_learned_at = excluded.removal_learned_at
                        """,
                    arguments: [contact, device.uuidString, key.raw, live.contains(device) ? 0 : 2, removedAt, learnedAt]
                )
            }
            // History records parked for this sender are tried again once its pin moves.
            try db.execute(sql: "UPDATE history_wait SET ready = 1 WHERE sender_account = ? AND ready = 0", arguments: [t.accountID.uuidString])
            retry = db.changesCount > 0
        }
        // A change that starts or ends here is a line in every conversation shared with the
        // account.
        if t.state == .changed {
            var noted = try noteKeyChange(contact: contact, devicesOnly: t.candidate?.prompt == .devicesChanged, nowMs: now, in: db)
            // Another change waits now: its rows are read again, so the next Accept names it.
            if before?.state == .changed, before?.candidate?.head.listHash != t.candidate?.head.listHash {
                noted += try String.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT c.server_id FROM key_notice k JOIN conversation c ON c.id = k.conversation_id
                        WHERE k.contact_id = ? AND k.accepted_at IS NULL
                        """,
                    arguments: [contact]
                )
            }
            return (noted, retry, bytes)
        }
        if before?.state == .changed {
            // The age of commits that waited on this change counts from the Accept, not from their
            // arrival: every held change of a conversation that waited on it, whoever made it (one
            // waits behind another). One with a held commit of the account counts even where it is no
            // member here yet: the commit that adds it may be missing still.
            try db.execute(
                sql: """
                    UPDATE held_commit SET received_at = ? WHERE conversation_server_id IN (
                      SELECT conversation_server_id FROM held_commit WHERE actor_account = ?
                      UNION SELECT c.server_id FROM conversation c JOIN member m ON m.conversation_id = c.id WHERE m.contact_id = ?)
                    """,
                arguments: [Int64(now), t.accountID.uuidString, contact]
            )
            // Nor was the age of what waits for a group that is not here counted: who is in it is
            // not known.
            for table in ["held_commit", "held_envelope"] {
                try db.execute(
                    sql: "UPDATE \(table) SET received_at = ? WHERE NOT EXISTS (SELECT 1 FROM conversation c WHERE c.server_id = \(table).conversation_server_id)",
                    arguments: [Int64(now)]
                )
            }
            return (try settleKeyChange(contact: contact, quiet: keyNotice?.quiet ?? false, nowMs: now, in: db), retry, bytes)
        }
        if let keyNotice { return (try noteSettledKeyChange(contact: contact, notice: keyNotice, nowMs: now, in: db), retry, bytes) }
        return ([], retry, bytes)
    }
}
