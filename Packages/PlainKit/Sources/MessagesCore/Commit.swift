import Foundation

public enum ConversationKind: UInt8, Sendable { case dm = 1, group = 2 }
public enum MemberRole: UInt8, Sendable { case member = 1, admin = 2 }

public enum CommitOp: UInt8, Sendable {
    case create = 1, add, remove, leave, promote, demote
}

public struct Member: Equatable, Hashable, Sendable {
    public let account: ID16
    public let role: MemberRole

    public init(account: ID16, role: MemberRole) {
        self.account = account
        self.role = role
    }
}

/// A membership commit, `C` of protocol §10. Its member list is the complete state after it.
public struct Commit: Equatable, Sendable {
    public let conversationID: ID16
    public let kind: ConversationKind
    public let predVersion: UInt64
    public let predHash: Bytes32
    public let newVersion: UInt64
    public let op: CommitOp
    public let actorAccount: ID16
    public let actorDevice: ID16
    public let issuedAt: UInt64
    /// Sorted, unique, 0 to 31.
    public let targets: [ID16]
    /// Sorted by account, unique, 0 to 32.
    public let members: [Member]

    static let label = "plain.commit.v1"
    static let maxTargets = 31

    public init(
        conversationID: ID16, kind: ConversationKind, predVersion: UInt64, predHash: Bytes32, op: CommitOp,
        actorAccount: ID16, actorDevice: ID16, issuedAt: UInt64, targets: [ID16], members: [Member]
    ) throws {
        guard predVersion < UInt64.max else { throw CanonicalError.badValue }
        let targets = targets.sorted()
        let members = members.sorted { $0.account < $1.account }
        try Self.check(op: op, predVersion: predVersion, predHash: predHash, targets: targets, members: members)
        self.conversationID = conversationID
        self.kind = kind
        self.predVersion = predVersion
        self.predHash = predHash
        newVersion = predVersion + 1
        self.op = op
        self.actorAccount = actorAccount
        self.actorDevice = actorDevice
        self.issuedAt = issuedAt
        self.targets = targets
        self.members = members
    }

    private static func check(op: CommitOp, predVersion: UInt64, predHash: Bytes32, targets: [ID16], members: [Member]) throws {
        guard targets.count <= maxTargets, members.count <= MessagesRules.maxGroupMembers else {
            throw CanonicalError.badCount
        }
        for (a, b) in zip(targets, targets.dropFirst()) where !(a < b) { throw CanonicalError.unsorted }
        for (a, b) in zip(members, members.dropFirst()) where !(a.account < b.account) { throw CanonicalError.unsorted }
        // "0 for create" and "32 zero bytes for create": a create, and only a create, has no predecessor.
        guard (op == .create) == (predVersion == 0), predVersion > 0 || predHash.isZero else { throw CanonicalError.badValue }
    }

    public func encoded() -> Data {
        var w = ByteWriter(capacity: 160 + targets.count * 16 + members.count * 17)
        w.label(Self.label)
        w.id(conversationID)
        w.u8(kind.rawValue)
        w.u64(predVersion)
        w.b32(predHash)
        w.u64(newVersion)
        w.u8(op.rawValue)
        w.id(actorAccount)
        w.id(actorDevice)
        w.u64(issuedAt)
        w.u8(UInt8(targets.count))
        for t in targets { w.id(t) }
        w.u8(UInt8(members.count))
        for m in members {
            w.id(m.account)
            w.u8(m.role.rawValue)
        }
        return w.data
    }

    public init(parsing data: Data) throws {
        var r = ByteReader(data)
        try r.label(Self.label)
        conversationID = try r.id()
        guard let kind = ConversationKind(rawValue: try r.u8()) else { throw CanonicalError.badEnum }
        self.kind = kind
        predVersion = try r.u64()
        predHash = try r.b32()
        newVersion = try r.u64()
        guard predVersion < UInt64.max, newVersion == predVersion + 1 else { throw CanonicalError.badValue }
        guard let op = CommitOp(rawValue: try r.u8()) else { throw CanonicalError.badEnum }
        self.op = op
        actorAccount = try r.id()
        actorDevice = try r.id()
        issuedAt = try r.u64()
        let t = Int(try r.u8())
        guard t <= Self.maxTargets else { throw CanonicalError.badCount }
        var targets = [ID16]()
        for _ in 0..<t { targets.append(try r.id()) }
        let m = Int(try r.u8())
        guard m <= MessagesRules.maxGroupMembers else { throw CanonicalError.badCount }
        var members = [Member]()
        for _ in 0..<m {
            let account = try r.id()
            guard let role = MemberRole(rawValue: try r.u8()) else { throw CanonicalError.badEnum }
            members.append(Member(account: account, role: role))
        }
        try r.finish()
        try Self.check(op: op, predVersion: predVersion, predHash: predHash, targets: targets, members: members)
        self.targets = targets
        self.members = members
    }

    public func role(of account: ID16) -> MemberRole? { members.first { $0.account == account }?.role }
}

public struct SignedCommit: Equatable, Sendable {
    public let c: Data
    public let sig: Data
    public let commit: Commit

    public init(c: Data, sig: Data) throws {
        guard sig.count == 64 else { throw CanonicalError.badLength }
        commit = try Commit(parsing: c)
        self.c = Data(c)
        self.sig = Data(sig)
    }

    public init(signing commit: Commit, with key: DeviceKey) throws {
        c = commit.encoded()
        sig = try key.signing.sign(c)
        self.commit = commit
    }

    /// `commit_hash` = `SHA-256(C || sig)`.
    public var commitHash: Bytes32 { Crypto.sha256(c + sig) }

    public func isSigned(by deviceKey: Bytes32) -> Bool { Crypto.verify(signature: sig, over: c, key: deviceKey) }
}
