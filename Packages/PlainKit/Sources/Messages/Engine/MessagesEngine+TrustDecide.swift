import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

// The one path that changes a pin (docs/research/messages-trust-serial.md). A caller fetches first
// and hands over events, never pins. One call runs at a time; one transaction reads the pin, the
// account's record and the changes still pending, asks `TrustRule`, and writes the pin, its rows
// and its choice. Memory follows the commit.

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

    /// An event that may not be lost, kept until the store takes it or it no longer fits.
    fileprivate struct Kept: Sendable {
        let id: UUID
        let account: ID16
        var event: TrustEvent
        /// Its own call runs now: another call leaves it alone.
        var isUnderWay: Bool
        var first: TrustFirst?
    }

    /// A pin held in memory only. A queue row comes again by itself: until it does, nothing else
    /// that leaves the stored pin as it was ends its hold.
    fileprivate struct Hold: Sendable {
        var pin: ContactTrust
        var isQueueRows: Bool
    }

    /// A comparison with the account's record that is finished.
    fileprivate struct Comparison: Equatable, Sendable {
        var head: Bytes32
        var state: KeyState
        var entry: TrustEntry
    }

    fileprivate var pins: [ID16: Pin] = [:]
    /// Holds the store refused: memory may be stricter than the store, never more trusting.
    fileprivate var holds: [ID16: Hold] = [:]
    fileprivate var kept: [Kept] = []
    fileprivate var compared: [ID16: Comparison] = [:]

    subscript(account: ID16) -> ContactTrust? { holds[account]?.pin ?? pins[account]?.value }

    /// The choices of a person's acts the store still refuses, for a Sign Out's leftovers.
    func owedChoices() -> [MessagesEngine.SettingsOp] {
        kept.compactMap { k in
            if let first = k.first { return first.choice.map { MessagesEngine.trustOp($0, of: k.account) } }
            // Never decided (the stored record is unreadable): it gives way to any mark there is.
            guard case .code(let key, _, _, _, _) = k.event else { return nil }
            return MessagesEngine.trustOp(TrustChoice(key: Base64URL.encode(key.raw), mark: .checked, basis: nil), of: k.account)
        }
    }

    /// Something the store refused waits for another try.
    var owes: Bool { kept.contains { !$0.isUnderWay } }

    /// Before the session gets another store for a while: a call still waiting for its turn finds
    /// that store and stops, so what it had to do is kept.
    func interrupted() -> TrustCache {
        var out = self
        for i in out.kept.indices where out.kept[i].isUnderWay {
            out.kept[i].isUnderWay = false
            out.kept[i].event = out.kept[i].event.asKept
        }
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

    /// Its call ended without an answer: a person's act stays for another try, the rest comes again.
    fileprivate mutating func release(_ id: UUID?) {
        guard let k = kept.firstIndex(where: { $0.id == id }) else { return }
        guard kept[k].event.isPersons else {
            kept.remove(at: k)
            return
        }
        kept[k].isUnderWay = false
        kept[k].event = kept[k].event.asKept
    }
}

struct TrustItem: Sendable {
    let account: ID16
    var event: TrustEvent
    /// A person's act kept since an earlier round of the same call.
    fileprivate var kept: UUID?

    init(account: ID16, event: TrustEvent) {
        self.account = account
        self.event = event
    }
}

enum TrustAnswer: Sendable {
    case decided(TrustDecision)
    /// The store did not take it. What may not be lost is kept and tried again.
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

/// What a person's act was decided against the first time, when the store refused it: a retry never
/// takes a mark that came meanwhile for one the person saw.
struct TrustFirst: Sendable {
    var entry: TrustEntry?
    var choice: TrustChoice?
}

/// The newest record from the server, until the store has it.
struct SeenSettings: Sendable {
    var data: Data
    var generation: UInt64
    /// It was adopted and the store refused it: whatever asks for the record reads this one.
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

/// The stored settings record is not JSON: never "nobody checked". The next sync replaces it.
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
        var first: TrustFirst?
    }

    var work: [Work]
    var pins: [ID16: TrustCache.Pin]
    var own: ID16?
    var nowMs: UInt64
    var signed: CheckedSignatures
    var seen: SeenSettingsBox
    /// Nothing may be fetched: what needs lists waits, and holds no person's act up.
    var isLast: Bool
}

