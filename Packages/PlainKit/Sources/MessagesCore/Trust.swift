import Foundation

/// A contact's key state (protocol §5 "Pinning").
public enum KeyState: String, Sendable { case tofu, verified, changed }

/// When a device's removal takes effect for receiving (protocol §5 "Verification over time").
public enum Removal: Equatable, Sendable {
    /// `removed_at_q`: the queue number of the `device_list` row that removed it.
    case atQueue(UInt64)
    /// Learned out of band: used for sending at once, pending for receiving until the row arrives;
    /// final 30 days after it was learned.
    case pending(learnedAtMs: UInt64)
}

/// How a list reached this device.
public enum ListSource: Equatable, Sendable {
    case queueRow(q: UInt64)
    /// First contact, a 409 or a fetch.
    case outOfBand(nowMs: UInt64)

    var removal: Removal {
        switch self {
        case .queueRow(let q): .atQueue(q)
        case .outOfBand(let now): .pending(learnedAtMs: now)
        }
    }
}

/// Where each list of an offer came from. A `device_list` row gives its queue number to the list it
/// carried and to no other: lists fetched to fill the gap before it, and any after it, are out of
/// band until their own rows come.
struct ListPlaces {
    let source: ListSource
    /// The hash of the list the row carried (the server can show another list at its version); nil
    /// when every list has the one source.
    var row: Bytes32?
    var nowMs: UInt64 = 0

    func callAsFunction(_ list: SignedDeviceList) -> ListSource {
        guard let row, list.listHash != row else { return source }
        return .outOfBand(nowMs: nowMs)
    }
}

/// Signatures checked before a write transaction, by list hash (the hash covers the signature). A
/// list it does not name is checked when it is met: a shorter set only costs time.
public struct CheckedSignatures: Sendable {
    private var passed: Set<Bytes32> = []

    public init(_ lists: some Sequence<SignedDeviceList> = []) { add(lists) }

    public mutating func add(_ lists: some Sequence<SignedDeviceList>) {
        for list in lists where list.isSignedByOwnKey { passed.insert(list.listHash) }
    }

    func callAsFunction(_ list: SignedDeviceList) -> Bool {
        (!passed.isEmpty && passed.contains(list.listHash)) || list.isSignedByOwnKey
    }
}

public enum ListRefusal: Error, Equatable, Sendable {
    case wrongAccount
    case badSignature
    /// A lower version that is not known to be the accepted chain's own list.
    case rollback
    /// The accepted chain's own list at a lower version: the server is behind. The pin stays, and
    /// the account is excluded from sends until it publishes again.
    case serverBehind
    /// Does not extend the accepted chain: the same version with other bytes, or a `prev_hash`
    /// that leads elsewhere. The caller fetches the server's chain from version 1 (`offerServerChain`).
    case fork
    /// Versions between the accepted list and the offered one are missing; fetch the history.
    case missingVersions(after: UInt64)
    case removedDeviceReturned
    case keptDeviceChanged
    case badAddedIn
    /// Signed by a key that was pinned before and replaced: refused forever (§6 rule 4).
    case retiredKey
    case badReplacement
    case badChain
}

public enum ChangePrompt: Equatable, Sendable {
    /// "Ana's identity changed." (another account key).
    case identityChanged
    /// "Ana's devices changed." (the same key, another chain).
    case devicesChanged
}

public enum ListOutcome: Equatable, Sendable {
    /// Already accepted. A `device_list` row for a list learned out of band settles its removals.
    case unchanged
    /// The chain was extended. Friends see "Ana added a device." / "Ana removed a device."
    case accepted(added: [ID16], removed: [ID16])
    /// The contact is now `changed`; nothing is trusted until Accept or Verify.
    case changed(ChangePrompt)
    case refused(ListRefusal)
}

/// The rules one list must meet to follow another (protocol §5 "A newer list", §6).
enum ListSuccession {
    enum Step { case sameKey(added: [ID16], removed: [ID16]), replacement(removed: [ID16]) }

    static func validate(
        _ next: SignedDeviceList, after prev: SignedDeviceList, removedEver: Set<ID16>, everSeen: Set<ID16>,
        earlierKeys: Set<Bytes32>, signed: CheckedSignatures = .init()
    ) -> Result<Step, ListRefusal> {
        let a = prev.list, b = next.list
        guard b.accountID == a.accountID else { return .failure(.wrongAccount) }
        guard b.version == a.version + 1, b.prevHash == prev.listHash else { return .failure(.fork) }
        guard signed(next) else { return .failure(.badSignature) }
        let before = Set(a.devices.map(\.deviceID))
        let after = Set(b.devices.map(\.deviceID))
        guard after.isDisjoint(with: removedEver) else { return .failure(.removedDeviceReturned) }
        let removed = before.subtracting(after).sorted()
        if b.accountKey != a.accountKey {
            // A replacement: a new key, never one this chain had before, and exactly one device
            // with a new device id (device ids never repeat across a replacement).
            guard !earlierKeys.contains(b.accountKey) else { return .failure(.retiredKey) }
            guard b.devices.count == 1, let d = b.devices.first, d.addedIn == b.version, !everSeen.contains(d.deviceID),
                  !before.contains(d.deviceID)
            else { return .failure(.badReplacement) }
            return .success(.replacement(removed: removed))
        }
        var added = [ID16]()
        for d in b.devices {
            if let kept = a.device(d.deviceID) {
                guard kept.deviceKey == d.deviceKey, kept.addedIn == d.addedIn else { return .failure(.keptDeviceChanged) }
            } else {
                // A device id that was in an earlier list and left cannot come back as "new".
                guard d.addedIn == b.version, !everSeen.contains(d.deviceID) else {
                    return .failure(d.addedIn == b.version ? .removedDeviceReturned : .badAddedIn)
                }
                added.append(d.deviceID)
            }
        }
        return .success(.sameKey(added: added, removed: removed))
    }

