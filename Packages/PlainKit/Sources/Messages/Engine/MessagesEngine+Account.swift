import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

// Sign-in, the handle step, device enrollment and prekeys, sign-out and Delete Account
// (docs/messages-auth.md; docs/messages-api.md §4; docs/messages-protocol.md §5 to §7).
extension MessagesEngine {
    // MARK: Sign-in

    func appleNonce(purpose: AuthPurpose) async throws -> String {
        let used = purpose == .signIn ? nil : token
        do {
            let answer: AuthWire.Nonce = try await api.call(
                "POST", "/v1/auth/apple/nonce", token: used, body: AuthWire.Purpose(purpose: purpose.rawValue)
            )
            return answer.nonce
        } catch { throw surfaced(error, token: used) }
    }

    func signInWithApple(identityToken: String, authorizationCode: String, nonce: String, inviteCode: String?, name: String?) async throws {
        await boot()
        do {
            // A sign-up that already has its ticket only needs the code (auth §6.3).
            if let ticket = signupTicket, let inviteCode {
                let signedIn: AuthWire.SignedIn = try await api.call(
                    "POST", "/v1/auth/signup", token: nil, body: AuthWire.Signup(signup_ticket: ticket, invite_code: inviteCode)
                )
                signupTicket = nil
                try await adopt(signedIn, method: .apple, suggestedName: name)
                return
            }
            let signedIn: AuthWire.SignedIn = try await api.call(
                "POST", "/v1/auth/apple", token: nil,
                body: AuthWire.Apple(
                    purpose: "sign_in", nonce: nonce, identity_token: identityToken, authorization_code: authorizationCode,
                    // "Sign in again" (a session is still on this device) never makes an account
                    // (review M10): the person picked the wrong method, they did not ask for one.
                    allow_create: session == nil
                )
            )
            try await adopt(signedIn, method: .apple, suggestedName: name)
        } catch let error as APIError {
            if error.code == "invite_required", case .http(_, _, let body, _) = error,
               let ticket = (try? JSONDecoder().decode(AuthWire.Ticket.self, from: body))?.signup_ticket
            {
                signupTicket = ticket
                if let inviteCode {
                    // The code came with the first call: redeem at once.
                    try await signInWithApple(identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce, inviteCode: inviteCode, name: name)
                    return
                }
            }
            throw surfaced(error)
        }
    }

    func reauthenticateWithApple(identityToken: String, authorizationCode: String, nonce: String) async throws {
        do {
            try await authed { token throws(APIError) in
                try await self.api.run(
                    "POST", "/v1/auth/apple", token: token,
                    body: AuthWire.Apple(
                        purpose: "reauth", nonce: nonce, identity_token: identityToken, authorization_code: authorizationCode,
                        allow_create: false
                    )
                )
            }
        } catch { throw surfaced(error) }
    }

    // MARK: Email (docs/messages-auth.md §4A)

    func emailSignInStart(email: String) async throws {
        await boot()
        do {
            try await api.run("POST", "/v1/auth/email/start", token: nil, body: AuthWire.EmailStart(email: email, purpose: nil))
        } catch { throw surfaced(error) }
    }

    func emailSignInFinish(email: String, code: String) async throws {
        await boot()
        do {
            let signedIn: AuthWire.SignedIn = try await api.call(
                "POST", "/v1/auth/email/finish", token: nil,
                body: AuthWire.EmailFinish(email: email, code: code, purpose: nil, allow_create: session == nil ? nil : false)
            )
            try await adopt(signedIn, method: .email)
        } catch { throw surfaced(error) }
    }

    func emailReauthStart() async throws {
        do {
            try await authed { token throws(APIError) in
                try await self.api.run("POST", "/v1/auth/email/start", token: token, body: AuthWire.EmailStart(email: nil, purpose: "reauth"))
            }
        } catch { throw surfaced(error) }
    }

    func emailReauthFinish(code: String) async throws {
        do {
            try await authed { token throws(APIError) in
                try await self.api.run(
                    "POST", "/v1/auth/email/finish", token: token, body: AuthWire.EmailFinish(email: nil, code: code, purpose: "reauth")
                )
            }
        } catch { throw surfaced(error) }
    }

    /// The dev server's last code for an address (Plain Dev only, like `signInForDevelopment`).
    func developmentEmailCode(email: String) async throws -> String {
        guard config.server == .dev, let secret = config.devAuthSecret, !secret.isEmpty else { throw MessagesError.notAllowed }
        do {
            let answer: AuthWire.Code = try await api.call(
                "POST", "/v1/dev/email-code", token: nil, body: AuthWire.DevEmailCode(secret: secret, email: email)
            )
            return answer.code
        } catch { throw surfaced(error) }
    }

    func signInForDevelopment(name: String) async throws {
        await boot()
        guard config.server == .dev, let secret = config.devAuthSecret, !secret.isEmpty else { throw MessagesError.notAllowed }
        do {
            let signedIn: AuthWire.SignedIn = try await api.call(
                "POST", "/v1/auth/dev", token: nil, body: AuthWire.Dev(secret: secret, name: name)
            )
            try await adopt(signedIn, method: .development)
        } catch { throw surfaced(error) }
    }

    func passkeySignInBegin(purpose: AuthPurpose) async throws -> PasskeyChallenge {
        do {
            let answer: AuthWire.PasskeyBegin = try await api.call(
                "POST", "/v1/auth/passkey/sign-in/begin", token: purpose == .signIn ? nil : token,
                body: AuthWire.Purpose(purpose: purpose.rawValue)
            )
            passkeyPurposes[answer.challenge_id] = purpose
            return PasskeyChallenge(
                challengeID: answer.challenge_id, challenge: answer.challenge.data, rpID: answer.rp_id,
                allowCredentials: (answer.allow_credentials ?? []).map(\.data)
            )
        } catch { throw surfaced(error) }
    }

    func passkeySignInFinish(
        challengeID: String, credentialID: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data,
        userHandle: Data?
    ) async throws {
        let purpose = passkeyPurposes.removeValue(forKey: challengeID) ?? .signIn
        let body = AuthWire.PasskeySignInFinish(
            challenge_id: challengeID, credential_id: Wire.B64(credentialID), client_data_json: Wire.B64(clientDataJSON),
            authenticator_data: Wire.B64(authenticatorData), signature: Wire.B64(signature),
            user_handle: userHandle.map { Wire.B64($0) }
        )
        let used = purpose == .reauth ? token : nil
        do {
            if purpose == .reauth {
                try await api.run("POST", "/v1/auth/passkey/sign-in/finish", token: used, body: body)
            } else {
                let signedIn: AuthWire.SignedIn = try await api.call("POST", "/v1/auth/passkey/sign-in/finish", token: nil, body: body)
                try await adopt(signedIn, method: .passkey)
            }
        } catch { throw surfaced(error, token: used) }
    }

    func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge {
        do {
            let answer: AuthWire.PasskeyBegin = try await api.call(
                "POST", "/v1/auth/passkey/register/begin", token: nil,
                body: AuthWire.PasskeyRegisterBeginRequest(purpose: "sign_up", invite_code: inviteCode)
            )
            return PasskeyRegistrationChallenge(
                challengeID: answer.challenge_id, challenge: answer.challenge.data, rpID: answer.rp_id,
                userID: answer.user_id?.data ?? Data(), userName: answer.user_name ?? "Plain",
                excludeCredentials: (answer.exclude_credentials ?? []).map(\.data)
            )
        } catch { throw surfaced(error) }
    }

    func passkeyRegisterFinish(challengeID: String, credentialID: Data, clientDataJSON: Data, attestationObject: Data) async throws {
        do {
            let signedIn: AuthWire.SignedIn = try await api.call(
                "POST", "/v1/auth/passkey/register/finish", token: nil,
                body: AuthWire.PasskeyRegisterFinish(
                    challenge_id: challengeID, credential_id: Wire.B64(credentialID), client_data_json: Wire.B64(clientDataJSON),
                    attestation_object: Wire.B64(attestationObject)
                )
            )
            try await adopt(signedIn, method: .passkey)
        } catch { throw surfaced(error) }
    }

