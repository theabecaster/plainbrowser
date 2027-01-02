import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite
#if DEBUG
import SQLite3
#endif

// The history log (docs/messages-account-data.md §4, protocol §9C, wire §4C): every envelope the
// account's devices accept, sealed under the account's history key and kept once by the server.
// Each device uploads what it accepts and reads, behind its queue, what the others accepted,
// through the same idempotent apply as the queue.
extension MessagesEngine {
    /// No queue cursor, no receipts, no notifications.
    struct HistoryApply: Sendable {
        let recordID: Data
    }

    /// Whose key checks a history record's signature.
    enum HistorySender: Sendable {
        case key(Bytes32)
        /// The account is gone with its keys, or no list of its chain holds the device. The record
        /// is skipped and the log read on.
        case never
        /// The sender's new key or list waits for Accept. The record is parked.
        case later
        /// The account is gone with its keys (404). Like `never`, except for a receipt.
        case gone
    }

    /// A message whose words leave the server's copy (an unsend, a deletion).
    struct ForgetTarget: Sendable {
        let conversation: ID16
        let seq: UInt64?
        let author: ID16
        let device: ID16?
        let client: ID16
    }

    enum HistoryWire {
        struct Upload: Encodable, Sendable { let records: [Record] }
        struct Record: Codable, Sendable {
            let id: Wire.B64
            let blob: Wire.B64
        }

        struct Uploaded: Decodable, Sendable { let head: UInt64 }

        struct Page: Decodable, Sendable {
            let records: [Stored]
            let head: UInt64
            let floor: UInt64
        }

        struct Stored: Decodable, Sendable {
            let pos: UInt64
            let id: Wire.B64
            let blob: Wire.B64
        }

        struct Forget: Encodable, Sendable { let ids: [Wire.B64] }
    }

    /// What the log keeps (protocol §9C): messages and their effects, receipts, names, group names
    /// and photos, and the account's own `sync`. Not `typing`, resends, or `met`.
    nonisolated static func isRecorded(_ body: Body, met: Bool) -> Bool {
        switch body {
        case .text, .card, .media, .file, .unknown: !met
        // Only a change to a group's name or photo is kept: saying one again (`of`) or asking for
        // the photo changes nothing.
        case .groupMeta(_, .wantPhoto), .groupMeta(_, .photo(_, _, of: .some)), .groupMeta(_, .noPhoto(of: .some)), .groupMeta(_, .name(_, of: .some)): false
        // What a device can take is true only now.
        case .sync(.can): false
        case .reaction, .editText, .editCard, .editObject, .unsend, .receipt, .profile, .groupMeta, .sync: true
        case .resendRequest, .resend, .typing: false
        }
    }

    /// The record of an envelope this device accepted, and its id.
    nonisolated static func historyRecord(_ opened: OpenedEnvelope, fields: Wire.EnvelopeFields, keys: AccountData.Keys?) -> (id: Data, plain: Data)? {
        let isMet: Bool = if case .unknown(kind: "met") = opened.body { BodyEncoder.metNonce(opened.plaintext.body) != nil } else { false }
        guard Self.isRecorded(opened.body, met: isMet), let keys else { return nil }
        let record = HistoryRecord.envelope(.init(
            conversation: fields.conversationID, seq: fields.seq, at: fields.at, header: opened.plaintext.header,
            headerBytes: opened.plaintext.headerBytes, body: opened.plaintext.body, sig: opened.plaintext.sig
        ))
        guard let plain = try? record.plaintext() else { return nil }
        return (keys.recordID(of: record), plain)
    }

    // MARK: Uploading

