import Foundation
import MessagesCore
import PlainSQLite

// What the app writes for its extensions (docs/messages-storage.md S6.19, S6.21, S11.6; protocol
// §14): the session file, the trust snapshot, and the import of the Share extension's records.
extension MessagesEngine: HandoffOutbox {
    /// `Messages/session`: signed in or out, with a generation that grows at each change, so an
    /// extension never acts on a snapshot or a record of another sign-in.
    ///
    /// A session the server ended or an account it banned stays signed in here (the Passport says
    /// "Sign in again" or why), but the file says so (`ended`), so the Share extension stops
    /// offering to send. Only `ended` changing keeps the generation: what the extension saved
    /// waits for the account (a ban can be lifted) rather than being dropped.
    @discardableResult
    func writeSessionFile(signedIn: Bool) -> Bool {
        guard let s = scope, let files = config.shared else { return true }
        if signedIn, signOutQuarantined { return false }
        let previous: MessagesSessionFile?
        do {
            previous = try MessagesSessionFile.readChecked(files.session)
        } catch {
            Self.logFailure("messages.sessionFile", error)
            return false
        }
        let account = signedIn ? own?.account : nil, device = signedIn ? own?.device : nil
        let ended = signedIn ? sharedEnded : nil
        let same = previous.map { $0.signedIn == signedIn && $0.accountID == account && $0.deviceID == device } ?? false
        if same, previous?.ended == ended {
            s.sharedGeneration = (signedIn && previous?.isGenerationExhausted != true) ? previous?.generation : nil
            if signedIn {
                sharedSignOutInvalidation = nil
            } else {
                MessagesSignOutMark.remove(in: files, ifStill: nil)
                _ = removeSharedTrustSnapshot(in: files)
            }
            return true
        }
        let previousGeneration = previous?.generation ?? 0
        let generation: UInt64 = same
            ? previousGeneration
            : (previousGeneration == .max ? .max : previousGeneration + 1)
        let file = MessagesSessionFile(signedIn: signedIn, generation: generation, accountID: account, deviceID: device, ended: ended)
        var wrote = false
        do {
            if sessionFileWriteFails { throw DurableFile.Failure.io(EIO) }
            try file.write(to: files.session)
            wrote = true
            s.sharedGeneration = (signedIn && generation < .max) ? generation : nil
            if signedIn {
                sharedSignOutInvalidation = nil
            }
            // A new sign-in, a sign-out, or this session's end now in the file: the extension's
            // mark has said what it had to. Kept when the file could not say it.
            if !same || ended != nil { MessagesSessionEndMark.remove(in: files, ifStill: nil) }
            if !same || !signedIn { MessagesSignOutMark.remove(in: files, ifStill: nil) }
        } catch {
            Self.logFailure("messages.sessionFile", error)
        }
        if !signedIn {
            s.sharedGeneration = nil
            // Sign Out and Delete Account delete the snapshot with the keys (plan §8).
            _ = removeSharedTrustSnapshot(in: files)
        }
        return wrote
    }

    /// Removes the shared trust snapshot and avatars through `FileRead`, returning `true` only
    /// when both are confirmed absent afterwards (round 16, item 4).
    @discardableResult
    func removeSharedTrustSnapshot(in files: MessagesSharedFiles) -> Bool {
        snapshotInputs = nil
        snapshotForced = false
        var ok = true
        do {
            try FileRead.removeIfPresent(at: files.trustSnapshot)
        } catch {
            Self.logFailure("messages.trustSnapshot", error)
            ok = false
        }
        if case .absent = FileRead.stat(at: files.trustSnapshot) {
            // Confirmed absent.
        } else {
            ok = false
        }
        do {
            try FileRead.removeIfPresent(at: files.avatars)
        } catch {
            Self.logFailure("messages.trustSnapshot", error)
            ok = false
        }
        if case .absent = FileRead.stat(at: files.avatars) {
            // Confirmed absent.
        } else {
            ok = false
        }
        return ok
    }

