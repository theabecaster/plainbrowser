import BrowserCore
import CryptoKit
import Foundation

/// Signing and hashing, from CryptoKit only.
public enum Crypto {
    public static func sha256(_ data: some DataProtocol) -> Bytes32 { Bytes32(Data(SHA256.hash(data: data)))! }
    public static func sha512(_ data: some DataProtocol) -> Data { Data(SHA512.hash(data: data)) }

    public static func hmacSHA256(key: Data, _ data: some DataProtocol) -> Bytes32 {
        Bytes32(Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))))!
    }

    /// Signatures are never compared for equality: CryptoKit's are randomized (protocol §3).
    public static func verify(signature: Data, over message: Data, key: Bytes32) -> Bool {
        guard signature.count == 64, let k = try? Curve25519.Signing.PublicKey(rawRepresentation: key.raw) else {
            return false
        }
        return k.isValidSignature(signature, for: message)
    }

    public static func random32() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }
}

/// An Ed25519 private key as its 32-byte seed, the form the Keychain stores (protocol §4 rule 1).
public struct SigningSeed: Hashable, Sendable {
    public let seed: Data
    public let publicKey: Bytes32

    public init(seed: Data) throws {
        guard seed.count == 32 else { throw CanonicalError.badLength }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        self.seed = Data(seed)
        publicKey = Bytes32(key.publicKey.rawRepresentation)!
    }

    public init() {
        let key = Curve25519.Signing.PrivateKey()
        seed = key.rawRepresentation
        publicKey = Bytes32(key.publicKey.rawRepresentation)!
    }

    public func sign(_ message: Data) throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: seed).signature(for: message)
    }
}

/// The account key: signs device lists and nothing else (protocol §4, §5). App only.
public struct AccountKey: Hashable, Sendable {
    public let signing: SigningSeed
    public init(seed: Data) throws { signing = try SigningSeed(seed: seed) }
    public init() { signing = SigningSeed() }
    public var publicKey: Bytes32 { signing.publicKey }
}

/// A device key: signs prekeys, envelopes, commits and report manifests (protocol §4).
public struct DeviceKey: Hashable, Sendable {
    public let signing: SigningSeed
    public init(seed: Data) throws { signing = try SigningSeed(seed: seed) }
    public init() { signing = SigningSeed() }
    public var publicKey: Bytes32 { signing.publicKey }
}

/// The private half of a prekey (X25519), which opens what was sealed to it (protocol §7).
public struct PrekeyPrivate: Hashable, Sendable {
    public let raw: Data
    public let publicKey: Bytes32

    public init(raw: Data) throws {
        guard raw.count == 32 else { throw CanonicalError.badLength }
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        self.raw = Data(raw)
        publicKey = Bytes32(key.publicKey.rawRepresentation)!
    }

    public init() {
        let key = Curve25519.KeyAgreement.PrivateKey()
        raw = key.rawRepresentation
        publicKey = Bytes32(key.publicKey.rawRepresentation)!
    }

    public var prekeyID: ID16 { Identifiers.prekeyID(publicKey) }
}

// MARK: - Storage classes

