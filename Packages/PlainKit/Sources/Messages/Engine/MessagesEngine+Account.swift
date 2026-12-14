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
    /// data is erased (`confirmAccountSwitch`, review M10). `suggestedName` (Apple's) becomes a
    /// new account's profile name, kept with the session so nothing can lose it; it never
    /// replaces a profile the account has (protocol §9A, `kept`).
    private func adopt(
        _ signedIn: AuthWire.SignedIn, method: SignInMethod, suggestedName: String? = nil, switchConfirmed: Bool = false
    ) async throws {
        guard let raw = Base64URL.decode(signedIn.session_token), let tokenID = AccountLifecycle.tokenID(of: raw) else {
            throw MessagesError.server(code: "bad_token")
        }
        let account = signedIn.account.id
        let accountID = account.uuidString
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        try await MessagesEngine.$batchEpoch.withValue(nil) {
            try await LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                let switching = self.session.map { $0.accountID != accountID } ?? false
                if switching, !switchConfirmed {
                    self.pendingSwitch = (signedIn, method)
                    throw MessagesError.differentAccount
                }
                // A joined key an earlier sign-out or removal here could not delete goes before a new
                // session starts; while it cannot (a locked phone), no session of its account starts,
                // which could use it again (review final26), nor while the notes cannot be read (final29).
                // The sign-in can be tried again.
                if self.forgetNotedJoinedKeys()?.contains(account) != false {
                    throw MessagesError.server(code: "keychain")
                }
                let event: AccountLifecycle.Event = switching || switchConfirmed
                    ? .confirmSwitch(to: account, tokenID: tokenID)
                    : .signIn(account: account, tokenID: tokenID)
                let adoption = LifecycleAdoption(signedIn: signedIn, raw: raw, method: method, suggestedName: suggestedName)
                let driver = LifecycleDriver(engine: self, adoption: adoption)
                do {
                    try await AccountLifecycle.run(event, on: driver)
                } catch let error as MessagesError {
                    throw error
                } catch let error as CountdownAccountEffectsStore.PersistenceError {
                    throw error
                } catch let error as CountdownIntakeJournal.Failure {
                    throw error
                } catch {
                    throw MessagesError.server(code: "keychain")
                }
            }
        }
        // Recompute `countdownWorkLive` once a returning session is adopted with its store still open.
        if let openStore = store, let adoptedAccount = session.flatMap({ ID16(uuidString: $0.accountID) }) {
            await refreshCountdownWorkLive(in: openStore, account: adoptedAccount)
        }
        // The profile first: a screen that follows the account finds the name already there.
        emitProfile()
        emitAccount()
        if session?.handle != nil {
            active = true
            await resume()
            emitAccount()
        }
    }

    private func applyAdoptedSession(_ adoption: LifecycleAdoption, accountID: String, tokenID: ID16) {
        pendingSwitch = nil
        // Whatever ran under the session before (an enrollment, a late answer) stops here: mark
        // any undrained journal taps from the replaced session lost so they never send under the
        // new session epoch (matching `session_invalid` and Sign Out).
        if let previousAccount = session.flatMap({ ID16(uuidString: $0.accountID) }) {
            let previousTag = CountdownAccountTag.make(account: previousAccount, readingFrom: config.secrets)
            let markTag = (previousTag?.isEmpty == false) ? previousTag! : CountdownAccountEffectsStore.anyAccountSignOutTag
            try? countdownIntakeJournal?.markAllTapsLostSync(for: markTag, retiringEpoch: currentBatchEpoch)
            // Account switch replacing a session directly: remove the old account's delivered
            // countdown notifications off the main thread while leaving non-countdown rows and
            // other accounts' rows untouched (lead ruling: mismatched-tag rows at the source).
            if previousAccount.uuidString != accountID, let previousTag, !previousTag.isEmpty {
                notifyCountdownRemoveDeliveredNotifications(accountTag: previousTag)
            }
        }
        sessionEpoch += 1
        countdownWorkLive = false
        forgetOwedBlocksSync()
        endSetupWatches()
        endNotice = nil
        setSetupStep(.publishing)
        token = adoption.signedIn.session_token
        var next = session ?? StoredSession(
            accountID: accountID, handle: nil, memberNumber: adoption.signedIn.account.member_number,
            createdAtMs: adoption.signedIn.account.created_at, method: adoption.method.rawValue
        )
        next.handle = adoption.signedIn.account.handle
        next.memberNumber = adoption.signedIn.account.member_number
        next.createdAtMs = adoption.signedIn.account.created_at
        next.method = adoption.method.rawValue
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
        next.tokenID = tokenID.hex
        let suggested = Self.cleanName(adoption.suggestedName ?? "")
        if (adoption.signedIn.created || adoption.signedIn.account.handle == nil), next.profileName.isEmpty, next.profilePending == nil, !suggested.isEmpty {
            next.profileName = suggested
            next.profilePending = .kept
        }
        session = next
        saveSession()
        // Ensure the per-install countdown tag secret exists from sign-in on regardless of Live
        // Activities settings so notifications always carry a tag once unlocked (F5).
        if let account = ID16(uuidString: accountID) {
            _ = CountdownAccountTag.make(account: account, ensuringIn: config.secrets)
        }
    }

    /// "Sign in again" reached another account: the person chose to use it. This device's
    /// Messages data for the old account is erased first.
    func confirmAccountSwitch() async throws {
        guard let pending = pendingSwitch else { throw MessagesError.notSignedIn }
        await reconcileCountdownsBeforeSignOut()
        try await adopt(pending.signedIn, method: pending.method, switchConfirmed: true)
        await waitForCountdownSignOut()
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
        let task = MessagesEngine.$batchEpoch.withValue(nil) {
            Task {
                do {
                    // Checked again where the work starts: nothing came between.
                    guard self.sessionEpoch == epoch, self.token == asking else { throw MessagesError.notSignedIn }
                    try await self.enroll(replaceKey: replaceKey)
                } catch {
                    // Before the next enrollment in line starts: the ask is on screen again.
                    self.restoreAsk(epoch: epoch)
                    throw error
                }
            }
        }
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
        // The tokens for one more Start Fresh a day (auth §7.8), which the server reads only at the
        // limit: planned and read before anything changes (a device key, the enrollment's state),
        // so a Keychain that cannot say or an overflow that cannot be asked fails the Start Fresh
        // with nothing written (review rx-code7).
        let endedTokens: [Data]?
        if replaceKey {
            let driver = LifecycleDriver(engine: self, startFreshCheck: (epoch: epoch, token: token))
            try await MessagesEngine.$batchEpoch.withValue(nil) {
                try await AccountLifecycle.run(.startFresh, on: driver)
            }
            guard let read = driver.startFreshTokens() else { throw MessagesError.notSignedIn }
            endedTokens = read
        } else {
            endedTokens = nil
        }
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
        // Nothing below builds on a list this phone cannot check: signed by the key it names, for
        // this account. A server showing anything else is refused before any key signs a
        // successor to it, whichever key that would be.
        if let serverHead, !serverHead.isSignedByOwnKey || serverHead.list.accountID != account {
            throw MessagesError.server(code: "list_unverified")
        }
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

        // The key iCloud Keychain holds that signs the server's list (it may hold others: keys
        // retired since, or one newer than this read); with no list yet, the one it holds.
        var accountKey = try serverHead.map { try config.secrets.accountKey(account, signing: $0.list.accountKey) }
            ?? config.secrets.accountKeys(account).first
        // This device's own copy (a key a scan brought, or one it made by Start Fresh) serves when
        // it is the one the server's list is signed by (key-recovery-design §7.3).
        let local = try? config.secrets.localAccountKey(account)
        if let local, let serverHead, local.key.publicKey == serverHead.list.accountKey,
           accountKey?.publicKey != serverHead.list.accountKey, !(replaceKey && local.provenance == .joined)
        {
            // A key a scan brought serves with the checkpoint it came with, checked below before
            // it signs anything; one without (an orphan from an earlier sign-in) goes.
            if local.provenance != .joined || joinCheckpoint(for: local.key.publicKey) != nil {
                accountKey = local.key
            } else {
                try? config.secrets.deleteLocalAccountKey(account)
            }
        }
        // Signed out while the list was read: nothing below may write a key for this session.
        try stillCurrent(epoch, token)
        let pending = try config.secrets.pendingAccountKey(account)
        let pendingKey = pending?.key
        // A Start Fresh of this phone that the server took and that never settled (its answer
        // lost; a sign-out that could not ask kept it): its key serves when it signs the list,
        // whether or not this device is in it, and no second replacement is needed.
        var replacing = replaceKey
        if let pendingKey, let serverHead, serverHead.isSignedByOwnKey, pendingKey.publicKey == serverHead.list.accountKey,
           accountKey?.publicKey != pendingKey.publicKey
        {
            let held = try? config.secrets.localAccountKey(account)
            if held?.key.publicKey != pendingKey.publicKey {
                try keepAsideBeforeReplacing(account, with: pendingKey)
                try config.secrets.storeMade(pendingKey, replacing: pending?.replaces ?? held?.key.publicKey ?? pendingKey.publicKey, account: account)
            }
            accountKey = pendingKey
            replacing = false
        } else if let serverHead, serverHead.isSignedByOwnKey, accountKey?.publicKey != serverHead.list.accountKey,
                  let kept = try? config.secrets.keptAccountKey(account, signing: serverHead.list.accountKey)
        {
            // A key kept apart (one the server may hold) signs the list: it serves again, as
            // this device's own copy.
            try keepAsideBeforeReplacing(account, with: kept)
            try config.secrets.storeMade(kept, replacing: kept.publicKey, account: account)
            accountKey = kept
            replacing = false
        }
        let signed: SignedDeviceList
        var prekeys: [SignedPrekey]
        let now = nowMs
        if let serverHead, serverHead.list.device(deviceID)?.deviceKey == key.publicKey {
            // The earlier attempt was accepted: the session is bound (or binds now with a repeat).
            // Its prekeys are the ones it sent, which the server holds (review M13). Only a list
            // this phone can vouch for counts: signed by a key it holds, and past the checkpoint
            // a scan brought with that key. Anything else is a server making up an answer.
            guard serverHead.isSignedByOwnKey, let vouching = accountKey, vouching.publicKey == serverHead.list.accountKey,
                  try await headPassesJoinCheckpoint(serverHead, key: vouching, account: account, token: token, epoch: epoch)
            else { throw MessagesError.server(code: "list_unverified") }
            signed = serverHead
            prekeys = (session.enrollmentPrekeys ?? []).compactMap { try? SignedPrekey(pk: $0.pk, sig: $0.sig) }
            // A replacement the server took while its answer was lost (taken up above): its key
            // syncs now.
            if let pendingKey, accountKey?.publicKey == pendingKey.publicKey {
                try promoteAccountKey(pendingKey, account: account, retiring: pending?.replaces)
            }
        } else if let serverHead {
            if accountKey?.publicKey != serverHead.list.accountKey, !replacing {
                // The key is on the person's other device: iCloud Keychain brings it, usually in
                // seconds. A first-time user sees "Waiting for iCloud Keychain", never a dead end.
                keyWanted = (account, serverHead.list.accountKey)
                accountKey = try await waitForAccountKey(account, serverHead.list.accountKey, asked: asked, epoch: epoch, token: token)
            }
            if let key = accountKey, key.publicKey == serverHead.list.accountKey, !replacing,
               try await headPassesJoinCheckpoint(serverHead, key: key, account: account, token: token, epoch: epoch) == false
            {
                accountKey = nil
            }
            if let accountKey, accountKey.publicKey == serverHead.list.accountKey, !replacing {
                // The key is here: the ask, if it was up, gives way to the work. (Start Fresh at
                // the device cap makes a new key all the same: its one-device list is never full.)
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
                guard replacing else {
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
                // A pending key that does not sign the list was never taken, is still on its way,
                // or was taken and retired since by another phone's Start Fresh. It is sent again
                // until the server says which: a new key now could cost the one a late request
                // makes the account's. Refused as retired, a new key is made (below); it stays here meanwhile.
                // The proofs for one more a day, read at the start (above).
                let proofs = endedTokens ?? []
                let newKey = pendingKey ?? AccountKey()
                // Sent before on a list another key signed: which send lands is unknown, so no
                // key is named as the one it replaced (a list it signed, replayed later, would
                // otherwise retire a newer key in iCloud Keychain). It names itself: nothing. A
                // pending key from an older build names no earlier list at all, which is the same:
                // unknown (review adv15).
                let replaces: Bytes32 = if newKey == pendingKey, pending?.replaces != serverHead.list.accountKey {
                    newKey.publicKey
                } else { serverHead.list.accountKey }
                try config.secrets.storePending(newKey, replacing: replaces, account: account)
                // This device's own copy, with the key it replaces, before anything is sent: a
                // lost answer, a crash or a late iCloud copy of the old key never leaves the new
                // key only in iCloud Keychain (key-recovery-design §7.3). Unused until the server
                // takes it (enrollment uses a local key only when it signs the server's list).
                // A copy of its own that still signs the server's list (a key a scan brought)
                // stays until the server says yes: a refused Start Fresh never costs this phone
                // the key it set up with. The pending item holds the new key meanwhile.
                let held = try? config.secrets.localAccountKey(account)
                let heldServes = held?.key.publicKey == serverHead.list.accountKey
                // A key this phone made that nothing has settled (iCloud Keychain does not hold
                // it: an earlier Start Fresh the server may have taken, or one it refused since as
                // retired) stays too, until this one lands (below): the server's word alone never
                // costs the account a key it may still use.
                let heldUnsettled = held.map {
                    guard case .made = $0.provenance, $0.key != newKey else { return false }
                    // A read that fails counts as not held: kept.
                    return (try? config.secrets.accountKey(account, signing: $0.key.publicKey)) == nil
                } ?? false
                if !heldServes, !heldUnsettled {
                    try config.secrets.storeMade(newKey, replacing: replaces, account: account)
                }
                let list = try DeviceListBuilder.replacement(
                    after: serverHead, newAccountKey: newKey.publicKey, newDevice: (deviceID, key.publicKey), nowMs: now
                )
                signed = try SignedDeviceList(signing: list, with: newKey)
                prekeys = try makePrekeys(account: account, device: deviceID, listVersion: list.version, key: key, existing: [])
                try saveEnrollmentPrekeys(prekeys, epoch: epoch, token: token)
                // From here the server may take it, whatever this phone hears back (a refusal is
                // its word too): the key stays on this phone, pending or kept apart, until it
                // signs a list read here (`setAsideIfUnsynced`).
                do {
                    try await sendEnrollment(token: token) { () async throws(APIError) in
                        try await self.api.run(
                            "POST", "/v1/account/identity/replace", token: token,
                            body: Wire.IdentityRequest(
                                deviceID: deviceID, accountKey: newKey.publicKey, list: Wire.SignedList(signed),
                                prekeys: prekeys.map(Wire.SignedPK.init), ended: proofs
                            ),
                            idempotencyKey: idempotency
                        )
                    }
                } catch let error as APIError where error.code == "bad_signature" && newKey == pendingKey {
                    // The list is this device's own, signed as it should be: the server refuses
                    // only the key, which it retired (devices.go), for good. An error answer is
                    // not signed, and the key may be the account's only copy (taken, its answer
                    // lost): this Start Fresh runs again with a new one only when the lists show
                    // it retired (a list it signed, then a newer one signed by another key); else
                    // it stays pending and the next look settles it. Even then the lists are the
                    // server's (a head signed by a key it made could claim it), so the key is
                    // never deleted here: it moves to this phone's own copy, which stays until the
                    // new key lands (`heldUnsettled`), read as signing the list. The copy it takes
                    // the place of is one only this phone holds (an earlier Start Fresh's, iCloud
                    // Keychain without it) only when the lists show that one retired too; a key a
                    // scan brought, or one iCloud Keychain holds, is still on another device. The
                    // refusal already cleared the request's device and idempotency key.
                    try stillCurrent(epoch, token)
                    guard try await accountKeyWasRetired(newKey.publicKey, account: account, token: token) else {
                        throw MessagesError.server(code: "key_unconfirmed")
                    }
                    if let held = try config.secrets.localAccountKey(account), held.key != newKey, case .made = held.provenance,
                       try config.secrets.accountKey(account, signing: held.key.publicKey) == nil
                    {
                        guard try await accountKeyWasRetired(held.key.publicKey, account: account, token: token) else {
                            throw MessagesError.server(code: "key_unconfirmed")
                        }
                    }
                    try stillCurrent(epoch, token)
                    if (try config.secrets.localAccountKey(account))?.key != newKey {
                        try keepAsideBeforeReplacing(account, with: newKey)
                        try config.secrets.storeMade(newKey, replacing: pending?.replaces ?? serverHead.list.accountKey, account: account)
                    }
                    try? config.secrets.deletePendingAccountKey(account)
                    return try await enroll(replaceKey: true)
                }
                // Signed out while the answer was on its way: this session writes nothing more.
                // The new key stays pending, unresolved; the sign-out's pass settles it with its
                // token while that still works (`settleUnresolvedKeys`).
                try stillCurrent(epoch, token)
                // The server's yes is a moment old, and another phone may have started fresh
                // since: the key reaches iCloud Keychain only once a list read now is signed by
                // it, as every key that goes there (a lost answer, a sign-out's pass). No answer:
                // it stays pending, and the next try reads the list first.
                // A list read now that this key does not sign (another phone's Start Fresh, or a
                // server showing an older or a broken list) proves nothing about the key the
                // server just took: it stays pending too, and the next look settles it by the
                // list then (a key that turns out replaced is kept until the next sign-in).
                let now: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
                try stillCurrent(epoch, token)
                guard let head = try now.list?.parsed(), head.isSignedByOwnKey, head.list.accountKey == newKey.publicKey else {
                    throw MessagesError.server(code: "replaced_since")
                }
                // This device keeps its own copy too, with the key it replaced (§7.3), and a joined
                // key is forgotten. The new key gets its own item in iCloud Keychain, which nothing
                // writes over; the replaced key, retired by the server's yes, leaves it. A resend
                // on a list another key signed names none (`replaces` names the key itself): its
                // yes may answer a replay of the first send's list, so no key leaves iCloud
                // Keychain on it (review final21).
                let retired: Bytes32? = replaces == newKey.publicKey ? nil : replaces
                try keepAsideBeforeReplacing(account, with: newKey)
                try config.secrets.storeMade(newKey, replacing: replaces, account: account)
                try promoteAccountKey(newKey, account: account, retiring: retired)
                accountKey = newKey
            }
        } else {
            // A scan proved the account has a list (its checkpoint): a server showing none is
            // refused, and no first list is ever signed under it (protocol §6A step 4).
            if self.session?.joinCheckpointVersion != nil { throw MessagesError.server(code: "join_checkpoint") }
            // So is one shown to a phone holding a key only it has (a Start Fresh still pending; a
            // key it made that iCloud Keychain does not hold): replacing needed a list, and that
            // key may sign it. A first key now would see it deleted once the server says yes.
            let unsettledHere = (try? config.secrets.localAccountKey(account)).map {
                guard case .made = $0.provenance, $0.key != accountKey else { return false }
                return (try? config.secrets.accountKey(account, signing: $0.key.publicKey)) == nil
            } ?? false
            if (pendingKey != nil && pendingKey != accountKey) || unsettledHere { throw MessagesError.server(code: "list_missing") }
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
        // History stays with its key (§4.4 rule 5): under a key a scan brought, this phone's
        // earlier messages stay its own and none go up to the account's log.
        let joinedKey = local.map { $0.provenance == .joined && $0.key == accountKey } ?? false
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
            if joinedKey {
                try db.execute(sql: "DELETE FROM history_seed")
            } else {
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO history_seed (message_id)
                        SELECT id FROM message WHERE seq IS NOT NULL AND kind IN (0, 2, 5) AND server_at >= ?
                        """,
                    arguments: [reseedFrom]
                )
            }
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
                if self.session == nil { removeStoreFiles() }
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
        // A Start Fresh that never became the account's key (refused, or the key came another way
        // meanwhile) leaves no copy of its key in a slot that could pass for the account's: it is
        // kept apart (below) until promoted or the account is deleted; a copy of a key the list
        // left goes.
        let signer = signed.list.accountKey
        // A key made here that iCloud Keychain lacks (sent by Start Fresh or not) is kept apart
        // first, whatever this enrollment's list: that list and the yes to it are the server's word (a replayed list, a made-up
        // yes, a made-up refusal). It never stays in a slot where it could pass for the account's.
        if let pendingKey {
            // The key this enrollment signed with is a Start Fresh's that never settled (kept
            // from an earlier sign-in): it signs the list now, so it syncs.
            if pendingKey.publicKey == signer { try? promoteAccountKey(pendingKey, account: account, retiring: pending?.replaces) }
            else if setAsideIfUnsynced(pendingKey, account: account) { try? config.secrets.deletePendingAccountKey(account) }
        }
        if let held = try? config.secrets.localAccountKey(account), held.key.publicKey != signer {
            let free: Bool = if case .made = held.provenance { setAsideIfUnsynced(held.key, account: account) } else { true }
            if free { try? config.secrets.deleteLocalAccountKey(account) }
        }
        // Ensure the per-install countdown tag secret exists on enrollment as well (covers
        // re-enrollment and recovery from a transient Keychain failure at adoption; F5), and
        // refresh `countdownWorkLive` before emitting `.ready`.
        let enrolledTag = CountdownAccountTag.make(account: account, ensuringIn: config.secrets)
        await refreshCountdownWorkLive(in: store, account: account, accountTag: enrolledTag)
        if countdownWorkLive || needsCountdownInFlightReset {
            needsCountdownInFlightReset = true
            _ = await attemptCountdownInFlightReset(
                resetBackoff: true,
                scheduleRetryOnFailure: true,
                wakeOutboxOnSuccess: false
            )
        }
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
            if let key = try config.secrets.accountKey(account, signing: wanted) {
                setSetupStep(.publishing)
                return key
            }
            guard nowMs < deadline else { return nil }
            await config.sleep(config.accountKeyPoll)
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
        if (try? config.secrets.accountKey(wanted.account, signing: wanted.key)) != nil { return }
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
        keyWatch = MessagesEngine.$batchEpoch.withValue(nil) {
            Task { [weak self] in
                while true {
                    await sleep(poll)
                    guard !Task.isCancelled, let self, await self.accountKeyWatchGoesOn(account: wanted.account, key: wanted.key, epoch: epoch) else { return }
                }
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
        guard (try? config.secrets.accountKey(account, signing: wanted)) != nil else { return true }
        keyWatch = nil
        await resume()
        return false
    }

    /// A new account key, read as signing the server's list, syncs: its own item in iCloud
    /// Keychain, beside any other key there (a newer one another phone wrote meanwhile stays, and
    /// the list says which serves). Then the pending copy goes. `retiring`: the key it replaced,
    /// when known (for older builds' single item).
    /// A pending Start Fresh key goes only when it is the key promoted: another one may still
    /// be on its way to the server, and nothing here proves it never lands.
    /// `retiring`: the key `key` replaced, which its signing the list proves the server retired:
    /// the older builds' item moves off it, and its own item leaves iCloud Keychain.
    func promoteAccountKey(_ key: AccountKey, account: ID16, retiring: Bytes32? = nil) throws {
        try config.secrets.store(key, account: account, retiring: retiring)
        // In iCloud Keychain now: no copy kept apart is needed.
        try? config.secrets.delete(.keptAccountKey(account, key.publicKey))
        if let retiring, retiring != key.publicKey { try? config.secrets.forgetRetiredAccountKey(retiring, account: account) }
        if (try? config.secrets.pendingAccountKey(account))??.key.publicKey == key.publicKey {
            try? config.secrets.deletePendingAccountKey(account)
        }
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
    /// True when the list was read and applied by the last pass this call waited for (a mention
    /// row's tap waits for it, comment mentions design §3 step 2); false on a failure or a list
    /// that kept changing.
    @discardableResult
    func syncBlocks(token: String) async -> Bool {
        // One at a time. A caller while one runs waits for it, and for the pass it runs again
        // for that caller, so an enrollment still goes online only once the list was taken.
        // The answer is the awaited task's own: a sync started after this one ended and before
        // this caller resumed never changes it (review round 42).
        if let running = blocksSync {
            blocksSyncAgain = true
            let applied = await running.value
            if let work = blocksSyncAfterWait { await work() }
            return applied
        }
        let sync = Task { await MessagesEngine.$batchEpoch.withValue(nil) { await self.runBlocksSyncs(token: token) } }
        blocksSync = sync
        let applied = await sync.value
        if let work = blocksSyncAfterWait { await work() }
        return applied
    }

    /// One read of the block list.
    enum BlocksPass {
        /// Read and applied.
        case done
        /// The blocks changed while the list was read: read again.
        case again
        case failed
    }

    /// True when the last pass read and applied the list.
    private func runBlocksSyncs(token: String) async -> Bool {
        var token = token
        while true {
            blocksSyncAgain = false
            // A block or unblock made here, or a `block` row, while the list was on its way would
            // be undone by that older list: the list is read again (at most three times).
            var applied = false
            passes: for _ in 0..<3 {
                let changes = blockChanges
                switch await syncBlocksOnce(token: token, unless: changes) {
                case .done:
                    applied = true
                    break passes
                case .failed: break passes
                case .again: continue
                }
            }
            // Asked for while this one ran: again, under the session there is now. Ended with no
            // suspension after the check, so no caller is left waiting on a sync that is over.
            guard blocksSyncAgain, let current = self.token else {
                blocksSync = nil
                return applied
            }
            token = current
        }
    }

    /// This phone's storage failed under a block sync: it goes again after a rest.
    private func retryBlocksSyncLater() {
        blocksSyncOwed = true
        scheduleBlocksRetry()
    }

    /// One retry waits at a time.
    func scheduleBlocksRetry() {
        guard blocksRetry == nil else { return }
        let epoch = sessionEpoch, sleep = config.sleep
        blocksRetry = MessagesEngine.$batchEpoch.withValue(nil) {
            Task { [weak self] in
                await sleep(FixedChoices.messagesWriteRetryDelay)
                await self?.retryBlocksSync(epoch: epoch)
            }
        }
    }

    private func retryBlocksSync(epoch: Int) async {
        // Another session's retry, or one called off: it ends, and leaves the current one's alone.
        guard sessionEpoch == epoch, !Task.isCancelled else { return }
        blocksRetry = nil
        guard blocksSyncOwed else { return }
        // The session file does not hold the owed sync yet: written again, and again after a
        // rest until it holds, so a relaunch still sends it.
        if !blocksOwedSaved {
            blocksOwedSaved = saveSession()
            if !blocksOwedSaved { scheduleBlocksRetry() }
        }
        // Away from Plain, the owed sync itself waits for the next connect (`didConnect`). While
        // a sync runs, it is left alone: its own failure owes the next one, so retries never
        // wait on it or pile up behind a slow network.
        guard active, blocksSync == nil, let token else { return }
        await syncBlocks(token: token)
    }

    /// The block sync owed and its retry belong to the session that ends.
    func forgetOwedBlocksSync() {
        blocksSyncOwed = false
        blocksRetry?.cancel()
        blocksRetry = nil
    }

    /// No Block or Unblock of this phone is under way, and none finished since `changes`.
    private func blocksSettled(since changes: Int) -> Bool {
        blocksInFlight == 0 && blockChanges == changes
    }

    private func syncBlocksOnce(token: String, unless changes: Int) async -> BlocksPass {
        guard let store else { return .failed }
        let answer: Wire.BlocksResponse
        do { answer = try await api.call("GET", "/v1/blocks", token: token) } catch {
            handleSessionError(error, token: token)
            if self.token == token { blocksSyncOwed = true }
            return .failed
        }
        guard self.token == token else { return .failed }
        guard blocksSettled(since: changes) else { return .again }
        let server = Set(answer.accounts.map(\.uuidString))
        // This phone's blocks and the last restore it saw, in one read. A read that fails ends
        // this sync's block step: nothing is pushed, deleted or marked, and it goes again after a
        // rest. Read as empty, a restore's lost blocks would not go back up, the restore would be
        // marked seen, and the next sync would delete them here: a blocked person unblocked.
        let held: (local: Set<String>, seen: UInt64?)
        do {
            held = try await store.read { db in
                let local = Set(try String.fetchAll(db, sql: "SELECT account_id FROM block"))
                let seen = try db.engineValue("blocks.restores").flatMap { UInt64(String(decoding: $0, as: UTF8.self)) }
                return (local, seen)
            }
        } catch {
            Self.logFailure("messages.syncBlocksRead", error)
            // A late failure of a session that ended owes the new one nothing.
            if self.token == token { retryBlocksSyncLater() }
            return .failed
        }
        let local = held.local, seen = held.seen
        let restored = answer.restores.map { now in seen.map { now > $0 } ?? (now > 0) } ?? true
        var pushed = Set<String>()
        if restored {
            for account in local.subtracting(server) {
                // An unblock made meanwhile is never put back from this older snapshot.
                guard blocksSettled(since: changes) else { return .again }
                do {
                    try await api.run("PUT", "/v1/blocks/\(account)", token: token)
                    pushed.insert(account)
                } catch {
                    handleSessionError(error, token: token)
                    // Kept here: the next read of the list tries again.
                    if error.isUnknownOutcome {
                        if self.token == token { blocksSyncOwed = true }
                        return .failed
                    }
                }
            }
        }
        let now = nowMs
        let gone = restored ? [] : local.subtracting(server)
        let missing = server.subtracting(local)
        let sortedMissing = missing.sorted()
        var preparedCuts: [String: PreparedBlockCut] = [:]
        if !sortedMissing.isEmpty {
            for account in sortedMissing {
                if let prepared = await prepareBlockCut(for: account) {
                    preparedCuts[account] = prepared
                }
            }
        }
        let preparedCutsSnapshot = preparedCuts
        let sampledNow = sampledServerNowMs
        guard blocksSettled(since: changes), self.token == token, let activeStore = self.store else { return .again }
        // Not stored: the list is read again after a rest, so a block made on another phone is
        // never left out here.
        guard let appliedCutLcs = await activeStore.attempt("messages.syncBlocks", { db -> [String: Int64] in
            var applied: [String: Int64] = [:]
            for account in sortedMissing {
                try db.execute(sql: "INSERT OR IGNORE INTO block (account_id, blocked_at) VALUES (?, ?)", arguments: [account, Int64(now)])
                try Self.dropOwedAccepts(of: account, in: db)
                if let prepared = preparedCutsSnapshot[account] {
                    applied[account] = try Self.applyBlockCutInTransaction(
                        accountTag: prepared.accountTag,
                        senderAccountID: account,
                        preallocatedCutLc: prepared.cutLc,
                        nowMs: now,
                        sampledNowMs: sampledNow,
                        in: db
                    )
                }
            }
            for account in gone { try db.execute(sql: "DELETE FROM block WHERE account_id = ?", arguments: [account]) }
            if let restores = answer.restores { try db.setEngineValue("blocks.restores", Data(String(restores).utf8)) }
            return applied
        }) else {
            if self.token == token { retryBlocksSyncLater() }
            return .failed
        }
        for account in sortedMissing {
            if let prepared = preparedCutsSnapshot[account], let cutLc = appliedCutLcs[account] {
                finishBlockCutJournalSync(accountTag: prepared.accountTag, cutLc: cutLc)
            }
        }
        if self.token == token { blocksSyncOwed = false }
        for account in missing.compactMap(ID16.init(uuidString:)) { await typingEnded(byBlocked: account) }
        if !missing.isEmpty || !gone.isEmpty || !pushed.isEmpty { await publishAll() }
        if !missing.isEmpty {
            for account in sortedMissing {
                if let prepared = preparedCutsSnapshot[account], let cutLc = appliedCutLcs[account] {
                    await appendJournalBlockCutIfNeeded(
                        accountTag: prepared.accountTag,
                        senderAccountID: account,
                        cutLc: cutLc,
                        nowMs: now
                    )
                }
            }
            notifyCountdownBlock()
        } else if !gone.isEmpty {
            notifyCountdownDrained()
        }
        return .done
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

    /// The Live Activities push-to-start token (nil: Live Activities off): sent with the push
    /// token, now if that is known (countdowns tier B, chat-timer-plan §14 S16).
    func registerActivityToken(_ token: Data?) async {
        let new: Wire.PushRegistration.ActivityToken = token.map { .set(Hex.encode($0)) } ?? .clear
        guard new != activityToken else { return }
        activityToken = new
        if let pushToken { await registerPushToken(pushToken.token, sandbox: pushToken.sandbox) }
    }

    /// Resolves the `(activity_token, activity_tag)` pair for `PUT /v1/devices/me/push` (plan §5.3,
    /// §13.3; lead ruling 2026-12-13):
    /// - `activityToken == nil` sends neither field (leaves stored server values untouched).
    /// - `activityToken == .clear` sends `.clear` for both.
    /// - `activityToken == .set` computes the per-install `accountTag` using `CountdownAccountTag`
    ///   (creating `.countdownTagKey` when `ensureSecret` is true, or reading only when false). If
    ///   the secret cannot be read or is not 32 bytes, fails closed by sending neither field
    ///   (`(nil, nil)` — never `.clear`, never crashes) so stored server values stay untouched.
    ///
    /// Step D's card start and reminder IDs must use `CountdownAccountTag`'s same SecretStore
    /// helpers and fail closed the same way (start no card, arm no reminder).
    func resolvedActivityRegistration(ensureSecret: Bool) -> (
        token: Wire.PushRegistration.ActivityToken?,
        tag: Wire.PushRegistration.ActivityToken?,
        failedClosed: Bool
    ) {
        switch activityToken {
        case nil:
            return (nil, nil, false)
        case .clear:
            return (.clear, .clear, false)
        case .set(let hex):
            guard let account = own?.account ?? session.flatMap({ ID16(uuidString: $0.accountID) }) else {
                return (nil, nil, true)
            }
            let tag = ensureSecret
                ? CountdownAccountTag.make(account: account, ensuringIn: config.secrets)
                : CountdownAccountTag.make(account: account, readingFrom: config.secrets)
            guard let tag else { return (nil, nil, true) }
            return (.set(hex), .set(tag), false)
        }
    }

    func registerPushToken(_ pushToken: Data, sandbox: Bool) async {
        self.pushToken = (pushToken, sandbox)
        guard session?.enrolled == true, let token else { return }
        // The push secret keys the conversation references in push payloads (protocol §4).
        guard let secret = try? PushSecret.ensure(in: config.secrets) else { return }
        // One registration at a time; one asked for meanwhile follows with the newest values,
        // so an older answer never lands after a newer one (Neon review C #2).
        if pushRegistering {
            pushRegisterAgain = true
            return
        }
        pushRegistering = true
        defer {
            pushRegistering = false
            if pushRegisterAgain, let latest = self.pushToken {
                pushRegisterAgain = false
                Task { await self.registerPushToken(latest.token, sandbox: latest.sandbox) }
            }
        }
        let activity = resolvedActivityRegistration(ensureSecret: true)
        let key = activity.failedClosed ? nil : pushKey(pushToken, sandbox: sandbox, activityToken: activity.token, activityTag: activity.tag)
        do {
            try await api.run(
                "PUT", "/v1/devices/me/push", token: token,
                body: Wire.PushRegistration(
                    token: Hex.encode(pushToken), environment: sandbox ? .sandbox : .production, pushSecret: secret, filtering: false,
                    activityToken: activity.token, activityTag: activity.tag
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
        // Ready by Start Fresh: this phone scans codes at once, as after any enrollment (a
        // second phone signing in meanwhile is not told to update this one).
        await reportJoinCapable()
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

    /// Sign Out. Nothing waits on the network: the session token is kept as a pending sign-out
    /// first, then this device's Messages data goes at once, online or not. The server is told
    /// after, in the background and in order: this device out of the account's list when it holds
    /// the account key and is not the last one (so no dead entry stays, review M12), then the push
    /// token off (no more notifications here), then the session ended. Until the server confirms,
    /// the token stays alone and the same steps run again at each start (M15). A crash at any
    /// point loses nothing: a token kept as pending with its session still on the phone finishes
    /// the erase at the next start (review, account minors).
    ///
    /// Before the token is kept, what this phone changed that the account does not have yet goes
    /// up (settings, history records and forgets, a saved name), for at most
    /// `messagesSignOutFlushWait`, so the erase never hangs on the network (sync minors). What
    /// did not go is kept, sealed, beside the pending sign-out and sent with its session first;
    /// while it waits, the device stays in the list (its removal would end that session).
    func signOut() async throws {
        await boot()
        let held = token
        let epoch = sessionEpoch
        // A key a scan brought leaves the Keychain with Sign Out, not after it (§7.3: the phone
        // may be borrowed, and put away the moment it says signed out). What still needs it (the
        // settings, sealed under it as they go; the removal from the list, signed with it) gets a
        // copy in memory, for this launch only: quit before it went, and it is dropped with the
        // key. What is sealed already waits on disk with the sign-out, as any phone's.
        let joinedKey = holdsJoinedKey() ? session.flatMap { ID16(uuidString: $0.accountID) }.flatMap(ownAccountKey) : nil
        var leftovers: SignOutLeftovers?
        if held != nil {
            await flushBeforeSignOut()
            leftovers = await accountDataLeftovers()
        }
        // Reconcile armed countdown records against what rang while Plain was away while the
        // account store is still open, BEFORE destructive lifecycle steps remove it (L2 r1 #5).
        await reconcileCountdownsBeforeSignOut()
        // The epoch check, removal capture, planning, and erase all run atomically inside the
        // lifecycle gate so a sign-in overtaking Sign Out never has its new session erased
        // (review rx-adv9, round 25 blocking 1).
        let heldID = held.flatMap(Base64URL.decode).flatMap(AccountLifecycle.tokenID(of:))
        let signOutLeftovers = heldID.flatMap { id in
            leftovers.map { LifecycleSignOutLeftovers(id: id, leftovers: $0, joinedKey: joinedKey) }
        }
        let driver = LifecycleDriver(
            engine: self,
            signOutLeftovers: signOutLeftovers,
            expectedEpoch: epoch,
            signOutJoinedKey: leftovers == nil ? joinedKey : nil,
            captureDeviceRemoval: leftovers == nil
        )
        do {
            try await MessagesEngine.$batchEpoch.withValue(nil) {
                try await AccountLifecycle.run(.signOut, on: driver)
            }
        } catch let error as MessagesError {
            throw error
        } catch let error as CountdownAccountEffectsStore.PersistenceError {
            throw error
        } catch let error as CountdownIntakeJournal.Failure {
            throw error
        } catch is AccountLifecycle.StaleError {
            throw MessagesError.server(code: "superseded")
        } catch {
            throw MessagesError.server(code: "keychain")
        }
        // Propagate durable countdown sign-out intent write failures while leaving `.keepPending`
        // recovery work queued on disk/Keychain and before removing store files or secrets (L2 r1 #5).
        if let eraseError = driver.eraseError() {
            throw eraseError
        }
        let removal = driver.capturedDeviceRemoval()
        var joined: JoinedLeftovers?
        if let joinedKey, let unsaved = driver.signOutUnsaved(), let held {
            joined = JoinedLeftovers(left: unsaved, token: held, key: joinedKey)
        }
        leavingTask = MessagesEngine.$batchEpoch.withValue(nil) {
            Task { await self.retryPendingSignOut(removing: removal, sending: joined) }
        }
        await waitForCountdownSignOut()
    }

    /// A joined key's settings left over, sent once by the Sign Out that made them with the copy of
    /// the key it holds in memory (`signOut`), before its sign-out completes.
    struct JoinedLeftovers: Sendable {
        let left: SignOutLeftovers
        let token: String
        let key: AccountKey
    }

    /// What removing this device from the list at Sign Out needs, read before the erase: the
    /// session, the account and this device. Nil when this device is not enrolled.
    func deviceRemoval(key: AccountKey? = nil) -> DeviceRemoval? {
        guard let token, session?.enrolled == true, let own else { return nil }
        return DeviceRemoval(token: token, account: own.account, device: own.device, key: key)
    }

    struct DeviceRemoval: Sendable {
        let token: String
        let account: ID16
        let device: ID16
        /// A joined key's copy in memory (the Keychain's went with the erase).
        var key: AccountKey?
    }

    /// Keeps a session token as a pending sign-out: Keychain item first (throws if it cannot be
    /// written), then its id in `signouts.json` (a failed list write leaves a durable orphan item
    /// that the next `.retryPending` or `.start` lists). Returns true when both succeeded.
    @discardableResult
    private func keepPendingSignOut(_ raw: Data, id: ID16) throws -> Bool {
        try config.secrets.write(.signOutToken(id), raw)
        do {
            var ids = try readPendingSignOutIDs()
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
        let flush = Task {
            if !(await self.pendingSettings()).isEmpty { await self.syncSettings() }
            await self.flushHistory()
            if await self.session?.profilePending == .saved { await self.syncProfile(force: true) }
        }
        var deadline: Task<Void, Never>?
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let first = FirstToEnd(done)
            Task { await flush.value; first.end() }
            deadline = Task {
                try? await Task.sleep(for: .seconds(FixedChoices.messagesSignOutFlushWait))
                first.end()
            }
        }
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
        /// The account key they were made under (its public key): every write of them uses that
        /// key alone, and only while it is still the account's. Nil in older builds' files.
        var accountKey: Data?
        /// The version of the account's list this phone last trusted under that key. A list signed
        /// by another key shows the key replaced only when it is newer: an older one is a replay
        /// (review adv14). Nil in files from before it was kept.
        var listVersion: UInt64?

        struct SealedRecord: Codable, Sendable, Equatable {
            var id: Data
            var blob: Data
        }

        var isEmpty: Bool { settings.isEmpty && records.isEmpty && forget.isEmpty && profile == nil }
    }

    /// The leftovers of this phone's account data, sealed; nil when everything went up.
    func accountDataLeftovers() async -> SignOutLeftovers? {
        guard let store, let own, let keys = accountDataKeys(), let key = ownAccountKey(own.account) else { return nil }
        var left = SignOutLeftovers(account: own.account.uuidString)
        left.accountKey = key.publicKey.raw
        left.listVersion = trust[own.account]?.head.list.version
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

    func saveLeftovers(_ left: SignOutLeftovers?, id: ID16) {
        let data = left.flatMap { $0.isEmpty ? nil : try? JSONEncoder().encode($0) }
        guard let url = leftoversURL(id), let directory = config.directory else {
            memoryLeftovers[id.hex] = data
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

    func loadLeftovers(_ id: ID16) -> SignOutLeftovers? {
        let data = leftoversURL(id).flatMap { try? Data(contentsOf: $0) } ?? memoryLeftovers[id.hex]
        return data.flatMap { try? JSONDecoder().decode(SignOutLeftovers.self, from: $0) }
    }

    /// Sends a sign-out's leftovers with its token, forgets first. True when nothing is left to
    /// try (sent, or refused for good); false when an answer was missing, with what went taken
    /// off `left`.
    func flushLeftovers(_ left: inout SignOutLeftovers, token: String, key held: AccountKey? = nil) async -> Bool {
        guard let account = ID16(uuidString: left.account) else { return true }
        // Only a final refusal lets anything go: a 4xx other than a timeout (408), an update this
        // build needs (426) or a rate limit (429). No answer, a 5xx, or an answer that could not
        // be read or sent (status 0) is no verdict, and everything waits for the next try
        // (reviews final20, final24: one error class at a time had dropped the records).
        func later(_ error: APIError) -> Bool {
            guard let status = error.status, (400..<500).contains(status) else { return true }
            return status == 408 || status == 426 || status == 429
        }
        // The key they were made under, and no other: with the pin gone, a guess among the keys
        // iCloud Keychain holds could be a retired one.
        let key: AccountKey?
        if let held {
            key = held
        } else if let made = left.accountKey.flatMap(Bytes32.init) {
            // Gone from this phone: the account replaced it, or it was a key a scan brought,
            // which left with Sign Out. What is sealed already may still go (below).
            do { key = try accountKeyMatching(made, account: account) } catch { return false } // locked: the next try
        } else {
            guard let own = ownAccountKey(account) else { return true }
            key = own
        }
        guard let made = key?.publicKey ?? left.accountKey.flatMap(Bytes32.init) else { return true }
        // Settings are sealed as they go: without the key they cannot be.
        if key == nil {
            left.settings = []
            left.settingsKnown = nil
        }
        // Settings and the profile are written over the account's: only while this key is still
        // the account's. Under a key replaced since, they would hide the newer key's record from
        // every device that holds it; they go instead. The records and forgets need no such
        // check: sealed under this key, a device under another skips them (`.otherKey`), so they
        // go whatever the list says. No list the server shows can make this phone drop them
        // (reviews adv14, adv19: a replayed or a made-up list).
        if key != nil, !left.settings.isEmpty || left.profile != nil {
            do {
                let answer: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
                let head = try? answer.list?.parsed()
                // A list signed by another key, older than the one this phone last trusted under
                // this key, is a replay: it proves nothing, so everything waits for the next try
                // (review adv14). Files from before the version was kept compare nothing.
                if let head, head.isSignedByOwnKey, head.list.accountID == account, head.list.accountKey != made,
                   let seen = left.listVersion, head.list.version <= seen
                {
                    return false
                }
                if head.map({ !$0.isSignedByOwnKey || $0.list.accountID != account || $0.list.accountKey != made }) ?? true {
                    left.settings = []
                    left.settingsKnown = nil
                    left.profile = nil
                }
            } catch {
                if later(error) { return false }
                left.settings = []
                left.settingsKnown = nil
                left.profile = nil
            }
        }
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
        if !left.settings.isEmpty, let key {
            let keys = AccountData.Keys(key, account: account)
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

    /// Reads the pending sign-out list, throwing on I/O errors so an unreadable `signouts.json` is
    /// never treated as empty (malformed JSON reads as empty and is reconciled from durable
    /// `.signOutToken` items).
    func readPendingSignOutIDs() throws -> [ID16] {
        guard let directory = config.directory else { return memorySignOuts.compactMap { Hex.decode($0).flatMap(ID16.init) } }
        return try PendingSignOuts.readChecked(in: directory)
    }

    /// The sign-outs not confirmed yet; their tokens are Keychain items (`PendingSignOuts`).
    func pendingSignOutIDs() -> [ID16] {
        (try? readPendingSignOutIDs()) ?? []
    }

    private func savePendingSignOutIDs(_ ids: [ID16]) throws {
        if pendingSignOutsWriteFails { throw CocoaError(.fileWriteUnknown) }
        guard let directory = config.directory else {
            memorySignOuts = ids.map(\.hex)
            return
        }
        try PendingSignOuts.write(ids, in: directory)
    }

    /// The push token off, then the session ended. Confirmed only when the server answered 2xx or
    /// 401 (`session_invalid`). Anything else waits for the next try: no answer, a limit, a server
    /// error, and a 426 too, which a later build of Plain retries.
    private func finishSignOut(token: String) async -> SignOutOutcome {
        do {
            try await api.run("DELETE", "/v1/devices/me/push", token: token)
        } catch {
            if error.status == 401 { return .answered(Self.word(error, bare: .no)) }
            // An unbound session has no device to unregister (403): on to the sign-out.
            guard error.status == 403 || error.status == 404 else { return .waiting }
        }
        do {
            try await api.run("POST", "/v1/auth/sign-out", token: token, body: MessagesAPI.Empty())
            return .signedOut
        } catch {
            return error.status == 401 ? .answered(Self.word(error, bare: .no)) : .waiting
        }
    }

    /// How a sign-out ended.
    enum SignOutOutcome {
        /// Not confirmed: it waits for the next try.
        case waiting
        /// The server signed it out (2xx). It says nothing of why a session already gone went (a
        /// Start Fresh a moment before): the token goes to the vault to ask about.
        case signedOut
        /// The server said the session had ended, with its verdict for the vault.
        case answered(ResetProofVault.Word)
    }

    /// Sign-outs the server has not confirmed: each tried again; only a confirmed one is dropped.
    /// Passes run one after another. `removal` (a Sign Out just now) takes this device out of the
    /// list before its session ends.
    func retryPendingSignOut(
        removing removal: DeviceRemoval? = nil, sending joined: JoinedLeftovers? = nil
    ) async {
        while let running = signOutTask {
            await running.value
            if signOutTask == running { signOutTask = nil }
        }
        let task = MessagesEngine.$batchEpoch.withValue(nil) {
            Task {
                if let removal { await self.removeOwnDevice(removal) }
                if let joined {
                    var left = joined.left
                    _ = await self.flushLeftovers(&left, token: joined.token, key: joined.key)
                }
                await self.signOutPendingTokens()
            }
        }
        signOutTask = task
        await task.value
        if signOutTask == task { signOutTask = nil }
    }

    private func signOutPendingTokens() async {
        // A Start Fresh of a signed-out session still on its way finishes first: its answer
        // decides what is unresolved.
        let unresolved = accountsWaitingForSignOut().contains { (try? config.secrets.read(.pendingAccountKey($0))).flatMap { $0 } != nil }
        while unresolved, let running = enrollTask {
            _ = try? await running.value
            if enrollTask == running { break }
        }
        try? await runLifecycle(.retryPending)
        forgetLocalKeyAfterSignOut()
    }

    /// Removes this device from the account's list before signing out, when it can: it holds the
    /// account key and is not the only device (a list is never empty). Best effort: offline,
    /// the entry stays and the account's next enrollment drops it as signed out.
    private func removeOwnDevice(_ removal: DeviceRemoval) async {
        do {
            let answer: Wire.DevicesResponse = try await api.call(
                "GET", "/v1/accounts/\(removal.account.uuidString)/devices", token: removal.token
            )
            guard let fetched = try answer.list?.parsed(),
                  let key = try removal.key.flatMap({ $0.publicKey == fetched.list.accountKey ? $0 : nil })
                    ?? accountKeyMatching(fetched.list.accountKey, account: removal.account)
            else { return }
            guard let head = Optional(fetched), head.list.accountKey == key.publicKey, head.isSignedByOwnKey,
                  head.list.device(removal.device) != nil, head.list.devices.count > 1
            else { return }
            let list = try DeviceListBuilder.next(after: head, removing: [removal.device], nowMs: nowMs)
            let signed = try SignedDeviceList(signing: list, with: key)
            try await api.run("PUT", "/v1/account/devices", token: removal.token, body: Wire.ListRequest(list: Wire.SignedList(signed)))
        } catch {
            Self.logFailure("messages.signOutDeviceRemoval", error)
        }
    }

    // MARK: Ended tokens: "Sign in again" after a deletion (review N15) and reset proofs (auth §7.8)

    /// The sweep (`ResetProofVault.sweep`, reset-extra-inventory.md): every place a build kept a
    /// session's token, into the vault before a step may destroy one. `ending`: the session's own
    /// token goes too (signing in again, Sign Out); otherwise a live session's stays out (it has
    /// not ended, and would be asked about at every start). The token this engine holds in memory
    /// is the session item's: one it could not write there was never adopted.
    func sweepTokens(ending: Bool = false) throws {
        let live = !ending && session.map { !$0.invalid } == true
        let session = session
        let item = try? config.secrets.read(.session)
        try vault.sweep(holder: { Self.holder(for: $0, session: session, item: item) }, liveSession: live, nowMs: nowMs)
    }

    /// At each start: owed clean-up from durable state, pending sign-outs, and status checks for
    /// the ended tokens in the vault and the "Sign in again" check credential (review N15, auth §7.8).
    func checkEndedAccount() async {
        try? await runLifecycle(.start, eraseNotice: .accountDeleted)
    }

    func deleteAccount() async throws {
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
            if endNotice == .accountDeleted { return }
            // Only the server's yes deletes the account key: an ended session proves nothing.
            throw surfaced(error)
        }
        await reconcileCountdownsBeforeSignOut()
        do {
            try await runLifecycle(.deleteAccount)
        } catch let error as CountdownAccountEffectsStore.PersistenceError {
            throw error
        } catch let error as CountdownIntakeJournal.Failure {
            throw error
        } catch {
            throw surfaced(error)
        }
        endNotice = nil
        emit(.sessionEnd(nil))
        await waitForCountdownSignOut()
    }

    /// Removes Messages from this device: the loops, the store and its files, the session and
    /// the device's Keychain items. The account key stays unless the account itself is deleted
    /// (protocol §4 rule 4: deleting a synchronizable item deletes it on every device).
    /// `notice` is the line the signed-out Passport shows (an account deleted elsewhere).
    @discardableResult
    func eraseLocal(deleteAccountKey: Bool, notice: MessagesSessionEnd? = nil) async -> Bool {
        await withLifecycleGateSync {
            self.eraseLocalNow(deleteAccountKey: deleteAccountKey, notice: notice)
        }
    }

    /// The checkpoint a scan brought with `key`, if this session has one for it. A session
    /// from before the key was kept with it holds it for the joined copy's key.
    func joinCheckpoint(for key: Bytes32) -> DeviceJoin.Checkpoint? {
        guard let session, let version = session.joinCheckpointVersion,
              let hash = session.joinCheckpointHash.flatMap(Hex.decode).flatMap(Bytes32.init)
        else { return nil }
        let owner: Bytes32? = if let hex = session.joinCheckpointKey {
            Hex.decode(hex).flatMap(Bytes32.init)
        } else if let account = ID16(uuidString: session.accountID),
                  let local = try? config.secrets.localAccountKey(account), local.provenance == .joined {
            local.key.publicKey
        } else {
            nil
        }
        guard owner == key else { return nil }
        return .init(version: version, listHash: hash)
    }

    /// The one check before `key` signs a list on `head` at enrollment, wherever the key came
    /// from (a scan, iCloud Keychain, a wait for it): a head signed by a key a scan brought must
    /// be the list sealed with it or chain from it, so a server replaying an older list, or one
    /// it made up, is refused (protocol §6A step 4). True: no checkpoint, or it holds. False:
    /// it fails and this phone's copy was all there was: setup asks again (a scan, or Start
    /// Fresh), and the copy stays, since a replay proves nothing against a key the scan brought
    /// sealed: a later look at the real list sets the phone up with it, with no new scan. Throws
    /// when iCloud Keychain holds the key too: the server is refused and tried again later. The
    /// checkpoint stays either way.
    private func headPassesJoinCheckpoint(
        _ head: SignedDeviceList, key: AccountKey, account: ID16, token: String, epoch: Int
    ) async throws -> Bool {
        guard let checkpoint = joinCheckpoint(for: key.publicKey) else { return true }
        do {
            guard head.isSignedByOwnKey else { throw JoinRefusal.failed }
            try await verifyJoinCheckpoint(account: account, key: key.publicKey, checkpoint: checkpoint, token: token, head: head)
            try stillCurrent(epoch, token)
            return true
        } catch is JoinRefusal {
            try stillCurrent(epoch, token)
            if (try? config.secrets.accountKey(account, signing: key.publicKey)) != nil {
                throw MessagesError.server(code: "join_checkpoint")
            }
            return false
        }
    }

    /// Whether the lists prove `key` retired: the server's history holds a list `key` signed, for
    /// this account, and its head, newer than that list, is signed by another key. An error
    /// answer alone (`bad_signature`) is not signed and proves nothing. Throws when the lists
    /// could not be read: nothing is decided then.
    func accountKeyWasRetired(_ key: Bytes32, account: ID16, token: String) async throws -> Bool {
        let current: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
        guard let head = try current.list?.parsed(), head.isSignedByOwnKey, head.list.accountID == account,
              head.list.accountKey != key
        else { return false }
        var after: UInt64 = 0
        while after < head.list.version {
            let page: Wire.ListHistoryResponse = try await api.call(
                "GET", "/v1/accounts/\(account.uuidString)/devices/history?after=\(after)&limit=100", token: token
            )
            guard !page.lists.isEmpty else { return false }
            for item in page.lists {
                let list = try item.parsed()
                guard list.list.version > after, list.list.version < head.list.version else { return false }
                after = list.list.version
                if list.list.accountKey == key, list.list.accountID == account, list.isSignedByOwnKey { return true }
            }
        }
        return false
    }

    // MARK: Lifecycle planner and executor (`AccountLifecycle`)

    func enterLifecycleGate() async -> Bool {
        if LifecycleGateContext.heldEngines.contains(lifecycleGateID) {
            return false
        }
        if lifecycleGateHeld {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lifecycleGateWaiters.append(continuation)
            }
        } else {
            lifecycleGateHeld = true
        }
        return true
    }

    func leaveLifecycleGate() {
        if !lifecycleGateWaiters.isEmpty {
            let next = lifecycleGateWaiters.removeFirst()
            next.resume()
        } else {
            lifecycleGateHeld = false
        }
    }

    func withThrowingLifecycleGateSync<T>(_ body: () throws -> T) async throws -> T {
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        return try MessagesEngine.$batchEpoch.withValue(nil) {
            try LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                return try body()
            }
        }
    }

    func withLifecycleGateSync<T>(_ body: () -> T) async -> T {
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        return MessagesEngine.$batchEpoch.withValue(nil) {
            LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                return body()
            }
        }
    }

    /// Reads the durable facts `AccountLifecycle.plan` needs in one snapshot, recording any read
    /// failure in `unreadable` rather than treating an unavailable item as absent.
    func lifecycleState() -> AccountLifecycle.State {
        var unreadable: Set<AccountLifecycle.Fact> = []

        let sessionItemID: ID16?
        do {
            sessionItemID = try config.secrets.read(.session).flatMap(AccountLifecycle.tokenID(of:))
        } catch {
            sessionItemID = nil
            unreadable.insert(.sessionItem)
        }

        let storedSession: AccountLifecycle.State.Session? = session.flatMap { s in
            guard let account = ID16(uuidString: s.accountID) else { return nil }
            let fileTokenID = s.tokenID.flatMap(Hex.decode).flatMap(ID16.init)
            let namesItem = !unreadable.contains(.sessionItem) && fileTokenID != nil && sessionItemID == fileTokenID
            return AccountLifecycle.State.Session(
                account: account,
                tokenID: fileTokenID,
                invalid: s.invalid,
                fileNamesSessionItem: namesItem
            )
        }

        let checkID: ID16?
        do {
            checkID = try vault.check().flatMap(AccountLifecycle.tokenID(of:))
        } catch {
            checkID = nil
            unreadable.insert(.check)
        }

        let vaultEntries: [ID16: ResetProofVault.Entry]
        do {
            vaultEntries = try vault.entries()
        } catch {
            vaultEntries = [:]
            unreadable.insert(.vault)
        }

        let pendingList: [ID16]
        do {
            pendingList = try readPendingSignOutIDs()
        } catch {
            pendingList = []
            unreadable.insert(.pendingList)
        }

        let pendingItems: Set<ID16>
        do {
            pendingItems = try Set(config.secrets.signOutTokenIDs())
        } catch {
            pendingItems = []
            unreadable.insert(.pendingItems)
        }

        let pendingDeletes: [ID16: AccountLifecycle.DeletionScope]
        do {
            pendingDeletes = try readPendingDeletes()
        } catch {
            pendingDeletes = [:]
            unreadable.insert(.pendingDeletes)
        }

        return AccountLifecycle.State(
            session: storedSession,
            sessionItemTokenID: sessionItemID,
            checkTokenID: checkID,
            vault: vaultEntries,
            pendingList: pendingList,
            pendingItems: pendingItems,
            liveTokens: liveTokens,
            pendingDeletes: pendingDeletes,
            unreadable: unreadable,
            sessionEpoch: sessionEpoch,
            vaultGeneration: vaultGeneration
        )
    }

    /// Runs `event` through `AccountLifecycle.run` using the shared executor.
    func runLifecycle(
        _ event: AccountLifecycle.Event,
        adoption: LifecycleAdoption? = nil,
        signOutLeftovers: LifecycleSignOutLeftovers? = nil,
        eraseNotice: MessagesSessionEnd? = nil,
        startFreshCheck: (epoch: Int, token: String)? = nil
    ) async throws {
        let driver = LifecycleDriver(
            engine: self,
            adoption: adoption,
            signOutLeftovers: signOutLeftovers,
            eraseNotice: eraseNotice,
            startFreshCheck: startFreshCheck
        )
        try await MessagesEngine.$batchEpoch.withValue(nil) {
            try await AccountLifecycle.run(event, on: driver)
        }
    }

    /// Plans and executes a purely local lifecycle event synchronously with no suspension point
    /// (used by `bootOnce`'s interrupted sign-out, `eraseLocalNow`, and `handleSessionError`).
    @discardableResult
    func runLifecycleSync(
        _ event: AccountLifecycle.Event,
        notice: MessagesSessionEnd? = nil,
        endedTokenRaw: Data? = nil
    ) -> Bool {
        MessagesEngine.$batchEpoch.withValue(nil) {
            let endedToken: (id: ID16, raw: Data)? = endedTokenRaw.flatMap { raw in
                AccountLifecycle.tokenID(of: raw).map { ($0, raw) }
            }
            let driver = LifecycleDriver(engine: self, eraseNotice: notice, endedToken: endedToken)
            do {
                _ = try executeLifecycleLocalPrefixSync(event, driver: driver)
                if driver.eraseError() != nil { return false }
                return true
            } catch {
                let site: StaticString = event == .deleteAccount ? "messages.deleteAccount" : "messages.resetProof"
                Self.logFailure(site, error)
                return false
            }
        }
    }

    private func executeLifecycleLocalPrefixSync(
        _ event: AccountLifecycle.Event,
        driver: LifecycleDriver
    ) throws -> [AccountLifecycle.PlannedStep] {
        if let expectedEpoch = driver.expectedEpoch {
            guard sessionEpoch == expectedEpoch else { throw MessagesError.server(code: "superseded") }
        }
        if driver.captureDeviceRemoval {
            driver.setCapturedDeviceRemoval(deviceRemoval(key: driver.signOutJoinedKey))
        }
        let state = lifecycleState()
        return try AccountLifecycle.executeLocalPrefix(
            state: state,
            event: event,
            perform: { try performLifecycleStep($0, driver: driver) },
            onContinueError: { Self.logFailure(Self.lifecycleLogSite(for: $0), $1) }
        )
    }

    func runLifecycleLocalPrefix(
        for event: AccountLifecycle.Event,
        driver: LifecycleDriver
    ) async throws -> [AccountLifecycle.PlannedStep] {
        try await withThrowingLifecycleGateSync {
            try self.executeLifecycleLocalPrefixSync(event, driver: driver)
        }
    }

    func runLifecycleLocalSteps(
        _ steps: [AccountLifecycle.PlannedStep],
        driver: LifecycleDriver
    ) async throws {
        try await withThrowingLifecycleGateSync {
            try AccountLifecycle.executeSync(
                steps,
                perform: { try self.performLifecycleStep($0, driver: driver) },
                onContinueError: { Self.logFailure(Self.lifecycleLogSite(for: $0), $1) }
            )
        }
    }

    /// Executes one local `AccountLifecycle.Step` on the engine.
    func performLifecycleStep(_ step: AccountLifecycle.Step, driver: LifecycleDriver) throws {
        switch step {
        case .fail(.unreadableState):
            throw MessagesError.server(code: "keychain")

        case .sweep(let ending):
            try sweepTokens(ending: ending)

        case .ensureHeld(let id):
            guard try vault.holds(id: id) else {
                throw SecretStoreError.notKept
            }

        case .deleteInvalidSession(let id, let expectedEpoch, let requireHeld):
            guard sessionEpoch == expectedEpoch, session == nil || session?.invalid == true else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = try config.secrets.read(.session), AccountLifecycle.tokenID(of: raw) == id else { return }
            if requireHeld { try vault.ensureHeld(raw) }
            try config.secrets.delete(.session)

        case .scopePendingDeletes:
            var current = try readPendingDeletes()
            var changed = false
            for account in current.keys where current[account] == .wholeVault {
                current[account] = .accountOnly
                changed = true
            }
            if changed { try savePendingDeletes(current) }

        case .recordPendingDelete(let account, let expectedEpoch):
            guard sessionEpoch == expectedEpoch, session?.accountID == account.uuidString else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            var current = try readPendingDeletes()
            current[account] = .wholeVault
            try savePendingDeletes(current)

        case .checkJoinedKeyNotes(let account):
            if forgetNotedJoinedKeys()?.contains(account) != false {
                throw MessagesError.server(code: "keychain")
            }

        case .writeSession(let account, let tokenID, let expectedEpoch):
            guard sessionEpoch == expectedEpoch else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let adoption = driver.adoption else { return }
            try config.secrets.write(.session, adoption.raw)
            applyAdoptedSession(adoption, accountID: account.uuidString, tokenID: tokenID)

        case .keepCheck(let id, let expectedEpoch):
            guard sessionEpoch == expectedEpoch else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = driver.rawToken(for: id) ?? tokenBytes(for: id) else { return }
            try vault.keepCheck(raw)

        case .releaseCheck(let expectedTokenID, let expectedEpoch):
            guard sessionEpoch == expectedEpoch else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = try vault.check(), AccountLifecycle.tokenID(of: raw) == expectedTokenID else { return }
            try vault.releaseCheck()

        case .dropCheck(let expectedTokenID, let expectedEpoch):
            guard sessionEpoch == expectedEpoch else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = try vault.check(), AccountLifecycle.tokenID(of: raw) == expectedTokenID else { return }
            try vault.dropCheck()

        case .forget(let account, let expectedEpoch):
            guard sessionEpoch == expectedEpoch, let s = session, !s.invalid, s.accountID == account.uuidString else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            // Defer forgetting if an unkept live sign-out's only copy is in another account's
            // vault entry (no `.signOutToken` item yet); the next `.start` keeps it pending first
            // and then finishes `.forget`.
            let pendingItems = try Set(config.secrets.signOutTokenIDs())
            let entries = try vault.entries()
            let hasUnkeptLive = liveTokens.contains { id in
                guard !pendingItems.contains(id), let entry = entries[id] else { return false }
                return entry.account != account && entry.account != ResetProofVault.unknownAccount
            }
            if hasUnkeptLive { throw SecretStoreError.notKept }
            do {
                if try vault.forget(except: account) > 0 { vaultGeneration += 1 }
            } catch {
                vaultGeneration += 1
                throw error
            }

        case .keepPending(let id):
            guard let raw = tokenBytes(for: id) else { throw SecretStoreError.notKept }
            do {
                _ = try keepPendingSignOut(raw, id: id)
                driver.saveSignOutLeftoversIfNeeded(id: id, engine: self)
            } catch {
                liveTokens.insert(id)
                throw error
            }

        case .listOrphan(let id):
            var ids = try readPendingSignOutIDs()
            if !ids.contains(id) {
                ids.append(id)
                try savePendingSignOutIDs(ids)
            }

        case .recordAnswer(let id, let word, let expectedGeneration):
            guard vaultGeneration == expectedGeneration else {
                throw AccountLifecycle.StaleError.vaultGenerationChanged
            }
            guard let raw = driver.rawToken(for: id) ?? tokenBytes(for: id) else { return }
            try vault.record(raw, .answered(word, holder(for: raw)), nowMs: nowMs)

        case .dropPending(let id):
            defer { signingOutIDs.remove(id) }
            var firstError: (any Error)?
            do { try config.secrets.delete(.signOutToken(id)) } catch { firstError = error }
            saveLeftovers(nil, id: id)
            do {
                let remaining = try readPendingSignOutIDs().filter { $0 != id }
                try savePendingSignOutIDs(remaining)
            } catch {
                if firstError == nil { firstError = error }
            }
            liveTokens.remove(id)
            if pendingSignOutIDs().isEmpty { forgetLocalKeyAfterSignOut() }
            if let firstError { throw firstError }

        case .revalidateErase(let expected):
            try revalidateErase(expected, deleteAccountKey: false, checkSessionItem: true)

        case .erase(let deleteAccountKey, let expected, let checkSessionItem):
            do {
                try revalidateErase(expected, deleteAccountKey: deleteAccountKey, checkSessionItem: checkSessionItem)
                // Only an account-deletion erase carries a session-end notice (e.g. `.accountDeleted`);
                // non-deletion erases (interrupted Sign Out, account switch, local erase) never inherit it.
                try performEraseLocal(deleteAccountKey: deleteAccountKey, notice: deleteAccountKey ? driver.eraseNotice : nil)
            } catch {
                driver.recordEraseError(error)
                throw error
            }

        case .deleteEverything(let account, let scope):
            let effectiveScope: AccountLifecycle.DeletionScope =
                (scope == .wholeVault && (session == nil || session?.accountID == account.uuidString))
                ? .wholeVault
                : .accountOnly
            try deleteAccountSecrets(account: account, scope: effectiveScope)
            var remaining = try readPendingDeletes()
            if remaining.removeValue(forKey: account) != nil {
                try savePendingDeletes(remaining)
            }

        case .readStartFreshTokens(let account):
            if let check = driver.startFreshCheck {
                try stillCurrent(check.epoch, check.token)
            }
            let candidates: (proofs: [Data], toAsk: [Data])
            do {
                candidates = try vault.startFreshCandidates(account, nowMs: nowMs)
            } catch {
                throw MessagesError.server(code: "keychain")
            }
            if Set(candidates.proofs).union(candidates.toAsk).count > ResetProofName.sendLimit {
                throw MessagesError.offline
            }
            let read: [Data]
            do {
                read = try vault.startFreshTokens(account, nowMs: nowMs)
            } catch {
                throw MessagesError.server(code: "keychain")
            }
            driver.setStartFreshTokens(read)

        case .askStatus, .signOutOnServer:
            break
        }
    }

    private func revalidateErase(
        _ expected: AccountLifecycle.EraseExpectation,
        deleteAccountKey: Bool,
        checkSessionItem: Bool = true
    ) throws {
        guard sessionEpoch == expected.sessionEpoch else {
            throw AccountLifecycle.StaleError.sessionChanged
        }
        let currentAccount = session.flatMap { ID16(uuidString: $0.accountID) }
        let currentFileTokenID = session?.tokenID.flatMap(Hex.decode).flatMap(ID16.init)
        guard currentAccount == expected.account, currentFileTokenID == expected.sessionFileTokenID else {
            throw AccountLifecycle.StaleError.sessionChanged
        }
        guard checkSessionItem else { return }
        if deleteAccountKey {
            if let currentItemID = (try? config.secrets.read(.session)).flatMap({ $0 }).flatMap(AccountLifecycle.tokenID(of:)) {
                if currentItemID != expected.sessionItemTokenID
                    && (expected.sessionFileTokenID == nil || currentItemID != expected.sessionFileTokenID)
                {
                    throw AccountLifecycle.StaleError.sessionChanged
                }
            }
        } else {
            let currentItemID = try config.secrets.read(.session).flatMap(AccountLifecycle.tokenID(of:))
            if let currentItemID, currentItemID != expected.sessionItemTokenID {
                throw AccountLifecycle.StaleError.sessionChanged
            }
        }
    }

    func beginStatusCheck(ids: [ID16], driver: LifecycleDriver) async -> AccountLifecycle.StatusContext {
        await withLifecycleGateSync {
            var tokens: [ID16: Data] = [:]
            for raw in (try? self.vault.toCheck(nowMs: self.nowMs)) ?? [] {
                if let id = AccountLifecycle.tokenID(of: raw) { tokens[id] = raw }
            }
            let check = self.session?.invalid == true ? (try? self.vault.check()).flatMap { $0 } : nil
            if let check, let id = AccountLifecycle.tokenID(of: check) {
                tokens[id] = check
            }
            for id in ids where tokens[id] == nil {
                if let raw = self.tokenBytes(for: id) { tokens[id] = raw }
            }
            let snapshot = LifecycleStatusSnapshot(
                tokens: tokens,
                generation: self.vaultGeneration,
                epoch: self.sessionEpoch,
                account: self.session?.accountID,
                check: check
            )
            driver.setStatusSnapshot(snapshot)
            return AccountLifecycle.StatusContext(generation: snapshot.generation, epoch: snapshot.epoch)
        }
    }

    func fetchStatus(
        of id: ID16,
        context: AccountLifecycle.StatusContext,
        driver: LifecycleDriver
    ) async -> AccountLifecycle.StatusReply? {
        guard vaultGeneration == context.generation, let raw = driver.statusSnapshot().tokens[id] else { return nil }
        let encoded = Base64URL.encode(raw)
        do {
            let _: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: encoded)
            return .live
        } catch {
            guard error.code == "session_invalid" else { return nil }
            let word = Self.word(error, bare: .no)
            let reason = Self.endReason(error)
            return .sessionInvalid(
                accountDeleted: reason == .accountDeleted,
                bareNo: reason == nil && word == .no,
                word: word
            )
        }
    }

    func finishStatusCheck(
        id: ID16,
        reply: AccountLifecycle.StatusReply,
        context: AccountLifecycle.StatusContext,
        driver: LifecycleDriver
    ) async -> Bool {
        await withLifecycleGateSync {
            guard self.vaultGeneration == context.generation else { return false }
            let snapshot = driver.statusSnapshot()
            guard let raw = snapshot.tokens[id] else { return false }
            let isActiveCheck = raw == snapshot.check
                && self.sessionEpoch == context.epoch
                && self.session?.accountID == snapshot.account
                && self.session?.invalid == true
                && (try? self.vault.check()).flatMap({ $0 }) == snapshot.check
            let word = AccountLifecycle.resolveStatusWord(from: reply, isActiveCheck: isActiveCheck)
            let state = self.lifecycleState()
            return AccountLifecycle.runAnsweredSync(
                id: id,
                word: word,
                state: state,
                noteLiveToken: { self.liveTokens.insert($0) },
                clearLiveToken: { self.liveTokens.remove($0) },
                perform: { try self.performLifecycleStep($0, driver: driver) },
                onContinueError: { Self.logFailure(Self.lifecycleLogSite(for: $0), $1) }
            )
        }
    }

    func prepareSignOutOnServer(_ id: ID16, driver: LifecycleDriver) async throws -> AccountLifecycle.SignOutTicket? {
        try await withThrowingLifecycleGateSync {
            guard !self.signingOutIDs.contains(id) else { return nil }
            let raw = try self.config.secrets.read(.signOutToken(id))
            if raw == nil {
                guard try self.readPendingSignOutIDs().contains(id) else { return nil }
            }
            self.signingOutIDs.insert(id)
            if let raw { driver.setSignOutRaw(raw, for: id) }
            return AccountLifecycle.SignOutTicket(id: id, generation: self.vaultGeneration)
        }
    }

    func performSignOutOnServer(
        _ ticket: AccountLifecycle.SignOutTicket,
        driver: LifecycleDriver
    ) async -> AccountLifecycle.SignOutConfirmation? {
        guard let raw = driver.signOutRaw(for: ticket.id) else {
            return AccountLifecycle.SignOutConfirmation(word: nil)
        }
        let encoded = Base64URL.encode(raw)
        if !(await settleUnresolvedKeys(token: encoded)) {
            return nil
        }
        if var left = loadLeftovers(ticket.id) {
            let sent = await flushLeftovers(&left, token: encoded)
            saveLeftovers(sent ? nil : left, id: ticket.id)
            guard sent else { return nil }
        }
        switch await finishSignOut(token: encoded) {
        case .waiting:
            return nil
        case .signedOut:
            return AccountLifecycle.SignOutConfirmation(word: .cannotSay)
        case .answered(let word):
            return AccountLifecycle.SignOutConfirmation(word: word)
        }
    }

    func finishSignOutOnServer(
        ticket: AccountLifecycle.SignOutTicket,
        confirmation: AccountLifecycle.SignOutConfirmation?,
        driver: LifecycleDriver
    ) async {
        await withLifecycleGateSync {
            guard let confirmation else {
                self.signingOutIDs.remove(ticket.id)
                return
            }
            let effectiveWord = self.vaultGeneration == ticket.generation ? confirmation.word : nil
            let state = self.lifecycleState()
            AccountLifecycle.runSignOutConfirmedSync(
                id: ticket.id,
                word: effectiveWord,
                state: state,
                clearLiveToken: { self.liveTokens.remove($0) },
                cancelSignOutInFlight: { self.signingOutIDs.remove($0) },
                perform: { try self.performLifecycleStep($0, driver: driver) },
                onContinueError: { Self.logFailure(Self.lifecycleLogSite(for: $0), $1) }
            )
        }
    }

    private func tokenBytes(for id: ID16) -> Data? {
        if let token, let raw = Base64URL.decode(token), AccountLifecycle.tokenID(of: raw) == id { return raw }
        if let raw = (try? config.secrets.read(.session)).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        if let raw = (try? vault.token(withID: id)).flatMap({ $0 }) { return raw }
        if let raw = (try? config.secrets.read(.signOutToken(id))).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        return nil
    }

    private struct PendingDeleteRecord: Codable, Equatable, Sendable {
        var account: String
        var wholeVault: Bool
    }

    private var pendingDeletesURL: URL? { config.directory?.appending(path: "pending-deletes.json") }

    func readPendingDeletes() throws -> [ID16: AccountLifecycle.DeletionScope] {
        guard let url = pendingDeletesURL else { return memoryPendingDeletes }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
        if let records = try? JSONDecoder().decode([PendingDeleteRecord].self, from: data) {
            var out: [ID16: AccountLifecycle.DeletionScope] = [:]
            for record in records {
                if let id = Hex.decode(record.account).flatMap(ID16.init) {
                    out[id] = record.wholeVault ? .wholeVault : .accountOnly
                }
            }
            return out
        }
        let legacy = try JSONDecoder().decode([String].self, from: data)
        var out: [ID16: AccountLifecycle.DeletionScope] = [:]
        for hex in legacy {
            if let id = Hex.decode(hex).flatMap(ID16.init) {
                out[id] = .wholeVault
            }
        }
        return out
    }

    private func savePendingDeletes(_ deletes: [ID16: AccountLifecycle.DeletionScope]) throws {
        guard let url = pendingDeletesURL, let directory = config.directory else {
            memoryPendingDeletes = deletes
            return
        }
        if deletes.isEmpty {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            }
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let records = deletes.keys.sorted().map { account in
            PendingDeleteRecord(account: account.hex, wholeVault: deletes[account] == .wholeVault)
        }
        try JSONEncoder().encode(records).write(to: url, options: [.atomic])
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path
        )
        #endif
    }

    /// Deletes Keychain items for a deleted account according to `scope`. Attempts every deletion
    /// and rethrows the first error so an incomplete deletion remains owed in `pendingDeletes`.
    private func deleteAccountSecrets(account: ID16, scope: AccountLifecycle.DeletionScope) throws {
        var firstError: (any Error)?
        func attempt(_ body: () throws -> Void) {
            do { try body() } catch { if firstError == nil { firstError = error } }
        }
        switch scope {
        case .wholeVault:
            vaultGeneration += 1
            attempt { try config.secrets.deleteEverything(account: account, wholeVault: true) }
            attempt { try vault.dropCheck() }
        case .accountOnly:
            attempt { try config.secrets.deleteEverything(account: account, wholeVault: false) }
        }
        if let firstError { throw firstError }
    }

    nonisolated static func lifecycleLogSite(for step: AccountLifecycle.Step) -> StaticString {
        switch step {
        case .keepPending, .listOrphan, .signOutOnServer, .dropPending:
            "messages.pendingSignOut"
        case .recordPendingDelete, .scopePendingDeletes, .deleteEverything:
            "messages.deleteAccount"
        case .keepCheck:
            "messages.endedSession"
        default:
            "messages.resetProof"
        }
    }

    /// `eraseLocal` without a suspension point, routed through the lifecycle planner.
    @discardableResult
    func eraseLocalNow(deleteAccountKey: Bool, notice: MessagesSessionEnd? = nil) -> Bool {
        runLifecycleSync(deleteAccountKey ? .deleteAccount : .endLocal, notice: notice)
    }

    /// Reconciles armed countdown records against what rang while Plain was away while the store
    /// is still open, before destructive lifecycle steps remove it (L2 r1 #5).
    private func reconcileCountdownsBeforeSignOut() async {
        guard let runner = countdownEffectsRunner,
              let account = session.flatMap({ ID16(uuidString: $0.accountID) }),
              let signOutTag = CountdownAccountTag.make(account: account, readingFrom: config.secrets),
              !signOutTag.isEmpty
        else { return }
        await runner.reconcileArmedBeforeSignOut(accountTag: signOutTag)
    }

    /// Executes the `.erase(deleteAccountKey:expected:)` step: durably persists and verifies the
    /// countdown sign-out intent BEFORE any destructive step, then clears local Messages state,
    /// store, and device items. Vault checks, pending-delete recording, check-credential release
    /// and `deleteEverything` are separate planned steps in `AccountLifecycle`.
    private func performEraseLocal(deleteAccountKey: Bool, notice: MessagesSessionEnd? = nil) throws {
        let account = session.flatMap { ID16(uuidString: $0.accountID) }
        // Capture the accountTag BEFORE deleteDeviceItems() removes `.countdownTagKey`. When the
        // tag cannot be computed, fail closed by recording the durable wildcard sign-out intent so
        // cleanup still removes every card, reminder, and App Group record not belonging to a
        // signed-in account (L2 r2 F4a / #5).
        let computedTag = account.flatMap { CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }
        let signOutTag: String
        if let computedTag, !computedTag.isEmpty {
            signOutTag = computedTag
        } else {
            signOutTag = CountdownAccountEffectsStore.anyAccountSignOutTag
        }
        // Mark every pending journal tap for the signing-out account lost BEFORE any destructive
        // erasure step, then durably write and read back the open sign-out intent (lead ruling Q1,
        // L2 r1 #5, L2 r2 F4a, Ruling A, F7).
        try countdownIntakeJournal?.markAllTapsLostSync(for: signOutTag, retiringEpoch: currentBatchEpoch)
        try countdownEffectsStore.openSignOutSync(for: signOutTag)
        // The next account registers its push token afresh (Neon review C #2).
        pushSentKey = nil
        stopLoops()
        // Work begun under the session (an enrollment waiting for a key) stops before it writes.
        sessionEpoch += 1
        countdownWorkLive = false
        forgetOwedBlocksSync()
        endSetupWatches()
        groupChangesRefused = []
        groupChangesWaiting = []
        groupPhotoUploads = [:]
        closeStore()
        removeStoreFiles()
        if deleteAccountKey, account != nil {
            vaultGeneration += 1
            liveTokens.removeAll()
        } else if !deleteAccountKey {
            // A joined key goes first, before the session's token it is recognized by: noted on
            // disk, then deleted, so a stop or a locked phone between the two never leaves it on
            // the phone with nothing to finish the erase (the note is tried again at the next
            // start and sign-in, `forgetNotedJoinedKeys`). With no room for the note, the
            // delete is tried here alone.
            if let account {
                do { try forgetJoinedKey(of: account) } catch {
                    if (try? config.secrets.localAccountKey(account))?.provenance == .joined {
                        try? config.secrets.deleteLocalAccountKey(account)
                    }
                }
            }
            try? config.secrets.deleteDeviceItems()
            if let account {
                // This device's own copy goes with it (a key a scan brought leaves a borrowed
                // phone with nothing; a key made here stays in iCloud Keychain), §7.3. A key
                // this device made stays while a sign-out still has to reach the server (its
                // leftovers are sealed under it, and its removal from the list is signed with
                // it), until that is done; a joined key went first, whatever is still to send.
                // A key nothing has settled (a Start Fresh's pending key, a made key iCloud
                // Keychain does not hold) never goes here, whatever ended the session or failed
                // on the way: the sign-out's pass settles it with the session's token
                // (`settleUnresolvedKeys`), else this account's next enrollment here does.
                let waiting = !pendingSignOutIDs().isEmpty
                if waiting { keepLocalKeyUntilSignedOut(account) } else { dropSettledCopies(account) }
            }
        }
        joins.task?.cancel()
        joins.pendingExpiry?.cancel()
        joins = JoinEngineState()
        emit(.joinedKey(false))
        emit(.joinAvailability(.none))
        emit(.joinCode(.idle))
        emit(.pendingJoins([]))
        emit(.setupProblem(nil))
        session = nil
        storePhoto(nil)
        token = nil
        deviceKey = nil
        own = nil
        trust = [:]
        resetTyping()
        // Per-account batch state never outlives a session: another account must never send or
        // apply receipts or typing ends gathered for this one.
        pendingDelivered = [:]
        pendingRead = [:]
        typingEndedInBatch = []
        chains = [:]
        offered = [:]
        dataKeys = nil
        lastSettings = nil
        liveCodes = []
        nearbyCodes = []
        signupTicket = nil
        pendingSwitch = nil
        endNotice = notice
        keyWanted = nil
        setSetupStep(.publishing)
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
        photoUploadQueue = []
        photoUploadsWithMessage = []
        photoCheckAt = nil
        photosPublished = [:]
        emit(.photos([:]))
        // Comment mentions' rows went with the store (design §2.2: Sign Out and Delete Account
        // end them); what was in memory goes too.
        resetCommentMentions()
        notifyCountdownSignOut(accountTag: signOutTag)
    }

    func banRule() async throws -> Int? {
        guard let token else { throw MessagesError.notSignedIn }
        statusAsks &+= 1
        let ask = statusAsks
        do {
            let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: token)
            // Signed out, or another account, while the answer was on its way: it is not this
            // account's standing (as `streamRevoked`).
            guard self.token == token else { throw MessagesError.notSignedIn }
            // A newer answer already applied: it is the standing, not this older one.
            guard await applyStatus(status, ask: ask) else { return session?.banned == true ? session?.bannedRule : nil }
            return status.state == "banned" ? status.rule : nil
        } catch {
            // Its own refusal never asks for the rule again: at most one ask per refusal
            // elsewhere.
            throw surfaced(error, token: token, asksRule: false)
        }
    }

    /// What `GET /v1/account/status` answered for a revoked stream or bare 401.
    enum StreamRevokedOutcome: Equatable, Sendable {
        /// The answer ended the session, marked the account banned, or required an update.
        case ended
        /// HTTP 200 active (not banned).
        case active
        /// Transport failure or no definitive answer; session state unchanged.
        case unreachable
        /// The session token changed while waiting on the status call.
        case stale
    }

    /// The stream was revoked (api §6): a ban, a session that ended, or this device left the
    /// list. The status call tells which; no answer changes nothing (account minors: a ban is
    /// not shown as "Sign in again").
    @discardableResult
    func streamRevoked(token: String) async -> StreamRevokedOutcome {
        statusAsks &+= 1
        let ask = statusAsks
        do {
            let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: token)
            guard self.token == token else { return .stale }
            await applyStatus(status, ask: ask)
            if status.state == "banned" { return .ended }
            guard status.state == "active" else { return .unreachable }
            return session?.banned == true ? .ended : .active
        } catch {
            let current = self.token == token
            // The refusal answered the status call itself: never ask for the rule again (review 130-3).
            handleSessionError(error, token: token, asksRule: false)
            guard current else { return .stale }
            if self.token != token || session == nil || session?.invalid == true || session?.banned == true || updateRequired {
                return .ended
            }
            return .unreachable
        }
    }
}

extension MessagesEngine {
    /// Applies an account status answer, unless a newer ask's answer (or a newer fact, an
    /// `account_banned` refusal) already did: a ban or its rule is kept, stopping the loops; a
    /// lifted ban resumes Messages. Says whether it applied.
    @discardableResult
    func applyStatus(_ status: AuthWire.Status, ask: Int) async -> Bool {
        guard ask > statusApplied else { return false }
        statusApplied = ask
        let banned = status.state == "banned"
        if session?.banned != banned || session?.bannedRule != (banned ? status.rule : nil) {
            let becameBanned = banned && session?.banned != true
            let signOutTag: String?
            if becameBanned {
                let computed = session.flatMap { ID16(uuidString: $0.accountID) }
                    .flatMap { CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }
                let resolved = (computed?.isEmpty == false) ? computed! : CountdownAccountEffectsStore.anyAccountSignOutTag
                signOutTag = resolved
                try? countdownIntakeJournal?.markAllTapsLostSync(for: resolved, retiringEpoch: currentBatchEpoch)
                try? countdownEffectsStore.openSignOutSync(for: resolved)
                countdownWorkLive = false
                sessionEpoch += 1
            } else {
                signOutTag = nil
                if !banned, session?.banned == true {
                    sessionEpoch += 1
                }
            }
            session?.banned = banned
            session?.bannedRule = banned ? status.rule : nil
            saveSession()
            if banned { stopLoops() }
            emitAccount()
            if becameBanned { notifyCountdownSignOut(accountTag: signOutTag) }
            if !banned { await resume() }
        }
        return true
    }
}

/// Resumes one waiter once, for whichever of several tasks ends first.
private final class FirstToEnd: Sendable {
    private let waiter: Mutex<CheckedContinuation<Void, Never>?>

    init(_ waiter: CheckedContinuation<Void, Never>) { self.waiter = Mutex(waiter) }

    func end() {
        let waiting = waiter.withLock { waiter -> CheckedContinuation<Void, Never>? in
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume()
    }
}

/// Inputs for `.writeSession` during sign-in or account switch.
struct LifecycleAdoption: Sendable {
    let signedIn: AuthWire.SignedIn
    let raw: Data
    let method: SignInMethod
    let suggestedName: String?
}

/// Leftovers context carried through Sign Out's `.keepPending` step.
struct LifecycleSignOutLeftovers: Sendable {
    let id: ID16
    let leftovers: MessagesEngine.SignOutLeftovers
    let joinedKey: AccountKey?
}

/// Snapshot captured once at the start of `.askStatus`.
struct LifecycleStatusSnapshot: Sendable {
    var tokens: [ID16: Data] = [:]
    var generation: Int = 0
    var epoch: Int = 0
    var account: String?
    var check: Data?
}

/// Bridges `MessagesEngine` to `AccountLifecycle.run`. Each transition gets its own driver so
/// overlapping status checks or sign-out passes never share transient per-run state.
final class LifecycleDriver: AccountLifecycleExecutor, Sendable {
    private struct RunState: Sendable {
        var status = LifecycleStatusSnapshot()
        var signOutRaw: [ID16: Data] = [:]
        var startFreshTokens: [Data]?
        var signOutUnsaved: MessagesEngine.SignOutLeftovers?
        var capturedDeviceRemoval: MessagesEngine.DeviceRemoval?
        var eraseError: (any Error)?
    }

    let engine: MessagesEngine
    let adoption: LifecycleAdoption?
    let signOutLeftovers: LifecycleSignOutLeftovers?
    let eraseNotice: MessagesSessionEnd?
    let startFreshCheck: (epoch: Int, token: String)?
    let expectedEpoch: Int?
    let signOutJoinedKey: AccountKey?
    let captureDeviceRemoval: Bool
    let endedToken: (id: ID16, raw: Data)?
    private let runState = Mutex(RunState())

    init(
        engine: MessagesEngine,
        adoption: LifecycleAdoption? = nil,
        signOutLeftovers: LifecycleSignOutLeftovers? = nil,
        eraseNotice: MessagesSessionEnd? = nil,
        startFreshCheck: (epoch: Int, token: String)? = nil,
        expectedEpoch: Int? = nil,
        signOutJoinedKey: AccountKey? = nil,
        captureDeviceRemoval: Bool = false,
        endedToken: (id: ID16, raw: Data)? = nil
    ) {
        self.engine = engine
        self.adoption = adoption
        self.signOutLeftovers = signOutLeftovers
        self.eraseNotice = eraseNotice
        self.startFreshCheck = startFreshCheck
        self.expectedEpoch = expectedEpoch
        self.signOutJoinedKey = signOutJoinedKey
        self.captureDeviceRemoval = captureDeviceRemoval
        self.endedToken = endedToken
    }

    func runLocalPrefix(for event: AccountLifecycle.Event) async throws -> [AccountLifecycle.PlannedStep] {
        try await engine.runLifecycleLocalPrefix(for: event, driver: self)
    }

    func runLocalSteps(_ steps: [AccountLifecycle.PlannedStep]) async throws {
        try await engine.runLifecycleLocalSteps(steps, driver: self)
    }

    func beginStatusCheck(ids: [ID16]) async -> AccountLifecycle.StatusContext {
        await engine.beginStatusCheck(ids: ids, driver: self)
    }

    func fetchStatus(of id: ID16, context: AccountLifecycle.StatusContext) async -> AccountLifecycle.StatusReply? {
        await engine.fetchStatus(of: id, context: context, driver: self)
    }

    func finishStatusCheck(
        id: ID16,
        reply: AccountLifecycle.StatusReply,
        context: AccountLifecycle.StatusContext
    ) async -> Bool {
        await engine.finishStatusCheck(id: id, reply: reply, context: context, driver: self)
    }

    func prepareSignOutOnServer(_ id: ID16) async throws -> AccountLifecycle.SignOutTicket? {
        try await engine.prepareSignOutOnServer(id, driver: self)
    }

    func performSignOutOnServer(_ ticket: AccountLifecycle.SignOutTicket) async -> AccountLifecycle.SignOutConfirmation? {
        await engine.performSignOutOnServer(ticket, driver: self)
    }

    func finishSignOutOnServer(
        ticket: AccountLifecycle.SignOutTicket,
        confirmation: AccountLifecycle.SignOutConfirmation?
    ) async {
        await engine.finishSignOutOnServer(ticket: ticket, confirmation: confirmation, driver: self)
    }

    func logContinueError(_ step: AccountLifecycle.Step, _ error: any Error) {
        MessagesEngine.logFailure(MessagesEngine.lifecycleLogSite(for: step), error)
    }

    func setStatusSnapshot(_ snapshot: LifecycleStatusSnapshot) {
        runState.withLock { $0.status = snapshot }
    }

    func statusSnapshot() -> LifecycleStatusSnapshot {
        runState.withLock { $0.status }
    }

    func setSignOutRaw(_ raw: Data, for id: ID16) {
        runState.withLock { $0.signOutRaw[id] = raw }
    }

    func signOutRaw(for id: ID16) -> Data? {
        runState.withLock { $0.signOutRaw[id] }
    }

    func rawToken(for id: ID16) -> Data? {
        if let endedToken, endedToken.id == id { return endedToken.raw }
        return runState.withLock { $0.signOutRaw[id] ?? $0.status.tokens[id] }
    }

    func setStartFreshTokens(_ tokens: [Data]) {
        runState.withLock { $0.startFreshTokens = tokens }
    }

    func startFreshTokens() -> [Data]? {
        runState.withLock { $0.startFreshTokens }
    }

    func signOutUnsaved() -> MessagesEngine.SignOutLeftovers? {
        runState.withLock { $0.signOutUnsaved }
    }

    func setCapturedDeviceRemoval(_ removal: MessagesEngine.DeviceRemoval?) {
        runState.withLock { $0.capturedDeviceRemoval = removal }
    }

    func capturedDeviceRemoval() -> MessagesEngine.DeviceRemoval? {
        runState.withLock { $0.capturedDeviceRemoval }
    }

    func recordEraseError(_ error: any Error) {
        runState.withLock {
            if $0.eraseError == nil { $0.eraseError = error }
        }
    }

    func eraseError() -> (any Error)? {
        runState.withLock { $0.eraseError }
    }

    func saveSignOutLeftoversIfNeeded(id: ID16, engine: isolated MessagesEngine) {
        guard let context = signOutLeftovers, context.id == id else { return }
        if context.joinedKey == nil {
            engine.saveLeftovers(context.leftovers, id: id)
        } else {
            var sealed = context.leftovers
            sealed.settings = []
            sealed.settingsKnown = nil
            engine.saveLeftovers(sealed, id: id)
            var settings = MessagesEngine.SignOutLeftovers(account: context.leftovers.account)
            settings.settings = context.leftovers.settings
            settings.settingsKnown = context.leftovers.settingsKnown
            settings.accountKey = context.leftovers.accountKey
            settings.listVersion = context.leftovers.listVersion
            let unsaved = settings.isEmpty ? nil : settings
            runState.withLock { $0.signOutUnsaved = unsaved }
        }
    }
}
