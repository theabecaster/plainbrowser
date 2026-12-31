import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

/// What becomes of a `session.json` or a remembered Sign Out that is damaged at three launches in a
/// row (storage S11.7). `step` and `signOutStep` are the only places that decide to delete anything
/// for them, from evidence alone.
enum SessionRecovery {
    /// Whose the store on this phone is.
    enum StoreOwner: CaseIterable, Sendable {
        /// Its account row is whole and bound to the device key in the Keychain, which a Sign Out and
        /// an account switch both delete.
        case thisDevice
        /// Read, and not bound to that key; or surely damaged; or not there.
        case nobody
        case unknown
    }

    enum Answer: CaseIterable, Sendable { case no, yes, unknown }

    struct Evidence: Equatable, Sendable {
        /// The person's sign out or an erase of this folder was under way.
        var leaving: Answer
        /// The token can be moved out of the way.
        var tokenReadable: Bool
        var store: StoreOwner
    }

    enum Step: Equatable, Sendable { case wait, rebuild, erase }

    static func step(_ e: Evidence) -> Step {
        guard e.tokenReadable, e.leaving != .unknown, e.store != .unknown else { return .wait }
        return e.leaving == .no && e.store == .thisDevice ? .rebuild : .erase
    }

    enum SignOutStep: Equatable, Sendable { case wait, finish, drop }

    /// Someone tapped Sign Out, and the file no longer says for which session: only the one that is
    /// surely here now is signed out.
    static func signOutStep(_ owner: MessagesEngine.SignOutIntentOwnerRead) -> SignOutStep {
        switch owner {
        case .owned: .finish
        case .absent: .drop
        case .unreadable: .wait
        }
    }

    /// Bytes that no build of Plain wrote. What names an account and still does not decode is from a
    /// newer one, and is left alone.
    static func isDamagedSession(_ data: Data) -> Bool {
        ((object(data)?["accountID"] as? String).flatMap(ID16.init(uuidString:))) == nil
    }

    static func isDamagedSignOut(_ data: Data) -> Bool {
        guard data != Data([1]) else { return false }
        let object = object(data)
        return (object?["accountID"] as? String).flatMap(ID16.init(uuidString:)) == nil
            || (object?["tokenID"] as? String).flatMap(Hex.decode).flatMap(ID16.init) == nil
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Names no token: a missing id would count as naming whatever token is there.
    static let noToken = Hex.encode(Data(repeating: 0, count: 16))
}

extension MessagesEngine {
    /// At boot, before anything that needs to know whose files these are.
    func recoverDamagedSession() async {
        guard sessionFileUnreadable, let url = sessionURL, case .present(let data) = FileRead.bytes(at: url) else { return }
        guard SessionRecovery.isDamagedSession(data) else { return resetLedgerDamageCount(.session) }
        guard recordDeterministicLedgerDamage(.session) >= FixedChoices.damagedLedgerRecoveryAttempts else { return }
        let token: Data?
        let leaving: SessionRecovery.Answer
        do {
            token = try config.secrets.readThreeWay(.session).valueOrAbsent()
            leaving = try isLeaving(token: token) ? .yes : .no
        } catch {
            Self.logFailure("messages.sessionRecovery", error)
            return
        }
        let (owner, stored) = await storeOwner()
        guard current.stored == nil, sessionFileUnreadable else { return }
        let step = SessionRecovery.step(.init(leaving: leaving, tokenReadable: true, store: owner))
        do {
            switch step {
            case .wait: return
            case .rebuild:
                guard let stored else { return }
                try rebuildSession(stored, token: token)
            case .erase: try eraseWithoutSession()
            }
            resetLedgerDamageCount(.session)
            Self.logLedgerRecovery(file: "session.json", step: step == .rebuild ? "rebuild" : "erase", outcome: "ok")
        } catch {
            Self.logFailure("messages.sessionRecovery", error)
        }
    }

    /// Throws when any of it cannot be read: nothing is known then.
    private func isLeaving(token: Data?) throws -> Bool {
        if try readPendingFolderErase() { return true }
        // A damaged one was asked for all the same.
        if let url = pendingSignOutIntentURL, let data = try FileRead.bytes(at: url).valueOrAbsent(), data != Data([1]) { return true }
        guard let id = token.flatMap(PendingSignOuts.id(of:)) else { return false }
        return try readPendingSignOutIDs().contains(id) || config.secrets.signOutTokenIDs().contains(id)
    }