/// One secret Messages keeps in the Keychain (the table of protocol §4).
public enum SecretItem: Hashable, Sendable {
    /// The account key as old builds keep it: one item, written over at each Start Fresh. Still
    /// read, and written for those builds only while it is empty or holds the key a Start Fresh
    /// just retired. Never trusted on its own.
    case accountKey(ID16)
    /// One account key in iCloud Keychain, named by its public key and never written over: with a
    /// single item, two phones that start fresh at once could leave every device with a key the
    /// server had already retired. The key that serves is the one that signs the server's list.
    case syncedAccountKey(ID16, Bytes32)
    case deviceKey
    case prekey(ID16)
    case session
    case pushSecret
    case snapshotKey
    /// Random secret keying the countdown `accountTag`, so Apple cannot link one account's devices
    /// through push-to-start. Shared with `PlainNotifications`, never synced, deleted by Sign Out.
    case countdownTagKey
    /// A Start Fresh's new account key (protocol §6), on this device only until the server takes
    /// it. Written to iCloud first, a refused replacement would overwrite the real key on the other
    /// devices.
    case pendingAccountKey(ID16)
    /// The public key the pending Start Fresh replaces, kept from the moment it is sent, so
    /// whichever path later finds the new key in the list retires the right one in iCloud Keychain.
    case pendingReplacedKey(ID16)
    /// The session token of a Sign Out the server has not confirmed: retried until it is, so the
    /// server stops pushing to this phone. One item per token, in the app's own group, so a later
    /// Sign Out (which deletes the device items) never drops an earlier one.
    case signOutToken(ID16)
    /// The token of a session another phone ended. Kept only to ask, at each start, whether the
    /// account was deleted since; then this phone erases everything. It authorizes nothing. In the
    /// app's own group, apart from the session item the extensions read.
    case endedSession
    /// The account key's seed on this device only (protocol §6A). One a scan brought never goes to
    /// iCloud Keychain, since this phone may be on someone else's Apple Account; one made here by
    /// Start Fresh has a `replacedAccountKey`. Sign Out deletes it.
    case localAccountKey(ID16)
    /// The public key a Start Fresh on this device replaced. If exactly that key reappears in
    /// iCloud Keychain (a late copy), the device writes its own key back there.
    case replacedAccountKey(ID16)
    /// The public key of the `localAccountKey` made here: the copy counts as "made" only while it
    /// is that key. So an interrupted write reads as a key a scan brought (Sign Out drops it),
    /// never the other way round.
    case madeAccountKeyID(ID16)
    /// A Start Fresh key the server may hold, kept apart when `localAccountKey` must hold another.
    /// Never written over: the server's lists cannot prove it spent (a server can sign one with a
    /// key it made). It serves again if a list it signs comes back. Only Delete Account deletes it.
    case keptAccountKey(ID16, Bytes32)
    /// An ended session's token that is, or may be, a reset proof (auth §7.8); only
    /// `ResetProofVault` touches it. A dead credential, still kept as a secret: this device only,
    /// never synced, never logged. After first unlock, so a phone that learns of the end while
    /// locked keeps it.
    case resetProof(ResetProofName)

    public enum Group: Sendable { case appOnly, shared }
    public enum Accessibility: Sendable { case whenUnlocked, whenUnlockedThisDeviceOnly, afterFirstUnlockThisDeviceOnly }

    /// `kSecAttrAccount` (protocol §4 rule 1).
    public var account: String {
        switch self {
        case .accountKey(let id): "account-key.\(id.hex)"
        case .syncedAccountKey(let id, let key): "account-key.\(id.hex).\(key.hex)"
        case .deviceKey: "device-key"
        case .prekey(let id): "prekey.\(id.hex)"
        case .session: "session"
        case .pushSecret: "push-secret"
        case .snapshotKey: "snapshot-key"
        case .countdownTagKey: "countdown-tag-key"
        case .pendingAccountKey(let id): "pending-account-key.\(id.hex)"
        case .pendingReplacedKey(let id): "pending-replaced-key.\(id.hex)"
        case .signOutToken(let id): "sign-out-token.\(id.hex)"
        case .endedSession: "ended-session"
        case .localAccountKey(let id): "local-account-key.\(id.hex)"
        case .replacedAccountKey(let id): "replaced-account-key.\(id.hex)"
        case .madeAccountKeyID(let id): "made-account-key-id.\(id.hex)"
        case .keptAccountKey(let id, let key): "kept-account-key.\(id.hex).\(key.hex)"
        case .resetProof(let name): name.itemName
        }
    }

    /// Every account key is in the app's own group, so no extension can reach it (rule 2).
    public var group: Group {
        switch self {
        case .pendingAccountKey, .pendingReplacedKey, .signOutToken, .endedSession, .localAccountKey, .replacedAccountKey, .madeAccountKeyID,
             .keptAccountKey, .resetProof:
            .appOnly
        default: isAccountKey ? .appOnly : .shared
        }
    }

    /// Account keys are `WhenUnlocked` (`ThisDeviceOnly` for this device's own copies): only
    /// foreground user actions use them. Everything else is `AfterFirstUnlockThisDeviceOnly`, so
    /// the NSE opens envelopes while the phone is locked and nothing reaches a backup or another
    /// device (rules 2 and 3).
    public var accessibility: Accessibility {
        switch self {
        case .localAccountKey, .replacedAccountKey, .madeAccountKeyID, .pendingAccountKey, .pendingReplacedKey, .keptAccountKey:
            .whenUnlockedThisDeviceOnly
        default: isAccountKey ? .whenUnlocked : .afterFirstUnlockThisDeviceOnly
        }
    }