    /// Fail-closed shared-session invalidation for a remembered explicit Sign Out or local erase
    /// (round 16, item 4):
    /// 1. Publish `MessagesSignOutMark` (`Messages/sign-out`) for the shared session.
    /// 2. Write `Messages/session` as not signed in (`signedIn: false`).
    /// 3. Remove `trust.snapshot` and `avatars`.
    /// Any part that fails stays recorded in `sharedSignOutInvalidation` (and is re-derived from
    /// `pending-signout-intent` at launch) and is retried at every activation and launch until it
    /// succeeds.
    func invalidateSharedSessionForSignOut(
        tokenID: ID16? = nil,
        knownGeneration: UInt64? = nil,
        fresh: Bool
    ) {
        guard let files = config.shared else {
            sharedSignOutInvalidation = nil
            return
        }
        var resolvedTokenID: ID16? = tokenID
        if resolvedTokenID == nil {
            let liveToken: String? = current.token
            let rawToken: Data? = liveToken.flatMap(Base64URL.decode)
            resolvedTokenID = rawToken.flatMap(AccountLifecycle.tokenID(of:))
        }
        if resolvedTokenID == nil {
            let storedHex: String? = current.stored?.tokenID
            let storedBytes: Data? = storedHex.flatMap(Hex.decode)
            resolvedTokenID = storedBytes.flatMap { ID16($0) }
        }
        if resolvedTokenID == nil, !pendingSignOutIntentClearOwed {
            let intentHex: String? = cachedPendingSignOutIntent?.tokenID
            let intentBytes: Data? = intentHex.flatMap(Hex.decode)
            resolvedTokenID = intentBytes.flatMap { ID16($0) }
        }
        if resolvedTokenID == nil {
            let sessionRaw: Data?
            switch config.secrets.readThreeWay(.session) {
            case .present(let raw):
                sessionRaw = raw
            case .absent, .unreadable:
                sessionRaw = nil
            }
            resolvedTokenID = sessionRaw.flatMap(AccountLifecycle.tokenID(of:))
        }
        if resolvedTokenID == nil {
            resolvedTokenID = sharedSignOutInvalidation?.tokenID
        }
        var rawGeneration: UInt64? = knownGeneration
        if rawGeneration == nil {
            rawGeneration = current.sharedGeneration
        }
        if rawGeneration == nil {
            rawGeneration = sharedSignOutInvalidation?.knownGeneration
        }
        let resolvedGeneration: UInt64? = rawGeneration.flatMap { $0 == .max ? nil : $0 }
        var obligation: SharedSignOutInvalidation
        if fresh || sharedSignOutInvalidation == nil {
            obligation = SharedSignOutInvalidation(
                tokenID: resolvedTokenID,
                knownGeneration: resolvedGeneration,
                signOutMarkNeedsPublish: true,
                sessionFileNeedsWrite: true,
                trustSnapshotNeedsRemoval: true
            )
        } else {
            obligation = sharedSignOutInvalidation!
            if let resolvedTokenID { obligation.tokenID = resolvedTokenID }
            if let resolvedGeneration { obligation.knownGeneration = resolvedGeneration }
        }

        if obligation.signOutMarkNeedsPublish || obligation.sessionFileNeedsWrite {
            switch MessagesSessionFile.readThreeWay(files.session) {
            case .present(let file) where file.signedIn:
                let markGeneration: UInt64 = file.isGenerationExhausted ? 0 : file.generation
                if !file.isGenerationExhausted {
                    obligation.knownGeneration = file.generation
                }
                if let id = obligation.tokenID {
                    let mark = MessagesSignOutMark(generation: markGeneration, tokenID: id)
                    obligation.signOutMarkNeedsPublish = !mark.publish(in: files)
                } else {
                    obligation.signOutMarkNeedsPublish = true
                }
            case .unreadable:
                if let id = obligation.tokenID {
                    let known = obligation.knownGeneration.flatMap { $0 == .max ? nil : $0 } ?? 0
                    let mark = MessagesSignOutMark(generation: known, tokenID: id)
                    obligation.signOutMarkNeedsPublish = !mark.publish(in: files)
                } else {
                    obligation.signOutMarkNeedsPublish = true
                }
            case .absent, .present:
                obligation.signOutMarkNeedsPublish = false
            }
        }

        if obligation.sessionFileNeedsWrite {
            let wrote = Self.$bound.withValue(current.key) {
                writeSessionFile(signedIn: false)
            }
            if wrote {
                obligation.sessionFileNeedsWrite = false
                obligation.signOutMarkNeedsPublish = false
            }
        }

        if obligation.trustSnapshotNeedsRemoval {
            let removed = Self.$bound.withValue(current.key) {
                removeSharedTrustSnapshot(in: files)
            }
            if removed {
                obligation.trustSnapshotNeedsRemoval = false
            }
        }

        sharedSignOutInvalidation = obligation.isComplete ? nil : obligation
    }

