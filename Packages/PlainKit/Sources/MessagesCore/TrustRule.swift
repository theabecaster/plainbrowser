import Foundation

// The one rule for a friend's pin (docs/research/messages-trust-serial.md §3). Pure: the engine
// reads the pin and the account's record in a transaction, asks here, and writes what comes back in
// the same transaction. The rows (L, R, P, S) are the design's.

/// How the account's settings record marks a friend's key (protocol §9B `trust`).
public enum TrustMark: String, Codable, Sendable, CaseIterable {
    /// A person matched the key's code.
    case checked
    /// A person accepted it without a code.
    case accepted
    /// Taken by itself, for a friend nobody checked.
    case auto
}

/// A friend's entry in the account's settings record, with this phone's pending changes on top.
public struct TrustEntry: Equatable, Hashable, Codable, Sendable {
    /// Base64url, as the record writes it: an entry that is no key still says someone chose.
    public var key: String
    public var mark: TrustMark

    public init(key: String, mark: TrustMark) {
        self.key = key
        self.mark = mark
    }

    public init(_ key: Bytes32, _ mark: TrustMark) { self.init(key: Base64URL.encode(key.raw), mark: mark) }

    func names(_ key: Bytes32) -> Bool { self.key == Base64URL.encode(key.raw) }
}

/// A choice for the account's record, and the entry it was made against (§4). Two phones choose at
/// once, and an answer lost makes one choice go twice: the basis says whether what is there now is
/// what the choice meant to replace.
public struct TrustChoice: Equatable, Codable, Sendable {
    public var key: String
    public var mark: TrustMark
    /// The entry when it was decided; nil when there was none.
    public var basis: TrustEntry?
    /// A mark this phone holds and the record lost: it goes back only where nothing changed since.
    public var isRepair: Bool

    public init(key: String, mark: TrustMark, basis: TrustEntry?, isRepair: Bool = false) {
        self.key = key
        self.mark = mark
        self.basis = basis
        self.isRepair = isRepair
    }

    /// The entry after this choice is put on `entry`.
    public func applied(to entry: TrustEntry?) -> TrustEntry? {
        let new = TrustEntry(key: key, mark: mark)
        if isRepair { return entry == basis ? new : entry }
        guard let entry, entry.mark == .checked else { return new }
        switch mark {
        case .checked: return entry.key == key || entry == basis ? new : entry
        case .accepted: return entry.key != key && entry == basis ? new : entry
        case .auto: return entry
        }
    }
}

/// What a caller fetched because the rule asked for it.
public enum FetchedLists: Sendable, Equatable {
    case notAsked
    /// The server refused: decided without.
    case refused
    case lists([SignedDeviceList])
}

public struct TrustEvidence: Sendable, Equatable {
    /// The lists after the version the rule named, `after`.
    public var between: FetchedLists
    public var after: UInt64
    /// The whole chain from version 1.
    public var full: FetchedLists

    public init(between: FetchedLists = .notAsked, after: UInt64 = 0, full: FetchedLists = .notAsked) {
        self.between = between
        self.after = after
        self.full = full
    }
}

public enum TrustEvent: Sendable, Equatable {
    /// A list from a `device_list` row, a 409 or a fetch.
    case list(SignedDeviceList, source: ListSource, evidence: TrustEvidence)
    /// The account's record names a key for this friend.
    case record(evidence: TrustEvidence)
    /// Accept of the change shown: the hash of its newest list.
    case accept(shown: Bytes32)
    /// A code matched `key`. `list`: the staged first list of someone new, or nil; `shown`: the
    /// candidate's hash when a change waited. `isKept`: it could not be stored when it was made.
    case code(key: Bytes32, list: SignedDeviceList?, shown: Bytes32?, isKept: Bool, evidence: TrustEvidence)
    /// Add without a code.
    case add(SignedDeviceList, evidence: TrustEvidence)
    /// The account is gone; its last list, when the server still shows it.
    case deleted(SignedDeviceList?)
    /// Lists before the first one held.
    case earlierLists([SignedDeviceList])
    /// At start, for a change that waits.
    case look
    /// Own account: the list this device just signed or found.
    case enrolled(SignedDeviceList)
}

public struct TrustContext {
    public var isOwn: Bool
    public var nowMs: UInt64
    public var signed: CheckedSignatures
    /// Read only when a row needs it: it costs a parse of the record.
    public var entry: () throws -> TrustEntry?
    /// Whether an active conversation is shared with the account.
    public var sharesActiveChat: () throws -> Bool

