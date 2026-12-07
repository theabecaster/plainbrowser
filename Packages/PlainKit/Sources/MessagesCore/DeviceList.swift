import Foundation

/// A device list, `DL` of protocol §5: the devices of one account, signed by its account key.
public struct DeviceList: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let deviceID: ID16
        public let deviceKey: Bytes32
        /// The list version in which this device first appeared.
        public let addedIn: UInt64

        public init(deviceID: ID16, deviceKey: Bytes32, addedIn: UInt64) {
            self.deviceID = deviceID
            self.deviceKey = deviceKey
            self.addedIn = addedIn
        }
    }

    public let accountID: ID16
    public let accountKey: Bytes32
    public let version: UInt64
    public let prevHash: Bytes32
    public let issuedAt: UInt64
    /// Sorted by device id, unique, 1 to 5.
    public let devices: [Entry]

    static let label = "plain.devicelist.v1"

    /// Sorts the devices; throws when the list cannot be encoded (no device, more than 5, a
    /// repeated id, version 0).
    public init(
        accountID: ID16, accountKey: Bytes32, version: UInt64, prevHash: Bytes32, issuedAt: UInt64, devices: [Entry]
    ) throws {
        let sorted = devices.sorted { $0.deviceID < $1.deviceID }
        try Self.check(version: version, prevHash: prevHash, devices: sorted)
        self.accountID = accountID
        self.accountKey = accountKey
        self.version = version
        self.prevHash = prevHash
        self.issuedAt = issuedAt
        self.devices = sorted
    }

    private static func check(version: UInt64, prevHash: Bytes32, devices: [Entry]) throws {
        guard version >= 1 else { throw CanonicalError.badValue }
        // "32 zero bytes for version 1": the first list has no predecessor.
        guard version > 1 || prevHash.isZero else { throw CanonicalError.badValue }
        guard (1...MessagesRules.maxDevicesPerAccount).contains(devices.count) else { throw CanonicalError.badCount }
        for (a, b) in zip(devices, devices.dropFirst()) where !(a.deviceID < b.deviceID) {
            throw CanonicalError.unsorted
        }
        // A device cannot have appeared in a version later than this one.
        guard devices.allSatisfy({ $0.addedIn >= 1 && $0.addedIn <= version }) else { throw CanonicalError.badValue }
    }

    public func encoded() -> Data {
        var w = ByteWriter(capacity: 128 + devices.count * 56)
        w.label(Self.label)
        w.id(accountID)
        w.b32(accountKey)
        w.u64(version)
        w.b32(prevHash)
        w.u64(issuedAt)
        w.u8(UInt8(devices.count))
        for d in devices {
            w.id(d.deviceID)
            w.b32(d.deviceKey)
            w.u64(d.addedIn)
        }
        return w.data
    }

    public init(parsing data: Data) throws {
        var r = ByteReader(data)
        try r.label(Self.label)
        accountID = try r.id()
        accountKey = try r.b32()
        version = try r.u64()
        prevHash = try r.b32()
        issuedAt = try r.u64()
        let n = Int(try r.u8())
        guard (1...MessagesRules.maxDevicesPerAccount).contains(n) else { throw CanonicalError.badCount }
        var entries = [Entry]()
        for _ in 0..<n {
            entries.append(Entry(deviceID: try r.id(), deviceKey: try r.b32(), addedIn: try r.u64()))
        }
        try r.finish()
        try Self.check(version: version, prevHash: prevHash, devices: entries)
        devices = entries
    }

    public func device(_ id: ID16) -> Entry? { devices.first { $0.deviceID == id } }
}

/// A device list with its signature, as the wire carries it (`dl`, `sig`). It keeps the exact bytes
/// it was made from: `list_hash` and the signature are over those.
public struct SignedDeviceList: Equatable, Sendable {
    public let dl: Data
    public let sig: Data
    public let list: DeviceList

    /// Parses `dl` strictly. The signature is not checked here; see `isSignedByOwnKey`.
    public init(dl: Data, sig: Data) throws {
        guard sig.count == 64 else { throw CanonicalError.badLength }
        list = try DeviceList(parsing: dl)
        self.dl = Data(dl)
        self.sig = Data(sig)
    }

    public init(signing list: DeviceList, with key: AccountKey) throws {
        guard key.publicKey == list.accountKey else { throw CanonicalError.badValue }
        dl = list.encoded()
        sig = try key.signing.sign(dl)
        self.list = list
    }

    /// `list_hash` = `SHA-256(DL || sig)`.
    public var listHash: Bytes32 { Crypto.sha256(dl + sig) }

    /// `sig` verifies with the list's own `account_key`.
    public var isSignedByOwnKey: Bool { Crypto.verify(signature: sig, over: dl, key: list.accountKey) }
}

/// A prekey, `PK` of protocol §7: one X25519 key for one 7-day window, signed by its device key.
public struct Prekey: Equatable, Sendable {
    public let accountID: ID16
    public let deviceID: ID16
    /// The device list version current when it was signed.
    public let listVersion: UInt64
    public let prekeyPub: Bytes32
    public let notBefore: UInt64
    public let notAfter: UInt64

    static let label = "plain.prekey.v1"

    public init(accountID: ID16, deviceID: ID16, listVersion: UInt64, prekeyPub: Bytes32, notBefore: UInt64) throws {
        let (notAfter, overflow) = notBefore.addingReportingOverflow(MessagesRules.prekeyWindowMs)
        guard !overflow else { throw CanonicalError.badValue }
        self.accountID = accountID
        self.deviceID = deviceID
        self.listVersion = listVersion
        self.prekeyPub = prekeyPub
        self.notBefore = notBefore
        self.notAfter = notAfter
    }

    public func encoded() -> Data {
        var w = ByteWriter(capacity: 104)
        w.label(Self.label)
        w.id(accountID)
        w.id(deviceID)
        w.u64(listVersion)
        w.b32(prekeyPub)
        w.u64(notBefore)
        w.u64(notAfter)
        return w.data
    }

    public init(parsing data: Data) throws {
        var r = ByteReader(data)
        try r.label(Self.label)
        accountID = try r.id()
        deviceID = try r.id()
        listVersion = try r.u64()
        prekeyPub = try r.b32()
        notBefore = try r.u64()
        notAfter = try r.u64()
        try r.finish()
        // `not_after` = `not_before` + 7 days, exactly.
        let (end, overflow) = notBefore.addingReportingOverflow(MessagesRules.prekeyWindowMs)
        guard !overflow, notAfter == end else { throw CanonicalError.badValue }
    }

    public var prekeyID: ID16 { Identifiers.prekeyID(prekeyPub) }

    /// The window is half-open: `not_before` ≤ t < `not_after`, so consecutive windows never both
    /// contain one instant.
    public func contains(_ ms: UInt64) -> Bool { ms >= notBefore && ms < notAfter }
}

public struct SignedPrekey: Equatable, Sendable {
    public let pk: Data
    public let sig: Data
    public let prekey: Prekey

    public init(pk: Data, sig: Data) throws {
        guard sig.count == 64 else { throw CanonicalError.badLength }
        prekey = try Prekey(parsing: pk)
        self.pk = Data(pk)
        self.sig = Data(sig)
    }

    public init(signing prekey: Prekey, with key: DeviceKey) throws {
        pk = prekey.encoded()
        sig = try key.signing.sign(pk)
        self.prekey = prekey
    }

    public func isSigned(by deviceKey: Bytes32) -> Bool { Crypto.verify(signature: sig, over: pk, key: deviceKey) }
}
