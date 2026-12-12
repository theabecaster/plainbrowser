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

    let secrets: any SecretStore

    /// The account a token is kept under when this phone no longer knows whose it was (a pending
    /// sign-out, a reinstall's old session): the server's answer names it.
    public static let unknownAccount = ID16(Data(repeating: 0, count: 16))!

    public init(_ secrets: any SecretStore) { self.secrets = secrets }

    // MARK: Ended tokens

    /// Records what an ended token is worth before its caller lets go of it: a proof is kept, an
    /// unknown one kept to ask about, and anything else needs nothing. Once per token.
    public func record(_ token: Data, _ verdict: Verdict, nowMs: UInt64) throws {
        guard token.count == 32, let id = ResetProofName.id(of: token) else { throw SecretStoreError.badLength }
        let names = try live(nowMs: nowMs)
        switch verdict {
        case .notProof:
            break
        case .proof(let account):
            // Once per token, whichever account an answer names: a token is one account's, so a
            // later answer naming another is not believed over the first, and never takes a
            // second place in the room, which would push out another proof (review rx-adv12).
            if !names.contains(where: { $0.kind == .proof && $0.id == id }) {
                // A token asked about keeps its place in the order: promoting it never makes it
                // newer than tokens kept after it (review rx-code10).
                let place = names.first(where: { $0.kind == .toAsk && $0.id == id })?.keptAtMs ?? Self.next(after: names, nowMs: nowMs)
                try add(token, ResetProofName(.proof, account: account, keptAtMs: place, id: id), among: names)
            }
        case .unknown(let account):
            // A token the server already named a proof needs no asking. One kept under no account
            // takes the account the server names, in its place in the order: written under it
            // first, then the old name goes (inventory row T9: until the server names it).
            if let kept = names.first(where: { $0.id == id }) {
                if kept.kind == .toAsk, kept.account == Self.unknownAccount, account != Self.unknownAccount {
                    let named = ResetProofName(.toAsk, account: account, keptAtMs: kept.keptAtMs, id: id)
                    try add(token, named, among: names.filter { $0.itemName != kept.itemName })
                    try? secrets.delete(.resetProof(kept))
                }
                return
            }
            try add(token, ResetProofName(.toAsk, account: account, keptAtMs: Self.next(after: names, nowMs: nowMs), id: id), among: names)
        }
        // Answered now: nothing is left to ask about it. The server's no ends a proof kept
        // earlier too (one past its 90 days; review rx-adv6).
        if case .unknown = verdict { return }
        let proven: ID16? = if case .proof(let account) = verdict { account } else { nil }
        for name in names where name.id == id && (name.kind == .toAsk || (proven == nil && name.kind == .proof)) {
            try? secrets.delete(.resetProof(name))
        }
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
        var gone = 0
        for name in try secrets.resetProofNames() where name.account != account && (account == nil || name.account != Self.unknownAccount) {
            try secrets.delete(.resetProof(name))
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
    /// `owner`: whose a token in the session's item or the check is, when this phone knows it for
    /// that very token (a session file can be another session's, review rx-adv16); otherwise,
    /// and for a pending sign-out's, the server's to say. Throws when a place could not be read
    /// or a token kept.
    public func sweep(owner: (Data) -> ID16?, liveSession: Bool, nowMs: UInt64) throws {
        var found: [(Data, ID16)] = []
        for id in try secrets.signOutTokenIDs() {
            if let raw = try secrets.read(.signOutToken(id)) { found.append((raw, Self.unknownAccount)) }
        }
        // The places a step is about to destroy go last, so the newest in the room: a sweep that
        // finds more than the room holds never pushes out the very token its step checks for.
        if !liveSession, let raw = try secrets.read(.session) { found.append((raw, owner(raw) ?? Self.unknownAccount)) }
        if let raw = try check() { found.append((raw, owner(raw) ?? Self.unknownAccount)) }
        // Only a session's token (32 bytes) can be one: anything else is nothing to keep.
        for (raw, owner) in found where raw.count == 32 {
            try record(raw, .unknown(owner), nowMs: nowMs)
        }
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

    /// Every name kept, past an interrupted eviction too: the oldest of a kind beyond the room go
    /// again here, best effort (review rx-adv10). Age is never read: the time a name was kept only
    /// orders the room.
    private func live(nowMs: UInt64) throws -> [ResetProofName] {
        var names = try secrets.resetProofNames()
        for kind in [ResetProofName.Kind.proof, .toAsk] {
            let same = names.filter { $0.kind == kind }.sorted { ($0.keptAtMs, $0.itemName) < ($1.keptAtMs, $1.itemName) }
            for old in same.prefix(max(0, same.count - ResetProofName.limit)) where (try? secrets.delete(.resetProof(old))) != nil {
                names.removeAll { $0 == old }
            }
        }
        return names
    }

    /// Writes a name's token, the oldest of its kind going first when the room is full, the new
    /// name counted in its place: a promoted token older than the eight kept is the one that goes,
    /// never a newer proof (review rx-code11, rx-adv11). The write comes first, so a full room
    /// never costs a newer token. The eviction is best effort: the next read finishes it (`live`),
    /// and a delete the Keychain keeps refusing never stops a sign-out from keeping its token.
    private func add(_ token: Data, _ name: ResetProofName, among names: [ResetProofName]) throws {
        try secrets.write(.resetProof(name), token)
        let same = (names.filter { $0.kind == name.kind } + [name]).sorted { ($0.keptAtMs, $0.itemName) < ($1.keptAtMs, $1.itemName) }
        for old in same.prefix(max(0, same.count - ResetProofName.limit)) { try? secrets.delete(.resetProof(old)) }
    }

    /// Each name's token, newest first, checked against its name.
    private func read(_ names: [ResetProofName], limit: Int = ResetProofName.limit) throws -> [Data] {
        try names.sorted { ($0.keptAtMs, $0.itemName) > ($1.keptAtMs, $1.itemName) }.prefix(limit).compactMap { name in
            guard let token = try secrets.read(.resetProof(name)), ResetProofName.id(of: token) == name.id else { return nil }
            return token
        }
    }
}
