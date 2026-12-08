import BrowserCore
import Foundation
import MessagesCore

/// A handoff record (docs/messages-storage.md S6.20 to S6.22, protocol §14): what the Share
/// extension leaves in the App Group for the app's outbox. The extension writes the record
/// durably before anything else; the app imports it into its outbox and deletes it.
///
/// Phase 1: the extension never POSTs, so a record never holds `bundle.bin`, and the app seals
/// and sends every record with the record's client id (docs/decisions.md, "Messages: extensions").
public struct HandoffRecord: Equatable, Sendable {
    public static let version: UInt64 = 1

    /// The shared content: a link, a note, or both.
    public struct Content: Equatable, Sendable {
        public var url: URL?
        /// The page's title as the sharing app gave it, when it gave one.
        public var title: String?
        public var text: String?
        /// The link's preview picture as the sharing app gave it, already made a card picture
        /// (`CardBuilder.thumbnail`: a JPEG of at most 1,080 px). Kept beside the record as
        /// `picture.jpg`, never in its JSON.
        public var picture: Data?

        public init(url: URL?, title: String? = nil, text: String?, picture: Data? = nil) {
            self.url = url
            self.title = title
            self.text = text
            self.picture = picture
        }

        public var isEmpty: Bool { url == nil && (text ?? "").isEmpty }
    }

    /// The message's client id (a UUIDv7): the outbox sends with it, so the message goes once.
    public var clientID: ID16
    /// `Messages/session`'s generation when the record was written: the app imports only records
    /// of the current one (S11.6).
    public var generation: UInt64
    public var conversationID: ID16
    public var content: Content
    public var createdAt: UInt64

    public init(clientID: ID16, generation: UInt64, conversationID: ID16, content: Content, createdAt: UInt64) {
        self.clientID = clientID
        self.generation = generation
        self.conversationID = conversationID
        self.content = content
        self.createdAt = createdAt
    }

    private struct File: Codable {
        var v: UInt64
        var generation: UInt64?
        var client_id: String?
        var conversation_id: String?
        var url: String?
        var title: String?
        var text: String?
        var created_at: UInt64
    }

    var json: Data {
        let f = File(
            v: Self.version, generation: generation, client_id: clientID.uuidString, conversation_id: conversationID.uuidString,
            url: content.url?.absoluteString, title: content.title, text: content.text, created_at: createdAt
        )
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(f)) ?? Data()
    }

    static func parse(_ data: Data) -> HandoffRecord? {
        guard let f = try? JSONDecoder().decode(File.self, from: data), f.v == version, let generation = f.generation,
              let client = f.client_id.flatMap(ID16.init(uuidString:)), let conversation = f.conversation_id.flatMap(ID16.init(uuidString:))
        else { return nil }
        let content = Content(url: f.url.flatMap(URL.init(string:)), title: f.title, text: f.text)
        guard !content.isEmpty else { return nil }
        return HandoffRecord(clientID: client, generation: generation, conversationID: conversation, content: content, createdAt: f.created_at)
    }

    static func savedJSON(_ content: Content, createdAt: UInt64) -> Data {
        let f = File(v: version, generation: nil, client_id: nil, conversation_id: nil, url: content.url?.absoluteString, title: content.title, text: content.text, created_at: createdAt)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(f)) ?? Data()
    }
}

/// The `Handoff/` folder: the Share extension's writes and the app's import.
public struct HandoffStore: Sendable {
    public enum Failure: Error { case io(Int32), sessionChanged }

    static let recordName = "record.json"
    static let pictureName = "picture.jpg"
    /// A card picture is a few hundred KB; anything past this beside a record is not one.
    static let pictureMaxBytes = 2 * 1024 * 1024
    static let lockName = "lock"
    static let savedPrefix = "saved-"
    static let tmpPrefix = ".tmp-"
    /// A Save for Later record is discarded after 7 days; a `.tmp-` folder (an extension killed
    /// mid-write) after 1 hour (S6.22).
    static let savedLifeMs: UInt64 = 7 * MessagesRules.dayMs
    static let tmpLifeMs: UInt64 = MessagesRules.hourMs
    /// An unsent item expires when its client id is 30 days old (protocol §14 rule 6).
    static let recordLifeMs: UInt64 = MessagesRules.submitMaxAgeMs

