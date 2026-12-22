import BrowserCore
import Foundation
import MessagesCore

/// A handoff record (docs/messages-storage.md S6.20 to S6.22, protocol §14): what the Share
/// extension leaves in the App Group for the app's outbox. The extension writes the record
/// durably before anything else; the app imports it into its outbox and deletes it.
///
/// The extension seals and posts the record itself (docs/decisions.md, "Share sheet: Send sends").
/// Before its first post it stores the sealed bundle in the record (`bundle.bin`), and after the
/// server's answer the answer (`sent.json`). The app imports the record either way: with the
/// answer the message is sent from the start, with only the bundle the outbox posts those bytes
/// again, and with neither the app seals it afresh under the record's client id.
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
        /// The link's card as it was built for this share (`ShareSession.prepare`): the page's
        /// author, caption and shape. Kept in the record, so whoever sends it (the extension
        /// now, the app later) sends this card and no other. Nil: no card was built; the link
        /// goes as its address and the sharing app's title, unless the app builds one at import
        /// (only for a record nothing was sealed for).
        public var card: MessageCard?

        public init(url: URL?, title: String? = nil, text: String?, picture: Data? = nil, card: MessageCard? = nil) {
            self.url = url
            self.title = title
            self.text = text
            self.picture = picture
            self.card = card
        }

        public var isEmpty: Bool { url == nil && (text ?? "").isEmpty }

        /// The message this content is: the link as its built card with the card's picture, or,
        /// with no card built, as a card of its address and the title the sharing app gave; the
        /// text beside it. The extension seals it and the app stores it from this one place, so
        /// both hold the same words.
        public var message: OutgoingMessage {
            guard let url else { return OutgoingMessage(text: text ?? "") }
            guard var card else { return OutgoingMessage(text: text ?? "", card: MessageCard(url: url, title: title)) }
            // No picture came with the record (it could not be written or read): no room for one.
            if picture == nil { card.imageAspect = nil }
            return OutgoingMessage(text: text ?? "", card: card, cardImage: card.imageAspect == nil ? nil : picture)
        }
    }

    /// The message's client id (a UUIDv7): the outbox sends with it, so the message goes once.
    public var clientID: ID16
    /// `Messages/session`'s generation when the record was written: the app imports only records
    /// of the current one (S11.6).
    public var generation: UInt64
    /// Originating account and device from `Messages/session` when the record was written
    /// (design §13 [r25]). Nil when reading a pre-update legacy record without provenance (`isLegacy`);
    /// legacy records are never imported and stay on disk until normal 30-day expiry removes them.
    public var accountID: ID16?
    public var deviceID: ID16?
    /// True only for genuine pre-update legacy records whose JSON omitted both `account_id` and
    /// `device_id` keys (not for explicit nulls, malformed, or partially populated provenance).
    public var isLegacy: Bool
    public var conversationID: ID16
    public var content: Content
    public var createdAt: UInt64
    /// `bundle.bin`: the sealed bundle the extension stored before it posted it. Read at import,
    /// never part of `record.json`.
    public var bundle: Data?
    /// `sent.json`: the server's answer to the extension's post.
    public var sent: Sent?
    /// `picture-ref.json`: the card's picture as the extension uploaded it and sealed it into
    /// `bundle.bin`. With a bundle: present exactly when that bundle's card carries the picture.
    public var pictureRef: Picture?

    /// A card picture the extension uploaded (api §9): what the attachment ref in the sealed
    /// body says, kept in the clear beside the record so the app can show the same picture on
    /// its own bubble without opening the bundle or uploading again.
    public struct Picture: Equatable, Sendable, Codable {
        public var id: String
        public var key: Data
        public var sha256: Data
        public var sealedSize: Int
        public var expiresAt: UInt64
        public var width: Int
        public var height: Int
        public var thumb: Data?

        /// The attachment ref's JSON members (protocol §9), as the card's body carries them.
        var ref: Data? { uploaded?.ref(w: width, h: height, thumb: thumb) }

        var uploaded: MessagesEngine.Uploaded? {
            guard let id = ID16(uuidString: id), let hash = Bytes32(sha256), key.count == 32, sealedSize > 0, width > 0, height > 0 else { return nil }
            return MessagesEngine.Uploaded(id: id, key: key, sha256: hash, sealedSize: sealedSize, expiresAt: expiresAt)
        }
    }

    /// The server's answer to a bundle (api §5): its place in the conversation and when.
    public struct Sent: Equatable, Sendable, Codable {
        public var seq: UInt64
        public var acceptedAt: UInt64

        public init(seq: UInt64, acceptedAt: UInt64) {
            self.seq = seq
            self.acceptedAt = acceptedAt
        }

        enum CodingKeys: String, CodingKey { case seq, acceptedAt = "accepted_at" }
    }

    public init(
        clientID: ID16, generation: UInt64, accountID: ID16? = nil, deviceID: ID16? = nil,
        conversationID: ID16, content: Content, createdAt: UInt64, isLegacy: Bool? = nil
    ) {
        self.clientID = clientID
        self.generation = generation
        self.accountID = accountID
        self.deviceID = deviceID
        self.isLegacy = isLegacy ?? (accountID == nil && deviceID == nil)
        self.conversationID = conversationID
        self.content = content
        self.createdAt = createdAt
    }

    private struct File: Codable {
        var v: UInt64
        var generation: UInt64?
        var account_id: String?
        var device_id: String?
        var hasProvenanceKey: Bool = false
        var client_id: String?
        var conversation_id: String?
        var url: String?
        var title: String?
        var text: String?
        var created_at: UInt64
        var card: Card?

        enum CodingKeys: String, CodingKey {
            case v, generation, account_id, device_id, client_id, conversation_id, url, title, text, created_at, card
        }

        init(
            v: UInt64, generation: UInt64?, account_id: String?, device_id: String?,
            client_id: String?, conversation_id: String?, url: String?, title: String?,
            text: String?, created_at: UInt64, card: Card?
        ) {
            self.v = v
            self.generation = generation
            self.account_id = account_id
            self.device_id = device_id
            self.hasProvenanceKey = account_id != nil || device_id != nil
            self.client_id = client_id
            self.conversation_id = conversation_id
            self.url = url
            self.title = title
            self.text = text
            self.created_at = created_at
            self.card = card
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            v = try c.decode(UInt64.self, forKey: .v)
            generation = try c.decodeIfPresent(UInt64.self, forKey: .generation)
            hasProvenanceKey = c.contains(.account_id) || c.contains(.device_id)
            account_id = try c.decodeIfPresent(String.self, forKey: .account_id)
            device_id = try c.decodeIfPresent(String.self, forKey: .device_id)
            client_id = try c.decodeIfPresent(String.self, forKey: .client_id)
            conversation_id = try c.decodeIfPresent(String.self, forKey: .conversation_id)
            url = try c.decodeIfPresent(String.self, forKey: .url)
            title = try c.decodeIfPresent(String.self, forKey: .title)
            text = try c.decodeIfPresent(String.self, forKey: .text)
            created_at = try c.decode(UInt64.self, forKey: .created_at)
            card = try c.decodeIfPresent(Card.self, forKey: .card)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(v, forKey: .v)
            try c.encodeIfPresent(generation, forKey: .generation)
            try c.encodeIfPresent(account_id, forKey: .account_id)
            try c.encodeIfPresent(device_id, forKey: .device_id)
            try c.encodeIfPresent(client_id, forKey: .client_id)
            try c.encodeIfPresent(conversation_id, forKey: .conversation_id)
            try c.encodeIfPresent(url, forKey: .url)
            try c.encodeIfPresent(title, forKey: .title)
            try c.encodeIfPresent(text, forKey: .text)
            try c.encode(created_at, forKey: .created_at)
            try c.encodeIfPresent(card, forKey: .card)
        }
    }

    /// The built card's words in `record.json` (its picture is `picture.jpg`).
    private struct Card: Codable {
        var url: String
        var title: String?
        var caption: String?
        var author: String?
        var handle: String?
        var video: Bool?
        var duration_s: Int?
        var aspect: Double?

        init(_ card: MessageCard) {
            url = card.url.absoluteString
            title = card.title
            caption = card.caption
            author = card.authorName
            handle = card.handle
            video = card.isVideo ? true : nil
            duration_s = card.durationSeconds
            aspect = card.imageAspect
        }

        var card: MessageCard? {
            guard let url = URL(string: url) else { return nil }
            return MessageCard(
                url: url, title: title, caption: caption, authorName: author, handle: handle, isVideo: video ?? false,
                durationSeconds: duration_s, imageAspect: aspect
            )
        }
    }

    var json: Data {
        let f = File(
            v: Self.version, generation: generation, account_id: accountID?.uuidString, device_id: deviceID?.uuidString,
            client_id: clientID.uuidString, conversation_id: conversationID.uuidString,
            url: content.url?.absoluteString, title: content.title, text: content.text, created_at: createdAt,
            card: content.card.map(Card.init)
        )
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(f)) ?? Data()
    }

    static func parse(_ data: Data) -> HandoffRecord? {
        guard let f = try? JSONDecoder().decode(File.self, from: data), f.v == version, let generation = f.generation,
              let client = f.client_id.flatMap(ID16.init(uuidString:)), let conversation = f.conversation_id.flatMap(ID16.init(uuidString:))
        else { return nil }
        // Pre-update legacy records omit both `account_id` and `device_id` keys (`isLegacy == true`).
        // Records carrying explicit null, malformed, or partial provenance fail parsing (`nil`) so
        // they are never treated as legacy records and are discarded as malformed.
        let isLegacy = !f.hasProvenanceKey
        let account = f.account_id.flatMap(ID16.init(uuidString:))
        let device = f.device_id.flatMap(ID16.init(uuidString:))
        if !isLegacy, account == nil || device == nil { return nil }
        var content = Content(url: f.url.flatMap(URL.init(string:)), title: f.title, text: f.text)
        guard !content.isEmpty else { return nil }
        if content.url != nil { content.card = f.card?.card }
        return HandoffRecord(
            clientID: client, generation: generation, accountID: account, deviceID: device,
            conversationID: conversation, content: content, createdAt: f.created_at, isLegacy: isLegacy
        )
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
    static let bundleName = "bundle.bin"
    static let sentName = "sent.json"
    static let pictureRefName = "picture-ref.json"
    /// Written into a record its sheet cancelled when the record could be neither renamed nor
    /// removed: the import deletes it unsent (bug audit D11).
    static let cancelledName = "cancelled"
    /// Save for Later's records from shipped builds (signed out, S6.22). Not Messages' any more:
    /// the app's share-saves import (`ShareSaveInbox`, PlainShared) reads them into the reading
    /// list and deletes them, so the import here leaves them alone.
    static let savedPrefix = "saved-"
    static let tmpPrefix = ".tmp-"
    /// A `.tmp-` folder (an extension killed mid-write) is discarded after 1 hour (S6.22).
    static let tmpLifeMs: UInt64 = MessagesRules.hourMs
    /// An unsent item expires when its client id is 30 days old (protocol §14 rule 6).
    static let recordLifeMs: UInt64 = MessagesRules.submitMaxAgeMs

    public let directory: URL
    let readRecordData: @Sendable (URL) throws -> Data

    public init(files: MessagesSharedFiles) {
        self.init(directory: files.handoff)
    }

    public init(directory: URL) {
        self.directory = directory
        self.readRecordData = { url in
            switch FileRead.bytes(at: url) {
            case .present(let data): return data
            case .absent: throw CocoaError(.fileReadNoSuchFile)
            case .unreadable(let error): throw error
            }
        }
    }

    init(files: MessagesSharedFiles, readRecordData: @escaping @Sendable (URL) throws -> Data) {
        self.directory = files.handoff
        self.readRecordData = readRecordData
    }

    init(directory: URL, readRecordData: @escaping @Sendable (URL) throws -> Data) {
        self.directory = directory
        self.readRecordData = readRecordData
    }

    // MARK: Writing (extension)

    /// Publishes one record by durable rename (S3.7) from `.tmp-<uuid>/` with `record.json` and
    /// its `lock` inside, and lets it go at once: the app sends it.
    public func publish(_ record: HandoffRecord) throws {
        try open(record).release()
    }

    /// Publishes one record and keeps its lock (S6.20): the caller is the one process that may
    /// send it, until it releases the record or dies. After this returns the message will be
    /// sent exactly once, by this process or, once the lock is free, by the app.
    public func open(_ record: HandoffRecord) throws -> OpenHandoff {
        let name = record.clientID.uuidString
        // The picture is written with the record, before the folder has its name: the app never
        // sees a record whose picture is still to come.
        guard let lock = try publish(json: record.json, as: name, locked: true, picture: record.content.picture) else { throw Failure.io(EWOULDBLOCK) }
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        // The record on disk is what both processes go by: a picture that was not written (too
        // large, no room) is not part of it, so the sender neither uploads nor seals it.
        var record = record
        if record.content.picture != nil, !FileManager.default.fileExists(atPath: folder.appending(path: Self.pictureName).path) {
            record.content.picture = nil
        }
        return OpenHandoff(record: record, folder: folder, lock: lock)
    }

    /// `locked`: the lock is taken while the folder still has its temporary name, so no other
    /// process ever sees the record without its writer's lock on it (`flock` follows the file
    /// through the rename).
    @discardableResult
    private func publish(json: Data, as name: String, locked: Bool, picture: Data? = nil) throws -> Lock? {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dir = directory
        try? dir.setResourceValues(values)
        let tmp = directory.appending(path: Self.tmpPrefix + UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false)
        var lock: Lock?
        do {
            try DurableFile.write(json, to: tmp.appending(path: Self.recordName))
            // The picture is a nicety: a record goes without one that could not be written.
            if let picture, picture.count <= Self.pictureMaxBytes {
                let file = tmp.appending(path: Self.pictureName)
                // Whole or not at all.
                if (try? DurableFile.write(picture, to: file)) == nil { try? fm.removeItem(at: file) }
            }
            try DurableFile.write(Data(), to: tmp.appending(path: Self.lockName))
            if locked {
                lock = Lock(tmp.appending(path: Self.lockName))
                guard lock != nil else { throw Failure.io(EWOULDBLOCK) }
            }
            try DurableFile.sync(directory: tmp)
            guard rename(tmp.path, directory.appending(path: name).path) == 0 else { throw Failure.io(errno) }
        } catch {
            lock?.release()
            try? fm.removeItem(at: tmp)
            throw error
        }
        // Past the rename the record is in place and the app will import it: a failed sync of the
        // folder is not "not saved", which would invite a second send of the same share.
        try? DurableFile.sync(directory: directory)
        return lock
    }

    // MARK: Import (app)

    /// Imports every record whose lock can be taken (S6.21). `commit` puts one record in the
    /// outbox and returns true once that is durable; only then is the record deleted. Records with
    /// known provenance whose generation, account or device does not match are deleted unread.
    /// Legacy (no-provenance) pre-update records are NEVER imported and NEVER deleted at import;
    /// they stay on disk until normal 30-day expiry (`recordLifeMs`) removes them. Records that
    /// were successfully read and fail parsing or are over 30 days old are deleted; I/O read
    /// failures leave the folder untouched so a later readable pass can import or expire it (C5).
    /// Old `.tmp-` folders go too; Save for Later's old records are not this import's (`savedPrefix`).
    /// Returns the number imported.
    @discardableResult
    public func importAll(
        generation: UInt64, accountID: ID16, deviceID: ID16, nowMs: UInt64,
        commit: @Sendable (HandoffRecord) async -> Bool
    ) async -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var imported = 0
        for name in names.sorted() {
            let folder = directory.appending(path: name, directoryHint: .isDirectory)
            if name.hasPrefix(Self.tmpPrefix) {
                if age(of: folder, nowMs: nowMs) > Self.tmpLifeMs { try? fm.removeItem(at: folder) }
                continue
            }
            if name.hasPrefix(Self.savedPrefix) { continue }
            // The lock is held for every change inside the folder; a writer still at work, or
            // another importer, keeps it and this pass leaves the record alone.
            guard let lock = Lock(folder.appending(path: Self.lockName)) else { continue }
            defer { lock.release() }
            guard keepsAfterCancel(folder) else { continue }
            var record: HandoffRecord
            switch readRecord(in: folder, expectedName: name) {
            case .unreadable:
                continue
            case .invalid:
                try? fm.removeItem(at: folder)
                continue
            case .valid(let parsed):
                record = parsed
            }
            if Self.isExpired(record, nowMs: nowMs) {
                try? fm.removeItem(at: folder)
                continue
            }
            if record.isLegacy {
                // Legacy pre-update record without provenance: never imported and never deleted
                // at import; stays on disk until normal 30-day record expiry removes it.
                continue
            }
            guard record.generation == generation,
                  record.accountID == accountID,
                  record.deviceID == deviceID
            else {
                try? fm.removeItem(at: folder)
                continue
            }
            let picture = folder.appending(path: Self.pictureName)
            switch FileRead.stat(at: picture) {
            case .absent:
                record.content.picture = nil
            case .unreadable:
                continue
            case .present(let stat):
                guard let size = stat.size else { continue }
                if size <= Int64(Self.pictureMaxBytes) {
                    switch FileRead.bytes(at: picture) {
                    case .present(let data):
                        record.content.picture = data
                    case .absent:
                        record.content.picture = nil
                    case .unreadable:
                        continue
                    }
                }
            }
            // What the extension's own send left: its sealed bundle, the server's answer, and
            // the picture it uploaded for that bundle's card. Any unreadable sidecar (I/O or
            // decode failure) preserves the folder untouched so a later pass can import it whole.
            switch FileRead.bytes(at: folder.appending(path: Self.bundleName)) {
            case .present(let data):
                record.bundle = data
            case .absent:
                record.bundle = nil
            case .unreadable:
                continue
            }
            switch FileRead.decode(HandoffRecord.Sent.self, at: folder.appending(path: Self.sentName)) {
            case .present(let sent):
                record.sent = sent
            case .absent:
                record.sent = nil
            case .unreadable:
                continue
            }
            switch FileRead.decode(HandoffRecord.Picture.self, at: folder.appending(path: Self.pictureRefName)) {
            case .present(let pictureRef):
                record.pictureRef = pictureRef
            case .absent:
                record.pictureRef = nil
            case .unreadable:
                continue
            }
            if await commit(record) {
                try? fm.removeItem(at: folder)
                imported += 1
            }
        }
        return imported
    }

    /// Removes abandoned `.tmp-` folders, successfully read unparseable entries, and records past
    /// their 30-day expiry without importing or deleting any non-expired waiting record. I/O read
    /// failures leave the folder untouched (C5).
    public func pruneExpired(nowMs: UInt64) async {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names.sorted() {
            let folder = directory.appending(path: name, directoryHint: .isDirectory)
            if name.hasPrefix(Self.tmpPrefix) {
                if age(of: folder, nowMs: nowMs) > Self.tmpLifeMs { try? fm.removeItem(at: folder) }
                continue
            }
            if name.hasPrefix(Self.savedPrefix) { continue }
            guard let lock = Lock(folder.appending(path: Self.lockName)) else { continue }
            defer { lock.release() }
            guard keepsAfterCancel(folder) else { continue }
            let record: HandoffRecord
            switch readRecord(in: folder, expectedName: name) {
            case .unreadable:
                continue
            case .invalid:
                try? fm.removeItem(at: folder)
                continue
            case .valid(let parsed):
                record = parsed
            }
            if Self.isExpired(record, nowMs: nowMs) {
                try? fm.removeItem(at: folder)
            }
        }
    }

    /// False for a record its sheet cancelled (deleted here, never sent) and for one whose mark
    /// cannot be read (left for a later pass): only a record with no mark goes on.
    private func keepsAfterCancel(_ folder: URL) -> Bool {
        switch FileRead.stat(at: folder.appending(path: Self.cancelledName)) {
        case .absent:
            return true
        case .present:
            try? FileManager.default.removeItem(at: folder)
            return false
        case .unreadable:
            return false
        }
    }

    private enum ReadRecord {
        case valid(HandoffRecord)
        case invalid
        case unreadable
    }

    private func readRecord(in folder: URL, expectedName: String) -> ReadRecord {
        let data: Data
        do {
            data = try readRecordData(folder.appending(path: Self.recordName))
        } catch {
            // Preserve the folder on I/O read failures; only prune or reject after a successful
            // read establishes a malformed or expired record (C5).
            return .unreadable
        }
        guard let record = HandoffRecord.parse(data), record.clientID.uuidString == expectedName else {
            return .invalid
        }
        return .valid(record)
    }

    private static func isExpired(_ record: HandoffRecord, nowMs: UInt64) -> Bool {
        let (expiresAt, overflow) = record.createdAt.addingReportingOverflow(Self.recordLifeMs)
        return !overflow && nowMs >= expiresAt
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
    /// Held under a background assertion (`SharedFileLock`, 0xdead10cc): no background time, no lock.
    struct Lock: Sendable {
        let hold: SharedFileLock.Hold

        init?(_ url: URL) {
            let fd = Darwin.open(url.path, O_RDWR)
            guard fd >= 0 else { return nil }
            guard case .locked(let hold) = SharedFileLock.tryLock(fd: fd, reason: "Plain share handoff") else {
                close(fd)
                return nil
            }
            self.hold = hold
        }

        func release() {
            hold.release()
            close(hold.fd)
        }
    }
}

