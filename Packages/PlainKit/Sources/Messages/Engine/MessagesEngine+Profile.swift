import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// The account's own profile (docs/messages-protocol.md §9A, docs/messages-api.md §4A): the name
// and photo belong to the account. The server keeps them sealed under a key the account key
// derives; this device keeps a copy beside its session, and the two are settled by revision.
extension MessagesEngine {
    enum ProfileWire {
        struct Read: Decodable, Sendable {
            let revision: UInt64
            let blob: Wire.B64?
        }

        struct Write: Encodable, Sendable {
            let base: UInt64
            let blob: Wire.B64
        }

        struct Written: Decodable, Sendable { let revision: UInt64 }
    }

    // MARK: On this device

    var ownPhotoURL: URL? { config.directory?.appending(path: "profile-photo.jpg") }

    enum OwnPhotoRead: Equatable {
        case absent
        case loaded(Data)
        case unreadable
    }

    /// Reads `profile-photo.jpg`, distinguishing verified absence from a read failure so a
    /// transient failure never caches `nil` or overwrites the server profile with no photo.
    func readOwnPhoto() -> OwnPhotoRead {
        guard let s = scope, s.stored != nil else { return .absent }
        if s.profilePhotoLoaded {
            return s.profilePhoto.map(OwnPhotoRead.loaded) ?? .absent
        }
        guard let url = ownPhotoURL else {
            s.profilePhotoLoaded = true
            s.profilePhoto = nil
            return .absent
        }
        if profilePhotoReadFailuresRemaining > 0 {
            profilePhotoReadFailuresRemaining -= 1
            return .unreadable
        }
        switch FileRead.bytes(at: url) {
        case .present(let data):
            s.profilePhoto = data
            s.profilePhotoLoaded = true
            return .loaded(data)
        case .absent:
            s.profilePhoto = nil
            s.profilePhotoLoaded = true
            return .absent
        case .unreadable:
            return .unreadable
        }
    }

    /// The photo, read from its file the first time it is asked for (only for a live session
    /// with stored ownership, never an ownerless file while signed out, C4/A4).
    func ownPhoto() -> Data? {
        switch readOwnPhoto() {
        case .loaded(let data): data
        case .absent, .unreadable: nil
        }
    }

