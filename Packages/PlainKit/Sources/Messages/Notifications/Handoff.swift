import BrowserCore
import Foundation
import MessagesCore

/// What the Share extension leaves in the App Group for the app's outbox (docs/messages-storage.md
/// S6.20 to S6.22, protocol §14). The extension writes the record durably before anything else,
/// then seals and posts it itself: the sealed bundle goes into the record before its first post
/// (`bundle.bin`), the server's answer after it (`sent.json`).
///
/// The app imports the record either way and deletes it: with the answer the message is sent from
/// the start, with only the bundle the outbox posts those bytes again, and with neither the app
/// seals it afresh under the record's client id.
public struct HandoffRecord: Equatable, Sendable {
    public static let version: UInt64 = 1

    public struct Content: Equatable, Sendable {
        public var url: URL?
        /// As the sharing app gave it.
        public var title: String?
        public var text: String?
        /// The link's preview picture from the sharing app, already a card picture
        /// (`CardBuilder.thumbnail`). Kept beside the record as `picture.jpg`, never in its JSON.
        public var picture: Data?
        /// The link's card as built for this share (`ShareSession.prepare`): whoever sends the
        /// record sends this card and no other. Nil: the link goes as its address and the sharing
        /// app's title, unless the app builds a card at import (only for a record nothing was
        /// sealed for).
        public var card: MessageCard?

        public init(url: URL?, title: String? = nil, text: String?, picture: Data? = nil, card: MessageCard? = nil) {
            self.url = url
            self.title = title
            self.text = text
            self.picture = picture
            self.card = card
        }

        public var isEmpty: Bool { url == nil && (text ?? "").isEmpty }

        /// The message this content is. The extension seals it and the app stores it from this one
        /// place, so both hold the same words.
        public var message: OutgoingMessage {
            guard let url else { return OutgoingMessage(text: text ?? "") }
            guard var card else { return OutgoingMessage(text: text ?? "", card: MessageCard(url: url, title: title)) }
            // No picture came with the record: no room for one.
            if picture == nil { card.imageAspect = nil }
            return OutgoingMessage(text: text ?? "", card: card, cardImage: card.imageAspect == nil ? nil : picture)
        }
    }

    /// The message's client id (a UUIDv7): the outbox sends with it, so the message goes once.
    public var clientID: ID16
    /// `Messages/session`'s generation when the record was written: only records of the current one
    /// are imported.
    public var generation: UInt64
    /// The account and device in `Messages/session` when the record was written. Nil in a legacy
    /// record (`isLegacy`), which is never imported and stays on disk until its 30-day expiry.
    public var accountID: ID16?
    public var deviceID: ID16?
    /// True only when the JSON omitted both `account_id` and `device_id`, not for null, malformed
    /// or partial ones.
    public var isLegacy: Bool
    public var conversationID: ID16
    public var content: Content
    public var createdAt: UInt64
    /// `bundle.bin`: the sealed bundle the extension stored before it posted it.
    public var bundle: Data?
    /// `sent.json`: the server's answer to the extension's post.
    public var sent: Sent?
    /// `picture-ref.json`: the uploaded card picture. With a bundle: present exactly when that
    /// bundle's card carries the picture.
    public var pictureRef: Picture?

    /// A card picture the extension uploaded: what the attachment ref in the sealed body says, in
    /// the clear, so the app can show the picture without opening the bundle or uploading again.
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

    /// The message's place in the conversation, and when it was accepted.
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
        // Null, malformed or partial provenance fails parsing, so such a record is discarded as
        // malformed and never treated as a legacy one.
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

public struct HandoffStore: Sendable {
    public enum Failure: Error { case io(Int32), sessionChanged }

    static let recordName = "record.json"
    static let pictureName = "picture.jpg"
    static let pictureMaxBytes = 2 * 1024 * 1024
    static let lockName = "lock"
    static let bundleName = "bundle.bin"
    static let sentName = "sent.json"
    static let pictureRefName = "picture-ref.json"
    /// Written into a record its sheet cancelled when the record could be neither renamed nor
    /// removed: the import deletes it unsent.
    static let cancelledName = "cancelled"
    /// Save for Later's records from older builds: `ShareSaveInbox` (PlainShared) reads them into
    /// the reading list and deletes them, so the import here leaves them alone.
    static let savedPrefix = "saved-"
    static let tmpPrefix = ".tmp-"
    /// A `.tmp-` folder (an extension killed mid-write) is discarded after 1 hour.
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