    public let directory: URL

    public init(files: MessagesSharedFiles) { directory = files.handoff }
    public init(directory: URL) { self.directory = directory }

    // MARK: Writing (extension)

    /// Publishes one record by durable rename (S3.7) from `.tmp-<uuid>/` with `record.json` and
    /// its `lock` inside. After this returns the message will be sent, by the app, exactly once.
    public func publish(_ record: HandoffRecord) throws {
        try publish(json: record.json, as: record.clientID.uuidString, picture: record.content.picture)
    }

    /// Save for Later, signed out (S6.22): no client id, generation or conversation. Never sent by
    /// itself; after sign-in the composer offers it once.
    public func publishSaved(_ content: HandoffRecord.Content, nowMs: UInt64) throws {
        try publish(json: HandoffRecord.savedJSON(content, createdAt: nowMs), as: Self.savedPrefix + UUID().uuidString.lowercased())
    }

    private func publish(json: Data, as name: String, picture: Data? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dir = directory
        try? dir.setResourceValues(values)
        let tmp = directory.appending(path: Self.tmpPrefix + UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false)
        do {
            try DurableFile.write(json, to: tmp.appending(path: Self.recordName))
            // The picture is a nicety: a record goes without one that could not be written.
            if let picture, picture.count <= Self.pictureMaxBytes { try? DurableFile.write(picture, to: tmp.appending(path: Self.pictureName)) }
            try DurableFile.write(Data(), to: tmp.appending(path: Self.lockName))
            try DurableFile.sync(directory: tmp)
            guard rename(tmp.path, directory.appending(path: name).path) == 0 else { throw Failure.io(errno) }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        // Past the rename the record is in place and the app will import it: a failed sync of the
        // folder is not "not saved", which would invite a second send of the same share.
        try? DurableFile.sync(directory: directory)
    }

    // MARK: Import (app)

    /// Imports every record whose lock can be taken (S6.21). `commit` puts one record in the
    /// outbox and returns true once that is durable; only then is the record deleted. Records of
    /// another generation are deleted unread; a record that does not parse or is over 30 days old
    /// is deleted. Old `.tmp-`
    /// folders and expired saved records go too. Returns the number imported.
    @discardableResult
    public func importAll(generation: UInt64, nowMs: UInt64, commit: @Sendable (HandoffRecord) async -> Bool) async -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var imported = 0
        for name in names.sorted() {
            let folder = directory.appending(path: name, directoryHint: .isDirectory)
            if name.hasPrefix(Self.tmpPrefix) {
                if age(of: folder, nowMs: nowMs) > Self.tmpLifeMs { try? fm.removeItem(at: folder) }
                continue
            }
            if name.hasPrefix(Self.savedPrefix) {
                if age(of: folder, nowMs: nowMs) > Self.savedLifeMs { try? fm.removeItem(at: folder) }
                continue
            }
            // The lock is held for every change inside the folder; a writer still at work, or
            // another importer, keeps it and this pass leaves the record alone.
            guard let lock = Lock(folder.appending(path: Self.lockName)) else { continue }
            defer { lock.release() }
            guard let data = try? Data(contentsOf: folder.appending(path: Self.recordName)), var record = HandoffRecord.parse(data),
                  record.clientID.uuidString == name, record.generation == generation,
                  nowMs < record.createdAt + Self.recordLifeMs
            else {
                try? fm.removeItem(at: folder)
                continue
            }
            let picture = folder.appending(path: Self.pictureName)
            if let size = (try? fm.attributesOfItem(atPath: picture.path))?[.size] as? Int, size <= Self.pictureMaxBytes {
                record.content.picture = try? Data(contentsOf: picture)
            }
            if await commit(record) {
                try? fm.removeItem(at: folder)
                imported += 1
            }
        }
        return imported
    }

