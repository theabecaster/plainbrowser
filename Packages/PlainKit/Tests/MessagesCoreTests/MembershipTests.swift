import Foundation
@testable import MessagesCore
import Testing

/// A group whose members sign commits, for scripted sequences.
struct TestGroup {
    let conversation = id(0xC1)
    var accounts: [ID16: TestAccount] = [:]

    mutating func account(_ n: UInt8) -> ID16 {
        let a = TestAccount(n)
        accounts[a.id] = a
        return a.id
    }

    /// Any list of the actor's chain: here, its devices.
    var actorKey: MembershipChain.ActorKey {
        { account, device in accounts[account]?.devices[device]?.publicKey }
    }

    func sign(
        _ op: CommitOp, by actor: ID16, after prev: MembershipState?, targets: [ID16] = [], members: [Member], kind: ConversationKind = .group,
        conversation: ID16? = nil
    ) -> SignedCommit {
        let a = accounts[actor]!
        return try! SignedCommit(
            signing: try! Commit(
                conversationID: conversation ?? self.conversation, kind: kind, predVersion: prev?.version ?? 0, predHash: prev?.hash ?? .zero,
                op: op, actorAccount: actor, actorDevice: a.firstDevice, issuedAt: 5, targets: targets, members: members
            ), with: a.devices[a.firstDevice]!
        )
    }
}

/// Milestone 3: the membership version chain, ordering by `seq`, stale sends and reseal decisions
/// (protocol §10).
@Suite struct MembershipTests {
    private func admin(_ a: ID16) -> Member { Member(account: a, role: .admin) }
    private func member(_ a: ID16) -> Member { Member(account: a, role: .member) }

    private func state(_ members: [Member], version: UInt64 = 3, kind: ConversationKind = .group) -> MembershipState {
        MembershipState(kind: kind, version: version, hash: Crypto.sha256(Data("h".utf8)), members: members.sorted { $0.account < $1.account })
    }

    private func commit(
        _ op: CommitOp, actor: ID16, after prev: MembershipState?, targets: [ID16] = [], members: [Member], kind: ConversationKind = .group,
        conversation: ID16 = id(0xC1)
    ) -> Commit {
        try! Commit(
            conversationID: conversation, kind: kind, predVersion: prev?.version ?? 0, predHash: prev?.hash ?? .zero, op: op,
            actorAccount: actor, actorDevice: id(0xDD), issuedAt: 1, targets: targets, members: members
        )
    }