/// A record the Share extension published and still holds the lock of (S6.20): the one process
/// that may send it. Everything it adds to the record is published by durable rename, so the
/// app, which imports the record once the lock is free, finds each file whole or not at all.
public final class OpenHandoff: @unchecked Sendable {
    public let record: HandoffRecord
    let folder: URL
    private let guarded = NSLock()
    private var lock: HandoffStore.Lock?
    /// `discard`'s rename and removal; tests fail them.
    var moveAside: @Sendable (URL, URL) -> Bool = { rename($0.path, $1.path) == 0 }
    var remove: @Sendable (URL) -> Bool = { (try? FileManager.default.removeItem(at: $0)) != nil }

    init(record: HandoffRecord, folder: URL, lock: HandoffStore.Lock) {
        self.record = record
        self.folder = folder
        self.lock = lock
    }

    deinit { lock?.release() }

    /// Three-way read of the bundle stored by an earlier attempt whose answer never came: `.absent`
    /// only on confirmed missing-file errors; `.unreadable` on any I/O or injected fault so a retry
    /// never reseals over a bundle whose server outcome is unknown (round 6, Q6).
    func readBundleThreeWay() -> ThreeWayRead<Data> {
        FileRead.bytes(at: folder.appending(path: HandoffStore.bundleName))
    }