    /// The Save for Later records, newest first, with the folder to delete when one is used or discarded.
    public func saved(nowMs: UInt64) -> [(folder: URL, content: HandoffRecord.Content)] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(Self.savedPrefix) }.compactMap { name -> (URL, HandoffRecord.Content, UInt64)? in
            let folder = directory.appending(path: name, directoryHint: .isDirectory)
            guard let data = try? Data(contentsOf: folder.appending(path: Self.recordName)),
                  let f = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let created = (f["created_at"] as? NSNumber)?.uint64Value, nowMs < created + Self.savedLifeMs
            else { return nil }
            let content = HandoffRecord.Content(
                url: (f["url"] as? String).flatMap(URL.init(string:)), title: f["title"] as? String, text: f["text"] as? String
            )
            return content.isEmpty ? nil : (folder, content, created)
        }.sorted { $0.2 > $1.2 }.map { ($0.0, $0.1) }
    }

    /// How many records wait for the app ("1 waiting to send").
    public var waitingCount: Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { !$0.hasPrefix(Self.tmpPrefix) && !$0.hasPrefix(Self.savedPrefix) }.count
    }

    private func age(of folder: URL, nowMs: UInt64) -> UInt64 {
        let made = (try? FileManager.default.attributesOfItem(atPath: folder.path)[.modificationDate] as? Date) ?? Date()
        let madeMs = UInt64(max(0, made.timeIntervalSince1970 * 1000))
        return nowMs > madeMs ? nowMs - madeMs : 0
    }

    /// An exclusive `flock`, taken without waiting (protocol §14 "Handoff records" rule 1). The
    /// kernel releases it when the holder dies.
    struct Lock {
        let fd: Int32

        init?(_ url: URL) {
            let fd = open(url.path, O_RDWR)
            guard fd >= 0 else { return nil }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                return nil
            }
            self.fd = fd
        }

        func release() {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }
}

/// A conversation the Share extension can send to, from the trust snapshot.
public struct ShareTarget: Identifiable, Equatable, Sendable {
    /// The conversation id.
    public let id: ID16
    public var title: String
    /// A DM: "@handle". A group: "4 people".
    public var detail: String
    public var avatar: String?
    public var isGroup: Bool
    /// The people its picture is made of when it has no photo of its own: a DM's other person,
    /// a group's first two others (drawn overlapping, as the in-app grid does).
    public var faces: [ShareFace]
    /// What the search field matches, lowercased.
    var haystack: String
    /// The session the target was listed under. `ShareSession.send` refuses a target of another
    /// session: a pick made for one account is never sent by the next one to sign in.
    var session: MessagesSessionFile?

    public init(
        id: ID16, title: String, detail: String, avatar: String?, isGroup: Bool, faces: [ShareFace] = [], haystack: String? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.avatar = avatar
        self.isGroup = isGroup
        self.faces = faces
        self.haystack = haystack ?? (title + " " + detail).lowercased()
    }
}

/// One person in a share target's picture: their photo (an App Group avatar file) or their
/// initial on their wash, which comes from the account id, the same wash as in Messages.
public struct ShareFace: Equatable, Sendable {
    public var account: ID16
    public var initial: String
    public var avatar: String?

    public init(account: ID16, name: String, avatar: String?) {
        self.account = account
        initial = name.first.map { String($0).uppercased() } ?? "?"
        self.avatar = avatar
    }
}

public enum ShareTargets {
    /// The fixed size of the recents row: what fits a phone's width without scrolling far.
    public static let recentsLimit = 12

    /// Accepted conversations whose people this device trusts, in the snapshot's order (the app
    /// writes the most recently active first and leaves out the oldest when the file is full).
    /// Fail closed (protocol §14): a DM whose contact is missing, blocked or `changed` is left out.
    public static func all(_ snapshot: TrustSnapshot) -> [ShareTarget] {
        snapshot.conversations.compactMap { c -> ShareTarget? in
            guard c.state == .accepted else { return nil }
            let others = c.members.filter { $0.account != snapshot.accountID }.compactMap { snapshot.contact($0.account) }
            switch c.kind {
            case .dm:
                guard let peer = others.first, others.count == 1, !peer.blocked, peer.keyState != .changed else { return nil }
                let name = ShownName.of(name: peer.name, handle: peer.handle)
                return ShareTarget(
                    id: c.id, title: name, detail: "@" + peer.handle, avatar: peer.avatar ?? c.avatar, isGroup: false,
                    faces: [ShareFace(account: peer.accountID, name: name, avatar: peer.avatar)],
                    haystack: (name + " " + peer.handle).lowercased()
                )
            case .group:
                let names = others.map { ShownName.of(name: $0.name, handle: $0.handle) }
                let title = c.name ?? (names.isEmpty ? "Group" : names.prefix(3).joined(separator: ", "))
                let faces = others.prefix(2).map { ShareFace(account: $0.accountID, name: ShownName.of(name: $0.name, handle: $0.handle), avatar: $0.avatar) }
                return ShareTarget(
                    id: c.id, title: title, detail: "\(c.members.count) people", avatar: c.avatar, isGroup: true, faces: Array(faces),
                    haystack: (title + " " + others.map(\.name).joined(separator: " ") + " " + others.map(\.handle).joined(separator: " ")).lowercased()
                )
            }
        }
    }

