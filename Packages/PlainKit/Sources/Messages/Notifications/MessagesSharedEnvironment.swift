import BrowserCore
import Foundation
import MessagesCore
import PlainShared
import Synchronization

/// What the app and its two extensions agree on (docs/research/messages.md §8, "The app"): the
/// Keychain groups, the App Group folder and the server. Every value comes from the process's own
/// Info.plist, which project.yml fills for the app, `PlainNotifications` and `PlainShare` alike, so
/// Plain and Plain Dev never share a group, a Keychain item or a server.
public struct MessagesSharedEnvironment: Sendable {
    /// Dependencies for the Notification Service Extension's countdown reminder removal
    /// (`CountdownNSERemoval.remove`), injectable for end-to-end tests of
    /// `NotificationPresenter.process`.
    public struct CountdownRemoval: Sendable {
        public let nseFiles: any CountdownNSEFilesLike
        public let lock: CountdownEffectLock
        public let remover: any CountdownPendingReminderRemoving
        public let wallNowMs: @Sendable () -> UInt64
        /// The countdown card's record store (the App Group's), which the extension writes a
        /// closed Plain's card record to (countdown-card-closed); nil: none written.
        public let recordStore: (any CountdownRecordStoreLike)?
        /// Show Previews as iOS has it now for Plain: (Always, When Unlocked).
        public let previews: @Sendable () async -> CountdownNSERecord.Previews

        public init(
            nseFiles: any CountdownNSEFilesLike,
            lock: CountdownEffectLock,
            remover: any CountdownPendingReminderRemoving,
            wallNowMs: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) },
            recordStore: (any CountdownRecordStoreLike)? = nil,
            previews: @escaping @Sendable () async -> CountdownNSERecord.Previews = { .never }
        ) {
            self.nseFiles = nseFiles
            self.lock = lock
            self.remover = remover
            self.wallNowMs = wallNowMs
            self.recordStore = recordStore
            self.previews = previews
        }

        #if os(iOS)
        /// Live extension dependencies over the App Group `countdowns/` directory and
        /// `UNUserNotificationCenter.current()`.
        public static func live() -> CountdownRemoval {
            let countdownsDirectory = CountdownIntakeJournal.directoryURL(
                fromRecordsFileURL: CountdownActivityRecords.fileURL
            )
            return CountdownRemoval(
                nseFiles: CountdownNSEFiles(directory: countdownsDirectory),
                lock: CountdownEffectLock(
                    lockDirectory: countdownsDirectory?.appending(path: "locks", directoryHint: .isDirectory)
                ),
                remover: SystemCountdownPendingReminderRemover(),
                wallNowMs: { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) },
                recordStore: SystemCountdownRecordStore(),
                previews: { await CountdownNSERecord.Previews.system() }
            )
        }
        #endif
    }

    public let keychain: KeychainConfiguration
    /// The App Group's `Messages/` folder (docs/messages-storage.md §3).
    public let files: MessagesSharedFiles
    /// The server's base address, without `/v1`.
    public let api: URL
    /// `<bundle-prefix>`: the app's bundle id, which the extensions' ids extend.
    public let bundlePrefix: String
    /// Countdown NSE removal dependencies; `nil` builds the live App Group / system defaults on demand.
    public let countdownRemoval: CountdownRemoval?

    public init(
        keychain: KeychainConfiguration,
        files: MessagesSharedFiles,
        api: URL,
        bundlePrefix: String,
        countdownRemoval: CountdownRemoval? = nil
    ) {
        self.keychain = keychain
        self.files = files
        self.api = api
        self.bundlePrefix = bundlePrefix
        self.countdownRemoval = countdownRemoval
    }

    /// Info.plist keys. `PlainAppGroup` and `PlainKeychainGroup` are in the app's and both
    /// extensions' Info.plists (project.yml: `PLAIN_APP_GROUP`, `PLAIN_KEYCHAIN_GROUP`). The
    /// extensions also carry the app's bundle id and the server, which the app knows by itself.
    public enum Key {
        public static let appGroup = "PlainAppGroup"
        public static let keychainGroup = "PlainKeychainGroup"
        public static let api = "PlainMessagesAPI"
        public static let bundlePrefix = "PlainAppBundleID"
    }

    /// Nil when the process is not signed with the groups (unit tests on macOS, an unsigned build):
    /// Messages' extensions then fail closed. An isolated test run gets a folder of its own.
    /// `api` and `bundlePrefix`: what the app passes (it owns the server choice and its own id);
    /// an extension passes nothing and reads its Info.plist.
    public static func current(bundle: Bundle = .main, api: URL? = nil, bundlePrefix: String? = nil) -> MessagesSharedEnvironment? {
        func value(_ key: String) -> String? {
            guard let s = bundle.object(forInfoDictionaryKey: key) as? String, !s.isEmpty else { return nil }
            return s
        }
        guard let prefix = bundlePrefix ?? value(Key.bundlePrefix), let shared = value(Key.keychainGroup),
              let api = api ?? value(Key.api).flatMap(URL.init(string:)), api.scheme == "https"
        else { return nil }
        let container: URL?
        if TestIsolation.isActive {
            container = TestIsolation.folder("AppGroup")
        } else {
            container = value(Key.appGroup).flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        }
        guard let container else { return nil }
        return MessagesSharedEnvironment(
            keychain: KeychainConfiguration(bundlePrefix: prefix, appGroup: appKeychainGroup(shared: shared, bundlePrefix: prefix), sharedGroup: shared),
            files: MessagesSharedFiles(container: container), api: api, bundlePrefix: prefix
        )
    }

    /// The app's own (default) Keychain group: the team prefix of the shared group, then the
    /// app's bundle id. Only the app uses it, for the account key.
    static func appKeychainGroup(shared: String, bundlePrefix: String) -> String {
        guard let dot = shared.firstIndex(of: ".") else { return bundlePrefix }
        return String(shared[...dot]) + bundlePrefix
    }

    /// The Darwin notification the extension posts after it writes or redacts a countdown card's
    /// record: a running Plain looks again and redraws the card (countdown-card-closed).
    public var countdownRecordNotification: String { Self.countdownRecordNotification(bundlePrefix: bundlePrefix) }
    /// The same name from the app's side (its bundle id is the prefix; `current()` reads keys only
    /// the extensions' Info.plists carry).
    public static func countdownRecordNotification(bundlePrefix: String) -> String { bundlePrefix + ".countdown.record" }
    /// The Darwin notification the app posts after each snapshot write (protocol §14).
    public var trustNotification: String { bundlePrefix + ".messages.trust" }
    /// The Darwin notification the Share extension posts after it publishes a handoff record, so a
    /// running app imports it at once (docs/decisions.md, "Messages: extensions").
    public var handoffNotification: String { bundlePrefix + ".messages.handoff" }
}

