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

    /// Records what happened to an ended token before its caller lets go of it, as `entry`
    /// decides. The new name is written first, in the place the token had; then every other name
    /// of the token goes, best effort (one a failed delete left goes the next time). Throws, having
    /// changed nothing the caller relies on, when the vault cannot be read or the name written.
    public func record(_ token: Data, _ event: Event, nowMs: UInt64) throws {
        guard token.count == 32, let id = ResetProofName.id(of: token) else { throw SecretStoreError.badLength }
        let names = try live(nowMs: nowMs)
        // Every name of the token, the ones `live` hides too (a move that could not finish).
        let mine = try secrets.resetProofNames().filter { $0.id == id }
        let kept = names.first { $0.id == id }
        let current = kept.map { Entry($0.kind, $0.account) }
        let next = Self.entry(current, after: event)
        guard let next else {
            // Nothing kept: its hidden names go before the one `live` keeps, so a delete that fails
            // never leaves a hidden name standing alone, to come back as a token of its own and
            // take another's place (reviews rx-code18, rx-adv18).
            try? remove(mine)
            return
        }
        var stays = kept
        if next != current {
            // A token asked about keeps its place in the order: promoting or naming it never makes
            // it newer than tokens kept after it (review rx-code10).
            let name = ResetProofName(next.kind, account: next.account, keptAtMs: kept?.keptAtMs ?? Self.next(after: names, nowMs: nowMs), id: id)
            try add(token, name, among: names.filter { $0.id != id })
            stays = name
        }
        // The rest are hidden behind the name that stays: best effort, in any order.
        for old in mine where old != stays { try? secrets.delete(.resetProof(old)) }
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
        if !liveSession, let raw = try secrets.read(.session) { found.append(raw) }
        if let raw = try check() { found.append(raw) }
        // Only a session's token (32 bytes) can be one: anything else is nothing to keep.
        for raw in found where raw.count == 32 {
            try record(raw, .found(holder(raw)), nowMs: nowMs)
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
        // One name per token. A move `record` could not finish (a crash, or a refused delete,
        // between writing the new name and deleting the old) leaves two: the one `record` keeps
        // stays, the other goes, best effort, and never takes a place in the room from another
        // token (review rx-adv17).
        var names: [ResetProofName] = []
        for name in try secrets.resetProofNames().sorted(by: { $0.itemName < $1.itemName }) {
            guard let i = names.firstIndex(where: { $0.id == name.id }) else {
                names.append(name)
                continue
            }
            let keepsFirst = Self.keeps(names[i], over: name)
            let drop = keepsFirst ? name : names[i]
            if !keepsFirst { names[i] = name }
            try? secrets.delete(.resetProof(drop))
        }
        for kind in [ResetProofName.Kind.proof, .toAsk] {
            let same = names.filter { $0.kind == kind }.sorted { ($0.keptAtMs, $0.itemName) < ($1.keptAtMs, $1.itemName) }
            guard same.count > ResetProofName.limit else { continue }
            // A listing that fails evicts nothing this time: a name is dropped from what this
            // returns only once all of its token's names are gone (review rx-code19).
            guard let raw = try? secrets.resetProofNames() else { continue }
            for old in same.prefix(same.count - ResetProofName.limit) {
                let all = raw.filter { $0.id == old.id }
                guard !all.isEmpty, (try? remove(all)) != nil else { continue }
                names.removeAll { $0.id == old.id }
            }
        }
        return names
    }

    /// Of two names of one token, whether `a` is the one to keep: a proof, else one under an
    /// account, else the first.
    static func keeps(_ a: ResetProofName, over b: ResetProofName) -> Bool {
        if a.kind != b.kind { return a.kind == .proof }
        if (a.account == unknownAccount) != (b.account == unknownAccount) { return b.account == unknownAccount }
        return true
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

    /// Writes a name's token, the oldest of its kind going first when the room is full, the new
    /// name counted in its place: a promoted token older than the eight kept is the one that goes,
    /// never a newer proof (review rx-code11, rx-adv11). The write comes first, so a full room
    /// never costs a newer token. The eviction is best effort: the next read finishes it (`live`),
    /// and a delete the Keychain keeps refusing never stops a sign-out from keeping its token.
    private func add(_ token: Data, _ name: ResetProofName, among names: [ResetProofName]) throws {
        try secrets.write(.resetProof(name), token)
        let same = (names.filter { $0.kind == name.kind } + [name]).sorted { ($0.keptAtMs, $0.itemName) < ($1.keptAtMs, $1.itemName) }
        let evicted = same.prefix(max(0, same.count - ResetProofName.limit))
        // A listing that fails evicts nothing now; the next `live` does it.
        guard !evicted.isEmpty, let raw = try? secrets.resetProofNames() else { return }
        for old in evicted { try? remove(raw.filter { $0.id == old.id }) }
    }

    /// Each name's token, newest first, checked against its name.
    private func read(_ names: [ResetProofName], limit: Int = ResetProofName.limit) throws -> [Data] {
        try names.sorted { ($0.keptAtMs, $0.itemName) > ($1.keptAtMs, $1.itemName) }.prefix(limit).compactMap { name in
            guard let token = try secrets.read(.resetProof(name)), ResetProofName.id(of: token) == name.id else { return nil }
            return token
        }
    }
}
