import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// An upload in parts (api §9 "Parts", storage S12.7): one range of the kept sealed file after another,
// so a cut costs one part. A try begins with what the server has.
extension MessagesEngine {
    nonisolated static let partWaitsKey = "uploads.part-waits"

    /// False when it was not stored: the same reserve is asked for again, and nothing is sealed twice.
    /// Throws when the message went meanwhile, whose upload then ends.
    func keepOpenUpload(_ sealed: URL, as object: SealedObject, key: Data, of fileName: String, ends: UInt64) async throws -> Bool {
        do {
            try Task.checkCancellation()
            if try await keepSealed(sealed, as: object, key: key, of: fileName, ends: ends) != nil {
                scope?.uploadReach[object.row] = UploadReach(serverID: object.serverID, bytes: 0, counted: 0, ends: ends)
                return true
            }
            await noteUploadEnd(object.serverID)
            throw UploadError.transient
        } catch let error as UploadError {
            throw error
        } catch {
            guard error is UnwantedObject || error is CancellationError || Task.isCancelled else { return false }
            await noteUploadEnd(object.serverID)
            throw CancellationError()
        }
    }

    /// Sends what the server does not have, and finalizes. The local file is not needed for an object
    /// that is there whole.
    /// - Parameter fresh: the grid of an upload just reserved; nil asks the server first.
    func goOnInParts(
        _ item: UploadItem, token: String, fresh: Wire.AttachmentReserveAnswer.Parts? = nil,
        progress: @escaping @Sendable (UploadProgress.Step) -> Void
    ) async throws -> UploadItem {
        guard let s = scope, s.live, let serverID = item.serverID, let id = ID16(uuidString: serverID), let key = item.key,
              let hash = item.sha256.flatMap({ Bytes32($0) })
        else { throw UploadError.transient }
        let object = SealedObject(row: item.id, serverID: serverID, size: AttachmentCipher.sealedLength(plaintextLength: Int(item.size)), sha256: hash)
        // Where the server's time on a refusal goes.
        var waitsKey = Self.partWaitsKey
        do {
            var stored = fresh.flatMap { StoredParts(size: object.size, unit: $0.unit, max: $0.max) }
            if stored != nil { progress(.stored(0)) }
            var isComplete = false, wasFinal = false, conflicts = 0, asks = 0
            // Kept from part to part; not while the server is asked, nor after a failure.
            var turn: UUID?
            defer { if let turn { partTurn.give(turn) } }
            func endTurn() {
                if let turn { partTurn.give(turn) }
                turn = nil
            }
            while true {
                try Task.checkCancellation()
                guard s.live else { throw CancellationError() }
                if !isComplete, stored == nil {
                    // Twice without a part that was stored in between leads nowhere.
                    endTurn()
                    asks += 1
                    guard asks <= 2 else { throw UploadError.transient }
                    let answer = try await askForParts(object, token: token)
                    // Another length: it was sealed in chunks this build does not make.
                    guard answer.size == UInt64(object.size) else { throw await replaceUpload(object) }
                    (isComplete, wasFinal) = (answer.complete || answer.final, answer.final)
                    if isComplete {
                        noteStored(object, bytes: object.size, ends: answer.endsAt)
                        progress(.stored(1))
                    } else {
                        guard let parts = StoredParts(size: object.size, unit: answer.unit, max: answer.max, received: answer.received)
                        else { throw UploadError.transient }
                        noteStored(object, bytes: parts.bytes, ends: answer.endsAt)
                        progress(.stored(Double(parts.bytes) / Double(object.size)))
                        stored = parts
                    }
                }
                if isComplete {
                    endTurn()
                    waitsKey = Self.reserveWaitsKey
                    let answer = try await finalizeParts(id, row: object.row, token: token)
                    waitsKey = Self.partWaitsKey
                    guard let final = answer else {
                        // The server lost a part.
                        (isComplete, stored) = (false, nil)
                        continue
                    }
                    // Final since long ago: it would end before the message is surely read.
                    if wasFinal, endsTooSoon(final.expiresAt) { throw await replaceUpload(object) }
                    guard let done = try await storeFinalized(item, object, key: key, expiresAt: final.expiresAt) else { throw UploadError.transient }
                    s.uploadReach[object.row] = nil
                    s.unknownUploads[serverID] = nil
                    dropSending(row: object.row, serverID: serverID)
                    s.places.end(item.fileName)
                    grantPlaces()
                    progress(.done)
                    return done
                }
                guard stored?.next(partPace.bytes) != nil else {
                    stored = nil
                    continue
                }
                guard let file = try await keptSealed(object) else { throw await replaceUpload(object) }
                do {
                    let last = turn
                    turn = nil
                    turn = try await partTurn.take(left: object.size - (stored?.bytes ?? 0), after: last)
                    await letTextsGo()
                    // Only now: the link may have changed while it waited.
                    guard let range = stored?.next(partPace.bytes) else { continue }
                    let answer = try await sendPart(range, of: object, from: file, token: token)
                    stored?.add(range)
                    conflicts = 0
                    s.unknownUploads[serverID] = nil
                    isComplete = answer.complete
                    let bytes = min(Int(clamping: answer.receivedBytes), object.size)
                    // A part the server lost and has again is no progress.
                    if bytes > s.uploadReach[object.row]?.bytes ?? 0 { asks = 0 }
                    // A part never moves the end earlier.
                    let ends = UploadReach.end(bytes: bytes, of: object.size, now: sampledServerNowMs ?? nowMs)
                    noteStored(object, bytes: bytes, ends: max(ends, s.uploadReach[object.row]?.ends ?? 0))
                    progress(.uploading(Double(bytes) / Double(object.size)))
                } catch let error as APIError where error.code == "part_conflict" {
                    conflicts += 1
                    guard conflicts < 2 else { throw await replaceUpload(object) }
                    stored = nil
                }
            }
        } catch let error as APIError {
            throw await uploadError(for: error, of: object, token: token, session: s.key, waitsKey: waitsKey)
        } catch let error as UploadError {
            throw error
        } catch {
            // A file that can't be read now says nothing of the upload.
            throw Task.isCancelled || !s.live ? CancellationError() : UploadError.transient
        }
    }