    /// A sign-in's answer becomes this device's session (auth §9.1). A different account than
    /// the one whose data is on the device is held, not adopted: the person confirms before that
    /// data is erased (`OwnedMessagesEngine.confirmAccountSwitch`, review M10), and the fresh
    /// engine that takes this one's place adopts it (`adoptSwitch`). `suggestedName` (Apple's)
    /// becomes a new account's profile name, kept with the session so nothing can lose it; it
    /// never replaces a profile the account has (protocol §9A, `kept`).
    private func adopt(_ signedIn: AuthWire.SignedIn, method: SignInMethod, suggestedName: String? = nil) async throws {
        guard let raw = Base64URL.decode(signedIn.session_token), raw.count == 32 else {
            throw MessagesError.server(code: "bad_token")
        }
        // A left session's engine adopts nothing: the app's requests go to its successor.
        guard !signingOut else { throw MessagesError.notSignedIn }
        let accountID = signedIn.account.id.uuidString
        if let old = session, old.accountID != accountID {
            pendingSwitch = (signedIn, method)
            throw MessagesError.differentAccount
        }
        pendingSwitch = nil
        do { try config.secrets.write(.session, raw) } catch { throw MessagesError.server(code: "keychain") }
        // Signed in again: the old session's check credential (review N15) has done its work.
        try? config.secrets.delete(.endedSession)
        // Whatever ran under the session before (an enrollment, a late answer) stops here.
        sessionEpoch += 1
        endSetupWatches()
        endNotice = nil
        setSetupStep(.publishing)
        token = signedIn.session_token
        var next = session ?? StoredSession(
            accountID: accountID, handle: nil, memberNumber: signedIn.account.member_number,
            createdAtMs: signedIn.account.created_at, method: method.rawValue
        )
        next.handle = signedIn.account.handle
        next.memberNumber = signedIn.account.member_number
        next.createdAtMs = signedIn.account.created_at
        next.method = method.rawValue
        next.invalid = false
        next.banned = false
        next.bannedRule = nil
        // A new session is unbound: the device enrolls again under it. Its store and keys stay
        // (the phone returns as a new device, protocol §5 "Returning").
        next.enrolled = false
        next.enrollmentKey = nil
        next.enrollmentPrekeys = nil
        next.keyAsked = nil
        next.ended = nil
        let suggested = Self.cleanName(suggestedName ?? "")
        if (signedIn.created || signedIn.account.handle == nil), next.profileName.isEmpty, next.profilePending == nil, !suggested.isEmpty {
            next.profileName = suggested
            next.profilePending = .kept
        }
        session = next
        saveSession()
        // The profile first: a screen that follows the account finds the name already there.
        emitProfile()
        emitAccount()
        if next.handle != nil {
            active = true
            await resume()
            emitAccount()
        }
    }

    /// The confirmed switch, in the fresh engine that took the old session's place
    /// (`OwnedMessagesEngine.confirmAccountSwitch`): it holds no session, so the other account's
    /// is adopted as a sign-in.
    func adoptSwitch(_ signedIn: AuthWire.SignedIn, method: SignInMethod) async throws {
        await boot()
        do { try await adopt(signedIn, method: method) } catch { throw surfaced(error) }
    }

    /// The person kept the device as it was: the other account's new session is ended.
    func cancelAccountSwitch() async {
        guard let pending = pendingSwitch else { return }
        pendingSwitch = nil
        try? await api.run("POST", "/v1/auth/sign-out", token: pending.signedIn.session_token, body: MessagesAPI.Empty())
    }

    // MARK: Handle

    func checkHandle(_ handle: String) async throws -> HandleAvailability {
        do {
            let answer: AuthWire.HandleCheck = try await authed { token throws(APIError) in
                try await self.api.call("POST", "/v1/account/handle/check", token: token, body: AuthWire.Handle(handle: handle))
            }
            if answer.status == "available" { return .available }
            return .unavailable(HandleAvailability.Reason(rawValue: answer.reason ?? "") ?? .taken)
        } catch { throw surfaced(error) }
    }

    func setHandle(_ handle: String) async throws {
        do {
            let answer: AuthWire.AccountResponse = try await authed { token throws(APIError) in
                try await self.api.call("PUT", "/v1/account/handle", token: token, body: AuthWire.Handle(handle: handle))
            }
            // The sign-up's profile step was this one (name and username): whatever name it
            // has, empty included, is the new account's profile (protocol §9A).
            if session?.handle == nil, session?.profilePending == nil { session?.profilePending = .kept }
            session?.handle = answer.account.handle
            saveSession()
            if let own { self.own = OwnIdentity(account: own.account, device: own.device, handle: answer.account.handle) }
            if let store, let h = answer.account.handle {
                // Lost, the session keeps the handle and the next account read writes it again.
                await store.attempt("messages.ownHandle") { db -> Void in try db.execute(sql: "UPDATE account SET handle = ? WHERE id = 1", arguments: [h]) }
            }
            emitAccount()
            active = true
            await resume()
            emitAccount()
        } catch let error as APIError {
            if let reason = error.code.flatMap({ Self.handleReasons[$0] }) { throw MessagesError.handleUnavailable(reason) }
            throw surfaced(error)
        }
    }

    /// Auth §10's refusals of `PUT /account/handle`, as the check's reasons.
    private static let handleReasons: [String: HandleAvailability.Reason] = [
        "handle_taken": .taken, "handle_reserved": .reserved, "handle_invalid": .characters,
    ]

    // MARK: Enrollment (api §4, protocol §5)

    /// Signs the prekeys for the windows this device lacks and keeps their private halves in the
    /// Keychain before anything is sent.
    private func makePrekeys(account: ID16, device: ID16, listVersion: UInt64, key: DeviceKey, existing: [Prekey]) throws -> [SignedPrekey] {
        try PrekeyRules.windowsToCreate(existing: existing, nowMs: nowMs).map { notBefore in
            let secret = PrekeyPrivate()
            try config.secrets.store(secret)
            let prekey = try Prekey(
                accountID: account, deviceID: device, listVersion: listVersion, prekeyPub: secret.publicKey, notBefore: notBefore
            )
            return try SignedPrekey(signing: prekey, with: key)
        }
    }

    /// Runs one enrollment at a time: a second resume (or Set Up Again) waits for the one under
    /// way instead of starting another beside it, which would make two device keys and leave the
    /// store matching neither (account minors).
    func runEnrollment(replaceKey: Bool) async throws {
        // The session this was asked under: a sign-out or another sign-in while it waits its
        // turn ends it, so a Start Fresh chosen for one session never runs under the next.
        let epoch = sessionEpoch, asking = token
        // A left session's engine enrolls nothing.
        guard !signingOut else { throw MessagesError.notSignedIn }
        // A reinstall's old session signs out first, so its entry reads as signed out and this
        // enrollment removes it instead of counting it (review, account minors).
        if !pendingSignOutIDs().isEmpty { await retryPendingSignOut() }
        while let running = enrollTask {
            _ = try? await running.value
            if enrollTask == running { enrollTask = nil }
        }
        // Ready, by this call's own earlier run or by the enrollment it waited for (the key came
        // while the person was deciding): a ready device never enrolls again, and never replaces.
        if session?.enrolled == true, store != nil { return }
        guard sessionEpoch == epoch, token == asking else { throw MessagesError.notSignedIn }
        // Closed (Plain shut, or a Sign Out under way): no enrollment starts.
        guard let task = spawnThrowing(.work, { engine in
            do {
                // Checked again where the work starts: nothing came between.
                guard engine.sessionEpoch == epoch, engine.token == asking else { throw MessagesError.notSignedIn }
                try await engine.enroll(replaceKey: replaceKey)
            } catch {
                // Before the next enrollment in line starts: the ask is on screen again.
                engine.restoreAsk(epoch: epoch)
                throw error
            }
        }) else { throw MessagesError.notSignedIn }
        enrollTask = task
        defer { if enrollTask == task { enrollTask = nil } }
        try await task.value
    }