    /// A whole chain from version 1, link by link, each list under its own key (§5 "Forks").
    static func validateFromFirst(_ chain: [SignedDeviceList], signed: CheckedSignatures = .init()) -> Bool {
        guard let first = chain.first, first.list.version == 1, signed(first) else { return false }
        var removedEver = Set<ID16>(), everSeen = Set(first.list.devices.map(\.deviceID)), keys = Set<Bytes32>()
        for (prev, next) in zip(chain, chain.dropFirst()) {
            switch validate(next, after: prev, removedEver: removedEver, everSeen: everSeen, earlierKeys: keys, signed: signed) {
            case .failure: return false
            case .success(.sameKey(_, let removed)): removedEver.formUnion(removed)
            case .success(.replacement(let removed)):
                removedEver.formUnion(removed)
                keys.insert(prev.list.accountKey)
            }
            everSeen.formUnion(next.list.devices.map(\.deviceID))
        }
        return true
    }
}

/// What a device stores about one account's identity: the pinned key, the accepted chain of
/// lists and every removal (protocol §5, §6). The same value pins this device's own account.
/// Pure: every change is a method that returns what happened; the storage lane persists it.
public struct ContactTrust: Equatable, Sendable {
    public struct Candidate: Equatable, Sendable {
        /// The chain that becomes the accepted one on Accept; its last list is the candidate.
        public let chain: [SignedDeviceList]
        public let source: ListSource
        public let prompt: ChangePrompt
        /// How each list of the candidate chain reached this device, by version: a removal takes
        /// effect at the place in the queue of the row that carried it, also while waiting for Accept.
        public var positions: [UInt64: ListSource] = [:]
        /// The version of the list that made this a candidate: the old chain's devices leave there.
        public var baseVersion: UInt64 = 0
        /// The friend was verified when this change came (the pin's state, which `changed`
        /// replaces): it waits for the person, also across a relaunch ("hold only verified
        /// friends").
        public var wasVerified = false
        /// The pinned key itself was checked when this change came: an Accept of a device change
        /// on that key keeps the mark. `wasVerified` alone can stand for another key of theirs.
        public internal(set) var pinWasVerified = false
        public var head: SignedDeviceList { chain[chain.count - 1] }
    }

    public let accountID: ID16
    public private(set) var pinnedKey: Bytes32
    public private(set) var state: KeyState
    /// The accepted lists from the first one this device saw, ascending and contiguous.
    public private(set) var chain: [SignedDeviceList]
    /// Lists before `chain`, fetched to check old commits (§10 bootstrap): contiguous, ending
    /// just before `chain`, linked to it by `prev_hash`. Never used for envelopes.
    public private(set) var history: [SignedDeviceList]
    public private(set) var removed: [ID16: Removal]
    /// Every device that is or was in an accepted list, with its key.
    public private(set) var knownDevices: [ID16: Bytes32]
    private var historyDevices: [ID16: Bytes32]
    public private(set) var retiredKeys: Set<Bytes32>
    public private(set) var candidate: Candidate?
    /// The server said the account was deleted. Nothing is sealed to it; its messages stay (§10).
    public private(set) var deleted = false

    public var head: SignedDeviceList { chain[chain.count - 1] }

    public enum PinError: Error, Equatable, Sendable { case badSignature, fingerprintMismatch }

    /// First contact: the list verifies with its own key and is pinned as `tofu`. With a Passport
    /// code, a matching key fingerprint pins `verified`; a mismatch refuses the add.
    public init(firstContact list: SignedDeviceList, codeFingerprint: String? = nil) throws {
        try self.init(firstContact: list, codeFingerprint: codeFingerprint, signed: .init())
    }

    init(firstContact list: SignedDeviceList, codeFingerprint: String? = nil, signed: CheckedSignatures) throws {
        guard signed(list) else { throw PinError.badSignature }
        if let codeFingerprint {
            guard SafetyNumber.codeFingerprint(accountKey: list.list.accountKey) == codeFingerprint else {
                throw PinError.fingerprintMismatch
            }
        }
        accountID = list.list.accountID
        pinnedKey = list.list.accountKey
        state = codeFingerprint == nil ? .tofu : .verified
        chain = [list]
        history = []
        removed = [:]
        knownDevices = Dictionary(uniqueKeysWithValues: list.list.devices.map { ($0.deviceID, $0.deviceKey) })
        historyDevices = [:]
        retiredKeys = []
        candidate = nil
    }

    /// A safety number comparison or a code scan that matched the pinned key.
    public mutating func markVerified() {
        if state == .tofu { state = .verified }
    }

    public mutating func markDeleted() { deleted = true }

    /// A pin rebuilt from storage whose identity change was never accepted: it stays `changed`
    /// (nothing from the account is trusted) until a list is offered and accepted again.
    public mutating func holdAsChanged() { state = .changed }

    private func held(version: UInt64) -> SignedDeviceList? {
        chain.first { $0.list.version == version } ?? history.first { $0.list.version == version }
    }

    private var everSeen: Set<ID16> { Set(knownDevices.keys).union(historyDevices.keys) }

    // MARK: lists

    /// A list from a `device_list` row, a 409 or a fetch, with any lists between the accepted one
    /// and it. Ascending by version; lists this device already holds may be included.
    public mutating func offer(_ lists: [SignedDeviceList], source: ListSource) -> ListOutcome {
        offer(lists, places: ListPlaces(source: source))
    }

