import Foundation

/// The one owner of this device's ended session tokens (auth §7.8, review N15): the "Sign in
/// again" check credential (`SecretItem.endedSession`), the reset proofs, and the tokens still
/// to ask about (`SecretItem.resetProof`). No other code reads, writes or deletes those items.
///
/// Its rule: a token that may be a proof leaves the device only on the server's word that it is
/// not one, as the oldest past 8, on Delete Account, or when another account signs in. Never on
/// the phone's clock: a clock set wrong, then right, would drop a proof the server still takes
/// (review rx-adv4); a proof past the server's 90 days is one the server answers "no" to. Every function either does all it says or throws having lost nothing; its caller
/// then keeps the token where it is (the session's item, a pending sign-out) and tries again.
/// A Keychain error is never read as "no proof".
public struct ResetProofVault: Sendable {
    /// What the server said of an ended token.
    public enum Verdict: Equatable, Sendable {
        /// The first Start Fresh of a run ended it: a proof for the account named.
        case proof(ID16)
        /// The answer did not say (a bare `session_invalid`): asked at the next start.
        case unknown(ID16)
        /// The server said why it ended, and it is no proof.
        case notProof
    }

    /// What this phone's own files say of a token (inventory rows T1 to T9). With the server's
    /// word, the only input to whose a token is and what the vault keeps of it (`entry`).
    public struct Holder: Equatable, Sendable {
        /// The account the session's file names; nil when there is no file.
        public var fileAccount: ID16?
        /// The file names this very token (its `tokenID`).
        public var fileNamesToken: Bool
        /// The file names the token in the session's Keychain item: it says who is signed in here.
        public var fileNamesSignedIn: Bool

        public init(fileAccount: ID16? = nil, fileNamesToken: Bool = false, fileNamesSignedIn: Bool = false) {
            self.fileAccount = fileAccount
            self.fileNamesToken = fileNamesToken
            self.fileNamesSignedIn = fileNamesSignedIn
        }

        /// No file, or nothing it says of this token.
        public static let none = Holder()

        /// Whose the token is by this phone's files alone: the file's account, only for the
        /// token the file names (review rx-adv16); otherwise the server's to say.
        var owner: ID16 { fileNamesToken ? fileAccount ?? ResetProofVault.unknownAccount : ResetProofVault.unknownAccount }
    }

    /// What the server said of an ended token.
    public enum Word: Equatable, Sendable {
        /// A proof of the first Start Fresh of a run, for the account named.
        case proof(ID16)
        /// It could not say (a bare `session_invalid` racing a Start Fresh, an unreadable answer,
        /// a "proof" that does not say whose): asked again at the next start.
        case cannotSay
        /// It said the token is no proof.
        case no
    }

    /// One thing that happened to a token: a sweep found it in one of the places, or the server
    /// answered about it.
    public enum Event: Equatable, Sendable {
        case found(Holder)
        case answered(Word, Holder)
    }

    /// What the vault keeps of one token: a proof or one to ask about, under an account.
    public struct Entry: Equatable, Sendable {
        public var kind: ResetProofName.Kind
        public var account: ID16

        public init(_ kind: ResetProofName.Kind, _ account: ID16) {
            self.kind = kind
            self.account = account
        }
    }

    /// The one place that decides what the vault keeps of a token, and under which account,
    /// after `event`, from what it kept before (nil: nothing). Pure: every path that records a
    /// token comes here (`record`), so whose a token is never depends on which path heard it.
    /// - A token found, or one the server could not say about, is kept to ask about, under the
    ///   file's account when the file names that very token, else under no account; one kept
    ///   under no account takes an account when one is known (until the server names it, T9).
    /// - The server's no: nothing is kept (a proof past its 90 days too, review rx-adv6).
    /// - The server's proof for an account: a proof under it, in the place the token had. Once
    ///   per token: a later answer naming another account is not believed over the first and never
    ///   takes a second place (review rx-adv12). A file that says another account is signed in
    ///   here keeps no proof of this one (proofs are the signed-in account's only), but never drops
    ///   a proof already kept (review rx-adv13). A file that names another account but cannot say
    ///   who is signed in (an older build's, or a switch whose file write failed: T9) leaves the
    ///   token to ask about under the account the server named.
    public static func entry(_ current: Entry?, after event: Event) -> Entry? {
        switch event {
        case .found(let holder), .answered(.cannotSay, let holder):
            return toAsk(current, under: holder.owner)
        case .answered(.no, _):
            return nil
        case .answered(.proof(let named), let holder):
            if let file = holder.fileAccount, file != named {
                if holder.fileNamesSignedIn { return current?.kind == .proof ? current : nil }
                return toAsk(current, under: named)
            }
            if current?.kind == .proof { return current }
            return Entry(.proof, named)
        }
    }