    /// Publishes one record by durable rename and lets it go at once: the app sends it.
    public func publish(_ record: HandoffRecord) throws {
        try open(record).release()
    }

    /// Publishes one record and keeps its lock: the caller is the one process that may send it,
    /// until it releases the record or dies. After this returns the message is sent exactly once,
    /// by this process or by the app.
    public func open(_ record: HandoffRecord) throws -> OpenHandoff {
        let name = record.clientID.uuidString
        // The picture is written before the folder has its name: the app never sees a record whose
        // picture is still to come.
        guard let lock = try publish(json: record.json, as: name, locked: true, picture: record.content.picture) else { throw Failure.io(EWOULDBLOCK) }
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        // The record on disk is what both processes go by: a picture that was not written is not
        // part of it, so the sender neither uploads nor seals it.
        var record = record
        if record.content.picture != nil, !FileManager.default.fileExists(atPath: folder.appending(path: Self.pictureName).path) {
            record.content.picture = nil
        }
        return OpenHandoff(record: record, folder: folder, lock: lock)
    }

    /// `locked`: the lock is taken while the folder still has its temporary name, so no other
    /// process ever sees the record without its writer's lock (`flock` follows the file through the
    /// rename).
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
            // A record goes without a picture that could not be written.
            if let picture, picture.count <= Self.pictureMaxBytes {
                let file = tmp.appending(path: Self.pictureName)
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
        // Past the rename the app will import the record: a failed sync of the folder is not "not
        // saved", which would invite a second send of the same share.
        try? DurableFile.sync(directory: directory)
        return lock
    }

    // MARK: Import (app)

    /// Imports every record whose lock can be taken. `commit` puts one record in the outbox and
    /// returns true once that is durable; only then is the record deleted. Records of another
    /// generation, account or device are deleted unread. Legacy records are never imported, and
    /// stay until their 30-day expiry. Malformed and expired records are deleted; a record that
    /// cannot be read now is left untouched for a later pass. Returns the number imported.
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
            // Held for every change inside the folder. A writer still at work, or another importer,
            // keeps it.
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
                // Legacy: left until its expiry.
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
            // What the extension's own send left. Any unreadable sidecar leaves the folder
            // untouched, so a later pass can import it whole.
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

    /// Removes abandoned `.tmp-` folders, malformed entries and expired records, and nothing that
    /// still waits. A read failure leaves the folder untouched.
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

    /// False for a cancelled record (deleted here, never sent) and for one whose mark cannot be
    /// read (left for a later pass).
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
            // Only a successful read may call a record malformed or expired.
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

    public var waitingCount: Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { !$0.hasPrefix(Self.tmpPrefix) && !$0.hasPrefix(Self.savedPrefix) }.count
    }

    private func age(of folder: URL, nowMs: UInt64) -> UInt64 {
        let made = (try? FileManager.default.attributesOfItem(atPath: folder.path)[.modificationDate] as? Date) ?? Date()
        let madeMs = UInt64(max(0, made.timeIntervalSince1970 * 1000))
        return nowMs > madeMs ? nowMs - madeMs : 0
    }

    /// An exclusive `flock`, taken without waiting; the kernel releases it when the holder dies.
    /// Held under a background assertion (`SharedFileLock`): no background time, no lock.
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

/// A record the Share extension published and still holds the lock of: the one process that may
/// send it. Everything it adds is published by durable rename, so the app finds each file whole or
/// not at all.
public final class OpenHandoff: @unchecked Sendable {
    public let record: HandoffRecord
    let folder: URL
    private let guarded = NSLock()
    private var lock: HandoffStore.Lock?
    /// Tests fail them.
    var moveAside: @Sendable (URL, URL) -> Bool = { rename($0.path, $1.path) == 0 }
    var remove: @Sendable (URL) -> Bool = { (try? FileManager.default.removeItem(at: $0)) != nil }

    init(record: HandoffRecord, folder: URL, lock: HandoffStore.Lock) {
        self.record = record
        self.folder = folder
        self.lock = lock
    }