    mutating func offer(_ lists: [SignedDeviceList], places: ListPlaces, signed: CheckedSignatures = .init()) -> ListOutcome {
        guard let target = lists.max(by: { $0.list.version < $1.list.version }) else { return .unchanged }
        guard lists.allSatisfy({ $0.list.accountID == accountID }) else { return .refused(.wrongAccount) }
        let base = candidate?.chain ?? chain
        let baseHead = base[base.count - 1]

        // The row of an accepted list gives its removals their place, whatever waits meanwhile: a
        // chain that left the accepted one too, whose own removals are settled in `accept`.
        if case .queueRow(let q) = places(target), (history + chain).contains(where: { $0.listHash == target.listHash }) {
            settleRemovals(of: target, at: q)
            return .unchanged
        }
        if target.list.version <= baseHead.list.version {
            let mine = base.first { $0.list.version == target.list.version } ?? held(version: target.list.version)
            guard let mine else { return .refused(.rollback) }
            guard mine.listHash == target.listHash else { return .refused(.fork) }
            let source = places(target)
            if case .queueRow = source {
                // The row of a candidate list first learned out of band gives it its queue position,
                // unless an earlier one is known for what it drops (`earlierPlaces`, `keepPlaces`).
                if case .queueRow(let new) = source, case .queueRow(let known)? = candidate?.positions[target.list.version], known < new { return .unchanged }
                candidate?.positions[target.list.version] = source
                return .unchanged
            }
            return target.list.version == baseHead.list.version ? .unchanged : .refused(.serverBehind)
        }

        // Every version from the accepted one up to the offered one.
        var extension_ = [SignedDeviceList]()
        var version = baseHead.list.version + 1
        while version <= target.list.version {
            guard let next = lists.first(where: { $0.list.version == version }) else {
                return .refused(.missingVersions(after: baseHead.list.version))
            }
            extension_.append(next)
            version += 1
        }

        var prev = baseHead
        var removedEver = Set(removed.keys)
        var seen = everSeen.union(base.flatMap { $0.list.devices.map(\.deviceID) })
        var earlierKeys = retiredKeys.union(history.map(\.list.accountKey)).union(base.map(\.list.accountKey))
        var added = [ID16](), left = [(device: ID16, removal: Removal)](), replaced = false
        for next in extension_ {
            if retiredKeys.contains(next.list.accountKey) { return .refused(.retiredKey) }
            earlierKeys.remove(prev.list.accountKey)
            switch ListSuccession.validate(next, after: prev, removedEver: removedEver, everSeen: seen, earlierKeys: earlierKeys, signed: signed) {
            case .failure(let refusal): return .refused(refusal)
            case .success(.sameKey(let a, let r)):
                added += a
                left += r.map { ($0, places(next).removal) }
                removedEver.formUnion(r)
            case .success(.replacement(let r)):
                replaced = true
                left += r.map { ($0, places(next).removal) }
                removedEver.formUnion(r)
            }
            earlierKeys.insert(prev.list.accountKey)
            seen.formUnion(next.list.devices.map(\.deviceID))
            prev = next
        }

        if replaced || candidate != nil {
            // A different account key never replaces the pin by itself (§6 rule 1). While a
            // candidate waits, lists that extend it extend the candidate, not the pin.
            let prompt = candidate?.prompt ?? .identityChanged
            var positions = candidate?.positions ?? [:]
            for next in extension_ { positions[next.list.version] = places(next) }
            candidate = Candidate(
                chain: base + extension_, source: candidate?.source ?? places(extension_[0]), prompt: replaced ? .identityChanged : prompt,
                positions: positions, baseVersion: candidate?.baseVersion ?? extension_[0].list.version,
                wasVerified: candidate?.wasVerified ?? (state == .verified),
                pinWasVerified: candidate?.pinWasVerified ?? (state == .verified)
            )
            state = .changed
            return .changed(candidate!.prompt)
        }

        chain += extension_
        for next in extension_ {
            for d in next.list.devices { knownDevices[d.deviceID] = d.deviceKey }
        }
        for d in left { setRemoved(d.device, d.removal) }
        // A device added and removed inside the offered lists was never usable here.
        let gone = left.map(\.device), goneSet = Set(gone)
        return .accepted(added: added.filter { !goneSet.contains($0) }, removed: gone)
    }

    private mutating func setRemoved(_ device: ID16, _ removal: Removal) {
        switch (removed[device], removal) {
        case (nil, _), (.pending, .atQueue): removed[device] = removal
        default: break  // a queue position, once known, never changes; a pending one keeps its time
        }
    }

    /// The `device_list` row for a list already accepted out of band: its removals get their place
    /// in the queue.
    private mutating func settleRemovals(of list: SignedDeviceList, at q: UInt64) {
        guard list.list.version > 1, let before = held(version: list.list.version - 1) else { return }
        let after = Set(list.list.devices.map(\.deviceID))
        for d in before.list.devices where !after.contains(d.deviceID) {
            if case .pending = removed[d.deviceID] { removed[d.deviceID] = .atQueue(q) }
        }
    }

    /// After a fork: the server's current chain, fetched from version 1 (§5 "Forks"). A chain that
    /// verifies link by link and leaves the accepted chain moves the contact to `changed` with its
    /// head as the candidate. It never changes the pin by itself.
    public mutating func offerServerChain(_ full: [SignedDeviceList], source: ListSource) -> ListOutcome {
        offerServerChain(full, places: ListPlaces(source: source))
    }

    mutating func offerServerChain(_ full: [SignedDeviceList], places: ListPlaces, signed: CheckedSignatures = .init()) -> ListOutcome {
        guard let serverHead = full.last, full.allSatisfy({ $0.list.accountID == accountID }) else {
            return .refused(.wrongAccount)
        }
        guard ListSuccession.validateFromFirst(full, signed: signed) else { return .refused(.badChain) }
        if retiredKeys.contains(serverHead.list.accountKey) { return .refused(.retiredKey) }
        var compared = false
        var diverges = false
        for list in full {
            guard let mine = held(version: list.list.version) else { continue }
            compared = true
            if mine.listHash != list.listHash {
                diverges = true
                break
            }
        }
        // Nothing to compare: the server's head is below the first list this device holds.
        guard compared else { return .refused(.rollback) }
        if !diverges {
            // The same chain: an extension, the same head, or a server that is behind.
            return offer(full.filter { $0.list.version > head.list.version }.isEmpty ? [serverHead] : full, places: places, signed: signed)
        }
        return hold(fork: full, places: places)
    }

