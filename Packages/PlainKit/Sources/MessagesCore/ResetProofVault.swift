import Foundation

/// The one owner of this device's ended session tokens (auth §7.8): the "Sign in again" check
/// credential (`SecretItem.endedSession`), the reset proofs and the tokens still to ask about
/// (`SecretItem.resetProof`). No other code touches those items.
///
/// A token that may be a proof leaves the device only on the server's word that it is not one, as a
/// proof older than the 8 newest by the server's time, on Delete Account, or when another account
/// signs in. Never on the phone's clock: a clock set wrong, then right, would drop a proof the
/// server still takes. Every function does all it says or throws having lost nothing; its caller
/// then keeps the token where it is and tries again. A Keychain error is never read as "no proof".
public struct ResetProofVault: Sendable {
    public enum Verdict: Equatable, Sendable {
        /// The first Start Fresh of a run ended it: a proof for the account named.
        case proof(ID16)
        /// The answer did not say (a bare `session_invalid`): asked at the next start.
        case unknown(ID16)
        /// The server said why it ended, and it is no proof.
        case notProof
    }

    /// What this phone's own files say of a token. With the server's word, the only input to
    /// `entry`.
    public struct Holder: Equatable, Sendable {
        /// The account the session's file names; nil when there is no file.
        public var fileAccount: ID16?
        /// The file names this very token (its `tokenID`).
        public var fileNamesToken: Bool
        public var fileNamesSignedIn: Bool

        public init(fileAccount: ID16? = nil, fileNamesToken: Bool = false, fileNamesSignedIn: Bool = false) {
            self.fileAccount = fileAccount
            self.fileNamesToken = fileNamesToken
            self.fileNamesSignedIn = fileNamesSignedIn
        }

        /// No file, or nothing it says of this token.
        public static let none = Holder()

        /// Whose the token is by this phone's files alone; for a token the file does not name, the
        /// server's to say.
        var owner: ID16 { fileNamesToken ? fileAccount ?? ResetProofVault.unknownAccount : ResetProofVault.unknownAccount }
    }

    public enum Word: Equatable, Sendable {
        /// A proof of the first Start Fresh of a run, with the server's time when it ended the
        /// session: the proof's place in the order, which no step on the phone can renew.
        case proof(ID16, endedMs: UInt64)
        /// A bare `session_invalid` racing a Start Fresh, an unreadable answer, or a "proof" that
        /// does not say whose: asked again at the next start.
        case cannotSay
        case no
    }

    /// A sweep found the token in one of the places, or the server answered about it.
    public enum Event: Equatable, Sendable {
        case found(Holder)
        case answered(Word, Holder)
    }

    public struct Entry: Equatable, Sendable {
        public var kind: ResetProofName.Kind
        public var account: ID16

        public init(_ kind: ResetProofName.Kind, _ account: ID16) {
            self.kind = kind
            self.account = account
        }
    }

    /// The one place that decides what the vault keeps of a token, and under which account. Pure,
    /// and every path that records a token comes here, so whose a token is never depends on which
    /// path heard it.
    /// - Found, or the server could not say: kept to ask about, under the file's account when the
    ///   file names that very token, else under none.
    /// - The server's no: nothing is kept.
    /// - The server's proof: kept under its account, in the place the token had. A later answer
    ///   naming another account is not believed. A file that says another account is signed in
    ///   keeps no new proof of this one, but never drops one already kept. A file that names
    ///   another account but cannot say who is signed in leaves the token to ask about, under the
    ///   account the server named.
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

    /// For a token this phone cannot place (a pending sign-out, a reinstall's old session): the
    /// server's answer names its account.
    public static let unknownAccount = ID16(Data(repeating: 0, count: 16))!

    public init(_ secrets: any SecretStore) { self.secrets = secrets }

    // MARK: Ended tokens

    /// Records what happened to an ended token before its caller lets go of it. Throws, having
    /// changed nothing, when the listing or the new name's write fails.
    public func record(_ token: Data, _ event: Event, nowMs: UInt64) throws {
        guard token.count == 32, let id = ResetProofName.id(of: token) else { throw SecretStoreError.badLength }
        try carry(Self.plan(try secrets.resetProofNames(), token: id, event: event, nowMs: nowMs), token: token)
    }

    /// `record` for a verdict already reached.
    public func record(_ token: Data, _ verdict: Verdict, nowMs: UInt64) throws {
        let event: Event = switch verdict {
        case .proof(let account): .answered(.proof(account, endedMs: nowMs), .none)
        case .unknown(let account): .found(Holder(fileAccount: account, fileNamesToken: true))
        case .notProof: .answered(.no, .none)
        }
        try record(token, event, nowMs: nowMs)
    }

    /// Newest first.
    public func toAsk(nowMs: UInt64) throws -> [Data] {
        try read(try live(nowMs: nowMs).filter { $0.kind == .toAsk })
    }