/// The App Group files of docs/messages-storage.md §3. The app writes the snapshot, its avatars
/// and the session file; the Share extension writes handoff records; the extensions read the rest.
public struct MessagesSharedFiles: Sendable {
    public let root: URL

    public init(container: URL) { root = container.appending(path: "Messages", directoryHint: .isDirectory) }

    public var trustSnapshot: URL { root.appending(path: "trust.snapshot") }
    public var avatars: URL { root.appending(path: "avatars", directoryHint: .isDirectory) }
    public var session: URL { root.appending(path: "session") }
    /// Present while this phone is signed in and still setting Messages up: the Share sheet says
    /// "Finish setting up Messages in Plain." instead of asking to sign in.
    public var settingUp: URL { root.appending(path: "setting-up") }
    /// What the Share extension heard from the server about the session (`MessagesSessionEndMark`).
    public var sessionEndMark: URL { root.appending(path: "session-ended") }
    /// Locally requested Sign Out while shared-session invalidation is in progress or owed (`MessagesSignOutMark`).
    public var signOutMark: URL { root.appending(path: "sign-out") }
    public var handoff: URL { root.appending(path: "Handoff", directoryHint: .isDirectory) }

    private static let sharedSnapshotCache = SnapshotCache(reuseKeyWithinInstance: false)

    /// The snapshot, verified against the Keychain's snapshot key and the ids the session token
    /// carries; nil fails closed (protocol §14). Cached by POSIX file `stat` `(dev, ino, mtime, size)`,
    /// session identity, and snapshot key so repeated checks on an unchanged file skip re-reading,
    /// re-HMACing, and re-parsing the snapshot.
    public func snapshot(secrets: any SecretStore, session: MessagesSessionFile) -> TrustSnapshot? {
        snapshot(secrets: secrets, session: session, cache: nil)
    }

