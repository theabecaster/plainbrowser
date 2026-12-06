import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// Sign-in, the handle step, device enrollment and prekeys, sign-out and Delete Account
// (docs/messages-auth.md; docs/messages-api.md §4; docs/messages-protocol.md §5 to §7).
extension MessagesEngine {
    // MARK: Sign-in

    func appleNonce(purpose: AuthPurpose) async throws -> String {
        do {
            let answer: AuthWire.Nonce = try await api.call(
                "POST", "/v1/auth/apple/nonce", token: purpose == .signIn ? nil : token,
                body: AuthWire.Purpose(purpose: purpose.rawValue)
            )
            return answer.nonce
        } catch { throw surfaced(error) }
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
                    allow_create: true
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
                "POST", "/v1/auth/email/finish", token: nil, body: AuthWire.EmailFinish(email: email, code: code, purpose: nil)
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
        do {
            if purpose == .reauth {
                try await api.run("POST", "/v1/auth/passkey/sign-in/finish", token: token, body: body)
            } else {
                let signedIn: AuthWire.SignedIn = try await api.call("POST", "/v1/auth/passkey/sign-in/finish", token: nil, body: body)
                try await adopt(signedIn, method: .passkey)
            }
        } catch { throw surfaced(error) }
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
    /// the one whose data is on the device first removes that data. `suggestedName` (Apple's)
    /// becomes a new account's profile name, kept with the session so nothing can lose it; it
    /// never replaces a profile the account has (protocol §9A, `kept`).
    private func adopt(_ signedIn: AuthWire.SignedIn, method: SignInMethod, suggestedName: String? = nil) async throws {
        guard let raw = Base64URL.decode(signedIn.session_token), raw.count == 32 else {
            throw MessagesError.server(code: "bad_token")
        }
        let accountID = signedIn.account.id.uuidString
        if let old = session, old.accountID != accountID { await eraseLocal(deleteAccountKey: false) }
        do { try config.secrets.write(.session, raw) } catch { throw MessagesError.server(code: "keychain") }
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
                _ = try? await store.write { db in try db.execute(sql: "UPDATE account SET handle = ? WHERE id = 1", arguments: [h]) }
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

    /// Publishes this device under the account: the first identity, a new device under the
    /// account key from iCloud Keychain, or (no account key on this device) a replaced identity.
    /// Then it opens the store and records the device there.
    func enroll() async throws {
        guard var session, let token, let account = ID16(uuidString: session.accountID) else { throw MessagesError.notSignedIn }
        emit(.account(accountState))
        let current: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)

        // The device's keys: kept from an attempt whose answer never came, else new.
        let previousDevice = session.enrolled ? nil : session.deviceID.flatMap(ID16.init(uuidString:))
        let serverHead = try current.list.map { try $0.parsed() }
        var deviceID = ID16.random()
        var key = DeviceKey()
        var idempotency = Identifiers.makeClientID(nowMs: nowMs).uuidString
        if let pending = session.enrollmentKey, let id = previousDevice, let stored = try config.secrets.deviceKey(),
           serverHead?.list.device(id) == nil || serverHead?.list.device(id)?.deviceKey == stored.publicKey
        {
            deviceID = id
            key = stored
            idempotency = pending
        }
        try config.secrets.store(key)
        session.deviceID = deviceID.uuidString
        session.enrollmentKey = idempotency
        // Onto the current session, not the snapshot taken before the request (a profile saved
        // meanwhile stays).
        guard var stored = self.session, stored.accountID == session.accountID, self.token == token else { throw MessagesError.notSignedIn }
        stored.deviceID = session.deviceID
        stored.enrollmentKey = session.enrollmentKey
        self.session = stored
        saveSession()

        var accountKey = try config.secrets.accountKey(account)
        let signed: SignedDeviceList
        var chain: [SignedDeviceList]
        let now = nowMs
        if let serverHead, serverHead.list.device(deviceID)?.deviceKey == key.publicKey {
            // The earlier attempt was accepted: the session is bound (or binds now with a repeat).
            signed = serverHead
            chain = [serverHead]
            if accountKey?.publicKey != serverHead.list.accountKey { accountKey = nil }
        } else if let serverHead {
            if let accountKey, accountKey.publicKey == serverHead.list.accountKey {
                var list: DeviceList
                do {
                    list = try DeviceListBuilder.enrollment(
                        serverHead: serverHead, newDevice: (deviceID, key.publicKey), previousDevice: previousDevice, ownRemoved: [], nowMs: now
                    )
                } catch DeviceListBuildError.tooManyDevices {
                    // Phase 1 has one device per person: at the cap, the oldest entry is a dead
                    // install of this same phone and is the one replaced (docs/decisions.md).
                    let oldest = serverHead.list.devices.min { $0.addedIn < $1.addedIn }?.deviceID
                    list = try DeviceListBuilder.enrollment(
                        serverHead: serverHead, newDevice: (deviceID, key.publicKey), previousDevice: previousDevice, ownRemoved: [],
                        replacing: oldest, nowMs: now
                    )
                }
                signed = try SignedDeviceList(signing: list, with: accountKey)
                let prekeys = try makePrekeys(account: account, device: deviceID, listVersion: list.version, key: key, existing: [])
                try await api.run(
                    "POST", "/v1/devices", token: token,
                    body: Wire.EnrollRequest(deviceID: deviceID, list: Wire.SignedList(signed), prekeys: prekeys.map(Wire.SignedPK.init)),
                    idempotencyKey: idempotency
                )
                pendingPrekeys = prekeys
            } else {
                // No account key here (a new phone without iCloud Keychain, a simulator): the
                // account key is replaced (protocol §6). Contacts see "identity changed".
                let newKey = AccountKey()
                try config.secrets.store(newKey, account: account)
                accountKey = newKey
                let list = try DeviceListBuilder.replacement(
                    after: serverHead, newAccountKey: newKey.publicKey, newDevice: (deviceID, key.publicKey), nowMs: now
                )
                signed = try SignedDeviceList(signing: list, with: newKey)
                let prekeys = try makePrekeys(account: account, device: deviceID, listVersion: list.version, key: key, existing: [])
                try await api.run(
                    "POST", "/v1/account/identity/replace", token: token,
                    body: Wire.IdentityRequest(
                        deviceID: deviceID, accountKey: newKey.publicKey, list: Wire.SignedList(signed),
                        prekeys: prekeys.map(Wire.SignedPK.init)
                    ),
                    idempotencyKey: idempotency
                )
                pendingPrekeys = prekeys
            }
            chain = [signed]
        } else {
            let first = accountKey ?? AccountKey()
            try config.secrets.store(first, account: account)
            accountKey = first
            let list = try DeviceListBuilder.first(account: account, accountKey: first.publicKey, device: (deviceID, key.publicKey), nowMs: now)
            signed = try SignedDeviceList(signing: list, with: first)
            let prekeys = try makePrekeys(account: account, device: deviceID, listVersion: 1, key: key, existing: [])
            try await api.run(
                "POST", "/v1/account/identity", token: token,
                body: Wire.IdentityRequest(
                    deviceID: deviceID, accountKey: first.publicKey, list: Wire.SignedList(signed), prekeys: prekeys.map(Wire.SignedPK.init)
                ),
                idempotencyKey: idempotency
            )
            pendingPrekeys = prekeys
            chain = [signed]
        }

        // The store: a new one, or the one this phone kept (a returning device keeps its
        // history; its queue numbers start again under the new device id).
        let store = try self.store ?? openStore()
        let handle = session.handle ?? ""
        let prekeys = pendingPrekeys
        pendingPrekeys = []
        let keyHash = Crypto.sha256(key.publicKey.raw).raw
        let device = deviceID
        let memberNumber = session.memberNumber
        let head = signed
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
            for p in prekeys {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO own_prekey (prekey_id, public_key, not_before, not_after, state, delete_by) VALUES (?, ?, ?, ?, 0, ?)",
                    arguments: [
                        p.prekey.prekeyID.bytes, p.prekey.prekeyPub.raw, Int64(p.prekey.notBefore), Int64(p.prekey.notAfter),
                        Int64(p.prekey.notAfter + MessagesRules.prekeyHardDeleteMs),
                    ]
                )
            }
        }
        self.store = store
        deviceKey = key
        own = OwnIdentity(account: account, device: device, handle: session.handle)
        trust = [:]
        chains = [:]
        offered = [:]
        // The own account's pin: the list this device just signed or found.
        if let pin = try? ContactTrust(firstContact: chain[0]) {
            trust[account] = pin
            await saveTrust(pin)
        }
        // The account's profile before the account shows as ready (protocol §9A): the name and
        // photo are there before anything asks for them.
        // The session may have changed while this enrollment waited (a profile saved, a session
        // ended): only the enrollment's own fields are written onto the current one.
        guard var current = self.session, current.accountID == session.accountID, self.token == token else {
            throw MessagesError.notSignedIn
        }
        current.deviceID = session.deviceID
        current.enrollmentKey = session.enrollmentKey
        self.session = current
        await syncProfile()
        guard var latest = self.session, latest.accountID == session.accountID, self.token == token else {
            throw MessagesError.notSignedIn
        }
        latest.enrolled = true
        latest.enrollmentKey = nil
        session = latest
        self.session = session
        saveSession()
        emitAccount()
        emit(.codeFingerprint(SafetyNumber.codeFingerprint(accountKey: head.list.accountKey)))
        writeSessionFile(signedIn: true)
        await afterEnrollment()
        await publishAll()
    }

    /// Api §8 [app]: after every enrollment, before a push token, a stream or the queue, the
    /// device's own block list is pushed back to a server that lacks entries (a restore).
    private func afterEnrollment() async {
        guard let store, let token else { return }
        if let answer: Wire.BlocksResponse = try? await api.call("GET", "/v1/blocks", token: token) {
            let server = Set(answer.accounts.map(\.uuidString))
            let local = (try? await store.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }) ?? []
            for account in local where !server.contains(account) {
                try? await api.run("PUT", "/v1/blocks/\(account)", token: token)
            }
            let now = nowMs
            let missing = server.subtracting(local)
            if !missing.isEmpty {
                _ = try? await store.write { db in
                    for account in missing {
                        try db.execute(sql: "INSERT OR IGNORE INTO block (account_id, blocked_at) VALUES (?, ?)", arguments: [account, Int64(now)])
                    }
                }
            }
        }
        if let pushToken { await registerPushToken(pushToken.token, sandbox: pushToken.sandbox) }
    }

    /// Keeps 5 prekey windows ahead (protocol §7 rule 1) and deletes private prekeys that are
    /// past their use (rule 6).
    func maintainPrekeys() async {
        guard let store, let own, let deviceKey, let token else { return }
        do {
            let now = nowMs
            struct Stored: Sendable {
                let id: Data, pub: Data, notBefore: Int64, notAfter: Int64, state: Int64, watermark: Int64?
            }
            let rows = try await store.read { db in
                try Row.fetchAll(db, sql: "SELECT prekey_id, public_key, not_before, not_after, state, watermark FROM own_prekey").map {
                    Stored(id: $0["prekey_id"], pub: $0["public_key"], notBefore: $0["not_before"], notAfter: $0["not_after"], state: $0["state"], watermark: $0["watermark"])
                }
            }
            let committed = try await store.read { db in try db.int("SELECT queue_committed FROM account WHERE id = 1") ?? 0 }
            let version = trust[own.account]?.head.list.version ?? 1
            var existing = [Prekey]()
            var held = [(id: ID16, notAfter: UInt64)](), retired = [(id: ID16, watermark: UInt64)]()
            for row in rows {
                guard let id = ID16(row.id), let pub = Bytes32(row.pub) else { continue }
                let notBefore = UInt64(row.notBefore), notAfter = UInt64(row.notAfter)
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
            guard !fresh.isEmpty else { return }
            try await api.run(
                "POST", "/v1/devices/me/prekeys", token: token, body: Wire.PrekeysRequest(prekeys: fresh.map(Wire.SignedPK.init))
            )
            try await store.write { db in
                for p in fresh {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO own_prekey (prekey_id, public_key, not_before, not_after, state, delete_by) VALUES (?, ?, ?, ?, 0, ?)",
                        arguments: [
                            p.prekey.prekeyID.bytes, p.prekey.prekeyPub.raw, Int64(p.prekey.notBefore), Int64(p.prekey.notAfter),
                            Int64(p.prekey.notAfter + MessagesRules.prekeyHardDeleteMs),
                        ]
                    )
                }
            }
        } catch {
            handleSessionError(error)
            Self.log.error("prekey upkeep failed: \(String(describing: error), privacy: .public)")
        }
    }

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
            handleSessionError(error)
        }
    }

    // MARK: Leaving

    func signOut() async {
        await boot()
        if let token {
            // Best effort: the session also ends by itself; the device's data goes either way.
            try? await api.run("POST", "/v1/auth/sign-out", token: token, body: MessagesAPI.Empty())
        }
        await eraseLocal(deleteAccountKey: false)
    }

    func deleteAccount() async throws {
        do {
            try await authed { token throws(APIError) in
                try await self.api.run("POST", "/v1/account/delete", token: token, body: MessagesAPI.Empty())
            }
        } catch {
            // Only the server's yes deletes the account key: an ended session proves nothing.
            throw surfaced(error)
        }
        await eraseLocal(deleteAccountKey: true)
    }

    /// Removes Messages from this device: the loops, the store and its files, the session and
    /// the device's Keychain items. The account key stays unless the account itself is deleted
    /// (protocol §4 rule 4: deleting a synchronizable item deletes it on every device).
    func eraseLocal(deleteAccountKey: Bool) async {
        stopLoops()
        let account = session.flatMap { ID16(uuidString: $0.accountID) }
        store?.close()
        store = nil
        removeStoreFiles()
        if deleteAccountKey, let account {
            try? config.secrets.deleteEverything(account: account)
        } else {
            try? config.secrets.deleteDeviceItems()
        }
        session = nil
        storePhoto(nil)
        token = nil
        deviceKey = nil
        own = nil
        trust = [:]
        chains = [:]
        offered = [:]
        liveCodes = []
        signupTicket = nil
        saveSession()
        writeSessionFile(signedIn: false)
        emitAccount()
        emit(.codeFingerprint(nil))
        emit(.profile(MessagesProfile()))
        emit(.unsentCount(0))
        emit(.conversations([]))
        emit(.requests([]))
        emit(.friends([]))
        emit(.blocked([]))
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
        } catch { throw surfaced(error) }
    }
}
