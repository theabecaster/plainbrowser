import BrowserCore
import CryptoKit
import Foundation
import MessagesCore
import PerfSignposts

// Use Another Device (docs/research/key-recovery-design.md §4; wire §4D; protocol §6A).
//
// The new device shows a code; a signed-in device of the account scans it and, after its person
// allows, seals the account key's seed to the code's one-time key with the code's secret as the
// HPKE PSK. The server relays bytes it cannot open. The new device opens them, checks the seed
// against the server's head list and the sealed checkpoint, keeps the key on this device only
// (`joined`: never in this Apple Account's iCloud Keychain), and enrolls as an ordinary new device.

/// One code this device shows (or showed a moment ago: a scan made just before a new code still
/// lands), with what opens its answer.
struct ActiveJoin: Sendable {
    let code: DeviceJoin.Code
    let privateKey: Curve25519.KeyAgreement.PrivateKey
    /// When to show a new code (ms): the server keeps each 10 minutes; a new one 30 s before.
    let renewAtMs: UInt64
    let expiresAtMs: UInt64
}

/// The engine's part of Use Another Device.
struct JoinEngineState: Sendable {
    var availability: JoinAvailability = .none
    var code: JoinCodeState = .idle
    var generation = 0
    var active: [ActiveJoin] = []
    var isPad = false
    var task: Task<Void, Never>?
    /// Each code screen's run; a run that is not the current one changes nothing.
    var run = 0
    /// The newest availability check; an older answer arriving late is dropped.
    var availabilityAsk = 0
    /// Codes this device sent an answer to (Allow), for a second Allow after a lost answer.
    var sentAnswers: Set<String> = []
    /// How a code this device sent an answer to ended on the new phone ("failed", "cancelled"),
    /// heard between two Allows: the next one answers with it (review final25).
    var endedAfterSend: [String: String] = [:]
    /// The old device's side: codes other devices of the account show now.
    var pending: [String: PendingJoin] = [:]
    /// Counts `join` and `join_ended` events: a list of live codes read meanwhile is older than
    /// them (`refreshLiveJoins`).
    var pendingChanges = 0
    /// Counts reads of the list of live codes: only the newest one's answer is applied.
    var liveReads = 0
    /// Takes a row away when its code expires (the server's sweep sends no event).
    var pendingExpiry: Task<Void, Never>?
    /// Joins this device answered, by id, and how each ended (`join_ended`).
    var answered: [String: String] = [:]
    var reportedCapable = false
    /// Why setup is not moving, for the card's line.
    var problem: SetupProblem?
}

extension MessagesEngine {
    // MARK: The new device

    /// Asks the server whether a scan can work for this phone (the card's Use Another Device).
    func refreshJoinAvailability() async {
        await withSession(orElse: ()) {
            guard let s = scope, let token = s.token, let stored = s.stored, !stored.enrolled, stored.handle != nil else {
                setJoinAvailability(.none)
                return
            }
            s.joins.availabilityAsk += 1
            let ask = s.joins.availabilityAsk
            let key = s.key
            do {
                let status: Wire.JoinStatus = try await api.call("GET", "/v1/account/joins/status", token: token)
                guard s.live, s.token == token, s.joins.availabilityAsk == ask else { return }
                switch status.canJoin {
                case "ready": setJoinAvailability(.ready)
                case "update": setJoinAvailability(.update)
                default: setJoinAvailability(.none)
                }
            } catch {
                // An older server (404) or no answer: nothing is offered that may not work.
                handleBestEffortSessionError(error, session: key, token: token)
                guard s.live, s.token == token, s.joins.availabilityAsk == ask else { return }
                if (error as? APIError)?.status == 404 || (error as? APIError)?.status == 403 { setJoinAvailability(.none) }
            }
        }
    }

    func setSetupProblem(_ value: SetupProblem?) {
        guard joins.problem != value else { return }
        joins.problem = value
        emit(.setupProblem(value))
    }

    func setJoinAvailability(_ value: JoinAvailability) {
        guard joins.availability != value else { return }
        joins.availability = value
        emit(.joinAvailability(value))
    }

    func setJoinCode(_ value: JoinCodeState) {
        guard joins.code != value else { return }
        joins.code = value
        emit(.joinCode(value))
    }

    /// The code screen opened: register a code, keep it live, and read the answer.
    func startJoinCode(isPad: Bool) {
        guard let s = scope else { return }
        let key = s.key
        Self.$bound.withValue(key) {
            s.joins.task?.cancel()
            s.joins.run += 1
            s.joins.isPad = isPad
            setJoinCode(.starting)
            let interval = Signposts.signposter.beginInterval(Signposts.joinCodeShown)
            let run = s.joins.run
            s.joins.task = LifecycleGateContext.$heldEngines.withValue([]) {
                Task { [weak self] in
                    await self?.runJoin(run: run)
                    Signposts.signposter.endInterval(Signposts.joinCodeShown, interval)
                }
            }
        }
    }

    /// The run and the sign-in it started under are still the current ones.
    private func joinCurrent(_ run: Int) -> Bool {
        guard let s = scope else { return false }
        return s.joins.run == run && !Task.isCancelled
    }

    /// The code screen closed (Cancel, Plain left the front): its joins end on the server too, so
    /// the other devices' rows go. A key already being set up is left to finish.
    func stopJoinCode() async {
        await withSession(orElse: ()) {
            if case .bringing = joins.code { return }
            joins.task?.cancel()
            joins.task = nil
            joins.run += 1
            let ended = joins.active
            joins.active = []
            setJoinCode(.idle)
            guard let token else { return }
            for join in ended {
                let path = "/v1/account/joins/\(Base64URL.encode(join.code.join.bytes))?reason=cancelled"
                await bestEffortAuthed(token: token) { token in
                    try await self.api.run("DELETE", path, token: token)
                }
            }
        }
    }