    /// Only the account key syncs through iCloud Keychain.
    public var synchronizable: Bool { isAccountKey }

    var isAccountKey: Bool {
        switch self {
        case .accountKey, .syncedAccountKey: true
        default: false
        }
    }
}

/// A reset proof's item name (`SecretItem.resetProof`): kind, account, order (when the server ended
/// a proof's session, or this device kept one to ask about) and the first 16 bytes of the token's
/// SHA-256, so listing needs no read of a token.
public struct ResetProofName: Hashable, Sendable {
    public enum Kind: String, Sendable {
        /// The server said so.
        case proof = "reset-proof."
        /// The answer that ended the session did not say: asked at the next start.
        case toAsk = "reset-ask."
    }

    public let kind: Kind
    public let account: ID16
    public let keptAtMs: UInt64
    public let id: ID16

    public static let limit = FixedChoices.messagesResetProofLimit
    /// The tokens a Start Fresh sends.
    public static let sendLimit = FixedChoices.messagesResetProofSendLimit

    public init(_ kind: Kind = .proof, account: ID16, keptAtMs: UInt64, id: ID16) {
        self.kind = kind
        self.account = account
        self.keptAtMs = keptAtMs
        self.id = id
    }

    public init?(itemName: String) {
        guard let kind = [Kind.proof, .toAsk].first(where: { itemName.hasPrefix($0.rawValue) }) else { return nil }
        let parts = itemName.dropFirst(kind.rawValue.count).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1].count == 16,
              let account = Hex.decode(String(parts[0])).flatMap(ID16.init),
              let at = UInt64(parts[1], radix: 16),
              let id = Hex.decode(String(parts[2])).flatMap(ID16.init)
        else { return nil }
        self.init(kind, account: account, keptAtMs: at, id: id)
    }

    var itemName: String {
        let at = String(keptAtMs, radix: 16)
        return kind.rawValue + account.hex + "." + String(repeating: "0", count: 16 - at.count) + at + "." + id.hex
    }

    static func id(of token: Data) -> ID16? { ID16(Crypto.sha256(token).raw.prefix(16)) }
}

public enum SecretStoreError: Error, Equatable, Sendable {
    /// Every stored value is exactly 32 raw bytes (protocol §4 rule 1).
    case badLength
    /// An extension asked for the account key (rule 2).
    case appOnly
    case keychain(Int32)
    /// A token a step would destroy is not in the reset proof vault (`ResetProofVault.sweep`).
    case notKept
}

/// Which process a store serves. An extension never reads, writes or deletes the account key.
public enum SecretStoreProcess: Sendable { case app, appExtension }

/// The Keychain in the app and its extensions; memory in tests.
public protocol SecretStore: Sendable {
    func read(_ item: SecretItem) throws -> Data?
    func write(_ item: SecretItem, _ value: Data) throws
    func delete(_ item: SecretItem) throws
    func prekeyIDs() throws -> [ID16]
    /// Public keys of the account's own items in iCloud Keychain, read from names only.
    func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32]
    /// Accounts this device holds its own key copy for, read from names only. App only.
    func localAccountKeyAccounts() throws -> [ID16]
    /// Public keys of the account's kept keys, read from names only. App only.
    func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32]
    /// Read from names only. App only, and only `ResetProofVault` uses it.
    func resetProofNames() throws -> [ResetProofName]
    /// Pending sign-outs' token ids, read from names only: the list that names them is a file,
    /// which a reinstall deletes. App only.
    func signOutTokenIDs() throws -> [ID16]
    /// Sign Out (protocol §4 rule 4): never the account key, because deleting a synchronizable item
    /// deletes it on every device of the Apple Account.
    func deleteDeviceItems() throws
}