    /// Every token kept, the proofs too: each start asks about them all, so a proof the server no
    /// longer takes goes on its word.
    public func toCheck(nowMs: UInt64) throws -> [Data] {
        let names = try live(nowMs: nowMs)
        return try read(names.filter { $0.kind == .toAsk }) + read(names.filter { $0.kind == .proof })
    }

    /// What a Start Fresh sends (auth §7.8): the account's proofs, then the tokens still to ask
    /// about that may be its, each newest first, at most `ResetProofName.sendLimit`. The proofs
    /// fill at most half, so they never push out the current run's token.
    public func startFreshTokens(_ account: ID16, nowMs: UInt64) throws -> [Data] {
        let (proofs, toAsk) = try startFreshCandidates(account, nowMs: nowMs)
        var seen = Set<Data>()
        return (proofs + toAsk).filter { seen.insert($0).inserted }.prefix(ResetProofName.sendLimit).map { $0 }
    }

    /// `startFreshTokens` without its limit.
    public func startFreshCandidates(_ account: ID16, nowMs: UInt64) throws -> (proofs: [Data], toAsk: [Data]) {
        let names = try live(nowMs: nowMs)
        let proofs = try read(names.filter { $0.kind == .proof && $0.account == account })
        let toAsk = try read(names.filter { $0.kind == .toAsk && ($0.account == account || $0.account == Self.unknownAccount) })
        return (proofs, toAsk)
    }

    /// Newest first. A Keychain error throws: a proof that could not be read is never sent as none.
    public func proofs(_ account: ID16, nowMs: UInt64) throws -> [Data] {
        try read(try live(nowMs: nowMs).filter { $0.kind == .proof && $0.account == account })
    }

    /// Deletes everything but the account's entries (nil: all of them). `preserving` keeps `.toAsk`
    /// entries for tokens that still need their proven owner (pending sign-outs waiting to upload);
    /// ignored when `account` is nil. Returns how many went.
    @discardableResult
    public func forget(except account: ID16?, preserving: Set<ID16> = []) throws -> Int {
        // A token whose account is unknown stays until the server names it, except on Delete
        // Account (nil).
        var gone = 0
        for names in Dictionary(grouping: try secrets.resetProofNames(), by: \.id).values {
            guard let kept = Self.kept(names), kept.account != account, account == nil || kept.account != Self.unknownAccount else { continue }
            if account != nil, kept.kind == .toAsk, preserving.contains(kept.id) { continue }
            try remove(names)
            gone += 1
        }
        return gone
    }

    /// For a Delete Account retried after a later session took over this phone: other accounts' and
    /// unknown-account entries stay. Returns how many went.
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

    public func entries() throws -> [ID16: Entry] {
        Dictionary(grouping: try secrets.resetProofNames(), by: \.id).compactMapValues { group in
            Self.kept(group).map { Entry($0.kind, $0.account) }
        }
    }

    /// From the check credential or any vault entry. Throws on a Keychain error when no other
    /// readable item held the token.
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

    /// Takes every place a build of Plain has kept a session's token into the vault: the session's
    /// item (unless `liveSession`), the check credential, and every pending sign-out's token, found
    /// by its item, since the list that names them is a file a reinstall deletes. Every step that
    /// can destroy one of those places sweeps first and destroys nothing when the sweep throws.
    public func sweep(holder: (Data) -> Holder, liveSession: Bool, nowMs: UInt64) throws {
        var found: [Data] = []
        for id in try secrets.signOutTokenIDs() {
            if let raw = try secrets.readThreeWay(.signOutToken(id)).valueOrAbsent() { found.append(raw) }
        }
        // The places a step is about to destroy go last, so they are the newest in the room and
        // never pushed out by the sweep itself.
        if !liveSession, let raw = try secrets.readThreeWay(.session).valueOrAbsent() { found.append(raw) }
        if let raw = try check() { found.append(raw) }
        // Only 32 bytes can be a session's token.
        for raw in found where raw.count == 32 {
            try record(raw, .found(holder(raw)), nowMs: nowMs)
        }
    }

    // MARK: The check credential (review N15)

    /// Keeps the ended session's token that asks, at each start, whether the account was deleted
    /// since. The caller sweeps first: another token kept there goes only once the vault holds it;
    /// otherwise this throws and leaves it.
    public func keepCheck(_ token: Data) throws {
        guard token.count == 32, let id = ResetProofName.id(of: token) else { throw SecretStoreError.badLength }
        if let older = try check(), older != token { try ensureHeld(older) }
        try secrets.write(.endedSession, token)
        guard let verified = try check(), ResetProofName.id(of: verified) == id else {
            throw SecretStoreError.notKept
        }
    }
    public func check() throws -> Data? { try secrets.readThreeWay(.endedSession).valueOrAbsent() }
    /// Only when the server answered about it, or on Delete Account.
    public func dropCheck() throws { try secrets.delete(.endedSession) }