    private func askForParts(_ object: SealedObject, token: String) async throws -> Wire.AttachmentPartsResponse {
        // One the server did not know is asked for again only after a while, whatever kicks the transfers.
        if let first = scope?.unknownUploads[object.serverID], nowMs < first + Self.unknownWaitMs { throw UploadError.waits(first + Self.unknownWaitMs) }
        if let time = await reserveWait(bytes: 0, key: Self.partWaitsKey) { throw UploadError.waits(time) }
        try Task.checkCancellation()
        if scope?.picturesWait == true { throw UploadError.transient }
        // Its answer leaves the mark: a part or finalize can still meet the build that does not know it.
        let answer: Wire.AttachmentPartsResponse = try await api.ofParts.call("GET", "/v1/attachments/\(object.serverID)/parts", token: token)
        return answer
    }

    private func sendPart(_ range: Range<Int>, of object: SealedObject, from file: URL, token: String) async throws -> Wire.AttachmentPartResponse {
        if let time = await reserveWait(bytes: 0, key: Self.partWaitsKey) { throw UploadError.waits(time) }
        let body = try await Task.detached(priority: .utility) {
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            try input.seek(toOffset: UInt64(range.lowerBound))
            return try input.read(upToCount: range.count) ?? Data()
        }.value
        if let hook = partReadForTest { await hook() } // test seam
        guard body.count == range.count else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        var request = try await api.request("PUT", "/v1/attachments/\(object.serverID)/parts", token: token)
        request.httpBody = body
        request.timeoutInterval = partPace.timeLimit(of: body.count)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        // A background wake is for what waits in the queue, and can begin at any wait before this: it
        // is looked for right before each request.
        if scope?.picturesWait == true { throw UploadError.transient }
        request.setValue("bytes \(range.lowerBound)-\(range.upperBound - 1)/\(object.size)", forHTTPHeaderField: "Content-Range")
        let started = ContinuousClock.now
        do {
            let (data, _) = try await uploadPace.uploading {
                try await api.ofParts.send(request) { @Sendable [uploadPace] in
                    uploadPace.wasCutOff(body.count, after: ContinuousClock.now - started)
                }
            }
            guard let answer = try? Wire.decode(Wire.AttachmentPartResponse.self, from: data) else { throw APIError.transport }
            partPace.stored(body.count, in: ContinuousClock.now - started)
            uploadPace.sent(body.count, in: ContinuousClock.now - started)
            return answer
        } catch let error as APIError {
            switch error {
            case .transport, .http(400, _, _, _): partPace.lost()
            case .http(503, _, _, _): partPace.crowded()
            default: break
            }
            throw error
        }
    }