    /// After `historyUploadDelay`: the batches that come meanwhile go with it.
    /// One flush is scheduled at a time: an earlier one takes the place of a later one.
    func scheduleHistoryFlush(after wait: TimeInterval? = nil) {
        guard let s = scope else { return }
        let due = ContinuousClock.now + .seconds(wait ?? config.historyUploadDelay)
        if let armed = s.historyFlushDue {
            guard due < armed else { return }
            s.historyFlushTask?.cancel()
        }
        let key = Self.bound ?? current.key
        s.historyFlushDue = due
        s.historyFlushTask = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            await self.runScheduledHistoryFlush(for: key, due: due)
        }
    }

    /// Cleared before `inSession`, so a refused flush (a Sign Out's quarantine) never suppresses
    /// later ones.
    private func runScheduledHistoryFlush(for key: SessionKey, due: ContinuousClock.Instant) async {
        guard current.key == key, current.live, current.historyFlushDue == due else { return }
        current.historyFlushDue = nil
        // It runs in this task, which nothing may cancel from here on.
        current.historyFlushTask = nil
        await inSession(key) { await self.flushHistory(byItself: true) }
    }

    /// Sends what waits in `history_out` and `history_forget`. A failure leaves them for the next
    /// queue batch or start.
    ///
    /// Passes run one at a time. It returns once a pass that began after the call has ended, so
    /// what the caller wrote before it went up (or failed and waits); returning at once would let
    /// Sign Out read what is left while a pass was still sending it. A call from a pass's own work
    /// only asks: waiting would wait for itself. With `evenIfStopped`, Sign Out's last flush runs
    /// even after history stopped. `flushSessionLeftovers` is false during Sign Out and ledger
    /// recovery, which merge any existing leftovers file instead of uploading it early. `byItself`: a
    /// scheduled one, which does not ask before its time for what the server refused to forget.
    func flushHistory(evenIfStopped: Bool = false, flushSessionLeftovers: Bool = true, byItself: Bool = false) async {
        guard let s = scope else { return }
        if !byItself { s.historyForgetAsked = true }
        if s.historyRetry.stopped, !evenIfStopped { return }
        let key = s.key
        if s.historyFlushing {
            s.historyFlushAgain = true
            if evenIfStopped { s.historyFlushForceAgain = true }
            if flushSessionLeftovers { s.historyFlushSessionLeftoversAgain = true }
            if HistoryPass.flushing { return }
            let pass = s.historyFlushPasses &+ 1
            await withCheckedContinuation { s.historyFlushWaiters.append((pass: pass, done: $0)) }
            return
        }
        s.historyFlushing = true
        await Self.$bound.withValue(key) {
            var runSessionLeftovers = flushSessionLeftovers, isLast = evenIfStopped
            repeat {
                guard let s = scope else { return }
                s.historyFlushAgain = false
                s.historyFlushForceAgain = false
                s.historyFlushSessionLeftoversAgain = false
                s.historyFlushPasses &+= 1
                let flushLeftoversThisPass = runSessionLeftovers, isLastPass = isLast
                await HistoryPass.$flushing.withValue(true) {
                    await flushHistoryOnce(flushSessionLeftovers: flushLeftoversThisPass, beforeTexts: isLastPass)
                }
                guard let s = scope else { return }
                runSessionLeftovers = s.historyFlushSessionLeftoversAgain
                isLast = s.historyFlushForceAgain
                let pass = s.historyFlushPasses
                let stop = s.historyRetry.stopped && !s.historyFlushForceAgain
                let ended = stop ? s.historyFlushWaiters : s.historyFlushWaiters.filter { $0.pass <= pass }
                if stop {
                    s.historyFlushWaiters.removeAll()
                    s.historyFlushAgain = false
                    s.historyFlushSessionLeftoversAgain = false
                } else {
                    s.historyFlushWaiters.removeAll { $0.pass <= pass }
                }
                for waiter in ended { waiter.done.resume() }
            } while scope?.historyFlushAgain == true && (scope?.historyRetry.stopped != true || scope?.historyFlushForceAgain == true)
            scope?.historyFlushing = false
        }
    }

    /// In a history upload's JSON body: the base64 lengths plus 32 bytes for the JSON around them.
    nonisolated static func historyRecordEncodedBytes(id: Data, blob: Data) -> Int {
        4 * ((id.count + 2) / 3) + 4 * ((blob.count + 2) / 3) + 32
    }

    /// Bound to the session it began under: its store, its keys, its token. A pass that outlives a
    /// Sign Out stops at its next step, so it never seals with one account's keys into another's
    /// store or log.
    /// `beforeTexts`: a Sign Out's last flush waits for no text.
    private func flushHistoryOnce(flushSessionLeftovers: Bool, beforeTexts: Bool) async {
        guard let s = scope, let startStore = s.store, let keys = accountDataKeys() else { return }
        if flushSessionLeftovers {
            await flushCurrentSessionLeftovers()
            guard s.live, startStore.sameLease(s.store) else { return }
        }
        // Forgetting first: an unsend must not wait on a full log.
        let forgetsOK = await flushForgets(startStore)
        guard s.live, let seedStore = s.store, startStore.sameLease(seedStore) else { return }
        await seedHistory(keys, store: seedStore)
        var isMoreLeft = true
        // Rows that cannot be parsed or sealed. They stay, so Sign Out aborts rather than silently
        // dropping unsynced history, and the pass reads on behind them.
        var unsealable = 0
        for _ in 0..<config.historyUploadsPerPass {
            // Asked again meanwhile: the next pass starts with what is to be forgotten, which a long
            // run of small uploads would hold back.
            if s.historyFlushAgain, !beforeTexts { return }
            guard s.live, let token = s.token, let readStore = s.store, startStore.sameLease(readStore) else { return }
            let skipped = unsealable
            let rows = (try? await readStore.read { db in
                try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out ORDER BY created_at, record_id LIMIT 100 OFFSET ?", arguments: [skipped])
                    .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
            }) ?? []
            guard s.live, !rows.isEmpty else {
                isMoreLeft = false
                break
            }
            var isOnlyOne = false
            if !beforeTexts {
                if let until = s.historyPausedUntil, until > .now {
                    scheduleHistoryFlush(after: (until - .now) / .seconds(1))
                    return
                }
                if await holdsHistory(s, store: readStore) {
                    guard let since = s.historyHeldSince, ContinuousClock.now - since >= .seconds(config.historyHoldLimit) else { return }
                    isOnlyOne = true
                }
                guard s.live, s.token == token else { return }
            }
            var upload = [HistoryWire.Record]()
            var uploadedIDs = [Data]()
            var uploadBytes = 0
            let size = s.historyUpload
            // Known slow before the first whole one is on the link: as after a cut-off.
            if linkPace.takeSlow() { size.wasCutOff(asked: size.rows) }
            var most = isOnlyOne ? 1 : size.rows
            let areSinglesSpent = most == 1 && !isOnlyOne && s.historySingles.isSpent(at: .now)
            if areSinglesSpent, !s.historySingles.isOneNext { most = FixedChoices.messagesHistorySmallBatch }
            // Read whole and sent in part: rows that cannot be sealed never fill a small upload.
            for row in rows where upload.count < most {
                guard let record = HistoryRecord.parse(row.plain), let sealed = try? keys.sealRecord(record), sealed.id == row.id else {
                    unsealable += 1
                    continue
                }
                let cost = Self.historyRecordEncodedBytes(id: sealed.id, blob: sealed.blob)
                if !upload.isEmpty, uploadBytes + cost > FixedChoices.messagesHistoryUploadBodyBytes { break }
                uploadBytes += cost
                upload.append(HistoryWire.Record(id: Wire.B64(sealed.id), blob: Wire.B64(sealed.blob)))
                uploadedIDs.append(row.id)
            }
            if !upload.isEmpty {
                s.historyHeldSince = nil
                let count = upload.count, started = ContinuousClock.now
                if most == 1 { s.historySingles.sent(at: started) }
                do {
                    // An upload that arrived though its answer was cut off goes again: the server
                    // skips the ids it has.
                    let _: HistoryWire.Uploaded = try await api.call(
                        "POST", "/v1/history/records", token: token, body: HistoryWire.Upload(records: upload),
                        onCutOff: { size.wasCutOff(asked: count) }
                    )
                    size.arrived(rows: count, after: ContinuousClock.now - started)
                    s.historySingles.isOneNext = false
                    if areSinglesSpent, size.rows == 1 { s.historyPausedUntil = .now + .seconds(config.historyBatchPause) }
                } catch {
                    handleSessionError(error, token: token)
                    var pause: TimeInterval?
                    // Cut off: a smaller one follows by itself, once what the phone still sends of
                    // this one is gone. One that cannot get smaller waits for the next batch or
                    // connect.
                    if case .transport = error, size.rows < count {
                        pause = config.historyCutPause
                        s.historySingles.isOneNext = areSinglesSpent
                    } else if case .http(429, _, _, let retryAfter) = error {
                        pause = historyLimitWait(retryAfter)
                    }
                    if let pause {
                        s.historyPausedUntil = .now + .seconds(pause)
                        scheduleHistoryFlush(after: pause)
                    }
                    if error.code == "history_full" { Self.log.error("history log full on the server") }
                    return
                }
            }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
            if !uploadedIDs.isEmpty {
                let sentIDs = uploadedIDs
                if case .failure(let error) = await writeStore.attemptReporting("messages.historySent", { db -> Void in
                    for id in sentIDs { try db.execute(sql: "DELETE FROM history_out WHERE record_id = ?", arguments: [id]) }
                }) {
                    retryHistoryAfterWriteFailure(flush: true, error: error)
                    return
                }
                if historyStoreFileGone(writeStore) {
                    retryHistoryAfterWriteFailure(flush: true, error: HistoryStoreGone())
                    return
                }
            }
        }
        if unsealable > 0 { Self.log.error("history: \(unsealable) records could not be sealed") }
        if isMoreLeft { scheduleHistoryFlush() }
        if forgetsOK, historyStoreFileGone(scope?.store) {
            retryHistoryAfterWriteFailure(flush: true, error: HistoryStoreGone())
            return
        }
        if forgetsOK { scope?.historyRetry.succeeded(.flush) }
    }

    /// Sends any leftovers kept for the live session's token id, and, when the session is bound,
    /// the account's `later-<account>.json`.
    private func flushCurrentSessionLeftovers() async {
        guard !flushingSessionLeftovers else { return }
        guard let s = scope,
              s.live,
              !signOutQuarantined,
              let stored = s.stored,
              !stored.invalid,
              !stored.banned,
              let currentToken = s.token,
              let rawToken = Base64URL.decode(currentToken),
              let tokenID = AccountLifecycle.tokenID(of: rawToken),
              tokenID == stored.tokenID.flatMap(Hex.decode).flatMap(ID16.init)
        else { return }
        let liveAccount = (stored.enrolled && s.own != nil) ? ID16(uuidString: stored.accountID) : nil
        let hasTokenLeftovers = hasLeftovers(tokenID)
        let hasAccountLater = liveAccount.map { hasLaterLeftovers($0) } ?? false
        guard hasTokenLeftovers || hasAccountLater else { return }

        flushingSessionLeftovers = true
        defer { flushingSessionLeftovers = false }

        if hasTokenLeftovers {
            await flushTokenSessionLeftovers(s: s, stored: stored, currentToken: currentToken, tokenID: tokenID)
        }
        if let liveAccount, hasAccountLater {
            await flushAccountLaterLeftovers(s: s, account: liveAccount, currentToken: currentToken)
        }
    }

    /// `signout-<tokenID>.json` of the live session. Settings and profile go only when `liveOwned
    /// == true`; otherwise they stay in the file for a later Sign Out to replace.
    private func flushTokenSessionLeftovers(
        s: AccountSession,
        stored: StoredSession,
        currentToken: String,
        tokenID: ID16
    ) async {
        let loaded: SignOutLeftovers
        do {
            guard let read = try readLeftovers(tokenID) else { return }
            loaded = read
        } catch {
            Self.logFailure("messages.historyLeftovers", error)
            return
        }
        guard loaded.account == stored.accountID else { return }

        let sendSettingsAndProfile = loaded.liveOwned == true
        var sending = loaded
        if !sendSettingsAndProfile {
            sending.settings = []
            sending.settingsKnown = nil
            sending.profile = nil
        }
        guard !sending.isEmpty else { return }

        let outcome = await flushLeftoversOutcome(&sending, token: currentToken)
        if outcome == .sessionEnded {
            sending.records = []
            sending.forget = []
            sending.settings = []
            sending.settingsKnown = nil
            sending.profile = nil
        }
        let sent = (outcome == .done || outcome == .sessionEnded)

        // Only while this exact live session still owns the file.
        guard s.live,
              current.key == s.key,
              s.token == currentToken,
              !signOutQuarantined,
              let postStored = s.stored,
              tokenID == postStored.tokenID.flatMap(Hex.decode).flatMap(ID16.init)
        else { return }
        var remaining = loaded
        remaining.records = sent ? [] : sending.records
        remaining.forget = sent ? [] : sending.forget
        if sendSettingsAndProfile {
            remaining.settings = sent ? [] : sending.settings
            remaining.settingsKnown = sent ? nil : sending.settingsKnown
            remaining.profile = sent ? nil : sending.profile
            if remaining.settings.isEmpty && remaining.profile == nil {
                remaining.liveOwned = nil
            }
        }
        if remaining == loaded { return }
        do {
            try saveLeftovers(remaining.isEmpty ? nil : remaining, id: tokenID)
        } catch {
            Self.logFailure("messages.historyLeftovers", error)
        }
        if sendSettingsAndProfile {
            let key = s.key
            let sentSettings = !loaded.settings.isEmpty && remaining.settings.isEmpty
            let sentProfile = loaded.profile != nil && remaining.profile == nil
            if sentSettings || sentProfile {
                MessagesEngine.$bound.withValue(nil) {
                    LifecycleGateContext.$heldEngines.withValue([]) {
                        _ = Task { [weak self] in
                            guard let self else { return }
                            await self.inSession(key) {
                                if sentSettings { await self.syncSettings() }
                                if sentProfile { await self.syncProfile(force: true) }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Only when the live session is bound and belongs to `account`: never sent with another
    /// account's token.
    private func flushAccountLaterLeftovers(
        s: AccountSession,
        account: ID16,
        currentToken: String
    ) async {
        guard s.live,
              current.key == s.key,
              s.token == currentToken,
              !signOutQuarantined,
              let stored = s.stored,
              stored.enrolled,
              !stored.invalid,
              !stored.banned,
              let rawToken = Base64URL.decode(currentToken),
              let tokenID = AccountLifecycle.tokenID(of: rawToken),
              let expectedTokenID = stored.tokenID.flatMap(Hex.decode).flatMap(ID16.init),
              tokenID == expectedTokenID,
              let own = s.own,
              own.account == account,
              ID16(uuidString: stored.accountID) == account
        else { return }

        let loaded: SignOutLeftovers
        do {
            guard let read = try readLaterLeftovers(account) else { return }
            loaded = read
        } catch {
            Self.logFailure("messages.historyLeftovers", error)
            return
        }
        guard ID16(uuidString: loaded.account) == account else { return }

        var sending = loaded
        sending.settings = []
        sending.settingsKnown = nil
        sending.profile = nil
        sending.liveOwned = nil
        guard !sending.isEmpty else { return }

        let outcome = await flushLeftoversOutcome(&sending, token: currentToken)

        // Only while this exact live session still owns the file.
        guard s.live,
              current.key == s.key,
              s.token == currentToken,
              !signOutQuarantined,
              let postStored = s.stored,
              postStored.enrolled,
              !postStored.invalid,
              !postStored.banned,
              let postRawToken = Base64URL.decode(currentToken),
              let postTokenID = AccountLifecycle.tokenID(of: postRawToken),
              let postExpectedTokenID = postStored.tokenID.flatMap(Hex.decode).flatMap(ID16.init),
              postTokenID == postExpectedTokenID,
              ID16(uuidString: postStored.accountID) == account,
              s.own?.account == account
        else { return }

        let remainingRecords = outcome == .done ? [] : sending.records
        let remainingForget = outcome == .done ? [] : sending.forget
        let sentRecordIDs = Set(loaded.records.map(\.id)).subtracting(remainingRecords.map(\.id))
        let sentForgetIDs = Set(loaded.forget).subtracting(remainingForget)
        guard !sentRecordIDs.isEmpty || !sentForgetIDs.isEmpty else { return }

        do {
            guard var currentLater = try readLaterLeftovers(account),
                  ID16(uuidString: currentLater.account) == account
            else { return }
            currentLater.settings = []
            currentLater.settingsKnown = nil
            currentLater.profile = nil
            currentLater.liveOwned = nil
            currentLater.records.removeAll { sentRecordIDs.contains($0.id) }
            currentLater.forget.removeAll { sentForgetIDs.contains($0) }
            try saveLaterLeftovers(currentLater.isEmpty ? nil : currentLater, account: account)
        } catch {
            Self.logFailure("messages.historyLeftovers", error)
        }
    }

    /// After the server refused a write to the log as too many.
    private func historyLimitWait(_ retryAfter: TimeInterval?) -> TimeInterval {
        min(retryAfter ?? config.historyCutPause, FixedChoices.messagesHistoryLimitWait)
    }

    /// True when every forget waiting went up (or none waited); false when a read or write failed
    /// (a retry is scheduled) or the server did not take a batch (it waits for the next flush, which
    /// a refusal as too many schedules).
    private func flushForgets(_ startStore: SessionStore) async -> Bool {
        guard let s = scope else { return true }
        if !s.historyForgetAsked, let until = s.historyForgetPausedUntil, until > .now {
            scheduleHistoryFlush(after: (until - .now) / .seconds(1))
            return false
        }
        s.historyForgetAsked = false
        s.historyForgetPausedUntil = nil
        for _ in 0..<100 {
            guard s.live, let token = s.token, let readStore = s.store, startStore.sameLease(readStore) else { return true }
            let ids: [Data]
            do {
                ids = try await readStore.read { db in try Data.fetchAll(db, sql: "SELECT record_id FROM history_forget LIMIT 200") }
            } catch {
                retryHistoryAfterWriteFailure(flush: true, error: error)
                return false
            }
            guard s.live, !ids.isEmpty else { break }
            do {
                try await api.run("POST", "/v1/history/forget", token: token, body: HistoryWire.Forget(ids: ids.map { Wire.B64($0) }))
            } catch {
                handleSessionError(error, token: token)
                if case .http(429, _, _, let retryAfter) = error {
                    let wait = historyLimitWait(retryAfter)
                    s.historyForgetPausedUntil = .now + .seconds(wait)
                    scheduleHistoryFlush(after: wait)
                }
                // No answer, a 5xx other than 507, a session or rate refusal: the batch waits for
                // the next flush. A refusal of the batch itself (507 from an older server whose
                // forgotten-id budget is spent; a malformed batch) would last forever: it is
                // dropped and logged, so it never holds back the forgets after it.
                let status = error.status ?? 0
                let refused = error.code == "history_full" || ((400..<500).contains(status) && ![401, 403, 408, 429].contains(status))
                guard refused else { return false }
                Self.log.error("history: a forget batch was refused (\(Self.publicCode(error.code), privacy: .public)); dropped")
            }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return true }
            // Lost, the same ids are forgotten again later; this flush stops.
            if case .failure(let error) = await writeStore.attemptReporting("messages.historyForgotten", { db -> Void in
                for id in ids { try db.execute(sql: "DELETE FROM history_forget WHERE record_id = ?", arguments: [id]) }
            }) {
                retryHistoryAfterWriteFailure(flush: true, error: error)
                return false
            }
            if historyStoreFileGone(writeStore) {
                retryHistoryAfterWriteFailure(flush: true, error: HistoryStoreGone())
                return false
            }
        }
        return true
    }

    /// Takes the words of erased messages off the server's copy: their envelope and snapshot
    /// records. Lost, the words stay in the server's log (sealed): callers whose targets come from
    /// a transaction call `noteForget` inside it instead, so the erase and this commit together.
    func forget(_ targets: [ForgetTarget]) async {
        guard let store, !targets.isEmpty else { return }
        let keys = accountDataKeys()
        guard await store.attempt("messages.forget", { db -> Void in try Self.noteForget(targets, keys: keys, in: db) }) != nil else { return }
        Task { await self.flushHistory() }
    }

    /// In the transaction that erased the messages.
    nonisolated static func noteForget(_ targets: [ForgetTarget], keys: AccountData.Keys?, in db: Database) throws {
        guard !targets.isEmpty, let keys else { return }
        var ids = [Data]()
        for t in targets {
            ids.append(keys.snapshotRecordID(conversation: t.conversation, author: t.author, client: t.client))
            if let seq = t.seq, let device = t.device {
                ids.append(keys.envelopeRecordID(conversation: t.conversation, seq: seq, sender: t.author, senderDevice: device, client: t.client))
            }
        }
        let refs = targets.map { Self.historyTarget($0.conversation, $0.author, $0.client) }
        // The records of its edits carry its words too.
        var all = ids
        for target in refs {
            all += try Data.fetchAll(db, sql: "SELECT record_id FROM history_ref WHERE target = ?", arguments: [target])
            try db.execute(sql: "DELETE FROM history_ref WHERE target = ?", arguments: [target])
        }
        for id in all {
            try db.execute(sql: "DELETE FROM history_out WHERE record_id = ?", arguments: [id])
            try db.execute(sql: "INSERT OR IGNORE INTO history_forget (record_id) VALUES (?)", arguments: [id])
        }
    }

    /// Up to `through`, read before they are deleted.
    nonisolated static func forgetTargets(_ conversationRow: Int64, server: ID16, through: UInt64?, in db: Database) throws -> [ForgetTarget] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT m.seq, m.author_device, m.client_id, c.account_id FROM message m JOIN contact c ON c.id = m.author_id
                WHERE m.conversation_id = ? AND (? IS NULL OR m.seq IS NULL OR m.seq <= ?)
                """,
            arguments: [conversationRow, through.map { Int64($0) }, through.map { Int64($0) }]
        ).compactMap { r in
            guard let author = ID16(uuidString: r["account_id"] as String), let client = ID16(blob: r["client_id"] as Data) else { return nil }
            return ForgetTarget(
                conversation: server, seq: (r["seq"] as Int64?).map { UInt64($0) }, author: author,
                device: (r["author_device"] as String?).flatMap(ID16.init(uuidString:)), client: client
            )
        }
    }

    // MARK: Delete for me

    /// `seq` is 0 if the message had none.
    struct DeletedEntry: Sendable, Hashable {
        let conversation: ID16
        let author: ID16
        let client: ID16
        let seq: UInt64
        let at: UInt64

        /// `message_deleted.target`.
        var target: Data { MessagesEngine.historyTarget(conversation, author, client) }
        var record: HistoryRecord { .deleted(.init(conversation: conversation, seq: seq, at: at, author: author, client: client)) }
    }

    /// The row goes with what waited for it, and its name stays, so neither the queue, the history
    /// log nor a placeholder brings it back. Returns its words to forget.
    nonisolated static func deleteForMe(_ entry: DeletedEntry, in db: Database) throws -> ForgetTarget? {
        try db.execute(
            sql: "INSERT INTO message_deleted (target, seq, at) VALUES (?, ?, ?) ON CONFLICT(target) DO UPDATE SET seq = max(seq, excluded.seq)",
            arguments: [entry.target, Int64(entry.seq), Int64(entry.at)]
        )
        guard let conversationRow = try db.conversationRowID(entry.conversation),
              let authorRow = try db.int("SELECT id FROM contact WHERE account_id = ?", [entry.author.uuidString])
        else { return nil }
        try db.execute(
            sql: "DELETE FROM pending_effect WHERE conversation_id = ? AND target_author_id = ? AND target_client_id = ?",
            arguments: [conversationRow, authorRow, entry.client.bytes]
        )
        guard let row = try Row.fetchOne(
            db, sql: "SELECT id, seq, author_device FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?",
            arguments: [conversationRow, authorRow, entry.client.bytes]
        ) else {
            try forgetEdits(of: entry.target, in: db)
            return nil
        }
        try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [row["id"] as Int64])
        try dropUnanswered(entry.client, answered: false, in: db)
        try recountUnread(conversationRow, in: db)
        try relist(conversationRow, in: db)
        return ForgetTarget(
            conversation: entry.conversation, seq: (row["seq"] as Int64?).map { UInt64($0) }, author: entry.author,
            device: (row["author_device"] as String?).flatMap(ID16.init(uuidString:)), client: entry.client
        )
    }

    nonisolated static func isDeletedForMe(_ conversation: ID16, _ author: ID16, _ client: ID16, in db: Database) throws -> Bool {
        try db.int("SELECT 1 FROM message_deleted WHERE target = ?", [historyTarget(conversation, author, client)]) != nil
    }

    /// A deleted conversation covers its messages' deletions: their names go (`cleared_seq` keeps
    /// them gone). One without a `seq` stays.
    nonisolated static func retireDeletions(_ conversation: ID16, through: UInt64, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM message_deleted WHERE substr(target, 1, 16) = ? AND seq > 0 AND seq <= ?",
            arguments: [conversation.bytes, Int64(through)]
        )
    }

    /// A log restored to an earlier point lost the deletions written after it: this phone sends up
    /// again every deletion it holds (one id each, so a copy already there costs nothing). `then`:
    /// the mark that asked for it moves in the same transaction, so a failed write keeps it and the
    /// next pass sends them again. Nil when done, or the write error.
    @discardableResult
    private func resendDeletions(_ keys: AccountData.Keys, then: @escaping @Sendable (Database) throws -> Void = { _ in }) async -> (any Error)? {
        let now = Int64(nowMs)
        guard let store else { return nil }
        if case .failure(let error) = await store.attemptReporting("messages.resendDeletions", { db -> Void in
            for r in try Row.fetchAll(db, sql: "SELECT target, seq, at FROM message_deleted") {
                let target: Data = r["target"]
                guard target.count == 48, let c = ID16(blob: target.prefix(16)), let a = ID16(blob: target.dropFirst(16).prefix(16)),
                      let k = ID16(blob: target.suffix(16))
                else { continue }
                let entry = DeletedEntry(conversation: c, author: a, client: k, seq: UInt64(r["seq"] as Int64), at: UInt64(r["at"] as Int64))
                guard let plain = try? entry.record.plaintext() else { continue }
                try db.execute(
                    sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)",
                    arguments: [keys.recordID(of: entry.record), plain, now]
                )
            }
            try then(db)
        }) { return error }
        scheduleHistoryFlush()
        return nil
    }

    /// Once after an upgrade from a build that skipped deletion records (`m10.deleted-for-me`): the
    /// log is read again from the start for kind 4 only. Resumes where it stopped. False when a
    /// store read or write failed and a retry is scheduled.
    private func rescanDeletions(_ keys: AccountData.Keys, touched: inout Set<ID16>) async -> Bool {
        guard let s = scope, let startStore = s.store else { return true }
        do {
            #if DEBUG
            if historyRescanFlagReadFailuresRemaining > 0 {
                historyRescanFlagReadFailuresRemaining -= 1
                throw DatabaseError(resultCode: SQLITE_BUSY)
            }
            #endif
            let flag = try await startStore.read { db in try db.engineValue("history.rescan-deletions") }
            guard flag != nil else { return true }
        } catch {
            retryHistoryAfterWriteFailure(flush: false, error: error)
            return false
        }
        var hasMoved = false, unreached = 0
        for _ in 0..<config.historyPagesPerPass {
            await letTextsGoFirst(s, store: startStore)
            guard s.live, let token = s.token, let readStore = s.store, startStore.sameLease(readStore) else { return true }
            let cursor = (try? await readStore.read { db in
                (try db.engineValue("history.rescan-cursor")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
            }) ?? 0
            let page: HistoryWire.Page
            let asked = HistoryAsk(s.historyPage)
            s.historyPageAsked = .now
            do {
                page = try await api.page(
                    "/v1/history/records?after=\(cursor)&limit=", size: s.historyPage, ask: pagePace.historyPage, pace: pagePace, token: token
                )
                if pagePace.isSlow { endQueueHolds() }
            } catch {
                if pagePace.isSlow { endQueueHolds() }
                if await goesAgain(s, after: asked, unreached: &unreached) { continue }
                // Refused as too many: the read-limit retry runs the pass again.
                if historyReadLimited(error) { return false }
                handleSessionError(error, token: token)
                return true
            }
            unreached = 0
            guard s.live, s.token == token, startStore.sameLease(s.store) else { return true }
            for stored in page.records {
                guard case .record(.deleted(let d)) = keys.openRecord(id: stored.id.data, blob: stored.blob.data) else { continue }
                // Not stored: the rescan stops before this page and starts it again next time.
                do {
                    if try await applyDeleted(d, id: stored.id.data) { touched.insert(d.conversation) }
                } catch {
                    retryHistoryAfterWriteFailure(flush: false, error: error)
                    await publishHistory(touched)
                    return false
                }
            }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return true }
            let through = page.records.last?.pos ?? cursor
            let done = page.records.isEmpty || through >= page.head
            // Not stored: this pass stops rather than reading the same page again and again.
            if case .failure(let error) = await writeStore.attemptReporting("messages.rescanCursor", { db -> Void in
                if done {
                    try db.setEngineValue("history.rescan-deletions", nil)
                    try db.setEngineValue("history.rescan-cursor", nil)
                } else {
                    try db.setEngineValue("history.rescan-cursor", Data(String(through).utf8))
                }
            }) {
                retryHistoryAfterWriteFailure(flush: false, error: error)
                await publishHistory(touched)
                return false
            }
            if done {
                await publishHistory(touched)
                return true
            }
            hasMoved = true
        }
        await publishHistory(touched)
        // As in `readHistoryPages`.
        if hasMoved { s.historyReadAgain = true }
        return false
    }

    /// Applied whether or not the conversation is here yet. It needs no sender check: only the
    /// account's devices can seal under its history key. Throws when it could not be stored: the
    /// record waits where it is in the log.
    func applyDeleted(_ d: HistoryRecord.Deleted, id: Data) async throws -> Bool {
        guard let store else { return false }
        let entry = DeletedEntry(conversation: d.conversation, author: d.author, client: d.client, seq: d.seq, at: d.at)
        let keys = accountDataKeys()
        let deleted = try await store.write("messages.historyDeleted") { db -> Bool in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
            // A deleted conversation already covers it.
            if entry.seq > 0, let cleared = try db.int("SELECT cleared_seq FROM conversation WHERE server_id = ?", [d.conversation.uuidString]),
               entry.seq <= UInt64(cleared) {
                return false
            }
            guard let target = try Self.deleteForMe(entry, in: db) else { return false }
            try Self.noteForget([target], keys: keys, in: db)
            return true
        }
        guard deleted else { return false }
        // Right after the commit, before cleanup or `publishHistory`.
        emit(.messagesCommitted(
            conversationIDs: [d.conversation.uuidString],
            removedMessages: Self.removedMessageUUIDs([d.conversation: [d.client]])
        ))
        if let hook = applyAfterCommit { await hook() }
        Task { await self.flushHistory() }
        await cancelOrphanedUploads()
        await sweepAttachmentFiles()
        return true
    }

    // MARK: History from before the log

    /// Messages stored before the log existed go up once as snapshot records, a batch per run
    /// (protocol §9C "Snapshots").
    private func seedHistory(_ keys: AccountData.Keys, store: SessionStore) async {
        let now = Int64(nowMs)
        for _ in 0..<1000 {
            // Lost, the seeding stops here and goes on at the next run.
            let more = (await store.attempt("messages.historySeed") { db -> Bool in
                let ids = try Int64.fetchAll(db, sql: "SELECT message_id FROM history_seed ORDER BY message_id LIMIT 100")
                guard !ids.isEmpty else { return false }
                for id in ids {
                    try db.execute(sql: "DELETE FROM history_seed WHERE message_id = ?", arguments: [id])
                    guard let record = try Self.seedRecord(of: id, in: db), let plain = try? record.plaintext() else { continue }
                    let recordID = keys.recordID(of: record)
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)", arguments: [recordID, plain, now]
                    )
                    try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [recordID])
                }
                return true
            }) ?? false
            if !more { return }
        }
    }

    /// A stored message's snapshot, or for an unsent one only its place (`HistoryRecord.Unsent`,
    /// never words). Nil for a message without a place.
    nonisolated static func seedRecord(of messageID: Int64, in db: Database) throws -> HistoryRecord? {
        if let s = try snapshot(of: messageID, in: db) { return .snapshot(s) }
        guard let r = try Row.fetchOne(
            db,
            sql: """
                SELECT m.seq, m.server_at, m.sent_at, m.client_id, c.server_id, a.account_id AS author FROM message m
                JOIN conversation c ON c.id = m.conversation_id JOIN contact a ON a.id = m.author_id WHERE m.id = ? AND m.state = ?
                """,
            arguments: [messageID, StoredMessageState.unsent.rawValue]
        ), let seq = r["seq"] as Int64?, let conversation = ID16(uuidString: r["server_id"] as String),
              let author = ID16(uuidString: r["author"] as String), let client = ID16(blob: r["client_id"] as Data)
        else { return nil }
        let at = UInt64((r["server_at"] as Int64?) ?? (r["sent_at"] as Int64))
        return .unsent(.init(conversation: conversation, seq: UInt64(seq), at: at, author: author, client: client))
    }

    nonisolated static func snapshot(of messageID: Int64, in db: Database) throws -> HistoryRecord.Snapshot? {
        guard let r = try Row.fetchOne(
            db,
            sql: """
                SELECT m.*, c.server_id, a.account_id AS author, ra.account_id AS reply_author FROM message m
                JOIN conversation c ON c.id = m.conversation_id JOIN contact a ON a.id = m.author_id
                LEFT JOIN contact ra ON ra.id = m.reply_to_author_id WHERE m.id = ?
                """,
            arguments: [messageID]
        ), let seq = r["seq"] as Int64?, let conversation = ID16(uuidString: r["server_id"] as String),
              let author = ID16(uuidString: r["author"] as String), let client = ID16(blob: r["client_id"] as Data),
              (r["state"] as Int64) != StoredMessageState.unsent.rawValue
        else { return nil }
        let reactions = try Row.fetchAll(
            db, sql: "SELECT c.account_id, r.emoji, r.client_id, r.seq, r.sent_at FROM reaction r JOIN contact c ON c.id = r.reactor_id WHERE r.message_id = ?",
            arguments: [messageID]
        ).map {
            HistorySnapshot.Reaction(
                account: $0["account_id"], emoji: $0["emoji"], client: ID16(blob: $0["client_id"] as Data)?.uuidString ?? "",
                seq: $0["seq"], sentAt: $0["sent_at"]
            )
        }
        let s = HistorySnapshot(
            kind: r["kind"], sentAt: r["sent_at"], body: r["body"], cardURL: r["card_url"], cardTitle: r["card_title"],
            cardCaption: r["card_caption"], cardAuthor: r["card_author"], cardData: r["card_data"],
            replyClient: ID16(blob: r["reply_to_client_id"] as Data?)?.uuidString, replyAuthor: r["reply_author"],
            editCount: r["edit_count"], editedAt: r["edited_at"], lastEffectSeq: r["last_effect_seq"],
            delivered: (r["delivered"] as Int64) == 1, read: (r["read"] as Int64) == 1, reactions: reactions,
            mentionRanges: r["mentions"]
        )
        guard let json = try? JSONEncoder().encode(s) else { return nil }
        return HistoryRecord.Snapshot(
            conversation: conversation, seq: UInt64(seq), at: UInt64((r["server_at"] as Int64?) ?? (r["sent_at"] as Int64)),
            author: author, client: client, json: json
        )
    }

    // MARK: Reading

    /// Reads the log from this device's cursor to its head and applies what is new. Runs after
    /// every queue catch-up and on the stream's `history` event. Like `flushHistory`, it returns
    /// once a pass that began after the call has ended: true when that pass read the log to its
    /// head.
    @discardableResult
    func readHistory() async -> Bool {
        guard let s = scope else { return false }
        if s.historyRetry.stopped { return false }
        let key = s.key
        if s.historyReading {
            s.historyReadAgain = true
            if HistoryPass.reading { return false }
            let pass = s.historyReadPasses &+ 1
            return await withCheckedContinuation { s.historyReadWaiters.append((pass: pass, done: $0)) }
        }
        s.historyReading = true
        return await Self.$bound.withValue(key) {
            var complete = false, reachedEnd = false
            if s.historyRetry.first.isOwed {
                s.historyRetry.first.began()
                emitHistoryState()
            }
            repeat {
                guard let s = scope else { return false }
                s.historyReadAgain = false
                s.historyReadPasses &+= 1
                let hadQueue = s.historyRetry.first.hasQueue
                complete = await HistoryPass.$reading.withValue(true) { await readHistoryOnce() }
                guard let s = scope else { return false }
                if complete, hadQueue { reachedEnd = true }
                let pass = s.historyReadPasses
                let stop = s.historyRetry.stopped
                let ended = stop ? s.historyReadWaiters : s.historyReadWaiters.filter { $0.pass <= pass }
                if stop {
                    s.historyReadWaiters.removeAll()
                    s.historyReadAgain = false
                } else {
                    s.historyReadWaiters.removeAll { $0.pass <= pass }
                }
                for waiter in ended { waiter.done.resume(returning: waiter.pass <= pass ? complete : false) }
            } while scope?.historyReadAgain == true && scope?.historyRetry.stopped != true
            scope?.historyReading = false
            await settleFirstHistory(reachedEnd: reachedEnd, isComplete: complete)
            return complete
        }
    }

    func emitHistoryState() {
        guard let s = scope else { return }
        emit(.history(s.historyRetry.firstState))
    }

    /// `reachedEnd`: one of the passes did, after the queue's end. A later one may still have failed.
    private func settleFirstHistory(reachedEnd: Bool, isComplete: Bool) async {
        guard let s = scope, s.historyRetry.first.isOwed else { return }
        if reachedEnd {
            // Lost, the next launch reads to the end once more.
            await s.store?.attempt("messages.firstHistory") { db -> Void in try db.setEngineValue(FirstHistoryRead.key, nil) }
            guard s.live else { return }
            s.historyRetry.first.ended()
        } else if !isComplete, !s.historyRetry.pending.contains(.read), !s.historyReadLimit.pending {
            s.historyRetry.first.stopped()
        }
        emitHistoryState()
    }

    private func readHistoryOnce() async -> Bool {
        guard let store, let keys = accountDataKeys() else { return false }
        historyRefreshed = []
        await expireParkedEffects()
        var touched = Set<ID16>()
        // A pass stops at a record whose outcome is unknown (no answer); what it applied so far is
        // counted either way.
        let complete = await readHistoryPages(keys, store: store, touched: &touched)
        var rescanOK = true
        if complete { rescanOK = await rescanDeletions(keys, touched: &touched) }
        await recountRestored(touched)
        if complete && rescanOK {
            scope?.historyRetry.succeeded(.read)
            scope?.historyReadLimit.reset()
        }
        return complete && rescanOK
    }

    /// Before a history page on a slow link: the last one is some time ago, and no text is on its way
    /// in or out, waited for up to `historyHoldLimit`.
    private func letTextsGoFirst(_ s: AccountSession, store: SessionStore) async {
        guard pagePace.historyPage.bytes != nil else { return }
        if let last = s.historyPageAsked {
            try? await Task.sleep(until: last + .seconds(config.historyPageGap), clock: .continuous)
        }
        let limit = ContinuousClock.now + .seconds(config.historyHoldLimit)
        while s.live, !Task.isCancelled, ContinuousClock.now < limit {
            var waits = queueDrains > 0
            if !waits { waits = await isTextFirst(s, store: store) }
            guard waits else { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private struct HistoryAsk {
        let rows: Int, hadTime: Bool, neverConnected: Int
        init(_ size: PageSize) { (rows, hadTime, neverConnected) = (size.rows, size.needsTime, size.neverConnected) }
    }

    /// Whether a page that failed is asked for again in this pass. While the stream lives nothing
    /// else starts it after a link failure: a stream outlives a silence of under a minute
    /// (`messagesStreamSilence`). A smaller page goes now, one whose connection never came up after a
    /// short wait. `unreached`: how many of those in a row.
    private func goesAgain(_ s: AccountSession, after asked: HistoryAsk, unreached: inout Int) async -> Bool {
        let size = s.historyPage
        if size.rows < asked.rows || (size.needsTime && !asked.hadTime) { return true }
        guard size.neverConnected > asked.neverConnected, unreached < FixedChoices.messagesHistoryUnreachedTries else { return false }
        unreached += 1
        await config.sleep(Self.reconnectDelay(failures: unreached, random: config.random()))
        return s.live && !Task.isCancelled
    }

    /// The parked records first, then the log. False when it stopped at a record that must wait.
    private func readHistoryPages(_ keys: AccountData.Keys, store: SessionStore, touched: inout Set<ID16>) async -> Bool {
        guard let s = scope else { return false }
        // Refused as too many: only the waiting retry's pass asks the server again (the parked
        // records' device-list fetches included).
        guard !s.historyReadLimit.pending else { return false }
        guard await drainHistoryInbox(keys, touched: &touched), await drainHistoryWait(keys, touched: &touched) else { return false }
        guard s.live, store.sameLease(s.store) else { return false }
        // After a re-enrollment (a restored server), this phone's deletions go up again.
        if ((try? await store.read { db in try db.engineValue("history.resend-deletions") }) ?? nil) != nil {
            if let error = await resendDeletions(keys, then: { db in
                try db.setEngineValue("history.resend-deletions", nil)
                try db.setEngineValue(FirstHistoryRead.key, Data([1]))
            }) {
                retryHistoryAfterWriteFailure(flush: false, error: error)
                return false
            }
        }
        var hasMoved = false, unreached = 0
        for _ in 0..<config.historyPagesPerPass {
            await letTextsGoFirst(s, store: store)
            guard s.live, let token = s.token, store.sameLease(s.store) else { return false }
            let cursor = (try? await store.read { db in
                (try db.engineValue("history.cursor")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
            }) ?? 0
            let page: HistoryWire.Page
            let asked = HistoryAsk(s.historyPage)
            s.historyPageAsked = .now
            do {
                page = try await api.page(
                    "/v1/history/records?after=\(cursor)&limit=", size: s.historyPage, ask: pagePace.historyPage, pace: pagePace, token: token
                )
                if pagePace.isSlow { endQueueHolds() }
            } catch {
                if pagePace.isSlow { endQueueHolds() }
                if await goesAgain(s, after: asked, unreached: &unreached) { continue }
                if !historyReadLimited(error) { handleSessionError(error, token: token) }
                return false
            }
            unreached = 0
            guard s.live, s.token == token, store.sameLease(s.store) else { return false }
            // The log was restored to an earlier point (operations 7.4): read it again from the
            // start. Records already applied are skipped by id.
            if page.head < cursor {
                Self.log.error("history log is behind this device: reading it again")
                // The cursor, the restored log's own trim point (from 0) and this phone's deletions
                // in one transaction, so a stop between them never keeps the old floor. Lost, the
                // next pass finds the log behind again.
                if let error = await resendDeletions(keys, then: { db in
                    try db.setEngineValue("history.cursor", Data("0".utf8))
                    try db.setEngineValue("history.floor", nil)
                }) {
                    retryHistoryAfterWriteFailure(flush: false, error: error)
                    return false
                }
                continue
            }
            // The log's trim passed records this phone had not seen trimmed before: deletion
            // records may be among them, so this phone's go up again. A deletion stays while any
            // phone of the account keeps it.
            let floor = (try? await store.read { db in
                (try db.engineValue("history.floor")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
            }) ?? 0
            if page.floor > floor {
                // The new floor is kept only with the deletions that answer it.
                let newFloor = Data(String(page.floor).utf8)
                if let error = await resendDeletions(keys, then: { db in try db.setEngineValue("history.floor", newFloor) }) {
                    retryHistoryAfterWriteFailure(flush: false, error: error)
                    return false
                }
            }
            guard !page.records.isEmpty else { return true }
            let ids = page.records.map(\.id.data)
            let seen: Set<Data>
            do {
                seen = try await store.read { db in
                    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                    return try Data.fetchSet(
                        db, sql: "SELECT record_id FROM history_seen WHERE record_id IN (\(placeholders))",
                        arguments: StatementArguments(ids)
                    )
                }
            } catch {
                let e = error as NSError
                Self.log.error("history preload waits: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                if error is DatabaseError { retryHistoryAfterWriteFailure(flush: false, error: error) }
                await publishHistory(touched)
                return false
            }
            guard s.live, s.token == token, store.sameLease(s.store) else { return false }

            enum Preopened {
                case seen
                case opened(HistoryOpened)
            }
            var preopened: [Preopened] = []
            preopened.reserveCapacity(page.records.count)
            var pageConversationIDs = Set<String>()
            for stored in page.records {
                if seen.contains(stored.id.data) {
                    preopened.append(.seen)
                } else {
                    let opened = keys.openRecord(id: stored.id.data, blob: stored.blob.data)
                    preopened.append(.opened(opened))
                    if case .record(let record) = opened {
                        switch record {
                        case .envelope(let e): pageConversationIDs.insert(e.conversation.uuidString)
                        case .snapshot(let snap): pageConversationIDs.insert(snap.conversation.uuidString)
                        case .deleted, .unsent: break
                        }
                    }
                }
            }

            let knownConversations: Set<String>
            if pageConversationIDs.isEmpty {
                knownConversations = []
            } else {
                let convList = Array(pageConversationIDs)
                do {
                    knownConversations = try await store.read { db in
                        let placeholders = Array(repeating: "?", count: convList.count).joined(separator: ",")
                        return try String.fetchSet(
                            db, sql: "SELECT server_id FROM conversation WHERE server_id IN (\(placeholders))",
                            arguments: StatementArguments(convList)
                        )
                    }
                } catch {
                    let e = error as NSError
                    Self.log.error("history preload waits: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                    if error is DatabaseError { retryHistoryAfterWriteFailure(flush: false, error: error) }
                    await publishHistory(touched)
                    return false
                }
            }
            guard s.live, s.token == token, store.sameLease(s.store) else { return false }

            enum BatchOp: Sendable {
                case markSeen(Data)
                case inbox(id: Data, conversation: String, seq: Int64, plain: Data, now: Int64)
                case envelope(PreparedApply, conversation: ID16)
                case snapshot(id: Data, snap: HistoryRecord.Snapshot, value: HistorySnapshot, ownAccount: ID16, now: UInt64, keys: AccountData.Keys)
            }
            enum BatchOutcome: Sendable {
                case none
                case envelope(PreparedApply, ApplyResult, ID16)
                case snapshot(HistoryRecord.Snapshot, changed: Bool, forgetCopy: Bool, removedLink: Bool)
            }

            var batch: [BatchOp] = []
            var stagedThrough = cursor
            var committedThrough = cursor
            var savedCursor = cursor
            let canBatch = applyAfterCommit == nil && applyAfterWrite == nil
            let batchCountdownAccountTag = s.own.flatMap { CountdownAccountTag.make(account: $0.account, readingFrom: config.secrets) }

            func flushBatch(_ ops: [BatchOp], upTo targetCursor: UInt64) async throws -> Set<ID16> {
                guard !ops.isEmpty else { return [] }
                guard s.live, s.token == token, store.sameLease(s.store) else { throw StoreRetired() }
                let parkedOwn = s.own
                let parkedShownName = ownShownName
                let parkedNow = nowMs
                let parkedWaits = waitsSQL()
                let parkedTeam = config.plainTeam
                let parkedTeamKey = config.plainTeamKey
                let parkedGate = teamLogGate
                #if DEBUG
                let beforeCommitHook = historyBatchBeforeCommitForTest
                #endif
                let outcomes = try await store.write("messages.historyBatch") { db -> [BatchOutcome] in
                    var out: [BatchOutcome] = []
                    out.reserveCapacity(ops.count)
                    for op in ops {
                        switch op {
                        case .markSeen(let id):
                            try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
                            out.append(.none)
                        case .inbox(let id, let conv, let seq, let plain, let now):
                            try db.execute(
                                sql: "INSERT OR IGNORE INTO history_inbox (record_id, conversation_server_id, seq, record, received_at) VALUES (?, ?, ?, ?, ?)",
                                arguments: [id, conv, seq, plain, now]
                            )
                            try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
                            out.append(.none)
                        case .envelope(let prepared, let conv):
                            var result = try prepared.write(db)
                            let parked = result.parked
                            result.parked = []
                            out.append(.envelope(prepared, result, conv))
                            if !parked.isEmpty, let own = parkedOwn {
                                let ctx = ApplyContext(
                                    own: own, ownShownName: parkedShownName, now: parkedNow,
                                    waits: parkedWaits, keys: keys,
                                    countdownAccountTag: batchCountdownAccountTag,
                                    plainTeam: parkedTeam, plainTeamKey: parkedTeamKey, teamLogGate: parkedGate
                                )
                                for (parkedPrepared, parkedResult) in try Self.applyParkedInTransaction(parked, conversation: conv, context: ctx, in: db) {
                                    out.append(.envelope(parkedPrepared, parkedResult, conv))
                                }
                            }
                        case .snapshot(let id, let snap, let value, let ownAccount, let now, let snapKeys):
                            let (parked, forgetCopy, removedLink) = try Self.writeHistorySnapshot(
                                snap, value: value, id: id, ownAccount: ownAccount, now: now, keys: snapKeys, in: db
                            )
                            out.append(.snapshot(snap, changed: parked != nil, forgetCopy: forgetCopy, removedLink: removedLink))
                            if let parked, !parked.isEmpty, let own = parkedOwn {
                                let ctx = ApplyContext(
                                    own: own, ownShownName: parkedShownName, now: now,
                                    waits: parkedWaits, keys: snapKeys,
                                    countdownAccountTag: batchCountdownAccountTag,
                                    plainTeam: parkedTeam, plainTeamKey: parkedTeamKey, teamLogGate: parkedGate
                                )
                                for (parkedPrepared, parkedResult) in try Self.applyParkedInTransaction(parked, conversation: snap.conversation, context: ctx, in: db) {
                                    out.append(.envelope(parkedPrepared, parkedResult, snap.conversation))
                                }
                            }
                        }
                    }
                    #if DEBUG
                    if let beforeCommitHook { try beforeCommitHook() }
                    #endif
                    try db.setEngineValue("history.cursor", Data(String(targetCursor).utf8))
                    return out
                }
                // Into an unlinked file: nothing of it is kept, so none of it is told.
                if historyStoreFileGone(store) { throw HistoryStoreGone() }
                var batchTouched = Set<ID16>()
                var committed = Set<String>()
                var removed: [ID16: [ID16]] = [:]
                for outcome in outcomes {
                    switch outcome {
                    case .none: break
                    case .envelope(let prepared, let result, let conv):
                        if result.changed {
                            batchTouched.insert(conv)
                            committed.insert(conv.uuidString)
                            if case .sync(.deleteConversation(let target, _, _)) = prepared.body {
                                committed.insert(target.uuidString)
                            }
                            for (cid, ids) in result.removed {
                                removed[cid, default: []].append(contentsOf: ids)
                            }
                        }
                    case .snapshot(let snap, let changed, _, let removedLink):
                        if changed { batchTouched.insert(snap.conversation) }
                        if removedLink {
                            committed.insert(snap.conversation.uuidString)
                            removed[snap.conversation, default: []].append(snap.client)
                        }
                    }
                }
                if !committed.isEmpty {
                    emit(.messagesCommitted(conversationIDs: Array(committed), removedMessages: Self.removedMessageUUIDs(removed)))
                }
                for outcome in outcomes {
                    switch outcome {
                    case .none: break
                    case .envelope(let prepared, let result, _):
                        await finishApplyBody(prepared, result: result, emitCommitted: false)
                    case .snapshot(_, _, let forgetCopy, _):
                        if forgetCopy { Task { await self.flushHistory() } }
                    }
                }
                return batchTouched
            }

            for (stored, item) in zip(page.records, preopened) {
                switch item {
                case .seen:
                    break
                case .opened(let openedRecord):
                    switch openedRecord {
                    case .record(let record):
                        var handledInBatch = false
                        if canBatch {
                            switch record {
                            case .deleted, .unsent:
                                break
                            case .envelope(let e):
                                if !knownConversations.contains(e.conversation.uuidString) {
                                    if let plain = try? record.plaintext() {
                                        batch.append(.inbox(id: stored.id.data, conversation: e.conversation.uuidString, seq: Int64(record.seq), plain: plain, now: Int64(nowMs)))
                                        handledInBatch = true
                                    }
                                } else if let bodyJSON = try? StrictJSON.parse(e.body), let body = try? Body.parse(bodyJSON) {
                                    let isErasure: Bool = switch body {
                                    case .unsend, .sync(.deleteConversation): true
                                    default: false
                                    }
                                    if !isErasure, let key = await pin(of: e.header.senderAccount)?.historicalDeviceKey(e.header.senderDevice) {
                                        guard s.live, s.token == token, store.sameLease(s.store) else { return false }
                                        let plaintext = EnvelopePlaintext(
                                            header: e.header, headerBytes: e.headerBytes, body: e.body, sig: e.sig, bucket: MessagesRules.paddingBuckets[0]
                                        )
                                        if plaintext.isSigned(by: key) {
                                            let opened = OpenedEnvelope(
                                                plaintext: plaintext, body: body,
                                                notify: e.header.notify == .ping ? .normal : e.header.notify,
                                                mentionRanges: MessageMentions.ranges(inBody: bodyJSON)
                                            )
                                            let fields = Wire.EnvelopeFields(q: 0, seq: e.seq, at: e.at, conversationID: e.conversation, header: e.header)
                                            if let prepared = prepareApplyBody(
                                                opened, fields: fields, heldID: nil, history: HistoryApply(recordID: stored.id.data),
                                                keys: keys, countdownAccountTag: batchCountdownAccountTag
                                            ) {
                                                batch.append(.envelope(prepared, conversation: e.conversation))
                                                handledInBatch = true
                                            }
                                        } else {
                                            Self.log.error("history record skipped: signature")
                                            batch.append(.markSeen(stored.id.data))
                                            handledInBatch = true
                                        }
                                    }
                                } else {
                                    batch.append(.markSeen(stored.id.data))
                                    handledInBatch = true
                                }
                            case .snapshot(let snap):
                                if !knownConversations.contains(snap.conversation.uuidString) {
                                    if let plain = try? record.plaintext() {
                                        batch.append(.inbox(id: stored.id.data, conversation: snap.conversation.uuidString, seq: Int64(record.seq), plain: plain, now: Int64(nowMs)))
                                        handledInBatch = true
                                    }
                                } else if let own, let value = try? JSONDecoder().decode(HistorySnapshot.self, from: snap.json) {
                                    batch.append(.snapshot(id: stored.id.data, snap: snap, value: value, ownAccount: own.account, now: nowMs, keys: keys))
                                    handledInBatch = true
                                } else {
                                    batch.append(.markSeen(stored.id.data))
                                    handledInBatch = true
                                }
                            }
                        }
                        if !handledInBatch {
                            do {
                                if !batch.isEmpty {
                                    let ops = batch
                                    batch = []
                                    touched.formUnion(try await flushBatch(ops, upTo: stagedThrough))
                                    committedThrough = stagedThrough
                                    savedCursor = stagedThrough
                                }
                                if try await applyHistory(record, id: stored.id.data, keys: keys) { touched.insert(record.conversation) }
                            } catch {
                                // The cursor stays at what actually committed, never past a
                                // rolled-back batch.
                                let e = error as NSError
                                Self.log.error("history record waits: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                                let reported = error is DatabaseError || error is HistoryStoreGone
                                if reported { retryHistoryAfterWriteFailure(flush: false, error: error) }
                                if committedThrough > savedCursor, let cursorError = await saveHistoryCursor(committedThrough), !reported {
                                    retryHistoryAfterWriteFailure(flush: false, error: cursorError)
                                }
                                await publishHistory(touched)
                                return false
                            }
                        }
                    case .otherKey, .newerVersion, .unreadable:
                        Self.log.error("history record skipped: cannot open")
                        if canBatch {
                            batch.append(.markSeen(stored.id.data))
                        } else {
                            await markSeen(stored.id.data)
                        }
                    }
                }
                stagedThrough = stored.pos
                if batch.isEmpty { committedThrough = stored.pos }
            }
            var cursorError: (any Error)?
            if !batch.isEmpty {
                do {
                    let ops = batch
                    batch = []
                    touched.formUnion(try await flushBatch(ops, upTo: stagedThrough))
                    committedThrough = stagedThrough
                    savedCursor = stagedThrough
                } catch {
                    let e = error as NSError
                    Self.log.error("history record waits: \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                    let reported = error is DatabaseError || error is HistoryStoreGone
                    if reported { retryHistoryAfterWriteFailure(flush: false, error: error) }
                    if committedThrough > savedCursor, let cursorError = await saveHistoryCursor(committedThrough), !reported {
                        retryHistoryAfterWriteFailure(flush: false, error: cursorError)
                    }
                    await publishHistory(touched)
                    return false
                }
            } else if committedThrough > savedCursor {
                cursorError = await saveHistoryCursor(committedThrough)
            }
            await publishHistory(touched)
            // Not stored: this pass stops rather than reading the same page again and again.
            if let cursorError {
                retryHistoryAfterWriteFailure(flush: false, error: cursorError)
                return false
            }
            if committedThrough >= page.head { return true }
            hasMoved = true
        }
        // Not at the head yet. The next pass goes on from the saved place, unless this one got nowhere.
        if hasMoved { s.historyReadAgain = true }
        return false
    }

    /// Lost, the log is read again from the older place: what was applied is seen and skipped. Nil
    /// when saved, or the write error.
    @discardableResult
    private func saveHistoryCursor(_ pos: UInt64) async -> (any Error)? {
        guard let store else { return StoreRetired() }
        if case .failure(let error) = await store.attemptReporting("messages.historyCursor", { db -> Void in
            try db.setEngineValue("history.cursor", Data(String(pos).utf8))
        }) { return error }
        if historyStoreFileGone(store) { return HistoryStoreGone() }
        return nil
    }

    /// The store's file was removed under the engine. SQLite may still take writes into the
    /// unlinked file before it notices: nothing written there is kept, so such a write counts as a
    /// failure, and history stops until the next start. Checked after history's writes only.
    struct HistoryStoreGone: Error {}

    func historyStoreFileGone(_ store: SessionStore?) -> Bool {
        guard let directory = store?.directory, case .absent = FileRead.stat(at: directory.appending(path: "messages.sqlite")) else { return false }
        return true
    }

    /// Waits follow `messagesHistoryRetryBackoff` per pass kind, one timer each. A terminal error
    /// or a gone file stops until the next start; after the last wait, until the app comes back to
    /// the foreground.
    private func retryHistoryAfterWriteFailure(flush: Bool, error: any Error) {
        guard let s = scope else { return }
        let key = s.key
        let pass: HistoryRetry.Pass = flush ? .flush : .read
        let closed = !(s.store?.lease.isOpen ?? false)
        let fileGone: Bool
        if let directory = s.store?.directory {
            if case .absent = FileRead.stat(at: directory.appending(path: "messages.sqlite")) {
                fileGone = true
            } else {
                fileGone = false
            }
        } else {
            fileGone = false
        }
        let effectiveError: any Error = closed && !HistoryRetry.isTerminal(error, fileGone: false) ? StoreRetired() : error
        let wasStopped = s.historyRetry.stopped
        let wasTerminal = s.historyRetry.terminal
        switch s.historyRetry.failed(effectiveError, fileGone: fileGone, pass: pass) {
        case .waiting:
            break
        case .stop:
            if s.historyRetry.first.isOwed { emitHistoryState() }
            if !wasStopped || (s.historyRetry.terminal && !wasTerminal) {
                let e = effectiveError as NSError
                let code = "\(e.domain) \(e.code)"
                if s.historyRetry.terminal {
                    Self.log.error("history: writes failed (\(code, privacy: .public)); retries stop until the next start")
                } else {
                    Self.log.error("history: writes failed (\(code, privacy: .public)); retries stop until the foreground")
                }
            }
        case .retry(after: let delay):
            #if DEBUG
            historyRetryDelaysForTest.append(delay)
            #endif
            _ = Task { [weak self, sleep = config.sleep] in
                await sleep(delay)
                guard let self else { return }
                await self.historyRetryTimerFired(pass, key: key)
                await self.inSession(key) { await self.runHistoryRetry(pass) }
            }
        }
    }

    /// A 429 on a history read: the read-limit retry is scheduled.
    private func historyReadLimited(_ error: any Error) -> Bool {
        guard let limited = error as? APIError, limited.status == 429, case .http(_, _, _, let retryAfter) = limited else { return false }
        retryHistoryReadAfterLimit(retryAfter: retryAfter)
        return true
    }

    /// One read again after the wait, in the same session (`HistoryReadLimit`). Never stops history
    /// the way a failed write does: uploads go on.
    private func retryHistoryReadAfterLimit(retryAfter: TimeInterval?) {
        guard let s = scope else { return }
        guard let delay = s.historyReadLimit.refused(retryAfter: retryAfter) else { return }
        let key = s.key
        #if DEBUG
        historyReadLimitDelaysForTest.append(delay)
        #endif
        _ = Task { [weak self, sleep = config.sleep] in
            await sleep(delay)
            guard let self else { return }
            await self.historyReadLimitTimerFired(key: key)
            await self.inSession(key) { _ = await self.readHistory() }
        }
    }

    /// Cleared before `inSession`, so a refused wake never leaves reads held.
    func historyReadLimitTimerFired(key: SessionKey) {
        guard current.key == key else { return }
        current.historyReadLimit.timerFired()
    }

    /// Cleared before `inSession`, so a refused wake never sticks it.
    func historyRetryTimerFired(_ pass: HistoryRetry.Pass, key: SessionKey) {
        guard current.key == key else { return }
        current.historyRetry.timerFired(pass)
    }

    /// Runs a scheduled retry pass on the bound session.
    private func runHistoryRetry(_ pass: HistoryRetry.Pass) async {
        switch pass {
        case .flush: await flushHistory(byItself: true)
        case .read: _ = await readHistory()
        }
    }

    /// Only for a record that is skipped for good: lost, it is read and skipped again.
    private func markSeen(_ id: Data) async {
        await store?.attempt("messages.historySeen") { db -> Void in try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id]) }
    }

    private func publishHistory(_ touched: Set<ID16>) async {
        guard !touched.isEmpty else { return }
        // A mention card of a comment deleted within its window that arrives only through the log
        // is taken back now, as one from the queue is.
        await takeBackLateMentionCards()
        await publishAll()
        for c in touched { emit(.messagesChanged(conversationID: c.uuidString)) }
        notifyCountdownDrained()
    }

    /// Restored messages count as unread past the account's read position
    /// (docs/messages-account-data.md §4.4). The conversations wait in `history.recount` until a
    /// read of the positions answers, and only then are counted, so a new phone never shows old
    /// history as unread, even briefly.
    private func recountRestored(_ touched: Set<ID16>) async {
        guard let store, !touched.isEmpty else { return }
        // Lost, these conversations' unread counts are counted again at their next message.
        await store.attempt("messages.historyRecount") { db -> Void in
            let ids = Set(try Self.restoredToRecount(db).map(\.uuidString)).union(touched.map(\.uuidString)).sorted()
            try db.setEngineValue("history.recount", try JSONEncoder().encode(ids))
        }
        await refreshUnread()
    }

    /// Parked effects whose target can no longer come (storage S13.3).
    func expireParkedEffects() async {
        let cutoff = Int64(nowMs) - Int64(FixedChoices.messagesParkedEffectLife * 1000)
        await store?.attempt("messages.expireParked") { db -> Void in
            // Rows without `parked_at` go by their own age. While an envelope of the chat waits, it
            // may be the one.
            try db.execute(
                sql: """
                    DELETE FROM pending_effect WHERE ((parked_at > 0 AND parked_at < ?) OR (parked_at = 0 AND sent_at < ?)) AND NOT EXISTS (
                      SELECT 1 FROM conversation c JOIN held_envelope h ON h.conversation_server_id = c.server_id WHERE c.id = pending_effect.conversation_id)
                    """,
                arguments: [cutoff, cutoff]
            )
        }
        let nowMs = nowMs
        await store?.attempt("messages.expireUnanswered") { db -> Void in try Self.expireUnansweredSends(nowMs: nowMs, in: db) }
        // A reaction's envelope, kept for a report, goes at its 30 days, as a message's.
        let now = Int64(nowMs)
        await store?.attempt("messages.expireReactionEvidence") { db -> Void in
            try db.execute(sql: "UPDATE reaction SET evidence = NULL, keep_until = NULL WHERE keep_until <= ?", arguments: [now])
        }
    }

    /// Records whose conversation was not here when they came: applied once it is.
    private func drainHistoryInbox(_ keys: AccountData.Keys, touched: inout Set<ID16>) async -> Bool {
        guard let store else { return true }
        let rows = (try? await store.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT i.record_id, i.record FROM history_inbox i JOIN conversation c ON c.server_id = i.conversation_server_id
                    ORDER BY i.conversation_server_id, i.seq
                    """
            ).map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
        }) ?? []
        for row in rows {
            guard let record = HistoryRecord.parse(row.plain) else { continue }
            // It leaves the inbox only once applied, parked or refused for good; no answer keeps
            // it.
            do {
                if try await applyHistory(record, id: row.id, keys: keys) { touched.insert(record.conversation) }
            } catch { return false }
            // Lost, it is applied again later: seen and replay records make that a no-op.
            await store.attempt("messages.historyInboxDone") { db -> Void in try db.execute(sql: "DELETE FROM history_inbox WHERE record_id = ?", arguments: [row.id]) }
        }
        await publishHistory(touched)
        return true
    }

    /// Parked records whose sender's pin moved since (`writePin` marks them ready).
    private func drainHistoryWait(_ keys: AccountData.Keys, touched: inout Set<ID16>) async -> Bool {
        guard let store else { return true }
        let rows = (try? await store.read { db in
            try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_wait WHERE ready = 1 ORDER BY parked_at, record_id")
                .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
        }) ?? []
        for row in rows {
            guard let record = HistoryRecord.parse(row.plain) else {
                await store.attempt("messages.historyWaitUnreadable") { db -> Void in try db.execute(sql: "DELETE FROM history_wait WHERE record_id = ?", arguments: [row.id]) }
                continue
            }
            do {
                if try await applyHistory(record, id: row.id, keys: keys) { touched.insert(record.conversation) }
            } catch { return false }
            // Parked again (still not known) leaves it waiting, not ready.
            await store.attempt("messages.historyWaitDone") { db -> Void in try db.execute(sql: "DELETE FROM history_wait WHERE record_id = ? AND ready = 1", arguments: [row.id]) }
        }
        await publishHistory(touched)
        return true
    }

    /// False when it changed nothing here (seen, waiting for its conversation or its sender, a
    /// duplicate). Throws only when the outcome is unknown: the record waits where it is.
    private func applyHistory(_ record: HistoryRecord, id: Data, keys: AccountData.Keys) async throws -> Bool {
        guard let store else { return false }
        if case .deleted(let d) = record { return try await applyDeleted(d, id: id) }
        let conversation = record.conversation
        let known = (try? await store.read { db in try db.conversationRowID(conversation) }) ?? nil
        guard known != nil else {
            let plain = try? record.plaintext()
            let now = nowMs
            // Kept for its conversation, or the record waits where it is in the log.
            try await store.write("messages.historyInbox") { db -> Void in
                guard let plain else { return }
                try db.execute(
                    sql: "INSERT OR IGNORE INTO history_inbox (record_id, conversation_server_id, seq, record, received_at) VALUES (?, ?, ?, ?, ?)",
                    arguments: [id, conversation.uuidString, Int64(record.seq), plain, Int64(now)]
                )
                try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
            }
            return false
        }
        switch record {
        case .envelope(let e):
            let h = e.header
            let replayed = (try? await store.read { db in
                try Self.isReplayed(account: h.senderAccount.uuidString, device: h.senderDevice.uuidString, client: h.clientID.bytes, in: db)
            }) ?? false
            guard !replayed, let bodyJSON = try? StrictJSON.parse(e.body), let body = try? Body.parse(bodyJSON) else {
                await markSeen(id)
                return false
            }
            let plaintext = EnvelopePlaintext(header: h, headerBytes: e.headerBytes, body: e.body, sig: e.sig, bucket: MessagesRules.paddingBuckets[0])
            // The sender's own signature, under a key of its account's list chain: the account key
            // seals the log, but only the sender could have written the words.
            let isReceipt = if case .receipt = body { true } else { false }
            switch try await historySender(h.senderAccount, h.senderDevice) {
            case .key(let key):
                guard plaintext.isSigned(by: key) else {
                    Self.log.error("history record skipped: signature")
                    await markSeen(id)
                    return false
                }
            case .gone where isReceipt:
                // A receipt carries no words, and the record is the account's own (sealed under its
                // history key by the device that checked it): Delivered and Read stay the same on
                // every phone. Anything with words from an unverifiable sender is skipped.
                break
            case .gone, .never:
                Self.log.error("history record skipped: its sender's keys are gone")
                await markSeen(id)
                return false
            case .later:
                try await parkHistory(record, id: id, sender: h.senderAccount)
                return false
            }
            // A record keeps the sender's `notify`, not what the server's ping cap lowered it to:
            // read from the log, nothing counts as a mention or a reply to this account (lower,
            // never raise).
            let opened = OpenedEnvelope(
                plaintext: plaintext, body: body, notify: h.notify == .ping ? .normal : h.notify,
                mentionRanges: MessageMentions.ranges(inBody: bodyJSON)
            )
            let fields = Wire.EnvelopeFields(q: 0, seq: e.seq, at: e.at, conversationID: conversation, header: h)
            try await applyBody(opened, fields: fields, heldID: nil, history: HistoryApply(recordID: id), keys: keys)
            return true
        case .snapshot(let s):
            return try await applySnapshot(s, id: id, keys: keys)
        case .unsent(let u):
            return try await applyUnsentPlace(u, id: id, keys: keys)
        case .deleted(let d):
            return try await applyDeleted(d, id: id)
        }
    }

    /// "Message unsent" where it stood. A copy of the message this device holds loses its words, as
    /// the unsend did on the device that wrote this.
    func applyUnsentPlace(_ u: HistoryRecord.Unsent, id: Data, keys: AccountData.Keys) async throws -> Bool {
        guard let store else { return false }
        let now = nowMs
        let outcome = try await store.write("messages.historyUnsent") { db -> (changed: Bool, erased: Bool, forget: [ForgetTarget], parked: [ParkedEffect]) in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
            guard let conversation = try Row.fetchOne(db, sql: "SELECT id, cleared_seq FROM conversation WHERE server_id = ?", arguments: [u.conversation.uuidString]),
                  u.seq > UInt64(conversation["cleared_seq"] as Int64)
            else { return (false, false, [], []) }
            let conversationID: Int64 = conversation["id"]
            // Deleted for me: not even its place comes back.
            if try Self.isDeletedForMe(u.conversation, u.author, u.client, in: db) { return (false, false, [], []) }
            let author = try db.contactID(u.author, nowMs: now)
            if let message = try Row.fetchOne(
                db, sql: "SELECT id, state, seq, author_device, server_at FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?",
                arguments: [conversationID, author, u.client.bytes]
            ) {
                guard (message["state"] as Int64) != StoredMessageState.unsent.rawValue else {
                    // Its place came first from the log's copy of the unsend, which has no server
                    // time for it. This record has it, and the chat is dated by it, not by the
                    // sender's clock.
                    guard (message["server_at"] as Int64?) == nil else { return (false, false, [], []) }
                    try Self.fillServerTime(message["id"], at: Int64(u.at), conversation: conversationID, in: db)
                    return (true, false, [], [])
                }
                let target = ForgetTarget(
                    conversation: u.conversation, seq: (message["seq"] as Int64?).map { UInt64($0) }, author: u.author,
                    device: (message["author_device"] as String?).flatMap(ID16.init(uuidString:)), client: u.client
                )
                try Self.eraseMessage(message["id"], in: db)
                try Self.recountUnread(conversationID, in: db)
                try Self.noteForget([target], keys: keys, in: db)
                return (true, true, [target], [])
            }
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state)
                    VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?)
                    """,
                arguments: [
                    conversationID, author, u.client.bytes, Int64(u.seq), Int64(u.seq), Int64(Identifiers.clientIDTimestamp(u.client) ?? u.at),
                    Int64(u.at), StoredMessageKind.text.rawValue, StoredMessageState.unsent.rawValue,
                ]
            )
            try Self.bumpConversation(conversationID, seq: u.seq, unread: false, in: db)
            try Self.forgetEdits(of: Self.historyTarget(u.conversation, u.author, u.client), in: db)
            // What waited for the message finds it unsent and changes nothing, except a receipt
            // from a build without group positions, which still moves its reader to this place.
            let parked = try Row.fetchAll(
                db, sql: "SELECT id, effect, seq, target_client_id FROM pending_effect WHERE conversation_id = ? AND target_author_id = ? AND target_client_id = ? ORDER BY seq",
                arguments: [conversationID, author, u.client.bytes]
            ).map { ParkedEffect(id: $0["id"], bytes: $0["effect"], seq: UInt64($0["seq"] as Int64), target: $0["target_client_id"]) }
            return (true, false, [], parked)
        }
        if outcome.changed {
            // Right after the commit, before parked effects or `publishHistory`.
            let removed = outcome.erased ? Self.removedMessageUUIDs([u.conversation: [u.client]]) : [:]
            emit(.messagesCommitted(conversationIDs: [u.conversation.uuidString], removedMessages: removed))
            if let hook = applyAfterCommit { await hook() }
        }
        if !outcome.parked.isEmpty { await applyParked(outcome.parked, conversation: u.conversation) }
        if !outcome.forget.isEmpty { Task { await self.flushHistory() } }
        return outcome.changed
    }

    /// Keeps a record whose sender's key is not settled yet; seen, so the log is not read for it
    /// again. `writePin` makes it ready when the sender's pin moves. Throws when it could not be
    /// kept: the record waits where it is in the log.
    private func parkHistory(_ record: HistoryRecord, id: Data, sender: ID16) async throws {
        guard let store, let plain = try? record.plaintext() else { return }
        let now = Int64(nowMs)
        try await store.write("messages.historyPark") { db -> Void in
            try db.execute(
                sql: """
                    INSERT INTO history_wait (record_id, sender_account, record, ready, parked_at) VALUES (?, ?, ?, 0, ?)
                    ON CONFLICT(record_id) DO UPDATE SET ready = 0
                    """,
                arguments: [id, sender.uuidString, plain, now]
            )
            try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
        }
    }

    /// The key of a record's sender device, from any list of the account's chain. A device this
    /// phone has not learned yet sends it, once per pass, for the account's current list and then
    /// every earlier one. A 404 or a deleted account whose keys are gone is final; no answer
    /// throws, so the record waits.
    private func historySender(_ account: ID16, _ device: ID16) async throws(APIError) -> HistorySender {
        if let key = await pin(of: account)?.historicalDeviceKey(device) { return .key(key) }
        if !historyRefreshed.contains(account) {
            historyRefreshed.insert(account)
            do { try await refreshDevices(account) } catch {
                if error.isUnknownOutcome || error.status == 401 || error.status == 429 { throw error }
                // 404: no such account, or one deleted more than 90 days ago whose keys the server
                // removed.
                if trust[account] == nil { return .gone }
            }
            if let key = trust[account]?.historicalDeviceKey(device) { return .key(key) }
            if trust[account] != nil {
                let lists: [SignedDeviceList]
                do { lists = try await fetchListHistory(account, after: 0) } catch {
                    if error.isUnknownOutcome || error.status == 401 || error.status == 429 { throw error }
                    lists = []
                }
                _ = try await addEarlierLists(lists, to: account)
                if let key = trust[account]?.historicalDeviceKey(device) { return .key(key) }
                // Lists above what the pin took (its own fetch of the missing versions failed on
                // the way): the chain just fetched goes through the pin's rules here, whole.
                if let pinned = trust[account], let newest = lists.last, newest.list.version > (pinned.candidate?.head ?? pinned.head).list.version {
                    let evidence = TrustEvidence(between: .lists(lists), full: .lists(lists))
                    let answers = await settleTrust([TrustItem(account: account, event: .list(newest, source: .outOfBand(nowMs: nowMs), evidence: evidence))])
                    _ = try answers[0].get()
                    await followTrust(answers, of: [account])
                    if let key = trust[account]?.historicalDeviceKey(device) { return .key(key) }
                }
            }
        }
        // No pin after this pass's fetch: the server refused it (an unknown outcome throws).
        guard let t = trust[account] else { return .gone }
        // A new key or list that waits for the person's Accept: so do its records.
        return t.state == .changed ? .later : .never
    }

    /// A snapshot fills a message this device does not have; one it has takes only what is newer.
    private func applySnapshot(_ s: HistoryRecord.Snapshot, id: Data, keys: AccountData.Keys) async throws -> Bool {
        guard let store, let own, let value = try? JSONDecoder().decode(HistorySnapshot.self, from: s.json) else {
            await markSeen(id)
            return false
        }
        let now = nowMs
        let ownAccount = own.account
        let (parked, forgetCopy, removedLink) = try await store.write("messages.historySnapshot") { db -> ([ParkedEffect]?, Bool, Bool) in
            try Self.writeHistorySnapshot(s, value: value, id: id, ownAccount: ownAccount, now: now, keys: keys, in: db)
        }
        if removedLink {
            emit(.messagesCommitted(
                conversationIDs: [s.conversation.uuidString],
                removedMessages: Self.removedMessageUUIDs([s.conversation: [s.client]])
            ))
        }
        // Deleted for me, or unsent here: the log's copy is forgotten again.
        if forgetCopy { Task { await self.flushHistory() } }
        guard let parked else { return false }
        await applyParked(parked, conversation: s.conversation)
        return true
    }

    nonisolated static func writeHistorySnapshot(
        _ s: HistoryRecord.Snapshot, value: HistorySnapshot, id: Data, ownAccount: ID16, now: UInt64, keys: AccountData.Keys?,
        in db: Database
    ) throws -> (parked: [ParkedEffect]?, forgetCopy: Bool, removedLink: Bool) {
        let copy = ForgetTarget(conversation: s.conversation, seq: nil, author: s.author, device: nil, client: s.client)
        try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
        guard let conversation = try Row.fetchOne(db, sql: "SELECT id, cleared_seq FROM conversation WHERE server_id = ?", arguments: [s.conversation.uuidString]),
              s.seq > UInt64(conversation["cleared_seq"] as Int64)
        else { return (nil, false, false) }
        // Deleted for me on a phone of this account: it never comes back, and the log's copy is
        // forgotten again.
        if try Self.isDeletedForMe(s.conversation, s.author, s.client, in: db) {
            try Self.noteForget([copy], keys: keys, in: db)
            return (nil, true, false)
        }
        // The message was unsent here: its own copy settles it (S6.15), a snapshot never. Only the
        // snapshot leaves the log, which may have to bring that copy.
        if s.author == ownAccount, try Self.isUnansweredUnsent(s.client, in: db) {
            try db.execute(sql: "INSERT OR IGNORE INTO history_forget (record_id) VALUES (?)", arguments: [id])
            return (nil, true, false)
        }
        if try db.int("SELECT 1 FROM history_forget WHERE record_id = ?", [id]) != nil { return (nil, false, false) }
        let conversationID: Int64 = conversation["id"]
        let author = try db.contactID(s.author, nowMs: now)
        if let existing = try db.int("SELECT id FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?", [conversationID, author, s.client.bytes]) {
            // An unsent message's words back in the log: forgotten again, nothing applied.
            if try db.int("SELECT 1 FROM message WHERE id = ? AND state = ?", [existing, StoredMessageState.unsent.rawValue]) != nil {
                try Self.noteForget([copy], keys: keys, in: db)
                return (nil, true, false)
            }
            // The snapshot only adds what is newer. Receipts only go up; an edit past the last one
            // applied here sets the words; a reaction newer than the person's last replaces it.
            var changed = false
            var removedLink = false
            try db.execute(
                sql: "UPDATE message SET delivered = max(delivered, ?), read = max(read, ?) WHERE id = ? AND state != ? AND (delivered < ? OR read < ?)",
                arguments: [value.delivered, value.read, existing, StoredMessageState.unsent.rawValue, value.delivered, value.read]
            )
            changed = db.changesCount > 0
            // Never over one of this device's own edits still on its way (its echo has not moved
            // `last_effect_seq` yet).
            let oldBody = try String.fetchOne(db, sql: "SELECT body FROM message WHERE id = ?", arguments: [existing])
            try db.execute(
                sql: """
                    UPDATE message SET body = ?, edit_count = max(edit_count, ?), edited_at = ?, last_effect_seq = ?,
                      snapshot_seq = max(snapshot_seq, ?), mentions = ?
                    WHERE id = ? AND kind = ? AND state != ? AND last_effect_seq < ?
                      AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = message.id AND o.kind = ?)
                    """,
                arguments: [
                    value.body, value.editCount, value.editedAt, value.lastEffectSeq, value.lastEffectSeq, value.mentionRanges, existing,
                    StoredMessageKind.text.rawValue, StoredMessageState.unsent.rawValue, value.lastEffectSeq, StoredOutboxKind.edit.rawValue,
                ]
            )
            if db.changesCount > 0 {
                changed = true
                removedLink = Self.editRemovedLink(from: oldBody, to: value.body)
            }
            // A card's details, filled once: only into a card that has none.
            if value.cardTitle != nil || value.cardCaption != nil || value.cardAuthor != nil || value.cardData != nil {
                try db.execute(
                    sql: """
                        UPDATE message SET card_title = ?, card_caption = ?, card_author = ?, card_data = coalesce(?, card_data)
                        WHERE id = ? AND kind = ? AND state != ? AND card_url IS ? AND card_title IS NULL AND card_caption IS NULL
                          AND card_author IS NULL
                        """,
                    arguments: [
                        value.cardTitle, value.cardCaption, value.cardAuthor, value.cardData, existing, StoredMessageKind.card.rawValue,
                        StoredMessageState.unsent.rawValue, value.cardURL,
                    ]
                )
                changed = db.changesCount > 0 || changed
            }
            if try db.int("SELECT 1 FROM message WHERE id = ? AND state != ?", [existing, StoredMessageState.unsent.rawValue]) != nil {
                changed = try Self.mergeReactions(value.reactions, into: existing, nowMs: now, in: db) || changed
            }
            return (changed ? [] : nil, false, removedLink)
        }
        let fromMe = s.author == ownAccount
        var replyID: Int64?
        var replyAuthor: Int64?
        if let a = value.replyAuthor.flatMap(ID16.init(uuidString:)), let c = value.replyClient.flatMap(ID16.init(uuidString:)) {
            replyAuthor = try db.contactID(a, nowMs: now)
            replyID = try db.int("SELECT id FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?", [conversationID, replyAuthor, c.bytes])
        }
        try db.execute(
            sql: """
                INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state,
                  body, card_url, card_title, card_caption, card_author, card_data, reply_to_id, reply_to_author_id, reply_to_client_id,
                  edit_count, edited_at, last_effect_seq, snapshot_seq, delivered, read, counted, mentions)
                VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                conversationID, author, s.client.bytes, Int64(s.seq), Int64(s.seq), value.sentAt, Int64(s.at), value.kind,
                (fromMe ? StoredMessageState.sent : StoredMessageState.received).rawValue,
                value.body, value.cardURL, value.cardTitle, value.cardCaption, value.cardAuthor, value.cardData, replyID, replyAuthor,
                value.replyClient.flatMap(ID16.init(uuidString:))?.bytes, value.editCount, value.editedAt, value.lastEffectSeq,
                // Others' messages count past the account's read position, which the pass reads
                // before it recounts.
                value.lastEffectSeq, value.delivered, value.read, !fromMe, value.mentionRanges,
            ]
        )
        let messageID = db.lastInsertedRowID
        _ = try Self.mergeReactions(value.reactions, into: messageID, nowMs: now, in: db)
        if fromMe { try Self.markCoveredRead(messageID, conversation: conversationID, author: author, seq: s.seq, in: db) }
        try Self.bumpConversation(conversationID, seq: s.seq, unread: false, in: db)
        try Self.reopenDeleted(conversationID, own: ownAccount, in: db)
        try db.execute(
            sql: "UPDATE message SET reply_to_id = ? WHERE conversation_id = ? AND reply_to_author_id = ? AND reply_to_client_id = ? AND reply_to_id IS NULL",
            arguments: [messageID, conversationID, author, s.client.bytes]
        )
        return (try Row.fetchAll(
            db, sql: "SELECT id, effect, seq, target_client_id FROM pending_effect WHERE conversation_id = ? AND target_author_id = ? AND target_client_id = ? ORDER BY seq",
            arguments: [conversationID, author, s.client.bytes]
        ).map { ParkedEffect(id: $0["id"], bytes: $0["effect"], seq: UInt64($0["seq"] as Int64), target: $0["target_client_id"]) }, false, false)
    }
}