    private func runJoin(run: Int) async {
        var failed = false
        // A limit on new codes holds back only the next one: a code still valid is answered
        // meanwhile.
        var registerAfterMs: UInt64 = 0
        while joinCurrent(run) {
            guard let s = scope, let token = s.token, let session = s.stored, let account = ID16(uuidString: session.accountID) else { return }
            let key = s.key
            if session.enrolled {
                setJoinCode(.idle)
                return
            }
            let now = nowMs
            joins.active.removeAll { $0.expiresAtMs <= now }
            if joins.active.isEmpty, now < registerAfterMs {
                await config.sleep(TimeInterval(registerAfterMs - now) / 1000)
                continue
            }
            if joins.active.last.map({ $0.renewAtMs <= now }) ?? true, now >= registerAfterMs {
                do {
                    try await registerJoinCode(account: account, token: token, run: run)
                    guard joinCurrent(run) else { return }
                    joins.generation += 1
                    if joins.generation > 1 { Signposts.signposter.emitEvent(Signposts.joinCodeRenewed) }
                    if let newest = joins.active.last {
                        setJoinCode(.code(text: newest.code.text, generation: joins.generation, didFail: failed))
                    }
                } catch {
                    guard joinCurrent(run) else { return }
                    // A new code that did not come: the code on screen, while still valid, stays
                    // and is looked for (an answer to it may be waiting); a new one is asked
                    // for again after a pause.
                    if !joins.active.isEmpty, error.isUnknownOutcome {
                        registerAfterMs = nowMs + UInt64(FixedChoices.messagesJoinPoll * 5 * 1000)
                        continue
                    }
                    switch error {
                    case .transport: setJoinCode(.offline)
                    case .http(_, "rate_limited", _, let retry):
                        // At least a poll's pause: a server saying "now" never makes this a loop.
                        let wait = min(max(retry ?? 60, FixedChoices.messagesJoinPoll), 300)
                        setJoinCode(.tooManyCodes(retryAfter: wait))
                        registerAfterMs = nowMs + UInt64(wait * 1000)
                        continue
                    case .http(401, _, _, _), .http(_, "session_invalid", _, _), .http(_, "account_banned", _, _), .http(_, "upgrade_required", _, _):
                        // The sign-in ended (Start Fresh elsewhere, an expiry, a ban): the account
                        // updates its state, and the code with its secret goes.
                        handleBestEffortSessionError(error, session: key, token: token)
                        joins.active = []
                        setJoinCode(.idle)
                        return
                    default: setJoinCode(.unreachable)
                    }
                    await config.sleep(FixedChoices.messagesJoinPoll * 5)
                    continue
                }
            }
            do {
                let blobRequest = try await api.request("GET", "/v1/account/joins/mine/blob", token: token)
                let (data, status) = try await api.send(blobRequest)
                guard joinCurrent(run) else { return }
                if status == 200, let answer = try? Wire.decode(Wire.JoinBlob.self, from: data),
                   let join = joins.active.first(where: { $0.code.join.bytes == answer.joinID.data })
                {
                    switch await finishJoin(join, answer: answer, account: account, token: token, run: run) {
                    case true?: return
                    case nil:
                        // The list could not be read just now: the answer waits on the server,
                        // and the next look opens it again.
                        guard joinCurrent(run) else { return }
                        await config.sleep(FixedChoices.messagesJoinPoll)
                        continue
                    case false?: break
                    }
                    guard joinCurrent(run) else { return }
                    failed = true
                    joins.active = [] // a new code next round
                    continue
                }
                // Back in reach: the code again.
                switch joins.code {
                case .offline, .unreachable:
                    if let newest = joins.active.last {
                        setJoinCode(.code(text: newest.code.text, generation: joins.generation, didFail: failed))
                    }
                default: break
                }
            } catch {
                guard joinCurrent(run) else { return }
                switch error {
                case .noLocalToken: return
                case .transport: setJoinCode(.offline)
                case .http(401, _, _, _), .http(_, "session_invalid", _, _), .http(_, "account_banned", _, _), .http(_, "upgrade_required", _, _):
                    // The sign-in ended: the account updates its state, and the code goes.
                    handleBestEffortSessionError(error, session: key, token: token)
                    joins.active = []
                    setJoinCode(.idle)
                    return
                case .http(let status, _, _, _) where status >= 500: setJoinCode(.unreachable)
                default: break
                }
            }
            await config.sleep(FixedChoices.messagesJoinPoll)
        }
    }

    /// Registers a new code: the device key the code names is the one this phone enrolls with.
    private func registerJoinCode(account: ID16, token: String, run: Int) async throws(APIError) {
        let key = scope?.key
        // An enrollment under way picks the device key; the code names the one it kept.
        while let running = enrollTask { _ = try? await running.value; if enrollTask == running { break } }
        // That enrollment may have set the phone up (a key from iCloud Keychain): its device key
        // is the enrolled one, and no code is needed any more.
        guard joinCurrent(run), session?.enrolled != true else { return }
        let deviceKey: DeviceKey
        do { deviceKey = try joinDeviceKey() } catch { throw .http(status: 0, code: "keychain", body: Data(), retryAfter: nil) }
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let code = DeviceJoin.Code(
            account: account, join: .random(), secret: Bytes32(secret)!,
            recipient: Bytes32(privateKey.publicKey.rawRepresentation)!, deviceKey: deviceKey.publicKey,
            kind: joins.isPad ? .pad : .phone
        )
        // The code's life counts from when it went out: the server started it at some moment
        // after that, so a slow answer never keeps a code on screen past its end.
        let sent = nowMs
        let started: Wire.JoinStarted = try await api.call(
            "POST", "/v1/account/joins", token: token,
            body: Wire.JoinStart(joinID: code.join.bytes, kind: Int(code.kind.rawValue), commit: code.commit.raw)
        )
        // Cancelled or signed out while it was registered: the server's join goes too.
        guard joinCurrent(run) else {
            if let key {
                do {
                    try await api.run("DELETE", "/v1/account/joins/\(Base64URL.encode(code.join.bytes))?reason=cancelled", token: token)
                } catch {
                    handleBestEffortSessionError(error, session: key, token: token)
                }
            }
            return
        }
        let life = UInt64(Self.joinLifeSeconds(started.expiresInS)) * 1000
        joins.active.append(ActiveJoin(
            code: code, privateKey: privateKey,
            renewAtMs: sent + life - UInt64(FixedChoices.messagesJoinRenewEarly * 1000), expiresAtMs: sent + life
        ))
        // The code just replaced stays readable; older ones the server dropped.
        if joins.active.count > 2 { joins.active.removeFirst(joins.active.count - 2) }
    }

    /// The device key enrollment will use: kept from an earlier attempt, else made now and kept
    /// with the session, so `enroll` reuses it (protocol §5, "Returning").
    private func joinDeviceKey() throws -> DeviceKey {
        guard let s = scope, var stored = s.stored else { throw MessagesError.notSignedIn }
        // An enrolled phone's device key is in the list: never one made over it.
        guard !stored.enrolled else { throw MessagesError.server(code: "already_enrolled") }
        if stored.deviceID != nil, stored.enrollmentKey != nil, let key = try config.secrets.deviceKey() { return key }
        let key = DeviceKey()
        try config.secrets.store(key)
        stored.deviceID = ID16.random().uuidString
        stored.enrollmentKey = Identifiers.makeClientID(nowMs: nowMs).uuidString
        stored.enrollmentPrekeys = nil
        s.stored = stored
        saveSession()
        return key
    }