    private static func toAsk(_ current: Entry?, under account: ID16) -> Entry? {
        guard let current else { return Entry(.toAsk, account) }
        if current.kind == .toAsk, current.account == unknownAccount { return Entry(.toAsk, account) }
        return current
    }

    let secrets: any SecretStore

    /// The account a token is kept under when this phone no longer knows whose it was (a pending
    /// sign-out, a reinstall's old session): the server's answer names it.
    public static let unknownAccount = ID16(Data(repeating: 0, count: 16))!

    public init(_ secrets: any SecretStore) { self.secrets = secrets }

    // MARK: Ended tokens

    /// Records what happened to an ended token before its caller lets go of it: one listing of the
    /// names, then `plan` decides everything (whose, which kind, its place, the room), and `carry`
    /// does it, the new name written first. Throws, having changed nothing, when the listing or
    /// that write fails.
    public func record(_ token: Data, _ event: Event, nowMs: UInt64) throws {
        guard token.count == 32, let id = ResetProofName.id(of: token) else { throw SecretStoreError.badLength }
        try carry(Self.plan(try secrets.resetProofNames(), token: id, event: event, nowMs: nowMs), token: token)
    }

    /// `record` for a verdict already reached: a proof for an account, one to ask about under an
    /// account (the unknown account: under none), or no proof.
    public func record(_ token: Data, _ verdict: Verdict, nowMs: UInt64) throws {
        let event: Event = switch verdict {
        case .proof(let account): .answered(.proof(account), .none)
        case .unknown(let account): .found(Holder(fileAccount: account, fileNamesToken: true))
        case .notProof: .answered(.no, .none)
        }
        try record(token, event, nowMs: nowMs)
    }

    /// The tokens still to ask about, newest first.
    public func toAsk(nowMs: UInt64) throws -> [Data] {
        try read(try live(nowMs: nowMs).filter { $0.kind == .toAsk })
    }

    /// Every token kept, the proofs too, newest first: each start asks about them all, so a proof
    /// the server no longer takes goes on its word (review rx-adv6).
    public func toCheck(nowMs: UInt64) throws -> [Data] {
        let names = try live(nowMs: nowMs)
        return try read(names.filter { $0.kind == .toAsk }) + read(names.filter { $0.kind == .proof })
    }

    /// What a Start Fresh sends (auth §7.8): the account's proofs, then the tokens not asked about
    /// yet that may be its (under it, or under no account yet), newest first, at most the room. A
    /// token signed in again a moment ago is sent before any start has asked (review rx-code6).
    public func startFreshTokens(_ account: ID16, nowMs: UInt64) throws -> [Data] {
        // The newest across both kinds: eight proofs of older runs never push out the current
        // run's token not asked about yet (review rx-adv7).
        let names = try live(nowMs: nowMs).filter {
            ($0.kind == .proof && $0.account == account) || ($0.kind == .toAsk && ($0.account == account || $0.account == Self.unknownAccount))
        }
        var seen = Set<Data>()
        return try read(names, limit: names.count).filter { seen.insert($0).inserted }.prefix(ResetProofName.limit).map { $0 }
    }

    /// The account's proofs, newest first, as a Start Fresh sends them. A Keychain error throws:
    /// a proof that could not be read is never sent as none.
    public func proofs(_ account: ID16, nowMs: UInt64) throws -> [Data] {
        try read(try live(nowMs: nowMs).filter { $0.kind == .proof && $0.account == account })
    }