    private func storeOwner() async -> (SessionRecovery.StoreOwner, StoredSession?) {
        guard let directory = config.directory else { return (.unknown, nil) }
        let key: DeviceKey?
        do {
            guard try FileRead.exists(at: directory.appending(path: "messages.sqlite")) else { return (.nobody, nil) }
            key = try config.secrets.deviceKey()
        } catch {
            Self.logFailure("messages.sessionRecovery", error)
            return (.unknown, nil)
        }
        guard let key else { return (.nobody, nil) }
        switch await openStoreOrRecover({ try MessagesStore.open(directory: directory) }) {
        case .reset: return (.nobody, nil)
        case .failed(let error):
            Self.logFailure("messages.sessionRecovery", error)
            return (.unknown, nil)
        case .retired: return (.unknown, nil)
        case .opened(let store, _):
            defer {
                current.provisionalStores.removeAll { $0 === store }
                store.close()
            }
            do {
                let stored = try await store.read { db in try Self.session(from: db, boundTo: key) }
                return stored.map { (.thisDevice, $0) } ?? (.nobody, nil)
            } catch {
                Self.logFailure("messages.sessionRecovery", error)
                return (.unknown, nil)
            }
        }
    }

    /// The ended session of the store's account; nil when its row is not whole or not bound to `key`.
    private static func session(from db: Database, boundTo key: DeviceKey) throws -> StoredSession? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT a.account_id, a.device_id, a.device_key_hash, a.handle, a.member_number, a.created_at, c.account_id, c.display_name
            FROM account a LEFT JOIN contact c ON c.id = a.self_contact_id WHERE a.id = 1
            """)
        else { return nil }
        let account = try row.decodeIfPresent(String.self, at: 0), device = try row.decodeIfPresent(String.self, at: 1)
        guard let account, let device, ID16(uuidString: account) != nil, ID16(uuidString: device) != nil,
              try row.decodeIfPresent(Data.self, at: 2) == Crypto.sha256(key.publicKey.raw).raw,
              try row.decodeIfPresent(String.self, at: 6) == account
        else { return nil }
        let handle = try row.decodeIfPresent(String.self, at: 3)
        var stored = StoredSession(
            accountID: account, handle: handle?.isEmpty == false ? handle : nil,
            memberNumber: Int(try row.decodeIfPresent(Int64.self, at: 4) ?? 0),
            createdAtMs: UInt64(clamping: try row.decodeIfPresent(Int64.self, at: 5) ?? 0), method: ""
        )
        stored.deviceID = device
        stored.enrolled = true
        stored.invalid = true
        stored.tokenID = SessionRecovery.noToken
        stored.profileName = try row.decodeIfPresent(String.self, at: 7) ?? ""
        return stored
    }

    /// The ordinary ended session: the history shows, nothing is sent, and the same person signs in
    /// again. The token goes to the vault first, as one whose account the server is to name: left in
    /// its place, a later sign-out of it would read as this session's.
    private func rebuildSession(_ stored: StoredSession, token: Data?) throws {
        if let token {
            if token.count == 32 {
                try vault.record(token, .found(.none), nowMs: nowMs)
                try vault.ensureHeld(token)
            }
            try config.secrets.delete(.session)
        }
        current.stored = stored
        guard Self.$bound.withValue(current.key, operation: { saveSession() }) else {
            current.stored = nil
            throw StoreWriteFailed()
        }
        sessionFileUnreadable = false
    }

    /// Leaves the ordinary erase of a folder without a session, which the next steps of the launch
    /// run. A key a scan brought goes here: the note that would delete it may be damaged as well.
    private func eraseWithoutSession() throws {
        for account in try config.secrets.localAccountKeyAccounts() where try config.secrets.localAccountKey(account)?.provenance == .joined {
            try config.secrets.deleteLocalAccountKey(account)
        }
        try savePendingFolderErase(true)
        guard removeSessionFile(expected: current.key) else { throw CocoaError(.fileWriteUnknown) }
        sessionFileUnreadable = false
    }

    /// At boot, once the session is known.
    func recoverDamagedSignOutIntent() {
        guard pendingSignOutIntentUnreadable, let url = pendingSignOutIntentURL, case .present(let data) = FileRead.bytes(at: url)
        else { return }
        guard SessionRecovery.isDamagedSignOut(data) else { return resetLedgerDamageCount(.signOutIntent) }
        guard recordDeterministicLedgerDamage(.signOutIntent) >= FixedChoices.damagedLedgerRecoveryAttempts else { return }
        let owner = currentSignOutIntentOwnerThreeWay()
        let step = SessionRecovery.signOutStep(owner)
        switch (step, owner) {
        case (.finish, .owned(let intent)):
            // On disk first: the pass that finishes it reads the file again.
            do { try savePendingSignOutIntent(intent) } catch {
                Self.logFailure("messages.pendingSignOut", error)
                return
            }
        case (.drop, _):
            guard clearPendingSignOutIntent() else { return }
        default: return
        }
        resetLedgerDamageCount(.signOutIntent)
        Self.logLedgerRecovery(file: "pending-signout-intent", step: step == .finish ? "finish" : "remove", outcome: "ok")
    }
}