    /// Opens the answer, checks it, keeps the key and enrolls. False: it did not open or check
    /// (the join is ended as failed, and the screen shows a new code). Nil: the list it checks
    /// against could not be read (no answer, a limit, the server down); nothing is dropped.
    private func finishJoin(_ join: ActiveJoin, answer: Wire.JoinBlob, account: ID16, token: String, run: Int) async -> Bool? {
        guard let s = scope else { return true }
        let key = s.key
        let joinPath = "/v1/account/joins/\(Base64URL.encode(join.code.join.bytes))"
        do {
            // Outstanding forget notes for this account must clear before a scan is accepted (design §14 [r11, r23]).
            guard forgetNotedJoinedKeys()?.contains(account) == false else { throw JoinRefusal.failed }
            let sealed = DeviceJoin.Sealed(enc: try answer.enc.bytes32(), blob: answer.blob.data)
            let payload = try DeviceJoin.open(sealed, code: join.code, privateKey: join.privateKey)
            let key = try AccountKey(seed: payload.seed.raw)
            try await verifyJoinCheckpoint(account: account, key: key.publicKey, checkpoint: payload.checkpoint, token: token)
            // Signed out, signed in again or cancelled meanwhile: nothing is kept.
            guard joinCurrent(run), s.live, s.token == token else { return true }
            // Set up meanwhile another way (iCloud Keychain, Start Fresh): the answer is not needed,
            // and its key never writes over the one this device enrolled with.
            if s.stored?.enrolled == true {
                s.joins.active = []
                setJoinCode(.idle)
                return true
            }
            // The device that enrolls must be the one the code named.
            guard let deviceKey = try config.secrets.deviceKey(), deviceKey.publicKey == join.code.deviceKey else { throw JoinRefusal.failed }
            // Re-verify no forget note for this account appeared while checking the checkpoint.
            guard forgetNotedJoinedKeys()?.contains(account) == false else { throw JoinRefusal.failed }
            // The checkpoint first: a quit between the two never leaves a joined key without the
            // list it must chain from (enrollment would drop it as an orphan). Saving the newly
            // verified checkpoint clears any `joinRevoked` mark for that key in the same write.
            let previousStored = s.stored
            let newKeyHex = key.publicKey.hex
            s.stored?.joinCheckpointVersion = payload.checkpoint.version
            s.stored?.joinCheckpointHash = payload.checkpoint.listHash.hex
            s.stored?.joinCheckpointKey = newKeyHex
            if s.stored?.joinRevoked == newKeyHex { s.stored?.joinRevoked = nil }
            // On disk before the key lands, or not at all: a key kept while its checkpoint is only
            // in memory goes as an orphan after a restart, with this device already enrolled
            // (review adv26). The answer stays on the server and is tried again.
            guard saveSession() else {
                s.stored = previousStored
                return nil
            }
            try keepAsideBeforeReplacing(account, with: key)
            try config.secrets.storeJoined(key, account: account)
            invalidateAccountKeyCache()
        } catch let error as APIError where error.isUnknownOutcome || error.status == 429 || (error.status ?? 0) >= 500 {
            return nil
        } catch {
            if handleBestEffortSessionError(error, session: key, token: token),
               !s.live || s.token != token || s.stored?.invalid == true || s.stored?.banned == true || updateRequired
            {
                if s.live {
                    s.joins.active = []
                    setJoinCode(.idle)
                }
                return true
            }
            let failedPath = joinPath + "?reason=failed"
            await bestEffortAuthed(token: token) { token in
                try await self.api.run("DELETE", failedPath, token: token)
            }
            Signposts.signposter.emitEvent(Signposts.joinFailed)
            return false
        }
        setJoinCode(.bringing)
        // Enrolling deletes this session's joins on the server; the old device hears "used".
        // A failure the network caused retries: the key is already here.
        for attempt in 0..<FixedChoices.messagesJoinEnrollTries {
            // Closed meanwhile, or set up another way: the device id this session enrolled with
            // is never replaced below.
            guard joinCurrent(run), s.stored?.enrolled != true else { break }
            // A refused attempt dropped its device id (sendEnrollment): the next uses a new id
            // with the same device key, the one the code named and the other device waits for.
            if s.stored?.enrollmentKey == nil || s.stored?.deviceID == nil {
                guard (try? config.secrets.deviceKey())??.publicKey == join.code.deviceKey else { break }
                s.stored?.deviceID = ID16.random().uuidString
                s.stored?.enrollmentKey = Identifiers.makeClientID(nowMs: nowMs).uuidString
                s.stored?.enrollmentPrekeys = nil
                saveSession()
            }
            do {
                let (_, result) = await runEnrollment(replaceKey: false)
                try result.get()
                s.joins.active = []
                setJoinCode(.idle)
                Signposts.signposter.emitEvent(Signposts.joinDone)
                // Ready: the loops, the account's history and settings, and the joined key's
                // state start now, as at any activation (nothing waits for the next one).
                await resume()
                return true
            } catch {
                if let error = error as? MessagesError, case .notSignedIn = error { return true }
                // An ended sign-in or a ban changes the account's state; the code goes with it.
                handleSessionError(error, token: token)
                guard s.live, s.token == token, s.stored?.invalid != true, s.stored?.banned != true else {
                    s.joins.active = []
                    setJoinCode(.idle)
                    return true
                }
                if attempt + 1 < FixedChoices.messagesJoinEnrollTries { await config.sleep(FixedChoices.messagesJoinPoll * 2) }
            }
        }
        // Still not in: setup's own path takes over with the key that is here. It tries again,
        // says why on the card (offline, unreachable) and schedules its retry, so the phone
        // finishes by itself once the network is back.
        if joinCurrent(run) {
            s.joins.active = []
            setJoinCode(.idle)
        }
        // Even with the code screen closed meanwhile: the key is here, and only this session's.
        guard s.live, s.token == token else { return true }
        await resume()
        return true
    }

    /// The seed must sign the server's head list, and that head must be the checkpoint the old
    /// device sealed or a list chained after it (a server replaying an older list is refused).
    /// `given`: the head the caller will sign after (enrollment's own), checked rather than
    /// another fetch, so the list it builds on is the one that was checked.
    func verifyJoinCheckpoint(
        account: ID16, key: Bytes32, checkpoint: DeviceJoin.Checkpoint, token: String, head given: SignedDeviceList? = nil
    ) async throws {
        let head: SignedDeviceList
        if let given {
            head = given
        } else {
            let current: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
            guard let fetched = try current.list?.parsed() else { throw JoinRefusal.failed }
            head = fetched
        }
        guard head.isSignedByOwnKey, head.list.accountKey == key else { throw JoinRefusal.failed }
        if head.list.version == checkpoint.version {
            guard head.listHash == checkpoint.listHash else { throw JoinRefusal.failed }
            return
        }
        guard head.list.version > checkpoint.version else { throw JoinRefusal.failed }
        var previous = checkpoint.listHash, version = checkpoint.version
        while version < head.list.version {
            let page: Wire.ListHistoryResponse = try await api.call(
                "GET", "/v1/accounts/\(account.uuidString)/devices/history?after=\(version)&limit=100", token: token
            )
            guard !page.lists.isEmpty else { throw JoinRefusal.failed }
            for item in page.lists {
                let list = try item.parsed()
                guard list.list.version == version + 1, list.list.prevHash == previous, list.isSignedByOwnKey,
                      list.list.accountKey == key
                else { throw JoinRefusal.failed }
                previous = list.listHash
                version = list.list.version
                if version == head.list.version { break }
            }
        }
        guard previous == head.listHash else { throw JoinRefusal.failed }
    }