    /// The check goes once the vault holds its token (the caller swept); otherwise it stays, and
    /// this throws.
    public func releaseCheck() throws {
        guard let token = try check() else { return }
        try ensureHeld(token)
        try secrets.delete(.endedSession)
    }

    /// Throws unless the vault holds `token`: a step may destroy only what the vault took.
    public func ensureHeld(_ token: Data) throws {
        guard token.count == 32 else { return }
        guard try holds(token) else { throw SecretStoreError.notKept }
    }

    // MARK: Private

    /// After every name kept, whatever the clock says: a clock set back would put the newest last,
    /// out of the room.
    static func next(after names: [ResetProofName], nowMs: UInt64) -> UInt64 {
        max(nowMs, (names.map(\.keptAtMs).max() ?? 0) + 1)
    }

    public func holdsProof(_ token: Data) throws -> Bool {
        guard let id = ResetProofName.id(of: token) else { return false }
        return try secrets.resetProofNames().contains { $0.kind == .proof && $0.id == id }
    }

    public func holds(_ token: Data) throws -> Bool {
        guard let id = ResetProofName.id(of: token) else { return false }
        return try holds(id: id)
    }

    public func holds(id: ID16) throws -> Bool {
        try secrets.resetProofNames().contains { $0.id == id }
    }

    /// One name per token, from one listing. What `plan` says goes is deleted, best effort: an
    /// interrupted eviction or move finishes here.
    private func live(nowMs: UInt64) throws -> [ResetProofName] {
        try carry(Self.plan(try secrets.resetProofNames(), nowMs: nowMs), token: nil)
    }

    /// What the vault's items become. Pure, and a function of the tokens' facts alone: a proof's
    /// place is the server's end time of its session, never the phone's own bookkeeping, which an
    /// eviction erases. So the room keeps the same proofs whatever order the steps came in and
    /// whatever a crash or a refused Keychain call left.
    struct Plan: Equatable {
        /// Written before anything goes.
        var write: ResetProofName?
        var kept: [ResetProofName]
        /// Tokens that go whole, each with every name.
        var gone: [[ResetProofName]]
        /// Names hidden behind the one kept of a token that stays (a move that did not finish).
        var hidden: [ResetProofName]
    }

    /// - One name per token: the one `kept` picks; the others are hidden and go.
    /// - The event's token: `entry` decides from its kept name. One to ask about keeps its place;
    ///   only a token not kept takes a new one.
    /// - The room: proofs only, the newest `ResetProofName.limit` by the server's time. Tokens to
    ///   ask about have no limit: only this phone's own sessions make them, and each start's
    ///   answers drain them.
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

    /// The new name first (a failed write throws, nothing else done), then whole tokens, then
    /// hidden names. Each after the first is best effort: the next plan decides what is left the
    /// same way. Returns the names that stay.
    @discardableResult
    private func carry(_ plan: Plan, token: Data?) throws -> [ResetProofName] {
        if let name = plan.write, let token { try secrets.write(.resetProof(name), token) }
        for names in plan.gone { try? remove(names) }
        for name in plan.hidden { try? secrets.delete(.resetProof(name)) }
        return plan.kept
    }

    /// A proof first, else one under an account, else the first.
    static func keeps(_ a: ResetProofName, over b: ResetProofName) -> Bool {
        if a.kind != b.kind { return rank(a.kind) > rank(b.kind) }
        if (a.account == unknownAccount) != (b.account == unknownAccount) { return b.account == unknownAccount }
        return true
    }

    /// A move writes the new name first, so the old one may stand beside it until its delete.
    static func rank(_ kind: ResetProofName.Kind) -> Int {
        switch kind {
        case .proof: 1
        case .toAsk: 0
        }
    }

    /// The same order `live` reads them in.
    static func kept(_ names: [ResetProofName]) -> ResetProofName? {
        names.sorted { $0.itemName < $1.itemName }.reduce(nil as ResetProofName?) { best, name in
            guard let best else { return name }
            return keeps(best, over: name) ? best : name
        }
    }

    /// Hidden names first and the kept one last: a delete that fails stops there, so a hidden name
    /// never stands alone.
    private func remove(_ names: [ResetProofName]) throws {
        guard let kept = Self.kept(names) else { return }
        for name in names where name != kept { try secrets.delete(.resetProof(name)) }
        try secrets.delete(.resetProof(kept))
    }

    private func read(_ names: [ResetProofName]) throws -> [Data] {
        try names.sorted { ($0.keptAtMs, $0.id.hex) > ($1.keptAtMs, $1.id.hex) }.compactMap { name in
            guard let token = try secrets.readThreeWay(.resetProof(name)).valueOrAbsent(), ResetProofName.id(of: token) == name.id else { return nil }
            return token
        }
    }
}