    public init(
        isOwn: Bool = false, nowMs: UInt64, signed: CheckedSignatures = .init(), entry: @escaping () throws -> TrustEntry?,
        sharesActiveChat: @escaping () throws -> Bool = { false }
    ) {
        self.isOwn = isOwn
        self.nowMs = nowMs
        self.signed = signed
        self.entry = entry
        self.sharesActiveChat = sharesActiveChat
    }
}

public struct TrustDecision: Equatable, Sendable {
    public enum Need: Equatable, Sendable {
        case lists(after: UInt64)
        case fullChain
    }

    /// The row a change leaves when no one has to accept it.
    public struct Notice: Equatable, Sendable {
        /// "Leo's key changed." with Check Code; else the settled line.
        public var isQuiet: Bool
        public var isDevicesOnly: Bool

        public init(isQuiet: Bool, isDevicesOnly: Bool) {
            self.isQuiet = isQuiet
            self.isDevicesOnly = isDevicesOnly
        }
    }

    /// The design's row that decided.
    public var row: String
    /// The pin from now on; nil when there is none.
    public var pin: ContactTrust?
    public var outcome: ListOutcome = .unchanged
    public var notice: Notice?
    public var choice: TrustChoice?
    /// Nothing was decided: fetch this and ask again.
    public var need: Need?
    /// A change was taken (an Accept, a code, the record or the policy): what waited on it goes.
    public var tookChange = false
    /// The event does not fit the pin (another change came, another key): the caller asks again.
    public var isStale = false
    /// The record's entry is still to be compared with the pin.
    public var comparesRecord = false
    /// The comparison with the record is finished: the same one is not made again.
    public var isCompared = false

    init(_ row: String, _ pin: ContactTrust?, _ outcome: ListOutcome = .unchanged) {
        self.row = row
        self.pin = pin
        self.outcome = outcome
    }
}

public enum TrustRule {
    public static func decide(pin: ContactTrust?, event: TrustEvent, context: TrustContext) throws -> TrustDecision {
        var pin = pin
        // A held pin without its candidate (an old build): its own key is the question.
        if pin?.state == .changed, pin?.candidate == nil { pin?.holdForReview(source: .outOfBand(nowMs: context.nowMs)) }
        switch event {
        case .list(let list, let source, let evidence):
            return try decide(list, source: source, evidence: evidence, pin: pin, context)
        case .record(let evidence):
            guard let t = pin, !context.isOwn, let entry = try context.entry() else { return TrustDecision("R16", pin) }
            return try compare(t, with: entry, evidence: evidence, context)
        case .accept(let shown):
            return try accept(shown, pin: pin, context)
        case .code(let key, let list, let shown, let isKept, let evidence):
            return try matched(key, list: list, shown: shown, isKept: isKept, evidence: evidence, pin: pin, context)
        case .add(let list, let evidence):
            guard let t = pin else { return try firstContact(list, source: .outOfBand(nowMs: context.nowMs), evidence: evidence, context) }
            var out = TrustDecision("P14", t)
            if t.state == .changed || t.pinnedKey != list.list.accountKey {
                out.row = "P15"
                out.isStale = true
            }
            return out
        case .deleted(let list):
            var row = "S1"
            if pin == nil, let list {
                pin = try? ContactTrust(firstContact: list, signed: context.signed)
                row = "S2"
            }
            pin?.markDeleted()
            return TrustDecision(row, pin)
        case .earlierLists(let lists):
            var out = TrustDecision("S3", pin)
            if var t = pin {
                if t.addHistory(lists, signed: context.signed) { out.pin = t } else { out.isStale = true }
            }
            return out
        case .look:
            return try look(pin, context)
        case .enrolled(let list):
            guard let t = try? ContactTrust(firstContact: list, signed: context.signed) else {
                return TrustDecision("L1", pin, .refused(.badSignature))
            }
            return TrustDecision("S6", t, .accepted(added: list.list.devices.map(\.deviceID), removed: []))
        }
    }

    /// The record says what the pin says already (R2, R4, R15): nothing to decide.
    public static func agrees(_ pin: ContactTrust, with entry: TrustEntry) -> Bool {
        if pin.state == .changed { return pin.candidate != nil && settled(pin, by: entry, row: "R15") == nil }
        return entry.names(pin.pinnedKey) && (entry.mark == .checked) == (pin.state == .verified)
    }