    // MARK: The old device

    /// A device that can scan says so once per launch (wire §4D), so `can_join` becomes ready.
    func reportJoinCapable() async {
        guard let s = scope, !s.joins.reportedCapable, let token = s.token, s.stored?.enrolled == true else { return }
        if await bestEffortAuthed(token: token, { token in
            try await self.api.run("PUT", "/v1/devices/me/joins", token: token)
        }) != nil, s.live, s.token == token {
            s.joins.reportedCapable = true
        }
    }

    /// The account's codes on screen elsewhere, for a device that opens Plain after the event or
    /// whose stream was down when it came (`join` events are never stored, api §6).
    func refreshLiveJoins() async {
        await withSession(orElse: ()) {
            await performRefreshLiveJoins()
        }
    }

    private func performRefreshLiveJoins() async {
        guard let s = scope, let token = s.token, s.stored?.enrolled == true else { return }
        // A `join` or `join_ended` event that arrives while the list is on its way is newer than
        // the list: that list would take a new code's row away, or bring an ended one back. The
        // list is read again (at most three times); one still overtaken changes nothing, and the
        // events keep the rows.
        for _ in 0..<3 {
            let changes = s.joins.pendingChanges
            s.joins.liveReads += 1
            let read = s.joins.liveReads
            // Lifetimes count from when the read went out: the server counted them at some
            // moment after that, so a slow answer never makes a code look longer-lived.
            let sent = nowMs
            guard let live: Wire.JoinLive = await bestEffortAuthed(token: token, { token in
                try await self.api.call("GET", "/v1/account/joins/live", token: token)
            }), s.live, s.token == token
            else { return }
            // A newer read is on its way (a reconnect, the screen opening): its answer decides.
            guard s.joins.liveReads == read else { return }
            guard s.joins.pendingChanges == changes else { continue }
            let now = Date(timeIntervalSince1970: TimeInterval(sent) / 1000)
            s.joins.pending = Dictionary(live.joins.map {
                let id = Base64URL.encode($0.joinID.data)
                return (id, PendingJoin(id: id, isPad: $0.kind == 2, expiresAt: now.addingTimeInterval(Self.joinRowSeconds($0.expiresInS))))
            }, uniquingKeysWith: { _, new in new })
            emitPendingJoins()
            return
        }
    }

    /// The life the server gave a code this device registered, held to the protocol's range
    /// (`messagesJoinLifeRange`): a server never stretches a code past 10 minutes, nor overflows
    /// the arithmetic built on it.
    static func joinLifeSeconds(_ stated: Int) -> Int {
        min(max(stated, FixedChoices.messagesJoinLifeRange.lowerBound), FixedChoices.messagesJoinLifeRange.upperBound)
    }

    /// What is left of another device's code, as the server states it: at most 10 minutes, and
    /// none when it says it is past.
    static func joinRowSeconds(_ stated: Int) -> TimeInterval {
        TimeInterval(min(max(stated, 0), FixedChoices.messagesJoinLifeRange.upperBound))
    }