    func snapshot(secrets: any SecretStore, session: MessagesSessionFile, cache: SnapshotCache?) -> TrustSnapshot? {
        if let cache {
            return cache.snapshot(at: trustSnapshot, secrets: secrets, session: session, fallback: Self.sharedSnapshotCache)
        }
        return Self.sharedSnapshotCache.snapshot(at: trustSnapshot, secrets: secrets, session: session)
    }

    /// An avatar's bytes, only when the file's name is the SHA-256 of its bytes (protocol §14).
    public func avatar(named name: String?) -> Data? {
        guard let name, !name.isEmpty, !name.contains("/"), let bytes = try? Data(contentsOf: avatars.appending(path: name)),
              TrustSnapshot.isValidAvatar(name: name, bytes: bytes)
        else { return nil }
        return bytes
    }
}

/// POSIX file metadata identity for fail-closed snapshot caching.
struct SnapshotFileStat: Equatable, Sendable {
    let dev: dev_t
    let ino: ino_t
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: off_t

    static func read(at url: URL) -> SnapshotFileStat? {
        var st = stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return SnapshotFileStat(
            dev: st.st_dev,
            ino: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size
        )
    }
}

/// Thread-safe cache of verified `TrustSnapshot` instances keyed by file `stat`
/// `(dev, ino, mtime, size)` and `MessagesSessionFile`. Fails closed whenever `stat` fails, the
/// file is missing, any `stat` field changed, or the snapshot key is unavailable.
public final class SnapshotCache: Sendable {
    private struct Entry: Sendable {
        let path: String
        let stat: SnapshotFileStat
        let session: MessagesSessionFile
        let key: Data
        let snapshot: TrustSnapshot
    }

    private let reuseKey: Bool
    private let state = Mutex<[String: Entry]>([:])

    /// `reuseKeyWithinInstance`: true for a single-push cache in the NSE so repeated checks during
    /// one push skip redundant `.snapshotKey` Keychain XPC calls while still re-checking `stat` and
    /// `session` on every call. False for process-wide caches so `.snapshotKey` is verified live.
    public init(reuseKeyWithinInstance: Bool = false) {
        self.reuseKey = reuseKeyWithinInstance
    }

    public func snapshot(
        at url: URL, secrets: any SecretStore, session: MessagesSessionFile, fallback: SnapshotCache? = nil
    ) -> TrustSnapshot? {
        guard session.signedIn, !session.isGenerationExhausted,
              let account = session.accountID, let device = session.deviceID
        else { return nil }
        let path = url.path
        guard let fileStat = SnapshotFileStat.read(at: url) else {
            evict(path: path)
            fallback?.evict(path: path)
            return nil
        }
        if reuseKey, let hit = state.withLock({ entries -> TrustSnapshot? in
            guard let e = entries[path], e.stat == fileStat, e.session == session else { return nil }
            return e.snapshot
        }) {
            return hit
        }
        guard let key = try? secrets.read(.snapshotKey) else {
            evict(path: path)
            fallback?.evict(path: path)
            return nil
        }
        if let hit = lookup(path: path, stat: fileStat, session: session, key: key) {
            return hit
        }
        if let fallback, let hit = fallback.lookup(path: path, stat: fileStat, session: session, key: key) {
            store(Entry(path: path, stat: fileStat, session: session, key: key, snapshot: hit))
            return hit
        }
        guard let file = try? Data(contentsOf: url),
              let parsed = TrustSnapshot.read(file: file, key: key, account: account, device: device)
        else {
            evict(path: path)
            fallback?.evict(path: path)
            return nil
        }
        if SnapshotFileStat.read(at: url) == fileStat {
            let entry = Entry(path: path, stat: fileStat, session: session, key: key, snapshot: parsed)
            store(entry)
            fallback?.store(entry)
        }
        return parsed
    }

    private func lookup(path: String, stat: SnapshotFileStat, session: MessagesSessionFile, key: Data) -> TrustSnapshot? {
        state.withLock { entries in
            guard let e = entries[path], e.stat == stat, e.session == session, e.key == key else { return nil }
            return e.snapshot
        }
    }

    private func store(_ entry: Entry) {
        state.withLock { entries in
            if entries.count >= FixedChoices.messagesSnapshotCacheCapacity, entries[entry.path] == nil {
                entries.removeAll(keepingCapacity: true)
            }
            entries[entry.path] = entry
        }
    }

    private func evict(path: String) {
        state.withLock { _ = $0.removeValue(forKey: path) }
    }
}