    func storePhoto(_ data: Data?) {
        guard let s = scope, s.stored != nil else { return }
        // One kept from before friends got photos may be larger than they take: made to fit.
        let data = data.map { Self.fitPhoto($0) ?? $0 }
        s.profilePhoto = data
        s.profilePhotoLoaded = true
        guard let url = ownPhotoURL, let directory = config.directory else { return }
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

    /// Removes `profile-photo.jpg` only when `current.key == expected` (erase path, design §5, A5).
    /// Attempts removal directly (only a missing-file error counts as already removed) and
    /// verifies absence through `FileRead.stat` (round 12). Returns true when absent afterwards.
    @discardableResult
    func removeProfilePhotoFile(expected: SessionKey) -> Bool {
        guard current.key == expected else { return false }
        guard let url = ownPhotoURL else {
            current.profilePhoto = nil
            current.profilePhotoLoaded = true
            return true
        }
        if profilePhotoRemoveFails {
            if case .absent = FileRead.stat(at: url) {
                current.profilePhoto = nil
                current.profilePhotoLoaded = true
                return true
            }
            return false
        }
        do {
            try FileRead.removeIfPresent(at: url)
        } catch {
            return false
        }
        guard case .absent = FileRead.stat(at: url) else { return false }
        current.profilePhoto = nil
        current.profilePhotoLoaded = true
        return true
    }

    var currentProfile: MessagesProfile {
        guard let session else { return MessagesProfile() }
        return MessagesProfile(name: session.profileName, photoJPEG: ownPhoto(), needsName: session.profileAsk == true)
    }

    func emitProfile() { emit(.profile(signOutQuarantined ? MessagesProfile() : currentProfile)) }

    static func cleanName(_ name: String) -> String {
        String(String.UnicodeScalarView(BodyEncoder.clean(name).unicodeScalars.prefix(64)))
    }

    // MARK: Seam

    /// The person's save: kept here at once, written to the account now when the device is
    /// enrolled, else once it is (the handle step saves before the keys exist).
    func setProfile(_ profile: MessagesProfile) async throws {
        await boot()
        try await withSession {
            guard session != nil else { throw MessagesError.notSignedIn }
            if let photo = profile.photoJPEG, photo.count > ProfileSeal.maxPhotoBytes { throw MessagesError.tooLong }
            let name = Self.cleanName(profile.name)
            let renamed = name != session?.profileName
            let rephotographed = profile.photoJPEG != ownPhoto()
            session?.profileName = name
            session?.profilePending = .saved
            session?.profileAsk = nil
            profileEdits += 1
            saveSession()
            if rephotographed { storePhoto(profile.photoJPEG) }
            emitProfile()
            // The device where the person saved tells every conversation; the account's other
            // devices only show it (one upload per conversation, not one per device).
            if renamed || rephotographed { await announceProfile(removed: rephotographed && profile.photoJPEG == nil) }
            if rephotographed { await publishAll() }
            if session?.enrolled == true, store != nil { await syncProfile() }
        }
    }

    /// Not Now on the name step: nothing is asked again on this device.
    func declineProfileName() async {
        await boot()
        await withSession(orElse: ()) {
            guard session?.profileAsk == true else { return }
            session?.profileAsk = nil
            saveSession()
            emitProfile()
        }
    }

    /// Every accepted conversation hears the new name and photo (they never reach the server in
    /// the clear, protocol §9 `profile`).
    /// A write that fails leaves it owed (`profileAnnounceOwed`), and it goes on later.
    func announceProfile(removed: Bool = false) async {
        guard let s = scope, let store = s.store else { return }
        s.profileAnnouncing += 1
        defer { s.profileAnnouncing -= 1 }
        // A removal still owed goes with this one.
        let removed = removed || s.stored?.profileAnnounceOwed?.removed == true
        let debts = s.profileDebts
        let marked: Void? = await store.attempt("messages.profileResend") { db -> Void in
            try db.execute(sql: "UPDATE conversation SET profile_sent = 0")
        }
        guard s.live else { return }
        guard marked != nil else { return oweProfileAnnounce(removed: removed, marked: false) }
        // Not for a newer announcement whose own marks failed meanwhile.
        if s.stored?.profileAnnounceOwed != nil, s.profileDebts == debts {
            // Saved before any goes: the next run does not mark, and send, them all again.
            s.stored?.profileAnnounceOwed?.marked = true
            saveSession()
        }
        await queueProfileAnnounce(removed: removed)
    }

    /// What an announcement still owes goes on where it stopped (`retryOwedWrites`).
    func resumeProfileAnnounce() async {
        guard let s = scope, let owed = s.stored?.profileAnnounceOwed, s.profileAnnouncing == 0 else { return }
        guard owed.marked else { return await announceProfile(removed: owed.removed) }
        s.profileAnnouncing += 1
        defer { s.profileAnnouncing -= 1 }
        await queueProfileAnnounce(removed: owed.removed)
    }

    /// The profile goes to every conversation marked as owing it (one that has it is skipped).
    private func queueProfileAnnounce(removed: Bool) async {
        guard let s = scope, let store = s.store else { return }
        let debts = s.profileDebts
        let conversations = try? await store.read { db in try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE state = 0 AND profile_sent = 0") }
        var queued = conversations != nil
        for c in (conversations ?? []).compactMap(ID16.init(uuidString:)) where await !sendProfileIfNeeded(c, removed: removed) { queued = false }
        guard s.live else { return }
        guard queued else { return oweProfileAnnounce(removed: removed, marked: true) }
        // One that failed meanwhile (a photo's upload, a newer announcement) still owes. Photos
        // still going up are not queued yet: the next pass looks again.
        if s.stored?.profileAnnounceOwed != nil, s.profileDebts == debts, !s.photoUploading, s.photoUploadQueue.isEmpty {
            s.stored?.profileAnnounceOwed = nil
            saveSession()
        }
    }

    /// Notes what is left of an announcement, beside the session, and asks for a retry. An older
    /// debt's removal and its missing marks stay owed with it.
    func oweProfileAnnounce(removed: Bool, marked: Bool) {
        guard let s = scope, s.stored != nil else { return }
        let before = s.stored?.profileAnnounceOwed
        s.profileDebts += 1
        s.stored?.profileAnnounceOwed = ProfileAnnounceOwed(removed: removed || before?.removed == true, marked: marked && before?.marked != false)
        saveSession()
        retryOwedWritesLater()
    }

    // MARK: With the server (§9A "Writing")

    /// The account key that opens and seals the profile: this device's, and only while it is the
    /// key of the account's list as this device pinned it.
    func profileKey(_ account: ID16) -> AccountKey? {
        guard let key = ownAccountKey(account) else { return nil }
        if let pinned = trust[account]?.head.list.accountKey, pinned != key.publicKey { return nil }
        return key
    }

    /// Reads the account's profile and settles it with this device's: a readable one is the
    /// profile unless the person saved here; none (or one under a replaced key) takes this
    /// device's, or asks for the name. A failure changes nothing; the next connect tries again.
    /// Every connect reads it (an activation, a reconnect: a rename on another phone reaches this
    /// one, review N9), at most every `messagesProfileRecheck`; `force`: the account's other
    /// phone wrote it (a `profile` event, its own `profile` body), read now.
    func syncProfile(force: Bool = false) async {
        guard let s = scope else { return }
        guard !s.profileSyncing else {
            s.profileAgain = s.profileAgain || force
            return
        }
        if !force, s.stored?.profilePending == nil, s.stored?.profileRevision != nil, let at = s.profileReadAt,
           nowMs - min(nowMs, at) < UInt64(FixedChoices.messagesProfileRecheck * 1000) {
            return
        }
        s.profileSyncing = true
        defer { s.profileSyncing = false }
        repeat {
            s.profileAgain = false
            await syncProfileOnce()
        } while s.live && s.profileAgain
    }

    private func syncProfileOnce() async {
        guard let s = scope else { return }
        // A conflict, or a save made while a request was out, goes round again; three at most.
        for _ in 0..<3 {
            guard s.live, let session = s.stored, let token = s.token, let account = ID16(uuidString: session.accountID),
                  let key = profileKey(account)
            else { return }
            let edits = s.profileEdits
            let read: ProfileWire.Read
            do { read = try await api.call("GET", "/v1/account/profile", token: token) } catch {
                handleSessionError(error, token: token)
                Self.logFailure("messages.profileRead", error)
                return
            }
            guard s.live, s.token == token else { return }
            s.profileReadAt = nowMs
            // A save made meanwhile is the newer word: read again with it pending.
            guard s.profileEdits == edits else { continue }
            let opened = read.blob.map { ProfileSeal.open($0.data, accountKey: key, account: account) }
            let pending = s.stored?.profilePending
            switch opened {
            case .newerVersion?:
                // A newer Plain wrote it: left alone, and this device's copy stays its own.
                s.stored?.profileRevision = read.revision
                s.stored?.profilePending = nil
                saveSession()
                return
            case .profile(let stored)?:
                guard pending == .saved else {
                    await adoptProfile(stored, revision: read.revision)
                    return
                }
            case .otherKey?, .unreadable?, nil:
                if case .unreadable? = opened { Self.log.error("profile blob unreadable; written anew") }
                let photoRead = readOwnPhoto()
                if photoRead == .unreadable { return }
                let hasLocal = !(s.stored?.profileName.isEmpty ?? true) || photoRead != .absent
                guard pending != nil || hasLocal else {
                    // Nothing to restore and nothing here: the name is asked for once.
                    s.stored?.profileRevision = read.revision
                    s.stored?.profileAsk = true
                    saveSession()
                    emitProfile()
                    return
                }
            }
            switch await writeProfile(base: read.revision, key: key, account: account, token: token) {
            case .written, .failed: return
            case .conflict: continue
            }
        }
    }

    private enum WriteOutcome { case written, conflict, failed }

    private func writeProfile(base: UInt64, key: AccountKey, account: ID16, token: String) async -> WriteOutcome {
        guard let s = scope, let session = s.stored else { return .failed }
        let edits = s.profileEdits
        let photo: Data?
        switch readOwnPhoto() {
        case .loaded(let data): photo = data
        case .absent: photo = nil
        case .unreadable: return .failed
        }
        let profile = ProfileSeal.Profile(name: session.profileName, photo: photo, updatedAt: nowMs)
        let blob: Data
        do { blob = try ProfileSeal.seal(profile, accountKey: key, account: account) } catch {
            Self.log.error("profile too large to seal")
            return .failed
        }
        do {
            let written: ProfileWire.Written = try await api.call(
                "PUT", "/v1/account/profile", token: token, body: ProfileWire.Write(base: base, blob: Wire.B64(blob))
            )
            guard s.live else { return .failed }
            s.stored?.profileRevision = written.revision
            s.stored?.profileAsk = nil
            // A save made while this one was out still waits for its own write.
            if s.profileEdits == edits { s.stored?.profilePending = nil }
            saveSession()
            emitProfile()
            return s.profileEdits == edits ? .written : .conflict
        } catch {
            if error.code == "revision_conflict" { return .conflict }
            handleSessionError(error, token: token)
            Self.logFailure("messages.profileWrite", error)
            return .failed
        }
    }

    /// This account's name as its friends' phones show it (`ShownName`): what a mention of it
    /// covers (docs/research/group-mentions-design.md §4.3).
    var ownShownName: String? {
        guard let handle = own?.handle ?? session?.handle else { return ShownName.given(session?.profileName) }
        return ShownName.of(name: session?.profileName, handle: handle)
    }

    private func adoptProfile(_ stored: ProfileSeal.Profile, revision: UInt64) async {
        let name = Self.cleanName(stored.name)
        let renamed = name != session?.profileName
        session?.profileName = name
        session?.profileRevision = revision
        session?.profilePending = nil
        session?.profileAsk = nil
        saveSession()
        let rephotographed = stored.photo != ownPhoto()
        if rephotographed { storePhoto(stored.photo) }
        emitProfile()
        // A new name restored is sent on (§9A "Writing"); a new photo was sent by the device
        // that saved it, so this one only shows it.
        if renamed { await announceProfile() }
        if rephotographed { await publishAll() }
    }
}
