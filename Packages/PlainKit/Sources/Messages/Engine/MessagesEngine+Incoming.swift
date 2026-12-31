import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

/// The sealed object of an attachment row, as its ref states it.
struct SealedObject: Sendable {
    let row: Int64
    let serverID: String
    let size: Int
    let sha256: Bytes32
}

/// What object storage said instead of the object: never a refusal of the Messages API.
struct BucketRefusal: Error {
    let status: Int
    let retryAfter: TimeInterval?
}

/// The row is gone, names another object, or its message was unsent: there is nothing to try again.
struct UnwantedObject: Error {}

/// Where an object can be fetched, for the few minutes the server signed it.
struct DownloadAddress: Sendable {
    let url: URL
    let until: ContinuousClock.Instant
}

// Sealed objects on their way down (storage S12.6): each is a file in `Attachments/Incoming/`, named
// by its row, that outlives a cut, so the next try asks only for the rest.
extension MessagesEngine {
    /// Under `Attachments/`, so it goes with it at a sign-out.
    private func incomingPath() -> URL? { attachmentsFolder()?.appending(path: "Incoming") }

    func incomingFolder() -> URL? { incomingPath().flatMap(unbackedFolder) }

    /// Nil when it can't be kept out of the backup: then no sealed object is kept there. Asked each
    /// time, since a run can end between making the folder and marking it.
    func unbackedFolder(_ path: URL) -> URL? {
        guard !incomingIsBackedUpForTest else { return nil }
        var folder = path
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        folder.removeAllCachedResourceValues()
        return (try? folder.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true ? folder : nil
    }

    /// A row's number can be taken again after a delete, so the object's id is in the name too.
    /// `again`: the whole object from zero, after one put together from parts was not the one named.
    private nonisolated static func incomingName(row: Int64, serverID: String, again: Bool) -> String {
        "\(row)-\(serverID)" + (again ? "-again" : "")
    }

    private func incoming(_ object: SealedObject, in folder: URL) -> (file: URL, again: Bool) {
        let again = folder.appending(path: Self.incomingName(row: object.row, serverID: object.serverID, again: true))
        if scope?.incomingAgain.contains(object.serverID) == true || FileManager.default.fileExists(atPath: again.path) { return (again, true) }
        return (folder.appending(path: Self.incomingName(row: object.row, serverID: object.serverID, again: false)), false)
    }

    private func incomingBytes(_ object: SealedObject) -> Int {
        incomingPath().map { MediaPreparer.size(of: incoming(object, in: $0).file) } ?? 0
    }

    /// Whether its file got a step further than ever before. Not "than at the last try": a server that
    /// sends the whole object each time would then start the ladder over for ever. After a relaunch it
    /// counts from what is here, so such a server can get one ladder more.
    func gotFurther(_ object: SealedObject) -> Bool {
        guard let s = scope else { return false }
        let here = incomingBytes(object)
        guard here - (s.downloadReach[object.serverID]?.bytes ?? 0) >= FixedChoices.messagesDownloadStep else { return false }
        s.downloadReach[object.serverID] = (object.row, here)
        return true
    }

    /// Stored, failed for good, or its row is gone.
    func dropIncoming(row: Int64, serverID: String) {
        guard let s = scope else { return }
        endLoad(serverID)
        s.downloadAddresses[serverID] = nil
        s.downloadReach[serverID] = nil
        s.incomingAgain.remove(serverID)
        if let file = s.unkeptDownloads.removeValue(forKey: serverID) { try? FileManager.default.removeItem(at: file) }
        guard let folder = incomingPath() else { return }
        for again in [false, true] {
            try? FileManager.default.removeItem(at: folder.appending(path: Self.incomingName(row: row, serverID: serverID, again: again)))
        }
    }

    /// The object's file, once it is here whole. What a cut leaves stays for the next call. The caller
    /// opens it, which checks its size and hash, and drops it.
    ///
    /// Throws `UnwantedObject`, `BucketRefusal`, the Messages API's `APIError`, or the transport's
    /// failure. The caller holds the file (`isInUse`) until it has opened it.
    /// - Parameter begins: called with the share that is here before any byte is asked for.
    func fetchSealed(
        _ object: SealedObject, token: String, onlyWhereFree: Bool = false, begins: (Double) -> Void = { _ in },
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> URL {
        guard let s = scope, s.live else { throw CancellationError() }
        if s.downloadReach[object.serverID] == nil { s.downloadReach[object.serverID] = (object.row, incomingBytes(object)) }
        do {
            return try await fetchParts(object, token: token, onlyWhereFree: onlyWhereFree, begins: begins, progress: progress)
        } catch {
            guard s.live, let folder = incomingPath() else { throw error }
            let file = incoming(object, in: folder).file
            if MediaPreparer.size(of: file) == 0 { try? FileManager.default.removeItem(at: file) }
            // Deleted while it came: the sweep of that delete may have been before the file.
            let isGone = error is UnwantedObject ? true : (try? await isWanted(object)) == false
            guard isGone, s.live else { throw error }
            dropIncoming(row: object.row, serverID: object.serverID)
            // An answer that says something of the session goes on to its handler.
            throw (error as? APIError)?.isUnknownOutcome == false ? error : UnwantedObject()
        }
    }

    private func fetchParts(
        _ object: SealedObject, token: String, onlyWhereFree: Bool, begins: (Double) -> Void, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        while true {
            guard let s = scope, s.live, let store = s.store else { throw CancellationError() }
            try Task.checkCancellation()
            let folder = incomingFolder()
            let (file, isAgain) = folder.map { incoming(object, in: $0) } ?? (
                ensureStagingFolder(for: s, base: store.directory ?? scratchFolder).appending(path: MediaPreparer.name("sealed")), true
            )
            if isAgain, let folder {
                // Also after a run that ended between the two steps below.
                s.incomingAgain.insert(object.serverID)
                try? FileManager.default.removeItem(at: folder.appending(path: Self.incomingName(row: object.row, serverID: object.serverID, again: false)))
            }
            var here = MediaPreparer.size(of: file)
            if here > object.size {
                try FileManager.default.removeItem(at: file)
                here = 0
            }
            if here < object.size {
                let (address, isKept) = try await downloadAddress(object, s, token: token)
                // Deleted or unsent while the address came, or in the wait before this try.
                guard try await isWanted(object) else { throw UnwantedObject() }
                guard s.live, !Task.isCancelled else { throw CancellationError() }
                here = MediaPreparer.size(of: file)
                if folder == nil {
                    if let last = s.unkeptDownloads.updateValue(file, forKey: object.serverID) { try? FileManager.default.removeItem(at: last) }
                } else if !FileManager.default.fileExists(atPath: file.path) {
                    // In the turn that found the session live: a sign-out removes the folder, and the
                    // transport makes no file.
                    try Self.makeEmpty(file)
                }
                var request = URLRequest(url: address, timeoutInterval: FixedChoices.messagesDownloadSilence)
                if onlyWhereFree {
                    // Wi-Fi can go before Plain hears of it: iOS itself keeps this off anything that
                    // costs.
                    request.allowsCellularAccess = false
                    request.allowsExpensiveNetworkAccess = false
                    request.allowsConstrainedNetworkAccess = false
                }
                begins(Double(here) / Double(object.size))
                let answer: HTTPURLResponse
                do {
                    answer = try await config.transport.download(request, limit: object.size, to: file, resuming: folder != nil, progress: progress)
                } catch is UnfitRange where here > 0 {
                    try FileManager.default.removeItem(at: file)
                    continue
                }
                switch answer.statusCode {
                case 200: break
                case 206:
                    // A server may send less than the rest: on from there, while it grows.
                    let now = MediaPreparer.size(of: file)
                    if now < object.size {
                        guard now > here else { throw URLError(.networkConnectionLost) }
                        continue
                    }
                case 403 where isKept:
                    // The kept address has run out.
                    s.downloadAddresses[object.serverID] = nil
                    continue
                case 416 where here > 0 || MediaPreparer.size(of: file) > 0:
                    // Asked past the end of what is there, which never means gone. A file that became
                    // whole since it was measured is checked above; any other starts from zero.
                    if here == object.size || MediaPreparer.size(of: file) != object.size { try FileManager.default.removeItem(at: file) }
                    continue
                default:
                    let wait = answer.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init).flatMap(MessagesAPI.retryAfter)
                    throw BucketRefusal(status: answer.statusCode, retryAfter: wait)
                }
            }
            // One made of parts that is not the object is fetched whole once more, before the caller
            // gives it up for good.
            guard let folder, here > 0, !isAgain else { return file }
            let isWhole = try await Task.detached(priority: .utility) {
                try AttachmentCipher.isObject(file, size: object.size, sha256: object.sha256)
            }.value
            guard s.live else { throw CancellationError() }
            if isWhole { return file }
            // The new file first, then the wrong one goes (above): a run that ends between the two
            // finds the new one empty, and never the wrong bytes under its name.
            try Self.makeEmpty(folder.appending(path: Self.incomingName(row: object.row, serverID: object.serverID, again: true)))
            s.downloadReach[object.serverID] = (object.row, 0)
            incomingStartsOverForTest?(folder)
        }
    }

    private nonisolated static func makeEmpty(_ file: URL) throws {
        guard FileManager.default.createFile(
            atPath: file.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        ) else { throw CocoaError(.fileWriteUnknown) }
    }

    private func downloadAddress(_ object: SealedObject, _ s: AccountSession, token: String) async throws -> (url: URL, isKept: Bool) {
        if let kept = s.downloadAddresses[object.serverID], kept.until > .now { return (kept.url, true) }
        let answer: Wire.AttachmentDownloadResponse = try await api.call("GET", "/v1/attachments/\(object.serverID)", token: token)
        guard s.live else { throw CancellationError() }
        guard let url = URL(string: answer.url), url.scheme == "https" else { throw URLError(.badServerResponse) }
        s.downloadAddresses = s.downloadAddresses.filter { $0.value.until > .now }
        s.downloadAddresses[object.serverID] = DownloadAddress(url: url, until: .now + FixedChoices.messagesDownloadAddressKeep)
        return (url, false)
    }

    /// Its row still names it and waits for it, and its message was not unsent. A read that failed says
    /// nothing of the row: it throws as a passing failure.
    private func isWanted(_ object: SealedObject) async throws -> Bool {
        guard let store = scope?.store else { throw CancellationError() }
        guard !incomingRowFailsForTest else { throw URLError(.cannotOpenFile) }
        do {
            return try await store.read { db in
                try db.int(
                    """
                    SELECT 1 FROM attachment a LEFT JOIN message m ON m.id = a.message_id
                    WHERE a.id = ? AND a.server_id = ? AND a.state IN (0, 1) AND a.key IS NOT NULL AND coalesce(m.state, 0) != 4
                    """,
                    [object.row, object.serverID]
                ) != nil
            }
        } catch {
            guard !Task.isCancelled else { throw CancellationError() }
            Self.logFailure("messages.incomingRow", error)
            throw URLError(.cannotOpenFile)
        }
    }

    /// A card, profile or group picture, checked and opened. A cut that got further goes on by itself
    /// while Plain is open, so each caller's own few retries are for a link that brings none.
    ///
    /// Throws `UnwantedObject`, `BucketRefusal`, `APIError`, the cipher's error for an object that is not the one named,
    /// and `URLError` for whatever says nothing of the picture (the network, this device's disk).
    func fetchPicture(_ object: SealedObject, key: Data, token: String) async throws -> Data {
        guard let s = scope, s.live else { throw URLError(.cancelled) }
        let id = UUID(), task = Task { try await self.openPicture(object, key: key, token: token) }
        s.pictureDownloads[id] = (object.serverID, task)
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        s.pictureDownloads[id] = nil
        // Its part is not in use any more. In a task of its own: the store refuses a cancelled one.
        if case .failure = result { await Task { await self.sweepIncoming() }.value }
        if case .failure = result, task.isCancelled, !Task.isCancelled, s.live { throw UnwantedObject() }
        return try result.get()
    }

    private func openPicture(_ object: SealedObject, key: Data, token: String) async throws -> Data {
        while true {
            let file: URL
            do {
                file = try await fetchSealed(object, token: token)
            } catch let error as URLError {
                guard error.code != .cancelled, error.code != .dataLengthExceedsMaximum, active, scope?.live == true,
                      gotFurther(object), let wait = FixedChoices.messagesTransferRetries.first
                else { throw error }
                await config.sleep(wait)
                continue
            } catch is CancellationError {
                throw URLError(.cancelled)
            } catch let error as CocoaError {
                Self.logFailure("messages.pictureFile", error)
                throw URLError(.cannotWriteToFile)
            }
            let opened = await Task.detached(priority: .utility) { () -> Result<Data, any Error> in
                guard let sealed = try? Data(contentsOf: file) else { return .failure(URLError(.cannotOpenFile)) }
                return Result { try AttachmentCipher.open(sealed, key: key, expectedSize: object.size, expectedSHA256: object.sha256) }
            }.value
            if scope?.live == true { dropIncoming(row: object.row, serverID: object.serverID) }
            return try opened.get()
        }
    }

    /// A profile or group picture on its way up, from a file in the session that lets a transfer run
    /// for long. It is cut only for a text (`endLongPictureUploads`) or at a sign-out.
    func uploadPicture(_ request: URLRequest, _ sealed: Data) async throws -> HTTPURLResponse {
        guard let s = scope, s.live else { throw CancellationError() }
        let file = ensureStagingFolder(for: s, base: s.store?.directory ?? scratchFolder).appending(path: MediaPreparer.name("sealed"))
        try sealed.write(to: file, options: .completeFileProtectionUntilFirstUserAuthentication)
        defer { try? FileManager.default.removeItem(at: file) }
        let id = UUID(), share = config.pictureUploadShare, key = s.key
        let task = Task { [transport = config.transport] in
            try await transport.upload(request, fromFile: file, silence: FixedChoices.messagesPictureUploadTimeout(bytes: sealed.count)) { _ in }
        }
        s.pictureUploads[id] = (.now, task)
        let shareEnds = Task { [weak self] in
            try await Task.sleep(for: share)
            await self?.inSession(key) { [weak self] in await self?.endLongPictureUploads() }
        }
        defer {
            shareEnds.cancel()
            s.pictureUploads[id] = nil
        }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            // Cut for a text: as any that took too long.
            throw task.isCancelled && s.live && !Task.isCancelled ? URLError(.timedOut) : error
        }
    }