    @Test func theValidityTable() {
        let a = id(1), b = id(2), c = id(3), d = id(4)
        // create
        #expect(CommitRules.isValid(commit(.create, actor: a, after: nil, members: [admin(a), member(b)]), after: nil))
        #expect(!CommitRules.isValid(commit(.create, actor: a, after: nil, members: [member(a), admin(b)]), after: nil))  // actor not admin
        #expect(!CommitRules.isValid(commit(.create, actor: c, after: nil, members: [admin(a)]), after: nil))  // actor absent
        #expect(!CommitRules.isValid(commit(.create, actor: a, after: nil, members: []), after: nil))
        let dm = Identifiers.dmConversationID(a, b)
        #expect(CommitRules.isValid(commit(.create, actor: b, after: nil, members: [admin(a), admin(b)], kind: .dm, conversation: dm), after: nil))
        #expect(!CommitRules.isValid(commit(.create, actor: a, after: nil, members: [admin(a), admin(b)], kind: .dm), after: nil))  // not the DM id
        #expect(!CommitRules.isValid(commit(.create, actor: a, after: nil, members: [admin(a), member(b)], kind: .dm, conversation: dm), after: nil))
        #expect(!CommitRules.isValid(commit(.create, actor: c, after: nil, members: [admin(a), admin(b)], kind: .dm, conversation: dm), after: nil))
        #expect(!CommitRules.isValid(commit(.create, actor: a, after: nil, members: [admin(a), admin(b), admin(c)], kind: .dm, conversation: dm), after: nil))

        let s = state([admin(a), member(b), member(c)])
        func valid(_ op: CommitOp, _ actor: ID16, _ targets: [ID16], _ members: [Member], after: MembershipState? = nil) -> Bool {
            CommitRules.isValid(commit(op, actor: actor, after: after ?? s, targets: targets, members: members), after: after ?? s)
        }
        // add
        #expect(valid(.add, a, [d], [admin(a), member(b), member(c), member(d)]))
        #expect(!valid(.add, b, [d], [admin(a), member(b), member(c), member(d)]))  // not an admin
        #expect(!valid(.add, a, [c], [admin(a), member(b), member(c)]))  // already a member
        #expect(!valid(.add, a, [d], [admin(a), member(b), member(c), admin(d)]))  // an extra promotion
        #expect(!valid(.add, a, [d], [admin(a), admin(b), member(c), member(d)]))  // another role changed
        // remove
        #expect(valid(.remove, a, [b], [admin(a), member(c)]))
        #expect(!valid(.remove, a, [a], [member(b), member(c)]))  // the actor is a target
        #expect(!valid(.remove, a, [d], [admin(a), member(b), member(c)]))
        #expect(!valid(.remove, b, [c], [admin(a), member(b)]))
        // leave
        #expect(valid(.leave, b, [b], [admin(a), member(c)]))
        #expect(!valid(.leave, b, [c], [admin(a), member(b)]))
        #expect(!valid(.leave, d, [d], [admin(a), member(b), member(c)]))
        // The only admin leaves: the lowest remaining account id becomes admin, and no one else.
        #expect(valid(.leave, a, [a], [admin(b), member(c)]))
        #expect(!valid(.leave, a, [a], [member(b), admin(c)]))
        #expect(!valid(.leave, a, [a], [member(b), member(c)]))
        #expect(valid(.leave, a, [a], [], after: state([admin(a)])))
        // promote, demote
        #expect(valid(.promote, a, [b], [admin(a), admin(b), member(c)]))
        #expect(!valid(.promote, b, [c], [admin(a), member(b), admin(c)]))
        #expect(!valid(.promote, a, [b], [admin(a), admin(b), admin(c)]))
        #expect(!valid(.demote, a, [a], [member(a), member(b), member(c)]))  // no admin would remain
        let two = state([admin(a), admin(b), member(c)])
        #expect(valid(.demote, a, [b], [admin(a), member(b), member(c)], after: two))
        // The predecessor must be the checker's; a DM has no commit after create; kinds must match.
        let wrong = MembershipState(kind: .group, version: 3, hash: .zero, members: s.members)
        #expect(!CommitRules.isValid(commit(.add, actor: a, after: wrong, targets: [d], members: [admin(a), member(b), member(c), member(d)]), after: s))
        let dmState = state([admin(a), admin(b)], version: 1, kind: .dm)
        #expect(!CommitRules.isValid(commit(.leave, actor: a, after: dmState, targets: [a], members: [admin(b)]), after: dmState))
        #expect(!CommitRules.isValid(commit(.create, actor: a, after: nil, members: [admin(a)]), after: s))
    }

    /// State tests "a new device's bootstrap from its first `commit` row" and "a key replacement
    /// then a group bootstrap across it" (protocol §15).
    @Test func bootstrapValidatesTheWholeChain() throws {
        var g = TestGroup()
        let a = g.account(1), b = g.account(2), c = g.account(3)
        let create = g.sign(.create, by: a, after: nil, members: [admin(a), member(b)])
        let s1 = MembershipState(kind: .group, version: 1, hash: create.commitHash, members: create.commit.members)
        let add = g.sign(.add, by: a, after: s1, targets: [c], members: [admin(a), member(b), member(c)])
        let chain = [MembershipChain.Fetched(seq: 1, commit: create), .init(seq: 8, commit: add)]
        let m = try #require(MembershipChain(bootstrap: chain, row: add, rowSeq: 8, actorKey: g.actorKey))
        #expect(m.receiveState.version == 2 && m.receiveState.members.count == 3 && m.lastRowSeq == 8)
        // The row must be the chain's head; the chain must start at version 1; signatures must verify.
        #expect(MembershipChain(bootstrap: chain, row: create, rowSeq: 8, actorKey: g.actorKey) == nil)
        #expect(MembershipChain(bootstrap: [chain[1]], row: add, rowSeq: 8, actorKey: g.actorKey) == nil)
        #expect(MembershipChain(bootstrap: chain, row: add, rowSeq: 8, actorKey: { _, _ in DeviceKey().publicKey }) == nil)
        #expect(MembershipChain(bootstrap: chain, row: add, rowSeq: 8, actorKey: { _, _ in nil }) == nil)
        #expect(MembershipChain(bootstrap: [.init(seq: 9, commit: create), .init(seq: 8, commit: add)], row: add, rowSeq: 8, actorKey: g.actorKey) == nil)

        // Across a key replacement: the creator's old device signed version 1, and its key is
        // found by walking prev_hash back from the pinned list.
        var ana = g.accounts[a]!
        let oldList = ana.head
        ana.replaceKey(newDevice: id(0x77))
        var trust = try ContactTrust(firstContact: ana.head)
        let lookup: MembershipChain.ActorKey = { account, device in account == a ? trust.historicalDeviceKey(device) : g.actorKey(account, device) }
        #expect(MembershipChain(bootstrap: chain, row: add, rowSeq: 8, actorKey: lookup) == nil)
        #expect({ trust.addHistory([oldList]) }())
        let again: MembershipChain.ActorKey = { account, device in account == a ? trust.historicalDeviceKey(device) : g.actorKey(account, device) }
        #expect(MembershipChain(bootstrap: chain, row: add, rowSeq: 8, actorKey: again) != nil)
    }

