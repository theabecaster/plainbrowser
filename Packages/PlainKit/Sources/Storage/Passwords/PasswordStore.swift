import BrowserCore
import Foundation
import os
import PerfSignposts

/// Whether a password just typed is news to the store.
public enum LoginSaveState: Sendable, Equatable {
    /// No login with this site and username: Save.
    case new
    /// Saved with this very password: nothing to offer.
    case same
    /// Saved with another password: Update.
    case differs
}

/// A password that was replaced, kept one step back.
public struct ReplacedPassword: Sendable {
    public let password: SecretText
    public let replacedAt: Date
}

/// Plain's saved logins (docs/research/passwords-design.md, "Storage and crypto").
///
/// One Keychain item per login, behind a seam. The rules live here:
///
/// - **A password leaves only for an unlock.** `password(for:using:)` and everything that lists,
///   changes or deletes take a `PasswordUnlock`, which only `unlock(_:reason:)` makes, after the
///   system said yes. The store keeps its own record of every unlock it made and checks against
///   that: a fill's or a change's is for one login and is used up by its one call; the Passwords
///   screen's lasts while it is used and dies with `lock()`.
/// - **Adding needs none, replacing does.** A new login tells nothing and destroys nothing. A
///   replaced password is kept one step back.
/// - **No passcode, nothing.** Nothing is listed, read or written.
/// - **Lists never read a password.** They ask the Keychain for accounts and dates only.
///
/// Every call runs to its end on the store's own queue, one at a time, so a limit check and its
/// write, or an unlock's check and its use, can't be split by another call. Nothing here touches
/// the main thread. Not wired into the app yet (the design's step 1).
public final class PasswordStore: Sendable {
    private let queue = DispatchQueue(label: "plain.passwords.store", qos: .userInitiated)
    private let keychain: any PasswordKeychain
    private let authenticator: any PasswordAuthenticating
    private let uptime: @Sendable () -> ContinuousClock.Instant
    private let today: @Sendable () -> Date
    /// Touched only on `queue`.
    private let state = State()

    private final class State: @unchecked Sendable {
        struct Grant {
            let purpose: PasswordUnlock.Purpose
            var expires: ContinuousClock.Instant
            /// Use never moves `expires` past this.
            let ceiling: ContinuousClock.Instant
        }

        var grants: [UUID: Grant] = [:]
        /// Goes up with every `lock()`: an ask that began before a lock ends in nothing.
        var generation = 0
    }

    init(
        keychain: any PasswordKeychain,
        authenticator: any PasswordAuthenticating,
        uptime: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        today: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.keychain = keychain
        self.authenticator = authenticator
        self.uptime = uptime
        self.today = today
    }

    #if canImport(Security) && canImport(LocalAuthentication)
    /// The store the app will use: the Keychain and the system's ask, except in an isolated test
    /// run, which gets one in memory and never calls `SecItem*` or shows a system sheet.
    /// `accessGroup` is the app's own Keychain group, never the one shared with the extensions.
    public static func make(accessGroup: String, isolated: Bool = TestIsolation.isActive) -> PasswordStore {
        if isolated { return inMemory() }
        return PasswordStore(
            keychain: SystemPasswordKeychain(attributes: PasswordKeychainAttributes(accessGroup: accessGroup)),
            authenticator: DeviceOwnerAuthenticator()
        )
    }
    #endif

    /// A store in memory: tests, previews and isolated runs.
    public static func inMemory(authenticator: any PasswordAuthenticating = ScriptedPasswordAuthenticator()) -> PasswordStore {
        PasswordStore(keychain: InMemoryPasswordKeychain(), authenticator: authenticator)
    }