    public static func search(_ targets: [ShareTarget], _ query: String) -> [ShareTarget] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased().drop { $0 == "@" }
        guard !q.isEmpty else { return targets }
        // Without accents too: "lucia" finds Lucía.
        return targets.filter { $0.haystack.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// What the sheet says after a send that did not go to every pick: what failed and what to
    /// do, then who it still goes to. Names in full, as VoiceOver reads them.
    public static func outcome(_ result: ShareResult) -> String {
        func names(_ targets: [ShareTarget]) -> String { ListFormatter.localizedString(byJoining: targets.map(\.title)) }
        let gone = result.failed.filter { $0.reason == .conversationGone }.map(\.target)
        let unsaved = result.failed.filter { $0.reason == .notSaved }.map(\.target)
        var lines: [String] = []
        if !gone.isEmpty {
            lines.append("Couldn't send to \(names(gone)): " + (gone.count == 1 ? "that chat is gone." : "those chats are gone."))
        }
        let signedOut = result.failed.filter { $0.reason == .signedOut }.map(\.target)
        if !signedOut.isEmpty {
            lines.append("Couldn't send to \(names(signedOut)): Messages signed out. Open Plain to sign in.")
        }
        if !unsaved.isEmpty {
            lines.append("Couldn't save it for \(names(unsaved)). Free up space on your iPhone, then tap Send again.")
        }
        if !result.sent.isEmpty {
            lines.append("It sends to \(names(result.sent)) the next time you open Plain.")
        }
        return lines.joined(separator: "\n")
    }

    /// "Send to Ana", "Send to 2" (docs/research/messages-placement.md §4). A person by their first
    /// name; a group by its whole name, since its first word alone names something else.
    public static func sendTitle(_ picked: [ShareTarget]) -> String {
        sendTitle(names: picked.map { ($0.title, $0.isGroup) })
    }

    /// The same for any picker (Send in Plain's grid): each pick's name and whether it is a group.
    public static func sendTitle(names picked: [(title: String, isGroup: Bool)]) -> String {
        switch picked.count {
        case 0: "Send"
        case 1 where picked[0].isGroup: "Send to " + picked[0].title
        case 1: "Send to " + (picked[0].title.split(separator: " ").first.map(String.init) ?? picked[0].title)
        default: "Send to \(picked.count)"
        }
    }

    /// Send's VoiceOver label: the full names, which the short title may cut.
    public static func sendLabel(_ names: [String]) -> String? {
        switch names.count {
        case 0: nil
        case 1: "Send to " + names[0]
        default: "Send separately to " + ListFormatter.localizedString(byJoining: names)
        }
    }
}

/// Why a pick was not sent, in the words the sheet uses (docs/decisions.md, "Share sheet: one
/// outcome per pick"). The extension never goes online, so being offline is not one of them: the
/// record waits, and the app sends it when it can.
public enum ShareFailure: Error, Equatable, Sendable {
    /// Signed out, or another account signed in, since the sheet opened.
    case signedOut
    /// The conversation left the snapshot since the sheet opened: deleted, left or removed from.
    case conversationGone
    /// The record could not be written (the phone is full, most often). Nothing of it is left.
    case notSaved
}

/// What one tap on Send did: each pick is sent or not, whole (its record is written durably or
/// not at all), and the others are never held back by one that failed.
public struct ShareResult: Equatable, Sendable {
    public struct Failed: Equatable, Sendable {
        public var target: ShareTarget
        public var reason: ShareFailure