    @Test func envelopesAreCheckedAtTheVersionThatCoversTheirSeq() throws {
        var g = TestGroup()
        let a = g.account(1), b = g.account(2), c = g.account(3)
        let create = g.sign(.create, by: a, after: nil, members: [admin(a), member(b)])
        var m = try #require(MembershipChain(bootstrap: [.init(seq: 1, commit: create)], row: create, rowSeq: 1, actorKey: g.actorKey))
        let s1 = m.receiveState
        let add = g.sign(.add, by: a, after: s1, targets: [c], members: [admin(a), member(b), member(c)])
        let key = g.actorKey(a, g.accounts[a]!.firstDevice)

        #expect(m.check(version: 1, hash: s1.hash, sender: b, seq: 5) == .member(isAdmin: false))
        #expect(m.check(version: 1, hash: s1.hash, sender: a, seq: 5) == .member(isAdmin: true))
        #expect(m.check(version: 1, hash: s1.hash, sender: c, seq: 5) == .notMember)
        #expect(m.check(version: 1, hash: Crypto.sha256(Data()), sender: b, seq: 5) == .fork)
        #expect(m.check(version: 2, hash: add.commitHash, sender: c, seq: 9) == .needCommits)

        #expect({ m.admit(rowSeq: 5) && !m.admit(rowSeq: 5) && !m.admit(rowSeq: 4) }())
        #expect({ m.applyCommitRow(add, seq: 8, actorKey: nil) == .needActorList(account: a) }())
        #expect({ m.applyCommitRow(add, seq: 5, actorKey: key) == .refusedSeq }())
        #expect({ m.applyCommitRow(add, seq: 8, actorKey: key) == .applied }())
        #expect({ m.applyCommitRow(add, seq: 8, actorKey: key) == .skipped }())
        #expect({ m.applyCommitRow(create, seq: 20, actorKey: key) == .skipped }())  // the head again at enrollment
        // Version 2 covers seq above 8; version 1 still covers what came before it, whenever it is checked.
        #expect(m.check(version: 2, hash: add.commitHash, sender: c, seq: 9) == .member(isAdmin: false))
        #expect(m.check(version: 1, hash: s1.hash, sender: b, seq: 7) == .member(isAdmin: false))
        #expect(m.check(version: 1, hash: s1.hash, sender: b, seq: 9) == .notMember)
        #expect(m.check(version: 2, hash: add.commitHash, sender: c, seq: 7) == .notMember)
        // An `ephemeral` envelope has no seq: the receive state.
        #expect(m.check(version: 2, hash: add.commitHash, sender: c, seq: nil) == .member(isAdmin: false))
        #expect(m.check(version: 1, hash: s1.hash, sender: b, seq: nil) == .notMember)
    }

    /// Review M2: a commit row that waited for its actor's key applies at its own `seq`, after
    /// later rows of the conversation were admitted; the version it makes covers them.
    @Test func aHeldCommitAppliesAtItsOwnPlace() throws {
        var g = TestGroup()
        let a = g.account(1), b = g.account(2), c = g.account(3)
        let create = g.sign(.create, by: a, after: nil, members: [admin(a), member(b)])
        var m = try #require(MembershipChain(bootstrap: [.init(seq: 1, commit: create)], row: create, rowSeq: 1, actorKey: g.actorKey))
        let add = g.sign(.add, by: a, after: m.receiveState, targets: [c], members: [admin(a), member(b), member(c)])
        let key = g.actorKey(a, g.accounts[a]!.firstDevice)
        // The commit at seq 4 waits; an envelope at seq 6 is admitted meanwhile.
        #expect(m.admit(rowSeq: 4))
        #expect(m.admit(rowSeq: 6))
        #expect({ m.applyCommitRow(add, seq: 4, actorKey: key) == .refusedSeq }())
        #expect({ m.applyCommitRow(add, seq: 4, actorKey: key, admitted: true) == .applied }())
        #expect(m.lastRowSeq == 6)
        #expect(m.check(version: 2, hash: add.commitHash, sender: c, seq: 6) == .member(isAdmin: false))
        #expect(m.check(version: 1, hash: create.commitHash, sender: b, seq: 3) == .member(isAdmin: false))
    }