    /// A text is being sent: a picture that had its share of the link leaves it.
    func endLongPictureUploads() {
        guard let s = scope, s.isSending else { return }
        for upload in s.pictureUploads.values where upload.since + config.pictureUploadShare <= .now { upload.task.cancel() }
    }

    /// On its way down, or read by the one that asked for it.
    private func isInUse(_ row: Int64, _ serverID: String) -> Bool {
        guard let s = scope else { return false }
        return s.loadTasks[row] != nil || s.pictureDownloads.values.contains { $0.serverID == serverID }
    }

    /// Objects whose row is gone or needs no download any more, files nobody went on with for long, and
    /// past the bounds the oldest. A file in use counts, and goes only with its row.
    func sweepIncoming() async {
        guard let s = scope, let store = s.store else { return }
        s.downloadAddresses = s.downloadAddresses.filter { $0.value.until > .now }
        let folder = (store.directory ?? scratchFolder).appending(path: "Attachments/Incoming")
        // Listed before the rows are read: what is new meanwhile is not judged.
        let known = s.downloadReach.map { (row: $0.value.row, serverID: $0.key) }
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).compactMap { url -> (url: URL, row: Int64, serverID: String)? in
            var name = url.lastPathComponent
            if name.hasSuffix("-again") { name.removeLast(6) }
            guard let cut = name.firstIndex(of: "-"), let row = Int64(name[..<cut]) else { return nil }
            return (url, row, String(name[name.index(after: cut)...]))
        }
        guard !files.isEmpty || !known.isEmpty else { return }
        let ids = Array(Set(files.map(\.row) + known.map(\.row))), now = Int64(nowMs)
        guard let wanted = try? await store.read({ db in
            var wanted = [Int64: String]()
            // SQLite takes only so many values in one statement.
            for start in stride(from: 0, to: ids.count, by: 500) {
                let some = Array(ids[start ..< min(start + 500, ids.count)])
                for row in try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, server_id FROM attachment WHERE id IN (\(some.map { _ in "?" }.joined(separator: ",")))
                          AND state IN (0, 1) AND key IS NOT NULL AND server_id IS NOT NULL AND (coalesce(expires_at, 0) = 0 OR expires_at > ?)
                        """,
                    arguments: StatementArguments(some + [now])
                ) { wanted[row["id"] as Int64] = row["server_id"] as String }
            }
            return wanted
        }), s.live else { return }
        for object in known where wanted[object.row] != object.serverID {
            for picture in s.pictureDownloads.values where picture.serverID == object.serverID { picture.task.cancel() }
            dropIncoming(row: object.row, serverID: object.serverID)
        }
        var kept: [(url: URL, serverID: String, size: Int, date: Date, isInUse: Bool)] = []
        for file in files {
            // Gone meanwhile: it counts no more.
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.url.path) else { continue }
            let date = attributes[.modificationDate] as? Date ?? .distantPast, isInUse = isInUse(file.row, file.serverID)
            if wanted[file.row] == file.serverID, isInUse || Date().timeIntervalSince(date) < FixedChoices.messagesIncomingKeep {
                kept.append((file.url, file.serverID, attributes[.size] as? Int ?? 0, date, isInUse))
            } else {
                try? FileManager.default.removeItem(at: file.url)
                if wanted[file.row] == file.serverID {
                    s.downloadReach[file.serverID] = nil
                    endLoad(file.serverID)
                }
            }
        }
        var total = kept.reduce(0) { $0 + $1.size }, count = kept.count
        for file in kept.sorted(by: { $0.date < $1.date }) where !file.isInUse {
            guard total > FixedChoices.messagesIncomingMaxBytes || count > FixedChoices.messagesIncomingMaxFiles else { break }
            guard (try? FileManager.default.removeItem(at: file.url)) != nil else { continue }
            // It starts from zero through no fault of the server: each step counts again.
            s.downloadReach[file.serverID] = nil
            endLoad(file.serverID)
            total -= file.size
            count -= 1
        }
    }
}