    /// The server's chain left the accepted one, or the candidate that waits: its head waits now.
    /// `full` was checked link by link (`offerServerChain`).
    mutating func hold(fork full: [SignedDeviceList], places: ListPlaces) -> ListOutcome {
        let serverHead = full[full.count - 1], source = places(serverHead)
        // "The head MUST NOT hold a device id the accepted chain removed; else it is refused."
        guard Set(serverHead.list.devices.map(\.deviceID)).isDisjoint(with: removed.keys) else {
            return .refused(.removedDeviceReturned)
        }
        let prompt: ChangePrompt = serverHead.list.accountKey == pinnedKey ? .devicesChanged : .identityChanged
        var positions = [serverHead.list.version: source]
        // The list a row carried keeps that row's place, also when the server's chain goes on past it.
        for list in full { if case .queueRow = places(list), places.row == list.listHash { positions[list.list.version] = places(list) } }
        for (version, place) in earlierPlaces(in: full, now: source, rows: positions) { positions[version] = place }
        candidate = Candidate(
            chain: full, source: source, prompt: prompt, positions: positions, baseVersion: serverHead.list.version,
            wasVerified: (candidate?.wasVerified ?? false) || state == .verified,
            pinWasVerified: (candidate?.pinWasVerified ?? false) || state == .verified
        )
        state = .changed
        return .changed(prompt)
    }

    /// A fork takes the place of a change that waits. The devices both of them drop keep the place
    /// the first one gave them: that may be all this phone still knows of when they left. By the
    /// version of the fork's list that drops them, and of its head for those none of its lists held.
    private func earlierPlaces(in fork: [SignedDeviceList], now source: ListSource, rows: [UInt64: ListSource]) -> [UInt64: ListSource] {
        guard candidate != nil, let last = fork.last else { return [:] }
        var taken = self
        taken.accept(verified: false)
        let left = Set(last.list.devices.map(\.deviceID))
        let known = taken.removed.filter { removed[$0.key] == nil && !left.contains($0.key) }
        guard !known.isEmpty else { return [:] }
        var places = [UInt64: ListSource]()
        func note(_ removals: [Removal], at version: UInt64) {
            guard !removals.isEmpty else { return }
            places[version] = Self.strictest(removals + [(rows[version] ?? source).removal])
        }
        for (before, list) in zip(fork, fork.dropFirst()) {
            let stays = Set(list.list.devices.map(\.deviceID))
            note(before.list.devices.compactMap { stays.contains($0.deviceID) ? nil : known[$0.deviceID] }, at: list.list.version)
        }
        note(Array(known.values), at: last.list.version)
        return places
    }

    /// One place for removals that a list can only give one: never later than any of them. A place in
    /// the queue and a time do not compare (a time is final for every place after 30 days), so
    /// together they are the start of the queue.
    private static func strictest(_ removals: [Removal]) -> ListSource? {
        let rows = removals.compactMap { if case .atQueue(let q) = $0 { q } else { nil } }
        let times = removals.compactMap { if case .pending(let at) = $0 { at } else { nil } }
        guard let row = rows.min() else { return times.min().map { .outOfBand(nowMs: $0) } }
        return .queueRow(q: times.isEmpty ? row : 0)
    }

    /// Accept (or Verify, after a code comparison): the candidate becomes the pin. Every device of
    /// the old chain that the new head lacks is removed, at the queue number of the row that
    /// carried the candidate, or pending if it came out of band (§6 rule 3). Device ids removed in
    /// either chain stay refused.
    public mutating func accept(verified: Bool) {
        guard let candidate else { return }
        let known = removed
        let newHead = candidate.head
        let kept = Set(newHead.list.devices.map(\.deviceID))
        let oldDevices = Set(knownDevices.keys)
        let oldHead = head
        // The candidate continues the accepted chain (a replacement), or replaces it (a fork).
        let continues = candidate.chain.count > chain.count && candidate.chain[chain.count - 1].listHash == oldHead.listHash
            && candidate.chain[0].listHash == chain[0].listHash
        let accepted = chain.count
        if newHead.list.accountKey != pinnedKey { retiredKeys.insert(pinnedKey) }
        for key in Set(candidate.chain.map(\.list.accountKey)) where key != newHead.list.accountKey {
            retiredKeys.insert(key)
        }
        // Lists before the candidate chain's first one stay as history only when it continues them.
        if candidate.chain[0].list.version == 1 { history = []; historyDevices = [:] }
        chain = candidate.chain
        pinnedKey = newHead.list.accountKey
        for list in candidate.chain {
            for d in list.list.devices where knownDevices[d.deviceID] == nil || kept.contains(d.deviceID) {
                knownDevices[d.deviceID] = d.deviceKey
            }
        }
        // Each device leaves at the position of the list that dropped it: the row that carried
        // that list, or pending when it was only learned out of band. For a chain that replaces
        // the accepted one (a fork), only lists that arrived after it became the candidate have a
        // position of their own.
        var prev = continues ? oldHead : candidate.chain[0]
        for list in candidate.chain.dropFirst(continues ? accepted : 1) {
            let after = Set(list.list.devices.map(\.deviceID))
            if let position = candidate.positions[list.list.version] ?? (continues ? candidate.source : nil),
               continues || list.list.version > candidate.baseVersion
            {
                for d in prev.list.devices where !after.contains(d.deviceID) { setRemoved(d.deviceID, position.removal) }
            }
            prev = list
        }
        // Everything else the new head lacks (the old chain's devices, after a fork) left where
        // the candidate itself arrived. A removal already recorded keeps its own position.
        let basePosition = (candidate.positions[candidate.baseVersion] ?? candidate.source).removal
        for d in oldDevices.union(candidate.chain.flatMap { $0.list.devices.map(\.deviceID) })
        where !kept.contains(d) && removed[d] == nil {
            removed[d] = basePosition
        }
        // A fork's own lists whose rows came while it waited: what each dropped left there.
        for list in chain {
            guard case .queueRow(let q) = candidate.positions[list.list.version] else { continue }
            settleRemovals(of: list, at: q)
            // The fork's head came later than the place known for this list: never that late.
            guard !continues, let before = chain.first(where: { $0.list.version == list.list.version - 1 }) else { continue }
            for d in before.list.devices where known[d.deviceID] == nil && !list.list.devices.contains(where: { $0.deviceID == d.deviceID }) {
                if case .atQueue(let late)? = removed[d.deviceID], q < late { removed[d.deviceID] = .atQueue(q) }
            }
        }
        state = verified ? .verified : .tofu
        self.candidate = nil
    }