        public init(target: ShareTarget, reason: ShareFailure) {
            self.target = target
            self.reason = reason
        }
    }

    public var sent: [ShareTarget]
    public var failed: [Failed]

    public init(sent: [ShareTarget], failed: [Failed]) {
        self.sent = sent
        self.failed = failed
    }

    /// The session ended: nothing was written, and the sheet shows the signed-out state.
    public var isSignedOut: Bool { sent.isEmpty && !failed.isEmpty && failed.allSatisfy { $0.reason == .signedOut } }
}

/// What the Share extension does, without its views.
public struct ShareSession: Sendable {
    public enum State: Equatable, Sendable {
        /// "Sign in to Messages in Plain first.", with Save for Later.
        case signedOut
        case ready([ShareTarget])
    }

    public let environment: MessagesSharedEnvironment
    let secrets: any SecretStore

    public init(environment: MessagesSharedEnvironment, secrets: any SecretStore) {
        self.environment = environment
        self.secrets = secrets
    }

    public func state() -> State {
        guard let session = MessagesSessionFile.read(environment.files.session), session.signedIn,
              let snapshot = environment.files.snapshot(secrets: secrets, session: session)
        else { return .signedOut }
        return .ready(ShareTargets.all(snapshot).map { target in
            var target = target
            target.session = session
            return target
        })
    }

    /// One record per recipient, each durable before this returns; then the app is told. Several
    /// picks are separate sends and never make a group. Each pick is written whole or not at all,
    /// and a pick that fails never stops the others.
    public func send(_ content: HandoffRecord.Content, to targets: [ShareTarget]) -> ShareResult {
        let store = HandoffStore(files: environment.files)
        return send(content, to: targets) { try store.publish($0) }
    }

    /// `send`, with the write a test can fail.
    func send(_ content: HandoffRecord.Content, to targets: [ShareTarget], publish: (HandoffRecord) throws -> Void) -> ShareResult {
        // Read again right before writing (protocol §14 "Generations and invalidation").
        // The picks were made under one session; a sign-out or another account since then ends them.
        func current() -> MessagesSessionFile? {
            guard let session = MessagesSessionFile.read(environment.files.session), session.signedIn,
                  targets.allSatisfy({ $0.session == session })
            else { return nil }
            return session
        }
        guard let session = current() else {
            return ShareResult(sent: [], failed: targets.map { .init(target: $0, reason: .signedOut) })
        }
        // A conversation that left the snapshot since the sheet opened is gone: a record for it
        // would wait in the App Group for a conversation the app no longer lists. Only a snapshot
        // well under its size limit is complete (a full one leaves the oldest conversations out,
        // protocol §14), and an unreadable one decides nothing: the app checks every record.
        let size = (try? FileManager.default.attributesOfItem(atPath: environment.files.trustSnapshot.path)[.size] as? Int) ?? Int.max
        let listed = size < Self.completeSnapshotBytes
            ? environment.files.snapshot(secrets: secrets, session: session).map { Set($0.conversations.map(\.id)) } : nil
        let now = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        var result = ShareResult(sent: [], failed: [])
        for target in targets {
            // A sign-out between two writes: the picks not yet written are not sent.
            if !result.sent.isEmpty || !result.failed.isEmpty, current() == nil {
                result.failed.append(.init(target: target, reason: .signedOut))
                continue
            }
            if let listed, !listed.contains(target.id) {
                result.failed.append(.init(target: target, reason: .conversationGone))
                continue
            }
            do {
                try publish(HandoffRecord(
                    clientID: Identifiers.makeClientID(nowMs: now), generation: session.generation, conversationID: target.id,
                    content: content, createdAt: now
                ))
                result.sent.append(target)
            } catch {
                result.failed.append(.init(target: target, reason: .notSaved))
            }
        }
        if !result.sent.isEmpty { DarwinNotification.post(environment.handoffNotification) }
        return result
    }