    // MARK: Lists (§3.2)

    private static func decide(
        _ list: SignedDeviceList, source: ListSource, evidence: TrustEvidence, pin: ContactTrust?, _ context: TrustContext
    ) throws -> TrustDecision {
        guard let before = pin else {
            return context.isOwn ? own(first: list, context) : try firstContact(list, source: source, evidence: evidence, context)
        }
        var t = before
        let row: Bytes32? = if case .queueRow = source { list.listHash } else { nil }
        let places = ListPlaces(source: source, row: row, nowMs: context.nowMs)
        var outcome = t.offer([list], places: places, signed: context.signed)
        if case .refused(.missingVersions(let after)) = outcome {
            switch evidence.between {
            case .notAsked: return needing(.lists(after: after), before, outcome)
            case .refused: break
            case .lists(let between):
                outcome = t.offer(with(list, between), places: places, signed: context.signed)
                // The pin moved back while they were fetched: asked again from where it is now. Else
                // the server left a gap in its answer, and would again.
                if case .refused(.missingVersions(let again)) = outcome, again < evidence.after { return needing(.lists(after: again), before, outcome) }
            }
        }
        if case .refused(.fork) = outcome {
            switch evidence.full {
            case .notAsked: return needing(.fullChain, before, outcome)
            case .refused: break
            case .lists(let full):
                outcome = t.offerServerChain(full, places: places, signed: context.signed)
                // It leaves the change that waits, not the pin: the newer change waits instead.
                if case .refused(.fork) = outcome, before.state == .changed { outcome = t.hold(fork: full, places: places) }
            }
        }
        switch outcome {
        case .refused(.serverBehind): return TrustDecision("L7", before, outcome)
        case .refused(.missingVersions), .refused(.fork): return TrustDecision("L8", before, outcome)
        case .refused: return TrustDecision("L1", before, outcome)
        case .unchanged: return TrustDecision(t == before ? "L5" : "L6", t, outcome)
        case .accepted: return TrustDecision("L9", t, outcome)
        case .changed: return try changed(t, from: before, outcome, context)
        }
    }

    /// `t` holds a change that just came; the policy decides whether it waits ("hold only verified
    /// friends", owner 2026-12-06).
    private static func changed(_ t: ContactTrust, from before: ContactTrust, _ outcome: ListOutcome, _ context: TrustContext) throws -> TrustDecision {
        var t = t
        guard let candidate = t.candidate, !context.isOwn else { return TrustDecision("L17", t, outcome) }
        let newKey = candidate.head.list.accountKey
        let entry = try context.entry()
        if before.state == .changed {
            if before.asksAboutTheKey, newKey == t.pinnedKey { t.keepAskingAboutTheKey() }
            if let taken = settled(t, by: entry, row: "L18") { return taken }
            return TrustDecision("L17", t, .changed(t.candidate?.prompt ?? candidate.prompt))
        }
        let wasChecked = before.state == .verified
        if newKey != t.pinnedKey {
            if let entry, entry.names(newKey) {
                switch entry.mark {
                case .checked: return take(t, "L10", verified: true)
                case .accepted: return take(t, "L11", verified: false)
                case .auto: if !wasChecked { return take(t, "L14", verified: false, quiet: true) }
                }
            }
            if !wasChecked, entry?.mark != .checked {
                var out = take(t, "L14", verified: false, quiet: true)
                out.choice = TrustChoice(key: Base64URL.encode(newKey.raw), mark: .auto, basis: entry)
                return out
            }
        } else if !wasChecked, entry?.mark != .checked {
            return takenFork(t, entry)
        }
        t.noteHold(friendChecked: true, pinChecked: wasChecked || entry == TrustEntry(t.pinnedKey, .checked))
        return TrustDecision(newKey == t.pinnedKey ? "L16" : wasChecked ? "L13" : "L12", t, outcome)
    }

    /// An unchecked friend's other device list on the same key (a restored phone).
    private static func takenFork(_ t: ContactTrust, _ entry: TrustEntry?) -> TrustDecision {
        var out = take(t, "L15", verified: false, quiet: true, devicesOnly: true)
        if entry == nil { out.choice = TrustChoice(key: Base64URL.encode(t.pinnedKey.raw), mark: .auto, basis: nil) }
        return out
    }