    /// The account verified `key` for this contact (its settings record, protocol §9B), and this
    /// pin holds a later key nobody on the account accepted: a new phone's first contact, or a
    /// list taken before the verified mark reached this device (review N13). The pin goes back to
    /// the last list `key` signed, with the lists before it as history, and what follows waits as
    /// the candidate, exactly as if it had just arrived (§6 rule 1). `full` is a contiguous run
    /// of the contact's lists, each linked to the one before. Nil when `key` signed none of them
    /// but the last.
    public static func held(at key: Bytes32, chain full: [SignedDeviceList], source: ListSource) -> ContactTrust? {
        held(at: key, chain: full, source: source, signed: .init())
    }

    static func held(at key: Bytes32, chain full: [SignedDeviceList], source: ListSource, signed: CheckedSignatures) -> ContactTrust? {
        guard let i = full.lastIndex(where: { $0.list.accountKey == key }), i < full.count - 1,
              zip(full, full.dropFirst()).allSatisfy({ $1.list.version == $0.list.version + 1 && $1.list.prevHash == $0.listHash }),
              var t = try? ContactTrust(firstContact: full[i], signed: signed)
        else { return nil }
        if i > 0 { _ = t.addHistory(Array(full[..<i]), signed: signed) }
        guard case .changed = t.offer(Array(full[(i + 1)...]), places: ListPlaces(source: source), signed: signed) else { return nil }
        t.candidate?.wasVerified = true
        t.candidate?.pinWasVerified = true
        return t
    }

    /// The removals `pin` knows keep their place when the pin goes back to an earlier key: their
    /// rows are done and never come again.
    mutating func keepPlaces(of pin: ContactTrust) {
        guard let waiting = candidate?.chain else { return }
        // A device the list held again still has: it leaves with the list that dropped it. Two that
        // one list dropped at different places both leave at the earlier one, never later than known.
        let live = Set(head.list.devices.map(\.deviceID))
        for (before, list) in zip(waiting, waiting.dropFirst()) {
            let left = Set(list.list.devices.map(\.deviceID))
            let places = before.list.devices.compactMap { live.contains($0.deviceID) && !left.contains($0.deviceID) ? pin.removed[$0.deviceID] : nil }
            if let place = Self.strictest(places) { candidate?.positions[list.list.version] = place }
        }
        // Every other device is gone already, and keeps its own.
        for (device, removal) in pin.removed where !live.contains(device) {
            removed[device] = removal
            if knownDevices[device] == nil { knownDevices[device] = pin.knownDevices[device] }
        }
    }

    /// A chain the server showed (`GET .../devices/history`) that may be read at all: this
    /// account's lists from version 1, each linked to the one before and signed by its own key
    /// (§5 "Forks"). Anything else is no chain.
    public static func verifiesFromFirst(_ full: [SignedDeviceList], account: ID16) -> Bool {
        verifiesFromFirst(full, account: account, signed: .init())
    }

    static func verifiesFromFirst(_ full: [SignedDeviceList], account: ID16, signed: CheckedSignatures) -> Bool {
        full.allSatisfy { $0.list.accountID == account } && ListSuccession.validateFromFirst(full, signed: signed)
    }

    /// Held for review (`holdForReview`): the pin itself is the question. Its devices are not
    /// trusted for anything new, a conversation's bootstrap included.
    public var isHeldForReview: Bool { candidate.map { $0.head.listHash == head.listHash } ?? false }

    /// The key of a device for a conversation's bootstrap: any list of the accepted chain, but
    /// nothing from a pin held for review (its key is the one waiting for the person).
    public func bootstrapDeviceKey(_ device: ID16) -> Bytes32? { isHeldForReview ? nil : historicalDeviceKey(device) }

    /// The account verified a key that none of this contact's lists holds: the whole accepted
    /// chain waits as the candidate, for the user to accept or check (review N13). Nothing from
    /// the account is trusted meanwhile.
    public mutating func holdForReview(source: ListSource) {
        guard candidate == nil else { return }
        candidate = Candidate(
            chain: chain, source: source, prompt: .identityChanged, positions: [:], baseVersion: head.list.version, wasVerified: true,
            pinWasVerified: state == .verified
        )
        state = .changed
    }

    /// What the hold remembers, when more than the pin's own state says it (the account's record).
    mutating func noteHold(friendChecked: Bool, pinChecked: Bool) {
        if friendChecked { candidate?.wasVerified = true }
        if pinChecked { candidate?.pinWasVerified = true }
    }

    /// The change that waits keeps asking about the key itself (`holdForReview`).
    mutating func keepAskingAboutTheKey() {
        guard let c = candidate, c.prompt != .identityChanged else { return }
        candidate = Candidate(
            chain: c.chain, source: c.source, prompt: .identityChanged, positions: c.positions, baseVersion: c.baseVersion,
            wasVerified: c.wasVerified, pinWasVerified: c.pinWasVerified
        )
    }

    /// Own account only: at enrollment, a server chain that verifies under this account's own key
    /// but is behind or forked from this device's chain is adopted without a prompt (§5).
    public mutating func adoptOwnChain(_ full: [SignedDeviceList]) -> Bool {
        guard let serverHead = full.last, serverHead.list.accountID == accountID, serverHead.list.accountKey == pinnedKey,
              ListSuccession.validateFromFirst(full)
        else { return false }
        let kept = Set(serverHead.list.devices.map(\.deviceID))
        // Devices this device's chain removed stay removed, whatever the server's chain holds;
        // the enrollment list removes them again (`DeviceListBuilder.enrollment`).
        for d in knownDevices.keys where !kept.contains(d) { setRemoved(d, .pending(learnedAtMs: 0)) }
        chain = full
        history = []
        historyDevices = [:]
        for list in full {
            for d in list.list.devices where knownDevices[d.deviceID] == nil { knownDevices[d.deviceID] = d.deviceKey }
        }
        candidate = nil
        if state == .changed { state = .tofu }
        return true
    }

