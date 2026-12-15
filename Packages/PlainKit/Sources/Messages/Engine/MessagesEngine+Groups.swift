import Foundation
import MessagesCore
import PlainSQLite

// Groups: creation and membership changes as signed commits (docs/messages-protocol.md §10),
// the name and the photo as `group_meta` control messages (§9; the photo in
// `MessagesEngine+GroupPhoto.swift`).
extension MessagesEngine {
    func createGroup(name: String, memberAccountIDs: [String]) async throws -> String {
        try await withSession {
            try await performCreateGroup(name: name, memberAccountIDs: memberAccountIDs)
        }
    }

    private func performCreateGroup(name: String, memberAccountIDs: [String]) async throws -> String {
        guard let s = scope, let own = s.own, let deviceKey = s.deviceKey, let startStore = s.store else { throw MessagesError.notSignedIn }
        let cleaned = BodyEncoder.clean(name)
        let others = Set(memberAccountIDs.compactMap(ID16.init(uuidString:))).subtracting([own.account])
        guard others.count == Set(memberAccountIDs).subtracting([own.account.uuidString]).count else { throw MessagesError.notFound }
        guard others.count + 1 <= MessagesRules.maxGroupMembers, cleaned.unicodeScalars.count <= 64 else { throw MessagesError.tooLong }
        // Every member needs keys before anything can be sealed to them.
        await loadPins(others)
        try s.checkLive()
        guard others.allSatisfy({ s.trust[$0] != nil }) else { throw MessagesError.notFound }
        let now = nowMs
        let conversation = ID16.random()
        let signed: SignedCommit
        do {
            let commit = try Commit(
                conversationID: conversation, kind: .group, predVersion: 0, predHash: .zero, op: .create, actorAccount: own.account,
                actorDevice: own.device, issuedAt: now, targets: [],
                members: [Member(account: own.account, role: .admin)] + others.map { Member(account: $0, role: .member) }
            )
            signed = try SignedCommit(signing: commit, with: deviceKey)
        } catch { throw MessagesError.notAllowed }
        do {
            try await authed { token throws(APIError) in
                try await self.api.run("POST", "/v1/conversations/\(conversation.uuidString)/commits", token: token, body: Wire.CommitRequest(signed))
            }
        } catch { throw surfaced(error) }
        try s.checkLive()
        guard let writeStore = s.store, startStore.sameLease(writeStore) else { throw MessagesError.notSignedIn }
        guard let chain = MembershipChain(created: signed, actorKey: deviceKey.publicKey) else { throw MessagesError.notAllowed }
        let account = own.account
        let sessionKey = s.key
        // The chain counts once it is stored. A failed write leaves no group here; its create
        // commit's queue row brings it (`handleCommit`).
        do { try await writeStore.write("messages.createGroup") { db -> Void in
            try self.insertConversation(chain, state: .active, mutedUntil: nil, generation: nil, in: db, nowMs: now, own: account, sessionKey: sessionKey)
            guard let row = try db.conversationRowID(conversation) else { return }
            if !cleaned.isEmpty {
                try db.execute(sql: "UPDATE conversation SET title = ? WHERE id = ?", arguments: [cleaned, row])
                // The name travels sealed, tied to the commit it describes.
                let content = OutboxContent(
                    body: BodyEncoder.groupMeta(commit: signed.commitHash, name: cleaned), envelopeClass: EnvelopeClass.control.rawValue,
                    audience: .members
                )
                try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
            }
        } } catch { throw surfaced(error) }
        try s.checkLive()
        s.chains[conversation] = chain
        await sendProfileIfNeeded(conversation)
        await publishAll()
        wakeOutbox()
        return conversation.uuidString
    }

    func members(conversationID: String) async -> [GroupMember] {
        await withSession(orElse: []) {
            guard let store, let own else { return [] }
            let me = own.account.uuidString
            let rows = (try? await store.read { db -> [GroupMember] in
                let blocked = try String.fetchSet(db, sql: "SELECT account_id FROM block")
                return try Row.fetchAll(
                    db,
                    sql: """
                        SELECT c.account_id, c.handle, c.display_name, m.role FROM member m
                        JOIN contact c ON c.id = m.contact_id JOIN conversation v ON v.id = m.conversation_id
                        WHERE v.server_id = ? AND m.left_version IS NULL
                        """,
                    arguments: [conversationID]
                ).map { r in
                    let account: String = r["account_id"]
                    return GroupMember(
                        friend: Friend(id: account, handle: r["handle"] ?? "", name: r["display_name"], isBlocked: blocked.contains(account)),
                        isAdmin: (r["role"] as Int64) == 1, isMe: account == me
                    )
                }
            }) ?? []
            return rows.sorted { a, b in
                a.isAdmin != b.isAdmin ? a.isAdmin : a.friend.handle < b.friend.handle
            }
        }
    }

    func changeGroup(conversationID: String, change: GroupChange) async throws {
        try await withSession {
            try await performChangeGroup(conversationID: conversationID, change: change)
        }
    }