/// `Messages/session` (docs/messages-storage.md S11.6): signed in or out, a generation that grows
/// at every sign-in and sign-out, and the ids this device is bound to (docs/messages-auth.md §7.6
/// puts them with the token; the file is where an extension reads them without a Keychain query
/// of attributes). UTF-8 JSON, published by durable rename, never written in place.
public struct MessagesSessionFile: Equatable, Sendable {
    public static let version: UInt64 = 1

    /// Why a device that is still signed in cannot use Messages: the extensions send nothing
    /// and say so. Not a sign-out: the session's generation stays, so what the Share extension
    /// saved waits for the account instead of being dropped (a ban can be lifted).
    public enum Ended: String, Equatable, Sendable {
        /// The server ended the session (another phone, an expiry, a removed device): "Sign in again".
        case signInAgain = "sign_in_again"
        /// The account is banned.
        case banned
    }

    public var signedIn: Bool
    public var generation: UInt64
    public var accountID: ID16?
    public var deviceID: ID16?
    /// Nil while the session works. Written by the app whenever its account state changes.
    public var ended: Ended?

    /// True when the generation counter has reached `UInt64.max` and cannot advance further
    /// without wrapping or reusing an earlier generation. Extensions fail closed on exhausted
    /// generations while the app can still write the signed-out file (round 17, item 4).
    public var isGenerationExhausted: Bool { generation == .max }

    public init(signedIn: Bool, generation: UInt64, accountID: ID16?, deviceID: ID16?, ended: Ended? = nil) {
        self.signedIn = signedIn
        self.generation = generation
        self.accountID = accountID
        self.deviceID = deviceID
        self.ended = ended
    }

    private struct File: Codable {
        var v: UInt64
        var signed_in: Bool
        var generation: UInt64
        var account_id: String?
        var device_id: String?
        /// Optional: a file written before it reads as a working session.
        var ended: String?
    }

    /// Three-way read of `Messages/session` through `FileRead`: `.present(file)` when valid,
    /// `.absent` ONLY on a confirmed missing file (`ENOENT` / `NSFileReadNoSuchFileError` /
    /// `NSFileNoSuchFileError`), and `.unreadable(error)` for any I/O, permission, decode,
    /// unsupported-version, or injected fault error.
    public static func readThreeWay(_ url: URL) -> ThreeWayRead<MessagesSessionFile> {
        FileRead.read(at: url) { data in
            let f = try JSONDecoder().decode(File.self, from: data)
            guard f.v == version else { throw CocoaError(.fileReadCorruptFile) }
            return MessagesSessionFile(
                signedIn: f.signed_in, generation: f.generation,
                accountID: f.account_id.flatMap(ID16.init(uuidString:)), deviceID: f.device_id.flatMap(ID16.init(uuidString:)),
                // A value this build does not know is still an ended session: fail closed.
                ended: f.ended.map { Ended(rawValue: $0) ?? .signInAgain }
            )
        }
    }

    /// Throwing three-way read of `Messages/session`: returns `nil` ONLY when the file is
    /// confirmed absent, and throws on any I/O, decode, unsupported-version, or fault error.
    public static func readChecked(_ url: URL) throws -> MessagesSessionFile? {
        try readThreeWay(url).valueOrAbsent()
    }

    /// Nil when the file is missing or unreadable: an extension treats that as signed out.
    public static func read(_ url: URL) -> MessagesSessionFile? {
        try? readChecked(url)
    }

    public func write(to url: URL) throws {
        let f = File(
            v: Self.version, signed_in: signedIn, generation: generation, account_id: accountID?.uuidString, device_id: deviceID?.uuidString,
            ended: ended?.rawValue
        )
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        try DurableFile.publish(try e.encode(f), at: url)
    }
}

/// `Messages/session-ended`: the Share extension's word that the server answered its send with
/// `session_invalid` or `account_banned`. Only the extension writes it, only the app deletes it.
/// The extension stops offering to send at once; the app asks the server at its next activation
/// (`MessagesEngine.checkSessionEndMark`), takes the answer as its own, and deletes the mark. It
/// counts only for the session it was written under: the same generation and the same token
/// (by its SHA-256, so the file holds nothing that signs in). UTF-8 JSON, durable rename.
public struct MessagesSessionEndMark: Equatable, Sendable {
    public static let version: UInt64 = 1

    public var generation: UInt64
    /// SHA-256 of the session token the server refused.
    public var tokenHash: Data
    public var ended: MessagesSessionFile.Ended