    /// Texts go between two parts. One that never gets through, or texts without a gap, hold a part only
    /// so long.
    private func letTextsGo() async {
        guard let s = scope, let store = s.store else { return }
        let since = ContinuousClock.now
        while !Task.isCancelled, s.live, ContinuousClock.now - since < .seconds(config.historyHoldLimit), await isTextFirst(s, store: store) {
            try? await Task.sleep(for: FixedChoices.messagesPartTextLook)
        }
    }

    /// Nil when a part is missing. While the server puts the object together it is asked again for a
    /// short time, and never before the time it names.
    private func finalizeParts(_ id: ID16, row: Int64, token: String) async throws -> Wire.AttachmentFinalizeResponse? {
        if let time = scope?.uploadReach[row]?.finalAfter, nowMs < time { throw UploadError.waits(time) }
        let waits = FixedChoices.messagesPartsFinalWaits
        var left = waits.reduce(0, +)
        for own in waits + [0] {
            try Task.checkCancellation()
            guard scope?.live == true else { throw CancellationError() }
            do {
                return try await finalizeUpload(id, token: token, inParts: true)
            } catch let error as APIError where error.code == "not_uploaded" {
                return nil
            } catch APIError.http(let status, "idempotency_in_progress", _, let named) {
                let wait = max(own, named ?? 0)
                guard own > 0, wait <= left else {
                    guard let named else { throw UploadError.transient }
                    // It is about this upload alone, so no other waits for it.
                    let time = timeNamed(named, status: status).time
                    scope?.uploadReach[row]?.finalAfter = time
                    throw UploadError.later(time)
                }
                left -= wait
                await config.sleep(wait)
            }
        }
        throw UploadError.transient
    }

    /// What a refusal, or no answer, on one of an upload's own requests means for its item.
    private func uploadError(for error: APIError, of object: SealedObject, token: String, session: SessionKey, waitsKey: String) async -> UploadError {
        if handleBestEffortSessionError(error, session: session, token: token) { return .stopped }
        if case .noLocalToken = error { return .stopped }
        guard scope?.live == true, case .http(let status, let code, _, let wait) = error else { return .transient }
        if status == 429 || status >= 500, let wait, wait > 0 {
            let (time, isCut) = timeNamed(wait, status: status)
            await noteReserveWait(until: time, bytes: 0, key: waitsKey, isFailure: status >= 500)
            return isCut ? .waits(time) : .later(time)
        }
        switch status {
        case 404, 405:
            let now = nowMs, first = scope?.unknownUploads[object.serverID]
            if let first, now >= first + Self.unknownWaitMs { return await replaceUpload(object) }
            scope?.unknownUploads[object.serverID] = first ?? now
            return .waits((first ?? now) + Self.unknownWaitMs)
        case 410: return await replaceUpload(object)
        default: return code == "checksum_mismatch" ? await replaceUpload(object) : .transient
        }
    }

    private nonisolated static let unknownWaitMs = UInt64(FixedChoices.messagesPartsUnknownWait * 1000)

    // MARK: Progress of an open upload

    private func noteStored(_ object: SealedObject, bytes: Int, ends: UInt64) {
        guard let s = scope else { return }
        // The first answer of a launch is where it stands, and no progress.
        guard var reach = s.uploadReach[object.row], reach.serverID == object.serverID else {
            s.uploadReach[object.row] = UploadReach(serverID: object.serverID, bytes: bytes, counted: bytes, ends: ends)
            return
        }
        reach.bytes = max(reach.bytes, bytes)
        reach.ends = ends
        s.uploadReach[object.row] = reach
    }

    /// Once the ladder's step is stored: progress up to here has counted.
    func noteCounted(_ reach: UploadReach, of row: Int64) {
        guard scope?.uploadReach[row]?.serverID == reach.serverID else { return }
        scope?.uploadReach[row]?.counted = reach.bytes
    }

    /// What outlives the launch of a try that ended.
    nonisolated static func noteTry(of row: Int64, isCut: Bool, reach: UploadReach?, in db: Database) throws {
        if isCut { try db.execute(sql: "UPDATE attachment SET whole_cut = 1 WHERE id = ? AND state IN (10, 11)", arguments: [row]) }
        guard let reach else { return }
        try db.execute(
            sql: "UPDATE attachment SET expires_at = ? WHERE id = ? AND server_id = ? AND state IN (10, 11)",
            arguments: [Int64(clamping: reach.ends), row, reach.serverID]
        )
    }

    // MARK: Places