    deinit { lock?.release() }

    /// The bundle an earlier attempt stored, whose answer never came. `.unreadable` on any I/O
    /// fault, so a retry never reseals over a bundle whose server outcome is unknown.
    func readBundleThreeWay() -> ThreeWayRead<Data> {
        FileRead.bytes(at: folder.appending(path: HandoffStore.bundleName))
    }

    /// The picture ref an earlier seal stored. `.unreadable` on any fault, so a retry never drops
    /// or replaces an existing ref.
    func readPictureRefThreeWay() -> ThreeWayRead<HandoffRecord.Picture> {
        FileRead.decode(HandoffRecord.Picture.self, at: folder.appending(path: HandoffStore.pictureRefName))
    }

    /// The next attempt posts these bytes again (protocol §14 "Handoff records" rule 3).
    var bundle: Data? { try? readBundleThreeWay().valueOrAbsent() }

    /// The next seal carries the same picture.
    var pictureRef: HandoffRecord.Picture? { try? readPictureRefThreeWay().valueOrAbsent() }

    /// Stores the uploaded picture's ref, durable before the bundle that carries it: a record with
    /// a bundle and no ref is a card without its picture.
    /// - Returns: false when the ref is not in the record (the card is then sealed without its
    ///   picture). A ref whose file is there but could not be made durable or removed counts as
    ///   there: the import goes by the file.
    func publishPictureRef(_ picture: HandoffRecord.Picture) -> Bool {
        let file = folder.appending(path: HandoffStore.pictureRefName)
        guard let data = try? JSONEncoder().encode(picture) else { return false }
        if (try? DurableFile.publish(data, at: file)) != nil { return true }
        try? FileManager.default.removeItem(at: file)
        return FileManager.default.fileExists(atPath: file.path)
    }

    /// Durable before the bundle's first post.
    func publishBundle(_ data: Data) throws {
        try DurableFile.publish(data, at: folder.appending(path: HandoffStore.bundleName))
    }

    /// After an answer that proves nothing was accepted: whoever sends next seals afresh.
    func removeBundle() {
        unlink(folder.appending(path: HandoffStore.bundleName).path)
        try? DurableFile.sync(directory: folder)
    }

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

    /// Deletes the record, still under its lock: it is never sent. One atomic rename to a `.tmp-`
    /// name comes first, so a process ended before the files are gone still sends nothing. When
    /// neither works, a `cancelled` mark goes into the record, which the import honours: the lock
    /// is freed when the extension ends, so the lock alone would let the app send it. False when
    /// the mark could not be written either: the lock is kept, so nothing sends while this process
    /// lives.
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
    public let id: ID16
    public var title: String
    /// A DM: "@handle". A group: "4 people".
    public var detail: String
    public var avatar: String?
    public var isGroup: Bool
    /// The people its picture is made of when it has no photo: a DM's other person, a group's first
    /// two others.
    public var faces: [ShareFace]
    /// What the search field matches, lowercased.
    var haystack: String
    /// `ShareSession.send` refuses a target of another session: a pick made for one account is
    /// never sent by the next one to sign in.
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

/// A photo (an App Group avatar file), or an initial on the wash the account id gives, the same as
/// in Messages.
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
    public static let recentsLimit = 12

    /// Accepted conversations whose people this device trusts, in the snapshot's order (most
    /// recently active first). Fail closed (protocol §14): a DM whose contact is missing, blocked
    /// or `changed` is left out. So is `plainTeam`, Plain Team's account on this server: nothing
    /// reaches it by the share sheet.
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

    /// What the sheet says after a send that did not go to every pick, one line per cause.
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

    /// "Send to Ana", "Send to 2". A person by their first name; a group by its whole name, since
    /// its first word alone names something else.
    public static func sendTitle(_ picked: [ShareTarget]) -> String {
        sendTitle(names: picked.map { ($0.title, $0.isGroup) })
    }