    /// Deletes every proof and token to ask about but the account's (nil: all of them): another
    /// account signed in, or Delete Account.
    /// Returns how many went.
    @discardableResult
    public func forget(except account: ID16?) throws -> Int {
        // A token whose account is not known yet stays until the server names it, except on
        // Delete Account (nil), which leaves nothing.
        // Each token by the name `live` keeps for it; all its names go, the hidden ones first.
        var gone = 0
        for names in Dictionary(grouping: try secrets.resetProofNames(), by: \.id).values {
            guard let kept = Self.kept(names), kept.account != account, account == nil || kept.account != Self.unknownAccount else { continue }
            // One let go stays while another place holds its token (the sweep drops it after),
            // except on Delete Account, which leaves nothing.
            if kept.kind == .gone, account != nil { continue }
            try remove(names)
            gone += 1
        }
        return gone
    }

    // MARK: The sweep (build/new-device-journey-proof/reset-extra-inventory.md)

    /// Every place a build of Plain has kept a session's token, each into the vault to ask about
    /// (inventory rows T1 to T6): the session's item, unless it is the live session's
    /// (`liveSession`); the check credential; and every pending sign-out's token, found by its
    /// item, since the list that names them is a file a reinstall deletes. Every step that can destroy one of those places sweeps first and destroys
    /// nothing when the sweep throws: an older build's token, wherever it waits, is in the vault
    /// before its place goes (reviews rx-adv8, rx-code9, rx-adv14, rx-code15, rx-adv15).
    /// `holder`: what this phone's files say of each token found (`Holder`; whose it is, `entry`
    /// decides). Throws when a place could not be read
    /// or a token kept.
    public func sweep(holder: (Data) -> Holder, liveSession: Bool, nowMs: UInt64) throws {
        var found: [Data] = []
        for id in try secrets.signOutTokenIDs() {
            if let raw = try secrets.read(.signOutToken(id)) { found.append(raw) }
        }
        // The places a step is about to destroy go last, so the newest in the room: a sweep that
        // finds more than the room holds never pushes out the very token its step checks for.
        let session = try secrets.read(.session)
        if !liveSession, let raw = session { found.append(raw) }
        if let raw = try check() { found.append(raw) }
        // Only a session's token (32 bytes) can be one: anything else is nothing to keep.
        for raw in found where raw.count == 32 {
            try record(raw, .found(holder(raw)), nowMs: nowMs)
        }
        // Every place has been read: a token let go that no place holds any more can never be
        // found again, so its mark goes.
        let held = Set((found + [session].compactMap { $0 }).compactMap(ResetProofName.id(of:)))
        try carry(Self.plan(try secrets.resetProofNames(), holding: held, nowMs: nowMs), token: nil)
    }

    // MARK: The check credential (review N15)

    /// The ended session's token that asks, at each start, whether the account was deleted since.
    /// Its caller sweeps first: another token kept there goes only once the vault holds it, and
    /// throws otherwise, leaving it.
    public func keepCheck(_ token: Data) throws {
        if let older = try check(), older != token { try ensureHeld(older) }
        try secrets.write(.endedSession, token)
    }
    public func check() throws -> Data? { try secrets.read(.endedSession) }
    /// The server answered about it (a session that just expired), or Delete Account: nothing
    /// left to ask.
    public func dropCheck() throws { try secrets.delete(.endedSession) }

    /// Signed in again, signed out, erased or reinstalled: the check goes, once the vault holds
    /// its token (the caller swept). One it does not hold stays, and this throws.
    public func releaseCheck() throws {
        guard let token = try check() else { return }
        try ensureHeld(token)
        try secrets.delete(.endedSession)
    }

    /// Throws unless the vault holds `token` (a session's token, 32 bytes): what a step may
    /// destroy is only what the vault took.
    public func ensureHeld(_ token: Data) throws {
        guard token.count == 32 else { return }
        guard try holds(token) else { throw SecretStoreError.notKept }
    }

    // MARK: Private

    /// The order a new name takes: after every name kept, whatever the clock says (a clock set back
    /// would have put the newest proof last, out of the eight read; review rx-adv5).
    static func next(after names: [ResetProofName], nowMs: UInt64) -> UInt64 {
        max(nowMs, (names.map(\.keptAtMs).max() ?? 0) + 1)
    }