private struct TrustLanded: Sendable {
    /// By place in the job; nil: an earlier event of the account needs lists first.
    var decisions: [TrustDecision?] = []
    var pins: [ID16: TrustCache.Pin] = [:]
    var compared: [ID16: TrustCache.Comparison] = [:]
    var noted: [String] = []
    var retriesHistory = false
    var hasChoices = false
}

extension TrustEvent {
    var isPersons: Bool {
        switch self {
        case .accept, .code: true
        default: false
        }
    }

    fileprivate var isQueueRow: Bool {
        switch self {
        case .list(_, .queueRow, _), .deleted: true
        default: false
        }
    }

    /// Whether a refused write of it is kept: a person's act always, a list or an entry when it
    /// ends in a hold. A queue row comes again by itself.
    fileprivate var mayBeKept: Bool {
        switch self {
        case .accept, .code, .record, .list(_, .outOfBand, _): true
        default: false
        }
    }

    fileprivate var asKept: TrustEvent {
        guard case .code(let key, let list, let shown, _, let evidence) = self else { return self }
        return .code(key: key, list: list, shown: shown, isKept: true, evidence: evidence)
    }

    fileprivate var lists: [SignedDeviceList] {
        func all(_ e: TrustEvidence) -> [SignedDeviceList] {
            [e.between, e.full].flatMap { if case .lists(let l) = $0 { l } else { [SignedDeviceList]() } }
        }
        return switch self {
        case .list(let list, _, let e), .add(let list, let e): [list] + all(e)
        case .record(let e): all(e)
        case .code(_, let list, _, _, let e): (list.map { [$0] } ?? []) + all(e)
        case .deleted(let list): list.map { [$0] } ?? []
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
        case .code(let key, let list, let shown, let isKept, let e): .code(key: key, list: list, shown: shown, isKept: isKept, evidence: with(e))
        case .add(let list, let e): .add(list, evidence: with(e))
        default: self
        }
    }
}

extension MessagesEngine {
    // MARK: Reading