    /// Earlier lists of this account, for checking old commits. They must walk back from the first
    /// held list by `prev_hash`, each signed by its own key (lists under an earlier key count,
    /// because the chain links them).
    public mutating func addHistory(_ lists: [SignedDeviceList]) -> Bool { addHistory(lists, signed: .init()) }

    mutating func addHistory(_ lists: [SignedDeviceList], signed: CheckedSignatures) -> Bool {
        var earliest = history.first ?? chain[0]
        var accepted = [SignedDeviceList]()
        for list in lists.sorted(by: { $0.list.version > $1.list.version }) {
            if list.list.version >= earliest.list.version { continue }
            guard list.list.accountID == accountID, list.list.version == earliest.list.version - 1,
                  list.listHash == earliest.list.prevHash, signed(list)
            else { return false }
            accepted.append(list)
            earliest = list
        }
        history = accepted.reversed() + history
        for list in accepted {
            for d in list.list.devices { historyDevices[d.deviceID] = d.deviceKey }
        }
        return true
    }

    // MARK: lookups

    private func isRemoved(_ device: ID16, atQueue q: UInt64, nowMs: UInt64) -> Bool {
        switch removed[device] {
        case nil: false
        case .atQueue(let r): r <= q
        case .pending(let learned): nowMs >= learned && nowMs - learned >= MessagesRules.pendingRemovalFinalMs
        }
    }

    /// Opening step 5. `queue` nil is an envelope that did not come from the queue (the NSE's, a
    /// `resend`'s original): only the current accepted list counts.
    public func senderDevice(_ device: ID16, queue: UInt64?, nowMs: UInt64) -> SenderDeviceLookup {
        if state == .changed {
            guard let key = candidate?.head.list.device(device)?.deviceKey else { return .unknown }
            return .candidate(key)
        }
        guard let queue else {
            guard let key = head.list.device(device)?.deviceKey else { return .unknown }
            return .trusted(key)
        }
        guard let key = knownDevices[device], !isRemoved(device, atQueue: queue, nowMs: nowMs) else { return .unknown }
        return .trusted(key)
    }

    /// The key that signed a `commit` row at queue number `q`: the same rule as envelopes. Nil
    /// while the contact is `changed`: a commit is never checked against an identity the user has
    /// not accepted, so the row waits.
    public func commitActorKey(_ device: ID16, queue: UInt64, nowMs: UInt64) -> Bytes32? {
        guard state != .changed, case .trusted(let key) = senderDevice(device, queue: queue, nowMs: nowMs) else { return nil }
        return key
    }

    /// The key of a device in any list of this account's chain, for a conversation's bootstrap
    /// only: its commits are the conversation's past, signed when their devices were current
    /// (protocol §10 rule 1).
    public func historicalDeviceKey(_ device: ID16) -> Bytes32? { knownDevices[device] ?? historyDevices[device] }

    /// The key of a device in the current accepted list, for commits fetched outside the queue
    /// that move a chain this device already holds (a 409 `membership_stale`, a gap, review N14).
    /// Such a commit has no place in the queue to judge a removal at, so a device that left the
    /// list (revoked, maybe stolen) never signs one, and nothing is taken from an identity change
    /// the user has not accepted: nil while `changed`.
    public func currentDeviceKey(_ device: ID16) -> Bytes32? {
        state == .changed ? nil : head.list.device(device)?.deviceKey
    }

    /// Whether a device was ever in one of this account's lists this device holds (accepted,
    /// earlier, or the waiting candidate): a commit it signed is not a stranger's.
    public func knowsDevice(_ device: ID16) -> Bool {
        knownDevices[device] != nil || historyDevices[device] != nil || candidate?.chain.contains { $0.list.device(device) != nil } == true
    }

    /// The devices to seal to: the current accepted list. Nil when nothing may be sent (`changed`,
    /// or a deleted account).
    public var sendDevices: [DeviceList.Entry]? { state == .changed || deleted ? nil : head.list.devices }
}

// MARK: - The stored pin

/// What a stored pin failed on: the record is not one this code wrote, or it does not agree
/// with itself. The caller falls back to the stored chain.
public enum TrustRecordError: Error, Equatable, Sendable { case malformed }

extension ContactTrust {
    private struct ListRecord: Codable {
        var dl: Data
        var sig: Data
    }

    /// A `ListSource` and a `Removal` share the same two shapes: a queue number, or a time.
    private struct PlaceRecord: Codable {
        var q: UInt64?
        var at: UInt64?
    }

    private struct CandidateRecord: Codable {
        var chain: [ListRecord]
        var source: PlaceRecord
        var prompt: String
        var positions: [String: PlaceRecord]
        var baseVersion: UInt64
        /// Absent in records written before 2026-12-06: not known to have been verified.
        var verified: Bool?
        /// Absent in records written before 2026-12-22: not known that the pinned key was checked.
        var pinVerified: Bool?
    }

    private struct Record: Codable {
        var v: Int
        var account: String
        var pinnedKey: Data
        var state: String
        var chain: [ListRecord]
        var history: [ListRecord]
        var removed: [String: PlaceRecord]
        var known: [String: Data]
        var historyDevices: [String: Data]
        var retired: [Data]
        var candidate: CandidateRecord?
        var deleted: Bool
    }

    private static let recordVersion = 1

