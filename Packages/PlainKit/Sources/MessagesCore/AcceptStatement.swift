import Foundation

/// An accept statement, `AP` of protocol §10A: the device on which a person accepted a DM request
/// says so, signed with its device key. It names the DM, the create commit it answers (the
/// request), who asked and who accepted, so it holds for nothing else.
public struct AcceptStatement: Equatable, Sendable {
    public let conversationID: ID16
    /// `commit_hash` of the DM's create commit.
    public let requestHash: Bytes32
    public let requesterAccount: ID16
    public let acceptorAccount: ID16
    public let acceptorDevice: ID16
    public let issuedAt: UInt64

    static let label = "plain.accept.v1"
    public static let encodedLength = 120

    public init(conversationID: ID16, requestHash: Bytes32, requesterAccount: ID16, acceptorAccount: ID16, acceptorDevice: ID16, issuedAt: UInt64) {
        self.conversationID = conversationID
        self.requestHash = requestHash
        self.requesterAccount = requesterAccount
        self.acceptorAccount = acceptorAccount
        self.acceptorDevice = acceptorDevice
        self.issuedAt = issuedAt
    }

    public func encoded() -> Data {
        var w = ByteWriter(capacity: Self.encodedLength)
        w.label(Self.label)
        w.id(conversationID)
        w.b32(requestHash)
        w.id(requesterAccount)
        w.id(acceptorAccount)
        w.id(acceptorDevice)
        w.u64(issuedAt)
        return w.data
    }

    public init(parsing data: Data) throws {
        var r = ByteReader(data)
        try r.label(Self.label)
        conversationID = try r.id()
        requestHash = try r.b32()
        requesterAccount = try r.id()
        acceptorAccount = try r.id()
        acceptorDevice = try r.id()
        issuedAt = try r.u64()
        try r.finish()
    }
}

/// `AP` with its signature, as the wire carries it (`{"ap", "sig"}`, api §8).
public struct SignedAccept: Equatable, Sendable {
    public let ap: Data
    public let sig: Data
    public let statement: AcceptStatement

    public init(ap: Data, sig: Data) throws {
        guard sig.count == 64 else { throw CanonicalError.badLength }
        statement = try AcceptStatement(parsing: ap)
        self.ap = Data(ap)
        self.sig = Data(sig)
    }

    public init(signing statement: AcceptStatement, with key: DeviceKey) throws {
        ap = statement.encoded()
        sig = try key.signing.sign(ap)
        self.statement = statement
    }

    public func isSigned(by deviceKey: Bytes32) -> Bool { Crypto.verify(signature: sig, over: ap, key: deviceKey) }

    /// Rules 2, 3 and 5 of protocol §10A "Checking one", for the account that asked: the
    /// statement answers this DM's create commit, which `own` signed, and `peer` accepted. The
    /// caller finds the acceptor device's key in the lists it accepted (rule 4) and checks
    /// `isSigned(by:)`.
    public func answers(_ create: SignedCommit, own: ID16, peer: ID16, nowMs: UInt64) -> Bool {
        let c = create.commit, s = statement
        guard c.kind == .dm, c.op == .create, c.actorAccount == own, own != peer,
              c.conversationID == Identifiers.dmConversationID(own, peer),
              s.conversationID == c.conversationID, s.requestHash == create.commitHash,
              s.requesterAccount == own, s.acceptorAccount == peer
        else { return false }
        let skew = MessagesRules.clockSkewAheadMs
        return s.issuedAt >= c.issuedAt - min(c.issuedAt, skew) && s.issuedAt <= nowMs + skew
    }
}