extension MessagesEngine {
    nonisolated static func mergeReactions(_ reactions: [HistorySnapshot.Reaction], into messageID: Int64, nowMs: UInt64, in db: Database) throws -> Bool {
        var changed = false
        for r in reactions {
            guard let reactor = ID16(uuidString: r.account), let client = ID16(uuidString: r.client) else { continue }
            let contact = try db.contactID(reactor, nowMs: nowMs)
            let last = try db.int("SELECT seq FROM reaction WHERE message_id = ? AND reactor_id = ?", [messageID, contact])
            guard last.map({ $0 < r.seq }) ?? true else { continue }
            try Self.keepLegacyAnswer(messageRow: messageID, reactor: contact, in: db)
            try db.execute(
                sql: "INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at) VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [messageID, contact, r.emoji, client.bytes, r.seq, r.sentAt]
            )
            changed = true
        }
        return changed
    }
}

/// As a snapshot record carries it (protocol §9C "Snapshots"): the app's own format.
struct HistorySnapshot: Codable, Sendable {
    struct Reaction: Codable, Sendable {
        var account: String
        var emoji: String?
        var client: String
        var seq: Int64
        var sentAt: Int64
    }

    var kind: Int64
    var sentAt: Int64
    var body: String?
    var cardURL: String?
    var cardTitle: String?
    var cardCaption: String?
    var cardAuthor: String?
    var cardData: Data?
    var replyClient: String?
    var replyAuthor: String?
    var editCount: Int64
    var editedAt: Int64?
    var lastEffectSeq: Int64
    var delivered: Bool
    var read: Bool
    var reactions: [Reaction]
    /// `StoredMentions`, bound to `body` by its hash. Absent in older records: the text then has
    /// none.
    var mentionRanges: String?
}

/// Marks the work of a history flush or read pass (a task it starts inherits the mark): reaching
/// back to `flushHistory` or `readHistory` from it only asks for another pass, since waiting would
/// wait for the pass it runs in.
enum HistoryPass {
    @TaskLocal static var flushing = false
    @TaskLocal static var reading = false
}