    /// Publishes this device under the account: the first identity, a new device under the
    /// account key from iCloud Keychain, or a replaced identity. Then it opens the store and
    /// records the device there.
    ///
    /// Without the account key, setup first waits for iCloud Keychain to bring it (bounded),
    /// then stops at `.keyMissing` and asks. Only `replaceKey` (the person chose Set Up Again)
    /// makes a new key, and that key reaches iCloud Keychain only after the server took it
    /// (protocol §6 "Asking first", review B3).
    func enroll(replaceKey: Bool = false) async throws {
        guard var session, let token, let account = ID16(uuidString: session.accountID) else { throw MessagesError.notSignedIn }
        let epoch = sessionEpoch
        // Once asked, the ask stays on screen while the phone looks again (a return to Plain, a
        // launch): no spinner takes the choice away.
        let asked = session.keyAsked == true && !replaceKey && setupStep == .keyMissing
        if !asked { setSetupStep(.publishing) }
        emit(.account(accountState))
        let current: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
        try stillCurrent(epoch, token)

        // The device's keys: kept from an attempt whose answer never came, else new.
        let previousDevice = session.enrolled ? nil : session.deviceID.flatMap(ID16.init(uuidString:))
        let serverHead = try current.list.map { try $0.parsed() }
        var deviceID = ID16.random()
        var key = DeviceKey()
        var idempotency = Identifiers.makeClientID(nowMs: nowMs).uuidString
        var reused = false
        if let pending = session.enrollmentKey, let id = previousDevice, let stored = try config.secrets.deviceKey(),
           serverHead?.list.device(id) == nil || serverHead?.list.device(id)?.deviceKey == stored.publicKey
        {
            deviceID = id
            key = stored
            idempotency = pending
            reused = true
        }
        try config.secrets.store(key)
        session.deviceID = deviceID.uuidString
        session.enrollmentKey = idempotency
        if !reused { session.enrollmentPrekeys = nil }
        // Onto the current session, not the snapshot taken before the request (a profile saved
        // meanwhile stays).
        guard var stored = self.session, stored.accountID == session.accountID, self.token == token else { throw MessagesError.notSignedIn }
        stored.deviceID = session.deviceID
        stored.enrollmentKey = session.enrollmentKey
        stored.enrollmentPrekeys = session.enrollmentPrekeys
        self.session = stored
        saveSession()

        var accountKey = try config.secrets.accountKey(account)
        let pendingKey = try config.secrets.read(.pendingAccountKey(account)).map { try AccountKey(seed: $0) }
        let signed: SignedDeviceList
        var prekeys: [SignedPrekey]
        let now = nowMs
        if let serverHead, serverHead.list.device(deviceID)?.deviceKey == key.publicKey {
            // The earlier attempt was accepted: the session is bound (or binds now with a repeat).
            // Its prekeys are the ones it sent, which the server holds (review M13).
            signed = serverHead
            prekeys = (session.enrollmentPrekeys ?? []).compactMap { try? SignedPrekey(pk: $0.pk, sig: $0.sig) }
            // A replacement the server took while its answer was lost: its key syncs now.
            if let pendingKey, pendingKey.publicKey == serverHead.list.accountKey {
                try promoteAccountKey(pendingKey, account: account)
                accountKey = pendingKey
            }
            if accountKey?.publicKey != serverHead.list.accountKey { accountKey = nil }
        } else if let serverHead {
            if accountKey?.publicKey != serverHead.list.accountKey, !replaceKey {
                // The key is on the person's other device: iCloud Keychain brings it, usually in
                // seconds. A first-time user sees "Waiting for iCloud Keychain", never a dead end.
                keyWanted = (account, serverHead.list.accountKey)
                accountKey = try await waitForAccountKey(account, serverHead.list.accountKey, asked: asked, epoch: epoch, token: token)
            }
            if let accountKey, accountKey.publicKey == serverHead.list.accountKey {
                // The key is here: the ask, if it was up, gives way to the work.
                setSetupStep(.publishing)
                let list = try enrollmentList(
                    serverHead: serverHead, devices: current.devices ?? [], newDevice: (deviceID, key.publicKey),
                    previousDevice: previousDevice, nowMs: now
                )
                signed = try SignedDeviceList(signing: list, with: accountKey)
                prekeys = try makePrekeys(account: account, device: deviceID, listVersion: list.version, key: key, existing: [])
                try saveEnrollmentPrekeys(prekeys, epoch: epoch, token: token)
                try await sendEnrollment(token: token) { () async throws(APIError) in
                    try await self.api.run(
                        "POST", "/v1/devices", token: token,
                        body: Wire.EnrollRequest(deviceID: deviceID, list: Wire.SignedList(signed), prekeys: prekeys.map(Wire.SignedPK.init)),
                        idempotencyKey: idempotency
                    )
                }
            } else {
                guard replaceKey else {
                    // The wait ran out: the person decides (Start Fresh), and the phone keeps
                    // looking for the key meanwhile.
                    try stillCurrent(epoch, token)
                    if self.session?.keyAsked != true {
                        self.session?.keyAsked = true
                        saveSession()
                    }
                    setSetupStep(.keyMissing)
                    watchForAccountKey()
                    throw MessagesError.accountKeyMissing
                }
                // Set Up Again (protocol §6): a new account key, held on this device only until
                // the server takes it. Contacts see "identity changed"; the other devices of
                // the old list are signed out and told why (auth §7.6).
                let newKey = pendingKey ?? AccountKey()
                try config.secrets.write(.pendingAccountKey(account), newKey.signing.seed)
                let list = try DeviceListBuilder.replacement(
                    after: serverHead, newAccountKey: newKey.publicKey, newDevice: (deviceID, key.publicKey), nowMs: now
                )
                signed = try SignedDeviceList(signing: list, with: newKey)
                prekeys = try makePrekeys(account: account, device: deviceID, listVersion: list.version, key: key, existing: [])
                try saveEnrollmentPrekeys(prekeys, epoch: epoch, token: token)
                try await sendEnrollment(token: token) { () async throws(APIError) in
                    try await self.api.run(
                        "POST", "/v1/account/identity/replace", token: token,
                        body: Wire.IdentityRequest(
                            deviceID: deviceID, accountKey: newKey.publicKey, list: Wire.SignedList(signed),
                            prekeys: prekeys.map(Wire.SignedPK.init)
                        ),
                        idempotencyKey: idempotency
                    )
                }
                // Only now, with the server's yes, does the key reach iCloud Keychain.
                try promoteAccountKey(newKey, account: account)
                accountKey = newKey
            }
        } else {
            let first = accountKey ?? AccountKey()
            try config.secrets.store(first, account: account)
            accountKey = first
            let list = try DeviceListBuilder.first(account: account, accountKey: first.publicKey, device: (deviceID, key.publicKey), nowMs: now)
            signed = try SignedDeviceList(signing: list, with: first)
            prekeys = try makePrekeys(account: account, device: deviceID, listVersion: 1, key: key, existing: [])
            try saveEnrollmentPrekeys(prekeys, epoch: epoch, token: token)
            try await sendEnrollment(token: token) { () async throws(APIError) in
                try await self.api.run(
                    "POST", "/v1/account/identity", token: token,
                    body: Wire.IdentityRequest(
                        deviceID: deviceID, accountKey: first.publicKey, list: Wire.SignedList(signed), prekeys: prekeys.map(Wire.SignedPK.init)
                    ),
                    idempotencyKey: idempotency
                )
            }
        }
        let chain = [signed]
        // Signed out or signed in again meanwhile: nothing is written (a Sign Out during setup
        // stays signed out; the store is not made again under a session that is gone).
        try stillCurrent(epoch, token)

        // The store: a new one, or the one this phone kept (a returning device keeps its
        // history; its queue numbers start again under the new device id).
        let opened = self.store == nil
        let store = try self.store ?? openStore()
        let handle = session.handle ?? ""
        let keyHash = Crypto.sha256(key.publicKey.raw).raw
        let device = deviceID
        let memberNumber = session.memberNumber
        let head = signed
        let ownPrekeys = prekeys
        let reseedFrom = Int64(now) - Int64(FixedChoices.messagesHistoryReseedWindow * 1000)
        try await store.write { db in
            let contact = try db.contactID(account, nowMs: now)
            try db.execute(
                sql: """
                    INSERT INTO account (id, account_id, device_id, device_key_hash, self_contact_id, handle, member_number,
                      device_list_version, queue_committed, queue_acked, created_at)
                    VALUES (1, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?)
                    ON CONFLICT(id) DO UPDATE SET account_id = excluded.account_id, device_id = excluded.device_id,
                      device_key_hash = excluded.device_key_hash, self_contact_id = excluded.self_contact_id,
                      handle = excluded.handle, member_number = excluded.member_number,
                      device_list_version = excluded.device_list_version, queue_committed = 0, queue_acked = 0
                    """,
                arguments: [account.uuidString, device.uuidString, keyHash, contact, handle, memberNumber, Int64(head.list.version), Int64(now)]
            )
            try db.execute(sql: "UPDATE contact SET handle = ?, state = 1 WHERE id = ?", arguments: [handle, contact])
            // A returning device's earlier prekeys belong to a device id that is gone; so do
            // bundles sealed by it (sealed again by this one) and envelopes held at its queue.
            try db.execute(sql: "DELETE FROM own_prekey")
            try db.execute(sql: "UPDATE outbox SET bundle = NULL, state = 1 WHERE state = 2")
            try db.execute(sql: "UPDATE outbox SET bundle = NULL WHERE bundle IS NOT NULL")
            try db.execute(sql: "DELETE FROM held_envelope")
            try db.execute(sql: "DELETE FROM held_commit")
            // A returning device (a server restore signs every phone out, operations 7.4): its
            // history cursor may sit past a restored log's head, and the records of its recent
            // messages may be gone from the log. It reads the log again from the start (records
            // it has are skipped by id) and sends its recent messages up again as snapshots, and
            // the places of the unsent ones.
            try db.execute(sql: "DELETE FROM engine_value WHERE key = 'history.cursor'")
            // The restore may also have lost deletion records (MS-212): this phone's go up again.
            try db.setEngineValue("history.resend-deletions", Data([1]))
            // The restored log has its own trim point: it is learned again from 0.
            try db.setEngineValue("history.floor", nil)
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO history_seed (message_id)
                    SELECT id FROM message WHERE seq IS NOT NULL AND kind IN (0, 2, 5) AND server_at >= ?
                    """,
                arguments: [reseedFrom]
            )
            for p in ownPrekeys {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO own_prekey (prekey_id, public_key, not_before, not_after, state, delete_by) VALUES (?, ?, ?, ?, 0, ?)",
                    arguments: [
                        p.prekey.prekeyID.bytes, p.prekey.prekeyPub.raw, Int64(p.prekey.notBefore), Int64(p.prekey.notAfter),
                        Int64(p.prekey.notAfter + MessagesRules.prekeyHardDeleteMs),
                    ]
                )
            }
        }
        do { try stillCurrent(epoch, token) } catch {
            // Signed out while the store was written: a store this enrollment made goes again.
            if opened {
                store.close()
                if self.session == nil { Self.removeStoreFiles(in: store.directory) }
            }
            throw error
        }
        self.store = store
        deviceKey = key
        own = OwnIdentity(account: account, device: device, handle: session.handle)
        trust = [:]
        resetTyping()
        chains = [:]
        offered = [:]
        dataKeys = nil
        lastSettings = nil
        // The own account's pin: the list this device just signed or found.
        if let pin = try? ContactTrust(firstContact: chain[0]) {
            trust[account] = pin
            await saveTrust(pin)
        }
        // The account's profile before the account shows as ready (protocol §9A): the name and
        // photo are there before anything asks for them.
        // The session may have changed while this enrollment waited (a profile saved, a session
        // ended): only the enrollment's own fields are written onto the current one.
        try stillCurrent(epoch, token)
        guard var current = self.session, current.accountID == session.accountID else { throw MessagesError.notSignedIn }
        current.deviceID = session.deviceID
        current.enrollmentKey = session.enrollmentKey
        self.session = current
        await syncProfile(force: true)
        try stillCurrent(epoch, token)
        guard var latest = self.session, latest.accountID == session.accountID else { throw MessagesError.notSignedIn }
        latest.enrolled = true
        latest.enrollmentKey = nil
        latest.enrollmentPrekeys = nil
        latest.keyAsked = nil
        keyWanted = nil
        self.session = latest
        saveSession()
        setSetupStep(.publishing)
        emitAccount()
        emit(.codeFingerprint(SafetyNumber.codeFingerprint(accountKey: head.list.accountKey)))
        writeSessionFile(signedIn: true)
        await afterEnrollment()
        await publishAll()
    }

    /// The enrollment list (protocol §5 "Returning", "Dormant entries"): the new device in; out go
    /// the phone's own previous id and every entry the server says is signed out for good, so
    /// dead entries never pile up. At the cap, the oldest dormant entry makes room; a device in
    /// use is never pushed out (review M12).
    private func enrollmentList(
        serverHead: SignedDeviceList, devices: [Wire.DeviceEntry], newDevice: DeviceListBuilder.NewDevice, previousDevice: ID16?,
        nowMs: UInt64
    ) throws -> DeviceList {
        var removing = Set(devices.filter { $0.signedOut == true }.map(\.deviceID)).filter { serverHead.list.device($0) != nil }
        if let previousDevice, serverHead.list.device(previousDevice) != nil { removing.insert(previousDevice) }
        do {
            return try DeviceListBuilder.next(after: serverHead, adding: [newDevice], removing: removing, nowMs: nowMs)
        } catch DeviceListBuildError.tooManyDevices {
            let dormant = Set(devices.filter(\.dormant).map(\.deviceID))
            let oldest = serverHead.list.devices
                .filter { dormant.contains($0.deviceID) && !removing.contains($0.deviceID) }
                .min { $0.addedIn < $1.addedIn }?.deviceID
            guard let oldest else {
                setSetupStep(.tooManyDevices)
                throw MessagesError.tooManyDevices
            }
            removing.insert(oldest)
            return try DeviceListBuilder.next(after: serverHead, adding: [newDevice], removing: removing, nowMs: nowMs)
        }
    }

    /// Waits for iCloud Keychain to bring the account key whose public half is `wanted`, up to
    /// the bounded wait. Nil when it did not come. Once the person was asked (`asked`), one look
    /// and no wait: the ask stays on screen.
    private func waitForAccountKey(_ account: ID16, _ wanted: Bytes32, asked: Bool, epoch: Int, token: String) async throws -> AccountKey? {
        let deadline = nowMs + UInt64(asked ? 0 : max(0, config.accountKeyWait) * 1000)
        if !asked { setSetupStep(.waitingForKey) }
        while true {
            if let key = try config.secrets.accountKey(account), key.publicKey == wanted {
                setSetupStep(.publishing)
                return key
            }
            guard nowMs < deadline else { return nil }
            await config.sleep(config.accountKeyPoll)
            // Cancelled (a close, a Sign Out): the wait ends now, not at its deadline.
            try Task.checkCancellation()
            try stillCurrent(epoch, token)
        }
    }

    /// A failed enrollment of a phone that was asked (Start Fresh without the network, a refused
    /// request): the ask is back, with its action, and the phone looks for the key again unless
    /// it is already here (then the failure was not for lack of it, and the retry or the next
    /// return to Plain tries again; a watch would ask the server every two seconds).
    func restoreAsk(epoch: Int) {
        guard sessionEpoch == epoch, let session, session.keyAsked == true, !session.enrolled, !session.invalid, !session.banned else { return }
        if setupStep == .publishing || setupStep == .waitingForKey { setSetupStep(.keyMissing) }
        guard setupStep == .keyMissing, let wanted = keyWanted else { return }
        if let key = try? config.secrets.accountKey(wanted.account), key.publicKey == wanted.key { return }
        watchForAccountKey()
    }

    /// A sign-in, a sign-out, an erase: what watched or waited for the session before ends, so
    /// it can neither act on the next one nor stand in the way of its own watch.
    func endSetupWatches() {
        keyWatch?.cancel()
        keyWatch = nil
        enrollRetry?.cancel()
        enrollRetry = nil
        keyWanted = nil
    }

    /// While the ask is on screen and Plain is in front, the phone keeps looking for the key the
    /// server's list is signed by, and enrolls by itself the moment iCloud Keychain brings it
    /// (docs/research/new-device-keys.md §3.1). One watch at a time; it ends with the ask.
    func watchForAccountKey() {
        guard keyWatch == nil, let wanted = keyWanted else { return }
        let epoch = sessionEpoch, poll = config.accountKeyPoll, sleep = config.sleep
        keyWatch = spawn(.loop) { engine in
            while true {
                await sleep(poll)
                guard !Task.isCancelled, await engine.accountKeyWatchGoesOn(account: wanted.account, key: wanted.key, epoch: epoch) else { return }
            }
        }
    }

    /// One look of the watch. False when it is over: the ask is gone, or the key came.
    private func accountKeyWatchGoesOn(account: ID16, key wanted: Bytes32, epoch: Int) async -> Bool {
        // Another session's watch: it ends, and leaves the current one's alone.
        guard sessionEpoch == epoch else { return false }
        guard active, !updateRequired, token != nil, setupStep == .keyMissing, let session, !session.enrolled, !session.invalid,
              !session.banned, keyWanted?.account == account, keyWanted?.key == wanted
        else {
            keyWatch = nil
            return false
        }
        // Start Fresh is under way: its answer decides.
        guard enrollTask == nil else { return true }
        guard let key = try? config.secrets.accountKey(account), key.publicKey == wanted else { return true }
        keyWatch = nil
        await resume()
        return false
    }

    /// The new account key, accepted by the server, becomes the account key and syncs.
    private func promoteAccountKey(_ key: AccountKey, account: ID16) throws {
        try config.secrets.store(key, account: account)
        try? config.secrets.delete(.pendingAccountKey(account))
    }

    /// The enrollment's prekeys are kept with the session before they are sent: a lost answer
    /// then still knows what the server holds (review M13).
    private func saveEnrollmentPrekeys(_ prekeys: [SignedPrekey], epoch: Int, token: String) throws {
        try stillCurrent(epoch, token)
        session?.enrollmentPrekeys = prekeys.map { SavedPrekey(pk: $0.pk, sig: $0.sig) }
        saveSession()
    }

    /// Sends an enrollment request. A final refusal (the server answered and will answer the same
    /// to this request again) drops the attempt's idempotency key and device id, so the next try
    /// is a new request rather than a key the server would refuse as reused.
    private func sendEnrollment(token: String, _ send: () async throws(APIError) -> Void) async throws {
        do { try await send() } catch {
            if let status = error.status, [400, 404, 409, 410, 422].contains(status), error.code != "idempotency_in_progress" {
                session?.enrollmentKey = nil
                session?.enrollmentPrekeys = nil
                session?.deviceID = nil
                saveSession()
            }
            if error.code == "reauth_required" { throw MessagesError.reauthRequired }
            throw error
        }
    }

    /// Api §8 [app]: after every enrollment, before a push token, a stream or the queue, the
    /// device takes the account's block list.
    private func afterEnrollment() async {
        guard let token else { return }
        await syncBlocks(token: token)
        if let pushToken { await registerPushToken(pushToken.token, sandbox: pushToken.sandbox) }
    }

    /// The account's block list as the server holds it becomes this device's: a block or an
    /// unblock made on another phone while this one was away (a sign-in again, a queue past its
    /// 30 days) holds here too, and a returning phone never blocks again someone the person
    /// unblocked elsewhere (review round 2, account minors). One exception, operations 7.5: when
    /// the server was restored since this device last read the list (`restores` moved), a block
    /// it holds and the server lacks was lost in the restore, and goes back up. Against an older
    /// server (no `restores`) the union stays, as before.
    func syncBlocks(token: String) async {
        // A block or unblock made here, or a `block` row, while the list was on its way would
        // be undone by that older list: the list is read again (at most three times).
        for _ in 0..<3 {
            let changes = blockChanges
            guard await syncBlocksOnce(token: token, unless: changes) else { return }
        }
    }

    /// No Block or Unblock of this phone is under way, and none finished since `changes`.
    private func blocksSettled(since changes: Int) -> Bool {
        blocksInFlight == 0 && blockChanges == changes
    }

    /// False when it is done; true when the blocks changed while the list was read.
    private func syncBlocksOnce(token: String, unless changes: Int) async -> Bool {
        guard let store else { return false }
        let answer: Wire.BlocksResponse
        do { answer = try await api.call("GET", "/v1/blocks", token: token) } catch {
            handleSessionError(error, token: token)
            return false
        }
        guard self.token == token else { return false }
        guard blocksSettled(since: changes) else { return true }
        let server = Set(answer.accounts.map(\.uuidString))
        let local = Set((try? await store.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }) ?? [])
        let seen = ((try? await store.read { db in try db.engineValue("blocks.restores") }) ?? nil)
            .flatMap { UInt64(String(decoding: $0, as: UTF8.self)) }
        let restored = answer.restores.map { now in seen.map { now > $0 } ?? (now > 0) } ?? true
        var pushed = Set<String>()
        if restored {
            for account in local.subtracting(server) {
                // An unblock made meanwhile is never put back from this older snapshot.
                guard blocksSettled(since: changes) else { return true }
                do {
                    try await api.run("PUT", "/v1/blocks/\(account)", token: token)
                    pushed.insert(account)
                } catch {
                    handleSessionError(error, token: token)
                    // Kept here: the next read of the list tries again.
                    if error.isUnknownOutcome { return false }
                }
            }
        }
        let now = nowMs
        let gone = restored ? [] : local.subtracting(server)
        let missing = server.subtracting(local)
        guard blocksSettled(since: changes) else { return true }
        // Not stored: the list is read again after a rest, so a block made on another phone is
        // never left out here.
        guard await store.attempt("messages.syncBlocks", { db -> Void in
            for account in missing {
                try db.execute(sql: "INSERT OR IGNORE INTO block (account_id, blocked_at) VALUES (?, ?)", arguments: [account, Int64(now)])
                try Self.dropOwedAccepts(of: account, in: db)
            }
                for account in gone { try db.execute(sql: "DELETE FROM block WHERE account_id = ?", arguments: [account]) }
            if let restores = answer.restores { try db.setEngineValue("blocks.restores", Data(String(restores).utf8)) }
        }) != nil else {
            spawn(.wake) { [sleep = config.sleep] engine in
                await sleep(FixedChoices.messagesWriteRetryDelay)
                guard !Task.isCancelled else { return }
                await engine.syncBlocks(token: token)
            }
            return false
        }
        for account in missing.compactMap(ID16.init(uuidString:)) { await typingEnded(byBlocked: account) }
        if !missing.isEmpty || !gone.isEmpty || !pushed.isEmpty { await publishAll() }
        return false
    }

    /// Keeps 5 prekey windows ahead (protocol §7 rule 1) and deletes private prekeys that are
    /// past their use (rule 6).
    ///
    /// New prekeys are recorded as pending (state 3, with their signed bytes) before the upload.
    /// A lost answer then retries the same keys, which the server takes as a no-op, instead of
    /// making new ones for windows the server already holds (refused for overlap until those
    /// windows pass). Private prekeys the store does not know (an attempt that never finished)
    /// are deleted (review M13).
    func maintainPrekeys() async {
        guard !prekeyUpkeep, session?.enrolled == true, let store, let own, let deviceKey, let token else { return }
        prekeyUpkeep = true
        defer { prekeyUpkeep = false }
        let epoch = sessionEpoch
        do {
            let now = nowMs
            struct Stored: Sendable {
                let id: Data, pub: Data, notBefore: Int64, notAfter: Int64, state: Int64, watermark: Int64?, pk: Data?, sig: Data?
            }
            let rows = try await store.read { db in
                try Row.fetchAll(db, sql: "SELECT prekey_id, public_key, not_before, not_after, state, watermark, signed_pk, signed_sig FROM own_prekey").map {
                    Stored(
                        id: $0["prekey_id"], pub: $0["public_key"], notBefore: $0["not_before"], notAfter: $0["not_after"], state: $0["state"],
                        watermark: $0["watermark"], pk: $0["signed_pk"], sig: $0["signed_sig"]
                    )
                }
            }
            // Orphans: private prekeys in the Keychain that no row records. Only while nothing
            // else can be making prekeys (an enrollment keeps its own beside the session until
            // they are recorded); no suspension between this check and the deletes.
            let known = Set(rows.compactMap { ID16($0.id) })
            if enrollTask == nil, sessionEpoch == epoch, session?.enrolled == true, self.store === store {
                for id in (try? config.secrets.prekeyIDs()) ?? [] where !known.contains(id) {
                    try? config.secrets.delete(.prekey(id))
                }
            }
            let committed = try await store.read { db in try db.int("SELECT queue_committed FROM account WHERE id = 1") ?? 0 }
            let version = trust[own.account]?.head.list.version ?? 1
            var existing = [Prekey]()
            var held = [(id: ID16, notAfter: UInt64)](), retired = [(id: ID16, watermark: UInt64)]()
            var pending = [SignedPrekey]()
            for row in rows {
                guard let id = ID16(row.id), let pub = Bytes32(row.pub) else { continue }
                let notBefore = UInt64(row.notBefore), notAfter = UInt64(row.notAfter)
                if row.state == Self.prekeyPending {
                    // Still within its window: sent again as it was.
                    if notAfter > now, let pk = row.pk, let sig = row.sig, let signed = try? SignedPrekey(pk: pk, sig: sig) {
                        pending.append(signed)
                        existing.append(signed.prekey)
                        continue
                    }
                    // Past it, unconfirmed: the server may have taken it (a lost answer) and
                    // friends may have sealed to it, so it is held like any other and goes by
                    // rule 6 (its watermark, or the hard limit), never early.
                    try await store.write { db in
                        try db.execute(
                            sql: "UPDATE own_prekey SET state = 0, signed_pk = NULL, signed_sig = NULL WHERE prekey_id = ? AND state = ?",
                            arguments: [row.id, Self.prekeyPending]
                        )
                    }
                }
                if row.state != 2 { held.append((id, notAfter)) }
                if let w = row.watermark { retired.append((id, UInt64(w))) }
                if let p = try? Prekey(accountID: own.account, deviceID: own.device, listVersion: version, prekeyPub: pub, notBefore: notBefore) {
                    existing.append(p)
                }
            }
            let deletable = PrekeyRules.deletable(held: held, retired: retired, queueCommitted: UInt64(committed), nowMs: now)
            if !deletable.isEmpty {
                for id in deletable { try? config.secrets.delete(.prekey(id)) }
                try await store.write { db in
                    for id in deletable { try db.execute(sql: "UPDATE own_prekey SET state = 2 WHERE prekey_id = ?", arguments: [id.bytes]) }
                }
            }
            let fresh = try makePrekeys(account: own.account, device: own.device, listVersion: version, key: deviceKey, existing: existing)
            let upload = Array((pending + fresh).prefix(MessagesRules.maxPrekeyUpload))
            guard !upload.isEmpty else { return }
            // A sign-in or erase meanwhile: these keys belong to a device that is gone.
            do { try stillCurrent(epoch, token) } catch {
                for p in fresh { try? config.secrets.delete(.prekey(p.prekey.prekeyID)) }
                return
            }
            if !fresh.isEmpty {
                try await store.write { db in
                    for p in fresh {
                        try db.execute(
                            sql: """
                                INSERT OR REPLACE INTO own_prekey (prekey_id, public_key, not_before, not_after, state, delete_by, signed_pk, signed_sig)
                                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                                """,
                            arguments: [
                                p.prekey.prekeyID.bytes, p.prekey.prekeyPub.raw, Int64(p.prekey.notBefore), Int64(p.prekey.notAfter),
                                Self.prekeyPending, Int64(p.prekey.notAfter + MessagesRules.prekeyHardDeleteMs), p.pk, p.sig,
                            ]
                        )
                    }
                }
            }
            do {
                try await api.run(
                    "POST", "/v1/devices/me/prekeys", token: token, body: Wire.PrekeysRequest(prekeys: upload.map(Wire.SignedPK.init))
                )
            } catch let error as APIError where !error.isUnknownOutcome && error.status != 401 && error.status != 403 && error.status != 429 {
                // Refused for good (a window that overlaps one the server holds): this upkeep's
                // new keys are dropped; the next makes keys for whatever windows are still free.
                // Keys sent before stay pending: an earlier answer may have been lost after the
                // server took them.
                let dropped = fresh.filter { p in upload.contains { $0.prekey.prekeyID == p.prekey.prekeyID } }
                for p in dropped { try? config.secrets.delete(.prekey(p.prekey.prekeyID)) }
                try await store.write { db in
                    for p in dropped { try db.execute(sql: "DELETE FROM own_prekey WHERE prekey_id = ? AND state = ?", arguments: [p.prekey.prekeyID.bytes, Self.prekeyPending]) }
                }
                throw error
            }
            try await store.write { db in
                for p in upload {
                    try db.execute(
                        sql: "UPDATE own_prekey SET state = 0, signed_pk = NULL, signed_sig = NULL WHERE prekey_id = ? AND state = ?",
                        arguments: [p.prekey.prekeyID.bytes, Self.prekeyPending]
                    )
                }
            }
        } catch {
            handleSessionError(error, token: token)
            Self.logFailure("messages.prekeyUpkeep", error)
        }
    }

    /// `own_prekey.state` for a prekey signed and stored but not yet taken by the server
    /// (docs/messages-storage.md, engine state; review M13).
    static let prekeyPending: Int64 = 3

    func registerPushToken(_ pushToken: Data, sandbox: Bool) async {
        self.pushToken = (pushToken, sandbox)
        guard session?.enrolled == true, let token else { return }
        // The push secret keys the conversation references in push payloads (protocol §4).
        guard let secret = try? PushSecret.ensure(in: config.secrets) else { return }
        let key = pushKey(pushToken, sandbox: sandbox)
        do {
            try await api.run(
                "PUT", "/v1/devices/me/push", token: token,
                body: Wire.PushRegistration(
                    token: Hex.encode(pushToken), environment: sandbox ? .sandbox : .production, pushSecret: secret, filtering: false
                )
            )
            pushSentKey = key
        } catch {
            // Not taken: the next connect tries again (`didConnect`), so notifications never
            // wait for a cold launch.
            pushSentKey = nil
            handleSessionError(error, token: token)
        }
    }

    // MARK: Setup choices (review B3)

    /// Set Up Again: a new account key for this account, after the person chose it. A sign-in
    /// that is not fresh throws `.reauthRequired`; the Passport reauthenticates and calls again.
    func replaceAccountKey() async throws {
        await boot()
        guard let session, token != nil, !session.invalid, !session.banned, session.handle != nil else { throw MessagesError.notSignedIn }
        // Only while setting up: a ready device never replaces (it would enroll a second device).
        guard !session.enrolled || store == nil else { return }
        let used = token, epoch = sessionEpoch
        do { try await runEnrollment(replaceKey: true) } catch {
            // The choice stays on screen after a failure (offline, a fresh sign-in needed), for
            // the session that chose it only.
            let surfacedError = surfaced(error, token: used)
            if sessionEpoch == epoch, token == used, self.session?.invalid == false, self.session?.banned == false {
                if setupStep == .publishing || setupStep == .waitingForKey { setSetupStep(.keyMissing) }
                restoreAsk(epoch: epoch)
            }
            throw surfacedError
        }
        startLoops()
    }

    /// Try Again (too many devices): setup runs once more.
    func retrySetup() async {
        await boot()
        setSetupStep(.publishing)
        emitAccount()
        await resume()
    }

    func clearSessionEnd() async {
        endNotice = nil
        if session?.ended != nil {
            session?.ended = nil
            saveSession()
        }
        emit(.sessionEnd(nil))
    }

    // MARK: Background (account minors: prekeys refreshed only while Plain is open)

    /// A background wake: a sign-out to finish, and prekeys kept ahead. No stream, no queue.
    func backgroundRefresh() async {
        await boot()
        await retryPendingSignOut()
        guard let session, session.enrolled, !session.invalid, !session.banned, store != nil else { return }
        await maintainPrekeys()
        // The Share sheet's list, fresh for when Plain was not opened in a while (cheap: one
        // read and one small file).
        await writeTrustSnapshotIfNeeded(force: true)
    }

    // MARK: Leaving

    /// Why a session is left (`leave`), which says how much of it goes.
    enum LeaveReason: Sendable, Equatable {
        /// Sign Out: the token is kept as a pending sign-out, and what the account lacks is sent
        /// behind the screen first. The account key stays.
        case signOut
        /// Delete Account's yes, for the session it was asked under (`sessionMark`): the account
        /// key goes too (protocol §4 rule 4).
        case deleteAccount(SessionMark)
        /// The confirmed switch to another account: this one's data goes, its key stays.
        case switchAccount
        /// The server said the account was deleted (from another phone, or this one's answer was
        /// lost): everything goes, the account key too, with the line the next screen shows.
        case accountDeleted(MessagesSessionEnd?)
    }

    /// The session a request was asked under: its account and its epoch.
    struct SessionMark: Sendable, Equatable {
        let account: String?
        let epoch: Int
    }

    func sessionMark() -> SessionMark { SessionMark(account: session?.accountID, epoch: sessionEpoch) }

    /// A left session, as its leave left it: what its leaving behind the screen needs
    /// (`finishLeaving`), and what the wrapper keeps while the old engine's work ends.
    struct Leaving: Sendable {
        let reason: LeaveReason
        /// The session's store folder and its store, closed and removed when the engine's last
        /// task ended.
        let folder: URL?
        let store: MessagesStore?
        /// Sign Out's pending sign-out, whether its token was kept, and the token held at the tap.
        let pending: ID16?
        let kept: Bool
        let held: String?
        /// The line the fresh engine shows (an account deleted elsewhere).
        let notice: MessagesSessionEnd?
    }

    /// What the server side of a Sign Out needs once its flush ended (`retryPendingSignOut`, on
    /// the engine that is current by then).
    struct HandOff: Sendable {
        let removal: DeviceRemoval?
        let unkept: String?
    }

    /// The leave (Sign Out, Delete Account's yes, the confirmed switch), for
    /// `OwnedMessagesEngine`, which then puts a fresh engine in this one's place. Nil when the
    /// session was left already, or (Delete Account) is not the one the deletion was asked under.
    func leave(_ reason: LeaveReason) async -> Leaving? {
        await boot()
        if case .deleteAccount(let mark) = reason, session?.accountID != mark.account || sessionEpoch != mark.epoch { return nil }
        return leaveNow(reason)
    }

    /// The tap: in one step with no suspension, the session is left, and nothing of it is shown,
    /// sent or written outside its store folder from then on (owner 2026-12-11, design B in
    /// docs/decisions.md). In order:
    /// 1. Callers' requests refused and every task cancelled (the flush still starts its own);
    ///    the loops stop; nothing more is posted (`drainDue`) or enrolled.
    /// 2. Sign Out keeps its token as a pending sign-out (its Keychain item and its id), so a
    ///    crash from here on finishes the sign-out at the next start.
    /// 3. The device's Keychain items go (the next session reuses the same items), the account
    ///    key too when the account is deleted; `session.json` says signed out and the profile
    ///    photo's file goes (this engine keeps both in memory for the flush); the App Group's
    ///    session file says signed out and the extensions' snapshot goes.
    /// 4. The signed-out state goes to the screen; then every event that would show the account
    ///    is held back, and the fence shuts (`EngineFence`): from here on this engine writes no
    ///    Keychain item, no root file and no App Group file, apart from its pending sign-out's
    ///    leftovers until its flush ended.
    /// The store and its folder stay: what a task let go at the bound still writes lands there
    /// and goes with it (`finishLeaving`).
    @discardableResult
    func leaveNow(_ reason: LeaveReason) -> Leaving? {
        guard !fence.isShut else { return nil }
        signingOut = true
        active = false
        tasks.refuseCalls()
        tasks.cancelAll()
        // Work begun under the session (an enrollment waiting for a key) stops before it writes.
        sessionEpoch += 1
        endSetupWatches()
        let held = token
        var pending: ID16?
        var kept = true
        if reason == .signOut, let held {
            pending = Base64URL.decode(held).flatMap(PendingSignOuts.id(of:))
            kept = keepPendingSignOut(held)
        }
        stopLoops()
        let account = session.flatMap { ID16(uuidString: $0.accountID) }
        switch reason {
        case .deleteAccount, .accountDeleted:
            if let account { try? config.secrets.deleteEverything(account: account) } else { try? config.secrets.deleteDeviceItems() }
        case .signOut, .switchAccount:
            try? config.secrets.deleteDeviceItems()
            if let account { try? config.secrets.delete(.pendingAccountKey(account)) }
        }
        try? config.secrets.delete(.endedSession)
        _ = ownPhoto()
        if let url = ownPhotoURL { try? FileManager.default.removeItem(at: url) }
        writeSignedOutSessionFile()
        writeSessionFile(signedIn: false)
        let notice: MessagesSessionEnd?
        if case .accountDeleted(let line) = reason { notice = line } else { notice = nil }
        showSignedOut(notice)
        fence.shut(keepingLeftoversOf: kept ? pending : nil)
        return Leaving(reason: reason, folder: storeFolder, store: store, pending: pending, kept: kept, held: held, notice: notice)
    }

    /// An account deleted elsewhere (or this phone's deletion whose answer was lost), heard
    /// inside one of this engine's tasks: the session is left at once, exactly the one the
    /// answer was about, and the wrapper puts a fresh engine in this one's place.
    func leaveForDeletedAccount(notice: MessagesSessionEnd?) {
        guard let leaving = leaveNow(.accountDeleted(notice)) else { return }
        host.owner?.replace(self, leaving)
    }

    /// The rest of a leave, behind the screen, run by the wrapper's leaving task while a fresh
    /// engine holds the screen (a new sign-in never waits for it):
    /// - Sign Out first sends what this phone changed that the account lacks (settings,
    ///   history records and forgets, a saved name) with the token it held, for at most
    ///   `messagesSignOutFlushWait`; what did not go is kept, sealed, beside the pending sign-out
    ///   and sent with its session first (sync minors). The reads of what is left are bounded
    ///   too: the whole of it ends by `messagesSignOutFlushWait` + `messagesSignOutTaskWait`.
    ///   While leftovers wait, the device stays in the list (its removal would end that session).
    /// - Then this engine waits for its own tasks for at most `messagesSignOutTaskWait`; a task
    ///   still running is let go (`EngineTasks.close(within:)`).
    /// - Its store is closed and its folder removed once its last task ended, off every task's
    ///   thread (`releaseWhenAllEnded`); if the app ends first, the next start's sweep removes it.
    /// Returns, for a Sign Out, what its server side needs; nil for the other leaves.
    func finishLeaving(_ leaving: Leaving) async -> HandOff? {
        var handOff: HandOff?
        if leaving.reason == .signOut {
            var removal: DeviceRemoval?
            if leaving.held != nil {
                let first = FirstToEnd()
                let done = LeavingResult()
                let phase = spawn { engine in
                    // Kept from the start too: a crash during the flush sends them with the
                    // session at the next start (the server keeps one copy of each).
                    if leaving.kept, let pending = leaving.pending { engine.saveLeftovers(await engine.accountDataLeftovers(), id: pending) }
                    await engine.flushBeforeSignOut()
                    let leftovers = await engine.accountDataLeftovers()
                    let removal = leftovers == nil ? engine.deviceRemoval() : nil
                    if leaving.kept, let pending = leaving.pending { engine.saveLeftovers(leftovers, id: pending) }
                    done.set(removal)
                    first.end()
                }
                let deadline = spawn(.wake) { _ in
                    try? await Task.sleep(for: .seconds(FixedChoices.messagesSignOutFlushWait + FixedChoices.messagesSignOutTaskWait))
                    first.end()
                }
                if phase == nil || deadline == nil { first.end() }
                await first.wait()
                deadline?.cancel()
                // Not done by the deadline: the leftovers saved at the start stand, and the
                // device stays in the list until they went.
                removal = done.removal
            }
            fence.endLeftovers()
            if let pending = leaving.pending { phone.flushEnded(pending) }
            handOff = HandOff(removal: removal, unkept: leaving.kept ? nil : leaving.held)
        }
        _ = await tasks.close(within: config.signOutTaskWait)
        stopLoops()
        keyWatch = nil
        enrollRetry = nil
        let store = self.store ?? leaving.store, folder = leaving.folder, phone = phone, me = ObjectIdentifier(self)
        tasks.releaseWhenAllEnded {
            store?.close()
            Self.removeStoreFiles(in: folder)
            phone.released(me)
        }
        return handOff
    }

    /// The signed-out state, sent at the leave: the screen shows no account from then on, and
    /// the events that would show it are held back (`emit`) for good. The fresh engine that
    /// takes this one's place greets the screen with the same state.
    private func showSignedOut(_ notice: MessagesSessionEnd?) {
        hidingAccount = false
        emit(.sessionEnd(notice))
        emit(.account(.signedOut))
        emit(.signInMethod(nil))
        emit(.bannedRule(nil))
        emit(.connection(.offline))
        emit(.codeFingerprint(nil))
        emit(.profile(MessagesProfile()))
        emit(.photos([:]))
        emit(.unsentCount(0))
        emit(.conversations([]))
        emit(.requests([]))
        emit(.friends([]))
        emit(.blocked([]))
        for conversation in typingIn.keys { emit(.typing(conversationID: conversation.uuidString, people: [])) }
        if let visible = visibleConversation { emit(.messagesChanged(conversationID: visible.uuidString)) }
        hidingAccount = true
    }

    /// What removing this device from the list at Sign Out needs, read before the erase: the
    /// session, the account and this device. Nil when this device is not enrolled.
    func deviceRemoval() -> DeviceRemoval? {
        guard let token, session?.enrolled == true, let own else { return nil }
        return DeviceRemoval(token: token, account: own.account, device: own.device)
    }

    struct DeviceRemoval: Sendable {
        let token: String
        let account: ID16
        let device: ID16
    }

    /// Keeps a session token as a pending sign-out (its Keychain item and its id in the list).
    /// False when it could not be kept.
    private func keepPendingSignOut(_ token: String) -> Bool {
        guard let raw = Base64URL.decode(token), let id = PendingSignOuts.id(of: raw) else { return false }
        do {
            try config.secrets.write(.signOutToken(id), raw)
            var ids = pendingSignOutIDs()
            if !ids.contains(id) { ids.append(id) }
            try savePendingSignOutIDs(ids)
            return true
        } catch {
            Self.logFailure("messages.pendingSignOut", error)
            return false
        }
    }

    /// Sends what the account lacks, for at most `messagesSignOutFlushWait`: the sign-out goes on
    /// either way, and what is left is kept (`accountDataLeftovers`).
    ///
    /// The first of the flush and the deadline ends the wait. A task group could not end it: it
    /// waits for every child, and awaiting a task's value ignores cancellation, so a flush that
    /// waited on the network (or on a pass already running, `flushHistory`) held Sign Out with it.
    /// Past the deadline the flush goes on alone; what it sends after is in the leftovers too,
    /// and the server keeps one copy of each.
    private func flushBeforeSignOut() async {
        let first = FirstToEnd()
        let flush = spawn { engine in
            if !(await engine.pendingSettings()).isEmpty { await engine.syncSettings() }
            await engine.flushHistory()
            if engine.session?.profilePending == .saved { await engine.syncProfile(force: true) }
            first.end()
        }
        let deadline = spawn(.wake) { _ in
            try? await Task.sleep(for: .seconds(FixedChoices.messagesSignOutFlushWait))
            first.end()
        }
        // Closed: nothing is sent; the leftovers keep it all.
        if flush == nil || deadline == nil { first.end() }
        await first.wait()
        deadline?.cancel()
    }

    // MARK: A sign-out's leftovers (sync minors)

    /// What this phone changed that the account has not taken yet, kept past a sign-out that
    /// could not reach the server, beside its pending sign-out token: sent with that token before
    /// the sign-out completes. History records and the profile are sealed under the account's
    /// keys; settings stay operations, written on top of the account's record when they go.
    struct SignOutLeftovers: Codable, Sendable, Equatable {
        var account: String
        var settings: [SettingsOp] = []
        /// The settings record as this phone last applied it (JSON): its `gen`, and the record a
        /// change goes on top of when the server's cannot be read.
        var settingsKnown: Data?
        var records: [SealedRecord] = []
        var forget: [Data] = []
        /// A saved name and photo, sealed: written on top of the account's (protocol §9A).
        var profile: Data?

        struct SealedRecord: Codable, Sendable, Equatable {
            var id: Data
            var blob: Data
        }

        var isEmpty: Bool { settings.isEmpty && records.isEmpty && forget.isEmpty && profile == nil }
    }

    /// The leftovers of this phone's account data, sealed; nil when everything went up.
    func accountDataLeftovers() async -> SignOutLeftovers? {
        guard let store, let own, let keys = accountDataKeys() else { return nil }
        var left = SignOutLeftovers(account: own.account.uuidString)
        left.settings = await pendingSettings()
        if !left.settings.isEmpty, let known = await knownSettings() { left.settingsKnown = Self.settingsData(known) }
        let waiting = (try? await store.read { db in
            (
                try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out ORDER BY created_at, record_id")
                    .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) },
                try Data.fetchAll(db, sql: "SELECT record_id FROM history_forget")
            )
        }) ?? ([], [])
        for row in waiting.0 {
            guard let record = HistoryRecord.parse(row.plain), let sealed = try? keys.sealRecord(record), sealed.id == row.id else { continue }
            left.records.append(.init(id: sealed.id, blob: sealed.blob))
        }
        left.forget = waiting.1
        if let session, session.profilePending == .saved, let key = profileKey(own.account) {
            let profile = ProfileSeal.Profile(name: session.profileName, photo: ownPhoto(), updatedAt: nowMs)
            left.profile = try? ProfileSeal.seal(profile, accountKey: key, account: own.account)
        }
        return left.isEmpty ? nil : left
    }

    private func leftoversURL(_ id: ID16) -> URL? { config.directory?.appending(path: "signout-\(id.hex).json") }

    /// Written through the fence: once this engine's session was left, only its own pending
    /// sign-out's leftovers, until its flush ended (`EngineFence`).
    func saveLeftovers(_ left: SignOutLeftovers?, id: ID16) {
        let data = left.flatMap { $0.isEmpty ? nil : try? JSONEncoder().encode($0) }
        _ = fence.forLeftovers(of: id) {
            guard let url = leftoversURL(id), let directory = config.directory else {
                phone.memory.setLeftovers(data, for: id.hex)
                return
            }
            guard let data else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic])
            #if os(iOS)
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
            #endif
        }
    }

    func loadLeftovers(_ id: ID16) -> SignOutLeftovers? {
        let data = leftoversURL(id).flatMap { try? Data(contentsOf: $0) } ?? phone.memory.leftovers(id.hex)
        return data.flatMap { try? JSONDecoder().decode(SignOutLeftovers.self, from: $0) }
    }

    /// Sends a sign-out's leftovers with its token, forgets first. True when nothing is left to
    /// try (sent, or refused for good); false when an answer was missing, with what went taken
    /// off `left`.
    func flushLeftovers(_ left: inout SignOutLeftovers, token: String) async -> Bool {
        guard let account = ID16(uuidString: left.account), let key = (try? config.secrets.accountKey(account)).flatMap({ $0 }) else { return true }
        let keys = AccountData.Keys(key, account: account)
        func later(_ error: APIError) -> Bool { error.isUnknownOutcome || error.status == 429 }
        while !left.forget.isEmpty {
            let chunk = Array(left.forget.prefix(200))
            do {
                try await api.run("POST", "/v1/history/forget", token: token, body: HistoryWire.Forget(ids: chunk.map { Wire.B64($0) }))
                left.forget.removeFirst(chunk.count)
            } catch {
                if later(error) { return false }
                left.forget = []
            }
        }
        while !left.records.isEmpty {
            let chunk = Array(left.records.prefix(100))
            do {
                let _: HistoryWire.Uploaded = try await api.call(
                    "POST", "/v1/history/records", token: token,
                    body: HistoryWire.Upload(records: chunk.map { HistoryWire.Record(id: Wire.B64($0.id), blob: Wire.B64($0.blob)) })
                )
                left.records.removeFirst(chunk.count)
            } catch {
                if later(error) { return false }
                left.records = []
            }
        }
        // Settings and the profile: three conflicts in a row (other phones writing) keep them for
        // the next try; only a write, or a refusal that will not change, lets them go.
        if !left.settings.isEmpty {
            let known = left.settingsKnown.map { Self.settingsJSON($0) }
            var settled = false
            rounds: for _ in 0..<3 {
                switch await settingsRound(pending: left.settings, known: known, keys: keys, token: token, receiptsOff: false) {
                case .conflict: continue
                case .failed(let error) where later(error): return false
                default:
                    settled = true
                    break rounds
                }
            }
            guard settled else { return false }
            left.settings = []
            left.settingsKnown = nil
        }
        if let blob = left.profile {
            var settled = false
            rounds: for _ in 0..<3 {
                do {
                    let read: ProfileWire.Read = try await api.call("GET", "/v1/account/profile", token: token)
                    let _: ProfileWire.Written = try await api.call(
                        "PUT", "/v1/account/profile", token: token, body: ProfileWire.Write(base: read.revision, blob: Wire.B64(blob))
                    )
                    settled = true
                    break rounds
                } catch {
                    if error.code == "revision_conflict" { continue }
                    if later(error) { return false }
                    settled = true
                    break rounds
                }
            }
            guard settled else { return false }
            left.profile = nil
        }
        return true
    }

    /// The sign-outs not confirmed yet; their tokens are Keychain items (`PendingSignOuts`).
    func pendingSignOutIDs() -> [ID16] {
        guard let directory = config.directory else { return phone.memory.signOutIDs.compactMap { Hex.decode($0).flatMap(ID16.init) } }
        return PendingSignOuts.read(in: directory)
    }

    /// Through the fence: a left session's engine changes the list no more.
    private func savePendingSignOutIDs(_ ids: [ID16]) throws {
        let wrote = try fence.whileOpen {
            guard let directory = config.directory else {
                phone.memory.signOutIDs = ids.map(\.hex)
                return
            }
            try PendingSignOuts.write(ids, in: directory)
        }
        guard wrote != nil else { throw FencedSecrets.Shut() }
    }

    /// The push token off, then the session ended. True only when the server confirmed (2xx) or
    /// answered that the session is already gone (401). Anything else waits for the next try: no
    /// answer, a limit, a server error, and a 426 too, which a later build of Plain retries (an
    /// unconfirmed token kept means the phone stops getting notifications once it can).
    private func finishSignOut(token: String) async -> Bool {
        do {
            try await api.run("DELETE", "/v1/devices/me/push", token: token)
        } catch {
            if error.status == 401 { return true }
            // An unbound session has no device to unregister (403): on to the sign-out.
            guard error.status == 403 || error.status == 404 else { return false }
        }
        do {
            try await api.run("POST", "/v1/auth/sign-out", token: token, body: MessagesAPI.Empty())
            return true
        } catch {
            return error.status == 401
        }
    }

    /// Sign-outs the server has not confirmed: each tried again; only a confirmed one is dropped.
    /// Passes run one after another. `removal` (a Sign Out just now) takes this device out of the
    /// list before its session ends; `unkept` is a token the Keychain could not keep, tried once.
    func retryPendingSignOut(removing removal: DeviceRemoval? = nil, alsoSigningOut unkept: String? = nil) async {
        while let running = signOutTask {
            await running.value
            if signOutTask == running { signOutTask = nil }
        }
        guard let task = spawn(.work, { engine in
            if let removal { await engine.removeOwnDevice(removal) }
            if let unkept { _ = await engine.finishSignOut(token: unkept) }
            await engine.signOutPendingTokens()
        }) else { return }
        signOutTask = task
        await task.value
        if signOutTask == task { signOutTask = nil }
    }

    private func signOutPendingTokens() async {
        // Not a Sign Out whose old engine still sends what the account lacks (`PhoneShared`).
        for id in pendingSignOutIDs() where !phone.isFlushing(id) {
            let raw = (try? config.secrets.read(.signOutToken(id))).flatMap { $0 }
            // What the phone changed and could not send before it signed out goes first, with
            // the session it was made under (sync minors).
            if let raw, var left = loadLeftovers(id) {
                let sent = await flushLeftovers(&left, token: Base64URL.encode(raw))
                saveLeftovers(sent ? nil : left, id: id)
                guard sent else { continue }
            }
            let done: Bool
            if let raw { done = await finishSignOut(token: Base64URL.encode(raw)) } else { done = true }
            guard done else { continue }
            try? config.secrets.delete(.signOutToken(id))
            saveLeftovers(nil, id: id)
            try? savePendingSignOutIDs(pendingSignOutIDs().filter { $0 != id })
        }
    }

    /// Removes this device from the account's list before signing out, when it can: it holds the
    /// account key and is not the only device (a list is never empty). Best effort: offline,
    /// the entry stays and the account's next enrollment drops it as signed out.
    private func removeOwnDevice(_ removal: DeviceRemoval) async {
        guard let key = try? config.secrets.accountKey(removal.account) else { return }
        do {
            let answer: Wire.DevicesResponse = try await api.call(
                "GET", "/v1/accounts/\(removal.account.uuidString)/devices", token: removal.token
            )
            guard let head = try answer.list?.parsed(), head.list.accountKey == key.publicKey, head.isSignedByOwnKey,
                  head.list.device(removal.device) != nil, head.list.devices.count > 1
            else { return }
            let list = try DeviceListBuilder.next(after: head, removing: [removal.device], nowMs: nowMs)
            let signed = try SignedDeviceList(signing: list, with: key)
            try await api.run("PUT", "/v1/account/devices", token: removal.token, body: Wire.ListRequest(list: Wire.SignedList(signed)))
        } catch {
            Self.logFailure("messages.signOutDeviceRemoval", error)
        }
    }

    // MARK: "Sign in again" after a deletion (review N15)

    /// A phone another phone signed out ("Sign in again") asks with its old token whether the
    /// account was deleted since. `account_deleted` erases everything Messages holds for the
    /// account here, as on a phone still signed in. A token the server no longer knows (its
    /// reason expired after 90 days) has nothing more to tell and is dropped. No answer: the
    /// next start asks again.
    func checkEndedAccount() async {
        guard let session, session.invalid, let raw = (try? config.secrets.read(.endedSession)).flatMap({ $0 }) else { return }
        let account = session.accountID
        let epoch = sessionEpoch
        do {
            let _: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: Base64URL.encode(raw))
        } catch {
            // Signed in again (or out) meanwhile, or ended again with a newer credential: this
            // answer is about a session that is gone.
            guard sessionEpoch == epoch, self.session?.accountID == account, self.session?.invalid == true,
                  (try? config.secrets.read(.endedSession)).flatMap({ $0 }) == raw, error.code == "session_invalid"
            else { return }
            switch Self.endReason(error) {
            case .accountDeleted?: leaveForDeletedAccount(notice: .accountDeleted)
            case nil: try? config.secrets.delete(.endedSession)
            default: break
            }
        }
    }

    /// Delete Account's request (`OwnedMessagesEngine.deleteAccount`, one account change at a
    /// time, as one of this engine's tasks). Its yes leaves exactly the session it deleted.
    func deleteAccountRequest() async throws {
        // This phone's own deletion: the stream's revocation that races the answer must not say
        // "deleted from another device".
        deletingAccount = true
        defer { deletingAccount = false }
        do {
            try await authed { token throws(APIError) in
                try await self.api.run("POST", "/v1/account/delete", token: token, body: MessagesAPI.Empty())
            }
        } catch {
            // The deletion went through while its answer was lost, and the server told this
            // device another way (the stream's revocation, a retry's 401): it is done.
            if endNotice == .accountDeleted || fence.isShut { return }
            // Only the server's yes deletes the account key: an ended session proves nothing.
            throw surfaced(error)
        }
    }

    func banRule() async throws -> Int? {
        guard let token else { throw MessagesError.notSignedIn }
        do {
            let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: token)
            let banned = status.state == "banned"
            if session?.banned != banned || session?.bannedRule != status.rule {
                session?.banned = banned
                session?.bannedRule = banned ? status.rule : nil
                saveSession()
                emitAccount()
                if !banned { await resume() }
            }
            return banned ? status.rule : nil
        } catch {
            throw surfaced(error, token: token)
        }
    }

    /// The stream was revoked (api §6): a ban, a session that ended, or this device left the
    /// list. The status call tells which; no answer changes nothing (account minors: a ban is
    /// not shown as "Sign in again").
    func streamRevoked(token: String) async {
        do {
            let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: token)
            guard self.token == token else { return }
            if status.state == "banned", session?.banned != true {
                session?.banned = true
                session?.bannedRule = status.rule
                saveSession()
                stopLoops()
                emitAccount()
            }
        } catch {
            handleSessionError(error, token: token)
        }
    }
}

/// The removal a Sign Out's flush phase worked out, once it ended (`finishLeaving`).
private final class LeavingResult: Sendable {
    private let state = Mutex<(done: Bool, removal: MessagesEngine.DeviceRemoval?)>((false, nil))

    func set(_ removal: MessagesEngine.DeviceRemoval?) { state.withLock { $0 = (true, removal) } }

    /// Nil also when the phase had not ended.
    var removal: MessagesEngine.DeviceRemoval? { state.withLock { $0.done ? $0.removal : nil } }
}

/// One wait that ends with whichever of several tasks ends first.
private final class FirstToEnd: Sendable {
    private let state = Mutex<(ended: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, nil))

    func end() {
        let waiting = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.ended = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiting?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let ended = state.withLock { state -> Bool in
                if !state.ended { state.waiter = done }
                return state.ended
            }
            if ended { done.resume() }
        }
    }
}