    func noteJoinEvent(_ event: Wire.JoinEvent) {
        let id = Base64URL.encode(event.joinID)
        let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)
        joins.pendingChanges += 1
        joins.pending[id] = PendingJoin(id: id, isPad: event.kind == 2, expiresAt: now.addingTimeInterval(Self.joinRowSeconds(event.expiresInS)))
        emitPendingJoins()
    }

    func noteJoinEnded(joinID: Data, reason: String) {
        let id = Base64URL.encode(joinID)
        if joins.answered[id] != nil { joins.answered[id] = reason }
        if joins.sentAnswers.contains(id), reason != "sent" { joins.endedAfterSend[id] = reason }
        joins.pendingChanges += 1
        if joins.pending.removeValue(forKey: id) != nil { emitPendingJoins() }
    }

    func emitPendingJoins() {
        guard let s = scope else { return }
        let key = Self.bound ?? current.key
        let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)
        s.joins.pending = s.joins.pending.filter { $0.value.expiresAt > now }
        let rows = s.joins.pending.values.sorted { $0.expiresAt < $1.expiresAt }
        emit(.pendingJoins(rows))
        // The first code to expire takes its row with it, event or not.
        s.joins.pendingExpiry?.cancel()
        s.joins.pendingExpiry = rows.first.map { first in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(first.expiresAt.timeIntervalSince(now), 0) + 1))
                guard !Task.isCancelled, let self else { return }
                await self.inSession(key) { await self.emitPendingJoins() }
            }
        }
    }

    /// A scanned code: what the person is asked to allow, or why not.
    func inspectJoin(text: String) async throws(JoinRefusal) -> JoinRequest {
        try await withSession(orThrow: JoinRefusal.signedOut) { () async throws(JoinRefusal) -> JoinRequest in
            try await performInspectJoin(text: text)
        }
    }

    private func performInspectJoin(text: String) async throws(JoinRefusal) -> JoinRequest {
        guard let code = DeviceJoin.Code(text: text) else { throw .failed }
        guard let s = scope, let token = s.token, let session = s.stored, let account = ID16(uuidString: session.accountID) else { throw .signedOut }
        let key = s.key
        guard code.account == account else { throw .otherAccount }
        guard session.enrolled, store != nil else { throw .notSetUp }
        let id = Base64URL.encode(code.join.bytes)
        let info: Wire.JoinInfo
        do {
            info = try await api.call("GET", "/v1/account/joins/\(id)", token: token)
        } catch {
            handleBestEffortSessionError(error, session: key, token: token)
            switch error {
            case .transport: throw .offline
            case .http(404, _, _, _): throw .expired
            default: throw .failed
            }
        }
        // The code in hand must be the one the server's join was registered with.
        guard info.commit.data == code.commit.raw, info.kind == Int(code.kind.rawValue) else { throw .expired }
        if info.atCap { throw .tooManyDevices }
        return JoinRequest(joinID: id, isPad: code.kind == .pad, text: text)
    }

    /// Allow (after Face ID): seals the key to the code and waits for the new device to join.
    func allowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome {
        try await withSession(orThrow: JoinRefusal.signedOut) { () async throws(JoinRefusal) -> JoinOutcome in
            try await performAllowJoin(request)
        }
    }

    private func performAllowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome {
        guard let code = DeviceJoin.Code(text: request.text), Base64URL.encode(code.join.bytes) == request.joinID else { throw .failed }
        guard let s = scope, let token = s.token, let stored = s.stored, let account = ID16(uuidString: stored.accountID), stored.enrolled else { throw .signedOut }
        guard code.account == account else { throw .otherAccount }
        let sealed: DeviceJoin.Sealed
        let accountPublic: Bytes32
        do {
            // The checkpoint is the list this device accepted (its pin), never one the server
            // just handed it.
            guard let head = s.trust[account]?.head else { throw JoinRefusal.notSetUp }
            guard let key = try accountKeyMatching(head.list.accountKey, account: account) else { throw JoinRefusal.notSetUp }
            accountPublic = key.publicKey
            sealed = try DeviceJoin.seal(
                .init(seed: Bytes32(key.signing.seed)!, checkpoint: .init(version: head.list.version, listHash: head.listHash)),
                to: code
            )
        } catch let refusal as JoinRefusal {
            throw refusal
        } catch let error as APIError {
            if case .transport = error { throw .offline }
            throw .failed
        } catch {
            throw .failed
        }
        s.joins.answered[request.joinID] = s.joins.endedAfterSend[request.joinID] ?? ""
        defer { s.joins.answered.removeValue(forKey: request.joinID) }
        // An earlier Allow of this code whose answer never came may have reached the new device:
        // "used" or "gone" then means it took the key, and the wait below says how it went.
        let sentBefore = s.joins.sentAnswers.contains(request.joinID)
        s.joins.sentAnswers.insert(request.joinID)
        let sessionKey = s.key
        do {
            try await api.run(
                "PUT", "/v1/account/joins/\(request.joinID)", token: token,
                body: Wire.JoinPut(enc: sealed.enc.raw, blob: sealed.blob)
            )
        } catch {
            handleBestEffortSessionError(error, session: sessionKey, token: token)
            // Refused for sure, this send went nowhere: only an earlier send with no answer still
            // counts as one that may have (review final23: a 429, then the code expired, waited
            // two minutes for "may still be setting up" instead of saying it expired).
            if !sentBefore, !error.isUnknownOutcome { s.joins.sentAnswers.remove(request.joinID) }
            switch error {
            case .transport: throw .offline
            case .http(409, _, _, _) where sentBefore, .http(404, _, _, _) where sentBefore: break
            case .http(409, _, _, _): throw .used
            case .http(404, _, _, _): throw .expired
            default: throw .failed
            }
        }
        Signposts.signposter.emitEvent(Signposts.joinAllowed)
        // Wait until the new device's key is in the account's list (it enrolled), or it says it
        // failed or gave up.
        let deadline = nowMs + UInt64(FixedChoices.messagesJoinAllowWait * 1000)
        let devicesPath = "/v1/accounts/\(account.uuidString)/devices"
        while nowMs < deadline {
            guard s.live, !Task.isCancelled else { return .notFinished }
            if let reason = s.joins.answered[request.joinID] {
                if reason == "failed" { return .notFinished }
                if reason == "cancelled" { return .stopped }
            }
            // In only when a list signed by the account key holds the new device.
            if let current: Wire.DevicesResponse = await bestEffortAuthed(token: token, { token in
                try await self.api.call("GET", devicesPath, token: token)
            }),
               let head = try? current.list?.parsed(), head.isSignedByOwnKey, head.list.accountKey == accountPublic,
               head.list.devices.contains(where: { $0.deviceKey == code.deviceKey })
            {
                return .done
            }
            await config.sleep(FixedChoices.messagesJoinPoll)
        }
        // No word either way: the key may have reached it, and it finishes setting up by itself.
        return .unconfirmed
    }

    // MARK: The Share sheet's line (key-recovery-design §3, J19)

    /// The extensions learn that this phone is setting up: a file whose presence says it.
    func noteSettingUpForExtensions(_ state: MessagesAccountState) {
        guard scope != nil, let files = config.shared else { return }
        let settingUp: Bool
        if case .settingUp = state { settingUp = true } else { settingUp = false }
        let exists = FileManager.default.fileExists(atPath: files.settingUp.path)
        if settingUp, !exists {
            try? FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
            try? Data().write(to: files.settingUp)
        } else if !settingUp, exists, state != .loading {
            try? FileManager.default.removeItem(at: files.settingUp)
        }
    }

    // MARK: This device's own copy of the key (key-recovery-design §7.3)

    private var forgetLocalKeyURL: URL? { config.directory?.appending(path: "forget-local-key") }

    var forgetJoinedKeyURL: URL? { config.directory?.appending(path: "forget-joined-key") }

    /// The accounts whose joined key (a key a scan brought) must leave this phone: written before
    /// the session's token goes, and kept until the key is gone. A locked phone cannot read the
    /// key's item, so a sign-out may not get to delete it then; the token, which a restart would
    /// recognize the sign-out by, is already gone by then (review adv16).
    /// Throws when the notes are there but cannot be read or contain any malformed non-empty line:
    /// nothing may then be taken as clear (review final29; Q5).
    func joinedKeysToForget() throws -> Set<String> {
        guard let url = forgetJoinedKeyURL else {
            for entry in joinedToForgetInMemory {
                guard JoinedForgetNote.parse(entry) != nil else { throw LedgerParseError.damaged }
            }
            return joinedToForgetInMemory
        }
        switch ledgerRecoveryMarkerState(.forgetJoinedKey) {
        case .present:
            throw LedgerParseError.damaged
        case .unreadable(let error):
            throw error
        case .absent:
            break
        }
        // Read, never asked whether it exists: a folder that cannot be searched says "no file",
        // and only a file that surely is not there means no notes (review final32).
        switch FileRead.bytes(at: url) {
        case .absent:
            resetLedgerDamageCount(.forgetJoinedKey)
            return []
        case .unreadable(let error):
            throw error
        case .present(let data):
            let parsed = try Self.parseJoinedForgetNotesStrict(data)
            resetLedgerDamageCount(.forgetJoinedKey)
            return parsed
        }
    }

    func writeJoinedKeysToForget(_ accounts: Set<String>) throws {
        guard let url = forgetJoinedKeyURL else {
            joinedToForgetInMemory = accounts
            return
        }
        if accounts.isEmpty {
            try FileRead.removeIfPresent(at: url)
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(accounts.sorted().joined(separator: "\n").utf8).write(to: url, options: .atomic)
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }

    enum JoinedForgetNote {
        case keyed(account: ID16, key: Bytes32)
        case legacy(account: ID16)

        var account: ID16 {
            switch self {
            case .keyed(let account, _), .legacy(let account): account
            }
        }

        var encoded: String {
            switch self {
            case .keyed(let account, let key): "\(account.hex):\(key.hex)"
            case .legacy(let account): account.hex
            }
        }

        static func parse(_ line: String) -> JoinedForgetNote? {
            if let sep = line.firstIndex(of: ":") {
                let accountPart = String(line[..<sep])
                let keyPart = String(line[line.index(after: sep)...])
                guard let account = Hex.decode(accountPart).flatMap(ID16.init),
                      let key = Hex.decode(keyPart).flatMap(Bytes32.init)
                else { return nil }
                return .keyed(account: account, key: key)
            }
            guard let account = Hex.decode(line).flatMap(ID16.init) else { return nil }
            return .legacy(account: account)
        }
    }

    /// Resolves the public key (hex) of the live bound session's join checkpoint, falling back
    /// to the held `.joined` local key for checkpoints written before `joinCheckpointKey` existed.
    func currentJoinCheckpointKey() -> String? {
        guard let stored = scope?.stored else { return nil }
        if let hex = stored.joinCheckpointKey { return hex }
        guard stored.joinCheckpointVersion != nil || stored.joinCheckpointHash != nil,
              let account = ID16(uuidString: stored.accountID),
              let local = try? config.secrets.localAccountKey(account), local.provenance == .joined
        else { return nil }
        return local.key.publicKey.hex
    }

    /// Hole 1, one durable step (design §6, §13 [r22]): called synchronously before any status ask
    /// or other await whenever the bound live session meets a `session_invalid` (bare or with any
    /// reason) or a revoked stream event. Prohibits any further use of the joined key in one
    /// `saveSession()` write (`joinRevoked` + drop checkpoint), falls back to immediate deletion or
    /// a forget note if that write fails, and then tries physical deletion via `forgetJoinedKey`.
    func revokeJoinedKey(reason: MessagesSessionEnd? = nil) {
        invalidateAccountKeyCache()
        guard let s = scope, let stored = s.stored else { return }
        let account = ID16(uuidString: stored.accountID)
        let hasCheckpoint = stored.joinCheckpointVersion != nil || stored.joinCheckpointHash != nil || stored.joinCheckpointKey != nil
        if hasCheckpoint {
            let checkpointKey = currentJoinCheckpointKey()
            if let checkpointKey { s.stored?.joinRevoked = checkpointKey }
            s.stored?.dropJoinCheckpoint()
            let saved = saveSession()
            emit(.joinedKey(false))
            guard let account else { return }
            if !saved {
                var deleted = false
                if let local = try? config.secrets.localAccountKey(account), local.provenance == .joined,
                   checkpointKey == nil || local.key.publicKey.hex == checkpointKey
                {
                    deleted = (try? config.secrets.deleteLocalAccountKey(account)) != nil
                }
                if !deleted {
                    try? forgetJoinedKey(of: account, key: checkpointKey)
                }
            }
            let keyStillPresent: Bool = {
                do {
                    guard let local = try config.secrets.localAccountKey(account) else { return false }
                    return local.provenance == .joined && (checkpointKey == nil || local.key.publicKey.hex == checkpointKey)
                } catch {
                    return true
                }
            }()
            if keyStillPresent {
                do { try forgetJoinedKey(of: account, key: checkpointKey) } catch {
                    if let local = try? config.secrets.localAccountKey(account), local.provenance == .joined,
                       checkpointKey == nil || local.key.publicKey.hex == checkpointKey
                    {
                        try? config.secrets.deleteLocalAccountKey(account)
                    }
                }
            }
            return
        }
        guard let account else { return }
        if let revokedKey = stored.joinRevoked {
            let keyStillPresent: Bool = {
                do {
                    guard let local = try config.secrets.localAccountKey(account) else { return false }
                    return local.provenance == .joined && local.key.publicKey.hex == revokedKey
                } catch {
                    return true
                }
            }()
            if keyStillPresent {
                do { try forgetJoinedKey(of: account, key: revokedKey) } catch {
                    if let local = try? config.secrets.localAccountKey(account), local.provenance == .joined,
                       local.key.publicKey.hex == revokedKey
                    {
                        try? config.secrets.deleteLocalAccountKey(account)
                    }
                }
            } else {
                forgetNotedJoinedKeys()
            }
        } else if let local = try? config.secrets.localAccountKey(account), local.provenance == .joined {
            let keyHex = local.key.publicKey.hex
            do { try forgetJoinedKey(of: account, key: keyHex) } catch {
                try? config.secrets.deleteLocalAccountKey(account)
            }
        }
    }

    /// The session of `account` is ending here: its joined key, if it has one, goes. Noted first
    /// with its public key (design §13 [r23]), then tried at once. Throws when the note could not
    /// be written: the caller keeps the token.
    func forgetJoinedKey(of account: ID16, key publicKeyHex: String? = nil) throws {
        var resolvedKey = publicKeyHex.flatMap(Hex.decode).flatMap(Bytes32.init)
        if resolvedKey == nil, let stored = scope?.stored, stored.accountID == account.uuidString {
            resolvedKey = (stored.joinCheckpointKey ?? stored.joinRevoked).flatMap(Hex.decode).flatMap(Bytes32.init)
        }
        let note: JoinedForgetNote
        if let resolvedKey {
            note = .keyed(account: account, key: resolvedKey)
        } else {
            do {
                guard let local = try config.secrets.localAccountKey(account), local.provenance == .joined else {
                    forgetNotedJoinedKeys()
                    return
                }
                note = .keyed(account: account, key: local.key.publicKey)
            } catch {
                // Locked Keychain and no checkpoint key in hand: write an account-only note that
                // `forgetNotedJoinedKeys` resolves once on unlock.
                note = .legacy(account: account)
            }
        }
        var entries = try joinedKeysToForget()
        let encoded = note.encoded
        if !entries.contains(encoded) {
            entries.insert(encoded)
            try writeJoinedKeysToForget(entries)
        }
        forgetNotedJoinedKeys()
    }

    /// Deletes the noted joined keys it can, matching each note's public key so a newer scan's key
    /// is never touched (design §13 [r23]). Older account-only notes are resolved once against the
    /// key held now (rewritten with its public key if `.joined`, else dropped). A session of the
    /// same account never drops one: none can start while its account's note stands (`adopt`,
    /// review final26). Returns the accounts still noted; nil when the notes cannot be read, which
    /// holds every account.
    @discardableResult
    func forgetNotedJoinedKeys() -> Set<ID16>? {
        guard let noted = try? joinedKeysToForget() else { return nil }
        guard !noted.isEmpty else { return [] }
        var left = noted
        for entry in noted {
            guard let note = JoinedForgetNote.parse(entry) else { return nil }
            // Locked (or a read or delete that failed): the note stays for the next try.
            let local: LocalAccountKey?
            do { local = try config.secrets.localAccountKey(note.account) } catch { continue }
            switch note {
            case .keyed(let account, let key):
                if let local, local.provenance == .joined, local.key.publicKey == key {
                    do { try config.secrets.deleteLocalAccountKey(account) } catch { continue }
                }
                left.remove(entry)
            case .legacy(let account):
                // Older build's account-only note: resolve once against the key held now.
                if let local, local.provenance == .joined {
                    let resolved = JoinedForgetNote.keyed(account: account, key: local.key.publicKey).encoded
                    left.remove(entry)
                    left.insert(resolved)
                    do {
                        try config.secrets.deleteLocalAccountKey(account)
                        left.remove(resolved)
                    } catch {
                        // Keep the rewritten keyed note so the legacy note is resolved once.
                    }
                } else {
                    left.remove(entry)
                }
            }
        }
        // A note that could not be cleared still stands: its account stays held (review final27),
        // or a later key of it could be taken for the one noted.
        if left != noted {
            do { try writeJoinedKeysToForget(left) } catch { left = noted }
        }
        return Set(left.compactMap { JoinedForgetNote.parse($0)?.account })
    }

    /// Before this device's own copy (`localAccountKey`) takes another key: a key made here that
    /// iCloud Keychain lacks is kept apart by its public key first. Whether it was ever sent is not
    /// asked: a note of the send lived in the app's folder, which a reinstall empties while the
    /// Keychain keeps the key (both review lenses, final20/adv12), and an older build kept none.
    /// The server may hold any such key, and its lists never decide it spent.
    func keepAsideBeforeReplacing(_ account: ID16, with newKey: AccountKey) throws {
        guard let held = try config.secrets.localAccountKey(account), held.key != newKey, case .made = held.provenance,
              try config.secrets.accountKey(account, signing: held.key.publicKey) == nil
        else { return }
        try config.secrets.keepAside(held.key, account: account)
    }

    /// A key leaving its slot (pending, or this device's own copy made here): one iCloud Keychain
    /// lacks is kept apart first, sent or not (`keepAsideBeforeReplacing`). True when the slot may
    /// be emptied (false: it could not be kept, so it stays where it is).
    func setAsideIfUnsynced(_ key: AccountKey, account: ID16) -> Bool {
        guard (try? config.secrets.accountKey(account, signing: key.publicKey)) == nil else { return true }
        return (try? config.secrets.keepAside(key, account: account)) != nil
    }

    /// Sign Out with a sign-out still to reach the server: the device's own copy of the key goes
    /// once it has (it seals the leftovers and signs the removal). Kept in a file, so a quit in
    /// between still forgets it.
    func keepLocalKeyUntilSignedOut(_ account: ID16) {
        guard let url = forgetLocalKeyURL else {
            // No folder to keep the list in (tests): nothing waits.
            dropSettledCopies(account)
            return
        }
        let existing: [ID16]
        do {
            existing = try readAccountsWaitingForSignOut()
        } catch {
            Self.logFailure("messages.forgetLocalKey", error)
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var accounts = Set(existing.map(\.hex))
        accounts.insert(account.hex)
        try? Data(accounts.sorted().joined(separator: "\n").utf8).write(to: url, options: .atomic)
    }

    /// Every pending sign-out reached the server: the copy kept for it goes, if settled (a key
    /// iCloud Keychain holds). Signed in again to the same account meanwhile, it stays (the
    /// session uses it again).
    func forgetLocalKeyAfterSignOut() {
        guard let pending = try? readPendingSignOutIDs(), pending.isEmpty,
              let url = forgetLocalKeyURL
        else { return }
        let waiting: [ID16]
        do {
            waiting = try readAccountsWaitingForSignOut()
        } catch LedgerParseError.damaged {
            Self.logLedgerRecovery(file: "forget-local-key", step: "skip_waiting_list", outcome: "damaged")
            return
        } catch {
            Self.logFailure("messages.forgetLocalKey", error)
            return
        }
        // An account whose copy could not be dropped (a locked phone) stays listed for the next try.
        let left = waiting.filter { account in
            session?.accountID != account.uuidString && (try? config.secrets.dropSettledLocalCopy(account)) == nil
        }
        if left.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            try? Data(left.map(\.hex).sorted().joined(separator: "\n").utf8).write(to: url, options: .atomic)
        }
    }

    /// Drops this device's copy of the account's key where nothing needs it (`SecretStore.dropSettledLocalCopy`).
    func dropSettledCopies(_ account: ID16) { try? config.secrets.dropSettledLocalCopy(account) }

    /// Reads the accounts whose keys wait here for a sign-out to reach the server, throwing on
    /// I/O read failures or `LedgerParseError.damaged` on any malformed non-empty line so an
    /// unreadable or damaged `forget-local-key` is never treated as empty or rewritten.
    func readAccountsWaitingForSignOut() throws -> [ID16] {
        if forgetLocalKeyReadFailuresRemaining > 0 {
            forgetLocalKeyReadFailuresRemaining -= 1
            throw CocoaError(.fileReadUnknown)
        }
        guard let url = forgetLocalKeyURL else { return [] }
        switch FileRead.bytes(at: url) {
        case .absent:
            return []
        case .unreadable(let error):
            throw error
        case .present(let data):
            return try Self.parseWaitingForSignOutStrict(data)
        }
    }

    /// A Start Fresh whose answer never came, or came after Sign Out, left a key only this phone
    /// holds, and the server's list may be signed by it. Before a sign-out ends the session that
    /// can ask, the list is read: a key that signs it goes to iCloud Keychain (no one else holds
    /// it, and a key made here stays there). False when the list could not be read, or the key
    /// not written: the sign-out waits for its next try. Anything else proves nothing (a key the
    /// list is not signed by may still be on its way to the server; no list, or an account the
    /// server says is gone, which it could say falsely; a session that can no longer ask): the
    /// keys stay on this phone, off the sign-out's list, for the account's next sign-in here. Its
    /// enrollment uses a key that signs the list, and drops the others only once it has published
    /// a list of its own: the server takes each list only on the one before, so an older Start
    /// Fresh can no longer land.
    func settleUnresolvedKeys(token: String) async -> Bool {
        let waiting: [ID16]
        do {
            waiting = try readAccountsWaitingForSignOut()
        } catch LedgerParseError.damaged {
            // A deterministically damaged `forget-local-key` waiting list skips waiting-list key
            // cleanup without blocking `performSignOutOnServer` / `finishSignOut`; the damaged
            // file stays byte-identical.
            Self.logLedgerRecovery(file: "forget-local-key", step: "skip_waiting_list", outcome: "damaged")
            return true
        } catch {
            Self.logFailure("messages.forgetLocalKey", error)
            return false
        }
        guard !waiting.isEmpty else { return true }
        guard (try? readPendingSignOutIDs()) != nil else { return false }
        for account in waiting where session?.accountID != account.uuidString {
            let pendingItem: (key: AccountKey, replaces: Bytes32?)?
            let local: LocalAccountKey?
            do {
                pendingItem = try config.secrets.pendingAccountKey(account)
                local = try config.secrets.localAccountKey(account)
            } catch {
                return false
            }
            let pending = pendingItem?.key
            let made = local.flatMap { if case .made = $0.provenance { $0.key } else { nil } }
            let candidates = [pending, made].compactMap { $0 }
            guard !candidates.isEmpty else { continue }
            let head: SignedDeviceList?
            do {
                let answer: Wire.DevicesResponse = try await api.call("GET", "/v1/accounts/\(account.uuidString)/devices", token: token)
                head = try answer.list?.parsed()
            } catch let error as APIError where error.isUnknownOutcome || error.status == 429 {
                return false
            } catch {
                keepUntilSignedInAgain(account)
                continue
            }
            // No list (a 404 says the account is gone; a server may say so falsely, or hide the
            // list), or one that does not check: nothing proves these keys serve nothing, and one
            // may be the account's only copy. They stay on this phone, off the sign-out's list.
            guard let head, head.isSignedByOwnKey else {
                keepUntilSignedInAgain(account)
                continue
            }
            // The key that signs the list goes to iCloud Keychain, whichever it is.
            if let serving = candidates.first(where: { $0.publicKey == head.list.accountKey }) {
                let replaced: Bytes32? = if let local, local.key == serving, case .made(let r) = local.provenance { r } else if serving == pending { pendingItem?.replaces } else { nil }
                do { try promoteAccountKey(serving, account: account, retiring: replaced) } catch { return false }
            }
            // Any other key proves nothing by not signing it: a Start Fresh still on its way
            // can make it the key after this read, as late as the sign-out itself (a sign-out
            // publishes no list, so nothing here outdates it). It stays until this account
            // signs in here again; that enrollment publishes a list, after which an older
            // Start Fresh can never land (the server takes each list only on the one before).
            if candidates.contains(where: { $0.publicKey != head.list.accountKey }) {
                keepUntilSignedInAgain(account)
                continue
            }
            try? config.secrets.deletePendingAccountKey(account)
        }
        return true
    }

    /// Takes an account off the sign-out's list: its keys stay here until it signs in again.
    private func keepUntilSignedInAgain(_ account: ID16) {
        guard let url = forgetLocalKeyURL else { return }
        let waiting: [ID16]
        do {
            waiting = try readAccountsWaitingForSignOut()
        } catch LedgerParseError.damaged {
            Self.logLedgerRecovery(file: "forget-local-key", step: "skip_waiting_list", outcome: "damaged")
            return
        } catch {
            Self.logFailure("messages.forgetLocalKey", error)
            return
        }
        let rest = waiting.filter { $0 != account }.map(\.hex)
        if rest.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            try? Data(rest.sorted().joined(separator: "\n").utf8).write(to: url, options: .atomic)
        }
    }

    /// Whether a `.joined` local key for `account` is usable in the live bound session: it must
    /// match a join checkpoint on the live stored session and not be named in `joinRevoked`.
    func isUsableJoinedKey(_ key: Bytes32, for account: ID16) -> Bool {
        guard let s = scope, let stored = s.stored, stored.accountID == account.uuidString else { return false }
        guard stored.joinRevoked != key.hex else { return false }
        return (try? readJoinCheckpoint(for: key, knownJoinedKey: key)) != nil
    }

    /// This device's own copy of `account`'s key, treating any `.joined` copy without a matching
    /// join checkpoint in the live stored session (or named in `joinRevoked`) as absent.
    func usableLocalAccountKey(_ account: ID16) throws -> LocalAccountKey? {
        guard let local = try config.secrets.localAccountKey(account) else { return nil }
        if local.provenance == .joined, !isUsableJoinedKey(local.key.publicKey, for: account) {
            return nil
        }
        return local
    }

    /// True when this device holds the key a scan brought (Sign Out asks first: it forgets it).
    func holdsJoinedKey() -> Bool {
        guard let session, let account = ID16(uuidString: session.accountID),
              let local = try? usableLocalAccountKey(account) else { return false }
        return local.provenance == .joined
    }

    /// A key this device made by Start Fresh signs the server's list, and iCloud Keychain has no
    /// item for it (its write failed, or a sign-out kept it here unsettled), or the older builds'
    /// item holds the key it replaced again (a late iCloud write): this device writes it there.
    func repairSyncedAccountKey() async {
        guard let s = scope, let token = s.token, let stored = s.stored, stored.enrolled, let account = ID16(uuidString: stored.accountID),
              let local = try? config.secrets.localAccountKey(account), case .made(let replaced) = local.provenance
        else { return }
        let missing = if case .success(nil) = Result(catching: { try config.secrets.accountKey(account, signing: local.key.publicKey) }) {
            true
        } else { false }
        let legacy = (try? config.secrets.read(.accountKey(account))).flatMap { $0 }.flatMap { try? AccountKey(seed: $0) }
        guard missing || legacy?.publicKey == replaced else { return }
        let devicesPath = "/v1/accounts/\(account.uuidString)/devices"
        guard let current: Wire.DevicesResponse = await bestEffortAuthed(token: token, { token in
            try await self.api.call("GET", devicesPath, token: token)
        }),
              let head = try? current.list?.parsed(), head.isSignedByOwnKey, head.list.accountKey == local.key.publicKey,
              s.live, s.token == token,
              let again = try? config.secrets.localAccountKey(account), again.key == local.key
        else { return }
        try? promoteAccountKey(local.key, account: account, retiring: replaced)
    }

    /// This device's account key, propagating Keychain read errors so callers making destructive
    /// decisions (such as Sign Out leftovers capture or flushing legacy leftovers) never treat an
    /// unreadable Keychain as an absent key.
    func readOwnAccountKey(_ account: ID16) throws -> AccountKey? {
        let local = try usableLocalAccountKey(account)?.key
        if let pinned = trust[account]?.head.list.accountKey {
            if let synced = try config.secrets.accountKey(account, signing: pinned) { return synced }
            if local?.publicKey == pinned { return local }
        }
        // No pin: this device's own, else the only key iCloud Keychain holds, else (it holds
        // none) the older builds' single item. Several and no pin: no guess, since one may be
        // retired.
        let synced = try config.secrets.accountKeys(account)
        if let local { return local }
        if synced.count == 1 { return synced[0] }
        guard synced.isEmpty else { return nil }
        return try config.secrets.readThreeWay(.accountKey(account), decode: { try AccountKey(seed: $0) }).valueOrAbsent()
    }

    /// This device's account key: the one that signs the list it pinned, from iCloud Keychain or
    /// its own copy (joined or made); without a pin, iCloud Keychain's, else its own.
    func ownAccountKey(_ account: ID16) -> AccountKey? {
        if let s = scope, let cached = s.cachedAccountKey, cached.account == account {
            let pinned = s.trust[account]?.head.list.accountKey
            if pinned == nil || pinned == cached.key.publicKey { return cached.key }
        }
        guard let key = (try? readOwnAccountKey(account)) ?? nil else { return nil }
        if let s = scope, s.own?.account == account {
            let pinned = s.trust[account]?.head.list.accountKey
            if pinned == nil || pinned == key.publicKey {
                s.cachedAccountKey = (account, key)
            }
        }
        return key
    }

    /// This device's account key that signs `wanted`: the iCloud Keychain copy or this device's
    /// own (a joined or made key).
    func accountKeyMatching(_ wanted: Bytes32, account: ID16) throws -> AccountKey? {
        if let key = try config.secrets.accountKey(account, signing: wanted) { return key }
        if let local = try usableLocalAccountKey(account), local.key.publicKey == wanted { return local.key }
        return nil
    }
}

private extension ID16 {
    var bytes: Data {
        var w = ByteWriter(capacity: 16)
        w.id(self)
        return w.data
    }
}