    /// Three-way read of the picture ref stored by an earlier seal of this record: `.absent` only
    /// on confirmed missing-file errors; `.unreadable` on any I/O, decode, or injected fault so a
    /// retry never silently drops or replaces an existing picture ref (round 6, Q6).
    func readPictureRefThreeWay() -> ThreeWayRead<HandoffRecord.Picture> {
        FileRead.decode(HandoffRecord.Picture.self, at: folder.appending(path: HandoffStore.pictureRefName))
    }

    /// The bundle stored by an earlier attempt whose answer never came: the next attempt posts
    /// these bytes again (protocol §14 "Handoff records" rule 3).
    var bundle: Data? { try? readBundleThreeWay().valueOrAbsent() }

    /// The picture an earlier seal of this record uploaded: the next seal carries the same one.
    var pictureRef: HandoffRecord.Picture? { try? readPictureRefThreeWay().valueOrAbsent() }

    /// Stores the uploaded picture's ref, durable before the bundle that carries it: a record
    /// with a bundle and this file is a card with its picture; with a bundle and without it, a
    /// card without.
    /// - Returns: false when the ref is not in the record (the card is sealed without its
    ///   picture). A ref whose file is there but could not be made durable or removed counts as
    ///   there: the import goes by the file.
    func publishPictureRef(_ picture: HandoffRecord.Picture) -> Bool {
        let file = folder.appending(path: HandoffStore.pictureRefName)
        guard let data = try? JSONEncoder().encode(picture) else { return false }
        if (try? DurableFile.publish(data, at: file)) != nil { return true }
        try? FileManager.default.removeItem(at: file)
        return FileManager.default.fileExists(atPath: file.path)
    }