    func place(of item: UploadItem, message: Int64, client: Data) -> UploadPlaces.Item {
        UploadPlaces.Item(
            name: item.fileName, row: item.id, size: AttachmentCipher.sealedLength(plaintextLength: Int(item.size)), message: message, client: client
        )
    }

    /// On another network those that wait for a place may go up whole.
    func placesAskAnew() {
        guard let s = scope, !s.places.waiting.isEmpty else { return }
        s.places.askAnew()
        kickTransfers()
    }

    /// Before the item is sealed and reserved. Without a free place it throws, and the item starts again
    /// when it gets one.
    func takePlace(_ item: UploadPlaces.Item, by id: UUID) throws {
        guard let s = scope, s.live, !Task.isCancelled else { throw CancellationError() }
        s.places.wait(item)
        if s.places.grant().contains(where: { $0 != item.name }) { kickTransfers() }
        guard s.places.enter(item.name, by: id) else {
            grantPlaces()
            throw UploadError.placeless
        }
    }

    /// The `outbox` row `o` is of a message whose uploads go on: it waits for nobody, and is not "Not
    /// Delivered".
    nonisolated static func uploadTries(_ o: String) -> String {
        "(\(o).kind = 0 AND \(o).state = 6 AND \(o).last_error IS NOT '\(uploadHeld)' AND NOT \(waitsForFriend(o)))"
    }

    /// Hands free places to those that wait, and takes one from a message whose uploads don't go on. In
    /// a task of its own: whoever freed the place may be cancelled.
    func grantPlaces() {
        guard let s = scope, s.live, !s.places.waiting.isEmpty || !s.places.held.isEmpty else { return }
        guard !s.grantingPlaces.isRunning else {
            s.grantingPlaces.again = true
            return
        }
        s.grantingPlaces.isRunning = true
        _ = Self.$bound.withValue(s.key) {
            Task {
                repeat {
                    scope?.grantingPlaces.again = false
                    await grantPlacesOnce()
                } while scope?.grantingPlaces.again == true
                scope?.grantingPlaces.isRunning = false
            }
        }
    }