    public init(generation: UInt64, token: Data, ended: MessagesSessionFile.Ended) {
        self.init(generation: generation, tokenHash: Crypto.sha256(token).raw, ended: ended)
    }

    init(generation: UInt64, tokenHash: Data, ended: MessagesSessionFile.Ended) {
        self.generation = generation
        self.tokenHash = tokenHash
        self.ended = ended
    }

    private struct File: Codable {
        var v: UInt64
        var generation: UInt64
        var token_sha256: String
        var ended: String
    }

    /// Whether the mark is about this session and this token.
    public func applies(to session: MessagesSessionFile, token: Data?) -> Bool {
        guard session.signedIn, session.generation == generation, let token else { return false }
        return Crypto.sha256(token).raw == tokenHash
    }

    /// Three-way read of `Messages/session-ended` through `FileRead`.
    public static func readThreeWay(_ url: URL) -> ThreeWayRead<MessagesSessionEndMark> {
        FileRead.read(at: url) { data in
            let f = try JSONDecoder().decode(File.self, from: data)
            guard f.v == version, let hash = Data(base64Encoded: f.token_sha256), hash.count == 32 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return MessagesSessionEndMark(
                generation: f.generation, tokenHash: hash,
                ended: MessagesSessionFile.Ended(rawValue: f.ended) ?? .signInAgain
            )
        }
    }

    public static func read(_ url: URL) -> MessagesSessionEndMark? {
        try? readThreeWay(url).valueOrAbsent()
    }

    /// Publishes the mark under the mark's lock (`withLock`), so the app never removes a mark it
    /// did not read.
    /// Only under the lock: a mark written beside the app's compare-and-remove could be removed
    /// unread. Without the lock in time nothing is written; the sheet that heard the end still
    /// stops (`SessionEndLatch`), and Plain meets the same answer on its own next call.
    @discardableResult
    public func publish(in files: MessagesSharedFiles) -> Bool {
        Self.withLock(files) { (try? write(to: files.sessionEndMark)) != nil } ?? false
    }

    /// Removes the mark only if it is still `expected` (any mark when nil), under the lock.
    /// Without the lock in time nothing is removed: the mark stays for the next pass.
    @discardableResult
    public static func remove(in files: MessagesSharedFiles, ifStill expected: MessagesSessionEndMark?) -> Bool {
        withLock(files) {
            if let expected {
                guard case .present(let current) = readThreeWay(files.sessionEndMark), current == expected else { return false }
            }
            return (try? FileManager.default.removeItem(at: files.sessionEndMark)) != nil
        } ?? false
    }

    /// One writer or remover at a time across the app and the extension: an exclusive `flock` on
    /// `session-ended.lock`, held for one small file write at most. `flock` belongs to the open
    /// file, so the kernel releases it when its process dies (a Share extension iOS ends, killed
    /// or crashed, never keeps it). A holder that is alive but suspended (iOS froze the extension
    /// mid-write) is waited on for `lockWait` at most, never blocking: nil when the lock was not
    /// had. Never called on the main thread (the engine's actor, the extension's detached send).
    static func withLock<T>(_ files: MessagesSharedFiles, wait: Duration = lockWait, _ body: () -> T) -> T? {
        try? FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        let fd = open(files.sessionEndMark.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let deadline = ContinuousClock.now + wait
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else { return nil }
            usleep(10_000)
        }
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    /// Long enough for the other process's one small write, short enough that a frozen holder
    /// costs nothing anyone waits on.
    static let lockWait: Duration = .milliseconds(300)

    public func write(to url: URL) throws {
        let f = File(v: Self.version, generation: generation, token_sha256: tokenHash.base64EncodedString(), ended: ended.rawValue)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        try DurableFile.publish(try e.encode(f), at: url)
    }
}

/// `Messages/sign-out`: the app's word that Sign Out was requested locally and shared-session
/// invalidation is in progress or owed (round 16, item 4; round 17, item 1). Only the app writes
/// and deletes it; extensions read it via `readThreeWay` and refuse access while it applies or is
/// unreadable. Identifies the session by the owner's 16-byte token id
/// (`AccountLifecycle.tokenID(of:)`), so the app can publish it even while Keychain `.session` is
/// temporarily unreadable. Generation `0` marks a sign-out recorded while `Messages/session` was
/// unreadable or exhausted and applies to any signed-in generation carrying the exact same token id.
/// UTF-8 JSON, durable rename.
public struct MessagesSignOutMark: Equatable, Sendable {
    public static let version: UInt64 = 1

