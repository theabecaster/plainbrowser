import Foundation

/// The members of a conversation at one version (protocol §10).
public struct MembershipState: Equatable, Sendable {
    public let kind: ConversationKind
    public let version: UInt64
    public let hash: Bytes32
    /// Sorted by account.
    public let members: [Member]

    public func role(of account: ID16) -> MemberRole? { members.first { $0.account == account }?.role }
    public func isAdmin(_ account: ID16) -> Bool { role(of: account) == .admin }
}

/// The validity table of protocol §10. The member list of a commit is the complete state after it,
/// so each op is checked by computing the only list it may produce and comparing.
public enum CommitRules {
    public static func isValid(_ c: Commit, after prev: MembershipState?) -> Bool {
        guard let expected = expectedMembers(c, after: prev) else { return false }
        return expected == c.members
    }

    private static func expectedMembers(_ c: Commit, after prev: MembershipState?) -> [Member]? {
        guard let prev else {
            // create
            guard c.op == .create, c.predVersion == 0, c.predHash.isZero, c.targets.isEmpty else { return nil }
            switch c.kind {
            case .dm:
                guard c.members.count == 2, c.members.allSatisfy({ $0.role == .admin }),
                      c.members.contains(where: { $0.account == c.actorAccount }),
                      c.conversationID == Identifiers.dmConversationID(c.members[0].account, c.members[1].account)
                else { return nil }
            case .group:
                guard (1...MessagesRules.maxGroupMembers).contains(c.members.count), c.role(of: c.actorAccount) == .admin
                else { return nil }
            }
            return c.members
        }
        // "DMs have no commit after create."
        guard c.op != .create, prev.kind == .group, c.kind == .group, c.predVersion == prev.version, c.predHash == prev.hash
        else { return nil }
        let current = Set(prev.members.map(\.account))
        let targets = Set(c.targets)
        func sorted(_ m: [Member]) -> [Member] { m.sorted { $0.account < $1.account } }
        switch c.op {
        case .create: return nil
        case .add:
            guard prev.isAdmin(c.actorAccount), targets.isDisjoint(with: current),
                  current.count + targets.count <= MessagesRules.maxGroupMembers
            else { return nil }
            return sorted(prev.members + c.targets.map { Member(account: $0, role: .member) })
        case .remove:
            guard prev.isAdmin(c.actorAccount), targets.isSubset(of: current), !targets.contains(c.actorAccount) else { return nil }
            return prev.members.filter { !targets.contains($0.account) }
        case .leave:
            guard c.targets == [c.actorAccount], current.contains(c.actorAccount) else { return nil }
            var rest = prev.members.filter { $0.account != c.actorAccount }
            // The only admin leaves and someone remains: the lowest account id becomes admin.
            if !rest.isEmpty, !rest.contains(where: { $0.role == .admin }) {
                rest[0] = Member(account: rest[0].account, role: .admin)
            }
            return rest
        case .promote, .demote:
            guard prev.isAdmin(c.actorAccount), targets.isSubset(of: current) else { return nil }
            let role: MemberRole = c.op == .promote ? .admin : .member
            let next = prev.members.map { targets.contains($0.account) ? Member(account: $0.account, role: role) : $0 }
            guard next.contains(where: { $0.role == .admin }) else { return nil }
            return next
        }
    }
}

public enum CommitRowOutcome: Equatable, Sendable {
    case applied
    /// Equal to a commit already in the receive chain (a returning device gets the head again).
    case skipped
    /// `pred_version` is above the receive state: fetch the commits in (after, through], call
    /// `fillGap`, then apply the row again (rule 4).
    case gap(after: UInt64, through: UInt64)
    /// The actor's device is not known at this place in the queue: fetch its list and try again.
    /// The chain cannot skip the row.
    case needActorList(account: ID16)
    /// A lower or repeated `seq`: refused, nothing changes (rule 3).
    case refusedSeq
    /// `membership_fork`: refused and logged; the conversation shows "Can't verify this group."
    case fork
    /// The row does not validate (signature or the table): the chain cannot follow the server's,
    /// so the conversation is unverifiable too.
    case invalid
    /// The conversation is already unverifiable and accepts nothing more.
    case unverifiable
}

public enum StaleDecision: Equatable, Sendable {
    /// The send state now matches the server's head: reseal to the new members with the same
    /// client id and resend.
    case reseal
    /// The server is behind this device, or its commits do not validate: "Can't verify this group."
    case cannotVerify
}