    /// Whether the vault keeps `token` as a proof, under any account.
    public func holdsProof(_ token: Data) throws -> Bool {
        guard let id = ResetProofName.id(of: token) else { return false }
        return try secrets.resetProofNames().contains { $0.kind == .proof && $0.id == id }
    }

    /// Whether the vault still holds `token`, of either kind.
    public func holds(_ token: Data) throws -> Bool {
        guard let id = ResetProofName.id(of: token) else { return false }
        return try secrets.resetProofNames().contains { $0.id == id }
    }

    /// Every name kept, one per token, at most the room of each kind: `plan` from one listing, and
    /// what it says goes, best effort (an interrupted eviction or move finishes here; review
    /// rx-adv10). Age is never read: the time a name was first kept only orders the room.
    private func live(nowMs: UInt64) throws -> [ResetProofName] {
        try carry(Self.plan(try secrets.resetProofNames(), nowMs: nowMs), token: nil)
    }

    /// What the vault's items become, from one listing of every name and, for `record`, what
    /// happened to one token. Pure, so it is tried over every state a crash or a refused Keychain
    /// call can leave (ResetProofStoreTests): rounds rx-adv17 to rx-adv21 each found a token lost
    /// or renewed between a listing, an eviction and a decision made in turns, or between an
    /// eviction and the token found again in another place.
    struct Plan: Equatable {
        /// The event's token's new name, written before anything goes.
        var write: ResetProofName?
        /// One name per token that stays (let-go marks too): readers take the proofs and the
        /// ones to ask about.
        var kept: [ResetProofName]
        /// Tokens that go whole (the server's no, or a mark no place needs), each with every name.
        var gone: [[ResetProofName]]
        /// Tokens past the room: each is marked let go (`ResetProofName.Kind.gone`, in its place),
        /// and only once that mark is written do its other names go.
        var letGo: [LetGo]
        /// Names hidden behind the one kept of a token that stays (a move that did not finish).
        var hidden: [ResetProofName]
    }

    struct LetGo: Equatable {
        /// The mark to write, the token read from `from`.
        var mark: ResetProofName
        var from: ResetProofName
        /// Every name the token had, deleted once the mark is written.
        var names: [ResetProofName]
    }

    /// - One name per token: the one `kept` picks; the others are hidden and go.
    /// - A token let go stays let go, whatever is found or answered, but the server's no, which
    ///   ends it whole. With `holding` (a sweep, which read every place), a mark whose token no
    ///   place holds goes.
    /// - Any other token: `entry` decides from its kept name; a new name keeps the token's place
    ///   in the order (review rx-code10), and only a token never kept takes a new place.
    /// - The room: per kind, the oldest by that place beyond `ResetProofName.limit` are let go. A
    ///   token is never renewed: past the room it stays past it (rx-code20, rx-code21, rx-adv21).
    static func plan(_ raw: [ResetProofName], token id: ID16? = nil, event: Event? = nil, holding: Set<ID16>? = nil, nowMs: UInt64) -> Plan {
        let groups = Dictionary(grouping: raw, by: \.id)
        var kept = groups.compactMapValues { Self.kept($0) }
        var hidden = groups.mapValues { names in names.filter { $0 != Self.kept(names) } }
        var write: ResetProofName?
        var gone: [ID16: [ResetProofName]] = [:]
        func drop(_ id: ID16) {
            kept[id] = nil
            hidden[id] = nil
            if let all = groups[id] { gone[id] = all }
        }
        if let id, let event {
            let old = kept[id]
            if old?.kind == .gone {
                if case .answered(.no, _) = event { drop(id) }
            } else {
                let current = old.map { Entry($0.kind, $0.account) }
                if let next = entry(current, after: event) {
                    if next != current {
                        let place = old?.keptAtMs ?? Self.next(after: Array(kept.values), nowMs: nowMs)
                        let name = ResetProofName(next.kind, account: next.account, keptAtMs: place, id: id)
                        write = name
                        kept[id] = name
                        hidden[id] = groups[id] ?? []
                    }
                } else {
                    drop(id)
                }
            }
        }
        if let holding {
            for name in kept.values where name.kind == .gone && !holding.contains(name.id) { drop(name.id) }
        }
        var letGo: [LetGo] = []
        let order: (ResetProofName, ResetProofName) -> Bool = { ($0.keptAtMs, $0.itemName) < ($1.keptAtMs, $1.itemName) }
        for kind in [ResetProofName.Kind.proof, .toAsk] {
            let same = kept.values.filter { $0.kind == kind }.sorted(by: order)
            for name in same.prefix(max(0, same.count - ResetProofName.limit)) {
                hidden[name.id] = nil
                if write?.id == name.id { write = nil }
                // What the token had before this event: a new name not written yet is nothing to
                // read from, and a token never kept before is never past the room.
                guard let from = groups[name.id].flatMap(Self.kept) else {
                    kept[name.id] = nil
                    continue
                }
                let mark = ResetProofName(.gone, account: from.account, keptAtMs: from.keptAtMs, id: name.id)
                kept[name.id] = mark
                letGo.append(LetGo(mark: mark, from: from, names: (groups[name.id] ?? []).filter { $0 != mark }))
            }
        }
        return Plan(
            write: write,
            kept: kept.values.sorted(by: order),
            gone: gone.values.map { $0.sorted(by: order) }.sorted { order($0[0], $1[0]) },
            letGo: letGo.sorted { order($0.mark, $1.mark) },
            hidden: hidden.values.flatMap { $0 }.sorted(by: order)
        )
    }

