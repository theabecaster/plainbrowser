import BrowserCore
import Foundation
import os
import PerfSignposts
import Synchronization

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
///   that: a fill's or a change's is for one login and is used up by its first use, right or
///   wrong; the Passwords screen's lasts while it is used, up to a ceiling, and dies with `lock()`.
/// - **Adding needs none, replacing does.** A new login tells nothing and destroys nothing. A
///   replaced password is kept one step back.
/// - **No passcode, nothing.** Nothing is listed, read or written, and every unlock ends.
/// - **Lists never read a password.** They ask the Keychain for accounts, dates and the format
///   mark only.
/// - **A login in a format this build can't read** is listed and can be deleted. It is never
///   asked for, read, renamed or written over, and the Keychain call that changes an item is
///   itself conditional on the format, so sync can't slip one in between a check and a write.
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
        /// Every ask from the moment it is made until its answer is in.
        var asks: [UUID: any PasswordAsk] = [:]
        /// Goes up with every lock: an ask that began before one ends in nothing.
        var generation = 0
    }

    /// What a call needs an unlock for.
    private enum Need {
        case read(LoginID)
        case change(LoginID)
        /// Only the Passwords screen's unlock will do.
        case manage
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
    /// run, which gets one in memory and never calls `SecItem*` or shows a system sheet,
    /// whatever `isolated` says. `accessGroup` is the app's own Keychain group, never the one
    /// shared with the extensions.
    public static func make(accessGroup: String, isolated: Bool = false) -> PasswordStore {
        let attributes = PasswordKeychainAttributes(accessGroup: accessGroup)
        guard usesTheKeychain(isolated: isolated, isolationActive: TestIsolation.isActive) else { return inMemory() }
        return PasswordStore(keychain: SystemPasswordKeychain(attributes: attributes), authenticator: DeviceOwnerAuthenticator())
    }
    #endif

    /// Only when nobody asked for isolation and the launch is not an isolated one: a caller
    /// can ask for more isolation, never for less.
    static func usesTheKeychain(isolated: Bool, isolationActive: Bool) -> Bool {
        !isolated && !isolationActive
    }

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

    /// Ends every unlock and every ask. On the queue.
    private func endEverything() {
        for ask in state.asks.values { ask.cancel() }
        state.asks.removeAll()
        state.grants.removeAll()
        state.generation += 1
    }

    /// First in every call that reads, writes or lists. A device whose passcode is gone keeps
    /// no unlock from when it had one.
    private func requirePasscode() throws(PasswordStoreError) {
        guard authenticator.canAuthenticate() else {
            endEverything()
            throw .noPasscode
        }
    }

    private func keychainCall<T>(_ call: () throws(PasswordKeychainError) -> T) throws(PasswordStoreError) -> T {
        do {
            return try call()
        } catch {
            switch error {
            case .duplicate: throw .exists
            case .notFound: throw .notFound
            case .otherFormat: throw .newerFormat
            case .status(let status): throw .keychain(status)
            }
        }
    }

    /// Every saved login the Keychain lists, by the bytes of its account, so the order never
    /// depends on how Swift compares strings. An account this build did not write is left alone
    /// and not shown.
    private func summaries() throws(PasswordStoreError) -> [SavedLoginSummary] {
        try keychainCall { () throws(PasswordKeychainError) in try keychain.rows() }.compactMap { row in
            LoginID(account: row.account).map {
                SavedLoginSummary(id: $0, createdAt: row.createdAt, modifiedAt: row.modifiedAt, isReadable: row.format == Int(PasswordValue.format))
            }
        }
        .sorted { $0.id.account.utf8.lexicographicallyPrecedes($1.id.account.utf8) }
    }

    /// Whether a login is saved and, if so, whether this build can read it. One item's
    /// attributes: no value is read, and the rest of the store is not listed.
    private func mark(of id: LoginID) throws(PasswordStoreError) -> Bool? {
        try keychainCall { () throws(PasswordKeychainError) in try keychain.row(account: id.account) }
            .map { $0.format == Int(PasswordValue.format) }
    }

    /// The login must be saved and one this build can read: `.notFound`, `.newerFormat`.
    private func readable(_ id: LoginID) throws(PasswordStoreError) {
        guard let isReadable = try mark(of: id) else { throw .notFound }
        guard isReadable else { throw .newerFormat }
    }

    /// A login's value, read and checked. The data the Keychain hands back is the system's
    /// buffer: it is dropped as soon as it is read, not wiped (a write would only wipe a copy).
    private func value(of id: LoginID) throws(PasswordStoreError) -> PasswordValue? {
        guard let data = try keychainCall({ () throws(PasswordKeychainError) in try keychain.value(account: id.account) }) else {
            return nil
        }
        return try PasswordValue(decoding: data)
    }

    // MARK: Unlocks, on the queue

    /// Checks an unlock against the store's own record and uses it. A one-time unlock is gone
    /// after this whatever it was shown for: a wrong use spends it too.
    private func use(_ unlock: PasswordUnlock, for need: Need) throws(PasswordStoreError) {
        let now = uptime()
        state.grants = state.grants.filter { $0.value.expires > now }
        guard let grant = state.grants[unlock.token], grant.purpose == unlock.purpose else { throw .locked }
        switch grant.purpose {
        case .manage:
            state.grants[unlock.token]?.expires = min(now + .seconds(FixedChoices.passwordsManageUnlockLifetime), grant.ceiling)
        case .fill(let login):
            state.grants[unlock.token] = nil
            guard case .read(let id) = need, id == login else { throw .locked }
        case .change(let login):
            state.grants[unlock.token] = nil
            guard case .change(let id) = need, id == login else { throw .locked }
        }
    }

    // MARK: Without an unlock

    /// Whether passwords can be kept and filled here: the device has a passcode. Finding that
    /// it has none ends every unlock, as any other call would.
    public func isAvailable() async -> Bool {
        (try? await run("available") { [self] () throws(PasswordStoreError) in try requirePasscode() }) != nil
    }

    /// The logins saved for exactly this site, by username: what the suggestion shows before
    /// anyone is asked. Never a password. Empty on a device with no passcode.
    public func logins(for site: PasswordSite) async throws(PasswordStoreError) -> [SavedLoginSummary] {
        try await run("site") { [self] () throws(PasswordStoreError) in
            do throws(PasswordStoreError) {
                try requirePasscode()
            } catch {
                return []
            }
            return try summaries().filter { $0.site == site }
        }
    }

    /// Whether a typed password is new, saved already, or differs from the saved one. The saved
    /// password is compared inside the store and never comes out. `.invalid` for a password
    /// Plain would not keep (so no offer is made that a Save would then refuse).
    public func saveState(of id: LoginID, password: SecretText) async throws(PasswordStoreError) -> LoginSaveState {
        try await run("state") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            guard PasswordRules.canKeep(password) else { throw .invalid }
            guard let isReadable = try mark(of: id) else { return .new }
            guard isReadable else { throw .newerFormat }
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
            let saved = try summaries()
            guard !saved.contains(where: { $0.id == id }) else { throw .exists }
            // The limit is on adding here. What another device added is never hidden or dropped.
            guard saved.count < FixedChoices.passwordsLimit else { throw .full }
            // The bytes wipe themselves when this and the Keychain call have let go of them.
            let data = PasswordValue(password: password).encoded()
            try keychainCall { () throws(PasswordKeychainError) in try keychain.add(account: id.account, value: data) }
        }
    }

    // MARK: The lock

    /// Asks who is holding the phone and, on a yes, makes the unlock for `purpose`. Nobody is
    /// asked for a login that is not saved or that this build can't read. If the store locks
    /// at any point from here on, the ask is taken down (or never shows) and its answer is
    /// thrown away.
    public func unlock(_ purpose: PasswordUnlock.Purpose, reason: String) async throws(PasswordStoreError) -> PasswordUnlock {
        if Task.isCancelled { throw .cancelled }
        let askID = UUID()
        let (generation, ask) = try await run("unlockCheck") { [self] () throws(PasswordStoreError) -> (Int, any PasswordAsk) in
            try requirePasscode()
            switch purpose {
            case .manage: break
            case .fill(let id), .change(let id): try readable(id)
            }
            // Held from before it starts: a lock that comes first stops it from ever showing.
            let ask = authenticator.makeAsk()
            state.asks[askID] = ask
            return (state.generation, ask)
        }
        // A caller that gives up (its task cancelled) takes the ask down with it, and gets no
        // unlock however late it gave up: the flag is read on the queue, in the turn that would
        // make the unlock, and once more before the unlock is handed over.
        let gaveUp = GaveUp()
        let result: Result<PasswordUnlock, PasswordStoreError> = await withTaskCancellationHandler {
            let answer = await ask.run(reason: reason)
            do throws(PasswordStoreError) {
                let unlock = try await grant(purpose, for: answer, askID: askID, generation: generation, gaveUp: gaveUp)
                guard gaveUp.isSet else { return .success(unlock) }
                revoke(unlock)
                return .failure(.cancelled)
            } catch {
                return .failure(error)
            }
        } onCancel: {
            gaveUp.set()
            ask.cancel()
        }
        return try result.get()
    }

    /// Whether the caller of an `unlock` gave up. Set from the task's cancellation handler, on
    /// any thread; read on the queue.
    private final class GaveUp: Sendable {
        private let flag = Mutex(false)
        var isSet: Bool { flag.withLock { $0 } }
        func set() { flag.withLock { $0 = true } }
    }

    /// The last turn of an `unlock`, on the queue: takes the ask's answer and records the grant,
    /// or records nothing.
    private func grant(
        _ purpose: PasswordUnlock.Purpose, for answer: Result<Void, PasswordStoreError>, askID: UUID, generation: Int, gaveUp: GaveUp
    ) async throws(PasswordStoreError) -> PasswordUnlock {
        try await run("unlock") { [self] () throws(PasswordStoreError) in
            state.asks[askID] = nil
            // A yes that raced a lock opens nothing.
            guard state.generation == generation else { throw .cancelled }
            // The passcode went while the system was asking: nothing from before it stands,
            // whether or not anyone still waits for this answer.
            if case .failure(.noPasscode) = answer { endEverything() }
            try requirePasscode()
            guard !gaveUp.isSet else { throw .cancelled }
            try answer.get()
            let now = uptime()
            state.grants = state.grants.filter { $0.value.expires > now }
            let unlock = PasswordUnlock(purpose: purpose)
            let isManage = purpose == .manage
            let lifetime = isManage ? FixedChoices.passwordsManageUnlockLifetime : FixedChoices.passwordsFillUnlockLifetime
            let ceiling = isManage ? FixedChoices.passwordsManageUnlockCeiling : lifetime
            state.grants[unlock.token] = State.Grant(purpose: purpose, expires: now + .seconds(lifetime), ceiling: now + .seconds(ceiling))
            return unlock
        }
    }

    /// Takes back an unlock nobody will receive. In the queue when this returns.
    private func revoke(_ unlock: PasswordUnlock) {
        queue.async { [state] in state.grants[unlock.token] = nil }
    }

    /// Ends every unlock, used or not, and takes down any ask: the Passwords screen closed, or
    /// Plain left the foreground. Not `async`, so the scene's own callbacks can call it as they
    /// are: it is in the store's queue when this returns, ahead of every call made after it.
    public func lock() {
        queue.async { [self] in endEverything() }
    }

    // MARK: With an unlock

    /// One login's password: for a fill's unlock of that login (once), or the Passwords screen's.
    public func password(for id: LoginID, using unlock: PasswordUnlock) async throws(PasswordStoreError) -> SecretText {
        try await run("read") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            try use(unlock, for: .read(id))
            try readable(id)
            guard let saved = try value(of: id) else { throw .notFound }
            return saved.password
        }
    }

    /// The password a login had before its last change, if it had one.
    public func replacedPassword(for id: LoginID, using unlock: PasswordUnlock) async throws(PasswordStoreError) -> ReplacedPassword? {
        try await run("readPrevious") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            try use(unlock, for: .manage)
            try readable(id)
            guard let saved = try value(of: id) else { throw .notFound }
            return saved.previous.map { ReplacedPassword(password: $0.password, replacedAt: $0.replacedAt) }
        }
    }

    /// Replaces a saved login's password: for a change's unlock of that login (once), or the
    /// Passwords screen's. The replaced one is kept one step back. The same password again
    /// writes nothing.
    public func replacePassword(of id: LoginID, with password: SecretText, using unlock: PasswordUnlock) async throws(PasswordStoreError) {
        try await run("replace") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            try use(unlock, for: .change(id))
            guard PasswordRules.canKeep(password) else { throw .invalid }
            // A form this build can't read (`.newerFormat`, `.damaged`) is thrown here, before
            // any write, and the write itself matches only an item still in this format.
            try readable(id)
            guard let saved = try value(of: id) else { throw .notFound }
            guard saved.password != password else { return }
            let data = PasswordValue(password: password, previous: (saved.password, today())).encoded()
            try keychainCall { () throws(PasswordKeychainError) in try keychain.replace(account: id.account, value: data) }
        }
    }

    /// Every saved login, by site then username: the Passwords screen's list. Never a password.
    public func allLogins(using unlock: PasswordUnlock) async throws(PasswordStoreError) -> [SavedLoginSummary] {
        try await run("list") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            try use(unlock, for: .manage)
            return try summaries()
        }
    }

    /// Gives a login another username, in one Keychain write: the item changes its name in
    /// place, or nothing changes. `.exists` when another login already has that name on the
    /// site; `.invalid` for a name Plain can't keep; `.notFound`, `.newerFormat` for a login
    /// that is gone or that this build can't read, even when the name would not change.
    @discardableResult
    public func rename(_ id: LoginID, to username: String, using unlock: PasswordUnlock) async throws(PasswordStoreError) -> LoginID {
        try await run("rename") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            try use(unlock, for: .manage)
            try readable(id)
            // The value too, not only its mark: an item whose bytes this build can't read
            // (`.newerFormat`, `.damaged`) keeps its name. The screen's unlock covers the read.
            guard try value(of: id) != nil else { throw .notFound }
            guard let renamed = LoginID(site: id.site, username: username) else { throw .invalid }
            guard renamed != id else { return id }
            try keychainCall { () throws(PasswordKeychainError) in try keychain.rename(account: id.account, to: renamed.account) }
            return renamed
        }
    }

    /// Deletes a login, whatever its format, here and (through iCloud Keychain) on the user's
    /// other devices.
    public func delete(_ id: LoginID, using unlock: PasswordUnlock) async throws(PasswordStoreError) {
        try await run("delete") { [self] () throws(PasswordStoreError) in
            try requirePasscode()
            try use(unlock, for: .manage)
            guard try keychainCall({ () throws(PasswordKeychainError) in try keychain.delete(account: id.account) }) else {
                throw .notFound
            }
        }
    }
}