extension SecretStore {
    /// Delete Account (rule 4). `wholeVault` false: a later session took over this phone, so only
    /// `account`'s own entries go. Every deletion is attempted even when an earlier one throws, so
    /// the account key is never left behind; the first error is rethrown.
    public func deleteEverything(account: ID16, wholeVault: Bool = true) throws {
        var first: (any Error)?
        func attempt(_ body: () throws -> Void) {
            do { try body() } catch { if first == nil { first = error } }
        }
        if wholeVault {
            attempt { try deleteDeviceItems() }
        }
        attempt { try delete(.pendingAccountKey(account)) }
        attempt { try delete(.pendingReplacedKey(account)) }
        attempt { try delete(.localAccountKey(account)) }
        attempt { try delete(.replacedAccountKey(account)) }
        attempt { try delete(.madeAccountKeyID(account)) }
        do {
            for key in try syncedAccountKeyIDs(account) { attempt { try delete(.syncedAccountKey(account, key)) } }
        } catch {
            if first == nil { first = error }
        }
        do {
            for key in try keptAccountKeyIDs(account) { attempt { try delete(.keptAccountKey(account, key)) } }
        } catch {
            if first == nil { first = error }
        }
        if wholeVault {
            attempt { _ = try ResetProofVault(self).forget(except: nil) }
        } else {
            attempt { _ = try ResetProofVault(self).forget(account: account) }
        }
        attempt { try delete(.accountKey(account)) }
        if let first { throw first }
    }

    public func keepAside(_ key: AccountKey, account: ID16) throws {
        try write(.keptAccountKey(account, key.publicKey), key.signing.seed)
    }

    public func keptAccountKey(_ account: ID16, signing publicKey: Bytes32) throws -> AccountKey? {
        guard let key = try readThreeWay(.keptAccountKey(account, publicKey), decode: { try AccountKey(seed: $0) }).valueOrAbsent() else {
            return nil
        }
        // The item's name is derived from the key; an item that disagrees is not that key.
        return key.publicKey == publicKey ? key : nil
    }

    /// Where this device's copy of the account key came from.
    public func localAccountKey(_ account: ID16) throws -> LocalAccountKey? {
        guard let key = try readThreeWay(.localAccountKey(account), decode: { try AccountKey(seed: $0) }).valueOrAbsent() else {
            return nil
        }
        if let replaced = try readThreeWay(.replacedAccountKey(account)).valueOrAbsent().flatMap(Bytes32.init),
           try readThreeWay(.madeAccountKeyID(account)).valueOrAbsent().flatMap(Bytes32.init) == key.publicKey
        {
            return LocalAccountKey(key: key, provenance: .made(replaced: replaced))
        }
        return LocalAccountKey(key: key, provenance: .joined)
    }

    /// Keeps a key a scan brought: device-only, never synced.
    public func storeJoined(_ key: AccountKey, account: ID16) throws {
        try delete(.madeAccountKeyID(account))
        try delete(.replacedAccountKey(account))
        try write(.localAccountKey(account), key.signing.seed)
    }

    /// Keeps a key this device made by Start Fresh, with the key it replaced.
    public func storeMade(_ key: AccountKey, replacing old: Bytes32, account: ID16) throws {
        try write(.replacedAccountKey(account), old.raw)
        try write(.madeAccountKeyID(account), key.publicKey.raw)
        try write(.localAccountKey(account), key.signing.seed)
    }

    /// Held here until the server takes it.
    public func storePending(_ key: AccountKey, replacing old: Bytes32, account: ID16) throws {
        try write(.pendingReplacedKey(account), old.raw)
        try write(.pendingAccountKey(account), key.signing.seed)
    }

    /// `replaces` is nil when an old build stored the key.
    public func pendingAccountKey(_ account: ID16) throws -> (key: AccountKey, replaces: Bytes32?)? {
        guard let key = try readThreeWay(.pendingAccountKey(account), decode: { try AccountKey(seed: $0) }).valueOrAbsent() else {
            return nil
        }
        return (key, try readThreeWay(.pendingReplacedKey(account)).valueOrAbsent().flatMap(Bytes32.init))
    }

    public func deletePendingAccountKey(_ account: ID16) throws {
        try delete(.pendingAccountKey(account))
        try delete(.pendingReplacedKey(account))
    }

    public func deleteLocalAccountKey(_ account: ID16) throws {
        try delete(.localAccountKey(account))
        try delete(.replacedAccountKey(account))
        try delete(.madeAccountKeyID(account))
    }