    /// Retries any outstanding shared-session invalidation steps from `sharedSignOutInvalidation`.
    func retrySharedSignOutInvalidation() {
        guard sharedSignOutInvalidation != nil else { return }
        invalidateSharedSessionForSignOut(fresh: false)
    }

    /// What the session file says of a signed-in device that cannot use Messages. A device
    /// signed in again but not enrolled under the new session yet is still "Sign in again" to
    /// the extensions: the file's device and the snapshot are the old session's.
    var sharedEnded: MessagesSessionFile.Ended? {
        guard let session else { return nil }
        if session.banned { return .banned }
        if session.invalid || (!sessionItemUnreadable && token == nil) || !session.enrolled { return .signInAgain }
        return nil
    }

    /// After an account state change: the file follows a session that ended or a ban (and its
    /// lifting). Only for a device whose file says signed in to this device; a sign-in, an
    /// enrollment and a sign-out write it themselves.
    func updateSessionFileEnded() {
        guard !signOutQuarantined, let s = scope, let files = config.shared, let own = s.own, s.stored != nil,
              case .present(let previous) = MessagesSessionFile.readThreeWay(files.session), previous.signedIn,
              previous.accountID == own.account, previous.deviceID == own.device, previous.ended != sharedEnded
        else { return }
        writeSessionFile(signedIn: true)
    }

