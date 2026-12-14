import Foundation

/// The one owner of this device's ended session tokens (auth §7.8, review N15): the "Sign in
/// again" check credential (`SecretItem.endedSession`), the reset proofs, and the tokens still
/// to ask about (`SecretItem.resetProof`). No other code reads, writes or deletes those items.
///
/// Its rule: a token that may be a proof leaves the device only on the server's word that it is
/// not one, as a proof older than the 8 newest by the server's time, on Delete Account, or when
/// another account signs in. Never on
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
        /// A proof of the first Start Fresh of a run, for the account named, with the server's time
        /// (ms) when that Start Fresh ended the session: the proof's place in the order, a fact of
        /// the token that no step on the phone can renew (reviews rx-code17 to rx-adv22).
        case proof(ID16, endedMs: UInt64)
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
        case .answered(.proof(let named, _), let holder):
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

    /// `record` for a verdict already reached: a proof for an account (the server ended its
    /// session at `nowMs`), one to ask about under an account (the unknown account: under none),
    /// or no proof.
    public func record(_ token: Data, _ verdict: Verdict, nowMs: UInt64) throws {
        let event: Event = switch verdict {
        case .proof(let account): .answered(.proof(account, endedMs: nowMs), .none)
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

    /// What a Start Fresh sends (auth §7.8): the account's proofs (at most the room, newest by the
    /// server's time), then the tokens not asked about yet that may be its (under it, or under no
    /// account yet), newest first, at most `ResetProofName.sendLimit` in all. The proofs never push
    /// out the current run's token not asked about yet (review rx-adv7): they fill at most half. A
    /// token signed in again a moment ago is sent before any start has asked (review rx-code6).
    public func startFreshTokens(_ account: ID16, nowMs: UInt64) throws -> [Data] {
        let (proofs, toAsk) = try startFreshCandidates(account, nowMs: nowMs)
        var seen = Set<Data>()
        return (proofs + toAsk).filter { seen.insert($0).inserted }.prefix(ResetProofName.sendLimit).map { $0 }
    }

    /// The account's candidates for a Start Fresh, as `startFreshTokens` filters them: its proofs,
    /// then the tokens not asked about yet that may be its (under it, or under no account yet),
    /// each newest first.
    public func startFreshCandidates(_ account: ID16, nowMs: UInt64) throws -> (proofs: [Data], toAsk: [Data]) {
        let names = try live(nowMs: nowMs)
        let proofs = try read(names.filter { $0.kind == .proof && $0.account == account })
        let toAsk = try read(names.filter { $0.kind == .toAsk && ($0.account == account || $0.account == Self.unknownAccount) })
        return (proofs, toAsk)
    }

    /// The account's proofs, newest first, as a Start Fresh sends them. A Keychain error throws:
    /// a proof that could not be read is never sent as none.
    public func proofs(_ account: ID16, nowMs: UInt64) throws -> [Data] {
        try read(try live(nowMs: nowMs).filter { $0.kind == .proof && $0.account == account })
    }

    /// Deletes every proof and token to ask about but the account's (nil: all of them): another
    /// account signed in, or Delete Account. `preserving` keeps `.toAsk` entries for tokens that
    /// still need their proven owner (pending sign-out leftovers waiting to upload); ignored when
    /// `account == nil` (Delete Account leaves nothing).
    /// Returns how many went.
    @discardableResult
    public func forget(except account: ID16?, preserving: Set<ID16> = []) throws -> Int {
        // A token whose account is not known yet stays until the server names it, except on
        // Delete Account (nil), which leaves nothing.
        // Each token by the name `live` keeps for it; all its names go, the hidden ones first.
        var gone = 0
        for names in Dictionary(grouping: try secrets.resetProofNames(), by: \.id).values {
            guard let kept = Self.kept(names), kept.account != account, account == nil || kept.account != Self.unknownAccount else { continue }
            if account != nil, kept.kind == .toAsk, preserving.contains(kept.id) { continue }
            try remove(names)
            gone += 1
        }
        return gone
    }

    /// Deletes every proof and token to ask about kept under `account` (an account-scoped Delete
    /// Account retry after a later session took over this phone). Leaves other accounts' entries
    /// and unknown-account entries untouched. Returns how many went.
    @discardableResult
    public func forget(account: ID16) throws -> Int {
        var gone = 0
        for names in Dictionary(grouping: try secrets.resetProofNames(), by: \.id).values {
            guard let kept = Self.kept(names), kept.account == account else { continue }
            try remove(names)
            gone += 1
        }
        return gone
    }

    /// Every token currently held in the vault, reduced to one `Entry` per token id using `kept`.
    public func entries() throws -> [ID16: Entry] {
        Dictionary(grouping: try secrets.resetProofNames(), by: \.id).compactMapValues { group in
            Self.kept(group).map { Entry($0.kind, $0.account) }
        }
    }

    /// Reads the raw 32-byte token with id `id` from the vault's own items (the check credential
    /// or any vault entry), returning nil if absent. Throws on a Keychain read or listing error
    /// when the token could not be found in another readable item.
    public func token(withID id: ID16) throws -> Data? {
        var firstError: (any Error)?
        do {
            if let raw = try check(), ResetProofName.id(of: raw) == id { return raw }
        } catch {
            firstError = error
        }
        do {
            let names = try secrets.resetProofNames().filter { $0.id == id }
            let ordered: [ResetProofName] = if let kept = Self.kept(names) {
                [kept] + names.filter { $0 != kept }
            } else {
                names
            }
            for name in ordered {
                do {
                    if let raw = try secrets.readThreeWay(.resetProof(name)).valueOrAbsent(), ResetProofName.id(of: raw) == id {
                        return raw
                    }
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
        } catch {
            if firstError == nil { firstError = error }
        }
        if let firstError { throw firstError }
        return nil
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
            if let raw = try secrets.readThreeWay(.signOutToken(id)).valueOrAbsent() { found.append(raw) }
        }
        // The places a step is about to destroy go last, so the newest in the room: a sweep that
        // finds more than the room holds never pushes out the very token its step checks for.
        if !liveSession, let raw = try secrets.readThreeWay(.session).valueOrAbsent() { found.append(raw) }
        if let raw = try check() { found.append(raw) }
        // Only a session's token (32 bytes) can be one: anything else is nothing to keep.
        for raw in found where raw.count == 32 {
            try record(raw, .found(holder(raw)), nowMs: nowMs)
        }
    }

    // MARK: The check credential (review N15)

    /// The ended session's token that asks, at each start, whether the account was deleted since.
    /// Its caller sweeps first: another token kept there goes only once the vault holds it, and
    /// throws otherwise, leaving it. Reads back the written item to verify the check credential
    /// matches `token`'s id before returning (design §7 F4, r1-12).
    public func keepCheck(_ token: Data) throws {
        guard token.count == 32, let id = ResetProofName.id(of: token) else { throw SecretStoreError.badLength }
        if let older = try check(), older != token { try ensureHeld(older) }
        try secrets.write(.endedSession, token)
        guard let verified = try check(), ResetProofName.id(of: verified) == id else {
            throw SecretStoreError.notKept
        }
    }
    public func check() throws -> Data? { try secrets.readThreeWay(.endedSession).valueOrAbsent() }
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
        return try holds(id: id)
    }

    /// Whether the vault still holds a token with id `id`, of either kind.
    public func holds(id: ID16) throws -> Bool {
        try secrets.resetProofNames().contains { $0.id == id }
    }

    /// Every name kept, one per token, the proofs at most the room: `plan` from one listing, and
    /// what it says goes, best effort (an interrupted eviction or move finishes here; review
    /// rx-adv10). Age is never read.
    private func live(nowMs: UInt64) throws -> [ResetProofName] {
        try carry(Self.plan(try secrets.resetProofNames(), nowMs: nowMs), token: nil)
    }

    /// What the vault's items become, from one listing of every name and, for `record`, what
    /// happened to one token. Pure, and a function of the tokens' facts alone: a proof's place is
    /// the server's end time of its session, so the room keeps the same proofs whatever order the
    /// steps came in, whatever a crash or a refused Keychain call left, and whatever was let go
    /// and found again (rounds rx-adv17 to rx-adv22 each found a token renewed when its place was
    /// the phone's own bookkeeping, which an eviction erased).
    struct Plan: Equatable {
        /// The event's token's new name, written before anything goes.
        var write: ResetProofName?
        /// One name per token that stays: readers take the proofs and the ones to ask about.
        var kept: [ResetProofName]
        /// Tokens that go whole (the server's no, or a proof past the room), each with every name.
        var gone: [[ResetProofName]]
        /// Names hidden behind the one kept of a token that stays (a move that did not finish).
        var hidden: [ResetProofName]
    }

    /// - One name per token: the one `kept` picks; the others are hidden and go.
    /// - The event's token: `entry` decides from its kept name. A proof's place is the server's
    ///   time; one to ask about keeps its place, and only a token not kept takes a new one.
    /// - The room: proofs only, the newest `ResetProofName.limit` by the server's time; an older
    ///   one goes whole, found again or not. Tokens to ask about have no room: only this phone's
    ///   own sessions make them, and each start's answers drain them.
    static func plan(_ raw: [ResetProofName], token id: ID16? = nil, event: Event? = nil, nowMs: UInt64) -> Plan {
        let groups = Dictionary(grouping: raw, by: \.id)
        var kept = groups.compactMapValues { Self.kept($0) }
        var hidden = groups.mapValues { names in names.filter { $0 != Self.kept(names) } }
        var write: ResetProofName?
        var gone: [ID16: [ResetProofName]] = [:]
        func drop(_ id: ID16) {
            kept[id] = nil
            hidden[id] = nil
            write = write?.id == id ? nil : write
            gone[id] = groups[id] ?? []
        }
        if let id, let event {
            let old = kept[id]
            let current = old.map { Entry($0.kind, $0.account) }
            if let next = entry(current, after: event) {
                if next != current {
                    let place: UInt64 = if next.kind == .proof, case .answered(.proof(_, let endedMs), _) = event {
                        endedMs
                    } else {
                        old?.keptAtMs ?? Self.next(after: kept.values.filter { $0.kind == .toAsk }, nowMs: nowMs)
                    }
                    let name = ResetProofName(next.kind, account: next.account, keptAtMs: place, id: id)
                    write = name
                    kept[id] = name
                    hidden[id] = groups[id] ?? []
                }
            } else {
                drop(id)
            }
        }
        let order: (ResetProofName, ResetProofName) -> Bool = { ($0.keptAtMs, $0.id.hex) < ($1.keptAtMs, $1.id.hex) }
        let proofs = kept.values.filter { $0.kind == .proof }.sorted(by: order)
        for name in proofs.prefix(max(0, proofs.count - ResetProofName.limit)) { drop(name.id) }
        return Plan(
            write: write,
            kept: kept.values.sorted(by: order),
            gone: gone.values.filter { !$0.isEmpty }.map { $0.sorted(by: order) }.sorted { order($0[0], $1[0]) },
            hidden: hidden.values.flatMap { $0 }.sorted(by: order)
        )
    }

    /// Does what `plan` says: the new name first (a failed write throws, nothing else done); then
    /// whole tokens through `remove`; then hidden names. Each after the first is best effort: what
    /// is left, the next plan decides the same way. Returns the names that stay.
    @discardableResult
    private func carry(_ plan: Plan, token: Data?) throws -> [ResetProofName] {
        if let name = plan.write, let token { try secrets.write(.resetProof(name), token) }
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

    /// A proof over one to ask about: a move writes the new name first, so the old one, kept
    /// until its delete, is never taken over it for long.
    static func rank(_ kind: ResetProofName.Kind) -> Int {
        switch kind {
        case .proof: 1
        case .toAsk: 0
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
    private func read(_ names: [ResetProofName]) throws -> [Data] {
        try names.sorted { ($0.keptAtMs, $0.id.hex) > ($1.keptAtMs, $1.id.hex) }.compactMap { name in
            guard let token = try secrets.readThreeWay(.resetProof(name)).valueOrAbsent(), ResetProofName.id(of: token) == name.id else { return nil }
            return token
        }
    }
}