    /// The whole pin as this device stores it (`contact.trust_record`, docs/decisions.md "Messages
    /// trust: the stored pin"): the accepted chain, the key state, every removal with its place in
    /// the queue, the retired keys and the candidate. A relaunch reads it back as it was; nothing is
    /// replayed through `offer`, so an accepted replacement stays accepted.
    public func record() -> Data {
        func list(_ l: SignedDeviceList) -> ListRecord { ListRecord(dl: l.dl, sig: l.sig) }
        func place(_ s: ListSource) -> PlaceRecord {
            switch s {
            case .queueRow(let q): PlaceRecord(q: q)
            case .outOfBand(let now): PlaceRecord(at: now)
            }
        }
        let record = Record(
            v: Self.recordVersion, account: accountID.uuidString, pinnedKey: pinnedKey.raw, state: state.rawValue,
            chain: chain.map(list), history: history.map(list),
            removed: Dictionary(uniqueKeysWithValues: removed.map { device, removal in
                switch removal {
                case .atQueue(let q): (device.uuidString, PlaceRecord(q: q))
                case .pending(let at): (device.uuidString, PlaceRecord(at: at))
                }
            }),
            known: Dictionary(uniqueKeysWithValues: knownDevices.map { ($0.key.uuidString, $0.value.raw) }),
            historyDevices: Dictionary(uniqueKeysWithValues: historyDevices.map { ($0.key.uuidString, $0.value.raw) }),
            retired: retiredKeys.map(\.raw).sorted { $0.lexicographicallyPrecedes($1) },
            candidate: candidate.map { c in
                CandidateRecord(
                    chain: c.chain.map(list), source: place(c.source), prompt: c.prompt == .identityChanged ? "identity" : "devices",
                    positions: Dictionary(uniqueKeysWithValues: c.positions.map { (String($0.key), place($0.value)) }),
                    baseVersion: c.baseVersion, verified: c.wasVerified ? true : nil, pinVerified: c.pinWasVerified ? true : nil
                )
            },
            deleted: deleted
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(record)) ?? Data()
    }

    /// A pin read back from `record()`. Every list must parse and verify under its own key, each
    /// chain must link version by version, and the pinned key must be the accepted head's.
    public init(record data: Data) throws {
        guard let r = try? JSONDecoder().decode(Record.self, from: data), r.v == Self.recordVersion,
              let account = ID16(uuidString: r.account), let pinned = Bytes32(r.pinnedKey), let state = KeyState(rawValue: r.state)
        else { throw TrustRecordError.malformed }
        func lists(_ records: [ListRecord]) throws -> [SignedDeviceList] {
            let out = try records.map { try SignedDeviceList(dl: $0.dl, sig: $0.sig) }
            guard out.allSatisfy({ $0.list.accountID == account && $0.isSignedByOwnKey }) else { throw TrustRecordError.malformed }
            for (a, b) in zip(out, out.dropFirst()) where b.list.version != a.list.version + 1 || b.list.prevHash != a.listHash {
                throw TrustRecordError.malformed
            }
            return out
        }
        func place(_ p: PlaceRecord) throws -> ListSource {
            if let q = p.q { return .queueRow(q: q) }
            if let at = p.at { return .outOfBand(nowMs: at) }
            throw TrustRecordError.malformed
        }
        func devices(_ map: [String: Data]) throws -> [ID16: Bytes32] {
            var out = [ID16: Bytes32]()
            for (k, v) in map {
                guard let d = ID16(uuidString: k), let key = Bytes32(v) else { throw TrustRecordError.malformed }
                out[d] = key
            }
            return out
        }
        let chain = try lists(r.chain)
        guard let head = chain.last, head.list.accountKey == pinned else { throw TrustRecordError.malformed }
        let history = try lists(r.history)
        if let last = history.last, last.list.version + 1 != chain[0].list.version || chain[0].list.prevHash != last.listHash {
            throw TrustRecordError.malformed
        }
        var removed = [ID16: Removal]()
        for (k, p) in r.removed {
            guard let d = ID16(uuidString: k) else { throw TrustRecordError.malformed }
            removed[d] = try place(p).removal
        }
        var retired = Set<Bytes32>()
        for raw in r.retired {
            guard let key = Bytes32(raw) else { throw TrustRecordError.malformed }
            retired.insert(key)
        }
        var candidate: Candidate?
        if let c = r.candidate {
            let candidateChain = try lists(c.chain)
            guard !candidateChain.isEmpty, c.prompt == "identity" || c.prompt == "devices" else { throw TrustRecordError.malformed }
            var positions = [UInt64: ListSource]()
            for (k, p) in c.positions {
                guard let version = UInt64(k) else { throw TrustRecordError.malformed }
                positions[version] = try place(p)
            }
            candidate = Candidate(
                chain: candidateChain, source: try place(c.source), prompt: c.prompt == "identity" ? .identityChanged : .devicesChanged,
                positions: positions, baseVersion: c.baseVersion, wasVerified: c.verified ?? false, pinWasVerified: c.pinVerified ?? false
            )
        }
        // A candidate is what `changed` waits on; a `changed` pin without one is held as changed.
        guard candidate == nil || state == .changed else { throw TrustRecordError.malformed }
        accountID = account
        pinnedKey = pinned
        self.state = state
        self.chain = chain
        self.history = history
        self.removed = removed
        knownDevices = try devices(r.known)
        historyDevices = try devices(r.historyDevices)
        retiredKeys = retired
        self.candidate = candidate
        deleted = r.deleted
        // What the signed lists say, the record must agree with: a device's key is the one its
        // lists give it; a device the head holds is not removed; every earlier key of the
        // accepted chain is retired. (The rest, such as a removal's place, is this device's own
        // record; the database is not a party a pin defends against.)
        // The candidate is checked on its own: a fork may give a device id another key.
        for list in history + chain {
            for d in list.list.devices {
                if let key = knownDevices[d.deviceID] ?? historyDevices[d.deviceID], key != d.deviceKey { throw TrustRecordError.malformed }
            }
        }
        for list in chain { for d in list.list.devices where knownDevices[d.deviceID] == nil { knownDevices[d.deviceID] = d.deviceKey } }
        let live = Set(head.list.devices.map(\.deviceID))
        for d in live where removed[d] != nil { throw TrustRecordError.malformed }
        let earlier = Set(chain.map(\.list.accountKey)).subtracting([pinnedKey])
        guard !retiredKeys.contains(pinnedKey), earlier.isSubset(of: retiredKeys) else { throw TrustRecordError.malformed }
    }