    /// The pin of an account: from the cache, else read back from its stored record exactly as it
    /// was saved. Nothing is replayed through the list rules, so an accepted key change stays
    /// accepted across a relaunch (review B4). A pin saved before the record existed is rebuilt
    /// from its stored chain, taken as accepted.
    @discardableResult
    func pin(of account: ID16) async -> ContactTrust? {
        guard let s = scope else { return nil }
        if let t = s.trust[account] { return t }
        guard let store = s.store, let read = try? await readPin(of: account, from: store) else { return nil }
        // A decision or another read may have put a newer one here meanwhile.
        guard scope === s, store.sameLease(s.store) else { return nil }
        if s.trust.pins[account] == nil, read.value != nil { s.trust.pins[account] = read }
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
            // An identity change the user has not accepted stays a change across a relaunch:
            // the candidate is offered again, and without it the pin is held until a list is.
            if let blob = loaded.candidate, let (dl, sig) = SignedBlob.decode(blob), let list = try? SignedDeviceList(dl: dl, sig: sig) {
                _ = t.offer([list], source: .outOfBand(nowMs: 0))
            }
            if t.state != .changed { t.holdAsChanged() }
        }
        if loaded.deleted { t.markDeleted() }
        return TrustCache.Pin(value: t, bytes: bytes)
    }

    /// `account` holds exactly this list already, and nothing about it is on its way: no work.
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
        _ items: [TrustItem], retrying: Set<ID16> = [], fetches mayFetch: Bool = true, also: (@Sendable (Database) throws -> Void)? = nil
    ) async -> [TrustAnswer] {
        assert(also == nil || items.count == 1)
        var items = items
        var answers = [TrustAnswer?](repeating: nil, count: items.count)
        for round in 0...3 {
            let open = items.indices.filter { answers[$0] == nil }
            guard !open.isEmpty || !retrying.isEmpty, let s = scope else { break }
            let out = await decide(open.map { items[$0] }, retrying: retrying, mayFetch: mayFetch, also: also)
            guard out.isStored else { break }
            for (place, i) in open.enumerated() { items[i].kept = out.keptItems[place] }
            for (place, i) in open.enumerated() {
                if let decision = out.decisions[place], decision.need == nil { answers[i] = .decided(decision) }
            }
            guard mayFetch, round < 3, !retrying.isEmpty || open.contains(where: { answers[$0] == nil }) else { break }
            var fetches = false
            for (id, account, need) in out.keptNeeds {
                guard case .success(let lists) = await fetchFor(need, of: account), scope === s else { continue }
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
                    // The record's entry is judged without the chain, as when the server refuses:
                    // a checked friend's pin waits for the person, never for the network.
                    if case .record = items[i].event {
                        items[i].event = items[i].event.answered(need, .refused)
                    } else {
                        answers[i] = .noAnswer(error)
                        s.trust.drop(items[i].kept)
                        continue
                    }
                }
                fetches = true
            }
            guard fetches else { break }
        }
        if let s = scope, s.live, s.trust.owes { retryOwedWritesLater() }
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
            // Without a status nothing answered (signed out meanwhile included).
            if error.mustWait || error.status == nil { return .failure(error) }
            return .success(.refused)
        }
    }

    private struct Decided {
        var isStored = false
        /// In the order of the items; nil: an earlier event of the account needs lists first.
        var decisions: [TrustDecision?] = []
        /// A person's act without a final decision stays kept under this.
        var keptItems: [UUID?] = []
        var keptNeeds: [(id: UUID, account: ID16, need: TrustDecision.Need)] = []
    }

    /// One turn: the accounts' kept events, oldest first, then `items`, in one transaction.
    private func decide(
        _ items: [TrustItem], retrying: Set<ID16>, mayFetch: Bool, also: (@Sendable (Database) throws -> Void)?
    ) async -> Decided {
        guard let s = scope, let store = s.store else { return Decided() }
        // Kept before the wait and the write: a session that ends in the middle passes them on.
        var ids = [UUID?]()
        for item in items {
            if let id = item.kept, let k = s.trust.kept.firstIndex(where: { $0.id == id && !$0.isUnderWay }) {
                s.trust.kept[k].isUnderWay = true
                ids.append(id)
                continue
            }
            let id = also == nil && item.event.mayBeKept ? s.trust.keep(item.event, of: item.account, underWay: true) : nil
            if id == nil, item.event.isPersons {
                for id in ids { s.trust.release(id) }
                return Decided()
            }
            ids.append(id)
        }
        await takeTrustTurn(s)
        defer { endTrustTurn(s) }
        // The session or its store ended meanwhile: this memory is not that store's any more.
        func ended() -> Decided {
            for id in ids { s.trust.release(id) }
            return Decided()
        }
        guard s.live, store.sameLease(s.store) else { return ended() }

        let accounts = retrying.union(items.map(\.account))
        var work = s.trust.kept.filter { !$0.isUnderWay && accounts.contains($0.account) }
            .map { TrustJob.Work(index: nil, id: $0.id, account: $0.account, event: $0.event, first: $0.first) }
        for (i, item) in items.enumerated() { work.append(.init(index: i, id: ids[i], account: item.account, event: item.event)) }
        guard !work.isEmpty else { return Decided(isStored: true) }

        var job = TrustJob(work: work, pins: [:], own: s.own?.account, nowMs: nowMs, signed: CheckedSignatures(work.flatMap(\.event.lists)), seen: s.seenBox, isLast: !mayFetch)
        let heard = TrustHeard()
        var landed: Result<TrustLanded, any Error> = .failure(StoreWriteFailed())
        for attempt in 0..<2 {
            do {
                for account in Set(work.map(\.account)) where job.pins[account] == nil {
                    if let known = s.trust.pins[account] { job.pins[account] = known; continue }
                    let read = try await readPin(of: account, from: store)
                    guard s.live, store.sameLease(s.store) else { return ended() }
                    if read.value != nil { s.trust.pins[account] = read }
                    job.pins[account] = read
                }
            } catch {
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
            guard s.live, store.sameLease(s.store) else {
                guard case .success(let out) = landed else { return ended() }
                return answer(out, job: job)
            }
            guard case .failure(let error) = landed, let moved = error as? TrustPinMoved, attempt == 0 else { break }
            Self.log.error("a stored pin was not the one in memory; read again")
            s.trust.pins[moved.account] = nil
            job.pins[moved.account] = nil
        }
        switch landed {
        case .success(let out): return finish(out, job: job, s)
        case .failure(let error):
            keepRefused(heard.all, job: job, s)
            if error is TrustRecordUnreadable, s.live {
                Self.log.error("settings record unreadable; decisions that need it wait for a sync")
                _ = Self.$bound.withValue(s.key) { Task { await self.syncSettings() } }
            }
            return Decided()
        }
    }

    private func answer(_ out: TrustLanded, job: TrustJob) -> Decided {
        let count = job.work.count(where: { $0.index != nil })
        var decided = Decided(isStored: true, decisions: Array(repeating: nil, count: count), keptItems: Array(repeating: nil, count: count))
        for (work, decision) in zip(job.work, out.decisions) {
            if let index = work.index { decided.decisions[index] = decision }
        }
        return decided
    }

    /// Memory after the commit, before the next turn; then what needs no order is started.
    private func finish(_ out: TrustLanded, job: TrustJob, _ s: AccountSession) -> Decided {
        var decided = answer(out, job: job)
        var settledRows = Set<ID16>()
        var after = [(account: ID16, answer: TrustAnswer)]()
        for (work, decision) in zip(job.work, out.decisions) {
            if let index = work.index {
                let isFinal = decision.map { $0.need == nil } ?? false
                if isFinal, work.event.isQueueRow || work.event.isPersons { settledRows.insert(work.account) }
                if isFinal || !work.event.isPersons {
                    s.trust.drop(work.id)
                } else {
                    // Kept through the fetch it waits for: a session that ends meanwhile passes it on.
                    s.trust.release(work.id)
                    decided.keptItems[index] = work.id
                }
            } else if let decision, let id = work.id {
                if let need = decision.need {
                    decided.keptNeeds.append((id, work.account, need))
                } else {
                    s.trust.drop(id)
                    after.append((work.account, .decided(decision)))
                }
            }
        }
        for account in Set(job.work.map(\.account)) where !s.trust.kept.contains(where: { $0.account == account && !$0.isUnderWay }) {
            guard let hold = s.trust.holds[account] else { continue }
            if hold.isQueueRows, !settledRows.contains(account), out.pins[account]?.value?.state != .changed { continue }
            s.trust.holds[account] = nil
        }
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

    /// The store refused the turn. A person's act stays kept; so does what ended in a hold, and its
    /// pin counts as held meanwhile. The rest comes again with the next fetch.
    private func keepRefused(_ heard: [TrustHeard.Item], job: TrustJob, _ s: AccountSession) {
        var before = job.pins.mapValues(\.value)
        for (i, work) in job.work.enumerated() {
            var holds = false
            if i < heard.count, let decision = heard[i].decision, decision.need == nil {
                if let pin = decision.pin, pin.state == .changed, pin != before[work.account] ?? nil {
                    holds = true
                    s.trust.holds[work.account] = .init(pin: pin, isQueueRows: work.event.isQueueRow)
                }
                before[work.account] = decision.pin
            }
            guard let id = work.id, let k = s.trust.kept.firstIndex(where: { $0.id == id }) else { continue }
            if s.trust.kept[k].first == nil, i < heard.count { s.trust.kept[k].first = heard[i].first }
            guard work.index != nil else { continue }
            if holds || work.event.isPersons {
                s.trust.kept[k].isUnderWay = false
                s.trust.kept[k].event = work.event.asKept
            } else {
                s.trust.kept.remove(at: k)
            }
        }
    }

    /// What follows decisions made for lists or the record, which may happen inside queue
    /// processing: a change taken is followed in line once the queue is done.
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

    /// Tries once more what the store refused, and waits for the decisions under way: before the
    /// account's data is captured (Sign Out, a switch, a recovery; `fetches` false: that waits for
    /// no network), and as the owed writes' retry.
    func settleKeptTrust(fetches: Bool = true) async {
        guard let s = scope else { return }
        // The ones under way first: what they leave refused is tried here too.
        await settleTrustTurns()
        let accounts = Set(s.trust.kept.filter { !$0.isUnderWay }.map(\.account))
        if !accounts.isEmpty { await settleTrust([], retrying: accounts, fetches: fetches) }
    }

    // MARK: In the transaction

    /// What the rule said, for a turn whose transaction then failed.
    fileprivate final class TrustHeard: Sendable {
        struct Item: Sendable {
            var decision: TrustDecision?
            var first: TrustFirst?
        }

        private let list = Mutex<[Item]>([])
        var all: [Item] { list.withLock { $0 } }
        func reset() { list.withLock { $0 = [] } }
        func note(_ decision: TrustDecision?, first: TrustFirst? = nil) { list.withLock { $0.append(Item(decision: decision, first: first)) } }
    }

    private nonisolated static func runTrust(_ job: TrustJob, heard: TrustHeard, in db: Database) throws -> TrustLanded {
        var out = TrustLanded()
        var record: [String: Any]?
        var choices = [SettingsOp]()
        var pins = [ID16: ContactTrust?]()
        var blocked = Set<ID16>()
        // Everything is decided before anything is written: when a write fails, every hold of the
        // turn is known and counts in memory.
        var writes = [(work: TrustJob.Work, before: ContactTrust?, decision: TrustDecision)]()
        var unreadable: TrustRecordUnreadable?
        // Read once for every event of the turn, and only when a row asks.
        func entry(_ account: ID16) throws -> TrustEntry? {
            let known = try record ?? trustRecord(seen: job.seen.value, in: db)
            record = known
            return trustEntry((known["trust"] as? [String: Any])?[account.uuidString])
        }
        for work in job.work {
            let account = work.account
            guard !blocked.contains(account) else {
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
                isOwn: account == job.own, nowMs: job.nowMs, signed: job.signed, entry: { try entry(account) },
                sharesActiveChat: { try sharesActiveChat(account, in: db) }
            )
            var decision: TrustDecision, first: TrustFirst?
            do {
                decision = try TrustRule.decide(pin: before, event: work.event, context: context)
                if job.isLast, work.event.isPersons, let need = decision.need {
                    decision = try TrustRule.decide(pin: before, event: work.event.answered(need, .refused), context: context)
                }
                if work.event.isPersons, decision.need == nil, account != job.own { first = TrustFirst(entry: try entry(account), choice: decision.choice) }
            } catch let error as TrustRecordUnreadable {
                unreadable = error
                blocked.insert(account)
                heard.note(nil)
                out.decisions.append(nil)
                continue
            }
            if job.pins[account]?.isDeleted == true, decision.pin?.deleted == false { decision.pin?.markDeleted() }
            if let first = work.first { decision.choice?.basis = first.entry }
            heard.note(decision, first: first)
            out.decisions.append(decision)
            guard decision.need == nil else {
                if !job.isLast { blocked.insert(account) }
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
        if let unreadable { throw unreadable }
        for (work, before, decision) in writes {
            let account = work.account
            if let pin = decision.pin, pin != before || decision.notice != nil {
                let written = try writePin(pin, before: before, notice: decision.notice, nowMs: job.nowMs, in: db)
                out.noted += written.noted
                out.retriesHistory = out.retriesHistory || written.retriesHistory
                if let bytes = written.bytes { out.pins[account] = TrustCache.Pin(value: pin, bytes: bytes) }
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

    /// The record's `trust` with the changes still pending on top, all read here: the stored record,
    /// or a newer one the store refused.
    nonisolated static func trustRecord(seen: SeenSettings?, in db: Database) throws -> [String: Any] {
        let data = try db.engineValue("settings.record")
        var stored = try data.map { data in
            (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        if let seen, generation((stored ?? nil) ?? [:]) <= seen.generation { stored = .some(settingsJSON(seen.data)) }
        if let stored, stored == nil { throw TrustRecordUnreadable() }
        var record: [String: Any] = [:]
        record["trust"] = (stored ?? nil)?["trust"]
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

    /// Writes a contact's pin: the whole pin as one record (read back as it is), and beside it the
    /// accepted chain, its devices and the key state that the snapshot and the lists read, with the
    /// rows a change leaves in the conversations. `bytes`: the hash of the record as stored; nil
    /// when the pin itself did not change.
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
                case .atQueue(let q): removedAt = Int64(q)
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
            // History records parked for this sender (a device not learned yet, a key change not
            // accepted yet) are tried again once its pin moves (review N7).
            try db.execute(sql: "UPDATE history_wait SET ready = 1 WHERE sender_account = ? AND ready = 0", arguments: [t.accountID.uuidString])
            retry = db.changesCount > 0
        }
        // A change that starts or ends here is a line in every conversation shared with the
        // account ("Ana's identity changed." / "You accepted Ana's new key.").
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
            // Commits that waited on this change wait no longer than any other from now on
            // (review N12): their age counts from the Accept, not from their arrival. Every held
            // change of a conversation that waited on it, whoever made it (one waits behind
            // another), counts from now.
            try db.execute(
                sql: """
                    UPDATE held_commit SET received_at = ? WHERE actor_account = ? OR conversation_server_id IN (
                      SELECT c.server_id FROM conversation c JOIN member m ON m.conversation_id = c.id WHERE m.contact_id = ?)
                    """,
                arguments: [Int64(now), t.accountID.uuidString, contact]
            )
            return (try settleKeyChange(contact: contact, quiet: keyNotice?.quiet ?? false, nowMs: now, in: db), retry, bytes)
        }
        if let keyNotice { return (try noteSettledKeyChange(contact: contact, notice: keyNotice, nowMs: now, in: db), retry, bytes) }
        return ([], retry, bytes)
    }
}
