import BrowserCore
import CryptoKit
import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

// Sign-in, the handle step, device enrollment and prekeys, sign-out and Delete Account
// (docs/messages-auth.md; docs/messages-api.md §4; docs/messages-protocol.md §5 to §7).
extension MessagesEngine {
    // MARK: Sign-in

    func appleNonce(purpose: AuthPurpose) async throws -> String {
        try await withSession {
            let used: String?
            if purpose == .signIn {
                used = nil
            } else {
                guard let token else { throw MessagesError.notSignedIn }
                used = token
            }
            do {
                let answer: AuthWire.Nonce = try await api.call(
                    "POST", "/v1/auth/apple/nonce", token: used, body: AuthWire.Purpose(purpose: purpose.rawValue)
                )
                return answer.nonce
            } catch { throw surfaced(error, token: used) }
        }
    }

    func signInWithApple(identityToken: String, authorizationCode: String, nonce: String, inviteCode: String?, name: String?) async throws {
        await boot()
        await reconcileSessionItem()
        try await withReplacingSession {
            let initiatingKey = Self.bound ?? current.key
            return try await performSignInWithApple(
                identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce, inviteCode: inviteCode, name: name,
                initiatingKey: initiatingKey
            )
        }
    }

    private func performSignInWithApple(
        identityToken: String, authorizationCode: String, nonce: String, inviteCode: String?, name: String?,
        initiatingKey: SessionKey
    ) async throws -> SessionKey {
        do {
            // A sign-up that already has its ticket only needs the code (auth §6.3).
            if let ticket = signupTicket, let inviteCode {
                let signedIn: AuthWire.SignedIn = try await api.call(
                    "POST", "/v1/auth/signup", token: nil, body: AuthWire.Signup(signup_ticket: ticket, invite_code: inviteCode)
                )
                if current.key == initiatingKey, current.live { signupTicket = nil }
                return try await adopt(signedIn, method: .apple, suggestedName: name, expectedKey: initiatingKey)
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
            return try await adopt(signedIn, method: .apple, suggestedName: name, expectedKey: initiatingKey)
        } catch let error as APIError {
            if error.code == "invite_required", case .http(_, _, let body, _) = error,
               let ticket = (try? JSONDecoder().decode(AuthWire.Ticket.self, from: body))?.signup_ticket
            {
                guard current.key == initiatingKey, current.live else { return current.key }
                signupTicket = ticket
                if let inviteCode {
                    // The code came with the first call: redeem at once.
                    return try await performSignInWithApple(
                        identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce, inviteCode: inviteCode, name: name,
                        initiatingKey: initiatingKey
                    )
                }
            }
            throw surfaced(error)
        }
    }

    func reauthenticateWithApple(identityToken: String, authorizationCode: String, nonce: String) async throws {
        try await withSession {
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
    }

    // MARK: Email (docs/messages-auth.md §4A)

    func emailSignInStart(email: String) async throws {
        await boot()
        try await withSession {
            do {
                try await api.run("POST", "/v1/auth/email/start", token: nil, body: AuthWire.EmailStart(email: email, purpose: nil))
            } catch { throw surfaced(error) }
        }
    }

    func emailSignInFinish(email: String, code: String) async throws {
        await boot()
        await reconcileSessionItem()
        try await withReplacingSession {
            let initiatingKey = Self.bound ?? current.key
            do {
                let signedIn: AuthWire.SignedIn = try await api.call(
                    "POST", "/v1/auth/email/finish", token: nil,
                    body: AuthWire.EmailFinish(email: email, code: code, purpose: nil, allow_create: session == nil ? nil : false)
                )
                return try await adopt(signedIn, method: .email, expectedKey: initiatingKey)
            } catch { throw surfaced(error) }
        }
    }

    func emailReauthStart() async throws {
        try await withSession {
            do {
                try await authed { token throws(APIError) in
                    try await self.api.run("POST", "/v1/auth/email/start", token: token, body: AuthWire.EmailStart(email: nil, purpose: "reauth"))
                }
            } catch { throw surfaced(error) }
        }
    }

    func emailReauthFinish(code: String) async throws {
        try await withSession {
            do {
                try await authed { token throws(APIError) in
                    try await self.api.run(
                        "POST", "/v1/auth/email/finish", token: token, body: AuthWire.EmailFinish(email: nil, code: code, purpose: "reauth")
                    )
                }
            } catch { throw surfaced(error) }
        }
    }

    /// The dev server's last code for an address (Plain Dev only, like `signInForDevelopment`).
    func developmentEmailCode(email: String) async throws -> String {
        try await withSession {
            guard config.server == .dev, let secret = config.devAuthSecret, !secret.isEmpty else { throw MessagesError.notAllowed }
            do {
                let answer: AuthWire.Code = try await api.call(
                    "POST", "/v1/dev/email-code", token: nil, body: AuthWire.DevEmailCode(secret: secret, email: email)
                )
                return answer.code
            } catch { throw surfaced(error) }
        }
    }

    func signInForDevelopment(name: String) async throws {
        await boot()
        await reconcileSessionItem()
        try await withReplacingSession {
            let initiatingKey = Self.bound ?? current.key
            guard config.server == .dev, let secret = config.devAuthSecret, !secret.isEmpty else { throw MessagesError.notAllowed }
            do {
                let signedIn: AuthWire.SignedIn = try await api.call(
                    "POST", "/v1/auth/dev", token: nil, body: AuthWire.Dev(secret: secret, name: name)
                )
                return try await adopt(signedIn, method: .development, expectedKey: initiatingKey)
            } catch { throw surfaced(error) }
        }
    }

    func passkeySignInBegin(purpose: AuthPurpose) async throws -> PasskeyChallenge {
        try await withSession {
            let used: String?
            if purpose == .signIn {
                used = nil
            } else {
                guard let token else { throw MessagesError.notSignedIn }
                used = token
            }
            do {
                let answer: AuthWire.PasskeyBegin = try await api.call(
                    "POST", "/v1/auth/passkey/sign-in/begin", token: used,
                    body: AuthWire.Purpose(purpose: purpose.rawValue)
                )
                passkeyPurposes[answer.challenge_id] = purpose
                return PasskeyChallenge(
                    challengeID: answer.challenge_id, challenge: answer.challenge.data, rpID: answer.rp_id,
                    allowCredentials: (answer.allow_credentials ?? []).map(\.data)
                )
            } catch { throw surfaced(error, token: used) }
        }
    }

    func passkeySignInFinish(
        challengeID: String, credentialID: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data,
        userHandle: Data?
    ) async throws {
        try await withReplacingSession {
            let startKey = Self.bound ?? current.key
            let purpose = passkeyPurposes.removeValue(forKey: challengeID) ?? .signIn
            let body = AuthWire.PasskeySignInFinish(
                challenge_id: challengeID, credential_id: Wire.B64(credentialID), client_data_json: Wire.B64(clientDataJSON),
                authenticator_data: Wire.B64(authenticatorData), signature: Wire.B64(signature),
                user_handle: userHandle.map { Wire.B64($0) }
            )
            let used = purpose == .reauth ? token : nil
            do {
                if purpose == .reauth {
                    guard let used else { throw MessagesError.notSignedIn }
                    try await api.run("POST", "/v1/auth/passkey/sign-in/finish", token: used, body: body)
                    return startKey
                } else {
                    let signedIn: AuthWire.SignedIn = try await api.call("POST", "/v1/auth/passkey/sign-in/finish", token: nil, body: body)
                    return try await adopt(signedIn, method: .passkey, expectedKey: startKey)
                }
            } catch { throw surfaced(error, token: used) }
        }
    }

    func passkeyRegisterBegin(inviteCode: String?) async throws -> PasskeyRegistrationChallenge {
        try await withSession {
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
    }

    func passkeyRegisterFinish(challengeID: String, credentialID: Data, clientDataJSON: Data, attestationObject: Data) async throws {
        try await withReplacingSession {
            let initiatingKey = Self.bound ?? current.key
            do {
                let signedIn: AuthWire.SignedIn = try await api.call(
                    "POST", "/v1/auth/passkey/register/finish", token: nil,
                    body: AuthWire.PasskeyRegisterFinish(
                        challenge_id: challengeID, credential_id: Wire.B64(credentialID), client_data_json: Wire.B64(clientDataJSON),
                        attestation_object: Wire.B64(attestationObject)
                    )
                )
                return try await adopt(signedIn, method: .passkey, expectedKey: initiatingKey)
            } catch { throw surfaced(error) }
        }
    }

    /// A sign-in's answer becomes this device's session (auth §9.1). A different account than
    /// the one whose data is on the device is held, not adopted: the person confirms before that
    /// data is erased (`confirmAccountSwitch`, review M10). `suggestedName` (Apple's) becomes a
    /// new account's profile name, kept with the session so nothing can lose it; it never
    /// replaces a profile the account has (protocol §9A, `kept`).
    /// `expectedKey` is the `SessionKey` captured before the sign-in request or switch
    /// confirmation: if `current` changed before entering the lifecycle gate, the adoption is
    /// stale, returns without effect, and disposes of the orphaned server token (A7).
    @discardableResult
    private func adopt(
        _ signedIn: AuthWire.SignedIn, method: SignInMethod, suggestedName: String? = nil, switchConfirmed: Bool = false,
        expectedKey: SessionKey
    ) async throws -> SessionKey {
        guard let raw = Base64URL.decode(signedIn.session_token), let tokenID = AccountLifecycle.tokenID(of: raw) else {
            throw MessagesError.server(code: "bad_token")
        }
        let account = signedIn.account.id
        let accountID = account.uuidString
        await reconcileSessionItem()
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        let adoptedKey: SessionKey? = try await MessagesEngine.$bound.withValue(nil) {
            try await LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                guard self.current.key == expectedKey, self.current.live else {
                    if self.pendingSwitch?.originKey == expectedKey { self.pendingSwitch = nil }
                    return nil
                }
                guard !self.sessionFileUnreadable, !self.pendingDeletesUnreadable, !self.pendingFolderEraseUnreadable,
                      !self.localFilesUnreadable, !self.pendingSignOutsUnreadable,
                      !self.pendingSignOutIntentUnreadable, !self.signOutQuarantined
                else {
                    throw MessagesError.server(code: "keychain")
                }
                let storedAccount = self.current.stored.flatMap { ID16(uuidString: $0.accountID) }
                let pendingDeletes: [ID16: AccountLifecycle.PendingDelete]
                let pendingFolderErase: Bool
                do {
                    pendingDeletes = try self.readPendingDeletes()
                    self.cachedPendingDeletes = pendingDeletes
                    pendingFolderErase = try self.readPendingFolderErase()
                    self.cachedPendingFolderErase = pendingFolderErase
                } catch {
                    throw MessagesError.server(code: "keychain")
                }
                let storedIsPendingDelete = storedAccount.map { account in
                    guard let record = pendingDeletes[account] else { return false }
                    return !(record.scope == .accountOnly && record.localErased)
                } ?? false
                let switching = !storedIsPendingDelete && !pendingFolderErase && (self.current.stored.map { $0.accountID != accountID } ?? false)
                if switching, !switchConfirmed {
                    self.pendingSwitch = PendingSwitch(
                        signedIn: signedIn, method: method, suggestedName: suggestedName, originKey: expectedKey
                    )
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
                // Capture the old account's unsent data before `.erase` clears its store, so it is
                // saved durably under the old token id and sent when the old token signs out.
                var eraseLeftovers: LifecycleSignOutLeftovers?
                if (switching || switchConfirmed),
                   !storedIsPendingDelete,
                   !pendingFolderErase,
                   let oldStored = self.current.stored,
                   oldStored.accountID != accountID,
                   !oldStored.invalid
                {
                    if self.sessionItemUnreadable {
                        throw MessagesError.server(code: "keychain")
                    }
                    let oldRaw: Data?
                    do {
                        oldRaw = try self.config.secrets.readThreeWay(.session).valueOrAbsent()
                    } catch {
                        throw MessagesError.server(code: "keychain")
                    }
                    if let oldRaw {
                        if let oldTokenID = AccountLifecycle.tokenID(of: oldRaw),
                           let expectedOldTokenID = oldStored.tokenID.flatMap(Hex.decode).flatMap(ID16.init),
                           oldTokenID == expectedOldTokenID
                        {
                            var captured: SignOutLeftovers?
                            if self.current.store == nil, self.storeFilesExist(), let directory = self.config.directory {
                                let openedStore: MessagesStore?
                                switch FileRead.stat(at: directory.appending(path: "messages.sqlite")) {
                                case .absent:
                                    openedStore = nil
                                case .unreadable(let error):
                                    Self.logFailure("messages.storeOpen", error)
                                    Self.logSwitchSkippedLeftoversCapture(reason: "store_unreadable")
                                    openedStore = nil
                                case .present:
                                    do {
                                        openedStore = try MessagesStore.open(directory: directory)
                                    } catch {
                                        Self.logFailure("messages.storeOpen", error)
                                        Self.logSwitchSkippedLeftoversCapture(reason: "store_unreadable")
                                        openedStore = nil
                                    }
                                }
                                if let rawStore = openedStore {
                                    let rowAccountID: String?
                                    var readFailed = false
                                    do {
                                        rowAccountID = try await rawStore.read { db in
                                            try Row.fetchOne(db, sql: "SELECT account_id FROM account WHERE id = 1")
                                                .flatMap { $0["account_id"] as String? }
                                        }
                                    } catch {
                                        rawStore.close()
                                        Self.logFailure("messages.storeOpen", error)
                                        Self.logSwitchSkippedLeftoversCapture(reason: "store_unreadable")
                                        readFailed = true
                                        rowAccountID = nil
                                    }
                                    if !readFailed {
                                        guard self.current.key == expectedKey, self.current.live else {
                                            rawStore.close()
                                            if self.pendingSwitch?.originKey == expectedKey { self.pendingSwitch = nil }
                                            return nil
                                        }
                                        if let oldAccount = ID16(uuidString: oldStored.accountID),
                                           let rowAccountID,
                                           ID16(uuidString: rowAccountID) == oldAccount
                                        {
                                            let captureKey = self.current.key
                                            let savedStore = self.current.store
                                            let savedToken = self.current.token
                                            let savedDeviceKey = self.current.deviceKey
                                            let savedOwn = self.current.own
                                            let savedDataKeys = self.current.dataKeys
                                            let savedAccountKey = self.current.cachedAccountKey
                                            let savedPrekeyCache = self.current.prekeyCache
                                            let savedTrust = self.current.trust.interrupted()
                                            let savedSeen = self.current.seenSettings
                                            let savedLastSettings = self.current.lastSettings
                                            let savedProfilePhoto = self.current.profilePhoto
                                            let savedProfilePhotoLoaded = self.current.profilePhotoLoaded
                                            let sessionStore = SessionStore(base: rawStore)
                                            self.current.store = sessionStore
                                            self.current.dataKeys = nil
                                            self.current.cachedAccountKey = nil
                                            self.current.prekeyCache = [:]
                                            self.current.trust = savedTrust.owed()
                                            self.current.lastSettings = nil
                                            self.current.profilePhoto = nil
                                            self.current.profilePhotoLoaded = false
                                            defer {
                                                sessionStore.lease.revoke()
                                                sessionStore.close()
                                                if self.current.key == captureKey {
                                                    self.current.store = savedStore
                                                    self.current.token = savedToken
                                                    self.current.deviceKey = savedDeviceKey
                                                    self.current.own = savedOwn
                                                    self.current.dataKeys = savedDataKeys
                                                    self.current.cachedAccountKey = savedAccountKey
                                                    self.current.prekeyCache = savedPrekeyCache
                                                    self.current.trust = self.current.trust.owed()
                                                    self.current.seenSettings = savedSeen
                                                    self.current.lastSettings = savedLastSettings
                                                    self.current.profilePhoto = savedProfilePhoto
                                                    self.current.profilePhotoLoaded = savedProfilePhotoLoaded
                                                }
                                            }
                                            do {
                                                captured = try await MessagesEngine.$bound.withValue(captureKey) {
                                                    if self.current.trust[oldAccount] == nil {
                                                        _ = await self.pin(of: oldAccount)
                                                    }
                                                    return try await self.accountDataLeftovers(strict: true)
                                                }
                                            } catch {
                                                throw MessagesError.server(code: "keychain")
                                            }
                                        } else {
                                            rawStore.close()
                                            Self.logSwitchSkippedLeftoversCapture(reason: "store_unattributed")
                                        }
                                    }
                                }
                            } else {
                                if self.current.store != nil,
                                   let oldAccount = ID16(uuidString: oldStored.accountID),
                                   self.current.trust[oldAccount] == nil
                                {
                                    _ = await self.pin(of: oldAccount)
                                }
                                do {
                                    captured = try await self.accountDataLeftovers(strict: true)
                                } catch {
                                    throw MessagesError.server(code: "keychain")
                                }
                            }
                            guard self.current.key == expectedKey, self.current.live else {
                                if self.pendingSwitch?.originKey == expectedKey { self.pendingSwitch = nil }
                                return nil
                            }
                            eraseLeftovers = LifecycleSignOutLeftovers(
                                id: oldTokenID,
                                account: oldStored.accountID,
                                leftovers: captured,
                                joinedKey: nil
                            )
                        } else {
                            // The Keychain token cannot be proven to be `session.json`'s session
                            // (missing or mismatched `tokenID`, or invalid token bytes — e.g. an
                            // older build's failed switch file write, row T9): never block the
                            // switch forever, and never capture rows whose owner cannot be proven.
                            Self.logSwitchSkippedLeftoversCapture(reason: "unproven_token")
                        }
                    }
                }
                let adoption = LifecycleAdoption(signedIn: signedIn, raw: raw, method: method, suggestedName: suggestedName)
                let driver = LifecycleDriver(
                    engine: self,
                    adoption: adoption,
                    eraseLeftovers: eraseLeftovers,
                    expectedKey: expectedKey
                )
                do {
                    try await AccountLifecycle.run(event, on: driver)
                } catch let error as MessagesError {
                    if error == .server(code: "superseded") { return nil }
                    throw error
                } catch let error as CountdownAccountEffectsStore.PersistenceError {
                    throw error
                } catch let error as CountdownIntakeJournal.Failure {
                    throw error
                } catch {
                    throw MessagesError.server(code: "keychain")
                }
                return driver.replacedKey() ?? self.current.key
            }
        }
        guard let adoptedKey else {
            await disposeOrphanedSignInToken(raw: raw, id: tokenID, encoded: signedIn.session_token)
            return self.current.key
        }
        await Self.$bound.withValue(adoptedKey) {
            // Same-account hand-over: wait for any write the retired session submitted to finish
            // or throw before the new session reads or resets the store (design §4).
            if let store = self.store { await store.barrier() }
            // Recompute `countdownWorkLive` once a returning session is adopted with its store still open.
            if let openStore = self.store, let adoptedAccount = session.flatMap({ ID16(uuidString: $0.accountID) }) {
                await refreshCountdownWorkLive(in: openStore.base, account: adoptedAccount)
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
        return adoptedKey
    }

    private func applyAdoptedSession(_ adoption: LifecycleAdoption, accountID: String, tokenID: ID16) -> SessionKey {
        pendingSwitch = nil
        // Whatever ran under the session before (an enrollment, a late answer) stops here: mark
        // any undrained journal taps from the replaced session lost so they never send under the
        // new session epoch (matching `session_invalid` and Sign Out).
        if let previousAccount = current.stored.flatMap({ ID16(uuidString: $0.accountID) }) {
            let previousTag = CountdownAccountTag.make(account: previousAccount, readingFrom: config.secrets)
            let markTag = (previousTag?.isEmpty == false) ? previousTag! : CountdownAccountEffectsStore.anyAccountSignOutTag
            markCountdownTapsLostBestEffortSync(for: markTag, retiringEpoch: currentBatchEpoch)
            // Account switch replacing a session directly: remove the old account's delivered
            // countdown notifications off the main thread while leaving non-countdown rows and
            // other accounts' rows untouched (lead ruling: mismatched-tag rows at the source).
            if previousAccount.uuidString != accountID, let previousTag, !previousTag.isEmpty {
                notifyCountdownRemoveDeliveredNotifications(accountTag: previousTag)
            }
        }
        countdownWorkLive = false
        endNotice = nil
        let sameAccount = current.stored?.accountID == accountID
        var next = (sameAccount ? current.stored : nil) ?? StoredSession(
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
        next.blocksSyncOwed = nil
        next.tokenID = tokenID.hex
        let suggested = Self.cleanName(adoption.suggestedName ?? "")
        if (adoption.signedIn.created || adoption.signedIn.account.handle == nil), next.profileName.isEmpty, next.profilePending == nil, !suggested.isEmpty {
            next.profileName = suggested
            next.profilePending = .kept
        }
        // Whatever ran under the session before (an enrollment, a late answer) stops here.
        let newSession = replaceSession(sameAccount ? .adoptSameAccount : .adoptOtherAccount) { old, new in
            new.stored = next
            new.token = adoption.signedIn.session_token
            if sameAccount, let oldStore = old.store {
                new.store = SessionStore(base: oldStore.base)
                new.carryOwedWrites(from: old)
            }
            // The same account keeps its pins' order across the new session.
            if sameAccount { new.lastGalleryPinMs = old.lastGalleryPinMs }
        }
        Self.$bound.withValue(newSession.key) {
            saveSession()
        }
        // Ensure the per-install countdown tag secret exists from sign-in on regardless of Live
        // Activities settings so notifications always carry a tag once unlocked (F5), and record
        // the adopted session epoch in the intake journal without blocking on `journal.lock`.
        if let account = ID16(uuidString: accountID) {
            let adoptedTag = CountdownAccountTag.make(account: account, ensuringIn: config.secrets)
            if let adoptedTag, !adoptedTag.isEmpty {
                countdownIntakeJournal?.noteSessionAdopted(accountTag: adoptedTag, sessionEpoch: currentBatchEpoch)
            }
        }
        return newSession.key
    }

    /// Synchronously claims `pendingSwitch` before any suspension so each pending switch id can be
    /// taken by at most one confirmation or cancellation (C4/A2).
    private func claimPendingSwitch() -> PendingSwitch? {
        guard let pending = pendingSwitch else { return nil }
        pendingSwitch = nil
        return pending
    }

    /// True when `encoded`/`raw`/`id` belongs to the currently live session (in memory, in
    /// `session.json`, or in Keychain `.session`). Checked inside the lifecycle gate so orphan
    /// disposal and non-Sign-Out pending sign-out writes can never sign out or mark the live
    /// session's token as an interrupted Sign Out (C4/A2).
    private func isCurrentSessionToken(encoded: String? = nil, raw: Data? = nil, id: ID16? = nil) -> Bool {
        let resolvedRaw = raw ?? encoded.flatMap(Base64URL.decode)
        let resolvedID = id ?? resolvedRaw.flatMap(AccountLifecycle.tokenID(of:))
        if let encoded, let live = current.token, encoded == live { return true }
        if let resolvedID, let live = current.token,
           let liveRaw = Base64URL.decode(live),
           AccountLifecycle.tokenID(of: liveRaw) == resolvedID
        {
            return true
        }
        if let stored = current.stored, !stored.invalid {
            if let resolvedID,
               let storedID = stored.tokenID.flatMap(Hex.decode).flatMap(ID16.init),
               storedID == resolvedID
            {
                return true
            }
            do {
                if let itemRaw = try config.secrets.read(.session) {
                    if let resolvedRaw, itemRaw == resolvedRaw { return true }
                    if let resolvedID, AccountLifecycle.tokenID(of: itemRaw) == resolvedID { return true }
                }
            } catch {
                if stored.tokenID == nil { return true }
            }
        }
        return false
    }

    /// "Sign in again" reached another account: the person chose to use it. This device's
    /// Messages data for the old account is erased first.
    func confirmAccountSwitch() async throws {
        var switched = false
        try await withReplacingSession {
            let initiatingKey = Self.bound ?? current.key
            guard let peeked = pendingSwitch else {
                return current.key
            }
            guard peeked.originKey == initiatingKey else {
                if peeked.originKey != current.key {
                    guard let stale = claimPendingSwitch(), stale.id == peeked.id else {
                        return current.key
                    }
                    await disposeOrphanedSignInToken(encoded: stale.signedIn.session_token)
                    return current.key
                }
                // Caller was bound to a retired session while `pendingSwitch` belongs to the
                // newer current session: never steal it; let `withReplacingSession` throw `.notSignedIn`.
                return initiatingKey
            }
            guard let pending = claimPendingSwitch(), pending.id == peeked.id else {
                return current.key
            }
            claimingSwitches[pending.id] = (originKey: pending.originKey, cancelled: false)
            defer {
                claimingSwitches.removeValue(forKey: pending.id)
            }
            await reconcileCountdownsBeforeSignOut()
            let cancelledDuringReconcile = claimingSwitches[pending.id]?.cancelled == true
            guard !cancelledDuringReconcile, current.key == pending.originKey, current.live else {
                await disposeOrphanedSignInToken(encoded: pending.signedIn.session_token)
                throw MessagesError.server(code: "superseded")
            }
            do {
                let adoptedKey = try await adopt(
                    pending.signedIn, method: pending.method, suggestedName: pending.suggestedName,
                    switchConfirmed: true, expectedKey: pending.originKey
                )
                switched = true
                return adoptedKey
            } catch {
                let wasCancelled = claimingSwitches[pending.id]?.cancelled == true
                if !wasCancelled, current.key == pending.originKey, current.live, pendingSwitch == nil {
                    pendingSwitch = pending
                } else {
                    await disposeOrphanedSignInToken(encoded: pending.signedIn.session_token)
                }
                throw error
            }
        }
        if switched {
            await waitForCountdownSignOut()
        }
    }

    /// The person kept the device as it was: the other account's new session is ended.
    func cancelAccountSwitch() async {
        await withSession(orElse: ()) {
            let key = Self.bound ?? current.key
            guard let peeked = pendingSwitch else {
                for (id, entry) in claimingSwitches where entry.originKey == key {
                    claimingSwitches[id]?.cancelled = true
                }
                return
            }
            guard peeked.originKey == key || peeked.originKey != current.key else { return }
            guard let pending = claimPendingSwitch(), pending.id == peeked.id else { return }
            await disposeOrphanedSignInToken(encoded: pending.signedIn.session_token)
        }
    }

    /// Signs out an unadopted server session token (from a stale sign-in or cancelled switch),
    /// keeping it as a pending sign-out if the server cannot be reached so the next start signs
    /// it out (A7). Refuses to sign out or persist a token belonging to the current session (C4/A2).
    func disposeOrphanedSignInToken(raw: Data? = nil, id: ID16? = nil, encoded: String) async {
        let tokenRaw = raw ?? Base64URL.decode(encoded)
        let tokenID = id ?? tokenRaw.flatMap(AccountLifecycle.tokenID(of:))
        let belongsToCurrent = await withLifecycleGateSync {
            self.isCurrentSessionToken(encoded: encoded, raw: tokenRaw, id: tokenID)
        }
        guard !belongsToCurrent else { return }
        do {
            try await api.run("POST", "/v1/auth/sign-out", token: encoded, body: MessagesAPI.Empty())
        } catch {
            guard error.status != 401 else { return }
            guard let tokenRaw, let tokenID else { return }
            await withLifecycleGateSync {
                guard !self.isCurrentSessionToken(encoded: encoded, raw: tokenRaw, id: tokenID) else { return }
                do {
                    _ = try self.keepPendingSignOut(tokenRaw, id: tokenID, allowCurrentSession: false)
                } catch {
                    Self.logFailure("messages.pendingSignOut", error)
                }
            }
        }
    }

    // MARK: Handle

    func checkHandle(_ handle: String) async throws -> HandleAvailability {
        try await withSession {
            do {
                let answer: AuthWire.HandleCheck = try await authed { token throws(APIError) in
                    try await self.api.call("POST", "/v1/account/handle/check", token: token, body: AuthWire.Handle(handle: handle))
                }
                if answer.status == "available" { return .available }
                return .unavailable(HandleAvailability.Reason(rawValue: answer.reason ?? "") ?? .taken)
            } catch { throw surfaced(error) }
        }
    }

    func setHandle(_ handle: String) async throws {
        try await withSession {
            guard let s = scope else { throw MessagesError.notSignedIn }
            do {
                let answer: AuthWire.AccountResponse = try await authed { token throws(APIError) in
                    try await self.api.call("PUT", "/v1/account/handle", token: token, body: AuthWire.Handle(handle: handle))
                }
                try s.checkLive()
                // The sign-up's profile step was this one (name and username): whatever name it
                // has, empty included, is the new account's profile (protocol §9A).
                if s.stored?.handle == nil, s.stored?.profilePending == nil { s.stored?.profilePending = .kept }
                s.stored?.handle = answer.account.handle
                saveSession()
                if let own = s.own { s.own = OwnIdentity(account: own.account, device: own.device, handle: answer.account.handle) }
                if let store = s.store, let h = answer.account.handle {
                    // Lost, the session keeps the handle and the next account read writes it again.
                    await store.attempt("messages.ownHandle") { db -> Void in try db.execute(sql: "UPDATE account SET handle = ? WHERE id = 1", arguments: [h]) }
                }
                try s.checkLive()
                emitAccount()
                active = true
                await resume()
                emitAccount()
            } catch let error as APIError {
                if let reason = error.code.flatMap({ Self.handleReasons[$0] }) { throw MessagesError.handleUnavailable(reason) }
                throw surfaced(error)
            }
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
    ///
    /// For Start Fresh (`replaceKey == true`), coordinates the reservation, prechecks, atomic
    /// `replaceSession(.startFresh)`, and `new.key`-bound enrollment task including its success
    /// and failure tails (design §3, §13 [r27, r28]). Returns the session key the run ended under
    /// and its outcome.
    func runEnrollment(replaceKey: Bool) async -> (SessionKey, Result<Void, any Error>) {
        // The session this was asked under: a sign-out or another sign-in while it waits its
        // turn ends it, so a Start Fresh chosen for one session never runs under the next.
        guard let s = scope, let startToken = s.token else { return (current.key, .failure(MessagesError.notSignedIn)) }
        let key = s.key
        // A reinstall's old session signs out first, so its entry reads as signed out and this
        // enrollment removes it instead of counting it (review, account minors).
        let pendingSignOuts: [ID16]
        do {
            pendingSignOuts = try readPendingSignOutIDs()
        } catch {
            return (key, .failure(MessagesError.server(code: "keychain")))
        }
        if !pendingSignOuts.isEmpty { await retryPendingSignOut() }
        while let running = s.enrollTask {
            _ = try? await running.value
            if s.enrollTask == running { s.enrollTask = nil }
        }
        guard current.key == key, current.live, current.token == startToken else { return (key, .failure(MessagesError.notSignedIn)) }
        // Ready, by this call's own earlier run or by the enrollment it waited for (the key came
        // while the person was deciding): a ready device never enrolls again, and never replaces.
        if s.stored?.enrolled == true, s.store != nil { return (key, .success(())) }
        if !replaceKey {
            let task = Self.$bound.withValue(key) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    Task<Void, any Error> {
                        do {
                            // Checked again where the work starts: nothing came between.
                            guard let active = self.scope, active.key == key else { throw MessagesError.notSignedIn }
                            try active.checkLive()
                            try await self.enroll(replaceKey: false, endedTokens: nil)
                        } catch {
                            // Before the next enrollment in line starts: the ask is on screen again.
                            self.restoreAsk(key: key)
                            throw error
                        }
                    }
                }
            }
            s.enrollTask = task
            defer { if s.enrollTask == task { s.enrollTask = nil } }
            do {
                try await task.value
                return (key, .success(()))
            } catch {
                return (key, .failure(error))
            }
        }

        guard let startStored = s.stored, !startStored.invalid, !startStored.banned, startStored.handle != nil
        else { return (key, .failure(MessagesError.notSignedIn)) }

        // Same actor turn as the "no enrollment running" check: install a reservation task in
        // `s.enrollTask` so any concurrent activation or enrollment waits on it while prechecks run.
        let gate = StartFreshReservation()
        let reservation = Self.$bound.withValue(key) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task<Void, any Error> { await gate.wait() }
            }
        }
        s.enrollTask = reservation
        defer {
            if s.enrollTask == reservation { s.enrollTask = nil }
            gate.release()
        }

        // The tokens for one more Start Fresh a day (auth §7.8), which the server reads only at the
        // limit: planned and read before anything changes (a device key, the enrollment's state, or
        // the session), so a Keychain that cannot say or an overflow that cannot be asked fails the
        // Start Fresh with nothing written (review rx-code7).
        let endedTokens: [Data]
        do {
            let driver = LifecycleDriver(engine: self, startFreshCheck: key)
            try await MessagesEngine.$bound.withValue(nil) {
                try await AccountLifecycle.run(.startFresh, on: driver)
            }
            guard let read = driver.startFreshTokens() else {
                return (key, .failure(MessagesError.notSignedIn))
            }
            endedTokens = read
        } catch {
            let surfacedError = Self.$bound.withValue(key) {
                let err = surfaced(error, token: startToken)
                if current.key == key, current.live, current.token == startToken,
                   current.stored?.invalid == false, current.stored?.banned == false
                {
                    if s.setupStep == .publishing || s.setupStep == .waitingForKey { setSetupStep(.keyMissing) }
                    restoreAsk(key: key)
                }
                return err
            }
            return (key, .failure(surfacedError))
        }

        // Revalidate after the suspending prechecks: key, liveness, token and not-ready must all
        // still hold before replacing the session (design §13 [r27, r28]).
        guard current.key == key, current.live, current.token == startToken,
              let revalidated = current.stored, !revalidated.invalid, !revalidated.banned, revalidated.handle != nil
        else {
            return (key, .failure(MessagesError.notSignedIn))
        }
        if revalidated.enrolled, current.store != nil {
            return (key, .success(()))
        }

        // One actor turn with no await: replace the session, install the enrollment task bound to
        // `new.key` in `new.enrollTask`, and release the reservation so waiters see the retired
        // old session instead of starting a second enrollment (design §3, §13 [r27, r28]).
        let new = replaceSession(.startFresh) { old, new in
            new.stored = old.stored
            new.token = old.token
            if let oldStore = old.store {
                new.store = SessionStore(base: oldStore.base)
                new.carryOwedWrites(from: old)
            }
            new.own = old.own
            new.deviceKey = old.deviceKey
            new.setupStep = old.setupStep
            new.keyWanted = old.keyWanted
        }
        let newKey = new.key
        let task = Self.$bound.withValue(newKey) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task<Void, any Error> {
                    do {
                        guard let active = self.scope, active.key == newKey else { throw MessagesError.notSignedIn }
                        if let store = active.store { await store.barrier() }
                        try active.checkLive()
                        try await self.enroll(replaceKey: true, endedTokens: endedTokens)
                        try active.checkLive()
                        self.setSetupProblem(nil)
                        self.emit(.joinedKey(self.holdsJoinedKey()))
                        self.startLoops()
                        // Ready by Start Fresh: this phone scans codes at once, as after any
                        // enrollment (a second phone signing in meanwhile is not told to update this one).
                        await self.reportJoinCapable()
                    } catch {
                        Self.logFailure("messages.enroll", error)
                        // The choice stays on screen after a failure (offline, a fresh sign-in
                        // needed), for the session that chose it only.
                        let surfacedError = self.surfaced(error, token: startToken)
                        if let active = self.scope, active.key == newKey, active.live,
                           active.token == startToken, active.stored?.invalid == false, active.stored?.banned == false
                        {
                            self.scheduleEnrollRetry(after: error)
                            if let apiError = error as? APIError, apiError.isUnknownOutcome {
                                self.setSetupProblem(apiError.status == nil ? .offline : .unreachable)
                            } else {
                                self.setSetupProblem(nil)
                            }
                            if active.setupStep == .publishing || active.setupStep == .waitingForKey {
                                self.setSetupStep(.keyMissing)
                            }
                            self.restoreAsk(key: newKey)
                        }
                        throw surfacedError
                    }
                }
            }
        }
        new.enrollTask = task
        if s.enrollTask == reservation { s.enrollTask = nil }
        gate.release()
        defer { if new.enrollTask == task { new.enrollTask = nil } }
        do {
            try await task.value
            return (newKey, .success(()))
        } catch {
            return (newKey, .failure(error))
        }
    }

    /// Publishes this device under the account: the first identity, a new device under the
    /// account key from iCloud Keychain, or a replaced identity. Then it opens the store and
    /// records the device there.
    ///
    /// Without the account key, setup first waits for iCloud Keychain to bring it (bounded),
    /// then stops at `.keyMissing` and asks. Only `replaceKey` (the person chose Set Up Again)
    /// makes a new key, and that key reaches iCloud Keychain only after the server took it
    /// (protocol §6 "Asking first", review B3).
    func enroll(replaceKey: Bool = false, endedTokens: [Data]? = nil) async throws {
        guard let s = scope, var session = s.stored, let token = s.token, let account = ID16(uuidString: session.accountID) else {
            throw MessagesError.notSignedIn
        }
        // Refuse enrollment while a deleted account's local erase is still owed for this folder
        // (design §7 F5, §13 [r31]), or while an enrolled device key or store open is unreadable.
        if deviceKeyUnreadable || storeOpenUnreadable || hasPendingFolderErase() {
            throw MessagesError.server(code: "keychain")
        }
        // Once asked, the ask stays on screen while the phone looks again (a return to Plain, a
        // launch): no spinner takes the choice away.
        let asked = session.keyAsked == true && !replaceKey && s.setupStep == .keyMissing
        if !asked { setSetupStep(.publishing) }
        if accountState.isReady { teamLogGate?.admit() }
        emit(.account(accountState))
        let current: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
        try s.checkLive()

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
        try s.checkLive()
        guard var stored = s.stored, stored.accountID == session.accountID, s.token == token else { throw MessagesError.notSignedIn }
        stored.deviceID = session.deviceID
        stored.enrollmentKey = session.enrollmentKey
        stored.enrollmentPrekeys = session.enrollmentPrekeys
        s.stored = stored
        saveSession()

        // The key iCloud Keychain holds that signs the server's list (it may hold others: keys
        // retired since, or one newer than this read); with no list yet, the one it holds.
        var accountKey = try serverHead.map { try config.secrets.accountKey(account, signing: $0.list.accountKey) }
            ?? config.secrets.accountKeys(account).first
        // This device's own copy (a key a scan brought, or one it made by Start Fresh) serves when
        // it is the one the server's list is signed by (key-recovery-design §7.3). A key a scan
        // brought serves only with a matching checkpoint in the live stored session and no
        // `joinRevoked` mark for it; one without (an orphan from an earlier sign-in) goes.
        let rawLocal = try config.secrets.localAccountKey(account)
        let local: LocalAccountKey?
        if let rawLocal, rawLocal.provenance == .joined, !isUsableJoinedKey(rawLocal.key.publicKey, for: account) {
            try? config.secrets.deleteLocalAccountKey(account)
            local = nil
        } else {
            local = rawLocal
        }
        if let local, let serverHead, local.key.publicKey == serverHead.list.accountKey,
           accountKey?.publicKey != serverHead.list.accountKey, !(replaceKey && local.provenance == .joined)
        {
            accountKey = local.key
        }
        // Signed out while the list was read: nothing below may write a key for this session.
        try s.checkLive()
        let pending = try config.secrets.pendingAccountKey(account)
        let pendingKey = pending?.key
        // A Start Fresh of this phone that the server took and that never settled (its answer
        // lost; a sign-out that could not ask kept it): its key serves when it signs the list,
        // whether or not this device is in it, and no second replacement is needed.
        var replacing = replaceKey
        if let pendingKey, let serverHead, serverHead.isSignedByOwnKey, pendingKey.publicKey == serverHead.list.accountKey,
           accountKey?.publicKey != pendingKey.publicKey
        {
            let held = try config.secrets.localAccountKey(account)
            if held?.key.publicKey != pendingKey.publicKey {
                try keepAsideBeforeReplacing(account, with: pendingKey)
                try config.secrets.storeMade(pendingKey, replacing: pending?.replaces ?? held?.key.publicKey ?? pendingKey.publicKey, account: account)
            }
            accountKey = pendingKey
            replacing = false
        } else if let serverHead, serverHead.isSignedByOwnKey, accountKey?.publicKey != serverHead.list.accountKey,
                  let kept = try config.secrets.keptAccountKey(account, signing: serverHead.list.accountKey)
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
                  try await headPassesJoinCheckpoint(serverHead, key: vouching, account: account, token: token)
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
                s.keyWanted = (account, serverHead.list.accountKey)
                accountKey = try await waitForAccountKey(account, serverHead.list.accountKey, asked: asked)
            }
            if let key = accountKey, key.publicKey == serverHead.list.accountKey, !replacing,
               try await headPassesJoinCheckpoint(serverHead, key: key, account: account, token: token) == false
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
                try saveEnrollmentPrekeys(prekeys)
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
                    try s.checkLive()
                    if s.stored?.keyAsked != true {
                        s.stored?.keyAsked = true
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
                let held = try usableLocalAccountKey(account)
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
                try saveEnrollmentPrekeys(prekeys)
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
                    try s.checkLive()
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
                    try s.checkLive()
                    if (try config.secrets.localAccountKey(account))?.key != newKey {
                        try keepAsideBeforeReplacing(account, with: newKey)
                        try config.secrets.storeMade(newKey, replacing: pending?.replaces ?? serverHead.list.accountKey, account: account)
                    }
                    try? config.secrets.deletePendingAccountKey(account)
                    return try await enroll(replaceKey: true, endedTokens: endedTokens)
                }
                // Signed out while the answer was on its way: this session writes nothing more.
                // The new key stays pending, unresolved; the sign-out's pass settles it with its
                // token while that still works (`settleUnresolvedKeys`).
                try s.checkLive()
                // The server's yes is a moment old, and another phone may have started fresh
                // since: the key reaches iCloud Keychain only once a list read now is signed by
                // it, as every key that goes there (a lost answer, a sign-out's pass). No answer:
                // it stays pending, and the next try reads the list first.
                // A list read now that this key does not sign (another phone's Start Fresh, or a
                // server showing an older or a broken list) proves nothing about the key the
                // server just took: it stays pending too, and the next look settles it by the
                // list then (a key that turns out replaced is kept until the next sign-in).
                let now: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
                try s.checkLive()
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
            if s.stored?.joinCheckpointVersion != nil { throw MessagesError.server(code: "join_checkpoint") }
            // So is one shown to a phone holding a key only it has (a Start Fresh still pending; a
            // key it made that iCloud Keychain does not hold): replacing needed a list, and that
            // key may sign it. A first key now would see it deleted once the server says yes.
            let unsettledHere = (try config.secrets.localAccountKey(account)).map {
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
            try saveEnrollmentPrekeys(prekeys)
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
        try s.checkLive()

        // The store: a new one, or the one this phone kept (a returning device keeps its
        // history; its queue numbers start again under the new device id).
        let rawOpened: MessagesStore?
        let store: SessionStore
        if let existing = s.store {
            rawOpened = nil
            store = existing
        } else {
            let raw = try openStore(expectedAccount: account)
            rawOpened = raw
            s.provisionalStores.append(raw)
            store = SessionStore(base: raw)
        }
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
        do {
            try await store.write { db in
                // Independently reject a database whose `account` row belongs to another account
                // before writing anything or upserting over it (C6/A5).
                if let existingAccount = try String.fetchOne(db, sql: "SELECT account_id FROM account WHERE id = 1"),
                   existingAccount != account.uuidString
                {
                    throw MessagesError.server(code: "store_account_mismatch")
                }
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
        } catch {
            if let rawOpened, let idx = s.provisionalStores.firstIndex(where: { $0 === rawOpened }) {
                s.provisionalStores.remove(at: idx)
                rawOpened.close()
            }
            throw error
        }
        // The key this account had here: from the store, as a new session starts with no pin in memory.
        let keyBefore = rawOpened != nil ? nil : (try? await store.read { db in
            try Data.fetchOne(db, sql: "SELECT trust_record FROM contact WHERE account_id = ? AND trust_record IS NOT NULL", arguments: [account.uuidString])
        }).flatMap { $0 }.flatMap { try? ContactTrust(record: $0) }?.pinnedKey
        if let hook = enrollAfterStoreWrite { await hook() }
        do { try s.checkLive() } catch {
            // Retired while the store was written: close only this enrollment's provisional handle
            // and never remove files on disk (design §4 [r2]).
            if let rawOpened, let idx = s.provisionalStores.firstIndex(where: { $0 === rawOpened }) {
                s.provisionalStores.remove(at: idx)
                rawOpened.close()
            }
            throw error
        }
        if let rawOpened {
            s.provisionalStores.removeAll { $0 === rawOpened }
        }
        s.store = store
        s.deviceKey = key
        s.own = OwnIdentity(account: account, device: device, handle: session.handle)
        s.trust = s.trust.owed()
        resetTyping()
        s.chains = [:]
        s.offered = [:]
        s.dataKeys = nil
        s.lastSettings = nil
        // On the same store, a record seen and not stored yet is still the newest one.
        // One written under another key of the account is not.
        if rawOpened != nil || replacing || keyBefore != signed.list.accountKey { s.seenSettings = nil }
        s.lastGalleryPinMs = 0
        // The own account's pin: the list this device just signed or found.
        guard case .decided = await settleTrust([TrustItem(account: account, event: .enrolled(chain[0]))])[0] else {
            try s.checkLive()
            throw StoreWriteFailed()
        }
        // The account's profile before the account shows as ready (protocol §9A): the name and
        // photo are there before anything asks for them.
        // The session may have changed while this enrollment waited (a profile saved, a session
        // ended): only the enrollment's own fields are written onto the current one.
        try s.checkLive()
        guard var current = s.stored, current.accountID == session.accountID else { throw MessagesError.notSignedIn }
        current.deviceID = session.deviceID
        current.enrollmentKey = session.enrollmentKey
        s.stored = current
        await syncProfile(force: true)
        try s.checkLive()
        guard var latest = s.stored, latest.accountID == session.accountID else { throw MessagesError.notSignedIn }
        latest.enrolled = true
        latest.enrollmentKey = nil
        latest.enrollmentPrekeys = nil
        latest.keyAsked = nil
        s.keyWanted = nil
        s.stored = latest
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
        await refreshCountdownWorkLive(in: store.base, account: account, accountTag: enrolledTag)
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
    private func waitForAccountKey(_ account: ID16, _ wanted: Bytes32, asked: Bool) async throws -> AccountKey? {
        guard let s = scope else { throw MessagesError.notSignedIn }
        let deadline = nowMs + UInt64(asked ? 0 : max(0, config.accountKeyWait) * 1000)
        if !asked { setSetupStep(.waitingForKey) }
        while true {
            if let key = try config.secrets.accountKey(account, signing: wanted) {
                setSetupStep(.publishing)
                return key
            }
            guard nowMs < deadline else { return nil }
            await config.sleep(config.accountKeyPoll)
            try s.checkLive()
        }
    }

    /// A failed enrollment of a phone that was asked (Start Fresh without the network, a refused
    /// request): the ask is back, with its action, and the phone looks for the key again unless
    /// it is already here (then the failure was not for lack of it, and the retry or the next
    /// return to Plain tries again; a watch would ask the server every two seconds).
    func restoreAsk(key: SessionKey) {
        guard current.key == key, current.live else { return }
        Self.$bound.withValue(key) {
            guard let s = scope, let session = s.stored, session.keyAsked == true, !session.enrolled, !session.invalid, !session.banned else { return }
            if s.setupStep == .publishing || s.setupStep == .waitingForKey { setSetupStep(.keyMissing) }
            guard s.setupStep == .keyMissing, let wanted = s.keyWanted else { return }
            if (try? config.secrets.accountKey(wanted.account, signing: wanted.key)) != nil { return }
            watchForAccountKey()
        }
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
        guard let s = scope, s.keyWatch == nil, let wanted = s.keyWanted else { return }
        let key = Self.bound ?? current.key, poll = config.accountKeyPoll, sleep = config.sleep
        s.keyWatch = LifecycleGateContext.$heldEngines.withValue([]) {
            Task { [weak self] in
                while true {
                    await sleep(poll)
                    guard !Task.isCancelled, let self else { return }
                    let keepGoing = Mutex(false)
                    await self.inSession(key) {
                        if await self.accountKeyWatchStep(account: wanted.account, key: wanted.key) {
                            keepGoing.withLock { $0 = true }
                        }
                    }
                    guard keepGoing.withLock({ $0 }) else { return }
                }
            }
        }
    }

    /// One look of the watch. False when it is over: the ask is gone, or the key came.
    private func accountKeyWatchStep(account: ID16, key wanted: Bytes32) async -> Bool {
        guard let s = scope, active, !updateRequired, s.token != nil, s.setupStep == .keyMissing, let session = s.stored,
              !session.enrolled, !session.invalid, !session.banned, s.keyWanted?.account == account, s.keyWanted?.key == wanted
        else {
            scope?.keyWatch = nil
            return false
        }
        // Start Fresh is under way: its answer decides.
        guard s.enrollTask == nil else { return true }
        guard (try? config.secrets.accountKey(account, signing: wanted)) != nil else { return true }
        s.keyWatch = nil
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
        invalidateAccountKeyCache()
        // In iCloud Keychain now: no copy kept apart is needed.
        try? config.secrets.delete(.keptAccountKey(account, key.publicKey))
        if let retiring, retiring != key.publicKey { try? config.secrets.forgetRetiredAccountKey(retiring, account: account) }
        if (try? config.secrets.pendingAccountKey(account))??.key.publicKey == key.publicKey {
            try? config.secrets.deletePendingAccountKey(account)
        }
    }

    /// The enrollment's prekeys are kept with the session before they are sent: a lost answer
    /// then still knows what the server holds (review M13).
    private func saveEnrollmentPrekeys(_ prekeys: [SignedPrekey]) throws {
        guard let s = scope else { throw MessagesError.notSignedIn }
        try s.checkLive()
        s.stored?.enrollmentPrekeys = prekeys.map { SavedPrekey(pk: $0.pk, sig: $0.sig) }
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
        guard let s = scope else { return false }
        // One at a time. A caller while one runs waits for it, and for the pass it runs again
        // for that caller, so an enrollment still goes online only once the list was taken.
        // The answer is the awaited task's own: a sync started after this one ended and before
        // this caller resumed never changes it (review round 42).
        if let running = s.blocksSync {
            s.blocksSyncAgain = true
            let applied = await running.value
            if let work = blocksSyncAfterWait { await work() }
            return applied
        }
        let key = s.key
        let sync = Self.$bound.withValue(key) {
            Task { await self.runBlocksSyncs(token: token) }
        }
        s.blocksSync = sync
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
        guard let s = scope else { return false }
        var token = token
        while true {
            s.blocksSyncAgain = false
            // A block or unblock made here, or a `block` row, while the list was on its way would
            // be undone by that older list: the list is read again (at most three times).
            var applied = false
            passes: for _ in 0..<3 {
                let changes = s.blockChanges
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
            guard s.live, s.blocksSyncAgain, let current = s.token else {
                s.blocksSync = nil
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
        guard let s = scope, s.blocksRetry == nil else { return }
        let key = Self.bound ?? current.key, sleep = config.sleep
        s.blocksRetry = LifecycleGateContext.$heldEngines.withValue([]) {
            Task { [weak self] in
                await sleep(FixedChoices.messagesWriteRetryDelay)
                guard !Task.isCancelled, let self else { return }
                await self.inSession(key) { await self.retryBlocksSync() }
            }
        }
    }

    private func retryBlocksSync() async {
        guard let s = scope, !Task.isCancelled else { return }
        s.blocksRetry = nil
        guard blocksSyncOwed else { return }
        // The session file does not hold the owed sync yet: written again, and again after a
        // rest until it holds, so a relaunch still sends it.
        if !s.blocksOwedSaved {
            s.blocksOwedSaved = saveSession()
            if !s.blocksOwedSaved { scheduleBlocksRetry() }
        }
        // Away from Plain, the owed sync itself waits for the next connect (`didConnect`). While
        // a sync runs, it is left alone: its own failure owes the next one, so retries never
        // wait on it or pile up behind a slow network.
        guard active, s.blocksSync == nil, let token = s.token else { return }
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
        guard let s = scope, let startStore = s.store else { return .failed }
        let answer: Wire.BlocksResponse
        do { answer = try await api.call("GET", "/v1/blocks", token: token) } catch {
            handleSessionError(error, token: token)
            if s.live, s.token == token { blocksSyncOwed = true }
            return .failed
        }
        guard s.live, s.token == token, let readStore = s.store, startStore.sameLease(readStore) else { return .failed }
        guard blocksSettled(since: changes) else { return .again }
        let server = Set(answer.accounts.map(\.uuidString))
        // This phone's blocks and the last restore it saw, in one read. A read that fails ends
        // this sync's block step: nothing is pushed, deleted or marked, and it goes again after a
        // rest. Read as empty, a restore's lost blocks would not go back up, the restore would be
        // marked seen, and the next sync would delete them here: a blocked person unblocked.
        let held: (local: Set<String>, seen: UInt64?)
        do {
            held = try await readStore.read { db in
                let local = Set(try String.fetchAll(db, sql: "SELECT account_id FROM block"))
                let seen = try db.engineValue("blocks.restores").flatMap { UInt64(String(decoding: $0, as: UTF8.self)) }
                return (local, seen)
            }
        } catch {
            Self.logFailure("messages.syncBlocksRead", error)
            // A late failure of a session that ended owes the new one nothing.
            if s.live, s.token == token { retryBlocksSyncLater() }
            return .failed
        }
        guard s.live, s.token == token else { return .failed }
        let local = held.local, seen = held.seen
        let restored = answer.restores.map { now in seen.map { now > $0 } ?? (now > 0) } ?? true
        var pushed = Set<String>()
        if restored {
            for account in local.subtracting(server) {
                // An unblock made meanwhile is never put back from this older snapshot.
                guard s.live, s.token == token else { return .failed }
                guard blocksSettled(since: changes) else { return .again }
                do {
                    try await api.run("PUT", "/v1/blocks/\(account)", token: token)
                    pushed.insert(account)
                } catch {
                    handleSessionError(error, token: token)
                    // Kept here: the next read of the list tries again.
                    if error.isUnknownOutcome {
                        if s.live, s.token == token { blocksSyncOwed = true }
                        return .failed
                    }
                }
            }
        }
        guard s.live, s.token == token, let writeStore = s.store, startStore.sameLease(writeStore) else { return .failed }
        let now = nowMs
        let gone = restored ? [] : local.subtracting(server)
        let team = config.plainTeam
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
        guard s.live, s.token == token, let writeStore = s.store, startStore.sameLease(writeStore) else { return .failed }
        guard blocksSettled(since: changes) else { return .again }
        // Not stored: the list is read again after a rest, so a block made on another phone is
        // never left out here.
        guard let appliedCutLcs = await writeStore.attempt("messages.syncBlocks", { db -> [String: Int64] in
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
                if let team, ID16(uuidString: account) == team {
                    try Self.teamForgetBlocked(nowMs: now, in: db)
                    try Self.withdrawTeamBodies(team: team, serverSince: nil, nowMs: now, in: db)
                }
            }
            for account in gone { try db.execute(sql: "DELETE FROM block WHERE account_id = ?", arguments: [account]) }
            if let restores = answer.restores { try db.setEngineValue("blocks.restores", Data(String(restores).utf8)) }
            return applied
        }) else {
            if s.live, s.token == token { retryBlocksSyncLater() }
            return .failed
        }
        for account in sortedMissing {
            if let prepared = preparedCutsSnapshot[account], let cutLc = appliedCutLcs[account] {
                finishBlockCutJournalSync(accountTag: prepared.accountTag, cutLc: cutLc)
            }
        }
        guard s.live, s.token == token else { return .failed }
        blocksSyncOwed = false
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
        guard let s = scope, !s.prekeyUpkeep, s.stored?.enrolled == true, let startStore = s.store, let own = s.own,
              let deviceKey = s.deviceKey, let token = s.token
        else { return }
        s.prekeyUpkeep = true
        defer { s.prekeyUpkeep = false }
        do {
            let now = nowMs
            struct Stored: Sendable {
                let id: Data, pub: Data, notBefore: Int64, notAfter: Int64, state: Int64, watermark: Int64?, pk: Data?, sig: Data?
            }
            let rows = try await startStore.read { db in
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
            if s.live, s.enrollTask == nil, s.stored?.enrolled == true, startStore.sameLease(s.store) {
                for id in (try? config.secrets.prekeyIDs()) ?? [] where !known.contains(id) {
                    s.prekeyCache.removeValue(forKey: id)
                    try? config.secrets.delete(.prekey(id))
                }
            }
            guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return }
            let committed = try await readStore.read { db in try db.int("SELECT queue_committed FROM account WHERE id = 1") ?? 0 }
            guard s.live else { return }
            let version = s.trust[own.account]?.head.list.version ?? 1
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
                    guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
                    try await writeStore.write { db in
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
            guard s.live, let activeStore = s.store, startStore.sameLease(activeStore) else { return }
            let deletable = PrekeyRules.deletable(held: held, retired: retired, queueCommitted: UInt64(committed), nowMs: now)
            if !deletable.isEmpty {
                for id in deletable {
                    s.prekeyCache.removeValue(forKey: id)
                    try? config.secrets.delete(.prekey(id))
                }
                try await activeStore.write { db in
                    for id in deletable { try db.execute(sql: "UPDATE own_prekey SET state = 2 WHERE prekey_id = ?", arguments: [id.bytes]) }
                }
            }
            guard s.live, s.token == token, s.stored != nil, startStore.sameLease(s.store) else { return }
            let fresh = try makePrekeys(account: own.account, device: own.device, listVersion: version, key: deviceKey, existing: existing)
            let upload = Array((pending + fresh).prefix(MessagesRules.maxPrekeyUpload))
            guard !upload.isEmpty else { return }
            // A sign-in or erase meanwhile: these keys belong to a device that is gone.
            guard s.live, s.token == token, s.stored != nil, let prekeyStore = s.store, startStore.sameLease(prekeyStore) else {
                for p in fresh {
                    s.prekeyCache.removeValue(forKey: p.prekey.prekeyID)
                    try? config.secrets.delete(.prekey(p.prekey.prekeyID))
                }
                return
            }
            if !fresh.isEmpty {
                try await prekeyStore.write { db in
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
            guard s.live, s.token == token else { return }
            do {
                try await api.run(
                    "POST", "/v1/devices/me/prekeys", token: token, body: Wire.PrekeysRequest(prekeys: upload.map(Wire.SignedPK.init))
                )
            } catch let error as APIError where !error.isUnknownOutcome && error.status != 401 && error.status != 403 && error.status != 429 {
                // Refused for good (a window that overlaps one the server holds): this upkeep's
                // new keys are dropped; the next makes keys for whatever windows are still free.
                // Keys sent before stay pending: an earlier answer may have been lost after the
                // server took them.
                guard s.live, let dropStore = s.store, startStore.sameLease(dropStore) else { throw error }
                let dropped = fresh.filter { p in upload.contains { $0.prekey.prekeyID == p.prekey.prekeyID } }
                for p in dropped {
                    s.prekeyCache.removeValue(forKey: p.prekey.prekeyID)
                    try? config.secrets.delete(.prekey(p.prekey.prekeyID))
                }
                try await dropStore.write { db in
                    for p in dropped { try db.execute(sql: "DELETE FROM own_prekey WHERE prekey_id = ? AND state = ?", arguments: [p.prekey.prekeyID.bytes, Self.prekeyPending]) }
                }
                throw error
            }
            guard s.live, let finalStore = s.store, startStore.sameLease(finalStore) else { return }
            try await finalStore.write { db in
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
        await withSession(orElse: ()) {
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
                    MessagesEngine.$bound.withValue(nil) {
                        Task { await self.registerPushToken(latest.token, sandbox: latest.sandbox) }
                    }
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
    }

    // MARK: Setup choices (review B3)

    /// Set Up Again: a new account key for this account, after the person chose it. A sign-in
    /// that is not fresh throws `.reauthRequired`; the Passport reauthenticates and calls again.
    func replaceAccountKey() async throws {
        await boot()
        try await withReplacingSession {
            guard let s = scope, let session = s.stored, s.token != nil, !session.invalid, !session.banned, session.handle != nil else {
                throw MessagesError.notSignedIn
            }
            guard !deviceKeyUnreadable, !storeOpenUnreadable else {
                throw MessagesError.server(code: "keychain")
            }
            let startKey = s.key
            // Only while setting up: a ready device never replaces (it would enroll a second device).
            guard !session.enrolled || s.store == nil else { return startKey }
            let (newKey, result) = await runEnrollment(replaceKey: true)
            try result.get()
            return newKey
        }
    }

    /// Try Again (too many devices): setup runs once more.
    func retrySetup() async {
        await boot()
        await withSession(orElse: ()) {
            setSetupStep(.publishing)
            emitAccount()
            await resume()
        }
    }

    func clearSessionEnd() async {
        await withSession(orElse: ()) {
            endNotice = nil
            if session?.ended != nil {
                session?.ended = nil
                saveSession()
            }
            emit(.sessionEnd(nil))
        }
    }

    // MARK: Background (account minors: prekeys refreshed only while Plain is open)

    /// A background wake: a sign-out to finish, and prekeys kept ahead. No stream, no queue.
    /// Never finishes a remembered explicit Sign Out or runs account work while quarantined
    /// (only foreground activation finishes a remembered Sign Out; round 15, item 1).
    func backgroundRefresh() async {
        let wasBooted = booted
        await boot()
        if signOutQuarantined { return }
        if wasBooted || hasUnresolvedSignOutState || cachedPendingSignOutIntent != nil
            || pendingSignOutIntentClearOwed
        {
            await reconcileSessionItem(finishPendingSignOut: false)
        }
        if signOutQuarantined { return }
        await retryPendingSignOut()
        await withSession(orElse: ()) {
            guard let session, session.enrolled, !session.invalid, !session.banned, store != nil else { return }
            await maintainPrekeys()
            // The Share sheet's list, fresh for when Plain was not opened in a while (cheap: one
            // read and one small file).
            await writeTrustSnapshotIfNeeded(force: true)
        }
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
    /// Durable owner of `pending-signout-intent`: the account id and session token id
    /// (`AccountLifecycle.tokenID(of:)`) of the exact session that requested Sign Out (round 14, B1),
    /// plus consecutive transient seal-failure counts per `history_out` record id hex (round 14b).
    struct PendingSignOutIntent: Codable, Equatable, Sendable {
        var accountID: String
        var tokenID: String
        var sealFailures: [String: Int]

        /// Resets any persisted seal-failure count outside `0...FixedChoices.unsendableHistoryRowSealAttempts`
        /// to `0` so malformed counts never trap or serve as evidence to drop a row (round 15, item 7).
        nonisolated static func sanitizedSealFailures(_ raw: [String: Int]) -> [String: Int] {
            let maxAttempts = max(1, FixedChoices.unsendableHistoryRowSealAttempts)
            var out: [String: Int] = [:]
            out.reserveCapacity(raw.count)
            for (key, value) in raw {
                out[key] = (0...maxAttempts).contains(value) ? value : 0
            }
            return out
        }

        init(accountID: String, tokenID: String, sealFailures: [String: Int] = [:]) {
            self.accountID = accountID
            self.tokenID = tokenID
            self.sealFailures = sealFailures
        }

        private enum CodingKeys: String, CodingKey {
            case accountID, tokenID, sealFailures
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            accountID = try container.decode(String.self, forKey: .accountID)
            tokenID = try container.decode(String.self, forKey: .tokenID)
            let decodedFailures = try container.decodeIfPresent([String: Int].self, forKey: .sealFailures) ?? [:]
            sealFailures = Self.sanitizedSealFailures(decodedFailures)
        }

        func matchesOwner(_ other: PendingSignOutIntent) -> Bool {
            accountID == other.accountID && tokenID == other.tokenID
        }
    }

    private enum SignOutLifecycleError: Error {
        case pendingInventoryUnreadable
    }

    /// Thrown by `accountDataLeftovers()` when reading `history_out` fails (database/I/O error) or
    /// sealing a `history_out` row hits a non-deterministic error under the consecutive-attempt
    /// bound, so Sign Out defers in progress (`.loading`) and retries on recovery rather than
    /// dropping unsynced history rows (round 14, B4; round 14b).
    enum SignOutLeftoversError: Error, Equatable, Sendable {
        case historyOutReadFailed
        case historyOutSealFailed(sealFailures: [String: Int])
        case accountMismatch
    }

    /// True when sealing a `history_out` row failed for a deterministic reason belonging to the
    /// record or parameters themselves (the record can never be sealed on retry), rather than a
    /// transient crypto failure (round 14b).
    nonisolated static func isDeterministicSealFailure(_ error: any Error) -> Bool {
        if error is AccountData.SealError {
            return true
        }
        if let cryptoError = error as? CryptoKitError {
            switch cryptoError {
            case .incorrectKeySize, .incorrectParameterSize:
                return true
            default:
                return false
            }
        }
        return false
    }

    func signOut() async throws {
        let wasBooted = booted
        await boot()
        let startKey = current.key
        // A repeated explicit `signOut()` while an intent is already remembered for this session
        // joins it without starting a new attempt, changing seal counts, or doing work (round 15, item 1).
        if signOutQuarantined {
            if let running = pendingSignOutIntentTask {
                await running.value
            }
            if current.key == startKey, current.live, signOutQuarantined {
                applySignOutQuarantine(for: startKey)
            }
            return
        }
        if wasBooted || hasUnresolvedSignOutState || cachedPendingSignOutIntent != nil
            || pendingSignOutIntentClearOwed
        {
            await reconcileSessionItem(finishPendingSignOut: false)
        }
        // The session changed while waiting on reconciliation: never sign out a successor session.
        guard current.key == startKey, current.live else {
            return
        }
        if signOutQuarantined {
            if let running = pendingSignOutIntentTask {
                await running.value
            }
            if current.key == startKey, current.live, signOutQuarantined {
                applySignOutQuarantine(for: startKey)
            }
            return
        }
        let ownerRead = currentSignOutIntentOwnerThreeWay()
        let clearsBefore = pendingSignOutIntentClears
        // When the current session's owner cannot be established (`session.json` unreadable, or an
        // older session without `tokenID` whose Keychain `.session` read failed), Sign Out never
        // remembers an ownerless intent, never quarantines, and never erases: fail visibly with
        // the existing retryable Keychain error (round 16, items 2 & 3).
        if case .unreadable = ownerRead {
            throw MessagesError.server(code: "keychain")
        }
        // Boot ownership or pending-sign-out reconciliation is still unresolved (Q2):
        // when the owner IS established (e.g. modern `session.json` with `tokenID` while `.session`
        // is unreadable), remember the owner-bound intent and quarantine; otherwise fail visibly.
        if hasUnresolvedSignOutState {
            guard case .owned(let owner) = ownerRead else {
                throw MessagesError.server(code: "keychain")
            }
            rememberPendingSignOutIntent(owner)
            applySignOutQuarantine(for: startKey)
            return
        }
        let outcome = try await performExplicitSignOut(deferOnUnreadableHistory: true)
        if case .deferred(let updatedSealFailures) = outcome {
            if current.key == startKey, current.live, pendingSignOutIntentClears == clearsBefore {
                let latestOwnerRead = currentSignOutIntentOwnerThreeWay()
                let effectiveOwner: PendingSignOutIntent?
                if case .owned(let latest) = latestOwnerRead {
                    effectiveOwner = latest
                } else if case .owned(let initial) = ownerRead {
                    effectiveOwner = initial
                } else {
                    effectiveOwner = nil
                }
                guard let effectiveOwner else {
                    throw MessagesError.server(code: "keychain")
                }
                rememberPendingSignOutIntent(effectiveOwner, sealFailures: updatedSealFailures)
                applySignOutQuarantine(for: startKey)
            } else {
                Self.log.info("messages.pendingSignOut skipped re-arm after session change or clear")
            }
        } else {
            await waitForCountdownSignOut()
        }
    }

    /// Performs a fresh three-way read of `signouts.json` (preserving the malformed-vs-unreadable
    /// split via `readPendingSignOutIDs()`) and Keychain `.signOutToken` inventory before explicit
    /// Sign Out commits or erases (round 14, B3). Returns `false` and marks
    /// `pendingSignOutsUnreadable = true` when either read is unreadable.
    private func verifyPendingSignOutReadsFresh(expectedKey: SessionKey) -> Bool {
        guard current.key == expectedKey, current.live else { return false }
        do {
            _ = try readPendingSignOutIDs()
        } catch {
            if current.key == expectedKey, current.live {
                pendingSignOutsUnreadable = true
            }
            return false
        }
        switch config.secrets.readSignOutTokenIDsThreeWay() {
        case .present, .absent:
            return true
        case .unreadable:
            if current.key == expectedKey, current.live {
                pendingSignOutsUnreadable = true
            }
            return false
        }
    }

    private enum ExplicitSignOutOutcome {
        case completed
        case deferred(sealFailures: [String: Int]?)
    }

    /// Runs explicit Sign Out inside `withReplacingSession`. Returns `.deferred` when Sign Out was
    /// deferred before committing or erasing (unresolved boot state, fresh unreadable pending
    /// sign-out list/Keychain inventory, or a `history_out` database read or transient seal failure)
    /// so the caller keeps the pending/in-progress face and retries on recovery.
    private func performExplicitSignOut(deferOnUnreadableHistory: Bool) async throws -> ExplicitSignOutOutcome {
        var outcome: ExplicitSignOutOutcome = .completed
        try await withReplacingSession {
            let startKey = scope?.key ?? current.key
            if hasUnresolvedSignOutState {
                outcome = .deferred(sealFailures: nil)
                return startKey
            }
            if current.stored != nil, !verifyPendingSignOutReadsFresh(expectedKey: startKey) {
                outcome = .deferred(sealFailures: nil)
                return startKey
            }
            let held = token
            // A key a scan brought leaves the Keychain with Sign Out, not after it (§7.3: the phone
            // may be borrowed, and put away the moment it says signed out). What still needs it (the
            // settings, sealed under it as they go; the removal from the list, signed with it) gets a
            // copy in memory, for this launch only: quit before it went, and it is dropped with the
            // key. What is sealed already waits on disk with the sign-out, as any phone's.
            let joinedKey: AccountKey?
            do {
                if let account = session.flatMap({ ID16(uuidString: $0.accountID) }),
                   let local = try usableLocalAccountKey(account),
                   local.provenance == .joined
                {
                    joinedKey = try readOwnAccountKey(account)
                } else {
                    joinedKey = nil
                }
            } catch let error as MessagesError {
                throw error
            } catch {
                throw MessagesError.server(code: "keychain")
            }
            var leftovers: SignOutLeftovers?
            if held != nil {
                await flushBeforeSignOut()
                guard current.key == startKey, current.live else {
                    throw MessagesError.server(code: "superseded")
                }
                do {
                    leftovers = try await accountDataLeftovers()
                } catch SignOutLeftoversError.historyOutReadFailed where deferOnUnreadableHistory {
                    outcome = .deferred(sealFailures: nil)
                    return startKey
                } catch SignOutLeftoversError.historyOutSealFailed(let sealFailures) where deferOnUnreadableHistory {
                    outcome = .deferred(sealFailures: sealFailures)
                    return startKey
                } catch let error as MessagesError {
                    throw error
                } catch {
                    throw MessagesError.server(code: "keychain")
                }
            }
            // Reconcile armed countdown records against what rang while Plain was away while the
            // account store is still open, BEFORE destructive lifecycle steps remove it (L2 r1 #5).
            await reconcileCountdownsBeforeSignOut()
            guard current.key == startKey, current.live else {
                throw MessagesError.server(code: "superseded")
            }
            if current.stored != nil, !verifyPendingSignOutReadsFresh(expectedKey: startKey) {
                outcome = .deferred(sealFailures: nil)
                return startKey
            }
            // The session check, removal capture, planning, and erase all run atomically inside the
            // lifecycle gate so a sign-in overtaking Sign Out never has its new session erased
            // (review rx-adv9, round 25 blocking 1).
            let heldID = held.flatMap(Base64URL.decode).flatMap(AccountLifecycle.tokenID(of:))
            let signOutAccount = session?.accountID ?? leftovers?.account
            let signOutLeftovers: LifecycleSignOutLeftovers? = if let heldID, let signOutAccount {
                LifecycleSignOutLeftovers(id: heldID, account: signOutAccount, leftovers: leftovers, joinedKey: joinedKey)
            } else {
                nil
            }
            let hasExistingLeftovers = heldID.map { hasLeftovers($0) } ?? false
            let driver = LifecycleDriver(
                engine: self,
                signOutLeftovers: signOutLeftovers,
                expectedKey: startKey,
                signOutJoinedKey: leftovers == nil ? joinedKey : nil,
                captureDeviceRemoval: leftovers == nil && !hasExistingLeftovers
            )
            do {
                try await MessagesEngine.$bound.withValue(nil) {
                    try await AccountLifecycle.run(.signOut, on: driver)
                }
            } catch SignOutLifecycleError.pendingInventoryUnreadable {
                outcome = .deferred(sealFailures: nil)
                return startKey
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
            guard let erasedKey = driver.replacedKey() else {
                return current.key
            }
            let removal = driver.capturedDeviceRemoval()
            var joined: JoinedLeftovers?
            if let joinedKey, let unsaved = driver.signOutUnsaved(), let held {
                joined = JoinedLeftovers(left: unsaved, token: held, key: joinedKey)
            }
            let sentJoined = joined
            leavingTask = MessagesEngine.$bound.withValue(nil) {
                MessagesEngine.$signOutRetry.withValue(false) {
                    LifecycleGateContext.$heldEngines.withValue([]) {
                        Task { await self.retryPendingSignOut(removing: removal, sending: sentJoined) }
                    }
                }
            }
            return erasedKey
        }
        return outcome
    }

    /// Completes a remembered explicit Sign Out intent once boot ownership and pending-sign-out
    /// reconciliation have resolved (Q2, Q3; round 14, B1/B2; round 15). Concurrent callers share
    /// the single in-flight pass.
    func finishPendingSignOutIntent() async {
        if let running = pendingSignOutIntentTask {
            await running.value
            return
        }
        guard signOutQuarantined, !hasUnresolvedSignOutPreStoreState, current.stored != nil else { return }
        let task = MessagesEngine.$bound.withValue(nil) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task { await self.performPendingSignOutIntent() }
            }
        }
        pendingSignOutIntentTask = task
        await task.value
        if pendingSignOutIntentTask == task { pendingSignOutIntentTask = nil }
    }

    private func performPendingSignOutIntent() async {
        guard signOutQuarantined, !hasUnresolvedSignOutPreStoreState, current.stored != nil else { return }
        guard let matchedOwner = currentSignOutIntentOwner(),
              !pendingSignOutIntentClearOwed,
              cachedPendingSignOutIntent?.matchesOwner(matchedOwner) == true
        else { return }
        let originKey = current.key
        let clearsBefore = pendingSignOutIntentClears
        await Self.$signOutRetry.withValue(true) {
            // Re-resolve any transient store-open or device-key failure under the `signOutRetry`
            // bypass before checking the full readable-state predicate, so activation 2 is never
            // wedged by a failure from activation 1 (round 16, item 1).
            if current.key == originKey, current.live {
                if current.stored?.enrolled == true {
                    if current.store == nil {
                        await openEnrolledStore()
                    } else {
                        deviceKeyUnreadable = false
                        storeOpenUnreadable = false
                    }
                } else {
                    deviceKeyUnreadable = false
                    storeOpenUnreadable = false
                }
            }
            guard current.key == originKey, current.live else { return }
            guard !hasUnresolvedSignOutState else {
                if pendingSignOutIntentClears == clearsBefore {
                    rememberPendingSignOutIntent(matchedOwner)
                    applySignOutQuarantine(for: originKey)
                }
                return
            }
            do {
                let outcome = try await performExplicitSignOut(deferOnUnreadableHistory: true)
                if case .deferred(let updatedSealFailures) = outcome {
                    if current.key == originKey, current.live, pendingSignOutIntentClears == clearsBefore {
                        rememberPendingSignOutIntent(matchedOwner, sealFailures: updatedSealFailures)
                        applySignOutQuarantine(for: originKey)
                    } else {
                        Self.log.info("messages.pendingSignOut skipped re-arm after session change or clear")
                    }
                }
            } catch {
                Self.logFailure("messages.pendingSignOut", error)
                if current.key == originKey, current.live, pendingSignOutIntentClears == clearsBefore {
                    rememberPendingSignOutIntent(matchedOwner)
                    applySignOutQuarantine(for: originKey)
                } else {
                    Self.log.info("messages.pendingSignOut skipped re-arm after error on retired or cleared session")
                }
            }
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
    /// Refuses any token belonging to the currently live session unless `allowCurrentSession` is
    /// explicitly set by `.signOut` (C4/A2).
    @discardableResult
    func keepPendingSignOut(_ raw: Data, id: ID16, allowCurrentSession: Bool = false) throws -> Bool {
        if !allowCurrentSession, isCurrentSessionToken(raw: raw, id: id) {
            return false
        }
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
        // Carry foreground retry permission only while `flushBeforeSignOut` is waiting on `flush`.
        // Once the deadline expires or `flush` finishes, removing `retryFlushID` closes the single
        // API token fence for any outliving flush work or scheduled retries (round 16, item 6).
        let retryFlushID: UUID?
        if Self.signOutRetry {
            let id = UUID()
            activeSignOutRetryFlushes.insert(id)
            retryFlushID = id
        } else {
            retryFlushID = nil
        }
        defer {
            if let retryFlushID { activeSignOutRetryFlushes.remove(retryFlushID) }
        }
        let flush = MessagesEngine.$signOutRetryFlushID.withValue(retryFlushID) {
            Task {
                let pending = await self.pendingSettings()
                if !pending.isEmpty { await self.syncSettings() }
                await self.flushHistory(evenIfStopped: true, flushSessionLeftovers: false)
                let profilePending = await self.session?.profilePending
                if profilePending == .saved { await self.syncProfile(force: true) }
            }
        }
        signOutFlushTask = flush
        let wait = config.signOutFlushWait
        var deadline: Task<Void, Never>?
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let first = FirstToEnd(done)
            Task { await flush.value; first.end() }
            deadline = Task {
                try? await Task.sleep(for: .seconds(wait))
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
        /// History records that never went up (from `history_out` and rows still waiting in
        /// `history_seed`), sealed under the account's key and sent only with that account's own
        /// sign-out token, so no other account reads or sends them.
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
        /// True when settings and profile in this file came from a live-session capture (such as
        /// damaged-ledger recovery keeping the session signed in), so the live sender
        /// (`flushCurrentSessionLeftovers`) may send them. Nil/false for Sign Out or switch
        /// captures; optional so older files decode.
        var liveOwned: Bool?

        struct SealedRecord: Codable, Sendable, Equatable {
            var id: Data
            var blob: Data
        }

        var isEmpty: Bool { settings.isEmpty && records.isEmpty && forget.isEmpty && profile == nil }
    }

    /// The leftovers of this phone's account data, sealed; nil when everything went up.
    /// History that never went up includes rows still waiting to be seeded (`history_seed`) as
    /// well as `history_out`; those records are sealed under the account's key and only go with
    /// that account's own sign-out token, so no other account reads or sends them.
    /// Throws on any unreadable photo, Keychain key, or SQLite settings/history read (including
    /// `history_seed`) so Sign Out, account switch, and ledger recovery defer or abort before
    /// erasing local data instead of dropping unsynced account data.
    ///
    /// Missing-key rule: a throw from `readOwnAccountKey` is a key that can still arrive; `nil`
    /// or a replaced key cannot. When the key cannot arrive, capture proceeds without those rows
    /// (`nil`), and when `strict` is true logs one public line with the unsendable row count.
    func accountDataLeftovers(strict: Bool = false) async throws -> SignOutLeftovers? {
        if storeOpenUnreadable || deviceKeyUnreadable {
            throw MessagesError.server(code: "keychain")
        }
        guard let store else {
            return nil
        }
        // A check or an Accept under way ends first: stored, its choice goes with these.
        await settleTrustTurns()
        let account: ID16
        if let own {
            account = own.account
        } else {
            guard let stored = session, let sessionAccount = ID16(uuidString: stored.accountID) else {
                return nil
            }
            let storeAccountID = try await store.read { db in
                try Row.fetchOne(db, sql: "SELECT account_id FROM account WHERE id = 1")
                    .flatMap { $0["account_id"] as String? }
            }
            guard let storeAccountID, ID16(uuidString: storeAccountID) == sessionAccount else {
                let reason: StaticString = storeAccountID == nil ? "store_account_missing" : "store_account_mismatch"
                Self.log.error("messages.leftovers skipped capture reason=\(reason, privacy: .public)")
                return nil
            }
            account = sessionAccount
        }
        // A throw from readOwnAccountKey is a key that can still arrive; nil or a replaced key cannot.
        let readKey = try readOwnAccountKey(account)
        let usableKey: AccountKey?
        let unsendableReason: String
        if let readKey,
           let pinned = trust[account]?.head.list.accountKey,
           pinned != readKey.publicKey
        {
            usableKey = nil
            unsendableReason = "key_replaced"
        } else if let readKey {
            usableKey = readKey
            unsendableReason = ""
        } else {
            usableKey = nil
            unsendableReason = "key_absent"
        }
        guard let key = usableKey else {
            guard strict else { return nil }
            do {
                let rows = try await store.read { db -> Int64 in
                    let out = try db.int("SELECT count(*) FROM history_out") ?? 0
                    let seed = try db.int("SELECT count(*) FROM history_seed") ?? 0
                    let forget = try db.int("SELECT count(*) FROM history_forget") ?? 0
                    return out + seed + forget
                }
                if rows > 0 {
                    Self.logUnsendableLeftovers(rows: Int(rows), reason: unsendableReason)
                }
            } catch {
                Self.logUnsendableLeftovers(rows: nil, reason: unsendableReason)
            }
            return nil
        }
        let keys: AccountData.Keys
        if let cached = dataKeys, cached.account == account, cached.keyID == AccountData.keyID(accountKey: key.publicKey) {
            keys = cached
        } else {
            let built = AccountData.Keys(key, account: account)
            dataKeys = built
            keys = built
        }
        var left = SignOutLeftovers(account: account.uuidString)
        left.accountKey = key.publicKey.raw
        left.listVersion = trust[account]?.head.list.version
        left.settings = try await readPendingSettings()
        if !left.settings.isEmpty, let known = try await readKnownSettings() {
            left.settingsKnown = try JSONSerialization.data(withJSONObject: known, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        let waiting = try await store.read { db -> ([(id: Data, plain: Data)], [Data]) in
            var out: [(id: Data, plain: Data)]
            do {
                out = try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out ORDER BY created_at, record_id")
                    .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
                var seen = Set(out.map { $0.id })
                for id in try Int64.fetchAll(db, sql: "SELECT message_id FROM history_seed ORDER BY message_id") {
                    guard let record = try Self.seedRecord(of: id, in: db), let plain = try? record.plaintext() else { continue }
                    let recordID = keys.recordID(of: record)
                    if seen.insert(recordID).inserted {
                        out.append((id: recordID, plain: plain))
                    }
                }
            } catch {
                throw SignOutLeftoversError.historyOutReadFailed
            }
            let forget = try Data.fetchAll(db, sql: "SELECT record_id FROM history_forget")
            return (out, forget)
        }
        let intentOwner = currentSignOutIntentOwner()
        let initialSealFailures: [String: Int]
        if let intentOwner, !pendingSignOutIntentClearOwed,
           let cached = cachedPendingSignOutIntent, cached.matchesOwner(intentOwner)
        {
            initialSealFailures = PendingSignOutIntent.sanitizedSealFailures(cached.sealFailures)
        } else {
            initialSealFailures = [:]
        }
        var sealFailures = initialSealFailures
        var failedThisAttempt: Set<String> = []
        var deferredSealFailure = false
        var droppedHistoryRows: [(id: Data, reason: String)] = []
        let maxSealAttempts = max(1, FixedChoices.unsendableHistoryRowSealAttempts)
        for row in waiting.0 {
            guard let record = HistoryRecord.parse(row.plain) else {
                droppedHistoryRows.append((id: row.id, reason: "parse"))
                continue
            }
            let recordIDHex = Hex.encode(row.id)
            let sealed: (id: Data, blob: Data)
            do {
                #if DEBUG
                if let sealer = Self.historyRecordSealerOverride {
                    sealed = try sealer(record)
                } else {
                    sealed = try keys.sealRecord(record)
                }
                #else
                sealed = try keys.sealRecord(record)
                #endif
            } catch {
                if Self.isDeterministicSealFailure(error) {
                    sealFailures.removeValue(forKey: recordIDHex)
                    droppedHistoryRows.append((id: row.id, reason: "seal"))
                    continue
                }
                let attempts: Int
                if failedThisAttempt.insert(recordIDHex).inserted {
                    let previous = max(0, min(maxSealAttempts, sealFailures[recordIDHex] ?? 0))
                    attempts = previous < maxSealAttempts ? previous + 1 : maxSealAttempts
                    sealFailures[recordIDHex] = attempts
                } else {
                    attempts = max(1, min(maxSealAttempts, sealFailures[recordIDHex] ?? 1))
                }
                if attempts >= maxSealAttempts {
                    droppedHistoryRows.append((id: row.id, reason: "seal"))
                    continue
                }
                deferredSealFailure = true
                continue
            }
            sealFailures.removeValue(forKey: recordIDHex)
            guard sealed.id == row.id else {
                droppedHistoryRows.append((id: row.id, reason: "idMismatch"))
                continue
            }
            left.records.append(.init(id: sealed.id, blob: sealed.blob))
        }
        if deferredSealFailure {
            throw SignOutLeftoversError.historyOutSealFailed(sealFailures: sealFailures)
        }
        if sealFailures != initialSealFailures,
           let activeScope = scope, activeScope.live,
           let intentOwner, !pendingSignOutIntentClearOwed,
           let cached = cachedPendingSignOutIntent, cached.matchesOwner(intentOwner)
        {
            rememberPendingSignOutIntent(intentOwner, sealFailures: sealFailures)
        }
        left.forget = waiting.1
        if let session, session.profilePending == .saved {
            let photo: Data?
            switch readOwnPhoto() {
            case .loaded(let data):
                photo = data
            case .absent:
                photo = nil
            case .unreadable:
                throw CocoaError(.fileReadUnknown)
            }
            let profile = ProfileSeal.Profile(name: session.profileName, photo: photo, updatedAt: nowMs)
            left.profile = try ProfileSeal.seal(profile, accountKey: key, account: account)
        }
        for dropped in droppedHistoryRows {
            Self.logDroppedHistoryOutRow(recordID: dropped.id, reason: dropped.reason)
        }
        return left.isEmpty ? nil : left
    }

    private func leftoversURL(_ id: ID16) -> URL? { config.directory?.appending(path: "signout-\(id.hex).json") }

    /// Cheap check for a leftovers file for `id` (one stat on disk, or one lookup in memory).
    func hasLeftovers(_ id: ID16) -> Bool {
        guard let url = leftoversURL(id) else {
            return memoryLeftovers[id.hex] != nil
        }
        if case .absent = FileRead.stat(at: url) {
            return false
        }
        return true
    }

    /// Writes or removes `id`'s leftovers file durably (replace semantics: nil or empty removes).
    func saveLeftovers(_ left: SignOutLeftovers?, id: ID16) throws {
        if leftoversWriteFailuresRemaining > 0 {
            leftoversWriteFailuresRemaining -= 1
            // Test seam: fail the leftovers write so callers handle write errors.
            throw CocoaError(.fileWriteUnknown)
        }
        let data: Data?
        if let left, !left.isEmpty {
            data = try JSONEncoder().encode(left)
        } else {
            data = nil
        }
        guard let url = leftoversURL(id) else {
            memoryLeftovers[id.hex] = data
            return
        }
        guard let data else {
            try FileRead.removeIfPresent(at: url)
            return
        }
        try DurableFile.publish(data, at: url)
    }

    private nonisolated static func sameLeftoversAccount(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let idA = ID16(uuidString: a), let idB = ID16(uuidString: b) else { return false }
        return idA == idB
    }

    /// Merges a fresh capture with any leftovers already stored for `id` and writes durably
    /// (or removes the file if nothing remains). Records and forget ids are joined (existing
    /// first, deduplicated); settings, profile, `liveOwned`, and metadata come from the new
    /// capture, except when the existing file is `liveOwned == true` and the new capture has no
    /// settings (empty / nil capture) or no profile (nil / nil capture), in which case the
    /// existing `liveOwned` settings/settingsKnown/profile stay sendable so an immediate Sign Out
    /// or switch never wipes recovery-kept data. If an existing file belongs to another account
    /// than `expectedAccount`, its content is dropped (logged once, never merged or sent).
    /// Returns true when non-empty leftovers remain on disk after the write. Throws if an existing
    /// file is unreadable or the write fails.
    @discardableResult
    func saveLeftovers(merging capture: SignOutLeftovers?, id: ID16, expectedAccount: String) throws -> Bool {
        let loadedExisting = try readLeftovers(id)
        let existing: SignOutLeftovers?
        if let loadedExisting, !Self.sameLeftoversAccount(loadedExisting.account, expectedAccount) {
            Self.logDroppedForeignLeftovers()
            existing = nil
        } else {
            existing = loadedExisting
        }
        if let capture, !Self.sameLeftoversAccount(capture.account, expectedAccount) {
            throw SignOutLeftoversError.accountMismatch
        }
        let merged: SignOutLeftovers?
        switch (existing, capture) {
        case (nil, nil):
            merged = nil
        case (nil, let new?):
            merged = new
        case (var old?, nil):
            if old.liveOwned != true {
                old.settings = []
                old.settingsKnown = nil
                old.profile = nil
                old.liveOwned = nil
            }
            merged = old
        case (let old?, let new?):
            var combined = new
            var seenRecords = Set<Data>()
            var records: [SignOutLeftovers.SealedRecord] = []
            for record in old.records where seenRecords.insert(record.id).inserted {
                records.append(record)
            }
            for record in new.records where seenRecords.insert(record.id).inserted {
                records.append(record)
            }
            combined.records = records

            var seenForget = Set<Data>()
            var forget: [Data] = []
            for recordID in old.forget where seenForget.insert(recordID).inserted {
                forget.append(recordID)
            }
            for recordID in new.forget where seenForget.insert(recordID).inserted {
                forget.append(recordID)
            }
            combined.forget = forget

            if old.liveOwned == true {
                var keptLiveData = false
                if new.settings.isEmpty, !old.settings.isEmpty {
                    combined.settings = old.settings
                    combined.settingsKnown = old.settingsKnown
                    keptLiveData = true
                }
                if new.profile == nil, let oldProfile = old.profile {
                    combined.profile = oldProfile
                    keptLiveData = true
                }
                if keptLiveData {
                    if combined.accountKey == nil { combined.accountKey = old.accountKey }
                    if combined.listVersion == nil { combined.listVersion = old.listVersion }
                    if combined.liveOwned == nil { combined.liveOwned = true }
                }
            }
            merged = combined
        }
        try saveLeftovers(merged, id: id)
        return merged.map { !$0.isEmpty } ?? false
    }

    func readLeftovers(_ id: ID16) throws -> SignOutLeftovers? {
        if leftoversReadFailuresRemaining > 0 {
            leftoversReadFailuresRemaining -= 1
            throw CocoaError(.fileReadUnknown)
        }
        if let url = leftoversURL(id) {
            return try FileRead.decode(SignOutLeftovers.self, at: url).valueOrAbsent()
        }
        guard let data = memoryLeftovers[id.hex] else { return nil }
        return try JSONDecoder().decode(SignOutLeftovers.self, from: data)
    }

    private func laterLeftoversURL(_ account: ID16) -> URL? {
        config.directory?.appending(path: "later-\(account.hex).json")
    }

    /// Cheap check for a per-account send-later file (one stat on disk, or one lookup in memory).
    func hasLaterLeftovers(_ account: ID16) -> Bool {
        guard let url = laterLeftoversURL(account) else {
            return memoryLaterLeftovers[account.hex] != nil
        }
        if case .absent = FileRead.stat(at: url) {
            return false
        }
        return true
    }

    func readLaterLeftovers(_ account: ID16) throws -> SignOutLeftovers? {
        if let url = laterLeftoversURL(account) {
            return try FileRead.decode(SignOutLeftovers.self, at: url).valueOrAbsent()
        }
        guard let data = memoryLaterLeftovers[account.hex] else { return nil }
        return try JSONDecoder().decode(SignOutLeftovers.self, from: data)
    }

    /// Writes or removes `account`'s send-later file durably (nil or empty removes).
    func saveLaterLeftovers(_ left: SignOutLeftovers?, account: ID16) throws {
        let data: Data?
        if let left, !left.isEmpty {
            data = try JSONEncoder().encode(left)
        } else {
            data = nil
        }
        guard let url = laterLeftoversURL(account) else {
            memoryLaterLeftovers[account.hex] = data
            return
        }
        guard let data else {
            try FileRead.removeIfPresent(at: url)
            return
        }
        try DurableFile.publish(data, at: url)
    }

    /// Merges remaining sealed records and forgets for `account` into `later-<account>.json`
    /// (existing first, deduplicated; never carries settings or profile; never merges a foreign
    /// account's file) and writes durably. Throws if an existing file is unreadable or the write
    /// fails.
    func saveLaterLeftovers(merging incoming: SignOutLeftovers, account: ID16) throws {
        guard Self.sameLeftoversAccount(incoming.account, account.uuidString) else {
            throw SignOutLeftoversError.accountMismatch
        }
        let loadedExisting = try readLaterLeftovers(account)
        let existing: SignOutLeftovers?
        if let loadedExisting, !Self.sameLeftoversAccount(loadedExisting.account, account.uuidString) {
            Self.logDroppedForeignLeftovers()
            existing = nil
        } else {
            existing = loadedExisting
        }
        var combined = SignOutLeftovers(account: account.uuidString)
        combined.accountKey = incoming.accountKey ?? existing?.accountKey
        combined.listVersion = incoming.listVersion ?? existing?.listVersion

        var seenRecords = Set<Data>()
        var records: [SignOutLeftovers.SealedRecord] = []
        for record in (existing?.records ?? []) where seenRecords.insert(record.id).inserted {
            records.append(record)
        }
        for record in incoming.records where seenRecords.insert(record.id).inserted {
            records.append(record)
        }
        combined.records = records

        var seenForget = Set<Data>()
        var forget: [Data] = []
        for recordID in (existing?.forget ?? []) where seenForget.insert(recordID).inserted {
            forget.append(recordID)
        }
        for recordID in incoming.forget where seenForget.insert(recordID).inserted {
            forget.append(recordID)
        }
        combined.forget = forget

        try saveLaterLeftovers(combined.isEmpty ? nil : combined, account: account)
    }

    /// Removes `account`'s send-later file when the account is deleted on this phone.
    @discardableResult
    func removeLaterLeftovers(for account: ID16) -> Bool {
        guard let url = laterLeftoversURL(account) else {
            memoryLaterLeftovers.removeValue(forKey: account.hex)
            return true
        }
        do {
            try FileRead.removeIfPresent(at: url)
        } catch {
            Self.logFailure("messages.deleteAccount", error)
            return false
        }
        if case .absent = FileRead.stat(at: url) {
            return true
        }
        return false
    }

    /// Removes `signout-<hex>.json` leftovers files whose token id is not in `keeping`. Best effort
    /// with logging; only called at boot once the pending list, `.signOutToken` items, `.session`
    /// item, and reset-proof vault are all readable. Never touches per-account `later-<hex>.json`
    /// files (they wait for the account's next bound session here).
    func sweepOrphanLeftovers(keeping: Set<ID16>) {
        guard let directory = config.directory else {
            for hex in Array(memoryLeftovers.keys) {
                guard let id = Hex.decode(hex).flatMap(ID16.init), id.hex == hex else { continue }
                if !keeping.contains(id) {
                    memoryLeftovers.removeValue(forKey: hex)
                }
            }
            return
        }
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            if !FileRead.isNoSuchFile(error) {
                Self.logFailure("messages.pendingSignOut", error)
            }
            return
        }
        for name in entries where name.hasPrefix("signout-") && name.hasSuffix(".json") {
            let hex = String(name.dropFirst("signout-".count).dropLast(".json".count))
            guard let id = Hex.decode(hex).flatMap(ID16.init), name == "signout-\(id.hex).json" else { continue }
            guard !keeping.contains(id) else { continue }
            do {
                try FileRead.removeIfPresent(at: directory.appending(path: name))
                Self.log.info("messages.pendingSignOut removed orphan leftovers file")
            } catch {
                Self.logFailure("messages.pendingSignOut", error)
            }
        }
    }

    /// Sweeps orphan `signout-<hex>.json` files at boot only when the pending list, `.signOutToken`
    /// items, `.session` item, and reset-proof vault are all readable; skips otherwise so a
    /// leftovers file is never removed while any token this phone holds could still carry it.
    func sweepOrphanLeftoversAtBoot(
        sessionItemRead: Result<Data?, any Error>,
        listed: [ID16]? = nil,
        pendingItemsRead: ThreeWayRead<[ID16]>? = nil
    ) {
        guard case .success(let rawSession) = sessionItemRead else { return }
        let sessionItemID: ID16?
        if let rawSession {
            guard let id = AccountLifecycle.tokenID(of: rawSession) else { return }
            sessionItemID = id
        } else {
            sessionItemID = nil
        }
        if let directory = config.directory {
            let entries: [String]
            do {
                entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            } catch {
                if !FileRead.isNoSuchFile(error) {
                    Self.logFailure("messages.pendingSignOut", error)
                }
                return
            }
            guard entries.contains(where: { $0.hasPrefix("signout-") && $0.hasSuffix(".json") }) else {
                return
            }
        } else if memoryLeftovers.isEmpty {
            return
        }

        let resolvedListed: [ID16]
        if let listed {
            resolvedListed = listed
        } else {
            do {
                resolvedListed = try readPendingSignOutIDs()
            } catch {
                return
            }
        }
        let resolvedItemsRead = pendingItemsRead ?? config.secrets.readSignOutTokenIDsThreeWay()
        let resolvedItems: Set<ID16>
        switch resolvedItemsRead {
        case .present(let ids):
            resolvedItems = Set(ids)
        case .absent:
            resolvedItems = []
        case .unreadable:
            return
        }
        let vaultEntries: [ID16: ResetProofVault.Entry]
        do {
            vaultEntries = try vault.entries()
        } catch {
            return
        }
        var keeping = Set(resolvedListed).union(resolvedItems).union(vaultEntries.keys)
        if let sessionItemID {
            keeping.insert(sessionItemID)
        }
        if let storedTokenID = current.stored?.tokenID.flatMap(Hex.decode).flatMap(ID16.init) {
            keeping.insert(storedTokenID)
        }
        sweepOrphanLeftovers(keeping: keeping)
    }

    /// Outcome of flushing a `SignOutLeftovers` batch with a session token.
    enum LeftoversFlushOutcome: Equatable, Sendable {
        /// Nothing is left to try (sent, or refused for good).
        case done
        /// An answer was missing or transient; unsent items remain in `left` for the next try.
        case retry
        /// The token is not bound to a device (403 `device_required`); stopped at once with all
        /// unsent items still in `left`.
        case unbound
        /// The session token has ended on the server (401); stopped at once with all unsent items
        /// still in `left`.
        case sessionEnded
    }

    /// Sends a sign-out's leftovers with its token, forgets first. True when nothing is left to
    /// try (sent, refused for good, or the session ended); false when an answer was missing or the
    /// token is unbound, with what went taken off `left`.
    func flushLeftovers(_ left: inout SignOutLeftovers, token: String, key held: AccountKey? = nil) async -> Bool {
        switch await flushLeftoversOutcome(&left, token: token, key: held) {
        case .done:
            return true
        case .sessionEnded:
            left.records = []
            left.forget = []
            left.settings = []
            left.settingsKnown = nil
            left.profile = nil
            return true
        case .retry, .unbound:
            return false
        }
    }

    /// Sends a sign-out's leftovers with its token, forgets first, distinguishing a bound-session
    /// requirement (403 `device_required`) and an ended session (401) from transient failures and
    /// final refusals.
    func flushLeftoversOutcome(
        _ left: inout SignOutLeftovers,
        token: String,
        key held: AccountKey? = nil
    ) async -> LeftoversFlushOutcome {
        guard let account = ID16(uuidString: left.account) else { return .done }
        func isSessionEnded(_ error: APIError) -> Bool {
            error.status == 401
        }
        func isUnbound(_ error: APIError) -> Bool {
            error.status == 403 && error.code == "device_required"
        }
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
            do { key = try accountKeyMatching(made, account: account) } catch { return .retry } // locked: the next try
        } else {
            let own: AccountKey?
            do { own = try readOwnAccountKey(account) } catch { return .retry } // locked: the next try
            guard let own else { return .done }
            key = own
        }
        guard let made = key?.publicKey ?? left.accountKey.flatMap(Bytes32.init) else { return .done }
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
                let head: SignedDeviceList?
                if let wireList = answer.list {
                    do {
                        head = try wireList.parsed()
                    } catch {
                        // A device list that could not be parsed is not proof the key was replaced:
                        // keep settings and profile for the next try.
                        return .retry
                    }
                } else {
                    head = nil
                }
                // A list signed by another key, older than the one this phone last trusted under
                // this key, is a replay: it proves nothing, so everything waits for the next try
                // (review adv14). Files from before the version was kept compare nothing.
                if let head, head.isSignedByOwnKey, head.list.accountID == account, head.list.accountKey != made,
                   let seen = left.listVersion, head.list.version <= seen
                {
                    return .retry
                }
                if head.map({ !$0.isSignedByOwnKey || $0.list.accountID != account || $0.list.accountKey != made }) ?? true {
                    left.settings = []
                    left.settingsKnown = nil
                    left.profile = nil
                }
            } catch {
                if isSessionEnded(error) { return .sessionEnded }
                if isUnbound(error) { return .unbound }
                if later(error) { return .retry }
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
                if isSessionEnded(error) { return .sessionEnded }
                if isUnbound(error) { return .unbound }
                if later(error) { return .retry }
                left.forget = []
            }
        }
        while !left.records.isEmpty {
            var count = 0
            var bytes = 0
            for record in left.records {
                if count >= 100 { break }
                let cost = Self.historyRecordEncodedBytes(id: record.id, blob: record.blob)
                if count > 0, bytes + cost > FixedChoices.messagesHistoryUploadBodyBytes { break }
                bytes += cost
                count += 1
            }
            let chunk = Array(left.records.prefix(count))
            do {
                let _: HistoryWire.Uploaded = try await api.call(
                    "POST", "/v1/history/records", token: token,
                    body: HistoryWire.Upload(records: chunk.map { HistoryWire.Record(id: Wire.B64($0.id), blob: Wire.B64($0.blob)) })
                )
                left.records.removeFirst(chunk.count)
            } catch {
                if isSessionEnded(error) { return .sessionEnded }
                if isUnbound(error) { return .unbound }
                if later(error) { return .retry }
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
                switch await settingsRound(pending: left.settings, known: known, keys: keys, token: token, receiptsOff: false, mayEvictPins: false) {
                case .conflict: continue
                case .failed(let error) where isSessionEnded(error): return .sessionEnded
                case .failed(let error) where isUnbound(error): return .unbound
                case .failed(let error) where later(error): return .retry
                default:
                    settled = true
                    break rounds
                }
            }
            guard settled else { return .retry }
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
                    if isSessionEnded(error) { return .sessionEnded }
                    if isUnbound(error) { return .unbound }
                    if later(error) { return .retry }
                    settled = true
                    break rounds
                }
            }
            guard settled else { return .retry }
            left.profile = nil
        }
        return .done
    }

    /// Reads the pending sign-out list.
    /// - Confirmed absent -> `[]`.
    /// - I/O failure reading `signouts.json` -> throws (unreadable: keep file and retry later).
    /// - Malformed `signouts.json` -> rebuilds from Keychain `.signOutToken` ids via the Keychain
    ///   three-way primitive (staying unreadable and throwing if that read fails), rewrites valid
    ///   JSON, and returns the rebuilt ids.
    func readPendingSignOutIDs() throws -> [ID16] {
        guard let directory = config.directory else { return memorySignOuts.compactMap { Hex.decode($0).flatMap(ID16.init) } }
        return try PendingSignOuts.readChecked(
            in: directory,
            secrets: config.secrets,
            rewrite: { ids in
                do {
                    try self.savePendingSignOutIDs(ids)
                } catch {
                    Self.logFailure("messages.pendingSignOut", error)
                }
            }
        )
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
        let task = MessagesEngine.$bound.withValue(nil) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task {
                    if let removal { await self.removeOwnDevice(removal) }
                    if let joined {
                        var left = joined.left
                        _ = await self.flushLeftovers(&left, token: joined.token, key: joined.key)
                    }
                    await self.signOutPendingTokens()
                }
            }
        }
        signOutTask = task
        await task.value
        if signOutTask == task { signOutTask = nil }
    }

    private func signOutPendingTokens() async {
        // A Start Fresh of a signed-out session still on its way finishes first: its answer
        // decides what is unresolved.
        let unresolved: Bool
        var waitingListDamaged = false
        do {
            let waiting = try readAccountsWaitingForSignOut()
            unresolved = try waiting.contains {
                try config.secrets.readThreeWay(.pendingAccountKey($0)).valueOrAbsent() != nil
            }
        } catch LedgerParseError.damaged {
            // A deterministically damaged `forget-local-key` waiting list must not block pending
            // server sign-outs: skip only waiting-list key cleanup (keeping the file
            // byte-identical), wait for any in-flight enrollment, and let `.retryPending` proceed.
            Self.logLedgerRecovery(file: "forget-local-key", step: "skip_waiting_list", outcome: "damaged")
            waitingListDamaged = true
            unresolved = true
        } catch {
            Self.logFailure("messages.forgetLocalKey", error)
            // Unreadable `forget-local-key` or `.pendingAccountKey`: wait for any in-flight
            // enrollment, then defer without running `.retryPending` or dropping local keys.
            while let running = current.enrollTask {
                _ = try? await running.value
                if current.enrollTask == running { break }
            }
            return
        }
        while unresolved, let running = current.enrollTask {
            _ = try? await running.value
            if current.enrollTask == running { break }
        }
        try? await runLifecycle(.retryPending)
        if !waitingListDamaged {
            forgetLocalKeyAfterSignOut()
        }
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
        if sessionItemUnreadable {
            throw SecretStoreError.keychain(-25308)
        }
        let live = !ending && session.map { !$0.invalid } == true
        let session = session
        let item = try config.secrets.readThreeWay(.session).valueOrAbsent()
        try vault.sweep(holder: { Self.holder(for: $0, session: session, item: item) }, liveSession: live, nowMs: nowMs)
    }

    /// At each start: owed clean-up from durable state, pending sign-outs, and status checks for
    /// the ended tokens in the vault and the "Sign in again" check credential (review N15, auth §7.8).
    func checkEndedAccount() async {
        await MessagesEngine.$bound.withValue(nil) {
            try? await runLifecycle(.start, eraseNotice: .accountDeleted)
        }
    }

    func deleteAccount() async throws {
        await reconcileSessionItem()
        try await withReplacingSession {
            guard let s = scope, let stored = s.stored, let account = ID16(uuidString: stored.accountID) else {
                throw MessagesError.notSignedIn
            }
            let asked = s.key
            let askedGeneration = Int(truncatingIfNeeded: asked.generation)
            // This phone's own deletion: the stream's revocation that races the answer must not say
            // "deleted from another device". Scoped to `s` (not `current`) so another sign-in is
            // never marked deleting (F1).
            s.deletingAccount = true
            defer { s.deletingAccount = false }
            do {
                try await authed { token throws(APIError) in
                    try await self.api.run("POST", "/v1/account/delete", token: token, body: MessagesAPI.Empty())
                }
            } catch {
                // The deletion went through while its answer was lost, and the server told this
                // device another way (the stream's revocation, a retry's 401): it is done only if
                // that erasure belonged to `(account, asked)` (F1).
                if lastDeletedSession?.account == account, lastDeletedSession?.key == asked {
                    return current.key
                }
                // Only the server's yes deletes the account key: an ended session proves nothing.
                throw surfaced(error)
            }
            await reconcileCountdownsBeforeSignOut()
            let driver = LifecycleDriver(engine: self)
            do {
                try await MessagesEngine.$bound.withValue(nil) {
                    try await AccountLifecycle.run(
                        .deleteAccount(account: account, askedGeneration: askedGeneration),
                        on: driver
                    )
                }
            } catch let error as CountdownAccountEffectsStore.PersistenceError {
                throw error
            } catch let error as CountdownIntakeJournal.Failure {
                throw error
            } catch {
                throw surfaced(error)
            }
            if let eraseError = driver.eraseError() {
                throw eraseError
            }
            if let erasedKey = driver.replacedKey() {
                endNotice = nil
                Self.$bound.withValue(erasedKey) { emit(.sessionEnd(nil)) }
                return erasedKey
            }
            return current.key
        }
        await waitForCountdownSignOut()
    }

    /// Removes Messages from this device: the loops, the store and its files, the session and
    /// the device's Keychain items. The account key stays unless the account itself is deleted
    /// (protocol §4 rule 4: deleting a synchronizable item deletes it on every device).
    /// `notice` is the line the signed-out Passport shows (an account deleted elsewhere).
    @discardableResult
    func eraseLocal(deleteAccountKey: Bool, notice: MessagesSessionEnd? = nil) async -> Bool {
        let event: AccountLifecycle.Event
        if deleteAccountKey {
            guard let account = current.stored.flatMap({ ID16(uuidString: $0.accountID) }) else { return false }
            event = .deleteAccount(account: account, askedGeneration: lifecycleGeneration)
        } else {
            event = .endLocal
        }
        return await runLocalLifecycleWithAsyncLockRetry(event, notice: notice)
    }

    /// The checkpoint a scan brought with `key`, if this session has one for it and `joinRevoked`
    /// does not name it. A session from before the key was kept with it holds it for the joined
    /// copy's key. Throws on a Keychain read failure when resolving a legacy checkpoint's key
    /// (`SecretRead`), so enrollment fails closed instead of bypassing replay protection.
    func readJoinCheckpoint(for key: Bytes32, knownJoinedKey: Bytes32? = nil) throws -> DeviceJoin.Checkpoint? {
        guard let session, session.joinRevoked != key.hex,
              let version = session.joinCheckpointVersion,
              let hash = session.joinCheckpointHash.flatMap(Hex.decode).flatMap(Bytes32.init)
        else { return nil }
        let owner: Bytes32?
        if let hex = session.joinCheckpointKey {
            owner = Hex.decode(hex).flatMap(Bytes32.init)
        } else if let knownJoinedKey {
            owner = knownJoinedKey
        } else if let account = ID16(uuidString: session.accountID) {
            let local = try config.secrets.localAccountKey(account)
            owner = local?.provenance == .joined ? local?.key.publicKey : nil
        } else {
            owner = nil
        }
        guard owner == key else { return nil }
        return .init(version: version, listHash: hash)
    }

    /// Non-throwing legacy wrapper for `readJoinCheckpoint`. // test-only
    func joinCheckpoint(for key: Bytes32) -> DeviceJoin.Checkpoint? {
        joinCheckpoint(for: key, knownJoinedKey: nil)
    }

    /// Non-throwing legacy wrapper for `readJoinCheckpoint`. // test-only
    func joinCheckpoint(for key: Bytes32, knownJoinedKey: Bytes32?) -> DeviceJoin.Checkpoint? {
        try? readJoinCheckpoint(for: key, knownJoinedKey: knownJoinedKey)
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
        _ head: SignedDeviceList, key: AccountKey, account: ID16, token: String
    ) async throws -> Bool {
        guard let s = scope else { throw MessagesError.notSignedIn }
        guard let checkpoint = try readJoinCheckpoint(for: key.publicKey) else { return true }
        do {
            guard head.isSignedByOwnKey else { throw JoinRefusal.failed }
            try await verifyJoinCheckpoint(account: account, key: key.publicKey, checkpoint: checkpoint, token: token, head: head)
            try s.checkLive()
            return true
        } catch is JoinRefusal {
            try s.checkLive()
            if try config.secrets.accountKey(account, signing: key.publicKey) != nil {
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
        return try MessagesEngine.$bound.withValue(nil) {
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
        return MessagesEngine.$bound.withValue(nil) {
            LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                return body()
            }
        }
    }

    /// Integer generation fed into `AccountLifecycle`'s epoch fields (`MessagesCore`).
    private var lifecycleGeneration: Int { Int(truncatingIfNeeded: current.key.generation) }

    private func storedSessionSnapshot(
        sessionItemID: ID16? = nil,
        sessionItemUnreadable: Bool = false
    ) -> AccountLifecycle.State.Session? {
        current.stored.flatMap { s in
            guard let account = ID16(uuidString: s.accountID) else { return nil }
            let fileTokenID = s.tokenID.flatMap(Hex.decode).flatMap(ID16.init)
            let namesItem = !sessionItemUnreadable && fileTokenID != nil && sessionItemID == fileTokenID
            return AccountLifecycle.State.Session(
                account: account,
                tokenID: fileTokenID,
                invalid: s.invalid,
                fileNamesSessionItem: namesItem
            )
        }
    }

    /// True while a deleted account, an incomplete non-delete folder erase, or ownerless local
    /// Messages files still owe local file erasure in Messages' folder, or when `session.json` or
    /// either marker cannot be read, so `openStore()` and enrollment refuse (design §13 [r31],
    /// C6/A5, C4/A4, R4-C1/A1).
    func hasPendingFolderErase() -> Bool {
        if sessionFileUnreadable || pendingDeletesUnreadable || pendingFolderEraseUnreadable || localFilesUnreadable { return true }
        let pendingFolderErase: Bool
        do {
            pendingFolderErase = try readPendingFolderErase()
            cachedPendingFolderErase = pendingFolderErase
        } catch {
            return true
        }
        if pendingFolderErase { return true }
        let pendingDeletes: [ID16: AccountLifecycle.PendingDelete]
        do {
            pendingDeletes = try readPendingDeletes()
        } catch {
            return true
        }
        let sessionFileRead = readSessionFile()
        var unreadable: Set<AccountLifecycle.Fact> = []
        switch sessionFileRead {
        case .unreadable:
            unreadable.insert(.sessionFile)
        case .loaded(let onDisk) where current.stored == nil:
            let onDiskAccount = ID16(uuidString: onDisk.accountID)
            let isExpectedDelete = onDiskAccount.map { account in
                guard let record = pendingDeletes[account] else { return false }
                return !(record.scope == .accountOnly && record.localErased)
            } == true
            if !isExpectedDelete { unreadable.insert(.sessionFile) }
        default:
            break
        }
        let state = AccountLifecycle.State(
            session: storedSessionSnapshot(),
            pendingDeletes: pendingDeletes,
            pendingFolderErase: pendingFolderErase,
            localFiles: localFilesState(sessionFileRead: sessionFileRead),
            unreadable: unreadable
        )
        return AccountLifecycle.hasPendingFolderErase(in: state)
    }

    /// Reads the durable facts `AccountLifecycle.plan` needs in one snapshot, recording any read
    /// failure in `unreadable` rather than treating an unavailable item as absent.
    func lifecycleState() -> AccountLifecycle.State {
        var unreadable: Set<AccountLifecycle.Fact> = []

        let sessionFileRead: SessionFileRead
        if sessionFileUnreadable {
            sessionFileRead = .unreadable
            unreadable.insert(.sessionFile)
        } else {
            sessionFileRead = readSessionFile()
            if sessionFileRead == .unreadable {
                unreadable.insert(.sessionFile)
            }
        }

        let sessionItemID: ID16?
        if sessionItemUnreadable {
            sessionItemID = nil
            unreadable.insert(.sessionItem)
        } else {
            do {
                sessionItemID = try config.secrets.readThreeWay(.session).valueOrAbsent().flatMap(AccountLifecycle.tokenID(of:))
            } catch {
                sessionItemID = nil
                unreadable.insert(.sessionItem)
            }
        }

        let storedSession = storedSessionSnapshot(
            sessionItemID: sessionItemID,
            sessionItemUnreadable: unreadable.contains(.sessionItem)
        )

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

        let pendingDeletes: [ID16: AccountLifecycle.PendingDelete]
        if pendingDeletesUnreadable {
            pendingDeletes = [:]
            unreadable.insert(.pendingDeletes)
        } else {
            do {
                pendingDeletes = try readPendingDeletes()
                cachedPendingDeletes = pendingDeletes
            } catch {
                pendingDeletes = [:]
                unreadable.insert(.pendingDeletes)
            }
        }

        let pendingFolderErase: Bool
        if pendingFolderEraseUnreadable {
            pendingFolderErase = false
            unreadable.insert(.pendingFolderErase)
        } else {
            do {
                pendingFolderErase = try readPendingFolderErase()
                cachedPendingFolderErase = pendingFolderErase
            } catch {
                pendingFolderErase = false
                unreadable.insert(.pendingFolderErase)
            }
        }

        if !unreadable.contains(.sessionFile), current.stored == nil, case .loaded(let onDisk) = sessionFileRead {
            let onDiskAccount = ID16(uuidString: onDisk.accountID)
            let isExpectedLeftoverDelete = !unreadable.contains(.pendingDeletes) && onDiskAccount.map { account in
                guard let record = pendingDeletes[account] else { return false }
                return !(record.scope == .accountOnly && record.localErased)
            } == true
            let isExpectedLeftoverErase = !unreadable.contains(.pendingFolderErase) && pendingFolderErase
            if !isExpectedLeftoverDelete, !isExpectedLeftoverErase {
                unreadable.insert(.sessionFile)
            }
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
            pendingFolderErase: pendingFolderErase,
            localFiles: localFilesState(sessionFileRead: sessionFileRead),
            unreadable: unreadable,
            sessionEpoch: lifecycleGeneration,
            vaultGeneration: vaultGeneration
        )
    }

    /// Runs `event` through `AccountLifecycle.run` using the shared executor.
    func runLifecycle(
        _ event: AccountLifecycle.Event,
        adoption: LifecycleAdoption? = nil,
        signOutLeftovers: LifecycleSignOutLeftovers? = nil,
        eraseNotice: MessagesSessionEnd? = nil,
        startFreshCheck: SessionKey? = nil
    ) async throws {
        let driver = LifecycleDriver(
            engine: self,
            adoption: adoption,
            signOutLeftovers: signOutLeftovers,
            eraseNotice: eraseNotice,
            startFreshCheck: startFreshCheck
        )
        try await MessagesEngine.$bound.withValue(nil) {
            try await AccountLifecycle.run(event, on: driver)
        }
    }

    /// Plans and executes a purely local lifecycle event synchronously with no suspension point
    /// (used by synchronous actor handlers such as `handleSessionError` and `eraseLocalNow`).
    /// Returns both whether the event succeeded and whether `.erase` hit a transient countdown
    /// lock timeout so the caller can schedule an async retry without dropping work.
    func runLifecycleSyncResult(
        _ event: AccountLifecycle.Event,
        notice: MessagesSessionEnd? = nil,
        endedTokenRaw: Data? = nil
    ) -> (succeeded: Bool, lockTimedOut: Bool) {
        MessagesEngine.$bound.withValue(nil) {
            let endedToken: (id: ID16, raw: Data)? = endedTokenRaw.flatMap { raw in
                AccountLifecycle.tokenID(of: raw).map { ($0, raw) }
            }
            let driver = LifecycleDriver(engine: self, eraseNotice: notice, endedToken: endedToken)
            do {
                _ = try executeLifecycleLocalPrefixSync(event, driver: driver)
                if let eraseErr = driver.eraseError() {
                    return (false, Self.isCountdownLockTimeout(eraseErr))
                }
                return (true, false)
            } catch where Self.isCountdownLockTimeout(error) {
                return (false, true)
            } catch {
                let site: StaticString = if case .deleteAccount = event { "messages.deleteAccount" } else { "messages.resetProof" }
                Self.logFailure(site, error)
                return (false, false)
            }
        }
    }

    @discardableResult
    func runLifecycleSync(
        _ event: AccountLifecycle.Event,
        notice: MessagesSessionEnd? = nil,
        endedTokenRaw: Data? = nil
    ) -> Bool {
        runLifecycleSyncResult(event, notice: notice, endedTokenRaw: endedTokenRaw).succeeded
    }

    /// Runs a purely local lifecycle event under the FIFO lifecycle gate, retrying cooperatively
    /// via `persistCountdownSignOutIntentAsync()` if `.erase` hits immediate sync lock contention.
    @discardableResult
    func runLocalLifecycleWithAsyncLockRetry(
        _ event: AccountLifecycle.Event,
        notice: MessagesSessionEnd? = nil
    ) async -> Bool {
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        return await MessagesEngine.$bound.withValue(nil) {
            await LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                let driver = LifecycleDriver(engine: self, eraseNotice: notice)
                var lockTimedOut = false
                do {
                    _ = try self.executeLifecycleLocalPrefixSync(event, driver: driver)
                    if let eraseErr = driver.eraseError() {
                        if Self.isCountdownLockTimeout(eraseErr) {
                            lockTimedOut = true
                        } else {
                            return false
                        }
                    } else {
                        return true
                    }
                } catch where Self.isCountdownLockTimeout(error) {
                    lockTimedOut = true
                } catch {
                    let site: StaticString = if case .deleteAccount = event { "messages.deleteAccount" } else { "messages.resetProof" }
                    Self.logFailure(site, error)
                    return false
                }
                guard lockTimedOut else { return false }
                let keyAtTry = self.current.key
                do {
                    let tag = try await self.persistCountdownSignOutIntentAsync()
                    driver.clearEraseError()
                    driver.setPrepersistedCountdownSignOut(tag: tag, key: keyAtTry)
                    _ = try self.executeLifecycleLocalPrefixSync(event, driver: driver)
                    return driver.eraseError() == nil
                } catch {
                    let site: StaticString = if case .deleteAccount = event { "messages.deleteAccount" } else { "messages.resetProof" }
                    Self.logFailure(site, error)
                    return false
                }
            }
        }
    }

    private func executeLifecycleLocalPrefixSync(
        _ event: AccountLifecycle.Event,
        driver: LifecycleDriver
    ) throws -> [AccountLifecycle.PlannedStep] {
        driver.setIsSignOut(event == .signOut)
        if let expectedKey = driver.expectedKey {
            guard current.key == expectedKey, current.live else { throw MessagesError.server(code: "superseded") }
        }
        if driver.captureDeviceRemoval {
            driver.setCapturedDeviceRemoval(Self.$bound.withValue(current.key) { deviceRemoval(key: driver.signOutJoinedKey) })
        }
        let state = lifecycleState()
        driver.setUnreadableFacts(state.unreadable)
        driver.setPlannedPendingFolderErase(
            state.unreadable.contains(.pendingFolderErase) ? nil : state.pendingFolderErase
        )
        return try AccountLifecycle.executeLocalPrefix(
            state: state,
            event: event,
            perform: { try performLifecycleStep($0, driver: driver) },
            onContinueError: {
                if !Self.isCountdownLockTimeout($1) {
                    Self.logFailure(Self.lifecycleLogSite(for: $0), $1)
                }
            }
        )
    }

    func runLifecycleLocalPrefix(
        for event: AccountLifecycle.Event,
        driver: LifecycleDriver
    ) async throws -> [AccountLifecycle.PlannedStep] {
        if !LifecycleGateContext.heldEngines.contains(lifecycleGateID) {
            await reconcileSessionItem()
        }
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        return try await MessagesEngine.$bound.withValue(nil) {
            try await LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                if case .start = event {
                    driver.setAllowEraseNotice(false)
                } else {
                    driver.setAllowEraseNotice(true)
                }
                var firstTail: [AccountLifecycle.PlannedStep]?
                do {
                    let tail = try self.executeLifecycleLocalPrefixSync(event, driver: driver)
                    if let eraseErr = driver.eraseError(), Self.isCountdownLockTimeout(eraseErr) {
                        firstTail = nil
                    } else {
                        firstTail = tail
                    }
                } catch where Self.isCountdownLockTimeout(error) {
                    firstTail = nil
                }
                if let firstTail {
                    return firstTail
                }
                let keyAtTry = self.current.key
                let tag = try await self.persistCountdownSignOutIntentAsync()
                driver.clearEraseError()
                driver.setPrepersistedCountdownSignOut(tag: tag, key: keyAtTry)
                return try self.executeLifecycleLocalPrefixSync(event, driver: driver)
            }
        }
    }

    func runLifecycleLocalSteps(
        _ steps: [AccountLifecycle.PlannedStep],
        driver: LifecycleDriver
    ) async throws {
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        try await MessagesEngine.$bound.withValue(nil) {
            try await LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                var needsAsyncRetry = false
                do {
                    try AccountLifecycle.executeSync(
                        steps,
                        perform: { try self.performLifecycleStep($0, driver: driver) },
                        onContinueError: {
                            if !Self.isCountdownLockTimeout($1) {
                                Self.logFailure(Self.lifecycleLogSite(for: $0), $1)
                            }
                        }
                    )
                    if let eraseErr = driver.eraseError(), Self.isCountdownLockTimeout(eraseErr) {
                        needsAsyncRetry = true
                    }
                } catch where Self.isCountdownLockTimeout(error) {
                    needsAsyncRetry = true
                }
                guard needsAsyncRetry else { return }
                let keyAtTry = self.current.key
                let tag = try await self.persistCountdownSignOutIntentAsync()
                driver.clearEraseError()
                driver.setPrepersistedCountdownSignOut(tag: tag, key: keyAtTry)
                try AccountLifecycle.executeSync(
                    steps,
                    perform: { try self.performLifecycleStep($0, driver: driver) },
                    onContinueError: { Self.logFailure(Self.lifecycleLogSite(for: $0), $1) }
                )
            }
        }
    }

    /// Executes one local `AccountLifecycle.Step` on the engine.
    func performLifecycleStep(_ step: AccountLifecycle.Step, driver: LifecycleDriver) throws {
        switch step {
        case .fail(.unreadableState):
            if driver.isSignOut() {
                let unreadable = driver.unreadableFacts()
                if unreadable.contains(.pendingList) || unreadable.contains(.pendingItems) {
                    pendingSignOutsUnreadable = true
                    throw SignOutLifecycleError.pendingInventoryUnreadable
                }
            }
            throw MessagesError.server(code: "keychain")

        case .sweep(let ending):
            try Self.$bound.withValue(current.key) { try sweepTokens(ending: ending) }

        case .ensureHeld(let id):
            guard try vault.holds(id: id) else {
                throw SecretStoreError.notKept
            }

        case .deleteInvalidSession(let id, let expectedEpoch, let requireHeld, let requireCheck):
            guard lifecycleGeneration == expectedEpoch, current.stored == nil || current.stored?.invalid == true else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = try config.secrets.readThreeWay(.session).valueOrAbsent(), AccountLifecycle.tokenID(of: raw) == id else { return }
            if requireHeld { try vault.ensureHeld(raw) }
            if requireCheck {
                guard let checkRaw = try vault.check(), AccountLifecycle.tokenID(of: checkRaw) == id else {
                    throw SecretStoreError.notKept
                }
            }
            try config.secrets.delete(.session)

        case .scopePendingDeletes:
            var current = try readPendingDeletes()
            var changed = false
            for account in current.keys where current[account]?.scope == .wholeVault {
                current[account]?.scope = .accountOnly
                changed = true
            }
            if changed { try savePendingDeletes(current) }

        case .recordPendingDelete(let account, let scope, let localErased, let expectedEpoch):
            if let expectedEpoch {
                guard lifecycleGeneration == expectedEpoch, self.current.stored?.accountID == account.uuidString else {
                    throw AccountLifecycle.StaleError.sessionChanged
                }
            }
            var deletes = try readPendingDeletes()
            if var existing = deletes[account] {
                if scope == .wholeVault { existing.scope = .wholeVault }
                // Never upgrade an existing `localErased == false` to true via `.recordPendingDelete`
                // (C1): only verified absence (`.confirmLocalErased` / `.erase`) may complete it.
                if !localErased || expectedEpoch != nil {
                    existing.localErased = false
                }
                deletes[account] = existing
            } else {
                let verifiedLocalErased: Bool
                if localErased, expectedEpoch == nil {
                    // Use the single `pending-folder-erase` read captured in `lifecycleState()`
                    // for the planner (no second independent read that can disagree, A3). Never
                    // manufacture fresh local-erase debt from an unreadable marker when a
                    // successor session owns the folder (F1, C5, A3).
                    let markerPresent = driver.plannedPendingFolderErase() == true
                    if scope == .accountOnly, current.stored != nil, !markerPresent {
                        verifiedLocalErased = true
                    } else {
                        let sessionFileRead = readSessionFile()
                        let checkState = AccountLifecycle.State(
                            session: storedSessionSnapshot(),
                            pendingDeletes: deletes,
                            localFiles: localFilesState(sessionFileRead: sessionFileRead),
                            unreadable: sessionFileRead == .unreadable ? [.sessionFile] : []
                        )
                        verifiedLocalErased = AccountLifecycle.isLocallyErased(
                            for: account,
                            record: AccountLifecycle.PendingDelete(scope: scope, localErased: false, secretsDeleted: false),
                            in: checkState
                        )
                    }
                } else {
                    verifiedLocalErased = false
                }
                deletes[account] = AccountLifecycle.PendingDelete(
                    scope: scope,
                    localErased: verifiedLocalErased,
                    secretsDeleted: false
                )
            }
            try savePendingDeletes(deletes)

        case .confirmLocalErased(let account):
            var deletes = try readPendingDeletes()
            guard var record = deletes[account] else { return }
            let sessionFileRead = readSessionFile()
            let state = AccountLifecycle.State(
                session: storedSessionSnapshot(),
                pendingDeletes: deletes,
                localFiles: localFilesState(sessionFileRead: sessionFileRead),
                unreadable: sessionFileRead == .unreadable ? [.sessionFile] : []
            )
            guard AccountLifecycle.isLocallyErased(for: account, record: record, in: state) else { return }
            record.localErased = true
            if record.isComplete {
                deletes.removeValue(forKey: account)
            } else {
                deletes[account] = record
            }
            try savePendingDeletes(deletes)

        case .checkJoinedKeyNotes(let account):
            if forgetNotedJoinedKeys()?.contains(account) != false {
                throw MessagesError.server(code: "keychain")
            }

        case .revokeJoinedKey(let account, let expectedTokenID):
            guard let stored = current.stored,
                  stored.invalid,
                  stored.accountID == account.uuidString,
                  stored.tokenID.flatMap(Hex.decode).flatMap(ID16.init) == expectedTokenID
            else { return }
            Self.$bound.withValue(current.key) {
                revokeJoinedKey(reason: driver.lastStatusEndReason())
            }

        case .writeSession(let account, let tokenID, let expectedEpoch):
            guard lifecycleGeneration == expectedEpoch else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let adoption = driver.adoption else { return }
            try config.secrets.write(.session, adoption.raw)
            let adoptedKey = applyAdoptedSession(adoption, accountID: account.uuidString, tokenID: tokenID)
            driver.setReplacedKey(adoptedKey)

        case .keepCheck(let id, let expectedEpoch):
            guard lifecycleGeneration == expectedEpoch else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = driver.rawToken(for: id) ?? tokenBytes(for: id) else {
                throw SecretStoreError.notKept
            }
            try vault.keepCheck(raw)

        case .releaseCheck(let expectedTokenID, let expectedEpoch):
            if let eraseErr = driver.eraseError(), Self.isCountdownLockTimeout(eraseErr) { return }
            guard lifecycleGeneration == expectedEpoch else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = try vault.check(), AccountLifecycle.tokenID(of: raw) == expectedTokenID else { return }
            try vault.releaseCheck()

        case .dropCheck(let expectedTokenID, let expectedEpoch):
            guard lifecycleGeneration == expectedEpoch else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = try vault.check(), AccountLifecycle.tokenID(of: raw) == expectedTokenID else { return }
            try vault.dropCheck()

        case .forget(let account, let expectedEpoch):
            guard lifecycleGeneration == expectedEpoch, let s = current.stored, !s.invalid, s.accountID == account.uuidString else {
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
            let preserving = Set(pendingItems.filter { hasLeftovers($0) })
            do {
                if try vault.forget(except: account, preserving: preserving) > 0 { vaultGeneration += 1 }
            } catch {
                vaultGeneration += 1
                throw error
            }

        case .keepPending(let id):
            if let capture = driver.eraseLeftovers, capture.id == id {
                let hasCapture = capture.leftovers.map { !$0.isEmpty } ?? false
                guard hasCapture || hasLeftovers(id) else {
                    driver.markEraseLeftoversSaved()
                    return
                }
                guard let raw = tokenBytes(for: id) else { throw SecretStoreError.notKept }
                let kept = try saveLeftovers(merging: capture.leftovers, id: id, expectedAccount: capture.account)
                driver.markEraseLeftoversSaved()
                guard kept else { return }
                do {
                    _ = try keepPendingSignOut(raw, id: id, allowCurrentSession: true)
                } catch {
                    liveTokens.insert(id)
                    throw error
                }
                return
            }
            guard let raw = tokenBytes(for: id) else { throw SecretStoreError.notKept }
            let allowCurrent = driver.isSignOut()
            if !allowCurrent, isCurrentSessionToken(raw: raw, id: id) { return }
            try driver.saveSignOutLeftoversIfNeeded(id: id, engine: self)
            do {
                _ = try keepPendingSignOut(raw, id: id, allowCurrentSession: allowCurrent)
            } catch {
                liveTokens.insert(id)
                throw error
            }

        case .listOrphan(let id):
            if let capture = driver.eraseLeftovers, capture.id == id {
                let hasCapture = capture.leftovers.map { !$0.isEmpty } ?? false
                guard hasCapture || hasLeftovers(id) else {
                    driver.markEraseLeftoversSaved()
                    return
                }
                if isCurrentSessionToken(id: id) {
                    guard try config.secrets.readThreeWay(.signOutToken(id)).valueOrAbsent() != nil else { return }
                }
                let kept = try saveLeftovers(merging: capture.leftovers, id: id, expectedAccount: capture.account)
                driver.markEraseLeftoversSaved()
                guard kept else { return }
                var ids = try readPendingSignOutIDs()
                if !ids.contains(id) {
                    ids.append(id)
                    try savePendingSignOutIDs(ids)
                }
                return
            }
            if isCurrentSessionToken(id: id) {
                guard try config.secrets.readThreeWay(.signOutToken(id)).valueOrAbsent() != nil else { return }
            }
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
            let resolvedHolder = try Self.$bound.withValue(current.key) { try readHolder(for: raw) }
            try vault.record(raw, .answered(word, resolvedHolder), nowMs: nowMs)

        case .dropPending(let id):
            defer { signingOutIDs.remove(id) }
            var firstError: (any Error)?
            do { try config.secrets.delete(.signOutToken(id)) } catch { firstError = error }
            if !driver.shouldPreserveLeftoversOnDrop(id) {
                do {
                    try saveLeftovers(nil, id: id)
                } catch {
                    Self.logFailure("messages.pendingSignOut", error)
                }
            }
            do {
                let remaining = try readPendingSignOutIDs().filter { $0 != id }
                try savePendingSignOutIDs(remaining)
            } catch {
                if firstError == nil { firstError = error }
            }
            liveTokens.remove(id)
            if let s = current.stored, !s.invalid, let currentAccount = ID16(uuidString: s.accountID),
               let remainingItems = try? Set(config.secrets.signOutTokenIDs()),
               !remainingItems.contains(id)
            {
                let preserving = Set(remainingItems.filter { hasLeftovers($0) })
                if (try? vault.forget(except: currentAccount, preserving: preserving)) ?? 0 > 0 {
                    vaultGeneration += 1
                }
            }
            if (try? readPendingSignOutIDs())?.isEmpty == true { forgetLocalKeyAfterSignOut() }
            if let firstError { throw firstError }

        case .revalidateErase(let expected):
            try revalidateErase(
                expected,
                deleteAccountKey: false,
                checkSessionItem: true,
                plannedPendingFolderErase: driver.plannedPendingFolderErase() == true
            )

        case .erase(let deleteAccountKey, let expected, let checkSessionItem, let pendingDeleteAccounts):
            try revalidateErase(
                expected,
                deleteAccountKey: deleteAccountKey,
                checkSessionItem: checkSessionItem,
                pendingDeleteAccounts: pendingDeleteAccounts,
                plannedPendingFolderErase: driver.plannedPendingFolderErase() == true
            )
            // Save the old account's captured leftovers durably before marking or erasing the folder.
            if let capture = driver.eraseLeftovers {
                guard expected.sessionItemTokenID == capture.id else {
                    throw AccountLifecycle.StaleError.sessionChanged
                }
                if !driver.eraseLeftoversSaved() {
                    let hasCapture = capture.leftovers.map { !$0.isEmpty } ?? false
                    if hasCapture || hasLeftovers(capture.id) {
                        _ = try saveLeftovers(merging: capture.leftovers, id: capture.id, expectedAccount: capture.account)
                    }
                    driver.markEraseLeftoversSaved()
                }
            }
            // Persist an outstanding folder-erase obligation durably BEFORE removing any ownership
            // evidence for every erase that leaves the folder (Sign Out, switch, delete). If local
            // presence cannot be read or the marker write fails, abort the erase step (keeping the
            // session) per the planner's failure policy (C4/A4, C6/A5, round 12).
            let preEraseFiles = localFilesState()
            guard !preEraseFiles.anyUnreadable else {
                throw CocoaError(.fileReadUnknown)
            }
            // Durably mark journal taps lost and open the countdown sign-out intent BEFORE writing
            // `pending-folder-erase` or removing store files/secrets (L2 r1 #5, L2 r2 F4a, F7).
            let signOutTag: String
            if let prepersisted = driver.prepersistedCountdownSignOutTag(for: current.key) {
                signOutTag = prepersisted
            } else {
                do {
                    signOutTag = try persistCountdownSignOutIntent()
                } catch {
                    driver.recordEraseError(error)
                    throw error
                }
            }
            if current.stored != nil || preEraseFiles.anyPresent {
                try savePendingFolderErase(true)
            }
            // Only an account-deletion erase carries a session-end notice (e.g. `.accountDeleted`),
            // and never when finishing an interrupted deletion on restart (`allowEraseNotice == false`).
            let notice = (deleteAccountKey && driver.allowEraseNotice()) ? driver.eraseNotice : nil
            let (erasedKey, filesRemoved) = performEraseLocal(
                deleteAccountKey: deleteAccountKey,
                notice: notice,
                persistedCountdownSignOutTag: signOutTag
            )
            driver.setReplacedKey(erasedKey)
            guard filesRemoved, !localFilesState().anyPresentOrUnreadable else {
                throw CocoaError(.fileWriteUnknown)
            }
            if !pendingDeleteAccounts.isEmpty {
                for account in pendingDeleteAccounts {
                    _ = removeLaterLeftovers(for: account)
                }
                var deletes = try readPendingDeletes()
                var changed = false
                for account in pendingDeleteAccounts {
                    guard var record = deletes[account] else { continue }
                    record.localErased = true
                    if record.isComplete {
                        deletes.removeValue(forKey: account)
                    } else {
                        deletes[account] = record
                    }
                    changed = true
                }
                if changed { try savePendingDeletes(deletes) }
            }
            if cachedPendingFolderErase || ((try? readPendingFolderErase()) ?? true) {
                try savePendingFolderErase(false)
            }

        case .deleteEverything(let account, let scope):
            if let eraseErr = driver.eraseError(), Self.isCountdownLockTimeout(eraseErr) { return }
            _ = removeLaterLeftovers(for: account)
            let effectiveScope: AccountLifecycle.DeletionScope =
                (scope == .wholeVault && (current.stored == nil || current.stored?.accountID == account.uuidString))
                ? .wholeVault
                : .accountOnly
            try deleteAccountSecrets(account: account, scope: effectiveScope)
            var remaining = try readPendingDeletes()
            if var record = remaining[account] {
                record.secretsDeleted = true
                if record.isComplete {
                    remaining.removeValue(forKey: account)
                } else {
                    remaining[account] = record
                }
                try savePendingDeletes(remaining)
            }

        case .readStartFreshTokens(let account):
            if let expectedKey = driver.startFreshCheck {
                guard current.key == expectedKey, current.live else { throw MessagesError.notSignedIn }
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
        checkSessionItem: Bool = true,
        pendingDeleteAccounts: [ID16] = [],
        plannedPendingFolderErase: Bool = false
    ) throws {
        guard lifecycleGeneration == expected.sessionEpoch else {
            throw AccountLifecycle.StaleError.sessionChanged
        }
        let currentAccount = current.stored.flatMap { ID16(uuidString: $0.accountID) }
        let currentFileTokenID = current.stored?.tokenID.flatMap(Hex.decode).flatMap(ID16.init)
        guard currentAccount == expected.account, currentFileTokenID == expected.sessionFileTokenID else {
            throw AccountLifecycle.StaleError.sessionChanged
        }
        // Re-read the on-disk session file owner immediately before any destructive erase: abort
        // if `session.json` cannot be read or is owned by an account the plan did not expect (R4-C1/A1).
        switch readSessionFile() {
        case .absent:
            break
        case .unreadable:
            throw AccountLifecycle.StaleError.sessionChanged
        case .loaded(let onDisk):
            guard let onDiskAccount = ID16(uuidString: onDisk.accountID) else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            let expectedOnDisk: Bool
            if let expectedAccount = expected.account {
                expectedOnDisk = (onDiskAccount == expectedAccount)
            } else if deleteAccountKey, pendingDeleteAccounts.contains(onDiskAccount) {
                expectedOnDisk = true
            } else if !deleteAccountKey, plannedPendingFolderErase {
                expectedOnDisk = true
            } else {
                expectedOnDisk = false
            }
            guard expectedOnDisk else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
        }
        guard checkSessionItem else { return }
        if deleteAccountKey {
            let currentItemID = try config.secrets.readThreeWay(.session).valueOrAbsent().flatMap(AccountLifecycle.tokenID(of:))
            if let currentItemID,
               currentItemID != expected.sessionItemTokenID,
               expected.sessionFileTokenID == nil || currentItemID != expected.sessionFileTokenID
            {
                throw AccountLifecycle.StaleError.sessionChanged
            }
        } else {
            let currentItemID = try config.secrets.readThreeWay(.session).valueOrAbsent().flatMap(AccountLifecycle.tokenID(of:))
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
            var checkUnreadable = false
            let check: Data?
            if self.current.stored?.invalid == true {
                do {
                    check = try self.vault.check()
                } catch {
                    check = nil
                    checkUnreadable = true
                }
            } else {
                check = nil
            }
            if let check, let id = AccountLifecycle.tokenID(of: check) {
                tokens[id] = check
            }
            for id in ids where tokens[id] == nil {
                if let raw = self.tokenBytes(for: id) { tokens[id] = raw }
            }
            let snapshot = LifecycleStatusSnapshot(
                tokens: tokens,
                generation: self.vaultGeneration,
                key: self.current.key,
                account: self.current.stored?.accountID,
                check: check,
                checkUnreadable: checkUnreadable
            )
            driver.setStatusSnapshot(snapshot)
            return AccountLifecycle.StatusContext(generation: snapshot.generation, epoch: self.lifecycleGeneration)
        }
    }

    static func lifecycleEndReason(_ reason: MessagesSessionEnd?) -> AccountLifecycle.EndReason? {
        switch reason {
        case .replaced: .replaced
        case .removed: .removed
        case .accountDeleted: .accountDeleted
        case nil: nil
        }
    }

    static func sessionEndReason(_ reason: AccountLifecycle.EndReason?) -> MessagesSessionEnd? {
        switch reason {
        case .replaced: .replaced
        case .removed: .removed
        case .accountDeleted: .accountDeleted
        case nil: nil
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
                word: word,
                reason: Self.lifecycleEndReason(reason)
            )
        }
    }

    private func runFinishStatusCheckSync(
        id: ID16,
        reply: AccountLifecycle.StatusReply,
        context: AccountLifecycle.StatusContext,
        driver: LifecycleDriver,
        suppressTimeoutLog: Bool
    ) -> (listedLive: Bool, lockTimedOut: Bool) {
        guard vaultGeneration == context.generation else { return (false, false) }
        let snapshot = driver.statusSnapshot()
        guard let raw = snapshot.tokens[id], !snapshot.checkUnreadable else { return (false, false) }
        let currentCheck: Data?
        do {
            currentCheck = try vault.check()
        } catch {
            return (false, false)
        }
        let isActiveCheck = raw == snapshot.check
            && current.key == snapshot.key
            && lifecycleGeneration == context.epoch
            && current.stored?.accountID == snapshot.account
            && current.stored?.invalid == true
            && currentCheck == snapshot.check
        let word = AccountLifecycle.resolveStatusWord(from: reply, isActiveCheck: isActiveCheck)
        if case .sessionInvalid(_, _, _, let reason) = reply {
            driver.setLastStatusEndReason(Self.sessionEndReason(reason))
        } else {
            driver.setLastStatusEndReason(nil)
        }
        driver.setAllowEraseNotice(true)
        let state = lifecycleState()
        driver.setPlannedPendingFolderErase(
            state.unreadable.contains(.pendingFolderErase) ? nil : state.pendingFolderErase
        )
        let listedLive = AccountLifecycle.runAnsweredSync(
            id: id,
            word: word,
            state: state,
            noteLiveToken: { self.liveTokens.insert($0) },
            clearLiveToken: { self.liveTokens.remove($0) },
            perform: { try self.performLifecycleStep($0, driver: driver) },
            onContinueError: {
                if !(suppressTimeoutLog && Self.isCountdownLockTimeout($1)) {
                    Self.logFailure(Self.lifecycleLogSite(for: $0), $1)
                }
            }
        )
        let lockTimedOut = driver.eraseError().map(Self.isCountdownLockTimeout) ?? false
        return (listedLive, lockTimedOut)
    }

    func finishStatusCheck(
        id: ID16,
        reply: AccountLifecycle.StatusReply,
        context: AccountLifecycle.StatusContext,
        driver: LifecycleDriver
    ) async -> Bool {
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        return await MessagesEngine.$bound.withValue(nil) {
            await LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                let first = self.runFinishStatusCheckSync(
                    id: id,
                    reply: reply,
                    context: context,
                    driver: driver,
                    suppressTimeoutLog: true
                )
                guard first.lockTimedOut else { return first.listedLive }
                let keyAtTry = self.current.key
                do {
                    let tag = try await self.persistCountdownSignOutIntentAsync()
                    driver.clearEraseError()
                    driver.setPrepersistedCountdownSignOut(tag: tag, key: keyAtTry)
                    return self.runFinishStatusCheckSync(
                        id: id,
                        reply: reply,
                        context: context,
                        driver: driver,
                        suppressTimeoutLog: false
                    ).listedLive
                } catch {
                    // Pending delete is already durably recorded on disk (`localErased = false`),
                    // so the next `.start` pass completes `.erase` and `.deleteEverything`.
                    Self.logFailure("messages.deleteAccount", error)
                    return first.listedLive
                }
            }
        }
    }

    func prepareSignOutOnServer(_ id: ID16, driver: LifecycleDriver) async throws -> AccountLifecycle.SignOutTicket? {
        try await withThrowingLifecycleGateSync {
            guard !self.signingOutIDs.contains(id) else { return nil }
            let raw = try self.config.secrets.readThreeWay(.signOutToken(id)).valueOrAbsent()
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
        let loadedLeftovers: SignOutLeftovers?
        do {
            loadedLeftovers = try readLeftovers(ticket.id)
        } catch {
            return nil
        }
        if var left = loadedLeftovers {
            let knownTokenAccount: ID16?
            do {
                if let entry = try vault.entries()[ticket.id], entry.account != ResetProofVault.unknownAccount {
                    knownTokenAccount = entry.account
                } else {
                    knownTokenAccount = nil
                }
            } catch {
                return nil
            }
            if let knownTokenAccount {
                if ID16(uuidString: left.account) != knownTokenAccount {
                    Self.logDroppedForeignLeftovers()
                    do {
                        try saveLeftovers(nil, id: ticket.id)
                    } catch {
                        Self.logFailure("messages.pendingSignOut", error)
                    }
                } else {
                    switch await flushLeftoversOutcome(&left, token: encoded) {
                    case .done:
                        do {
                            try saveLeftovers(nil, id: ticket.id)
                        } catch {
                            Self.logFailure("messages.pendingSignOut", error)
                        }
                    case .sessionEnded:
                        left.records = []
                        left.forget = []
                        left.settings = []
                        left.settingsKnown = nil
                        left.profile = nil
                        do {
                            try saveLeftovers(nil, id: ticket.id)
                        } catch {
                            Self.logFailure("messages.pendingSignOut", error)
                        }
                    case .retry:
                        do {
                            try saveLeftovers(left, id: ticket.id)
                        } catch {
                            Self.logFailure("messages.pendingSignOut", error)
                        }
                        return nil
                    case .unbound:
                        // Unbound session: settings and profile from a switch/Sign Out capture
                        // would be stale by the time a later session sends them; carry only the
                        // remaining sealed records and forgets into `later-<account>.json`
                        // durably before removing the token's leftovers file.
                        if !left.settings.isEmpty || left.profile != nil {
                            Self.log.error("messages.leftovers dropped settings/profile on unbound session")
                            left.settings = []
                            left.settingsKnown = nil
                            left.profile = nil
                            left.liveOwned = nil
                        }
                        if !left.isEmpty {
                            do {
                                try saveLaterLeftovers(merging: left, account: knownTokenAccount)
                            } catch {
                                Self.logFailure("messages.pendingSignOut", error)
                                return nil
                            }
                        }
                        do {
                            try saveLeftovers(nil, id: ticket.id)
                        } catch {
                            Self.logFailure("messages.pendingSignOut", error)
                        }
                    }
                }
            } else {
                Self.logUnprovenOwnerLeftovers()
                driver.markPreserveLeftoversOnDrop(ticket.id)
            }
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

    private func runFinishSignOutOnServerSync(
        ticket: AccountLifecycle.SignOutTicket,
        confirmation: AccountLifecycle.SignOutConfirmation?,
        driver: LifecycleDriver,
        suppressTimeoutLog: Bool
    ) -> Bool {
        guard let confirmation else {
            signingOutIDs.remove(ticket.id)
            return false
        }
        let effectiveWord = vaultGeneration == ticket.generation ? confirmation.word : nil
        let state = lifecycleState()
        driver.setPlannedPendingFolderErase(
            state.unreadable.contains(.pendingFolderErase) ? nil : state.pendingFolderErase
        )
        AccountLifecycle.runSignOutConfirmedSync(
            id: ticket.id,
            word: effectiveWord,
            state: state,
            clearLiveToken: { self.liveTokens.remove($0) },
            cancelSignOutInFlight: { self.signingOutIDs.remove($0) },
            perform: { try self.performLifecycleStep($0, driver: driver) },
            onContinueError: {
                if !(suppressTimeoutLog && Self.isCountdownLockTimeout($1)) {
                    Self.logFailure(Self.lifecycleLogSite(for: $0), $1)
                }
            }
        )
        return driver.eraseError().map(Self.isCountdownLockTimeout) ?? false
    }

    func finishSignOutOnServer(
        ticket: AccountLifecycle.SignOutTicket,
        confirmation: AccountLifecycle.SignOutConfirmation?,
        driver: LifecycleDriver
    ) async {
        let acquired = await enterLifecycleGate()
        var held = LifecycleGateContext.heldEngines
        held.insert(lifecycleGateID)
        await MessagesEngine.$bound.withValue(nil) {
            await LifecycleGateContext.$heldEngines.withValue(held) {
                defer { if acquired { self.leaveLifecycleGate() } }
                let timedOut = self.runFinishSignOutOnServerSync(
                    ticket: ticket,
                    confirmation: confirmation,
                    driver: driver,
                    suppressTimeoutLog: true
                )
                guard timedOut else { return }
                let keyAtTry = self.current.key
                do {
                    let tag = try await self.persistCountdownSignOutIntentAsync()
                    self.signingOutIDs.insert(ticket.id)
                    driver.clearEraseError()
                    driver.setPrepersistedCountdownSignOut(tag: tag, key: keyAtTry)
                    _ = self.runFinishSignOutOnServerSync(
                        ticket: ticket,
                        confirmation: confirmation,
                        driver: driver,
                        suppressTimeoutLog: false
                    )
                } catch {
                    // `runSignOutConfirmedSync` aborted before `.dropPending` and cleared
                    // `signingOutIDs`, so the pending sign-out stays on disk for the next pass.
                    Self.logFailure("messages.pendingSignOut", error)
                }
            }
        }
    }

    private func tokenBytes(for id: ID16) -> Data? {
        if let token = current.token, let raw = Base64URL.decode(token), AccountLifecycle.tokenID(of: raw) == id { return raw }
        if let raw = (try? config.secrets.read(.session)).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        if let raw = (try? vault.token(withID: id)).flatMap({ $0 }) { return raw }
        if let raw = (try? config.secrets.read(.signOutToken(id))).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        return nil
    }

    struct PendingDeleteRecord: Codable, Equatable, Sendable {
        var account: String
        var wholeVault: Bool
        var localErased: Bool?
        var secretsDeleted: Bool?
    }

    var pendingDeletesURL: URL? { config.directory?.appending(path: "pending-deletes.json") }
    private var pendingFolderEraseURL: URL? { config.directory?.appending(path: "pending-folder-erase") }
    private var pendingSignOutIntentURL: URL? { config.directory?.appending(path: "pending-signout-intent") }

    /// Three-way read of the `(accountID, tokenID)` owner of `current` for scoping
    /// `pending-signout-intent` (round 16, items 2 & 3).
    enum SignOutIntentOwnerRead: Equatable, Sendable {
        case owned(PendingSignOutIntent)
        case absent
        case unreadable
    }

    func currentSignOutIntentOwnerThreeWay() -> SignOutIntentOwnerRead {
        if sessionFileUnreadable {
            return .unreadable
        }
        guard let stored = current.stored, let account = ID16(uuidString: stored.accountID) else {
            return .absent
        }
        if let token = current.token,
           let raw = Base64URL.decode(token),
           let id = AccountLifecycle.tokenID(of: raw)
        {
            return .owned(PendingSignOutIntent(accountID: account.uuidString, tokenID: id.hex))
        }
        if let hex = stored.tokenID,
           let id = Hex.decode(hex).flatMap(ID16.init)
        {
            return .owned(PendingSignOutIntent(accountID: account.uuidString, tokenID: id.hex))
        }
        if sessionItemUnreadable {
            return .unreadable
        }
        switch config.secrets.readThreeWay(.session) {
        case .present(let raw):
            guard let id = AccountLifecycle.tokenID(of: raw) else {
                return .unreadable
            }
            return .owned(PendingSignOutIntent(accountID: account.uuidString, tokenID: id.hex))
        case .absent:
            return .absent
        case .unreadable:
            return .unreadable
        }
    }

    /// The `(accountID, tokenID)` owner of `current` for scoping `pending-signout-intent` (B1).
    func currentSignOutIntentOwner() -> PendingSignOutIntent? {
        if case .owned(let owner) = currentSignOutIntentOwnerThreeWay() {
            return owner
        }
        return nil
    }

    /// True only when a non-pending-clear Sign Out intent marker is remembered for the exact
    /// currently loaded session (same account id and session token id; round 14, B1).
    var pendingSignOutIntentMatchesCurrent: Bool {
        guard !pendingSignOutIntentClearOwed,
              let intent = cachedPendingSignOutIntent,
              let owner = currentSignOutIntentOwner()
        else { return false }
        return intent.matchesOwner(owner)
    }

    /// Single admission-gate state: true while a remembered owner-bound explicit Sign Out intent
    /// applies to the current session. While true, the account is treated as signed out to
    /// everything except the foreground Sign Out retry (`Self.signOutRetry`).
    var signOutQuarantined: Bool {
        pendingSignOutIntentMatchesCurrent
    }

    /// Result of loading `pending-signout-intent` at boot/reconcile, distinguishing the exact
    /// legacy 1-byte marker `Data([1])` (unowned, removed with no action) from genuine I/O or
    /// JSON decode errors (round 15, item 4).
    enum PendingSignOutIntentLoad: Equatable, Sendable {
        case present(PendingSignOutIntent)
        case absent
        case legacyUnowned
        case unreadable
    }

    func readPendingSignOutIntentLoad() -> PendingSignOutIntentLoad {
        guard let url = pendingSignOutIntentURL else {
            if let memory = memoryPendingSignOutIntent {
                return .present(memory)
            }
            return .absent
        }
        switch FileRead.bytes(at: url) {
        case .absent:
            return .absent
        case .unreadable:
            return .unreadable
        case .present(let data):
            if data == Data([1]) {
                return .legacyUnowned
            }
            do {
                let decoded = try JSONDecoder().decode(PendingSignOutIntent.self, from: data)
                guard let account = ID16(uuidString: decoded.accountID),
                      let tokenID = Hex.decode(decoded.tokenID).flatMap(ID16.init)
                else {
                    return .unreadable
                }
                return .present(PendingSignOutIntent(
                    accountID: account.uuidString,
                    tokenID: tokenID.hex,
                    sealFailures: PendingSignOutIntent.sanitizedSealFailures(decoded.sealFailures)
                ))
            } catch {
                return .unreadable
            }
        }
    }

    func readPendingSignOutIntentThreeWay() -> ThreeWayRead<PendingSignOutIntent> {
        guard let url = pendingSignOutIntentURL else {
            if let memory = memoryPendingSignOutIntent {
                return .present(memory)
            }
            return .absent
        }
        return FileRead.read(at: url) { data -> PendingSignOutIntent in
            let decoded = try JSONDecoder().decode(PendingSignOutIntent.self, from: data)
            guard let account = ID16(uuidString: decoded.accountID),
                  let tokenID = Hex.decode(decoded.tokenID).flatMap(ID16.init)
            else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return PendingSignOutIntent(
                accountID: account.uuidString,
                tokenID: tokenID.hex,
                sealFailures: PendingSignOutIntent.sanitizedSealFailures(decoded.sealFailures)
            )
        }
    }

    func readPendingSignOutIntent() throws -> PendingSignOutIntent? {
        try readPendingSignOutIntentThreeWay().valueOrAbsent()
    }

    private func savePendingSignOutIntent(_ intent: PendingSignOutIntent?) throws {
        guard let url = pendingSignOutIntentURL, let directory = config.directory else {
            memoryPendingSignOutIntent = intent
            cachedPendingSignOutIntent = intent
            pendingSignOutIntentUnreadable = false
            pendingSignOutIntentClearOwed = false
            return
        }
        guard let intent else {
            try FileRead.removeIfPresent(at: url)
            cachedPendingSignOutIntent = nil
            memoryPendingSignOutIntent = nil
            pendingSignOutIntentUnreadable = false
            pendingSignOutIntentClearOwed = false
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(intent).write(to: url, options: [.atomic])
        cachedPendingSignOutIntent = intent
        memoryPendingSignOutIntent = intent
        pendingSignOutIntentUnreadable = false
        pendingSignOutIntentClearOwed = false
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path
        )
        #endif
    }

    func rememberPendingSignOutIntent(_ owner: PendingSignOutIntent, sealFailures: [String: Int]? = nil) {
        var intent = owner
        if let sealFailures {
            intent.sealFailures = PendingSignOutIntent.sanitizedSealFailures(sealFailures)
        } else if intent.sealFailures.isEmpty,
                  !pendingSignOutIntentClearOwed,
                  let existing = cachedPendingSignOutIntent,
                  existing.matchesOwner(owner),
                  !existing.sealFailures.isEmpty
        {
            intent.sealFailures = PendingSignOutIntent.sanitizedSealFailures(existing.sealFailures)
        } else {
            intent.sealFailures = PendingSignOutIntent.sanitizedSealFailures(intent.sealFailures)
        }
        cachedPendingSignOutIntent = intent
        pendingSignOutIntentClearOwed = false
        do {
            try savePendingSignOutIntent(intent)
        } catch {
            Self.logFailure("messages.pendingSignOut", error)
        }
    }

    /// Immediately hides the account from extensions, subscribers, notifications, and badge when
    /// a remembered Sign Out intent applies to `key` (round 15, item 2; round 16, item 4).
    func applySignOutQuarantine(for key: SessionKey) {
        guard current.key == key, current.live else { return }
        endNotice = nil
        Self.$bound.withValue(key) {
            stopLoops()
            invalidateSharedSessionForSignOut(fresh: true)
            emitSignOutQuarantined()
            emit(.joinedKey(false))
            emit(.sessionEnd(nil))
            emit(.account(accountState))
            emit(.signInMethod(nil))
            emit(.bannedRule(nil))
            emit(.sessionAccountID(nil))
            emit(.codeFingerprint(nil))
            emit(.profile(MessagesProfile()))
            emit(.unsentCount(0))
            emit(.conversations([]))
            emit(.requests([]))
            emit(.friends([]))
            emit(.blocked([]))
            photosPublished = [:]
            emit(.photos([:]))
            resetCommentMentions()
        }
    }

    @discardableResult
    func clearPendingSignOutIntent() -> Bool {
        pendingSignOutIntentClears &+= 1
        guard let url = pendingSignOutIntentURL else {
            cachedPendingSignOutIntent = nil
            memoryPendingSignOutIntent = nil
            pendingSignOutIntentUnreadable = false
            pendingSignOutIntentClearOwed = false
            emitSignOutQuarantined()
            return true
        }
        do {
            try FileRead.removeIfPresent(at: url)
        } catch {
            pendingSignOutIntentClearOwed = true
            Self.logFailure("messages.pendingSignOut", error)
            emitSignOutQuarantined()
            return false
        }
        cachedPendingSignOutIntent = nil
        memoryPendingSignOutIntent = nil
        pendingSignOutIntentUnreadable = false
        pendingSignOutIntentClearOwed = false
        emitSignOutQuarantined()
        return true
    }

    func readPendingFolderErase() throws -> Bool {
        pendingFolderEraseReads += 1
        if pendingFolderEraseReadFailuresRemaining > 0 {
            pendingFolderEraseReadFailuresRemaining -= 1
            throw CocoaError(.fileReadUnknown)
        }
        if pendingFolderEraseReadFails { throw CocoaError(.fileReadUnknown) }
        guard let url = pendingFolderEraseURL else { return memoryPendingFolderErase }
        return try FileRead.bytes(at: url).valueOrAbsent() != nil
    }

    func savePendingFolderErase(_ owed: Bool) throws {
        if owed, pendingFolderEraseWriteFails { throw CocoaError(.fileWriteUnknown) }
        guard let url = pendingFolderEraseURL, let directory = config.directory else {
            memoryPendingFolderErase = owed
            cachedPendingFolderErase = owed
            return
        }
        if !owed {
            try FileRead.removeIfPresent(at: url)
            cachedPendingFolderErase = false
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: url, options: [.atomic])
        cachedPendingFolderErase = true
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path
        )
        #endif
    }

    func readPendingDeletes() throws -> [ID16: AccountLifecycle.PendingDelete] {
        if pendingDeletesReadFailuresRemaining > 0 {
            pendingDeletesReadFailuresRemaining -= 1
            throw CocoaError(.fileReadUnknown)
        }
        guard let url = pendingDeletesURL else { return memoryPendingDeletes }
        switch ledgerRecoveryMarkerState(.pendingDeletes) {
        case .present:
            throw LedgerParseError.damaged
        case .unreadable(let error):
            throw error
        case .absent:
            break
        }
        switch FileRead.bytes(at: url) {
        case .absent:
            resetLedgerDamageCount(.pendingDeletes)
            return [:]
        case .unreadable(let error):
            throw error
        case .present(let data):
            let parsed = try Self.parsePendingDeletesStrict(data)
            resetLedgerDamageCount(.pendingDeletes)
            return parsed
        }
    }

    func savePendingDeletes(_ deletes: [ID16: AccountLifecycle.PendingDelete]) throws {
        guard let url = pendingDeletesURL, let directory = config.directory else {
            memoryPendingDeletes = deletes
            cachedPendingDeletes = deletes
            return
        }
        if deletes.isEmpty {
            try FileRead.removeIfPresent(at: url)
            cachedPendingDeletes = [:]
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let records = deletes.keys.sorted().map { account in
            let record = deletes[account] ?? AccountLifecycle.PendingDelete(scope: .wholeVault)
            return PendingDeleteRecord(
                account: account.hex,
                wholeVault: record.scope == .wholeVault,
                localErased: record.localErased,
                secretsDeleted: record.secretsDeleted
            )
        }
        try JSONEncoder().encode(records).write(to: url, options: [.atomic])
        cachedPendingDeletes = deletes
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
        case .recordPendingDelete, .scopePendingDeletes, .confirmLocalErased, .deleteEverything:
            "messages.deleteAccount"
        case .keepCheck:
            "messages.endedSession"
        default:
            "messages.resetProof"
        }
    }

    /// `eraseLocal` without a suspension point, routed through the lifecycle planner.
    /// Schedules an async retry if `.erase` hits transient countdown lock contention so work is
    /// never dropped.
    @discardableResult
    func eraseLocalNow(deleteAccountKey: Bool, notice: MessagesSessionEnd? = nil) -> Bool {
        let event: AccountLifecycle.Event
        if deleteAccountKey {
            guard let account = current.stored.flatMap({ ID16(uuidString: $0.accountID) }) else { return false }
            event = .deleteAccount(account: account, askedGeneration: lifecycleGeneration)
        } else {
            event = .endLocal
        }
        let outcome = runLifecycleSyncResult(event, notice: notice)
        if outcome.lockTimedOut {
            MessagesEngine.$bound.withValue(nil) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    _ = Task {
                        _ = await self.runLocalLifecycleWithAsyncLockRetry(event, notice: notice)
                    }
                }
            }
        }
        return outcome.succeeded
    }

    /// Reconciles armed countdown records against what rang while Plain was away while the store
    /// is still open, before destructive lifecycle steps remove it (L2 r1 #5).
    private func reconcileCountdownsBeforeSignOut() async {
        guard let runner = countdownEffectsRunner,
              let account = current.stored.flatMap({ ID16(uuidString: $0.accountID) }),
              let signOutTag = CountdownAccountTag.make(account: account, readingFrom: config.secrets),
              !signOutTag.isEmpty
        else { return }
        await runner.reconcileArmedBeforeSignOut(accountTag: signOutTag)
    }

    private nonisolated static func isCountdownLockTimeout(_ error: any Error) -> Bool {
        if let journalError = error as? CountdownIntakeJournal.Failure, journalError == .lockTimedOut {
            return true
        }
        if let effectsError = error as? CountdownAccountEffectsStore.PersistenceError, effectsError == .lockTimedOut {
            return true
        }
        return false
    }

    private func resolveCountdownSignOutTag() -> String {
        let account = current.stored.flatMap { ID16(uuidString: $0.accountID) }
        let computedTag = account.flatMap { CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }
        if let computedTag, !computedTag.isEmpty {
            return computedTag
        }
        return CountdownAccountEffectsStore.anyAccountSignOutTag
    }

    /// Captures the signing-out account's countdown tag (failing closed to wildcard when unavailable),
    /// marks every pending journal tap lost, and durably writes + verifies the open sign-out intent
    /// before any destructive erasure step (L2 r1 #5, L2 r2 F4a, Ruling A, F7). Nonblocking: throws
    /// `.lockTimedOut` immediately if contended so async lifecycle callers retry cooperatively off
    /// the cooperative thread pool.
    private func persistCountdownSignOutIntent() throws -> String {
        let signOutTag = resolveCountdownSignOutTag()
        try countdownIntakeJournal?.markAllTapsLostSync(for: signOutTag, retiringEpoch: currentBatchEpoch)
        try countdownEffectsStore.openSignOutSync(for: signOutTag)
        return signOutTag
    }

    /// Cooperative async counterpart to `persistCountdownSignOutIntent()` that waits up to the
    /// full lock deadline off the cooperative thread pool before failing closed.
    private func persistCountdownSignOutIntentAsync() async throws -> String {
        let signOutTag = resolveCountdownSignOutTag()
        let retiringEpoch = currentBatchEpoch
        if let journal = countdownIntakeJournal {
            try await journal.markAllTapsLost(for: signOutTag, retiringEpoch: retiringEpoch)
        }
        try await countdownEffectsStore.setSignOutOpen(for: signOutTag)
        return signOutTag
    }

    private func retirementLcBoundary(for accountTag: String, journal: CountdownIntakeJournal) -> Int64? {
        guard !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else {
            return nil
        }
        let journalHighest = journal.knownHighestLc(for: accountTag)
        let engineHighest = countdownNextLcByAccount[accountTag].map { max($0 - 1, 0) }
        switch (journalHighest, engineHighest) {
        case (let j?, let e?): return max(j, e)
        case (let j?, nil): return j
        case (nil, let e?): return e
        case (nil, nil): return nil
        }
    }

    private func retirementLcBoundariesByAccount(journal: CountdownIntakeJournal) -> [String: Int64] {
        var out = journal.knownHighestLcByAccount()
        for (tag, nextLc) in countdownNextLcByAccount {
            let engineHighest = max(nextLc - 1, 0)
            if let existing = out[tag] {
                out[tag] = max(existing, engineHighest)
            } else {
                out[tag] = engineHighest
            }
        }
        return out
    }

    private func adoptedCountdownAccountTagForRetryCheck() -> String? {
        guard !signOutQuarantined,
              let session,
              session.invalid == false,
              session.banned == false,
              token != nil,
              let account = own?.account ?? ID16(uuidString: session.accountID)
        else { return nil }
        let tag = CountdownAccountTag.make(account: account, readingFrom: config.secrets)
        guard let tag, !tag.isEmpty else { return nil }
        return tag
    }

    private func retriedSignOutOpenDecision(
        for signOutTag: String,
        retiringEpoch: Int
    ) -> (skip: Bool, keepingAccountTag: String?) {
        guard currentBatchEpoch > retiringEpoch else { return (false, nil) }
        guard let currentTag = adoptedCountdownAccountTagForRetryCheck() else {
            return (false, nil)
        }
        if CountdownAccountEffectsStore.isWildcardSignOutTag(signOutTag) {
            return (false, currentTag)
        }
        if currentTag == signOutTag {
            return (true, nil)
        }
        return (false, nil)
    }

    #if DEBUG
    func setOnCountdownTapRetirementRetry(_ hook: (@Sendable (Int, Int) async -> Void)?) {
        onCountdownTapRetirementRetry = hook
    }
    #endif

    /// Nonblocking synchronous best-effort journal tap retirement for synchronous actor handlers,
    /// falling back to a cooperative async task with bounded lock-timeout backoff on contention.
    /// Captures the highest known `lc` boundary at first retirement attempt so delayed retries
    /// never mark taps appended by a re-adopted session lost.
    func markCountdownTapsLostBestEffortSync(for accountTag: String, retiringEpoch: Int) {
        guard let journal = countdownIntakeJournal else { return }
        do {
            try journal.markAllTapsLostSync(for: accountTag, retiringEpoch: retiringEpoch)
        } catch CountdownIntakeJournal.Failure.lockTimedOut {
            let throughLc = retirementLcBoundary(for: accountTag, journal: journal)
            let throughLcByAccount = CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag)
                ? retirementLcBoundariesByAccount(journal: journal)
                : nil
            #if DEBUG
            let retryHook = onCountdownTapRetirementRetry
            #endif
            MessagesEngine.$bound.withValue(nil) {
                _ = Task {
                    let delays = [0.0] + CountdownChoices.lockTimeoutRetryBackoff
                    for (attempt, delay) in delays.enumerated() {
                        if delay > 0 {
                            try? await Task.sleep(for: .seconds(delay))
                        }
                        #if DEBUG
                        if let retryHook {
                            await retryHook(retiringEpoch, attempt)
                        }
                        #endif
                        guard !Task.isCancelled else { return }
                        do {
                            try await journal.markAllTapsLost(
                                for: accountTag,
                                retiringEpoch: retiringEpoch,
                                throughLc: throughLc,
                                throughLcByAccount: throughLcByAccount
                            )
                            return
                        } catch CountdownIntakeJournal.Failure.lockTimedOut {
                            continue
                        } catch {
                            return
                        }
                    }
                }
            }
        } catch {}
    }

    /// Nonblocking synchronous best-effort countdown sign-out persistence for synchronous actor
    /// handlers (`session_invalid`, `account_banned`), falling back to cooperative async tasks with
    /// bounded lock-timeout backoff on contention so no cooperative thread blocks and work is not
    /// dropped.
    func persistCountdownSignOutBestEffortSync(for signOutTag: String, retiringEpoch: Int) {
        markCountdownTapsLostBestEffortSync(for: signOutTag, retiringEpoch: retiringEpoch)
        let effectsStore = countdownEffectsStore
        do {
            try effectsStore.openSignOutSync(for: signOutTag)
        } catch CountdownAccountEffectsStore.PersistenceError.lockTimedOut {
            MessagesEngine.$bound.withValue(nil) {
                _ = Task { [weak self] in
                    for delay in [0.0] + CountdownChoices.lockTimeoutRetryBackoff {
                        if delay > 0 {
                            try? await Task.sleep(for: .seconds(delay))
                        }
                        guard !Task.isCancelled else { return }
                        var keepTag: String? = nil
                        if let self {
                            let decision = await self.retriedSignOutOpenDecision(
                                for: signOutTag,
                                retiringEpoch: retiringEpoch
                            )
                            if decision.skip { return }
                            keepTag = decision.keepingAccountTag
                        }
                        do {
                            try await effectsStore.setSignOutOpen(for: signOutTag, keepingAccountTag: keepTag)
                            return
                        } catch CountdownAccountEffectsStore.PersistenceError.lockTimedOut {
                            continue
                        } catch {
                            return
                        }
                    }
                }
            }
        } catch {}
    }

    /// Executes the `.erase(deleteAccountKey:expected:)` step: clears local Messages state, store,
    /// and device items. Vault checks, pending-delete recording, check-credential release and
    /// `deleteEverything` are separate planned steps in `AccountLifecycle`.
    @discardableResult
    func performEraseLocal(
        deleteAccountKey: Bool,
        notice: MessagesSessionEnd? = nil,
        persistedCountdownSignOutTag: String? = nil
    ) -> (key: SessionKey, filesRemoved: Bool) {
        let signOutTag: String
        if let persistedCountdownSignOutTag {
            signOutTag = persistedCountdownSignOutTag
        } else {
            let fallbackTag = resolveCountdownSignOutTag()
            persistCountdownSignOutBestEffortSync(for: fallbackTag, retiringEpoch: currentBatchEpoch)
            signOutTag = fallbackTag
        }
        let erasingKey = current.key
        let erasingTokenID: ID16? = current.token.flatMap(Base64URL.decode).flatMap(AccountLifecycle.tokenID(of:))
            ?? current.stored?.tokenID.flatMap(Hex.decode).flatMap(ID16.init)
            ?? (try? config.secrets.readThreeWay(.session).valueOrAbsent()).flatMap { $0 }.flatMap(AccountLifecycle.tokenID(of:))
        let erasingSharedGeneration = current.sharedGeneration
        let account = current.stored.flatMap { ID16(uuidString: $0.accountID) }
        let joinedKeyHex = current.stored?.joinCheckpointKey ?? current.stored?.joinRevoked
        let oldStore = current.store
        let provisional = current.provisionalStores
        current.provisionalStores = []
        // Revoke leases, close handles and remove files under the key being erased before
        // advancing `current` (design §4, §5 [r1]).
        oldStore?.lease.revoke()
        oldStore?.close()
        for opened in provisional { opened.close() }
        let storeRemoved = removeStoreFiles(expected: erasingKey)
        let sessionRemoved = removeSessionFile(expected: erasingKey)
        let profilePhotoRemoved = removeProfilePhotoFile(expected: erasingKey)
        // Work begun under the session (an enrollment waiting for a key) stops before it writes.
        let fresh = replaceSession(.erase)
        countdownWorkLive = false
        if deleteAccountKey, let account {
            _ = removeLaterLeftovers(for: account)
            lastDeletedSession = (account, erasingKey)
            vaultGeneration += 1
            liveTokens.removeAll()
        } else if !deleteAccountKey {
            // A joined key goes first, before the session's token it is recognized by: noted on
            // disk, then deleted, so a stop or a locked phone between the two never leaves it on
            // the phone with nothing to finish the erase (the note is tried again at the next
            // start and sign-in, `forgetNotedJoinedKeys`). With no room for the note, the
            // delete is tried here alone.
            if let account {
                do { try forgetJoinedKey(of: account, key: joinedKeyHex) } catch {
                    if let local = try? config.secrets.localAccountKey(account), local.provenance == .joined,
                       joinedKeyHex == nil || local.key.publicKey.hex == joinedKeyHex
                    {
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
                // An unreadable sign-out list is neither treated as empty (never drop a local copy)
                // nor as a kept sign-out (never schedule the key-settling pass that can remove a
                // pending Start Fresh key): keep every key on this phone for the next sign-in.
                do {
                    if try readPendingSignOutIDs().isEmpty {
                        dropSettledCopies(account)
                    } else {
                        keepLocalKeyUntilSignedOut(account)
                    }
                } catch {}
            }
        }
        lastGalleryPinMs = 0
        signupTicket = nil
        pendingSwitch = nil
        endNotice = notice
        _ = clearPendingSignOutIntent()
        Self.$bound.withValue(fresh.key) {
            emit(.joinedKey(false))
            invalidateSharedSessionForSignOut(
                tokenID: erasingTokenID,
                knownGeneration: erasingSharedGeneration,
                fresh: true
            )
            emitAccount()
            emit(.codeFingerprint(nil))
            emit(.profile(MessagesProfile()))
            emit(.unsentCount(0))
            emit(.conversations([]))
            emit(.requests([]))
            emit(.friends([]))
            emit(.blocked([]))
            photosPublished = [:]
            emit(.photos([:]))
            // Comment mentions' rows went with the store (design §2.2: Sign Out and Delete Account
            // end them); what was in memory goes too.
            resetCommentMentions()
        }
        notifyCountdownSignOut(accountTag: signOutTag)
        return (fresh.key, storeRemoved && sessionRemoved && profilePhotoRemoved)
    }

    func banRule() async throws -> Int? {
        await reconcileSessionItem()
        return try await withSession {
            guard let s = scope, let token = s.token else { throw MessagesError.notSignedIn }
            let clearThrough = s.revocationSeq
            s.statusAsks &+= 1
            let ask = s.statusAsks
            do {
                let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: token)
                // Signed out, or another account, while the answer was on its way: it is not this
                // account's standing (as `resolveRevocation`).
                guard s.live, s.token == token else { throw MessagesError.notSignedIn }
                // A newer answer already applied: it is the standing, not this older one.
                guard await applyStatus(status, ask: ask, clearsRevocationThrough: clearThrough) else {
                    return s.stored?.banned == true ? s.stored?.bannedRule : nil
                }
                return status.state == "banned" ? status.rule : nil
            } catch {
                // Its own refusal never asks for the rule again: at most one ask per refusal
                // elsewhere.
                throw surfaced(error, token: token, asksRule: false)
            }
        }
    }

    /// What `GET /v1/account/status` answered for a revoked stream or bare 401 (design §6).
    enum RevocationOutcome: Equatable, Sendable {
        /// This ask's answer applied and says active.
        case confirmedActive
        /// This ask's answer was older than one already applied; the session's standing now is active.
        case supersededActive
        /// The answer ended the session, marked the account banned, or required an update
        /// (applied now, or already the session's standing).
        case ended
        /// Transport failure or no definitive answer; session state unchanged.
        case unreachable
        /// The session was replaced while waiting on the status call.
        case stale
    }

    /// True only when `seq` is still the latest revocation obligation on the live session `s`,
    /// was not superseded by a live HTTP 200 stream connect or newer clearing event, and the
    /// session is still active. Gates returning and acting on `.confirmedActive` (C1/hole 3).
    func canConfirmActive(session s: AccountSession, token: String, seq: UInt64) -> Bool {
        s.live
            && s.token == token
            && s.revocationSeq == seq
            && seq > s.streamConfirmedThrough
            && s.revocationClearedThrough <= seq
            && s.revocation == .none
            && s.stored?.invalid == false
            && s.stored?.banned == false
            && !updateRequired
    }

    /// Resolves a bare 401 `session_invalid` or a revoked stream via `GET /v1/account/status`,
    /// single flight per session (design §6). Revokes any joined key synchronously before any
    /// await. Only cancellation before the ask returns `.unreachable`; once the ask is under way,
    /// callers receive the computed outcome.
    @discardableResult
    func resolveRevocation(trigger: AccountSession.Trigger) async -> RevocationOutcome {
        await resolveRevocationWithSequence(trigger: trigger, retrySeq: nil).outcome
    }

    func resolveRevocationWithSequence(
        trigger: AccountSession.Trigger,
        retrySeq: UInt64? = nil
    ) async -> (outcome: RevocationOutcome, confirmedSeq: UInt64?) {
        guard let s = scope, let token = s.token else { return (.stale, nil) }
        if retrySeq == nil {
            revokeJoinedKey(reason: nil)
        }
        guard !Task.isCancelled else { return (.unreachable, nil) }

        let targetSeq: UInt64
        if let retrySeq {
            guard case .owed(let owedSeq, _, _) = s.revocation,
                  owedSeq >= retrySeq,
                  owedSeq > s.revocationClearedThrough
            else {
                return (.supersededActive, nil)
            }
            targetSeq = owedSeq
        } else {
            // Each new bare refusal / revoked stream gets a fresh sequence number (C2/A4) so a
            // stream connect or status ask that predated it can never clear it.
            let carriedFailures: Int = switch s.revocation {
            case .none: 0
            case .asking(_, let failures, _), .owed(_, let failures, _): failures
            }
            s.revocationSeq &+= 1
            let seq = s.revocationSeq
            s.revocation = .owed(seq: seq, failures: carriedFailures, trigger)
            if let retry = s.revocationRetry, retry.seq < seq {
                retry.task.cancel()
                s.revocationRetry = nil
            }
            targetSeq = seq
        }

        while true {
            if s.stored?.invalid == true || s.stored?.banned == true || updateRequired {
                return (.ended, nil)
            }
            guard s.live, s.token == token else { return (.stale, nil) }
            if targetSeq <= s.revocationClearedThrough {
                return (.supersededActive, nil)
            }
            if let existing = s.revocationTask {
                if existing.seq >= targetSeq {
                    let result = await existing.task.value
                    if result.outcome == .confirmedActive {
                        guard s.live, s.token == token else { return (.stale, nil) }
                        if s.stored?.invalid == true || s.stored?.banned == true || updateRequired {
                            return (.ended, nil)
                        }
                        guard let confirmedSeq = result.confirmedSeq,
                              confirmedSeq >= targetSeq,
                              canConfirmActive(session: s, token: token, seq: confirmedSeq)
                        else {
                            return (.supersededActive, nil)
                        }
                        return (.confirmedActive, confirmedSeq)
                    }
                    return (result.outcome, nil)
                }
                // A task is running for an OLDER obligation (`existing.seq < targetSeq`): wait for
                // it to finish without joining its `.supersededActive` / `.confirmedActive` answer,
                // then either accept the retry it scheduled for `targetSeq` or issue a fresh ask (C2/A4).
                let oldResult = await existing.task.value
                if oldResult.outcome == .ended { return (.ended, nil) }
                if s.stored?.invalid == true || s.stored?.banned == true || updateRequired {
                    return (.ended, nil)
                }
                guard s.live, s.token == token else { return (.stale, nil) }
                if targetSeq <= s.revocationClearedThrough {
                    return (.supersededActive, nil)
                }
                if let retriedSeq = oldResult.scheduledRetryForSeq, retriedSeq >= targetSeq {
                    return (.unreachable, nil)
                }
                if Task.isCancelled {
                    if case .owed(let owedSeq, let failures, let owedTrigger) = s.revocation,
                       owedSeq >= targetSeq,
                       s.revocationTask == nil,
                       s.revocationRetry == nil
                    {
                        scheduleRevocationRetry(seq: owedSeq, failures: max(failures, 1), trigger: owedTrigger)
                    }
                    return (.unreachable, nil)
                }
                continue
            }

            let askSeq: UInt64
            let askFailures: Int
            let askTrigger: AccountSession.Trigger
            switch s.revocation {
            case .owed(let seq, let failures, let owedTrigger) where seq >= targetSeq:
                askSeq = seq
                askFailures = failures
                askTrigger = owedTrigger
            case .asking(let seq, let failures, let askingTrigger) where seq >= targetSeq:
                askSeq = seq
                askFailures = failures
                askTrigger = askingTrigger
            default:
                askSeq = targetSeq
                askFailures = 0
                askTrigger = trigger
            }

            let key = s.key
            let task = Self.$bound.withValue(key) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    Task<AccountSession.RevocationTaskResult, Never> {
                        await self.performRevocationAsk(
                            token: token, seq: askSeq, trigger: askTrigger, priorFailures: askFailures
                        )
                    }
                }
            }
            s.revocationTask = (seq: askSeq, task: task)
            let result = await task.value
            if s.live, s.revocationTask?.task == task { s.revocationTask = nil }
            if result.outcome == .confirmedActive {
                guard s.live, s.token == token else { return (.stale, nil) }
                if s.stored?.invalid == true || s.stored?.banned == true || updateRequired {
                    return (.ended, nil)
                }
                guard let confirmedSeq = result.confirmedSeq,
                      confirmedSeq >= targetSeq,
                      canConfirmActive(session: s, token: token, seq: confirmedSeq)
                else {
                    return (.supersededActive, nil)
                }
                return (.confirmedActive, confirmedSeq)
            }
            return (result.outcome, nil)
        }
    }

    private func performRevocationAsk(
        token: String, seq: UInt64, trigger: AccountSession.Trigger, priorFailures: Int
    ) async -> AccountSession.RevocationTaskResult {
        guard let s = scope, s.token == token else { return .init(outcome: .stale, scheduledRetryForSeq: nil) }
        if let retry = s.revocationRetry, retry.seq <= seq {
            retry.task.cancel()
            s.revocationRetry = nil
        }
        if s.revocationSeq <= seq {
            s.revocation = .asking(seq: seq, failures: priorFailures, trigger)
        }
        defer {
            if s.live, s.revocationTask?.seq == seq { s.revocationTask = nil }
        }
        s.statusAsks &+= 1
        let ask = s.statusAsks
        do {
            let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: token)
            guard s.live, s.token == token else { return .init(outcome: .stale, scheduledRetryForSeq: nil) }
            let supersededByStream = seq <= s.revocationClearedThrough
            if ask <= s.statusApplied {
                if let currentSeq = s.revocation.seq, currentSeq <= seq {
                    s.revocation = .none
                }
                if s.stored == nil || s.stored?.invalid == true || s.stored?.banned == true || updateRequired {
                    return .init(outcome: .ended, scheduledRetryForSeq: nil)
                }
                return .init(outcome: .supersededActive, scheduledRetryForSeq: nil)
            }
            // Validate `state` before applying status: a 200 with a missing or unknown state is
            // inconclusive and keeps the revocation obligation retrying with backoff (C3/A3).
            guard status.state == "active" || status.state == "banned" else {
                return handleInconclusiveRevocation(
                    session: s, seq: seq, trigger: trigger, priorFailures: priorFailures,
                    supersededByStream: supersededByStream, retryAfter: nil
                )
            }
            let applied = await applyStatus(status, ask: ask, clearsRevocationThrough: seq)
            guard s.live, s.token == token else { return .init(outcome: .stale, scheduledRetryForSeq: nil) }
            if applied {
                if status.state == "banned" { return .init(outcome: .ended, scheduledRetryForSeq: nil) }
                if s.stored?.banned == true || s.stored?.invalid == true || updateRequired {
                    return .init(outcome: .ended, scheduledRetryForSeq: nil)
                }
                // Never confirm active if a live stream connect or a newer revocation obligation
                // superseded this ask (C1/hole 3): let the newer waiter run its own ask.
                if supersededByStream || !canConfirmActive(session: s, token: token, seq: seq) {
                    return .init(outcome: .supersededActive, scheduledRetryForSeq: nil)
                }
                return .init(outcome: .confirmedActive, scheduledRetryForSeq: nil, confirmedSeq: seq)
            } else {
                if let currentSeq = s.revocation.seq, currentSeq <= seq {
                    s.revocation = .none
                }
                if s.stored == nil || s.stored?.invalid == true || s.stored?.banned == true || updateRequired {
                    return .init(outcome: .ended, scheduledRetryForSeq: nil)
                }
                return .init(outcome: .supersededActive, scheduledRetryForSeq: nil)
            }
        } catch {
            let stillLive = s.live && s.token == token
            let supersededByStream = stillLive && seq <= s.revocationClearedThrough
            // The refusal answered the status call itself: never ask for the rule again (review 130-3).
            handleSessionError(error, token: token, asksRule: false)
            guard stillLive else { return .init(outcome: .stale, scheduledRetryForSeq: nil) }
            if !s.live || s.token != token || s.stored == nil || s.stored?.invalid == true || s.stored?.banned == true || updateRequired {
                if s.live { s.revocation = .none }
                return .init(outcome: .ended, scheduledRetryForSeq: nil)
            }
            let inconclusive: Bool
            let retryAfter: TimeInterval?
            switch error {
            case .transport, .notStored:
                inconclusive = true
                retryAfter = nil
            case .http(let status, let code, _, let wait):
                if status >= 500 || status == 429 || (status == 0 && code == "decode") {
                    inconclusive = true
                    retryAfter = status == 429 ? wait : nil
                } else {
                    inconclusive = false
                    retryAfter = nil
                }
            case .noLocalToken:
                inconclusive = false
                retryAfter = nil
            }
            if inconclusive {
                if ask <= s.statusApplied, s.revocationSeq <= seq {
                    if let currentSeq = s.revocation.seq, currentSeq <= seq {
                        s.revocation = .none
                    }
                    return .init(outcome: .supersededActive, scheduledRetryForSeq: nil)
                }
                return handleInconclusiveRevocation(
                    session: s, seq: seq, trigger: trigger, priorFailures: priorFailures,
                    supersededByStream: supersededByStream, retryAfter: retryAfter
                )
            }
            if ask <= s.statusApplied || supersededByStream {
                if let currentSeq = s.revocation.seq, currentSeq <= seq {
                    s.revocation = .none
                }
                return .init(outcome: .supersededActive, scheduledRetryForSeq: nil)
            }
            if let currentSeq = s.revocation.seq, currentSeq <= seq {
                s.revocation = .none
            }
            return .init(outcome: .unreachable, scheduledRetryForSeq: nil)
        }
    }

    private func handleInconclusiveRevocation(
        session s: AccountSession,
        seq: UInt64,
        trigger: AccountSession.Trigger,
        priorFailures: Int,
        supersededByStream: Bool,
        retryAfter: TimeInterval?
    ) -> AccountSession.RevocationTaskResult {
        // A newer uncleared obligation arrived while this task was in flight: never clear it, and
        // schedule the session-owned retry for the newest obligation (C2/A4).
        if let newestSeq = s.revocation.seq, newestSeq > seq, newestSeq > s.revocationClearedThrough {
            let newestTrigger = s.revocation.trigger ?? trigger
            let baseFailures: Int = if case .owed(_, let n, _) = s.revocation { n } else { priorFailures }
            let failures = baseFailures + 1
            s.revocation = .owed(seq: newestSeq, failures: failures, newestTrigger)
            scheduleRevocationRetry(seq: newestSeq, failures: failures, trigger: newestTrigger, retryAfter: retryAfter)
            return .init(outcome: supersededByStream ? .supersededActive : .unreachable, scheduledRetryForSeq: newestSeq)
        }
        if supersededByStream {
            if let currentSeq = s.revocation.seq, currentSeq <= seq {
                s.revocation = .none
            }
            return .init(outcome: .supersededActive, scheduledRetryForSeq: nil)
        }
        let failures = priorFailures + 1
        s.revocation = .owed(seq: seq, failures: failures, trigger)
        scheduleRevocationRetry(seq: seq, failures: failures, trigger: trigger, retryAfter: retryAfter)
        return .init(outcome: .unreachable, scheduledRetryForSeq: seq)
    }

    /// Schedules one session-owned retry after an inconclusive `/v1/account/status` response
    /// (transport failure, 5xx, 429, malformed body, or missing/unknown state), whether or not a
    /// stream runs (design §6, hole 3, C3/A3, C2/A4).
    private func scheduleRevocationRetry(
        seq: UInt64, failures: Int, trigger: AccountSession.Trigger, retryAfter: TimeInterval? = nil
    ) {
        guard let s = scope, s.live else { return }
        if let existing = s.revocationRetry {
            if existing.seq >= seq { return }
            existing.task.cancel()
            s.revocationRetry = nil
        }
        let key = s.key
        let backoff = Self.reconnectDelay(failures: failures, random: config.random())
        let delay = retryAfter.map { max(backoff, $0) } ?? backoff
        let sleep = config.revocationSleep ?? config.sleep
        let task = Self.$bound.withValue(key) {
            LifecycleGateContext.$heldEngines.withValue([]) {
                Task { [weak self] in
                    await sleep(delay)
                    guard !Task.isCancelled, let self else { return }
                    await self.inSession(key) {
                        await self.runRevocationRetry(seq: seq, trigger: trigger)
                    }
                }
            }
        }
        s.revocationRetry = (seq: seq, task: task)
    }

    private func runRevocationRetry(seq: UInt64, trigger: AccountSession.Trigger) async {
        guard let s = scope, s.live, let token = s.token else { return }
        if s.revocationRetry?.seq == seq { s.revocationRetry = nil }
        guard case .owed(let owedSeq, _, let owedTrigger) = s.revocation,
              owedSeq >= seq,
              owedSeq > s.revocationClearedThrough
        else { return }
        let resolution = await resolveRevocationWithSequence(trigger: owedTrigger, retrySeq: owedSeq)
        if owedTrigger == .bare401,
           resolution.outcome == .confirmedActive,
           let confirmedSeq = resolution.confirmedSeq,
           confirmedSeq >= owedSeq,
           canConfirmActive(session: s, token: token, seq: confirmedSeq)
        {
            handleSessionError(APIError.http(status: 401, code: "session_invalid", body: Data(), retryAfter: nil), token: token)
        }
    }
}

extension MessagesEngine {
    /// Applies an account status answer, unless a newer ask's answer (or a newer fact, an
    /// `account_banned` refusal) already did: a ban or its rule is kept, stopping the loops; a
    /// lifted ban resumes Messages. Says whether it applied.
    @discardableResult
    func applyStatus(_ status: AuthWire.Status, ask: Int, clearsRevocationThrough: UInt64? = nil) async -> Bool {
        guard status.state == "active" || status.state == "banned" else { return false }
        guard let s = scope, ask > s.statusApplied else { return false }
        s.statusApplied = ask
        let banned = status.state == "banned"
        if banned {
            s.revocationClearedThrough = max(s.revocationClearedThrough, s.revocationSeq)
            s.revocation = .none
            s.revocationRetry?.task.cancel()
            s.revocationRetry = nil
        } else if let clearThrough = clearsRevocationThrough {
            s.revocationClearedThrough = max(s.revocationClearedThrough, clearThrough)
            if let currentSeq = s.revocation.seq, currentSeq <= clearThrough {
                s.revocation = .none
            }
            if let retry = s.revocationRetry, retry.seq <= clearThrough {
                retry.task.cancel()
                s.revocationRetry = nil
            }
        }
        if s.stored?.banned != banned || s.stored?.bannedRule != (banned ? status.rule : nil) {
            let becameBanned = banned && s.stored?.banned != true
            let signOutTag: String?
            let retiringEpoch = currentBatchEpoch
            if becameBanned {
                let computed = s.stored.flatMap { ID16(uuidString: $0.accountID) }
                    .flatMap { CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }
                let resolved = (computed?.isEmpty == false) ? computed! : CountdownAccountEffectsStore.anyAccountSignOutTag
                signOutTag = resolved
                countdownWorkLive = false
                countdownEpochBumps &+= 1
            } else {
                signOutTag = nil
                if !banned, s.stored?.banned == true {
                    countdownEpochBumps &+= 1
                    if let unbannedTag = s.stored.flatMap({ ID16(uuidString: $0.accountID) })
                        .flatMap({ CountdownAccountTag.make(account: $0, readingFrom: config.secrets) }),
                       !unbannedTag.isEmpty
                    {
                        countdownIntakeJournal?.noteSessionAdopted(accountTag: unbannedTag, sessionEpoch: currentBatchEpoch)
                    }
                }
            }
            s.stored?.banned = banned
            s.stored?.bannedRule = banned ? status.rule : nil
            saveSession()
            if banned { stopLoops() }
            emitAccount()
            if becameBanned, let resolved = signOutTag {
                if let journal = countdownIntakeJournal {
                    try? await journal.markAllTapsLost(for: resolved, retiringEpoch: retiringEpoch)
                }
                try? await countdownEffectsStore.setSignOutOpen(for: resolved)
                notifyCountdownSignOut(accountTag: resolved)
            }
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

/// Leftovers context carried through Sign Out or switch `.keepPending` / `.erase` steps.
struct LifecycleSignOutLeftovers: Sendable {
    let id: ID16
    let account: String
    let leftovers: MessagesEngine.SignOutLeftovers?
    let joinedKey: AccountKey?
}

/// Continuation-backed gate held by `runEnrollment(replaceKey: true)` while Start Fresh prechecks
/// run, so any concurrent `runEnrollment` waits for the reservation before acting.
private final class StartFreshReservation: Sendable {
    private let state = Mutex<(released: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { continuation in
            let immediate = state.withLock { s -> Bool in
                if s.released { return true }
                s.waiters.append(continuation)
                return false
            }
            if immediate { continuation.resume() }
        }
    }

    func release() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            guard !s.released else { return [] }
            s.released = true
            let all = s.waiters
            s.waiters = []
            return all
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// Snapshot captured once at the start of `.askStatus`.
struct LifecycleStatusSnapshot: Sendable {
    var tokens: [ID16: Data] = [:]
    var generation: Int = 0
    var key: SessionKey?
    var account: String?
    var check: Data?
    var checkUnreadable: Bool = false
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
        var prepersistedCountdownSignOut: (tag: String, key: SessionKey)?
        var replacedKey: SessionKey?
        var allowEraseNotice = true
        var lastStatusEndReason: MessagesSessionEnd?
        var isSignOut = false
        var eraseLeftoversSaved = false
        var preserveLeftoversOnDrop: Set<ID16> = []
        var unreadableFacts: Set<AccountLifecycle.Fact> = []
        /// Single `pending-folder-erase` read shared by `lifecycleState()` and the executor for
        /// this local turn: `true` present, `false` absent, `nil` unreadable (A3).
        var plannedPendingFolderErase: Bool? = false
    }

    let engine: MessagesEngine
    let adoption: LifecycleAdoption?
    let signOutLeftovers: LifecycleSignOutLeftovers?
    let eraseLeftovers: LifecycleSignOutLeftovers?
    let eraseNotice: MessagesSessionEnd?
    let startFreshCheck: SessionKey?
    let expectedKey: SessionKey?
    let signOutJoinedKey: AccountKey?
    let captureDeviceRemoval: Bool
    let endedToken: (id: ID16, raw: Data)?
    private let runState = Mutex(RunState())

    init(
        engine: MessagesEngine,
        adoption: LifecycleAdoption? = nil,
        signOutLeftovers: LifecycleSignOutLeftovers? = nil,
        eraseLeftovers: LifecycleSignOutLeftovers? = nil,
        eraseNotice: MessagesSessionEnd? = nil,
        startFreshCheck: SessionKey? = nil,
        expectedKey: SessionKey? = nil,
        signOutJoinedKey: AccountKey? = nil,
        captureDeviceRemoval: Bool = false,
        endedToken: (id: ID16, raw: Data)? = nil
    ) {
        self.engine = engine
        self.adoption = adoption
        self.signOutLeftovers = signOutLeftovers
        self.eraseLeftovers = eraseLeftovers
        self.eraseNotice = eraseNotice
        self.startFreshCheck = startFreshCheck
        self.expectedKey = expectedKey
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

    func clearEraseError() {
        runState.withLock { $0.eraseError = nil }
    }

    func setPrepersistedCountdownSignOut(tag: String, key: SessionKey) {
        runState.withLock { $0.prepersistedCountdownSignOut = (tag: tag, key: key) }
    }

    func prepersistedCountdownSignOutTag(for key: SessionKey) -> String? {
        runState.withLock { state in
            guard let prepersisted = state.prepersistedCountdownSignOut, prepersisted.key == key else { return nil }
            return prepersisted.tag
        }
    }

    func setReplacedKey(_ key: SessionKey) {
        runState.withLock { $0.replacedKey = key }
    }

    func replacedKey() -> SessionKey? {
        runState.withLock { $0.replacedKey }
    }

    func setAllowEraseNotice(_ value: Bool) {
        runState.withLock { $0.allowEraseNotice = value }
    }

    func allowEraseNotice() -> Bool {
        runState.withLock { $0.allowEraseNotice }
    }

    func setLastStatusEndReason(_ reason: MessagesSessionEnd?) {
        runState.withLock { $0.lastStatusEndReason = reason }
    }

    func lastStatusEndReason() -> MessagesSessionEnd? {
        runState.withLock { $0.lastStatusEndReason }
    }

    func setIsSignOut(_ value: Bool) {
        runState.withLock { $0.isSignOut = value }
    }

    func isSignOut() -> Bool {
        runState.withLock { $0.isSignOut }
    }

    func markEraseLeftoversSaved() {
        runState.withLock { $0.eraseLeftoversSaved = true }
    }

    func eraseLeftoversSaved() -> Bool {
        runState.withLock { $0.eraseLeftoversSaved }
    }

    func markPreserveLeftoversOnDrop(_ id: ID16) {
        runState.withLock { _ = $0.preserveLeftoversOnDrop.insert(id) }
    }

    func shouldPreserveLeftoversOnDrop(_ id: ID16) -> Bool {
        runState.withLock { $0.preserveLeftoversOnDrop.contains(id) }
    }

    func setUnreadableFacts(_ facts: Set<AccountLifecycle.Fact>) {
        runState.withLock { $0.unreadableFacts = facts }
    }

    func unreadableFacts() -> Set<AccountLifecycle.Fact> {
        runState.withLock { $0.unreadableFacts }
    }

    func setPlannedPendingFolderErase(_ value: Bool?) {
        runState.withLock { $0.plannedPendingFolderErase = value }
    }

    func plannedPendingFolderErase() -> Bool? {
        runState.withLock { $0.plannedPendingFolderErase }
    }

    func saveSignOutLeftoversIfNeeded(id: ID16, engine: isolated MessagesEngine) throws {
        guard let context = signOutLeftovers, context.id == id else { return }
        guard let leftovers = context.leftovers else {
            try engine.saveLeftovers(merging: nil, id: id, expectedAccount: context.account)
            return
        }
        if context.joinedKey == nil {
            try engine.saveLeftovers(merging: leftovers, id: id, expectedAccount: context.account)
        } else {
            var sealed = leftovers
            sealed.settings = []
            sealed.settingsKnown = nil
            try engine.saveLeftovers(merging: sealed, id: id, expectedAccount: context.account)
            var settings = MessagesEngine.SignOutLeftovers(account: leftovers.account)
            settings.settings = leftovers.settings
            settings.settingsKnown = leftovers.settingsKnown
            settings.accountKey = leftovers.accountKey
            settings.listVersion = leftovers.listVersion
            let unsaved = settings.isEmpty ? nil : settings
            runState.withLock { $0.signOutUnsaved = unsaved }
        }
    }
}