    /// Drops this device's copy of the account's key where nothing needs it. A made key iCloud
    /// Keychain does not hold stays until a list read proves what it is (protocol §6A rule 6).
    public func dropSettledLocalCopy(_ account: ID16) throws {
        guard let local = try localAccountKey(account) else { return }
        let settled: Bool = switch local.provenance {
        case .joined: true
        case .made: try accountKey(account, signing: local.key.publicKey) != nil
        }
        if settled { try deleteLocalAccountKey(account) }
    }

    /// Every account key iCloud Keychain holds for the account: its own items, then the old builds'
    /// item, each key once.
    public func accountKeys(_ account: ID16) throws -> [AccountKey] {
        var keys = try syncedAccountKeyIDs(account).compactMap { id -> AccountKey? in
            guard let key = try readThreeWay(.syncedAccountKey(account, id), decode: { try AccountKey(seed: $0) }).valueOrAbsent() else {
                return nil
            }
            // The item's name is derived from the key; an item that disagrees is not that key.
            return key.publicKey == id ? key : nil
        }
        if let legacy = try readThreeWay(.accountKey(account), decode: { try AccountKey(seed: $0) }).valueOrAbsent(),
           !keys.contains(where: { $0.publicKey == legacy.publicKey })
        {
            keys.append(legacy)
        }
        return keys
    }

    public func accountKey(_ account: ID16, signing publicKey: Bytes32) throws -> AccountKey? {
        if let key = try readThreeWay(.syncedAccountKey(account, publicKey), decode: { try AccountKey(seed: $0) }).valueOrAbsent(),
           key.publicKey == publicKey
        {
            return key
        }
        if let legacy = try readThreeWay(.accountKey(account), decode: { try AccountKey(seed: $0) }).valueOrAbsent(),
           legacy.publicKey == publicKey
        {
            return legacy
        }
        return nil
    }

    /// Puts an account key into iCloud Keychain under its own item. The old builds' item gets it
    /// too only while empty or holding `retired`, a key the server is known to have retired (best
    /// effort).
    public func store(_ key: AccountKey, account: ID16, retiring retired: Bytes32? = nil) throws {
        try write(.syncedAccountKey(account, key.publicKey), key.signing.seed)
        do {
            let raw = try read(.accountKey(account))
            if raw == nil || (retired != nil && raw.flatMap({ try? AccountKey(seed: $0) })?.publicKey == retired) {
                try? write(.accountKey(account), key.signing.seed)
            }
        } catch {}
    }

    /// Takes a retired key out of iCloud Keychain, on every device. The old builds' item is left:
    /// it may hold a newer key.
    public func forgetRetiredAccountKey(_ publicKey: Bytes32, account: ID16) throws {
        try delete(.syncedAccountKey(account, publicKey))
    }

    public func deviceKey() throws -> DeviceKey? {
        try readThreeWay(.deviceKey, decode: { try DeviceKey(seed: $0) }).valueOrAbsent()
    }

    public func prekey(_ id: ID16) throws -> PrekeyPrivate? {
        guard let key = try readThreeWay(.prekey(id), decode: { try PrekeyPrivate(raw: $0) }).valueOrAbsent() else {
            return nil
        }
        // The item's name is derived from the key; an item that disagrees is not that prekey.
        return key.prekeyID == id ? key : nil
    }

    public func store(_ key: DeviceKey) throws { try write(.deviceKey, key.signing.seed) }
    public func store(_ key: PrekeyPrivate) throws { try write(.prekey(key.prekeyID), key.raw) }
}

public struct LocalAccountKey: Sendable {
    public enum Provenance: Equatable, Sendable {
        /// Let in by a scan: never written to iCloud Keychain.
        case joined
        /// Made here by Start Fresh, replacing `replaced`.
        case made(replaced: Bytes32)
    }

    public let key: AccountKey
    public let provenance: Provenance
}