    public var generation: UInt64
    /// 16-byte id of the session token being signed out (`AccountLifecycle.tokenID(of:)`).
    public var tokenID: ID16

    public init(generation: UInt64, tokenID: ID16) {
        self.generation = generation
        self.tokenID = tokenID
    }

    public init?(generation: UInt64, token: Data) {
        guard let tokenID = AccountLifecycle.tokenID(of: token) else { return nil }
        self.init(generation: generation, tokenID: tokenID)
    }

    private struct File: Codable {
        var v: UInt64
        var generation: UInt64
        var token_id: String
    }

    /// Whether the mark is about this session and this token id. A mark written while
    /// `Messages/session` was unreadable or exhausted carries generation `0` and applies to any
    /// signed-in generation carrying the exact same token id.
    public func applies(to session: MessagesSessionFile, tokenID: ID16) -> Bool {
        guard session.signedIn else { return false }
        guard session.generation == generation || generation == 0 else { return false }
        return tokenID == self.tokenID
    }

    /// Whether the mark is about this session and this raw session token, deriving its token id
    /// via `AccountLifecycle.tokenID(of:)`.
    public func applies(to session: MessagesSessionFile, token: Data?) -> Bool {
        guard let token, let id = AccountLifecycle.tokenID(of: token) else { return false }
        return applies(to: session, tokenID: id)
    }

    /// Three-way read of `Messages/sign-out` through `FileRead`.
    public static func readThreeWay(_ url: URL) -> ThreeWayRead<MessagesSignOutMark> {
        FileRead.read(at: url) { data in
            let f = try JSONDecoder().decode(File.self, from: data)
            guard f.v == version, let id = Hex.decode(f.token_id).flatMap(ID16.init) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return MessagesSignOutMark(generation: f.generation, tokenID: id)
        }
    }

    public static func read(_ url: URL) -> MessagesSignOutMark? {
        try? readThreeWay(url).valueOrAbsent()
    }

    /// Publishes the mark under `sign-out.lock`.
    @discardableResult
    public func publish(in files: MessagesSharedFiles) -> Bool {
        Self.withLock(files) { (try? write(to: files.signOutMark)) != nil } ?? false
    }

    /// Removes the mark only if it is still `expected` (any mark when nil), under `sign-out.lock`.
    @discardableResult
    public static func remove(in files: MessagesSharedFiles, ifStill expected: MessagesSignOutMark?) -> Bool {
        withLock(files) {
            if let expected {
                guard case .present(let current) = readThreeWay(files.signOutMark), current == expected else { return false }
            }
            return (try? FileRead.removeIfPresent(at: files.signOutMark)) != nil
        } ?? false
    }

    /// Exclusive `flock` on `sign-out.lock`, bounded by `lockWait` (same rules as `MessagesSessionEndMark.withLock`).
    static func withLock<T>(_ files: MessagesSharedFiles, wait: Duration = lockWait, _ body: () -> T) -> T? {
        try? FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        let fd = open(files.signOutMark.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let deadline = ContinuousClock.now + wait
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else { return nil }
            usleep(10_000)
        }
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    static let lockWait: Duration = .milliseconds(300)

    public func write(to url: URL) throws {
        let f = File(v: Self.version, generation: generation, token_id: tokenID.hex)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        try DurableFile.publish(try e.encode(f), at: url)
    }
}

/// Durable rename (docs/messages-storage.md S3.7): write under a temporary name, `fsync` the
/// file, rename, `fsync` the parent directory. Protection: until first unlock (S3.2).
public enum DurableFile {
    public enum Failure: Error { case io(Int32) }

    public static func publish(_ data: Data, at url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appending(path: ".tmp-" + UUID().uuidString)
        try write(data, to: tmp)
        guard rename(tmp.path, url.path) == 0 else {
            let code = errno
            unlink(tmp.path)
            throw Failure.io(code)
        }
        try sync(directory: dir)
    }

    /// Writes and `fsync`s one new file.
    public static func write(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw Failure.io(errno) }
        defer { close(fd) }
        var failure: Int32 = 0
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = Foundation.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += n
            }
        }
        guard failure == 0 else { throw Failure.io(failure) }
        guard fsync(fd) == 0 else { throw Failure.io(errno) }
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path
        )
        #endif
    }

    public static func sync(directory: URL) throws {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { throw Failure.io(errno) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Failure.io(errno) }
    }
}