    /// Stores the sealed bundle, durable before its first post.
    func publishBundle(_ data: Data) throws {
        try DurableFile.publish(data, at: folder.appending(path: HandoffStore.bundleName))
    }

    /// After an answer that proves nothing was accepted: the stored bundle goes, so whoever
    /// sends next seals afresh.
    func removeBundle() {
        unlink(folder.appending(path: HandoffStore.bundleName).path)
        try? DurableFile.sync(directory: folder)
    }

    /// The server's answer, for the app's import.
    func markSent(_ sent: HandoffRecord.Sent) {
        guard let data = try? JSONEncoder().encode(sent) else { return }
        try? DurableFile.publish(data, at: folder.appending(path: HandoffStore.sentName))
    }

    /// Lets the record go: the app imports it the next time it looks.
    public func release() {
        guarded.withLock {
            lock?.release()
            lock = nil
        }
    }

    /// Deletes the record, still under its lock: it is never sent. First it loses its name (one
    /// atomic rename to a `.tmp-` name, which no import ever reads and the app sweeps after an
    /// hour), so a process ended before the files are gone still sends nothing. When neither
    /// worked, a `cancelled` mark goes into the record, which the import honours: the extension
    /// ends when its sheet closes and frees the lock, so the lock alone would let the app send
    /// it (bug audit D11). False when the mark could not be written either: the lock is kept, so
    /// nothing sends while this process lives.
    @discardableResult
    public func discard() -> Bool {
        guarded.withLock {
            guard let held = lock else { return true }
            let parent = folder.deletingLastPathComponent()
            let gone = parent.appending(path: HandoffStore.tmpPrefix + UUID().uuidString.lowercased(), directoryHint: .isDirectory)
            var target = folder
            if moveAside(folder, gone) {
                try? DurableFile.sync(directory: parent)
                target = gone
            }
            let removed = remove(target)
            guard removed || target == gone
                || (try? DurableFile.write(Data(), to: folder.appending(path: HandoffStore.cancelledName))) != nil
            else { return false }
            held.release()
            lock = nil
            return true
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
    /// `plainTeam`: Plain Team's account on this server, left out: nothing reaches it by the share
    /// sheet (docs/research/team-friend-design.md §2.1).
    public static func all(_ snapshot: TrustSnapshot, plainTeam: String? = nil) -> [ShareTarget] {
        snapshot.conversations.compactMap { c -> ShareTarget? in
            guard c.state == .accepted else { return nil }
            let others = c.members.filter { $0.account != snapshot.accountID }.compactMap { snapshot.contact($0.account) }
            switch c.kind {
            case .dm:
                guard let peer = others.first, others.count == 1, !peer.blocked, peer.keyState != .changed else { return nil }
                if let plainTeam, peer.accountID.uuidString.lowercased() == plainTeam.lowercased() { return nil }
                let name = ShownName.of(name: peer.name, handle: peer.handle)
                return ShareTarget(
                    id: c.id, title: name, detail: "@" + peer.handle, avatar: peer.avatar ?? c.avatar, isGroup: false,
                    faces: [ShareFace(account: peer.accountID, name: name, avatar: peer.avatar)],
                    haystack: (name + " " + peer.handle).lowercased()
                )
            case .group:
                let names = others.map { ShownName.of(name: $0.name, handle: $0.handle) }
                let title = c.name ?? (names.isEmpty ? String(localized: "Group") : names.prefix(3).joined(separator: ", "))
                let faces = others.prefix(2).map { ShareFace(account: $0.accountID, name: ShownName.of(name: $0.name, handle: $0.handle), avatar: $0.avatar) }
                return ShareTarget(
                    id: c.id, title: title, detail: String(localized: "\(c.members.count) people"), avatar: c.avatar, isGroup: true, faces: Array(faces),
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
    /// do, then who has it. Names in full, as VoiceOver reads them. One line per cause.
    public static func outcome(_ result: ShareResult) -> String {
        func names(_ targets: [ShareTarget]) -> String { ListFormatter.localizedString(byJoining: targets.map(\.title)) }
        func failed(_ reason: ShareFailure) -> [ShareTarget] { result.failed.filter { $0.reason == reason }.map(\.target) }
        var lines: [String] = []
        let offline = failed(.offline)
        if !offline.isEmpty { lines.append(String(localized: "No connection. Not sent to \(names(offline)).")) }
        let waiting = failed(.waitingForAccept)
        if !waiting.isEmpty {
            lines.append(waiting.count == 1 && !waiting[0].isGroup
                ? String(localized: "\(names(waiting)) hasn't accepted your request yet.")
                : String(localized: "\(names(waiting)) haven't accepted your request yet."))
        }
        let changed = failed(.keyChanged)
        if !changed.isEmpty { lines.append(String(localized: "Plain needs to check a new key before it sends to \(names(changed)).")) }
        let other = failed(.needsPlain)
        if !other.isEmpty { lines.append(String(localized: "Couldn't send to \(names(other)) from here.")) }
        let gone = failed(.conversationGone)
        if !gone.isEmpty {
            lines.append(gone.count == 1
                ? String(localized: "Couldn't send to \(names(gone)): that chat is gone.")
                : String(localized: "Couldn't send to \(names(gone)): those chats are gone."))
        }
        let signedOut = failed(.signedOut)
        if !signedOut.isEmpty {
            lines.append(String(localized: "Couldn't send to \(names(signedOut)): Messages signed out. Open Plain to sign in."))
        }
        let banned = failed(.banned)
        if !banned.isEmpty {
            lines.append(String(localized: "Couldn't send to \(names(banned)): This account can't use Messages."))
        }
        let unsaved = failed(.notSaved)
        if !unsaved.isEmpty {
            lines.append(String(localized: "Couldn't send to \(names(unsaved)). Free up space, then try again."))
        }
        if !result.sent.isEmpty, !result.failed.isEmpty { lines.append(String(localized: "Sent to \(names(result.sent)).")) }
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
        case 0: String(localized: "Send")
        case 1 where picked[0].isGroup: String(localized: "Send to \(picked[0].title)")
        case 1: String(localized: "Send to \(picked[0].title.split(separator: " ").first.map(String.init) ?? picked[0].title)")
        default: String(localized: "Send to \(picked.count)", comment: "A count of picked people and groups")
        }
    }

    /// Send's VoiceOver label: the full names, which the short title may cut.
    public static func sendLabel(_ names: [String]) -> String? {
        switch names.count {
        case 0: nil
        case 1: String(localized: "Send to \(names[0])")
        default: String(localized: "Send separately to \(ListFormatter.localizedString(byJoining: names))")
        }
    }
}

/// Why a pick was not sent, in the words the sheet uses (docs/decisions.md, "Share sheet: one
/// outcome per pick", "Share sheet: Send sends").
public enum ShareFailure: Error, Equatable, Sendable {
    /// Signed out, or another account signed in, since the sheet opened; or the server ended
    /// the session ("Sign in again").
    case signedOut
    /// The server says the account is banned.
    case banned
    /// The conversation left the snapshot since the sheet opened: deleted, left or removed from.
    case conversationGone
    /// The record could not be written (the phone is full, most often). Nothing of it is left.
    case notSaved
    /// No answer from the server: no network, a timeout. The message may or may not be in; the
    /// record keeps the sealed bundle, and the next try posts those bytes.
    case offline
    /// The other side has not accepted the request yet: the app holds it until they do.
    case waitingForAccept
    /// Someone's key or devices changed in a way the person must see first: the app asks.
    case keyChanged
    /// Anything else the extension cannot settle by itself (the membership moved, a limit): the
    /// app's outbox can.
    case needsPlain

    /// The record is kept: Try Again sends it from the sheet, Send Later hands it to the app.
    public var keepsRecord: Bool {
        switch self {
        case .offline, .waitingForAccept, .keyChanged, .needsPlain: true
        case .signedOut, .banned, .conversationGone, .notSaved: false
        }
    }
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
    /// The picks whose record this sheet holds: only these can go with Send Later. A pick can
    /// fail with a reason that keeps a record before any record was written (the session file
    /// unreadable, `needsPlain`), and then has none (bug audit D6).
    public var kept: Set<ID16>

    /// `kept` nil: every failed pick whose reason keeps a record.
    public init(sent: [ShareTarget], failed: [Failed], kept: Set<ID16>? = nil) {
        self.sent = sent
        self.failed = failed
        self.kept = kept ?? Set(failed.filter(\.reason.keepsRecord).map(\.target.id))
    }

    /// The session ended (signed out, ended by the server, or banned): nothing was written, and
    /// the sheet reads its state again and shows it.
    public var isSignedOut: Bool {
        sent.isEmpty && !failed.isEmpty && failed.allSatisfy { $0.reason == .signedOut || $0.reason == .banned }
    }
}

/// What the Share extension does, without its views.
public struct ShareSession: Sendable {
    public enum State: Equatable, Sendable {
        /// "Open Plain and sign in to Messages to send this."
        case signedOut
        /// Signed in, but the server ended the session or banned the account: nothing is
        /// offered to send, and nothing of the session is used.
        case ended(MessagesSessionFile.Ended)
        case ready([ShareTarget])
    }

    /// The banned account's line, the Passport's words.
    public static let bannedLine = String(localized: "This account can't use Messages.")

    public let environment: MessagesSharedEnvironment
    let secrets: any SecretStore
    let transport: any MessagesTransport
    let clientHeader: String
    /// The clock: the client id's time, and which prekey window is the current one.
    let now: @Sendable () -> UInt64
    /// The records of picks that were not sent, each still under its lock: Try Again sends the
    /// same record, Send Later lets it go to the app, Cancel deletes it.
    let kept = KeptRecords()
    /// The session's end this sheet heard from the server (`ShareSender`), so it offers and
    /// asks nothing more under it even if the shared mark could not be written.
    let heard = SessionEndLatch()
    private let building = CardBuilds()
    /// Builds a shared link's card (docs/research/post-previews.md). Nil (tests, the made-up
    /// world): no site is asked, and the link goes as its address and the sharing app's title.
    let cards: CardBuilder?

    public init(environment: MessagesSharedEnvironment, secrets: any SecretStore) {
        self.init(
            environment: environment, secrets: secrets, transport: URLSessionTransport(), clientHeader: QueueRowFetch.clientHeader(),
            cards: MessagesService.wantsFixtures ? nil : CardBuilder(wholeDecodePixels: LinkFetchRules.shareExtensionWholeDecodePixels)
        )
    }

    init(
        environment: MessagesSharedEnvironment, secrets: any SecretStore, transport: any MessagesTransport, clientHeader: String = "ios/1/1",
        cards: CardBuilder? = nil, now: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    ) {
        self.environment = environment
        self.secrets = secrets
        self.transport = transport
        self.clientHeader = clientHeader
        self.cards = cards
        self.now = now
    }

    /// The content with its link's card built, once: the page's own words and picture, and what
    /// the sharing app handed over where the page gave less. The sheet calls it as soon as it
    /// has the content, so the card is usually ready by the tap on Send; `send` calls it for a
    /// content that was not prepared. Bounded by `FixedChoices.messagesShareCardWait`. Content
    /// with no link, with a card already, or with no builder comes back as it is.
    public func prepare(_ content: HandoffRecord.Content) async -> HandoffRecord.Content {
        guard let cards, content.card == nil, let url = content.url else { return content }
        let asked = content
        // One build per link: the sheet's early call and Send's share it.
        guard let built = await building.task(for: url, { await MessagesService.shareCard(asked, builder: cards) }).value else { return content }
        var content = content
        content.card = built.card
        content.picture = built.image
        return content
    }

    public func state() -> State {
        guard case .present(let session) = MessagesSessionFile.readThreeWay(environment.files.session),
              session.signedIn,
              !session.isGenerationExhausted
        else { return .signedOut }
        switch readSignOutMark(session) {
        case .present(true), .unreadable:
            return .signedOut
        case .present(false), .absent:
            break
        }
        if let ended = ended(session) { return .ended(ended) }
        guard let snapshot = environment.files.snapshot(secrets: secrets, session: session) else { return .signedOut }
        let server = FixedChoices.MessagesServer.allCases.first { $0.apiBaseURL == environment.api }
        let plainTeam = server.flatMap(FixedChoices.plainTeam(for:))?.accountID
        return .ready(ShareTargets.all(snapshot, plainTeam: plainTeam).map { target in
            var target = target
            target.session = session
            return target
        })
    }

    /// Three-way check of whether `Messages/sign-out` marks `session` as signed out locally:
    /// `.present(true)` when a sign-out mark applies (or the session token is absent), `.present(false)`
    /// when a stale mark belongs to another session/token, `.absent` when no mark exists, and
    /// `.unreadable(error)` when the mark or Keychain `.session` cannot be read.
    func readSignOutMark(_ session: MessagesSessionFile) -> ThreeWayRead<Bool> {
        switch MessagesSignOutMark.readThreeWay(environment.files.signOutMark) {
        case .absent:
            return .absent
        case .unreadable(let error):
            return .unreadable(error)
        case .present(let mark):
            switch secrets.readThreeWay(.session) {
            case .present(let raw):
                guard let id = AccountLifecycle.tokenID(of: raw) else { return .present(true) }
                return .present(mark.applies(to: session, tokenID: id))
            case .absent:
                return .present(true)
            case .unreadable(let error):
                return .unreadable(error)
            }
        }
    }

    /// Three-way check of whether `session` has ended: `.present(ended)` when confirmed ended,
    /// `.absent` when active, and `.unreadable(error)` when Keychain `.session` or `session-ended`
    /// cannot be read (so `send` never discards kept records on transient read errors).
    func readEnded(_ session: MessagesSessionFile) -> ThreeWayRead<MessagesSessionFile.Ended> {
        if let ended = session.ended { return .present(ended) }
        let token: Data
        switch secrets.readThreeWay(.session) {
        case .present(let raw):
            token = raw
        case .absent:
            return .present(.signInAgain)
        case .unreadable(let error):
            return .unreadable(error)
        }
        if let ended = heard.ended(for: session, token: token) { return .present(ended) }
        switch MessagesSessionEndMark.readThreeWay(environment.files.sessionEndMark) {
        case .present(let mark):
            return mark.applies(to: session, token: token) ? .present(mark.ended) : .absent
        case .absent:
            return .absent
        case .unreadable(let error):
            return .unreadable(error)
        }
    }

    /// Why this signed-in session cannot send: what the app wrote in the session file, no session
    /// token (the app deleted it when the server ended the session), this sheet's in-memory latch,
    /// or this extension's own mark of a refusal from the server for this very session and token
    /// (`MessagesSessionEndMark`). An unreadable mark never reads as active; an in-memory heard
    /// end still wins (checked before the mark in `readEnded`).
    func ended(_ session: MessagesSessionFile) -> MessagesSessionFile.Ended? {
        switch readEnded(session) {
        case .present(let ended): return ended
        case .absent: return nil
        case .unreadable: return .signInAgain
        }
    }

    private enum CurrentSessionCheck {
        case active(MessagesSessionFile)
        case ended(ShareFailure)
        case unreadable
        case unreadableMark(MessagesSessionFile, token: Data)
    }

    /// When `session-ended` cannot be read (and no end was latched in memory yet), asks the server
    /// whether this session has ended instead of proceeding blindly or dropping a real ban/end.
    /// If the server confirms `.banned` or `.signInAgain`, latches it in `heard` so this and every
    /// later pick stops even if the mark still cannot be written; otherwise returns `nil` so the
    /// caller stays fail-closed (`.needsPlain`) without discarding kept records.
    private func checkUnreadableMarkStatus(session: MessagesSessionFile, token: Data) async -> MessagesSessionFile.Ended? {
        let api = MessagesAPI(
            baseURL: environment.api, clientHeader: clientHeader, transport: transport,
            timeout: ShareSendChoices.requestTimeout
        )
        let ended: MessagesSessionFile.Ended?
        do {
            let status: AuthWire.Status = try await api.call("GET", "/v1/account/status", token: Base64URL.encode(token))
            ended = status.state == "banned" ? .banned : nil
        } catch {
            ended = ShareSender.ended(by: error.code)
        }
        if let ended {
            let mark = MessagesSessionEndMark(generation: session.generation, token: token, ended: ended)
            heard.set(mark)
            mark.publish(in: environment.files)
        }
        return ended
    }

    /// Sends to each pick, itself: one record per recipient, durable before anything leaves, then
    /// sealed and posted from here (`ShareSender`). Several picks are separate sends and never
    /// make a group. Each pick is sent or not, whole, and a pick that fails never stops the
    /// others. A pick whose record an earlier try kept is sent from that record, under the same id.
    public func send(_ content: HandoffRecord.Content, to targets: [ShareTarget]) async -> ShareResult {
        let store = HandoffStore(files: environment.files)
        let sender = ShareSender(
            files: environment.files, secrets: secrets,
            api: MessagesAPI(baseURL: environment.api, clientHeader: clientHeader, transport: transport, timeout: ShareSendChoices.requestTimeout),
            now: now, heard: heard
        )
        // A pick whose record an earlier try kept sends that record: nothing is built for it.
        let content = kept.holdsAll(targets.map(\.id)) ? content : await prepare(content)
        return await send(content, to: targets, open: { try store.open($0) }, deliver: { await sender.deliver($0, session: $1) })
    }

    /// `send`, with the write and the delivery a test can fail.
    func send(
        _ content: HandoffRecord.Content, to targets: [ShareTarget], open: (HandoffRecord) throws -> OpenHandoff,
        deliver: (OpenHandoff, MessagesSessionFile) async -> Result<HandoffRecord.Sent, ShareFailure>
    ) async -> ShareResult {
        // Read again right before writing (protocol §14 "Generations and invalidation").
        // The picks were made under one session; a sign-out or another account since then ends them.
        // A session the server ended or banned since sends nothing either. A transient read failure
        // on `Messages/session` or Keychain `.session` never discards kept records.
        func current() -> CurrentSessionCheck {
            let session: MessagesSessionFile
            switch MessagesSessionFile.readThreeWay(environment.files.session) {
            case .present(let file):
                session = file
            case .absent:
                return .ended(.signedOut)
            case .unreadable:
                return .unreadable
            }
            guard session.signedIn, session.accountID != nil, session.deviceID != nil else {
                return .ended(.signedOut)
            }
            if session.isGenerationExhausted {
                switch readSignOutMark(session) {
                case .present(true):
                    return .ended(.signedOut)
                case .present(false), .absent, .unreadable:
                    return .unreadable
                }
            }
            let token: Data
            switch secrets.readThreeWay(.session) {
            case .present(let raw):
                token = raw
            case .absent:
                return .ended(.signedOut)
            case .unreadable:
                return .unreadable
            }
            switch MessagesSignOutMark.readThreeWay(environment.files.signOutMark) {
            case .present(let mark):
                guard let id = AccountLifecycle.tokenID(of: token) else {
                    return .ended(.signedOut)
                }
                if mark.applies(to: session, tokenID: id) {
                    return .ended(.signedOut)
                }
            case .absent:
                break
            case .unreadable:
                return .unreadable
            }
            if let ended = session.ended {
                return .ended(ended == .banned ? .banned : .signedOut)
            }
            if let ended = heard.ended(for: session, token: token) {
                return .ended(ended == .banned ? .banned : .signedOut)
            }
            switch MessagesSessionEndMark.readThreeWay(environment.files.sessionEndMark) {
            case .present(let mark):
                if mark.applies(to: session, token: token) {
                    return .ended(mark.ended == .banned ? .banned : .signedOut)
                }
            case .absent:
                break
            case .unreadable:
                return targets.allSatisfy({ $0.session == session })
                    ? .unreadableMark(session, token: token)
                    : .ended(.signedOut)
            }
            return targets.allSatisfy({ $0.session == session }) ? .active(session) : .ended(.signedOut)
        }
        let session: MessagesSessionFile
        switch current() {
        case .active(let active):
            session = active
        case .ended(let reason):
            kept.discardAll()
            return ShareResult(sent: [], failed: targets.map { .init(target: $0, reason: reason) })
        case .unreadable:
            return ShareResult(sent: [], failed: targets.map { .init(target: $0, reason: .needsPlain) }, kept: Set(targets.map(\.id).filter(kept.holds)))
        case .unreadableMark(let candidate, let token):
            let ended = await checkUnreadableMarkStatus(session: candidate, token: token)
            if let ended {
                let reason: ShareFailure = ended == .banned ? .banned : .signedOut
                kept.discardAll()
                return ShareResult(sent: [], failed: targets.map { .init(target: $0, reason: reason) })
            }
            return ShareResult(sent: [], failed: targets.map { .init(target: $0, reason: .needsPlain) }, kept: Set(targets.map(\.id).filter(kept.holds)))
        }
        // A conversation that left the snapshot since the sheet opened is gone. Only a snapshot
        // well under its size limit is complete (a full one leaves the oldest conversations out,
        // protocol §14), and an unreadable one decides nothing here: the send checks it again.
        let size = (try? FileManager.default.attributesOfItem(atPath: environment.files.trustSnapshot.path)[.size] as? Int) ?? Int.max
        let listed = size < Self.completeSnapshotBytes
            ? environment.files.snapshot(secrets: secrets, session: session).map { Set($0.conversations.map(\.id)) } : nil
        let now = now()
        var result = ShareResult(sent: [], failed: [], kept: [])
        for target in targets {
            // A sign-out between two sends: the picks not yet sent are not sent.
            if !result.sent.isEmpty || !result.failed.isEmpty {
                switch current() {
                case .active:
                    break
                case .ended(let reason):
                    kept.take(target.id)?.discard()
                    result.failed.append(.init(target: target, reason: reason))
                    continue
                case .unreadable:
                    result.failed.append(.init(target: target, reason: .needsPlain))
                    continue
                case .unreadableMark(let candidate, let token):
                    let ended = await checkUnreadableMarkStatus(session: candidate, token: token)
                    if let ended {
                        let reason: ShareFailure = ended == .banned ? .banned : .signedOut
                        kept.take(target.id)?.discard()
                        result.failed.append(.init(target: target, reason: reason))
                    } else {
                        result.failed.append(.init(target: target, reason: .needsPlain))
                    }
                    continue
                }
            }
            if let listed, !listed.contains(target.id) {
                kept.take(target.id)?.discard()
                result.failed.append(.init(target: target, reason: .conversationGone))
                continue
            }
            // The record an earlier try kept (same content: the sheet holds it while it offers
            // Try Again), or a new one, durable before anything leaves.
            let record: OpenHandoff
            if let earlier = kept.take(target.id) {
                record = earlier
            } else {
                do {
                    record = try open(HandoffRecord(
                        clientID: Identifiers.makeClientID(nowMs: now), generation: session.generation,
                        accountID: session.accountID, deviceID: session.deviceID,
                        conversationID: target.id, content: content, createdAt: now
                    ))
                } catch {
                    result.failed.append(.init(target: target, reason: .notSaved))
                    continue
                }
            }
            switch await deliver(record, session) {
            case .success(let sent):
                // The answer goes into the record, and the record to the app: its history shows
                // the message as sent without asking the server again.
                record.markSent(sent)
                record.release()
                result.sent.append(target)
            case .failure(let reason):
                if reason.keepsRecord { kept.keep(record, for: target.id) } else { record.discard() }
                result.failed.append(.init(target: target, reason: reason))
            }
        }
        if !result.sent.isEmpty { DarwinNotification.post(environment.handoffNotification) }
        result.kept = Set(targets.map(\.id).filter(kept.holds))
        return result
    }

    /// "Send Later from Plain": the kept records go to the app's outbox, which sends them when
    /// Plain next runs (a record with a stored bundle as those exact bytes). Returns how many
    /// went: 0, nothing was saved, and the sheet must not say it was.
    @discardableResult
    public func sendLater() -> Int {
        let handed = kept.releaseAll()
        guard handed > 0 else { return 0 }
        DarwinNotification.post(environment.handoffNotification)
        return handed
    }

    /// Cancel after a failed send: what was not sent is not sent later either.
    public func discardKept() { kept.discardAll() }

    /// Below this a snapshot left nothing out: leaving out drops a tenth of the conversations at a
    /// time, so a file that had to drop any is within about a tenth of the limit.
    static let completeSnapshotBytes = MessagesRules.snapshotMaxBytes * 8 / 10
}

/// One card build per shared link, for the life of one Share sheet.
final class CardBuilds: @unchecked Sendable {
    typealias Built = (card: MessageCard, image: Data?)?
    private let lock = NSLock()
    private var url: URL?
    private var task: Task<Built, Never>?

    func task(for url: URL, _ build: @escaping @Sendable () async -> Built) -> Task<Built, Never> {
        lock.withLock {
            if self.url == url, let task { return task }
            let made = Task(priority: .userInitiated) { await build() }
            self.url = url
            task = made
            return made
        }
    }
}

/// The records of picks that were not sent, by conversation, each under its lock. If the
/// extension dies holding them, the kernel frees the locks and the app sends them: a tap on Send
/// is never lost without a word.
final class KeptRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [ID16: OpenHandoff] = [:]

    func keep(_ record: OpenHandoff, for conversation: ID16) { lock.withLock { records[conversation] = record } }
    func take(_ conversation: ID16) -> OpenHandoff? { lock.withLock { records.removeValue(forKey: conversation) } }
    func holds(_ conversation: ID16) -> Bool { lock.withLock { records[conversation] != nil } }
    func holdsAll(_ conversations: [ID16]) -> Bool { lock.withLock { !conversations.isEmpty && conversations.allSatisfy { records[$0] != nil } } }

    private func takeAll() -> [OpenHandoff] {
        lock.withLock {
            defer { records = [:] }
            return Array(records.values)
        }
    }

    @discardableResult
    func releaseAll() -> Int {
        let all = takeAll()
        all.forEach { $0.release() }
        return all.count
    }

    /// Deletes every kept record. One that could be neither removed nor marked stays held, so
    /// its lock is never let go while this process lives (an `OpenHandoff` let go frees it).
    /// False when any stayed.
    @discardableResult
    func discardAll() -> Bool {
        let stuck = takeAll().filter { !$0.discard() }
        lock.withLock { for record in stuck { records[record.record.conversationID] = record } }
        return stuck.isEmpty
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
    ///
    /// `sealed`: the bundle the extension stored before it posted it; the outbox posts those
    /// bytes, never a fresh seal, until the server's answer is known. `sent`: that answer, when
    /// the extension had it.
    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?
    ) async -> Bool

    /// The same, for a record whose bundle may carry the card's picture. With `sealed`, the
    /// bundle says what the card is: `picture` is the picture the extension uploaded for it
    /// (this device's bubble shows it from `message.cardImage`, and nothing is uploaded again);
    /// nil means the sealed card has no picture, and the bubble shows none either. Without
    /// `sealed` nothing was sealed and the outbox uploads `message.cardImage` itself.
    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?, picture: HandoffRecord.Picture?
    ) async -> Bool
}

extension HandoffOutbox {
    /// An outbox that keeps no pictures of its own (the fixtures' stand-in, tests).
    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?, picture: HandoffRecord.Picture?
    ) async -> Bool {
        await enqueueHandoff(
            clientID: clientID, message: message, conversationID: conversationID, createdAt: createdAt,
            generation: generation, accountID: accountID, deviceID: deviceID, sealed: sealed, sent: sent
        )
    }

    /// A record the extension never sealed.
    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?
    ) async -> Bool {
        await enqueueHandoff(
            clientID: clientID, message: message, conversationID: conversationID, createdAt: createdAt,
            generation: generation, accountID: accountID, deviceID: deviceID, sealed: nil, sent: nil
        )
    }
}

/// The stand-in for a backend with no outbox (the design fixtures): `MessagesService.send`, which
/// makes its own id. The engine is the real one (`MessagesEngine.enqueueHandoff`).
struct ServiceHandoffOutbox: HandoffOutbox {
    let service: MessagesService

    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?
    ) async -> Bool {
        await MainActor.run {
            guard let accountID, let deviceID, !deviceID.isEmpty,
                  service.account.account?.id == accountID
            else { return false }
            // A conversation this device does not list (yet): keep the record.
            guard service.conversations.contains(where: { $0.id == conversationID }) else { return false }
            // The extension saw it accepted: it is sent, and a second send would be a duplicate.
            if sent != nil { return true }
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
        environment: MessagesSharedEnvironment, outbox: (any HandoffOutbox)? = nil, cards: CardBuilder? = nil,
        nowMs: UInt64? = nil
    ) async -> Int {
        await importHandoff(
            environment: environment, outbox: outbox, cards: cards, nowMs: nowMs,
            store: HandoffStore(files: environment.files)
        )
    }

    @discardableResult
    func importHandoff(
        environment: MessagesSharedEnvironment, outbox: (any HandoffOutbox)? = nil, cards: CardBuilder? = nil,
        nowMs: UInt64? = nil, store: HandoffStore
    ) async -> Int {
        let now = nowMs ?? UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        guard case .ready = account else {
            await store.pruneExpired(nowMs: now)
            return 0
        }
        let session: MessagesSessionFile
        switch MessagesSessionFile.readThreeWay(environment.files.session) {
        case .present(let file) where file.signedIn:
            if file.isGenerationExhausted { return 0 }
            session = file
        case .present, .absent:
            await store.pruneExpired(nowMs: now)
            return 0
        case .unreadable:
            return 0
        }
        switch MessagesSignOutMark.readThreeWay(environment.files.signOutMark) {
        case .absent:
            break
        case .unreadable:
            return 0
        case .present(let mark):
            if mark.generation == session.generation || mark.generation == 0 {
                return 0
            }
        }
        guard let accountID = session.accountID, let deviceID = session.deviceID else {
            await store.pruneExpired(nowMs: now)
            return 0
        }
        // The engine imports under the record's own id, durably; the fixtures have no outbox.
        let outbox: any HandoffOutbox = outbox ?? (backend as? any HandoffOutbox) ?? ServiceHandoffOutbox(service: self)
        // The made-up world (`-PlainMessagesFixtures`, UI tests) asks no site: a shared link goes
        // with what the sharing app gave.
        let builder = cards ?? (Self.wantsFixtures ? nil : CardBuilder())
        return await store.importAll(
            generation: session.generation, accountID: accountID, deviceID: deviceID,
            nowMs: now
        ) { record in await Self.enqueue(record, into: outbox, builder: builder) }
    }

    /// One record into the outbox, as the message its sender meant. A record the extension
    /// sealed a bundle for goes exactly as that bundle: the card in the record is the sealed
    /// one, its picture only if the extension uploaded it (`pictureRef`), and nothing is built
    /// or changed here, so this device's bubble and the bytes that reach people never differ.
    /// A record with no bundle and no card (a share made with no network, a build that did not
    /// end in time, an older record) gets its card built here, on the sender's phone, as a
    /// pasted link's is; the outbox seals it once.
    nonisolated static func enqueue(_ record: HandoffRecord, into outbox: any HandoffOutbox, builder: CardBuilder?) async -> Bool {
        guard !record.isLegacy,
              let accountID = record.accountID?.uuidString,
              let deviceID = record.deviceID?.uuidString
        else { return false }
        var content = record.content
        if record.bundle == nil, content.card == nil, let shared = await shareCard(content, builder: builder) {
            content.card = shared.card
            content.picture = shared.image
        }
        return await outbox.enqueueHandoff(
            clientID: record.clientID.uuidString, message: content.message,
            conversationID: record.conversationID.uuidString, createdAt: Date(timeIntervalSince1970: Double(record.createdAt) / 1000),
            generation: record.generation, accountID: accountID, deviceID: deviceID,
            sealed: record.bundle, sent: record.sent, picture: record.bundle == nil ? nil : record.pictureRef
        )
    }

    /// A shared link's card and its picture. An https address Plain may fetch is read within
    /// `FixedChoices.messagesShareCardWait`; any other keeps the sharing app's title only (the
    /// engine sends a link that is not https as text).
    nonisolated static func shareCard(
        _ content: HandoffRecord.Content, builder: CardBuilder?, within seconds: Double = FixedChoices.messagesShareCardWait
    ) async -> (card: MessageCard, image: Data?)? {
        guard let url = content.url else { return nil }
        let picture = content.picture.flatMap { data in
            CardBuilder.thumbnail(data, wholeDecodePixels: builder?.wholeDecodePixels ?? LinkFetchRules.shareExtensionWholeDecodePixels)
                .map { (jpeg: $0.0, aspect: $0.1) }
        }
        var post = PostCard(url: url, platform: SocialLink(url)?.platform)
        if let builder, url.scheme?.lowercased() == "https", LinkFetchRules.isAllowed(url) {
            post = await builder.build(url, within: seconds).card
        }
        post = post.filled(title: content.title, picture: picture)
        return (MessageCard(post), post.imageData)
    }
}
