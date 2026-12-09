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

    /// The photo, read from its file the first time it is asked for.
    func ownPhoto() -> Data? {
        if !profilePhotoLoaded {
            profilePhotoLoaded = true
            profilePhoto = ownPhotoURL.flatMap { try? Data(contentsOf: $0) }
        }
        return profilePhoto
    }

    func storePhoto(_ data: Data?) {
        // One kept from before friends got photos may be larger than they take: made to fit.
        let data = data.map { Self.fitPhoto($0) ?? $0 }
        profilePhoto = data
        profilePhotoLoaded = true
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

    var currentProfile: MessagesProfile {
        guard let session else { return MessagesProfile() }
        return MessagesProfile(name: session.profileName, photoJPEG: ownPhoto(), needsName: session.profileAsk == true)
    }

    func emitProfile() { emit(.profile(currentProfile)) }

    static func cleanName(_ name: String) -> String {
        String(String.UnicodeScalarView(BodyEncoder.clean(name).unicodeScalars.prefix(64)))
    }

    // MARK: Seam

    /// The person's save: kept here at once, written to the account now when the device is
    /// enrolled, else once it is (the handle step saves before the keys exist).
    func setProfile(_ profile: MessagesProfile) async throws {
        await boot()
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

    /// Not Now on the name step: nothing is asked again on this device.
    func declineProfileName() async {
        await boot()
        guard session?.profileAsk == true else { return }
        session?.profileAsk = nil
        saveSession()
        emitProfile()
    }

    /// Every accepted conversation hears the new name and photo (they never reach the server in
    /// the clear, protocol §9 `profile`).
    /// Owed in the session (`profileAnnounceOwed`) until every conversation's profile is queued:
    /// a write that fails is tried again after a rest and at every connect.
    func announceProfile(removed: Bool = false) async {
        guard let store else { return }
        let removing = removed || session?.profileAnnounceOwed?.removed == true
        session?.profileAnnounceOwed = ProfileAnnounceOwed(removed: removing, marked: false)
        saveSession()
        guard await store.attempt("messages.profileResend", { db -> Void in try db.execute(sql: "UPDATE conversation SET profile_sent = 0") }) != nil else {
            retryProfileAnnounceLater()
            return
        }
        session?.profileAnnounceOwed?.marked = true
        saveSession()
        await queueProfileAnnounce()
    }

    /// At connect, and after a rest: what is owed of an announcement goes on.
    func resumeProfileAnnounce() async {
        guard let owed = session?.profileAnnounceOwed else { return }
        if owed.marked { await queueProfileAnnounce() } else { await announceProfile(removed: owed.removed) }
    }

    /// The profile goes to every conversation still marked as owing it (one that has it is
    /// skipped, `sendProfileIfNeeded`). The debt ends only when every queueing was stored.
    private func queueProfileAnnounce() async {
        guard let store, let owed = session?.profileAnnounceOwed, owed.marked else { return }
        profileAnnouncing = true
        defer { profileAnnouncing = false }
        guard let conversations = try? await store.read({ db in try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE state = 0") })
        else {
            retryProfileAnnounceLater()
            return
        }
        var stored = true
        announceUploads = []
        for c in conversations.compactMap(ID16.init(uuidString:)) {
            if await !sendProfileIfNeeded(c, removed: owed.removed) {
                stored = false
            } else if photoUploadQueue.contains(c) {
                // Queued for its photo's upload: owed until that upload's write lands.
                announceUploads.insert(c)
            }
        }
        guard stored else {
            retryProfileAnnounceLater()
            return
        }
        profileAnnouncing = false
        finishProfileAnnounceIfDone()
    }

    /// The debt ends once every conversation's profile is queued, uploads included, and no
    /// announcement is being queued now. A newer announcement keeps its own debt (`marked` false).
    func finishProfileAnnounceIfDone() {
        guard !profileAnnouncing, announceUploads.isEmpty, session?.profileAnnounceOwed?.marked == true else { return }
        session?.profileAnnounceOwed = nil
        saveSession()
    }

    private func retryProfileAnnounceLater() {
        guard !profileAnnounceRetryScheduled else { return }
        profileAnnounceRetryScheduled = true
        Task { [weak self, sleep = config.sleep] in
            await sleep(FixedChoices.messagesWriteRetryDelay)
            await self?.retryProfileAnnounce()
        }
    }

    private func retryProfileAnnounce() async {
        profileAnnounceRetryScheduled = false
        await resumeProfileAnnounce()
    }

    // MARK: With the server (§9A "Writing")

    /// The account key that opens and seals the profile: this device's, and only while it is the
    /// key of the account's list as this device pinned it.
    func profileKey(_ account: ID16) -> AccountKey? {
        guard let key = (try? config.secrets.accountKey(account)).flatMap({ $0 }) else { return nil }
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
        guard !profileSyncing else {
            profileAgain = profileAgain || force
            return
        }
        if !force, session?.profilePending == nil, session?.profileRevision != nil, let at = profileReadAt,
           nowMs - min(nowMs, at) < UInt64(FixedChoices.messagesProfileRecheck * 1000) {
            return
        }
        profileSyncing = true
        defer { profileSyncing = false }
        repeat {
            profileAgain = false
            await syncProfileOnce()
        } while profileAgain
    }

    private func syncProfileOnce() async {
        // A conflict, or a save made while a request was out, goes round again; three at most.
        for _ in 0..<3 {
            guard let session, let token, let account = ID16(uuidString: session.accountID), let key = profileKey(account) else { return }
            let edits = profileEdits
            let read: ProfileWire.Read
            do { read = try await api.call("GET", "/v1/account/profile", token: token) } catch {
                handleSessionError(error, token: token)
                Self.logFailure("messages.profileRead", error)
                return
            }
            guard self.session?.accountID == session.accountID, self.token == token else { return }
            profileReadAt = nowMs
            // A save made meanwhile is the newer word: read again with it pending.
            guard profileEdits == edits else { continue }
            let opened = read.blob.map { ProfileSeal.open($0.data, accountKey: key, account: account) }
            let pending = self.session?.profilePending
            switch opened {
            case .newerVersion?:
                // A newer Plain wrote it: left alone, and this device's copy stays its own.
                self.session?.profileRevision = read.revision
                self.session?.profilePending = nil
                saveSession()
                return
            case .profile(let stored)?:
                guard pending == .saved else {
                    await adoptProfile(stored, revision: read.revision)
                    return
                }
            case .otherKey?, .unreadable?, nil:
                if case .unreadable? = opened { Self.log.error("profile blob unreadable; written anew") }
                let hasLocal = !(self.session?.profileName.isEmpty ?? true) || ownPhoto() != nil
                guard pending != nil || hasLocal else {
                    // Nothing to restore and nothing here: the name is asked for once.
                    self.session?.profileRevision = read.revision
                    self.session?.profileAsk = true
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
        guard let session else { return .failed }
        let edits = profileEdits
        let profile = ProfileSeal.Profile(name: session.profileName, photo: ownPhoto(), updatedAt: nowMs)
        let blob: Data
        do { blob = try ProfileSeal.seal(profile, accountKey: key, account: account) } catch {
            Self.log.error("profile too large to seal")
            return .failed
        }
        do {
            let written: ProfileWire.Written = try await api.call(
                "PUT", "/v1/account/profile", token: token, body: ProfileWire.Write(base: base, blob: Wire.B64(blob))
            )
            guard self.session?.accountID == session.accountID else { return .failed }
            self.session?.profileRevision = written.revision
            self.session?.profileAsk = nil
            // A save made while this one was out still waits for its own write.
            if profileEdits == edits { self.session?.profilePending = nil }
            saveSession()
            emitProfile()
            return profileEdits == edits ? .written : .conflict
        } catch {
            if error.code == "revision_conflict" { return .conflict }
            handleSessionError(error, token: token)
            Self.logFailure("messages.profileWrite", error)
            return .failed
        }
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