    /// Below this a snapshot left nothing out: leaving out drops a tenth of the conversations at a
    /// time, so a file that had to drop any is within about a tenth of the limit.
    static let completeSnapshotBytes = MessagesRules.snapshotMaxBytes * 8 / 10

    public func saveForLater(_ content: HandoffRecord.Content) throws {
        try HandoffStore(files: environment.files).publishSaved(content, nowMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
    }
}

/// Darwin notifications cross processes and carry nothing: "look again".
public enum DarwinNotification {
    public static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }
}

/// The app's outbox, as the importer needs it (S6.21 step 3). The engine implements it; until it
/// does, `MessagesService` stands in through its composer path (`ServiceHandoffOutbox`).
public protocol HandoffOutbox: Sendable {
    /// Puts the record's message in the outbox under the record's own client id. True once it is
    /// durable there, or when a message or replay record with that id already exists (the record
    /// is consumed). False keeps the record for the next pass: the conversation is not known yet,
    /// or the write failed.
    func enqueueHandoff(clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date) async -> Bool
}

/// The stand-in: `MessagesService.send`, which makes its own id and returns before the outbox
/// row is durable. So until the engine takes the record's id (docs/decisions.md, "Messages:
/// extensions"), a crash in the instant between the send and the record's deletion can send a
/// share twice, and one before the outbox commit can lose it.
struct ServiceHandoffOutbox: HandoffOutbox {
    let service: MessagesService

    func enqueueHandoff(clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date) async -> Bool {
        await MainActor.run {
            // A conversation this device does not list (yet): keep the record.
            guard service.conversations.contains(where: { $0.id == conversationID }) else { return false }
            service.send(message, in: conversationID)
            return true
        }
    }
}

extension MessagesService {
    /// Imports the Share extension's records into the outbox (S6.21). Call at launch once
    /// Messages is ready, at each foreground, and on `handoffNotification`.
    @discardableResult
    public func importHandoff(
        environment: MessagesSharedEnvironment, outbox: (any HandoffOutbox)? = nil, cards: CardBuilder? = nil
    ) async -> Int {
        guard case .ready = account, let session = MessagesSessionFile.read(environment.files.session), session.signedIn else { return 0 }
        // The engine imports under the record's own id, durably; the fixtures have no outbox.
        let outbox: any HandoffOutbox = outbox ?? (backend as? any HandoffOutbox) ?? ServiceHandoffOutbox(service: self)
        // The made-up world (`-PlainMessagesFixtures`, UI tests) asks no site: a shared link goes
        // with what the sharing app gave.
        let builder = cards ?? (Self.wantsFixtures ? nil : CardBuilder())
        return await HandoffStore(files: environment.files).importAll(
            generation: session.generation, nowMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        ) { record in
            // The card is built here, on the sender's phone, as a pasted link's is: the page's
            // own words and picture, and what the sharing app handed over where the page gave
            // less (docs/research/post-previews.md).
            let shared = await Self.shareCard(record.content, builder: builder)
            return await outbox.enqueueHandoff(
                clientID: record.clientID.uuidString,
                message: OutgoingMessage(text: record.content.text ?? "", card: shared?.card, cardImage: shared?.image),
                conversationID: record.conversationID.uuidString, createdAt: Date(timeIntervalSince1970: Double(record.createdAt) / 1000)
            )
        }
    }

    /// A shared link's card and its picture. An https address Plain may fetch is read within
    /// `FixedChoices.messagesShareCardWait`; any other keeps the sharing app's title only (the
    /// engine sends a link that is not https as text).
    nonisolated static func shareCard(
        _ content: HandoffRecord.Content, builder: CardBuilder?, within seconds: Double = FixedChoices.messagesShareCardWait
    ) async -> (card: MessageCard, image: Data?)? {
        guard let url = content.url else { return nil }
        let picture = content.picture.flatMap { data in CardBuilder.thumbnail(data).map { (jpeg: $0.0, aspect: $0.1) } }
        var post = PostCard(url: url, platform: SocialLink(url)?.platform)
        if let builder, url.scheme?.lowercased() == "https", LinkFetchRules.isAllowed(url) {
            post = await builder.build(url, within: seconds).card
        }
        post = post.filled(title: content.title, picture: picture)
        return (MessageCard(post), post.imageData)
    }
}