    /// State test "a commit race (two admins, one 409, resealed send)" (protocol §15).
    @Test func commitRaceThenResealThenFork() throws {
        var g = TestGroup()
        let a = g.account(1), b = g.account(2), c = g.account(3), d = g.account(4)
        let create = g.sign(.create, by: a, after: nil, members: [admin(a), admin(b)])
        var m = try #require(MembershipChain(bootstrap: [.init(seq: 1, commit: create)], row: create, rowSeq: 1, actorKey: g.actorKey))
        let s1 = m.receiveState
        // Both admins sign version 2; Ben's takes the seq first. Ana gets 409 with Ben's commit.
        let bens = g.sign(.add, by: b, after: s1, targets: [c], members: [admin(a), admin(b), member(c)])
        let anas = g.sign(.add, by: a, after: s1, targets: [d], members: [admin(a), admin(b), member(d)])
        #expect({ m.handleStale(headVersion: 2, commits: [bens], actorKey: g.actorKey) == .reseal }())
        #expect(m.sendState.version == 2 && m.sendState.role(of: c) == .member && m.receiveState.version == 1)
        #expect(m.sendRefusal(for: a) == nil && m.sendRefusal(for: d) == .notMember)
        // Ana re-validates her intent against the new state and re-signs on top of it.
        let s2 = m.sendState
        let resigned = g.sign(.add, by: a, after: s2, targets: [d], members: [admin(a), admin(b), member(c), member(d)])
        #expect(CommitRules.isValid(resigned.commit, after: s2) && !CommitRules.isValid(anas.commit, after: s2))
        // The matching row arrives: the receive state catches up.
        let bKey = g.actorKey(b, g.accounts[b]!.firstDevice)
        #expect({ m.applyCommitRow(bens, seq: 4, actorKey: bKey) == .applied }())
        #expect(m.receiveState.version == 2 && m.ahead.isEmpty)

        // A row whose hash differs from the send state's at that version is a fork.
        var forked = try #require(MembershipChain(bootstrap: [.init(seq: 1, commit: create)], row: create, rowSeq: 1, actorKey: g.actorKey))
        _ = forked.handleStale(headVersion: 2, commits: [bens], actorKey: g.actorKey)
        #expect({ forked.applyCommitRow(anas, seq: 4, actorKey: g.actorKey(a, g.accounts[a]!.firstDevice)) == .fork }())
        #expect(forked.unverifiable && forked.sendRefusal(for: a) == .cannotVerify)
        #expect(forked.check(version: 1, hash: s1.hash, sender: a, seq: 9) == .fork)
        #expect({ forked.applyCommitRow(bens, seq: 5, actorKey: bKey) == .unverifiable }())
        // A second commit at a version already applied, and a wrong pred_hash: forks too.
        var second = m
        #expect({ second.applyCommitRow(anas, seq: 6, actorKey: g.actorKey(a, g.accounts[a]!.firstDevice)) == .fork }())
        // A row that does not validate (a member acting as admin) stops the conversation.
        var invalid = m
        let rogue = g.sign(.remove, by: c, after: m.receiveState, targets: [b], members: [admin(a), member(c)])
        #expect({ invalid.applyCommitRow(rogue, seq: 6, actorKey: g.actorKey(c, g.accounts[c]!.firstDevice)) == .invalid && invalid.unverifiable }())
        // A server that is behind (rule 9): a head below the device's own version.
        var behind = m
        #expect({ behind.handleStale(headVersion: 1, commits: [create], actorKey: g.actorKey) == .cannotVerify && behind.unverifiable }())
        var missing = m
        #expect({ missing.handleNotFound() == .cannotVerify && missing.unverifiable }())
    }