    private static func firstContact(
        _ list: SignedDeviceList, source: ListSource, evidence: TrustEvidence, _ context: TrustContext
    ) throws -> TrustDecision {
        guard var t = try? ContactTrust(firstContact: list, signed: context.signed) else {
            return TrustDecision("L1", nil, .refused(.badSignature))
        }
        let outcome = ListOutcome.accepted(added: list.list.devices.map(\.deviceID), removed: [])
        guard let entry = try context.entry() else { return TrustDecision("L4", t, outcome) }
        if entry.names(t.pinnedKey) {
            guard entry.mark == .checked else { return TrustDecision("L4", t, outcome) }
            t.markVerified()
            return TrustDecision("L2", t, outcome)
        }
        guard entry.mark == .checked else {
            var out = TrustDecision("L4", t, outcome)
            out.comparesRecord = true
            return out
        }
        // Someone checked another key of theirs: decided before this one is ever trusted.
        var out = try compare(t, with: entry, evidence: evidence, context)
        guard out.need == nil else {
            out.pin = nil
            return out
        }
        out.row = "L3"
        // The lists around it came out of band; its own row gives this one its place.
        if case .queueRow = source { _ = out.pin?.offer([list], places: ListPlaces(source: source, row: list.listHash, nowMs: context.nowMs), signed: context.signed) }
        out.outcome = out.pin?.state == .changed ? .changed(out.pin?.candidate?.prompt ?? .identityChanged) : outcome
        return out
    }

    private static func own(first list: SignedDeviceList, _ context: TrustContext) -> TrustDecision {
        guard let t = try? ContactTrust(firstContact: list, signed: context.signed) else {
            return TrustDecision("L1", nil, .refused(.badSignature))
        }
        return TrustDecision("S5", t, .accepted(added: list.list.devices.map(\.deviceID), removed: []))
    }

    // MARK: The record (§3.3)

    private static func compare(
        _ pin: ContactTrust, with entry: TrustEntry, evidence: TrustEvidence, _ context: TrustContext
    ) throws -> TrustDecision {
        func done(_ row: String, _ t: ContactTrust) -> TrustDecision {
            var out = TrustDecision(row, t)
            out.isCompared = true
            return out
        }
        if pin.state == .changed {
            if let taken = settled(pin, by: entry, row: pin.isHeldForReview ? "R14" : entry.mark == .checked ? "R13" : "R12") { return taken }
            return done("R15", pin)
        }
        var t = pin
        let isChecked = pin.state == .verified
        func repaired(_ row: String) -> TrustDecision {
            var out = done(row, pin)
            out.choice = TrustChoice(key: Base64URL.encode(pin.pinnedKey.raw), mark: .checked, basis: entry, isRepair: true)
            return out
        }
        if entry.names(pin.pinnedKey) {
            switch (isChecked, entry.mark == .checked) {
            case (false, true):
                t.markVerified()
                return done("R1", t)
            case (false, false): return done("R2", pin)
            case (true, false): return repaired("R3")
            case (true, true): return done("R4", pin)
            }
        }
        // The record names another key. Where it stands against the pin decides.
        let key = Base64URL.decode(entry.key).flatMap(Bytes32.init)
        let source = ListSource.outOfBand(nowMs: context.nowMs)
        func held(at key: Bytes32, _ chain: [SignedDeviceList]) -> TrustDecision {
            guard var held = ContactTrust.held(at: key, chain: chain, source: source, signed: context.signed) else { return review("R5") }
            held.keepPlaces(of: pin)
            if pin.deleted { held.markDeleted() }
            return waits("R5", held)
        }
        func review(_ row: String) -> TrustDecision {
            var held = pin
            held.holdForReview(source: source)
            return waits(row, held)
        }
        func waits(_ row: String, _ held: ContactTrust) -> TrustDecision {
            var out = done(row, held)
            out.outcome = .changed(held.candidate?.prompt ?? .identityChanged)
            return out
        }
        let local = pin.history + pin.chain
        if let key, local.contains(where: { $0.list.accountKey == key }) {
            if isChecked { return repaired("R6") }
            return entry.mark == .checked ? held(at: key, local) : done("R9", pin)
        }
        guard let key else { return entry.mark == .checked ? review("R8") : done("R11", pin) }
        let full: [SignedDeviceList]
        switch evidence.full {
        case .notAsked: return needing(.fullChain, pin, .unchanged)
        case .lists(let lists) where ContactTrust.verifiesFromFirst(lists, account: pin.accountID, signed: context.signed): full = lists
        // Nothing to read it from. A checked friend's pin waits for the person, never taken on the
        // server's word; anyone else's goes on, and is looked at with the next record.
        case .refused, .lists: return entry.mark == .checked ? review("R8") : TrustDecision("R11", pin)
        }
        guard let here = full.firstIndex(where: { $0.listHash == pin.head.listHash }) else {
            return entry.mark == .checked ? review("R8") : TrustDecision("R11", pin)
        }
        if full[..<here].contains(where: { $0.list.accountKey == key }) {
            if isChecked { return repaired("R6") }
            if entry.mark == .checked { return held(at: key, Array(full[...here])) }
            // Changed since the account last took their key, and nobody checked it: it goes on, and
            // the conversations say so once one is on this phone.
            guard try context.sharesActiveChat() else { return TrustDecision("R9n", pin) }
            var out = done("R9n", pin)
            out.notice = .init(isQuiet: true, isDevicesOnly: false)
            out.choice = TrustChoice(key: Base64URL.encode(pin.pinnedKey.raw), mark: .auto, basis: entry)
            return out
        }
        guard full[(here + 1)...].contains(where: { $0.list.accountKey == key }) else {
            return entry.mark == .checked ? review("R8") : done("R11", pin)
        }
        // The account has a later key: the lists that lead to it go through the list rules.
        let outcome = t.offer(Array(full[(here + 1)...]), places: ListPlaces(source: source), signed: context.signed)
        guard case .changed = outcome else { return entry.mark == .checked ? review("R7") : done("R10", pin) }
        var same = context
        same.entry = { entry }
        var out = try changed(t, from: pin, outcome, same)
        out.isCompared = true
        out.row = entry.mark == .checked ? "R7" : "R10"
        return out
    }