    /// Does what `plan` says: the new name first (a failed write throws, nothing else done); then
    /// each token past the room is marked, and only a written mark lets its other names go; then
    /// whole tokens through `remove`; then hidden names. Each after the first is best effort: what
    /// is left, the next plan finds as it was. Returns the names that stay.
    @discardableResult
    private func carry(_ plan: Plan, token: Data?) throws -> [ResetProofName] {
        if let name = plan.write, let token { try secrets.write(.resetProof(name), token) }
        for letGo in plan.letGo {
            guard let raw = try? secrets.read(.resetProof(letGo.from)),
                  (try? secrets.write(.resetProof(letGo.mark), raw)) != nil
            else { continue }
            for name in letGo.names { try? secrets.delete(.resetProof(name)) }
        }
        for names in plan.gone { try? remove(names) }
        for name in plan.hidden { try? secrets.delete(.resetProof(name)) }
        return plan.kept
    }

    /// Of two names of one token, whether `a` is the one to keep: a proof, else one under an
    /// account, else the first.
    static func keeps(_ a: ResetProofName, over b: ResetProofName) -> Bool {
        if a.kind != b.kind { return rank(a.kind) > rank(b.kind) }
        if (a.account == unknownAccount) != (b.account == unknownAccount) { return b.account == unknownAccount }
        return true
    }

    /// A proof over one to ask about over one let go: a move or an eviction writes the new name
    /// first, so the old one, kept until its delete, is never taken over it for long.
    static func rank(_ kind: ResetProofName.Kind) -> Int {
        switch kind {
        case .proof: 2
        case .toAsk: 1
        case .gone: 0
        }
    }

    /// The name `live` keeps of one token's names (the same order it reads them in).
    static func kept(_ names: [ResetProofName]) -> ResetProofName? {
        names.sorted { $0.itemName < $1.itemName }.reduce(nil as ResetProofName?) { best, name in
            guard let best else { return name }
            return keeps(best, over: name) ? best : name
        }
    }

    /// Deletes every name of one token, the ones `live` hides first and the one it keeps last:
    /// a delete that fails stops there, so a hidden name never stands alone (reviews rx-code18,
    /// rx-adv18). Throws on the first that could not go; the rest stay for the next time.
    private func remove(_ names: [ResetProofName]) throws {
        guard let kept = Self.kept(names) else { return }
        for name in names where name != kept { try secrets.delete(.resetProof(name)) }
        try secrets.delete(.resetProof(kept))
    }

    /// Each name's token, newest first, checked against its name.
    private func read(_ names: [ResetProofName], limit: Int = ResetProofName.limit) throws -> [Data] {
        try names.sorted { ($0.keptAtMs, $0.itemName) > ($1.keptAtMs, $1.itemName) }.prefix(limit).compactMap { name in
            guard let token = try secrets.read(.resetProof(name)), ResetProofName.id(of: token) == name.id else { return nil }
            return token
        }
    }
}