    /// A pin stored before `trust_record` existed: the stored chain is the accepted one as it
    /// stands. It is never replayed through `offer`, which would turn an accepted replacement back
    /// into a candidate. Devices the stored rows mark removed, and devices the chain dropped, count
    /// as removed from now on (their place in the queue was not stored).
    public init(storedChain chain: [SignedDeviceList], state: KeyState, removed: Set<ID16>) throws {
        guard let first = chain.first, first.isSignedByOwnKey else { throw TrustRecordError.malformed }
        for (a, b) in zip(chain, chain.dropFirst())
        where b.list.accountID != a.list.accountID || b.list.version != a.list.version + 1 || b.list.prevHash != a.listHash
            || !b.isSignedByOwnKey
        {
            throw TrustRecordError.malformed
        }
        try self.init(firstContact: first)
        self.chain = chain
        pinnedKey = head.list.accountKey
        retiredKeys = Set(chain.map(\.list.accountKey)).subtracting([pinnedKey])
        for list in chain { for d in list.list.devices { knownDevices[d.deviceID] = d.deviceKey } }
        let live = Set(head.list.devices.map(\.deviceID))
        for d in knownDevices.keys where !live.contains(d) || removed.contains(d) { self.removed[d] = .pending(learnedAtMs: 0) }
        self.state = state
    }
}

extension ContactTrust {
    /// A pin as the trust snapshot holds it (protocol §14): the accepted head alone, and the ids
    /// of the devices that left. The lists those devices were in are not in the snapshot, so
    /// every id given counts as removed whether or not a list here names it: a later list that
    /// brings one back is refused (`removedDeviceReturned`), as the app's full pin refuses it.
    public init(snapshotHead head: SignedDeviceList, state: KeyState, removed: Set<ID16>) throws {
        guard removed.isDisjoint(with: head.list.devices.map(\.deviceID)) else { throw TrustRecordError.malformed }
        try self.init(storedChain: [head], state: state, removed: removed)
        for device in removed where self.removed[device] == nil { self.removed[device] = .pending(learnedAtMs: 0) }
    }
}

public enum DeviceListBuildError: Error, Equatable, Sendable {
    /// More than 5: the user picks a device to replace (§5 "Adding a device").
    case tooManyDevices([ID16])
    case deviceIDReused
    case unknownDevice
    case wouldBeEmpty
}

/// The lists a device signs for its own account (protocol §5, §6). Each is `version + 1` on the
/// list given, never on a list that lost the compare-and-set: after a 409 the caller builds again
/// on the server's current list.
public enum DeviceListBuilder {
    public typealias NewDevice = (id: ID16, key: Bytes32)

    public static func first(account: ID16, accountKey: Bytes32, device: NewDevice, nowMs: UInt64) throws -> DeviceList {
        try DeviceList(
            accountID: account, accountKey: accountKey, version: 1, prevHash: .zero, issuedAt: nowMs,
            devices: [.init(deviceID: device.id, deviceKey: device.key, addedIn: 1)]
        )
    }

    /// One version may add devices and remove others.
    public static func next(
        after head: SignedDeviceList, adding: [NewDevice] = [], removing: Set<ID16> = [], everRemoved: Set<ID16> = [],
        nowMs: UInt64
    ) throws -> DeviceList {
        let version = head.list.version + 1
        guard removing.allSatisfy({ head.list.device($0) != nil }) else { throw DeviceListBuildError.unknownDevice }
        var devices = head.list.devices.filter { !removing.contains($0.deviceID) }
        for d in adding {
            guard head.list.device(d.id) == nil, !everRemoved.contains(d.id) else { throw DeviceListBuildError.deviceIDReused }
            devices.append(.init(deviceID: d.id, deviceKey: d.key, addedIn: version))
        }
        guard !devices.isEmpty else { throw DeviceListBuildError.wouldBeEmpty }
        guard devices.count <= MessagesRules.maxDevicesPerAccount else {
            throw DeviceListBuildError.tooManyDevices(devices.map(\.deviceID).sorted())
        }
        return try DeviceList(
            accountID: head.list.accountID, accountKey: head.list.accountKey, version: version, prevHash: head.listHash,
            issuedAt: nowMs, devices: devices
        )
    }

    /// The enrollment list of a new or returning device (§5 "Returning"): it adds the new device,
    /// removes the phone's previous device id when the server's list holds it, and removes every
    /// device id that the phone's own chain removed and the server's list holds again. At the cap,
    /// `replacing` is the device the user picked.
    public static func enrollment(
        serverHead: SignedDeviceList, newDevice: NewDevice, previousDevice: ID16?, ownRemoved: Set<ID16>,
        replacing: ID16? = nil, nowMs: UInt64
    ) throws -> DeviceList {
        var removing = ownRemoved.filter { serverHead.list.device($0) != nil }
        if let previousDevice, serverHead.list.device(previousDevice) != nil { removing.insert(previousDevice) }
        if let replacing { removing.insert(replacing) }
        return try next(after: serverHead, adding: [newDevice], removing: removing, everRemoved: ownRemoved, nowMs: nowMs)
    }

    /// Replacing the account key (§6): `version + 1` chained to the last old list, signed by the
    /// new key, with one device that has a new device id and device key.
    public static func replacement(
        after head: SignedDeviceList, newAccountKey: Bytes32, newDevice: NewDevice, everSeen: Set<ID16> = [], nowMs: UInt64
    ) throws -> DeviceList {
        guard newAccountKey != head.list.accountKey, head.list.device(newDevice.id) == nil, !everSeen.contains(newDevice.id)
        else { throw DeviceListBuildError.deviceIDReused }
        let version = head.list.version + 1
        return try DeviceList(
            accountID: head.list.accountID, accountKey: newAccountKey, version: version, prevHash: head.listHash,
            issuedAt: nowMs, devices: [.init(deviceID: newDevice.id, deviceKey: newDevice.key, addedIn: version)]
        )
    }
}