    // MARK: A person's act, and the rest (§3.4)

    private static func accept(_ shown: Bytes32, pin: ContactTrust?, _ context: TrustContext) throws -> TrustDecision {
        guard let t = pin, let candidate = t.candidate else { return TrustDecision("P5", pin) }
        guard candidate.head.listHash == shown else {
            var out = TrustDecision("P4", t)
            out.isStale = true
            return out
        }
        let entry = context.isOwn ? nil : try context.entry()
        let key = Base64URL.encode(candidate.head.list.accountKey.raw)
        guard candidate.prompt == .devicesChanged else {
            var out = take(t, "P1", verified: false)
            if !context.isOwn { out.choice = chosen(key, .accepted, entry) }
            return out
        }
        var out = take(t, candidate.pinWasVerified ? "P2" : "P3", verified: candidate.pinWasVerified)
        guard !context.isOwn else { return out }
        if candidate.pinWasVerified {
            out.choice = chosen(key, .checked, entry)
        } else if entry == nil {
            out.choice = chosen(key, .accepted, nil)
        }
        return out
    }

    private static func matched(
        _ key: Bytes32, list: SignedDeviceList?, shown: Bytes32?, isKept: Bool, evidence: TrustEvidence, pin: ContactTrust?,
        _ context: TrustContext
    ) throws -> TrustDecision {
        let entry = try context.entry()
        let choice = chosen(Base64URL.encode(key.raw), .checked, entry)
        func stale(_ row: String) -> TrustDecision {
            var out = TrustDecision(row, pin)
            out.isStale = true
            return out
        }
        guard var t = pin else {
            guard let list, list.list.accountKey == key, var t = try? ContactTrust(firstContact: list, signed: context.signed)
            else { return stale("P15") }
            t.markVerified()
            var out = TrustDecision(isKept ? "P17" : "P12", t, .accepted(added: list.list.devices.map(\.deviceID), removed: []))
            out.choice = choice
            return out
        }
        if t.state != .changed, t.pinnedKey == key {
            t.markVerified()
            var out = TrustDecision("P6", t)
            out.choice = choice
            return out
        }
        if t.canSettleByKey, let candidate = t.candidate, candidate.head.list.accountKey == key, candidate.head.listHash == shown {
            var out = take(t, t.isHeldForReview ? "P8" : "P7", verified: true)
            out.choice = choice
            return out
        }
        guard isKept else { return stale(t.state == .changed ? "P9" : "P15") }
        // Made before the pin moved and never stored: it counts as the mark another phone would
        // have left on the record.
        var out: TrustDecision
        if t.state == .changed {
            // As R6: the person checked a later key since, and that one waits here with its change.
            if t.candidate?.pinWasVerified == true, t.pinnedKey != key, t.retiredKeys.contains(key) || t.history.contains(where: { $0.list.accountKey == key }) {
                return TrustDecision("P16", t)
            }
            if t.pinnedKey == key { t.noteHold(friendChecked: true, pinChecked: true) } else { t.noteHold(friendChecked: true, pinChecked: false) }
            out = TrustDecision("P16", t)
        } else {
            out = try compare(t, with: TrustEntry(key, .checked), evidence: evidence, context)
            guard out.need == nil else { return out }
            // The person checked a later key since: that one stands.
            if out.row == "R6" {
                out.choice = nil
                out.row = "P16"
                return out
            }
            out.row = "P16"
        }
        out.choice = choice
        return out
    }