/// For tests and previews, with the Keychain store's rules.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SecretItem: Data]
    private let process: SecretStoreProcess

    public init(process: SecretStoreProcess = .app) {
        self.process = process
        items = [:]
    }

    /// A second process over the same items.
    private init(sharing other: InMemorySecretStore, process: SecretStoreProcess) {
        self.process = process
        items = [:]
        backing = other.backing ?? other
    }

    private var backing: InMemorySecretStore?

    public func view(as process: SecretStoreProcess) -> InMemorySecretStore {
        InMemorySecretStore(sharing: self, process: process)
    }

    private func withItems<T>(_ body: (inout [SecretItem: Data]) throws -> T) rethrows -> T {
        let owner = backing ?? self
        owner.lock.lock()
        defer { owner.lock.unlock() }
        return try body(&owner.items)
    }

    private func check(_ item: SecretItem) throws {
        if item.group == .appOnly, process == .appExtension { throw SecretStoreError.appOnly }
    }

    /// Tests: a read this answers true for fails as the Keychain's can.
    public var refusesRead: (@Sendable (SecretItem) -> Bool)?

    public func read(_ item: SecretItem) throws -> Data? {
        try check(item)
        if (backing ?? self).refusesRead?(item) == true { throw SecretStoreError.keychain(-25308) }
        return withItems { $0[item] }
    }

    /// Tests: a write this answers true for fails as the Keychain's does on a locked phone.
    public var refusesWrite: (@Sendable (SecretItem) -> Bool)?

    public func write(_ item: SecretItem, _ value: Data) throws {
        try check(item)
        guard value.count == 32 else { throw SecretStoreError.badLength }
        if (backing ?? self).refusesWrite?(item) == true { throw SecretStoreError.keychain(-25308) }
        withItems { $0[item] = Data(value) }
    }

    /// Tests: a delete this answers true for fails as the Keychain's can.
    public var refusesDelete: (@Sendable (SecretItem) -> Bool)?

    public func delete(_ item: SecretItem) throws {
        try check(item)
        if (backing ?? self).refusesDelete?(item) == true { throw SecretStoreError.keychain(-25308) }
        withItems { $0[item] = nil }
    }

    public func prekeyIDs() throws -> [ID16] {
        withItems { items in
            items.keys.compactMap { if case .prekey(let id) = $0 { id } else { nil } }.sorted()
        }
    }

    public func localAccountKeyAccounts() throws -> [ID16] {
        if process == .appExtension { throw SecretStoreError.appOnly }
        return withItems { items in
            items.keys.compactMap { if case .localAccountKey(let id) = $0 { id } else { nil } }.sorted { $0.hex < $1.hex }
        }
    }

    public func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] {
        if process == .appExtension { throw SecretStoreError.appOnly }
        return withItems { items in
            items.keys.compactMap { if case .syncedAccountKey(account, let key) = $0 { key } else { nil } }.sorted { $0.hex < $1.hex }
        }
    }

    public func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] {
        if process == .appExtension { throw SecretStoreError.appOnly }
        return withItems { items in
            items.keys.compactMap { if case .keptAccountKey(account, let key) = $0 { key } else { nil } }.sorted { $0.hex < $1.hex }
        }
    }

    /// Tests: asked once per listing of the reset-proof names; true fails that listing.
    public var refusesListing: (@Sendable () -> Bool)?

    public func resetProofNames() throws -> [ResetProofName] {
        if process == .appExtension { throw SecretStoreError.appOnly }
        if (backing ?? self).refusesListing?() == true { throw SecretStoreError.keychain(-25308) }
        return withItems { items in
            items.keys.compactMap { if case .resetProof(let name) = $0 { name } else { nil } }.sorted { $0.itemName < $1.itemName }
        }
    }

    /// Tests: asked once per listing of pending sign-out token ids; true fails that listing.
    public var refusesSignOutListing: (@Sendable () -> Bool)?

    public func signOutTokenIDs() throws -> [ID16] {
        if process == .appExtension { throw SecretStoreError.appOnly }
        if (backing ?? self).refusesSignOutListing?() == true { throw SecretStoreError.keychain(-25308) }
        return withItems { items in
            items.keys.compactMap { if case .signOutToken(let id) = $0 { id } else { nil } }.sorted { $0.hex < $1.hex }
        }
    }

    /// Tests: called as `deleteDeviceItems` begins.
    public var beforeDeviceItemsDeleted: (@Sendable () -> Void)?

    public func deleteDeviceItems() throws {
        beforeDeviceItemsDeleted?()
        // The app's own group keeps the account key, a pending one and pending sign-outs.
        withItems { items in items = items.filter { $0.key.synchronizable || $0.key.group == .appOnly } }
    }
}