    /// The Share extension's mark (`MessagesSessionEndMark`): the server refused its send. Plain
    /// asks the server itself, once, and takes the answer as its own (a ban, or the session's
    /// end through `handleSessionError`); then the mark goes. A mark for another session or
    /// token goes unread. No answer (offline): it stays for the next activation, and the
    /// extension keeps saying what it heard.
    func checkSessionEndMark() async {
        guard let s = scope, let files = config.shared,
              case .present(let mark) = MessagesSessionEndMark.readThreeWay(files.sessionEndMark)
        else { return }
        if sessionItemUnreadable { return }
        let sessionFile: MessagesSessionFile?
        do {
            sessionFile = try MessagesSessionFile.readChecked(files.session)
        } catch {
            Self.logFailure("messages.sessionFile", error)
            return
        }
        // Only the mark that was read, under the mark's lock: one the extension wrote since is
        // left for the next pass.
        func remove() { MessagesSessionEndMark.remove(in: files, ifStill: mark) }
        guard let token = s.token, let session = sessionFile,
              mark.applies(to: session, token: Base64URL.decode(token))
        else {
            return remove()
        }
        s.statusAsks &+= 1
        let ask = s.statusAsks
        do {
            let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: token)
            // Another sign-in or a sign-out while this asked: the answer is about a session that
            // is gone, and the mark with it (the next pass removes it).
            guard s.live, s.token == token else { return }
            await applyStatus(status, ask: ask)
            // A write an earlier pass could not make is tried again here.
            updateSessionFileEnded()
            // Gone only once the session file says what the server said (a write that failed
            // keeps it, and the extension keeps refusing).
            if case .present(let currentSession) = MessagesSessionFile.readThreeWay(files.session),
               currentSession.ended == sharedEnded
            {
                remove()
            }
        } catch {
            guard s.live, s.token == token else { return }
            // The session's end, through the same path as any call's (it checks the token too).
            handleSessionError(error, token: token, asksRule: false)
            // No answer, or not now: asked again at the next activation.
            if error.isUnknownOutcome || error.status == 429 { return }
            if case .present(let currentSession) = MessagesSessionFile.readThreeWay(files.session),
               currentSession.ended == sharedEnded
            {
                remove()
            }
        }
    }

    /// Writes the trust snapshot when what it is made from changed since the last one; `force`
    /// writes it whatever (at each return to Plain and in a background wake, so the Share sheet
    /// never lists from a file an earlier run left). One write at a time: a call made during a
    /// write runs once that write ends, so an older read never replaces a newer one on disk
    /// (TestFlight 2612070846: the sheet said "No conversations yet" to an account with friends).
    func writeTrustSnapshotIfNeeded(force: Bool = false) async {
        guard !signOutQuarantined, let s = scope else { return }
        snapshotRequestKey = s.key
        // Kept as a flag until the next write starts: clearing the inputs here was undone by a
        // write under way, which set them as it ended, so the forced write found nothing changed
        // and an older file stayed (a full parallel test run hit it).
        if force { snapshotForced = true }
        if snapshotWriting {
            snapshotAgain = true
            return
        }
        snapshotWriting = true
        // On a task of its own: a caller's cancel (iOS ending a background refresh) would throw out
        // of the store's reads, which look like a store that cannot be read, and the file would go
        // (the Share sheet empty, every notification "New message"). Kept as it was instead, it
        // could show what was hidden or blocked since. One short read and one small file: it
        // finishes. The calls folded into this write do not depend on this caller either.
        await Task { await self.writeRequestedTrustSnapshots() }.value
    }

    private func writeRequestedTrustSnapshots() async {
        defer { snapshotWriting = false }
        repeat {
            snapshotAgain = false
            let forced = snapshotForced
            snapshotForced = false
            let key = snapshotRequestKey
            await inSession(key) {
                await self.writeTrustSnapshotPass(forced: forced)
            }
        } while snapshotAgain
    }

    private func writeTrustSnapshotPass(forced: Bool) async {
        guard let s = scope else { return }
        if forced { s.snapshotInputs = nil }
        await writeTrustSnapshotOnce()
    }

    /// The trust snapshot: the pins and accepted lists, the conversations (most recently active
    /// first) with their members. Extensions fail closed on anything not in it. Written when its
    /// inputs changed: the trust generation (pins, lists, members, conversations), but also the
    /// order of the conversations (a new message moves one up, the Share sheet lists by it) and
    /// the blocks (a block changes no trust row, yet the extensions must stop showing the person).
    private func writeTrustSnapshotOnce() async {
        guard !signOutQuarantined, let s = scope, let files = config.shared, let startStore = s.store, let own = s.own, s.stored?.enrolled == true else { return }
        struct Read: Sendable {
            var generation: Int64 = 0
            var handle = ""
            var contacts: [(account: String, handle: String, name: String, photo: String?)] = []
            var blocked: Set<String> = []
            var conversations: [(id: String, kind: Int64, state: Int64, title: String?, muted: Int64?, hides: Bool, photo: String?)] = []
            var marked: [String: Set<String>] = [:]
        }
        guard let read = try? await startStore.read({ db -> Read in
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
                db,
                // A group's photo, once this account accepted the group (a request shows none).
                sql: """
                    SELECT c.server_id, c.kind, c.state, c.title, c.muted_until, c.hides_media, a.file_name FROM conversation c
                    LEFT JOIN attachment a ON a.id = c.avatar_attachment_id AND a.state = 2 AND c.kind = 1 AND c.state = 0
                      AND c.photo_hash IS NOT NULL AND a.file_name = 'avatar-' || lower(hex(c.photo_hash)) || '.jpg'
                    WHERE c.state IN (0, 1) ORDER BY c.last_activity_at DESC
                    """
            ).map { ($0["server_id"], $0["kind"], $0["state"], $0["title"], $0["muted_until"], ($0["hides_media"] as Int64) == 1, $0["file_name"]) }
            for row in try Row.fetchAll(db, sql: "SELECT conversation, message FROM hidden_mark") {
                out.marked[row["conversation"], default: []].insert(row["message"])
            }
            return out
        }) else {
            if s.live { failClosed(files: files, own: own) }
            return
        }
        guard s.live else { return }
        // Plain Team's picture is the app icon the app handed over (`setPlainTeamPicture`), never
        // a photo its account sent.
        let teamPicture = config.plainTeam != nil ? plainTeamPicture : nil
        let teamPictureName = teamPicture.map(TrustSnapshot.avatarFileName)
        let inputs = SnapshotInputs(
            generation: read.generation, order: read.conversations.map(\.id), blocked: read.blocked,
            hidden: Set(read.conversations.filter(\.hides).map(\.id)), marked: read.marked,
            shown: read.conversations.map { "\($0.id)|\($0.title ?? "")|\($0.photo ?? "")" } + read.contacts.map { "\($0.account)|\($0.name)|\($0.photo ?? "")" }
                + ["plain.team|\(teamPictureName ?? "")"]
        )
        guard inputs != s.snapshotInputs else { return }

        var contacts = [TrustSnapshot.Contact]()
        // A friend's photo is the notification's sender picture: its App Group copy, by name.
        var avatars = [String: String]()
        for c in read.contacts {
            guard s.live else { return }
            guard let account = ID16(uuidString: c.account), account != own.account, let pin = await pin(of: account) else { continue }
            guard s.live else { return }
            var avatar: String?
            if account == config.plainTeam {
                // Never the photo its account sent: none until the app hands the icon over.
                if let teamPictureName {
                    avatars[teamPictureName] = ""
                    avatar = teamPictureName
                }
            } else if let file = c.photo, file.hasPrefix("avatar-"), file.hasSuffix(".jpg") {
                let name = String(file.dropFirst("avatar-".count).dropLast(".jpg".count))
                avatars[name] = file
                avatar = name
            }
            contacts.append(TrustSnapshot.Contact(pin, handle: c.handle, name: c.name, avatar: avatar, blocked: read.blocked.contains(c.account)))
        }
        var conversations = [TrustSnapshot.Conversation]()
        for c in read.conversations {
            guard s.live else { return }
            guard let id = ID16(uuidString: c.id), let chain = await chain(of: id) else { continue }
            guard s.live else { return }
            let state = chain.receiveState
            // A group's photo is the notification's and the share sheet's picture of it.
            var avatar: String?
            if let file = c.photo, file.hasPrefix("avatar-"), file.hasSuffix(".jpg") {
                let name = String(file.dropFirst("avatar-".count).dropLast(".jpg".count))
                avatars[name] = file
                avatar = name
            }
            conversations.append(TrustSnapshot.Conversation(
                id: id, kind: chain.kind, name: c.title, avatar: avatar, membershipVersion: state.version, membershipHash: state.hash,
                members: state.members, state: c.state == StoredConversationState.request.rawValue ? .request : .accepted,
                mutedUntil: c.muted.map { $0 == Int64.max ? UInt64(Int64.max) : UInt64(max(0, $0)) },
                hidesMedia: c.hides, hasHidden: read.marked[c.id] != nil,
                hiddenMessages: Set((read.marked[c.id] ?? []).compactMap(ID16.init(uuidString:)))
            ))
        }
        guard let selfList = await pin(of: own.account)?.head else {
            if s.live { failClosed(files: files, own: own) }
            return
        }
        // Signed out, or another sign-in, while this was read: neither avatar pruning, snapshot-key
        // creation nor publishing may run for a retired session (design §9 [r15]).
        guard s.live, !signOutQuarantined, s.own?.account == own.account, s.own?.device == own.device, s.stored?.enrolled == true else { return }
        if let teamPicture, let teamPictureName { copyAvatarForExtensions(teamPicture, name: teamPictureName) }
        keepExtensionAvatars(avatars)
        // The snapshot key: 32 random bytes in the shared Keychain group, made once.
        let key: Data
        do {
            if let existing = try config.secrets.readThreeWay(.snapshotKey).valueOrAbsent() {
                key = existing
            } else {
                let made = Crypto.random32()
                try config.secrets.write(.snapshotKey, made)
                key = made
            }
        } catch {
            Self.logFailure("messages.snapshotKey", error)
            return
        }
        var snapshot = TrustSnapshot(
            generation: UInt64(max(0, read.generation)), generatedAt: nowMs, accountID: own.account, deviceID: own.device,
            selfHandle: read.handle, contacts: contacts, conversations: conversations, selfList: selfList
        )
        snapshot.selfName = ownShownName
        guard let bytes = snapshot.file(key: key) else {
            failClosed(files: files, own: own)
            return
        }
        do {
            try DurableFile.publish(bytes, at: files.trustSnapshot)
            s.snapshotInputs = inputs
            if let name = config.trustNotification {
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
            }
        } catch {
            Self.logFailure("messages.trustSnapshot", error)
            failClosed(files: files, own: own)
        }
    }

    /// A snapshot that could not be built or written (the store's read, this account's own key
    /// data, the file key, the write): the file on disk goes, whatever changed, as it may let
    /// through what is hidden now (a caption in a chat that turned on Hide Media, a message
    /// marked hidden). Without it the extension removes its message rows and shows "New message"
    /// for every push; the next write puts it back (Codex code rounds 9 and 10).
    private func failClosed(files: MessagesSharedFiles, own: OwnIdentity) {
        // Signed out, or another sign-in, meanwhile: the sign-out deleted the file already.
        guard let s = scope, s.live, s.own?.account == own.account, s.own?.device == own.device else { return }
        s.snapshotInputs = nil
        do {
            try FileRead.removeIfPresent(at: files.trustSnapshot)
        } catch {
            Self.logFailure("messages.trustSnapshotRemove", error)
        }
    }

    // MARK: HandoffOutbox (storage S6.21 step 3)

    /// Imports one Share extension record under the record's own client id: the message and its
    /// outbox row commit together, and a second import of the same id changes nothing.
    ///
    /// A record the extension sealed carries its bundle: the outbox row starts with those exact
    /// bytes, so whatever the extension's post did, the next one is the same bundle and the
    /// server answers once (protocol §14 "Handoff records" rules 3 and 4). A record the extension
    /// saw accepted also carries the server's answer, and the message is sent from the start.
    nonisolated func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?
    ) async -> Bool {
        await importHandoff(
            clientID: clientID, message: message, conversationID: conversationID,
            generation: generation, accountID: accountID, deviceID: deviceID,
            sealed: sealed, sent: sent, picture: nil
        )
    }

    nonisolated func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?, picture: HandoffRecord.Picture?
    ) async -> Bool {
        await importHandoff(
            clientID: clientID, message: message, conversationID: conversationID,
            generation: generation, accountID: accountID, deviceID: deviceID,
            sealed: sealed, sent: sent, picture: picture
        )
    }

    private func importHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?, picture: HandoffRecord.Picture?
    ) async -> Bool {
        await boot()
        return await withSession(orElse: false) {
            await performImportHandoff(
                clientID: clientID, message: message, conversationID: conversationID,
                generation: generation, accountID: accountID, deviceID: deviceID,
                sealed: sealed, sent: sent, picture: picture
            )
        }
    }

    private func performImportHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?, picture: HandoffRecord.Picture?
    ) async -> Bool {
        guard let s = scope, let own = s.own,
              generation < .max,
              s.sharedGeneration == generation,
              let originAccount = accountID.flatMap(ID16.init(uuidString:)),
              let originDevice = deviceID.flatMap(ID16.init(uuidString:)),
              originAccount == own.account, originDevice == own.device
        else { return false }
        guard let client = ID16(uuidString: clientID), let conversation = ID16(uuidString: conversationID) else { return false }
        // Only a bundle that is this record's own, from this device, whole: any other is left out
        // and the outbox seals afresh under the same id (`id_reused` then says it had gone).
        let bundle = sealed.flatMap { data -> Wire.BundleRequest? in
            guard let request = try? Wire.decode(Wire.BundleRequest.self, from: data), request.clientID == client,
                  request.conversationID == conversation, let hash = try? request.hashInput().hash(), hash.raw == request.hash.data
            else { return nil }
            return request
        }
        let answered = bundle != nil && (sent?.seq ?? 0) > 0
        var message = message
        var uploaded: HandoffRecord.Picture?
        if sealed != nil {
            // The extension sealed this record: its card is settled, the picture in it only if
            // the extension uploaded one. That holds whatever becomes of the bundle here (it
            // goes as it is, or it does not check out and the outbox seals afresh): the bubble
            // and any seal made here carry that card, and nothing is uploaded for it again.
            uploaded = message.cardImage == nil ? nil : picture.flatMap { $0.uploaded == nil || $0.ref == nil ? nil : $0 }
            if uploaded == nil {
                message.cardImage = nil
                message.card?.imageAspect = nil
                message.card?.imageThumb = nil
            }
        }
        // Pass already-parsed ids and `admission: nil` so idempotent handoff replay resolves
        // durable identity directly and never registers a cancellable admission that could
        // intercept Undo Send or Delete for an existing row (C3/A2, C7).
        guard await storeParsedOutcome(
            message, client: client, conversation: conversation, conversationID: conversationID,
            sealed: bundle == nil ? nil : sealed, answered: answered, uploaded: uploaded,
            fromShare: true, admission: nil
        ) == .stored
        else { return false }
        guard let bundle, let sent, sent.seq > 0, let store else { return true }
        // The extension has the server's answer: the row this import just made (and only that
        // one: a message that was already here has no sealed row of this id) is settled with it.
        let item = try? await store.read { db -> OutboxItem? in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT o.id, o.conversation_id, o.message_id, o.content, o.attempts, o.created_at, o.bundle, m.client_id AS message_client
                    FROM outbox o LEFT JOIN message m ON m.id = o.message_id WHERE o.client_id = ? AND o.kind = 0 AND o.state = 2
                    """,
                arguments: [client.bytes]
            ), let content = try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data), (row["bundle"] as Data?) == sealed
            else { return nil }
            return OutboxItem(
                id: row["id"], clientID: client, conversation: conversation, conversationRow: row["conversation_id"], messageID: row["message_id"],
                kind: .message, content: content, state: .sealed, attempts: Int(row["attempts"] as Int64),
                createdAt: UInt64(row["created_at"] as Int64), bundle: sealed, messageClient: row["message_client"]
            )
        }
        if let item { await settle(item, .sent(seq: sent.seq, at: sent.acceptedAt, excluded: bundle.excluded)) }
        return true
    }
}

/// What one trust snapshot was made from: the next is written only when these differ.
struct SnapshotInputs: Equatable, Sendable {
    var generation: Int64
    /// The conversations' ids, most recently active first.
    var order: [String]
    var blocked: Set<String>
    /// Chats with Hide Media, and each chat's hidden messages: the extension's notifications
    /// read them, so a change writes the snapshot again.
    var hidden: Set<String> = []
    var marked: [String: Set<String>] = [:]
    /// Each conversation's and friend's name and photo as the snapshot shows them: a photo
    /// removed or a name changed writes it again, and the App Group's copies follow (a photo
    /// that left does not stay there until some other change).
    var shown: [String] = []
}