    private static func look(_ pin: ContactTrust?, _ context: TrustContext) throws -> TrustDecision {
        guard !context.isOwn, let t = pin, let candidate = t.candidate else { return TrustDecision("S4", pin) }
        let entry = try context.entry()
        if let taken = settled(t, by: entry, row: "S4") { return taken }
        guard !candidate.wasVerified, entry?.mark != .checked else { return TrustDecision("S4", t) }
        if candidate.prompt == .devicesChanged {
            var out = takenFork(t, entry)
            out.row = "S4"
            return out
        }
        let key = candidate.head.list.accountKey
        var out = take(t, "S4", verified: false, quiet: true)
        if entry != TrustEntry(key, .auto) { out.choice = TrustChoice(key: Base64URL.encode(key.raw), mark: .auto, basis: entry) }
        return out
    }

    // MARK: Parts

    /// A key a person accepted or checked elsewhere settles the change that waits here. Never a
    /// change of devices alone, and never a key taken by itself.
    private static func settled(_ t: ContactTrust, by entry: TrustEntry?, row: String) -> TrustDecision? {
        guard let entry, entry.mark != .auto, t.canSettleByKey, let candidate = t.candidate, entry.names(candidate.head.list.accountKey)
        else { return nil }
        var out = take(t, row, verified: entry.mark == .checked)
        out.isCompared = true
        return out
    }

    private static func take(
        _ t: ContactTrust, _ row: String, verified: Bool, quiet: Bool = false, devicesOnly: Bool = false
    ) -> TrustDecision {
        var new = t
        new.accept(verified: verified)
        let old = Set(t.head.list.devices.map(\.deviceID)), now = Set(new.head.list.devices.map(\.deviceID))
        var out = TrustDecision(row, new, .accepted(added: now.subtracting(old).sorted(), removed: old.subtracting(now).sorted()))
        out.notice = .init(isQuiet: quiet, isDevicesOnly: devicesOnly || t.candidate?.prompt == .devicesChanged)
        out.tookChange = true
        return out
    }

    /// A person's choice, unless the record says it already.
    private static func chosen(_ key: String, _ mark: TrustMark, _ entry: TrustEntry?) -> TrustChoice? {
        if let entry, entry.key == key, entry.mark == mark || entry.mark == .checked { return nil }
        return TrustChoice(key: key, mark: mark, basis: entry)
    }

    private static func needing(_ need: TrustDecision.Need, _ pin: ContactTrust, _ outcome: ListOutcome) -> TrustDecision {
        var out = TrustDecision("fetch", pin, outcome)
        out.need = need
        return out
    }

    private static func with(_ list: SignedDeviceList, _ others: [SignedDeviceList]) -> [SignedDeviceList] {
        others.contains { $0.list.version == list.list.version } ? others : others + [list]
    }
}

extension ContactTrust {
    /// The waiting change asks about the pinned key itself (`holdForReview`), not about another key
    /// or another device list.
    var asksAboutTheKey: Bool {
        candidate.map { $0.prompt == .identityChanged && $0.head.list.accountKey == pinnedKey } ?? false
    }

    /// Whether knowing the key settles the change that waits: a code matched, or the account's
    /// record. Not for another device list on the same key: the key says nothing about it.
    public var canSettleByKey: Bool {
        guard let candidate, candidate.prompt == .identityChanged else { return false }
        if candidate.head.list.accountKey != pinnedKey { return true }
        return candidate.chain.contains { $0.listHash == head.listHash }
    }
}