    /// The same for any picker (Send in Plain's grid).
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

/// Why a pick was not sent.
public enum ShareFailure: Error, Equatable, Sendable {
    /// Signed out or another account signed in since the sheet opened, or the server ended the
    /// session.
    case signedOut
    case banned
    /// The conversation left the snapshot since the sheet opened.
    case conversationGone
    /// The record could not be written (most often a full phone). Nothing of it is left.
    case notSaved
    /// No answer from the server: the message may or may not be in. The record keeps the sealed
    /// bundle, and the next try posts those bytes.
    case offline
    /// The other side has not accepted the request yet: the app holds it until they do.
    case waitingForAccept
    /// Someone's key or devices changed in a way the person must see first.
    case keyChanged
    /// Anything else the extension cannot settle by itself: the app's outbox can.
    case needsPlain

    /// Try Again sends the kept record from the sheet, Send Later hands it to the app.
    public var keepsRecord: Bool {
        switch self {
        case .offline, .waitingForAccept, .keyChanged, .needsPlain: true
        case .signedOut, .banned, .conversationGone, .notSaved: false
        }
    }
}

/// Each pick is sent or not, whole; one that failed never holds back the others.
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
    /// The picks whose record this sheet holds: only these can go with Send Later. A pick can fail
    /// before any record was written, with a reason that would keep one.
    public var kept: Set<ID16>

    public init(sent: [ShareTarget], failed: [Failed], kept: Set<ID16>? = nil) {
        self.sent = sent
        self.failed = failed
        self.kept = kept ?? Set(failed.filter(\.reason.keepsRecord).map(\.target.id))
    }

    /// The session ended: nothing was written, and the sheet reads its state again.
    public var isSignedOut: Bool {
        sent.isEmpty && !failed.isEmpty && failed.allSatisfy { $0.reason == .signedOut || $0.reason == .banned }
    }
}

public struct ShareSession: Sendable {
    public enum State: Equatable, Sendable {
        /// "Open Plain and sign in to Messages to send this."
        case signedOut
        /// Signed in, but the server ended the session or banned the account: nothing is offered to
        /// send.
        case ended(MessagesSessionFile.Ended)
        case ready([ShareTarget])
    }

    public static let bannedLine = String(localized: "This account can't use Messages.")

    public let environment: MessagesSharedEnvironment
    let secrets: any SecretStore
    let transport: any MessagesTransport
    let clientHeader: String
    /// The clock: the client id's time, and which prekey window is the current one.
    let now: @Sendable () -> UInt64
    /// The records of picks that were not sent, each still under its lock.
    let kept = KeptRecords()
    /// The session's end this sheet heard from the server, so it asks nothing more under it even if
    /// the shared mark could not be written.
    let heard = SessionEndLatch()
    private let building = CardBuilds()
    /// Nil: no site is asked, and the link goes as its address and the sharing app's title.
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

    /// The content with its link's card built, once, within `FixedChoices.messagesShareCardWait`:
    /// the page's own words and picture, and what the sharing app handed over where the page gave
    /// less. The sheet calls it early, so the card is usually ready by the tap on Send.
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

    /// Whether `Messages/sign-out` marks `session` as signed out: `.present(true)` when the mark
    /// applies or the session token is absent, `.present(false)` for a stale mark of another
    /// session or token, `.unreadable` when the mark or the token cannot be read.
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

    /// Whether `session` has ended; `.absent` when active. `.unreadable` when the token or
    /// `session-ended` cannot be read, so `send` never discards kept records on a transient read
    /// error.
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

    /// Why this signed-in session cannot send: the app's word in the session file, no session
    /// token, this sheet's latch, or the extension's own mark for this very session and token. An
    /// unreadable mark never reads as active.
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

    /// When `session-ended` cannot be read, asks the server whether this session has ended. A
    /// confirmed end is latched in `heard`, so this and every later pick stops; nil otherwise, and
    /// the caller stays fail-closed (`.needsPlain`) without discarding kept records.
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

    /// Sends to each pick: one record per recipient, durable before anything leaves, then sealed
    /// and posted from here (`ShareSender`). Several picks are separate sends, never a group. A
    /// pick whose record an earlier try kept is sent from that record, under the same id.
    public func send(_ content: HandoffRecord.Content, to targets: [ShareTarget]) async -> ShareResult {
        let store = HandoffStore(files: environment.files)
        let sender = ShareSender(
            files: environment.files, secrets: secrets,
            api: MessagesAPI(baseURL: environment.api, clientHeader: clientHeader, transport: transport, timeout: ShareSendChoices.requestTimeout),
            now: now, heard: heard
        )
        let content = kept.holdsAll(targets.map(\.id)) ? content : await prepare(content)
        return await send(content, to: targets, open: { try store.open($0) }, deliver: { await sender.deliver($0, session: $1) })
    }