    @Test func gapsAreFilledNotForked() throws {
        var g = TestGroup()
        let a = g.account(1), b = g.account(2), c = g.account(3), d = g.account(4)
        let create = g.sign(.create, by: a, after: nil, members: [admin(a), member(b)])
        var m = try #require(MembershipChain(bootstrap: [.init(seq: 1, commit: create)], row: create, rowSeq: 1, actorKey: g.actorKey))
        func next(_ c: SignedCommit) -> MembershipState { MembershipState(kind: .group, version: c.commit.newVersion, hash: c.commitHash, members: c.commit.members) }
        let v2 = g.sign(.add, by: a, after: m.receiveState, targets: [c], members: [admin(a), member(b), member(c)])
        let v3 = g.sign(.add, by: a, after: next(v2), targets: [d], members: [admin(a), member(b), member(c), member(d)])
        let v4 = g.sign(.remove, by: a, after: next(v3), targets: [c], members: [admin(a), member(b), member(d)])
        let key = g.actorKey(a, g.accounts[a]!.firstDevice)
        // Rows for versions 2 and 3 expired; the row for version 4 arrives.
        #expect({ m.applyCommitRow(v4, seq: 30, actorKey: key) == .gap(after: 1, through: 3) }())
        var broken = m
        #expect({ !broken.fillGap([.init(seq: 10, commit: v3)], before: 30, actorKey: g.actorKey) && broken.unverifiable }())
        // A recovered commit cannot sit after the row that showed the gap.
        var late = m
        #expect({ !late.fillGap([.init(seq: 10, commit: v2), .init(seq: 100, commit: v3)], before: 30, actorKey: g.actorKey) && late.unverifiable }())
        #expect({ m.fillGap([.init(seq: 20, commit: v3), .init(seq: 10, commit: v2)], before: 30, actorKey: g.actorKey) }())
        var below = m
        #expect({ below.applyCommitRow(v4, seq: 15, actorKey: key) == .invalid }())
        #expect({ m.applyCommitRow(v4, seq: 30, actorKey: key) == .applied && !m.unverifiable }())
        #expect(m.check(version: 3, hash: v3.commitHash, sender: c, seq: 25) == .member(isAdmin: false))
        #expect(m.check(version: 4, hash: v4.commitHash, sender: c, seq: 31) == .notMember)
    }

    /// Rule 9: a DM's create commit may be replaced after a server restore; never a fork.
    @Test func aDMIsMadeAgainAndAdopted() throws {
        var g = TestGroup()
        let a = g.account(1), b = g.account(2)
        let dm = Identifiers.dmConversationID(a, b)
        let first = g.sign(.create, by: a, after: nil, members: [admin(a), admin(b)], kind: .dm, conversation: dm)
        let aKey = g.actorKey(a, g.accounts[a]!.firstDevice)!
        var m = try #require(MembershipChain(created: first, actorKey: aKey))
        #expect(m.sendRefusal(for: a) == nil)
        #expect({ m.applyCommitRow(first, seq: 3, actorKey: aKey) == .applied && m.receive[0].seq == 3 }())
        #expect({ m.handleNotFound() == .recreateDM && !m.unverifiable }())
        let second = try SignedCommit(
            signing: try Commit(conversationID: dm, kind: .dm, predVersion: 0, predHash: .zero, op: .create, actorAccount: b, actorDevice: g.accounts[b]!.firstDevice, issuedAt: 77, targets: [], members: [admin(a), admin(b)]),
            with: g.accounts[b]!.devices[g.accounts[b]!.firstDevice]!
        )
        // 409 `exists` with the other create: the send state takes it; then its row moves the chain.
        #expect({ m.handleStale(headVersion: 1, commits: [second], actorKey: g.actorKey) == .reseal }())
        #expect(m.sendState.hash == second.commitHash && m.receiveState.hash == first.commitHash)
        #expect({ m.applyCommitRow(second, seq: 50, actorKey: g.actorKey(b, g.accounts[b]!.firstDevice)) == .applied }())
        // Envelopes are checked against the create commit with the highest seq below their own.
        #expect(m.check(version: 1, hash: first.commitHash, sender: b, seq: 40) == .member(isAdmin: true))
        #expect(m.check(version: 1, hash: second.commitHash, sender: b, seq: 51) == .member(isAdmin: true))
        #expect(m.check(version: 1, hash: first.commitHash, sender: b, seq: 51) == .fork)
        #expect(!m.unverifiable)
        // Anything but a valid create for the same two people stops it.
        var bad = m
        let other = g.sign(.create, by: a, after: nil, members: [admin(a)], kind: .group, conversation: dm)
        #expect({ bad.applyCommitRow(other, seq: 60, actorKey: aKey) == .invalid }())
    }
}