    private func grantPlacesOnce() async {
        // Those a Retry came for meanwhile.
        var refused: Set<String> = []
        while let s = scope, s.live, let store = s.store {
            let before = s.places, names = Array(before.held.keys) + before.waiting.map(\.name)
            guard let rows = try? await store.read({ db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT file_name, server_id, EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = attachment.message_id AND \(Self.uploadTries("o"))) AS tries
                        FROM attachment WHERE direction = 1 AND state IN (10, 11) AND file_name IN (\(names.map { _ in "?" }.joined(separator: ",")))
                        """,
                    arguments: StatementArguments(names)
                ).map { (name: $0["file_name"] as String, serverID: $0["server_id"] as String?, tries: ($0["tries"] as Int64) == 1) }
            }) else {
                if s.live { wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000)) }
                return
            }
            guard s.live else { return }
            let found = Dictionary(rows.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            // Only what was so before the read: a try may have moved on since.
            for (name, place) in before.held {
                guard let now = s.places.held[name], now.by == place.by, now.isOpen == place.isOpen else { continue }
                let row = found[name]
                if row == nil || (place.isOpen ? row?.serverID == nil : place.by == nil && row?.tries == false) { s.places.end(name) }
            }
            for item in before.waiting where found[item.name]?.tries != true && s.places.waiting.contains(item) { s.places.end(item.name) }
            if !s.places.grant().isEmpty { kickTransfers() }
            let idle = Set(rows.filter { !$0.tries && $0.serverID != nil }.map(\.name)).subtracting(refused)
            guard let item = s.places.toGiveUp(among: idle), let serverID = found[item.name]?.serverID else { return }
            // Not stored, or Retry came first: those that wait look again.
            if await !giveUpUpload(row: item.row, serverID: serverID), s.live {
                wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000))
            }
            refused.insert(item.name)
        }
    }

    // MARK: Uploads that end

    /// Gives an open upload up: its row, its sealed file, its place and the server's parts. The item
    /// stays, and goes up again from its prepared file. Nothing happens to one that still has tries.
    @discardableResult func giveUpUpload(row: Int64, serverID: String) async -> Bool {
        guard await clearUpload(row: row, serverID: serverID, isReplaced: false) != nil else { return false }
        endOpenUpload(row: row, serverID: serverID)
        return true
    }

    private func endOpenUpload(row: Int64, serverID: String) {
        dropSending(row: row, serverID: serverID)
        scope?.places.end(row: row)
        endUploads()
        grantPlaces()
    }

    /// Nothing of the upload can be used any more: another takes its place, so many times.
    private func replaceUpload(_ object: SealedObject) async -> UploadError {
        // Not stored: the next try meets the same answer.
        guard let count = await clearUpload(row: object.row, serverID: object.serverID, isReplaced: true) else { return .transient }
        endOpenUpload(row: object.row, serverID: object.serverID)
        return count >= FixedChoices.messagesUploadReplacements ? .final("refused") : .replaced
    }

    /// How often the item's upload was replaced; nil when that was not stored, when its row went, or
    /// when one to give up is sending again. The trigger notes the server's id for its end.
    private func clearUpload(row: Int64, serverID: String, isReplaced: Bool) async -> Int64? {
        guard let s = scope, let store = s.store else { return nil }
        let count = await store.attempt("messages.endUpload") { db -> Int64? in
            if !isReplaced {
                // Retry may have come since it was picked.
                let tries = try db.int(
                    """
                    SELECT 1 FROM attachment a JOIN outbox o ON o.message_id = a.message_id AND o.kind = 0
                    WHERE a.id = ? AND a.server_id = ? AND \(Self.uploadTries("o"))
                    """,
                    [row, serverID]
                )
                guard tries == nil else { return nil }
            }
            try db.execute(
                sql: """
                    UPDATE attachment SET server_id = NULL, key = NULL, sha256 = NULL, expires_at = NULL, replaced = replaced + ?
                    WHERE id = ? AND server_id = ? AND direction = 1 AND state IN (10, 11)
                    """,
                arguments: [isReplaced ? 1 : 0, row, serverID]
            )
            // Its row went, and another may have the number.
            guard db.changesCount > 0 else { return nil }
            return try db.int("SELECT replaced FROM attachment WHERE id = ?", [row]) ?? 0
        } ?? nil
        guard count != nil, s.live else { return count }
        s.uploadReach[row] = nil
        s.unknownUploads[serverID] = nil
        return count
    }

    /// An upload whose answer found no row. In a task of its own: the store refuses a cancelled one.
    private func noteUploadEnd(_ serverID: String) async {
        await Task {
            guard let s = scope, s.live, let store = s.store else { return }
            await store.attempt("messages.noteUploadEnd") { db -> Void in
                try db.execute(sql: "INSERT OR IGNORE INTO upload_end (server_id) VALUES (?)", arguments: [serverID])
            }
            endUploads()
        }.value
    }

    /// Tells the server, once each, of the uploads that ended here. Best effort: it ends them by itself.
    func endUploads() {
        guard let s = scope, s.live, !s.picturesWait, s.store != nil, s.token != nil else { return }
        guard !s.endingUploads.isRunning else {
            s.endingUploads.again = true
            return
        }
        s.endingUploads.isRunning = true
        let key = s.key
        _ = Self.$bound.withValue(key) {
            Task {
                repeat {
                    scope?.endingUploads.again = false
                    while await endNextUpload() {}
                } while scope?.endingUploads.again == true
                scope?.endingUploads.isRunning = false
            }
        }
    }

    private func endNextUpload() async -> Bool {
        guard let s = scope, s.live, !s.picturesWait, let store = s.store, let token = s.token,
              let next = try? await store.read({ db in try String.fetchOne(db, sql: "SELECT server_id FROM upload_end LIMIT 1") }), s.live
        else { return false }
        if let time = await reserveWait(bytes: 0, key: Self.partWaitsKey) {
            wakeTransfers(at: time)
            return false
        }
        do {
            try await api.run("DELETE", "/v1/attachments/\(next)", token: token)
        } catch {
            if handleBestEffortSessionError(error, session: s.key, token: token) { return false }
            if case .noLocalToken = error { return false }
            // Not taken: the server was busy.
            if case .http(let status, _, _, let wait?) = error, wait > 0, status == 429 || status >= 500 {
                let time = timeNamed(wait, status: status).time
                await noteReserveWait(until: time, bytes: 0, key: Self.partWaitsKey, isFailure: status >= 500)
                if s.live { wakeTransfers(at: time) }
                return false
            }
        }
        guard s.live else { return false }
        return await store.attempt("messages.uploadEnded") { db -> Void in
            try db.execute(sql: "DELETE FROM upload_end WHERE server_id = ?", arguments: [next])
        } != nil
    }
}