    /// `send`, with the write and the delivery a test can fail.
    func send(
        _ content: HandoffRecord.Content, to targets: [ShareTarget], open: (HandoffRecord) throws -> OpenHandoff,
        deliver: (OpenHandoff, MessagesSessionFile) async -> Result<HandoffRecord.Sent, ShareFailure>
    ) async -> ShareResult {
        // Read again right before writing (protocol §14 "Generations and invalidation"): a
        // sign-out, another account, an ended session or a ban since the picks were made sends
        // nothing. A transient read failure never discards kept records.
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
        // A conversation no longer in the snapshot is gone, but only a snapshot well under its size
        // limit is complete (a full one leaves the oldest out), and an unreadable one decides
        // nothing here: the send checks it again.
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
            // The record an earlier try kept, or a new one, durable before anything leaves.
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
                // The app's history then shows the message as sent without asking the server again.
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

    /// Hands the kept records to the app's outbox, which sends them when Plain next runs. Returns
    /// how many went: 0, nothing was saved, and the sheet must not say it was.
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

/// The records of picks that were not sent, by conversation, each under its lock. If the extension
/// dies holding them, the kernel frees the locks and the app sends them.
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

    /// Deletes every kept record. One that could be neither removed nor marked stays held, so its
    /// lock is never let go while this process lives (an `OpenHandoff` let go frees it). False when
    /// any stayed.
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

/// The app's outbox, as the importer needs it. The engine implements it.
public protocol HandoffOutbox: Sendable {
    /// Puts the record's message in the outbox under the record's own client id. True once it is
    /// durable there, or when a message or replay record with that id already exists. False keeps
    /// the record for the next pass.
    ///
    /// `sealed`: the bundle the extension stored before it posted it; the outbox posts those bytes,
    /// never a fresh seal, until the server's answer is known. `sent`: that answer, when the
    /// extension had it.
    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?
    ) async -> Bool

    /// With `sealed`, `picture` is the one the extension uploaded for it (nothing is uploaded
    /// again); nil means the sealed card has none, and the bubble shows none either. Without
    /// `sealed` the outbox uploads `message.cardImage` itself.
    func enqueueHandoff(
        clientID: String, message: OutgoingMessage, conversationID: String, createdAt: Date,
        generation: UInt64, accountID: String?, deviceID: String?,
        sealed: Data?, sent: HandoffRecord.Sent?, picture: HandoffRecord.Picture?
    ) async -> Bool
}

extension HandoffOutbox {
    /// An outbox that keeps no pictures of its own.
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

/// The stand-in for a backend with no outbox (the design fixtures).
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
            guard service.conversations.contains(where: { $0.id == conversationID }) else { return false }
            // The server has it: a second send would be a duplicate.
            if sent != nil { return true }
            service.send(message, in: conversationID)
            return true
        }
    }
}

extension MessagesService {
    /// Imports the Share extension's records into the outbox. Call at launch once Messages is
    /// ready, at each foreground, and on `handoffNotification`.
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
        let outbox: any HandoffOutbox = outbox ?? (backend as? any HandoffOutbox) ?? ServiceHandoffOutbox(service: self)
        // The fixtures ask no site: a shared link goes with what the sharing app gave.
        let builder = cards ?? (Self.wantsFixtures ? nil : CardBuilder())
        return await store.importAll(
            generation: session.generation, accountID: accountID, deviceID: deviceID,
            nowMs: now
        ) { record in await Self.enqueue(record, into: outbox, builder: builder) }
    }

    /// A record the extension sealed a bundle for goes exactly as that bundle, and nothing is built
    /// or changed here, so this device's bubble and the bytes that reach people never differ. A
    /// record with no bundle and no card gets its card built here; the outbox seals it once.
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

    /// A shared link's card and its picture, within `FixedChoices.messagesShareCardWait`. A link
    /// Plain may not fetch keeps the sharing app's title only.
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