    private func performChangeGroup(conversationID: String, change: GroupChange) async throws {
        guard let s = scope, let own = s.own, let deviceKey = s.deviceKey, let startStore = s.store, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        func ids(_ list: [String]) throws -> [ID16] {
            let parsed = list.compactMap(ID16.init(uuidString:))
            guard parsed.count == list.count, !parsed.isEmpty else { throw MessagesError.notFound }
            return parsed
        }
        // Leaving (declining a group request is leaving) is stored here first, whatever the server
        // then answers or echoes: this group is never again a reason to sign an accept with no
        // tap (protocol §10A).
        // Not stored: nothing is sent, and the person can try again.
        if case .leave = change {
            do {
                try await startStore.write("messages.refuseOnLeave") { db -> Void in
                    try db.execute(sql: "UPDATE conversation SET \(Self.refusedSQL) WHERE server_id = ? AND kind = 1", arguments: [conversation.uuidString])
                }
            } catch { throw surfaced(error) }
        }
        // A commit that lost a race is built again on the new state, once (protocol §10 "Ordering").
        for attempt in 0..<2 {
            try s.checkLive()
            guard var chain = await chain(of: conversation), chain.kind == .group else { throw MessagesError.notFound }
            if chain.sendRefusal(for: own.account) != nil { throw MessagesError.notAllowed }
            let prev = chain.sendState
            let current = Set(prev.members.map(\.account))
            let op: CommitOp
            var targets: [ID16]
            var members = prev.members
            switch change {
            case .add(let list):
                targets = try ids(list).filter { !current.contains($0) }
                guard !targets.isEmpty else { return }
                guard prev.isAdmin(own.account) else { throw MessagesError.notAllowed }
                guard current.count + targets.count <= MessagesRules.maxGroupMembers else { throw MessagesError.tooLong }
                await loadPins(targets)
                try s.checkLive()
                guard targets.allSatisfy({ s.trust[$0] != nil }) else { throw MessagesError.notFound }
                op = .add
                members += targets.map { Member(account: $0, role: .member) }
            case .remove(let list):
                targets = try ids(list).filter { current.contains($0) }
                guard !targets.isEmpty else { return }
                guard prev.isAdmin(own.account), !targets.contains(own.account) else { throw MessagesError.notAllowed }
                op = .remove
                members.removeAll { targets.contains($0.account) }
            case .promote(let list), .demote(let list):
                let promote = if case .promote = change { true } else { false }
                targets = try ids(list).filter { current.contains($0) && prev.isAdmin($0) != promote }
                guard !targets.isEmpty else { return }
                guard prev.isAdmin(own.account) else { throw MessagesError.notAllowed }
                op = promote ? .promote : .demote
                members = members.map { targets.contains($0.account) ? Member(account: $0.account, role: promote ? .admin : .member) : $0 }
                // One admin always remains.
                guard members.contains(where: { $0.role == .admin }) else { throw MessagesError.notAllowed }
            case .leave:
                targets = [own.account]
                op = .leave
                members.removeAll { $0.account == own.account }
                // The only admin leaves: the member with the lowest account id becomes admin.
                if !members.isEmpty, !members.contains(where: { $0.role == .admin }) {
                    let sorted = members.sorted { $0.account < $1.account }
                    members = [Member(account: sorted[0].account, role: .admin)] + sorted.dropFirst()
                }
            }
            let now = nowMs
            let signed: SignedCommit
            do {
                let commit = try Commit(
                    conversationID: conversation, kind: .group, predVersion: prev.version, predHash: prev.hash, op: op,
                    actorAccount: own.account, actorDevice: own.device, issuedAt: now, targets: targets, members: members
                )
                signed = try SignedCommit(signing: commit, with: deviceKey)
            } catch { throw MessagesError.notAllowed }
            do {
                try await authed { token throws(APIError) in
                    try await self.api.run("POST", "/v1/conversations/\(conversation.uuidString)/commits", token: token, body: Wire.CommitRequest(signed))
                }
            } catch let error as APIError {
                guard error.code == "membership_stale", attempt == 0 else { throw surfaced(error) }
                // Someone else changed the group first: take their commits, then decide again.
                _ = await drainQueue()
                continue
            }
            // The send state moves at once; the commit's own row moves the receive chain.
            await loadPins([own.account])
            try s.checkLive()
            guard let writeStore = s.store, startStore.sameLease(writeStore) else { throw MessagesError.notSignedIn }
            let decision = chain.handleStale(
                headVersion: signed.commit.newVersion, commits: [signed], actorKey: { [trust] a, d in trust[a]?.historicalDeviceKey(d) }
            )
            let account = own.account
            let moved = chain
            let left = op == .leave
            let keys = accountDataKeys()
            let leaveAccountTag = left ? CountdownAccountTag.make(account: account, ensuringIn: config.secrets) : nil
            let sessionKey = s.key
            // The server took the commit: sends see it at once, as before. A failed write drops
            // the cache back to the stored chain, and the commit's own queue row moves it.
            if decision == .reseal { s.chains[conversation] = moved }
            let outcome: (title: String?, removed: [ID16])
            do { outcome = try await writeStore.write("messages.changeGroup") { db -> (title: String?, removed: [ID16]) in
                if decision == .reseal { try self.saveChain(moved, in: db, nowMs: now, own: account, keys: keys, sessionKey: sessionKey) }
                guard let row = try db.conversationRowID(conversation) else { return (nil, []) }
                guard left else { return (try String.fetchOne(db, sql: "SELECT title FROM conversation WHERE id = ?", arguments: [row]), []) }
                if decision != .reseal, let leaveAccountTag, !leaveAccountTag.isEmpty {
                    try CountdownActionStore.recordChatLeaveSeen(
                        accountTag: leaveAccountTag,
                        conversationServerID: conversation.uuidString,
                        in: db
                    )
                }
                // Leaving (and declining a group's request) forgets the group's records in the
                // account's history log as deleting does: its name and its photo's key.
                let forget = try Self.forgetTargets(row, server: conversation, through: nil, in: db)
                try Self.clearConversation(row, in: db)
                try db.execute(sql: "UPDATE conversation SET state = 3 WHERE id = ?", arguments: [row])
                try Self.noteForget(forget, keys: keys, in: db)
                return (nil, forget.map(\.client))
            } } catch {
                if s.live { s.chains[conversation] = nil }
                throw surfaced(error)
            }
            try s.checkLive()
            if left, !outcome.removed.isEmpty {
                emit(.messagesCommitted(conversationIDs: [conversationID], removedMessages: Self.removedMessageUUIDs([conversation: outcome.removed])))
            }
            // People just added see the group's name, not a list of handles (M25): it goes to
            // them, like the photo, when this add comes back in the queue (`handleCommit`), so a
            // name another member gave just before the add is the one they get.
            _ = outcome.title
            // And this account's name and photo (the commit's own row does it on the other
            // devices, `handleCommit`).
            if op == .add, decision == .reseal { await resendProfile(to: conversation) }
            // The group's photo goes to them when this add comes back in the queue (`handleCommit`).
            // A chat left has no photo here any more: its file goes now.
            if left {
                await recordImmediateLeaveCut(conversationServerID: conversation.uuidString)
                notifyCountdownLeave()
                await pruneGroupPhotoUploads()
                await sweepAttachmentFiles()
                await writeTrustSnapshotIfNeeded(force: true)
                Task { await self.flushHistory() }
            }
            await publishAll()
            emit(.messagesChanged(conversationID: conversationID))
            wakeOutbox()
            return
        }
    }