    private func run<T: Sendable>(
        _ name: StaticString, _ work: @escaping @Sendable () throws(PasswordStoreError) -> T
    ) async throws(PasswordStoreError) -> T {
        let result: Result<T, PasswordStoreError> = await withCheckedContinuation { continuation in
            queue.async {
                let interval = Signposts.signposter.beginInterval(Signposts.passwordsStore, "\(name)")
                defer { Signposts.signposter.endInterval(Signposts.passwordsStore, interval) }
                do throws(PasswordStoreError) {
                    continuation.resume(returning: .success(try work()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }

    // MARK: Keychain, on the queue

    private func requirePasscode() throws(PasswordStoreError) {
        guard authenticator.canAuthenticate() else { throw .noPasscode }
    }

    private func keychainCall<T>(_ call: () throws(PasswordKeychainError) -> T) throws(PasswordStoreError) -> T {
        do {
            return try call()
        } catch {
            switch error {
            case .duplicate: throw .exists
            case .notFound: throw .notFound
            case .status(let status): throw .keychain(status)
            }
        }
    }

    /// Every saved login the Keychain lists. An account this build did not write is left alone
    /// and not shown.
    private func summaries() throws(PasswordStoreError) -> [SavedLoginSummary] {
        try keychainCall { () throws(PasswordKeychainError) in try keychain.rows() }.compactMap { row in
            LoginID(account: row.account).map { SavedLoginSummary(id: $0, createdAt: row.createdAt, modifiedAt: row.modifiedAt) }
        }
        .sorted { ($0.site.key, $0.username) < ($1.site.key, $1.username) }
    }

    private func value(of id: LoginID) throws(PasswordStoreError) -> PasswordValue? {
        guard var data = try keychainCall({ () throws(PasswordKeychainError) in try keychain.value(account: id.account) }) else {
            return nil
        }
        defer { data.resetBytes(in: 0..<data.count) }
        return try PasswordValue(decoding: data)
    }

    // MARK: Unlocks, on the queue

    /// Checks an unlock against the store's own record and uses it for `id` (nil: a call only
    /// the Passwords screen makes). A one-time unlock is gone after this, whatever comes next.
    private func use(_ unlock: PasswordUnlock, toRead id: LoginID? = nil, toChange changed: LoginID? = nil) throws(PasswordStoreError) {
        let now = uptime()
        state.grants = state.grants.filter { $0.value.expires > now }
        guard let grant = state.grants[unlock.token], grant.purpose == unlock.purpose else { throw .locked }
        switch grant.purpose {
        case .manage:
            state.grants[unlock.token]?.expires = min(now + .seconds(FixedChoices.passwordsManageUnlockLifetime), grant.ceiling)
        case .fill(let login):
            state.grants[unlock.token] = nil
            guard let id, login == id, changed == nil else { throw .locked }
        case .change(let login):
            state.grants[unlock.token] = nil
            guard let changed, login == changed, id == nil else { throw .locked }
        }
    }

    // MARK: Without an unlock

    /// Whether passwords can be kept and filled here: the device has a passcode.
    public func isAvailable() async -> Bool {
        (try? await run("available") { [authenticator] in authenticator.canAuthenticate() }) ?? false
    }

    /// The logins saved for exactly this site, by username: what the suggestion shows before
    /// anyone is asked. Never a password.
    public func logins(for site: PasswordSite) async throws(PasswordStoreError) -> [SavedLoginSummary] {
        try await run("site") { [self] () throws(PasswordStoreError) in
            guard authenticator.canAuthenticate() else { return [] }
            return try summaries().filter { $0.site == site }
        }
    }

    /// Whether a typed password is new, saved already, or differs from the saved one. The saved
    /// password is compared inside the store and never comes out.
    public func saveState(of id: LoginID, password: SecretText) async throws(PasswordStoreError) -> LoginSaveState {
        try await run("state") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            guard let saved = try value(of: id) else { return .new }
            return saved.password == password ? .same : .differs
        }
    }

    /// Saves a login that is not saved yet. `.exists` when it is: a saved password is replaced
    /// only by `replacePassword`, which asks who is holding the phone.
    public func add(_ id: LoginID, password: SecretText) async throws(PasswordStoreError) {
        try await run("add") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            guard PasswordRules.canKeep(password) else { throw .invalid }
            // The limit is on adding here. What another device added is never hidden or dropped.
            guard try summaries().count < FixedChoices.passwordsLimit else { throw .full }
            var data = PasswordValue(password: password).encoded()
            defer { data.resetBytes(in: 0..<data.count) }
            try keychainCall { () throws(PasswordKeychainError) in try keychain.add(account: id.account, value: data) }
        }
    }

    // MARK: The lock

    /// Asks who is holding the phone and, on a yes, makes the unlock for `purpose`. A fill or a
    /// change of a login that is not saved asks nobody. If the store locks while the system is
    /// asking, the answer is thrown away.
    public func unlock(_ purpose: PasswordUnlock.Purpose, reason: String) async throws(PasswordStoreError) -> PasswordUnlock {
        let generation = try await run("unlockCheck") { [self] () throws(PasswordStoreError) -> Int in
            try requirePasscode()
            switch purpose {
            case .manage: break
            case .fill(let id), .change(let id):
                // Nobody is asked for a login that is gone, or one this build can't read
                // (`.newerFormat`, `.damaged`): the ask would end in nothing.
                guard try value(of: id) != nil else { throw .notFound }
            }
            return state.generation
        }
        try await authenticator.authenticate(reason: reason).get()
        return try await run("unlock") { [self] () throws(PasswordStoreError) in
            guard state.generation == generation else { throw .cancelled }
            try requirePasscode()
            let unlock = PasswordUnlock.mint(purpose)
            let now = uptime()
            let isManage = purpose == .manage
            let lifetime = isManage ? FixedChoices.passwordsManageUnlockLifetime : FixedChoices.passwordsFillUnlockLifetime
            let ceiling = isManage ? FixedChoices.passwordsManageUnlockCeiling : lifetime
            state.grants[unlock.token] = State.Grant(purpose: purpose, expires: now + .seconds(lifetime), ceiling: now + .seconds(ceiling))
            return unlock
        }
    }

    /// Ends every unlock, used or not, and any ask still on screen: the Passwords screen closed,
    /// or Plain left the foreground.
    public func lock() async {
        _ = try? await run("lock") { [state] in
            state.grants.removeAll()
            state.generation += 1
        }
    }

    // MARK: With an unlock

    /// One login's password: for a fill's unlock of that login (once), or the Passwords screen's.
    public func password(for id: LoginID, using unlock: PasswordUnlock) async throws(PasswordStoreError) -> SecretText {
        try await run("read") { [self] () throws(PasswordStoreError) in
            try use(unlock, toRead: id)
            try requirePasscode()
            guard let saved = try value(of: id) else { throw .notFound }
            return saved.password
        }
    }

    /// The password a login had before its last change, if it had one.
    public func replacedPassword(for id: LoginID, using unlock: PasswordUnlock) async throws(PasswordStoreError) -> ReplacedPassword? {
        try await run("readPrevious") { [self] () throws(PasswordStoreError) in
            guard unlock.purpose == .manage else { throw .locked }
            try use(unlock)
            try requirePasscode()
            guard let saved = try value(of: id) else { throw .notFound }
            return saved.previous.map { ReplacedPassword(password: $0.password, replacedAt: $0.replacedAt) }
        }
    }

    /// Replaces a saved login's password: for a change's unlock of that login (once), or the
    /// Passwords screen's. The replaced one is kept one step back. The same password again
    /// writes nothing.
    public func replacePassword(of id: LoginID, with password: SecretText, using unlock: PasswordUnlock) async throws(PasswordStoreError) {
        try await run("replace") { [self] () throws(PasswordStoreError) in
            if unlock.purpose == .manage { try use(unlock) } else { try use(unlock, toChange: id) }
            try requirePasscode()
            guard PasswordRules.canKeep(password) else { throw .invalid }
            // A form this build can't read (`.newerFormat`, `.damaged`) is thrown here, before
            // any write: never written over blind.
            guard let saved = try value(of: id) else { throw .notFound }
            guard saved.password != password else { return }
            var data = PasswordValue(password: password, previous: (saved.password, today())).encoded()
            defer { data.resetBytes(in: 0..<data.count) }
            try keychainCall { () throws(PasswordKeychainError) in try keychain.replace(account: id.account, value: data) }
        }
    }

    /// Every saved login, by site then username: the Passwords screen's list. Never a password.
    public func allLogins(using unlock: PasswordUnlock) async throws(PasswordStoreError) -> [SavedLoginSummary] {
        try await run("list") { [self] () throws(PasswordStoreError) in
            guard unlock.purpose == .manage else { throw .locked }
            try use(unlock)
            try requirePasscode()
            return try summaries()
        }
    }

    /// Gives a login another username, in one Keychain write: the item changes its name in
    /// place, or nothing changes. `.exists` when another login already has that name on the
    /// site; `.invalid` for a name Plain can't keep.
    @discardableResult
    public func rename(_ id: LoginID, to username: String, using unlock: PasswordUnlock) async throws(PasswordStoreError) -> LoginID {
        try await run("rename") { [self] () throws(PasswordStoreError) in
            guard unlock.purpose == .manage else { throw .locked }
            try use(unlock)
            try requirePasscode()
            guard let renamed = LoginID(site: id.site, username: username) else { throw .invalid }
            guard renamed != id else { return id }
            // Only a login this build can read is renamed (`.newerFormat`, `.damaged` otherwise):
            // a newer Plain may keep more in the item than this build knows to carry along.
            guard try value(of: id) != nil else { throw .notFound }
            try keychainCall { () throws(PasswordKeychainError) in try keychain.rename(account: id.account, to: renamed.account) }
            return renamed
        }
    }

    /// Deletes a login, here and (through iCloud Keychain) on the user's other devices.
    public func delete(_ id: LoginID, using unlock: PasswordUnlock) async throws(PasswordStoreError) {
        try await run("delete") { [self] () throws(PasswordStoreError) in
            guard unlock.purpose == .manage else { throw .locked }
            try use(unlock)
            try requirePasscode()
            guard try keychainCall({ () throws(PasswordKeychainError) in try keychain.delete(account: id.account) }) else {
                throw .notFound
            }
        }
    }
}
