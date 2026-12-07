import Foundation
import MessagesCore
import PlainSQLite

// What the app writes for its extensions (docs/messages-storage.md S6.19, S6.21, S11.6; protocol
// §14): the session file, the trust snapshot, and the import of the Share extension's records.
extension MessagesEngine: HandoffOutbox {
    /// `Messages/session`: signed in or out, with a generation that grows at each change, so an
    /// extension never acts on a snapshot or a record of another sign-in.
    func writeSessionFile(signedIn: Bool) {
        guard let files = config.shared else { return }
        let previous = MessagesSessionFile.read(files.session)
        let account = signedIn ? own?.account : nil, device = signedIn ? own?.device : nil
        if let previous, previous.signedIn == signedIn, previous.accountID == account, previous.deviceID == device { return }
        let file = MessagesSessionFile(signedIn: signedIn, generation: (previous?.generation ?? 0) + 1, accountID: account, deviceID: device)
        do { try file.write(to: files.session) } catch {
            Self.log.error("session file write failed: \(String(describing: error), privacy: .public)")
        }
        if !signedIn {
            // Sign Out and Delete Account delete the snapshot with the keys (plan §8).
            try? FileManager.default.removeItem(at: files.trustSnapshot)
            try? FileManager.default.removeItem(at: files.avatars)
            snapshotInputs = nil
        }
    }

    /// Writes the trust snapshot when what it is made from changed since the last one; `force`
    /// writes it whatever (at each return to Plain and in a background wake, so the Share sheet
    /// never lists from a file an earlier run left). One write at a time: a call made during a
    /// write runs once that write ends, so an older read never replaces a newer one on disk
    /// (TestFlight 2612070846: the sheet said "No conversations yet" to an account with friends).
    func writeTrustSnapshotIfNeeded(force: Bool = false) async {
        if force { snapshotInputs = nil }
        if snapshotWriting {
            snapshotAgain = true
            return
        }
        snapshotWriting = true
        defer { snapshotWriting = false }
        repeat {
            snapshotAgain = false
            await writeTrustSnapshotOnce()
        } while snapshotAgain
    }

    /// The trust snapshot: the pins and accepted lists, the conversations (most recently active
    /// first) with their members. Extensions fail closed on anything not in it. Written when its
    /// inputs changed: the trust generation (pins, lists, members, conversations), but also the
    /// order of the conversations (a new message moves one up, the Share sheet lists by it) and
    /// the blocks (a block changes no trust row, yet the extensions must stop showing the person).
    private func writeTrustSnapshotOnce() async {
        guard let files = config.shared, let store, let own, session?.enrolled == true else { return }
        struct Read: Sendable {
            var generation: Int64 = 0
            var handle = ""
            var contacts: [(account: String, handle: String, name: String, photo: String?)] = []
            var blocked: Set<String> = []
            var conversations: [(id: String, kind: Int64, state: Int64, title: String?, muted: Int64?)] = []
        }
        guard let read = try? await store.read({ db -> Read in
            var out = Read()
            out.generation = try db.int("SELECT generation FROM trust_state WHERE id = 1") ?? 0
            out.handle = try String.fetchOne(db, sql: "SELECT handle FROM account WHERE id = 1") ?? ""
            out.blocked = try String.fetchSet(db, sql: "SELECT account_id FROM block")
            out.contacts = try Row.fetchAll(
                db,
                sql: """
                    SELECT c.account_id, c.handle, c.display_name, a.file_name FROM contact c
                    LEFT JOIN attachment a ON a.id = c.avatar_attachment_id AND a.state = 2
                    WHERE c.device_list IS NOT NULL AND c.state != 3
                    """
            ).map { ($0["account_id"], $0["handle"] ?? "", $0["display_name"] ?? "", $0["file_name"]) }
            out.conversations = try Row.fetchAll(
                db, sql: "SELECT server_id, kind, state, title, muted_until FROM conversation WHERE state IN (0, 1) ORDER BY last_activity_at DESC"
            ).map { ($0["server_id"], $0["kind"], $0["state"], $0["title"], $0["muted_until"]) }
            return out
        }) else { return }
        let inputs = SnapshotInputs(generation: read.generation, order: read.conversations.map(\.id), blocked: read.blocked)
        guard inputs != snapshotInputs else { return }

        var contacts = [TrustSnapshot.Contact]()
        // A friend's photo is the notification's sender picture: its App Group copy, by name.
        var avatars = [String: String]()
        for c in read.contacts {
            guard let account = ID16(uuidString: c.account), account != own.account, let pin = await pin(of: account) else { continue }
            var avatar: String?
            if let file = c.photo, file.hasPrefix("avatar-"), file.hasSuffix(".jpg") {
                let name = String(file.dropFirst("avatar-".count).dropLast(".jpg".count))
                avatars[name] = file
                avatar = name
            }
            contacts.append(TrustSnapshot.Contact(pin, handle: c.handle, name: c.name, avatar: avatar, blocked: read.blocked.contains(c.account)))
        }
        keepExtensionAvatars(avatars)
        var conversations = [TrustSnapshot.Conversation]()
        for c in read.conversations {
            guard let id = ID16(uuidString: c.id), let chain = await chain(of: id) else { continue }
            let state = chain.receiveState
            conversations.append(TrustSnapshot.Conversation(
                id: id, kind: chain.kind, name: c.title, avatar: nil, membershipVersion: state.version, membershipHash: state.hash,
                members: state.members, state: c.state == StoredConversationState.request.rawValue ? .request : .accepted,
                mutedUntil: c.muted.map { $0 == Int64.max ? UInt64(Int64.max) : UInt64(max(0, $0)) }
            ))
        }
        guard let selfList = await pin(of: own.account)?.head else { return }
        // The snapshot key: 32 random bytes in the shared Keychain group, made once.
        var key = (try? config.secrets.read(.snapshotKey)).flatMap { $0 }
        if key == nil {
            let made = Crypto.random32()
            try? config.secrets.write(.snapshotKey, made)
            key = made
        }
        let snapshot = TrustSnapshot(
            generation: UInt64(max(0, read.generation)), generatedAt: nowMs, accountID: own.account, deviceID: own.device,
            selfHandle: read.handle, contacts: contacts, conversations: conversations, selfList: selfList
        )
        guard let key, let bytes = snapshot.file(key: key) else { return }
        // Signed out, or another sign-in, while this was read: the sign-out deleted the snapshot,
        // and nothing of the old session is put back.
        guard self.own?.account == own.account, self.own?.device == own.device, session?.enrolled == true else { return }
        do {
            try DurableFile.publish(bytes, at: files.trustSnapshot)
            snapshotInputs = inputs
            if let name = config.trustNotification {
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
            }
        } catch {
            Self.log.error("trust snapshot write failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: HandoffOutbox (storage S6.21 step 3)

    /// Imports one Share extension record under the record's own client id: the message and its
    /// outbox row commit together, and a second import of the same id changes nothing.
    nonisolated func enqueueHandoff(clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date) async -> Bool {
        await store(message, id: clientID, conversationID: conversationID)
    }
}

/// What one trust snapshot was made from: the next is written only when these differ.
struct SnapshotInputs: Equatable, Sendable {
    var generation: Int64
    /// The conversations' ids, most recently active first.
    var order: [String]
    var blocked: Set<String>
}