public enum NotFoundDecision: Equatable, Sendable {
    /// A DM: sign a new create commit and resend (rule 9).
    case recreateDM
    case cannotVerify
}

public enum SendRefusal: Equatable, Sendable { case cannotVerify, notMember }

/// One conversation's two membership states (protocol §10 "Recipient rules"): the receive chain,
/// built only from `commit` rows in queue order, and the send state, which may run ahead of it
/// after a 409 `membership_stale`. Pure; the storage lane persists it.
public struct MembershipChain: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let commit: SignedCommit
        public let hash: Bytes32
        /// The `seq` the server gave the commit. The entry covers the `seq` values above it and
        /// below the next entry's.
        public let seq: UInt64
        public let state: MembershipState
    }

    public struct Fetched: Sendable {
        public let seq: UInt64
        public let commit: SignedCommit

        public init(seq: UInt64, commit: SignedCommit) {
            self.seq = seq
            self.commit = commit
        }
    }

    /// The key of a commit's actor device, or nil when unknown.
    public typealias ActorKey = (_ account: ID16, _ device: ID16) -> Bytes32?

    public let conversationID: ID16
    public let kind: ConversationKind
    /// Ascending by `seq`. A group's versions run 1, 2, 3…; a DM holds only create commits (one,
    /// or more after a server restore made the DM again, rule 9).
    public private(set) var receive: [Entry]
    /// Validated commits beyond the receive state, fetched after a 409.
    public private(set) var ahead: [Entry]
    /// "Can't verify this group.": accepts and sends nothing more; the history stays.
    public private(set) var unverifiable = false
    /// The highest row `seq` admitted (rule 3: strictly increasing in queue order).
    public private(set) var lastRowSeq: UInt64

    public var receiveState: MembershipState { receive[receive.count - 1].state }
    public var sendState: MembershipState { ahead.last?.state ?? receiveState }

    private static func state(_ c: SignedCommit) -> MembershipState {
        MembershipState(kind: c.commit.kind, version: c.commit.newVersion, hash: c.commitHash, members: c.commit.members)
    }

    private static func verified(_ c: SignedCommit, after prev: MembershipState?, conversation: ID16, actorKey: ActorKey) -> Bool {
        guard c.commit.conversationID == conversation, CommitRules.isValid(c.commit, after: prev),
              let key = actorKey(c.commit.actorAccount, c.commit.actorDevice)
        else { return false }
        return c.isSigned(by: key)
    }

    /// Rule 1, bootstrap: the first row for a conversation is a `commit` row. The device fetched
    /// the chain from version 1 through it; every commit is validated in order, each actor device
    /// against any list of the actor's chain. Nil when the chain fails: "Can't verify this group."
    public init?(bootstrap chain: [Fetched], row: SignedCommit, rowSeq: UInt64, actorKey: ActorKey) {
        guard let last = chain.last, last.commit.commitHash == row.commitHash, last.seq == rowSeq,
              let first = chain.first, first.commit.commit.predVersion == 0
        else { return nil }
        conversationID = row.commit.conversationID
        kind = first.commit.commit.kind
        var entries = [Entry]()
        for f in chain {
            let prev = entries.last
            guard prev.map({ $0.seq < f.seq }) ?? true,
                  Self.verified(f.commit, after: prev?.state, conversation: conversationID, actorKey: actorKey)
            else { return nil }
            entries.append(Entry(commit: f.commit, hash: f.commit.commitHash, seq: f.seq, state: Self.state(f.commit)))
        }
        receive = entries
        ahead = []
        lastRowSeq = rowSeq
    }

    /// The creator's own conversation, before its `commit` row arrives: the create commit is the
    /// send state's base. `seq` 0 covers every row until the real row replaces it.
    public init?(created commit: SignedCommit, actorKey: Bytes32) {
        guard commit.commit.predVersion == 0, CommitRules.isValid(commit.commit, after: nil), commit.isSigned(by: actorKey)
        else { return nil }
        conversationID = commit.commit.conversationID
        kind = commit.commit.kind
        receive = [Entry(commit: commit, hash: commit.commitHash, seq: 0, state: Self.state(commit))]
        ahead = []
        lastRowSeq = 0
    }

    /// Rule 3: row `seq` values of one conversation strictly increase in queue order. Called once
    /// for each `envelope` row when it is first processed (a held or pending envelope is re-checked
    /// later at its own `seq` without this). False: the row is refused.
    public mutating func admit(rowSeq seq: UInt64) -> Bool {
        guard seq > lastRowSeq else { return false }
        lastRowSeq = seq
        return true
    }

    /// Rule 2 (and rule 9 for a DM): a `commit` row in queue order. `actorKey` is the actor
    /// device's key under §5's queue-relative rule at the row's queue number, or nil when unknown.
    /// `admitted`: a row that waited for its actor's key (held at its place in the queue, which
    /// `admit` took when it came) and is applied now; later rows may have been admitted meanwhile.
    public mutating func applyCommitRow(_ c: SignedCommit, seq: UInt64, actorKey: Bytes32?, admitted: Bool = false) -> CommitRowOutcome {
        if unverifiable { return .unverifiable }
        let hash = c.commitHash
        guard c.commit.conversationID == conversationID else { return .invalid }
        let inOrder = admitted || seq > lastRowSeq
        // The creator's placeholder entry takes its real `seq` from the row.
        if receive.count == 1, receive[0].seq == 0, receive[0].hash == hash, inOrder {
            receive[0] = Entry(commit: c, hash: hash, seq: seq, state: receive[0].state)
            lastRowSeq = max(lastRowSeq, seq)
            return .applied
        }
        if receive.contains(where: { $0.hash == hash }) { return .skipped }
        guard inOrder else { return .refusedSeq }
        let head = receiveState

        if kind == .dm {
            // A DM has one commit and its member list can never vary, so its create commit may be
            // replaced: a valid create with another hash is adopted from this row's `seq` on.
            guard c.commit.op == .create, c.commit.kind == .dm, CommitRules.isValid(c.commit, after: nil),
                  c.commit.members == head.members
            else { return fail(.invalid) }
            guard let actorKey else { return .needActorList(account: c.commit.actorAccount) }
            guard seq > receive[receive.count - 1].seq, c.isSigned(by: actorKey) else { return fail(.invalid) }
            receive.append(Entry(commit: c, hash: hash, seq: seq, state: Self.state(c)))
            ahead = []
            lastRowSeq = max(lastRowSeq, seq)
            return .applied
        }

        if c.commit.newVersion <= head.version { return fail(.fork) }  // that version is applied, with another hash
        if c.commit.predVersion > head.version { return .gap(after: head.version, through: c.commit.predVersion) }
        guard c.commit.predHash == head.hash else { return fail(.fork) }
        // A row whose hash differs from the send state's at that version is a fork.
        if let sent = ahead.first, sent.hash != hash { return fail(.fork) }
        guard let actorKey else { return .needActorList(account: c.commit.actorAccount) }
        // The chain's `seq` values only grow: a row below a recovered commit's `seq` cannot follow it.
        guard seq > receive[receive.count - 1].seq, CommitRules.isValid(c.commit, after: head), c.isSigned(by: actorKey) else {
            return fail(.invalid)
        }
        receive.append(Entry(commit: c, hash: hash, seq: seq, state: Self.state(c)))
        if !ahead.isEmpty { ahead.removeFirst() }
        lastRowSeq = max(lastRowSeq, seq)
        return .applied
    }

    /// A `commit` row whose actor device can never be trusted at its place in the queue: signed
    /// by a device its account removed before that place (a revoked or stolen key), or with a
    /// signature no key of the actor's verifies. It never moves the chain, and the chain cannot
    /// follow the server's past it, so the conversation is unverifiable.
    public mutating func refuseActor() -> CommitRowOutcome { fail(.invalid) }

    private mutating func fail(_ outcome: CommitRowOutcome) -> CommitRowOutcome {
        unverifiable = true
        return outcome
    }

    /// Rule 4: the commits a device missed (expired rows, or a removal and a rejoin), fetched with
    /// their `seq` and validated in order, actor devices by the chain rule as in bootstrap. A gap
    /// is not a fork. `rowSeq` is the `seq` of the row that showed the gap (the `commit` row, or the
    /// envelope that named a later version): every recovered commit precedes it. False: the chain
    /// does not validate and the conversation is unverifiable.
    public mutating func fillGap(_ commits: [Fetched], before rowSeq: UInt64, actorKey: ActorKey) -> Bool {
        guard !unverifiable, kind == .group else { return false }
        var entries = receive
        for f in commits.sorted(by: { $0.commit.commit.newVersion < $1.commit.commit.newVersion }) {
            let last = entries[entries.count - 1]
            if f.commit.commit.newVersion <= last.state.version {
                // Already held: it must be the same commit.
                guard entries.contains(where: { $0.hash == f.commit.commitHash }) else {
                    unverifiable = true
                    return false
                }
                continue
            }
            guard f.seq > last.seq, f.seq < rowSeq,
                  Self.verified(f.commit, after: last.state, conversation: conversationID, actorKey: actorKey)
            else {
                unverifiable = true
                return false
            }
            if let sent = ahead.first {
                guard sent.hash == f.commit.commitHash else {
                    unverifiable = true
                    return false
                }
                ahead.removeFirst()
            }
            entries.append(Entry(commit: f.commit, hash: f.commit.commitHash, seq: f.seq, state: Self.state(f.commit)))
        }
        receive = entries
        return true
    }

    /// Rule 3: an envelope is accepted only if its version and hash are the chain's at the version
    /// that covers the row's `seq`, and the sender is a member there. `seq` nil is an `ephemeral`
    /// envelope, checked against the receive state.
    public func check(version: UInt64, hash: Bytes32, sender: ID16, seq: UInt64?) -> MembershipVerdict {
        if unverifiable { return .fork }
        let entry: Entry
        if let seq {
            if kind == .group, version > receiveState.version { return .needCommits }
            guard let covering = receive.last(where: { $0.seq < seq }) else { return .notMember }
            entry = covering
        } else {
            entry = receive[receive.count - 1]
        }
        guard entry.state.version == version else { return .notMember }
        guard entry.hash == hash else { return .fork }
        guard let role = entry.state.role(of: sender) else { return .notMember }
        return .member(isAdmin: role == .admin)
    }

    // MARK: sending

    /// Whether this account may seal a bundle now.
    public func sendRefusal(for account: ID16) -> SendRefusal? {
        if unverifiable { return .cannotVerify }
        return sendState.role(of: account) == nil ? .notMember : nil
    }

    /// 409 `membership_stale`: the server's head version and the commits above the bundle's
    /// version. The commits are validated into the send state; the bundle is then resealed with
    /// the same client id. A head below the device's own version is a server that is behind: no
    /// device ever goes back to an earlier version (rule 9).
    public mutating func handleStale(headVersion: UInt64, commits: [SignedCommit], actorKey: ActorKey) -> StaleDecision {
        if unverifiable { return .cannotVerify }
        if kind == .dm {
            // A DM made again after a restore: the server's create commit becomes the send state;
            // its `commit` row then moves the receive chain.
            guard let c = commits.last, c.commit.op == .create, c.commit.kind == .dm, c.commit.members == receiveState.members,
                  Self.verified(c, after: nil, conversation: conversationID, actorKey: actorKey)
            else { return .cannotVerify }
            if c.commitHash != sendState.hash {
                ahead = [Entry(commit: c, hash: c.commitHash, seq: 0, state: Self.state(c))]
            }
            return .reseal
        }
        guard headVersion >= sendState.version else {
            unverifiable = true
            return .cannotVerify
        }
        var known = receive + ahead
        var extra = [Entry]()
        for c in commits.sorted(by: { $0.commit.newVersion < $1.commit.newVersion }) {
            let last = known[known.count - 1]
            if c.commit.newVersion <= last.state.version {
                guard known.contains(where: { $0.hash == c.commitHash }) else {
                    unverifiable = true
                    return .cannotVerify
                }
                continue
            }
            guard Self.verified(c, after: last.state, conversation: conversationID, actorKey: actorKey) else {
                unverifiable = true
                return .cannotVerify
            }
            let e = Entry(commit: c, hash: c.commitHash, seq: 0, state: Self.state(c))
            known.append(e)
            extra.append(e)
        }
        // The server named a head this device cannot reach with what it sent: nothing to seal for.
        guard known[known.count - 1].state.version == headVersion else {
            unverifiable = true
            return .cannotVerify
        }
        ahead += extra
        return .reseal
    }

    /// 404 `not_found` for a conversation this device holds (rule 9).
    public mutating func handleNotFound() -> NotFoundDecision {
        if kind == .dm, !unverifiable { return .recreateDM }
        unverifiable = true
        return .cannotVerify
    }
}