    /// Names the group. Any member may (owner, 2026-12-09; before, admins only: a phone on a
    /// build from before that refuses a member's `group_meta` and keeps the name it had). As
    /// with the photo, nothing changes on this device until the name comes back from the
    /// server at its `seq`: a name the server refuses (this account was just removed) never
    /// shows here, and two names given at the same moment end the same on every phone. True
    /// once it is applied here; false while it is still on its way (it stays in the outbox).
    @discardableResult
    func renameGroup(conversationID: String, name: String) async throws -> Bool {
        try await withSession {
            try await performRenameGroup(conversationID: conversationID, name: name)
        }
    }

    private func performRenameGroup(conversationID: String, name: String) async throws -> Bool {
        guard let s = scope, let own = s.own, let startStore = s.store, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        let cleaned = BodyEncoder.clean(name)
        guard cleaned.unicodeScalars.count <= 64 else { throw MessagesError.tooLong }
        guard let chain = await chain(of: conversation), chain.kind == .group else { throw MessagesError.notFound }
        try s.checkLive()
        guard let writeStore = s.store, startStore.sameLease(writeStore) else { throw MessagesError.notSignedIn }
        guard chain.sendRefusal(for: own.account) == nil else { throw MessagesError.notAllowed }
        let now = nowMs
        let hash = chain.sendState.hash
        let client = Identifiers.makeClientID(nowMs: now)
        // Before the row can go out (`setGroupPhoto`).
        s.groupChangesWaiting.insert(client)
        defer {
            s.groupChangesWaiting.remove(client)
            s.groupChangesRefused.remove(client)
        }
        do {
            try await writeStore.write("messages.renameGroup") { db in
                guard let row = try db.int("SELECT id FROM conversation WHERE server_id = ? AND state = 0", [conversation.uuidString]) else { throw MessagesError.notFound }
                let content = OutboxContent(
                    body: BodyEncoder.groupMeta(commit: hash, name: cleaned), envelopeClass: EnvelopeClass.control.rawValue, audience: .members
                )
                try Self.enqueue(content, kind: .control, clientID: client, conversationRow: row, messageID: nil, nowMs: now, in: db)
            }
        } catch { throw surfaced(error) }
        wakeOutbox()
        return try await groupChangeLanded(client, in: conversation, store: writeStore, settles: false)
    }
}
