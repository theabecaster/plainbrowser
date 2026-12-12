import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The vault's rule as a property (auth §7.8): whatever happens to the phone after the first
/// Start Fresh of a run ended its session, the token the server would take as a proof is never
/// lost. Seeded random runs mix these paths for one account and its one proof: hearing the
/// answer, a bare answer, the start, a restart, signing in again, Sign Out, a reinstall, the
/// network going and coming back, the Keychain refusing reads, writes and deletes of each item
/// involved, an answer and a local action launched together (their order is the scheduler's;
/// the held orders are in `ResetProofTests`), and the clock moving both ways. Delete Account,
/// another account and several proofs competing for the room are covered in `ResetProofTests`,
/// not here. After each step the token must still be somewhere the
/// phone will look (the session's item, the vault, a pending sign-out); after the faults stop
/// and the phone starts twice, it must be a proof in the vault.
@Suite(.serialized)
struct ResetProofModelTests {
    static let steps = 10

    /// Where an older build left the token when this build first starts (inventory rows,
    /// build/new-device-journey-proof/reset-extra-inventory.md). A new row is a new case here,
    /// and `ResetProofClassTests` runs it against every pair of steps.
    enum Row: String, CaseIterable, Sendable, CustomStringConvertible {
        /// T1: the session's item, its file saying the session is live (the phone heard nothing).
        case liveSession = "T1"
        /// T2: the session's item with no session file (it could not be written, or a reinstall).
        case sessionNoFile = "T2"
        /// T3: the check credential, the session file saying the session ended, no session item.
        case check = "T3"
        /// T4: a pending sign-out its list names (an older build's offline Sign Out).
        case pendingListed = "T4"
        /// T5: a pending sign-out's item its list does not name (that, then a reinstall).
        case pendingUnlisted = "T5"
        /// T8: a shipped build's clean-up stopped part way: the session's item and its live file
        /// are still there, and the list names the token as pending, though its item went (a
        /// retry deleted it, then the app stopped before the list changed; review rx-code16).
        case interruptedCleanup = "T8"
        /// T9: the session's file names another account than the token's (an older build's
        /// switch whose file writes failed; review rx-adv16). The file has no token id.
        case otherAccountFile = "T9"

        var description: String { rawValue }
    }

    enum Step: CustomStringConvertible {
        case hear, hearBare, start, signIn, signOut, reinstall
        /// The pending sign-outs tried again, alone (inventory step S5).
        case retry
        /// Plain quits and starts again: the same folder and Keychain, a new engine (review rx-code6).
        case restart
        case raceHearSignOut, raceHearSignIn
        /// The network goes (true) or comes back (false): a Sign Out then stays pending.
        case offline(Bool)
        case faults(read: Set<String>, write: Set<String>, delete: Set<String>)
        case clock(hours: Int)

        var description: String {
            switch self {
            case .hear: "hear"
            case .hearBare: "hearBare"
            case .start: "start"
            case .signIn: "signIn"
            case .signOut: "signOut"
            case .reinstall: "reinstall"
            case .retry: "retry"
            case .restart: "restart"
            case .raceHearSignOut: "race(hear, signOut)"
            case .raceHearSignIn: "race(hear, signIn)"
            case .faults(let r, let w, let d): "faults(read: \(r.sorted()), write: \(w.sorted()), delete: \(d.sorted()))"
            case .clock(let h): "clock(\(h)h)"
            case .offline(let on): "offline(\(on))"
            }
        }
    }

    /// SplitMix64: the same seed, the same steps.
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// A clock that also goes back.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var offset: Int64 = 0
        var now: UInt64 { lock.withLock { UInt64(Int64(Date().timeIntervalSince1970 * 1000) + offset) } }
        func move(hours: Int) { lock.withLock { offset += Int64(hours) * 3_600_000 } }
    }

    static let items = ["vault", "check", "session", "signOut"]

    static func randomStep(_ rng: inout Seeded) -> Step {
        func subset() -> Set<String> { Set(items.filter { _ in Int.random(in: 0..<3, using: &rng) == 0 }) }
        switch Int.random(in: 0..<14, using: &rng) {
        case 0: return .hear
        case 1: return .hearBare
        case 2: return .start
        case 3: return .signIn
        case 4: return .signOut
        case 5: return .reinstall
        case 6: return .raceHearSignOut
        case 7: return .raceHearSignIn
        case 8, 9: return .faults(read: subset(), write: subset(), delete: subset())
        case 10: return .faults(read: [], write: [], delete: [])
        case 11: return .offline(Bool.random(using: &rng))
        case 12: return .restart
        default: return .clock(hours: Int.random(in: -48...120, using: &rng))
        }
    }

    /// Each seed prints its steps when it fails, so a failure replays by its seed.
    @Test(arguments: Array(UInt64(1)...UInt64(40))) func theProofIsNeverLost(seed: UInt64) async throws {
        var rng = Seeded(state: seed)
        let plan = (0..<Self.steps).map { _ in Self.randomStep(&rng) }
        try await Self.run(plan, note: "seed \(seed): \(plan)")
    }

    /// The class rounds rx-adv4, rx-code5 and rx-adv5 found, as fixed runs: a token left where only
    /// an app file found it (an offline Sign Out, then a reinstall) or written over before it was
    /// handed on (a reinstall whose check could not keep the old session, then a sign-in).
    static let lostCopies: [[Step]] = [
        [.offline(true), .signOut, .reinstall, .offline(false), .start],
        [.offline(true), .signOut, .reinstall, .start, .offline(false), .signIn],
        [.reinstall, .faults(read: [], write: ["vault", "signOut"], delete: []), .signIn, .faults(read: [], write: [], delete: []), .signIn],
        [.reinstall, .faults(read: [], write: ["vault", "signOut"], delete: []), .start, .signIn, .faults(read: [], write: [], delete: [])],
        // A Sign Out offline whose token the Keychain will not keep as a pending sign-out, with
        // and without room in the vault: the vault has it before the erase, or nothing is erased.
        [.offline(true), .faults(read: [], write: ["signOut"], delete: []), .signOut, .faults(read: [], write: [], delete: [])],
        [.offline(true), .faults(read: [], write: ["vault", "signOut"], delete: []), .signOut, .faults(read: [], write: [], delete: [])],
    ]

    @Test(arguments: Array(lostCopies.indices)) func theClassOfLostCopiesIsNeverLost(index: Int) async throws {
        let plan = Self.lostCopies[index]
        try await Self.run(plan, note: "fixed run \(index): \(plan)")
    }

    /// `stepsWork`: no fault is set, so each step must also do its job. A guard that refuses to
    /// destroy what the vault did not take keeps the token, but a sign-in or a Sign Out it stops
    /// leaves the person stuck, so the sweep must have taken it first.
    static func run(_ plan: [Step], row: Row = .liveSession, stepsWork: Bool = false, note: String) async throws {

        let server = FakeServer()
        let clock = Clock()
        let root = FileManager.default.temporaryDirectory.appending(path: "reset-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var installs = 0
        func folder() throws -> URL {
            installs += 1
            let url = root.appending(path: "install-\(installs)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        var directory = try folder()
        let (old, new) = try await ResetProofTests.phones(server, directory: directory, now: { clock.now })
        let store = old.secrets
        let account = try #require(ID16(uuidString: await old.accountID))
        let proof = try #require(try store.read(.session))
        // The run's first Start Fresh, elsewhere: the old phone's session is the proof. The old
        // phone is closed first, its loops and their work ended, so it hears nothing by itself
        // and each step's path is the one that meets the end (review rx-code5). Only put in the
        // background, its outbox or a request already on its way could meet the end first and
        // put the proof in the vault before the run began, so the run tested nothing of its row
        // (tests-75: 25 class cases of rows T8 and T9).
        try await old.engine.closeForTest()
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        await server.setProofOnReplace(false)
        try await new.engine.closeForTest()
        #expect(try store.resetProofNames().isEmpty, "the old phone heard the Start Fresh by itself; \(note)")

        var engine = old.engine
        // The secrets the current install reads through: a reinstall's check wraps the Keychain,
        // and a restart keeps the install's wrapper (review rx-code7).
        var secrets: any SecretStore = store
        func relaunched() -> MessagesEngine {
            var config = MessagesEngineConfiguration(
                server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: secrets, transport: server, devAuthSecret: "s"
            )
            config.baseURL = ResetProofTests.base
            config.accountKeyWait = 0.1
            config.accountKeyPoll = 0.05
            config.enrollRetryDelay = nil
            config.now = { clock.now }
            return MessagesEngine(config)
        }
        // The row: what an older build left, and where, when this build starts (it knows nothing
        // of the vault, which is empty). The old phone's engine stops; this build's starts on it.
        if row != .liveSession {
            try await old.engine.closeForTest()
            let sessionFile = directory.appending(path: "session.json")
            let id = try #require(PendingSignOuts.id(of: proof))
            switch row {
            case .liveSession: break
            case .sessionNoFile:
                try FileManager.default.removeItem(at: sessionFile)
            case .check:
                var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sessionFile)) as? [String: Any])
                json["invalid"] = true
                try JSONSerialization.data(withJSONObject: json).write(to: sessionFile)
                try store.write(.endedSession, proof)
                try store.delete(.session)
            case .pendingListed, .pendingUnlisted:
                try store.write(.signOutToken(id), proof)
                try store.delete(.session)
                try FileManager.default.removeItem(at: sessionFile)
                if row == .pendingListed { try PendingSignOuts.write([id], in: directory) }
            case .interruptedCleanup:
                try PendingSignOuts.write([id], in: directory)
            case .otherAccountFile:
                var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sessionFile)) as? [String: Any])
                json["accountID"] = ID16.random().uuidString
                // The switch's file write failed: it still names the other account's token.
                json["tokenID"] = try #require(PendingSignOuts.id(of: Crypto.random32())).hex
                try JSONSerialization.data(withJSONObject: json).write(to: sessionFile)
            }
            #expect(try store.resetProofNames().isEmpty, "an older build has no vault")
            engine = relaunched()
        }
        var defaults: [String] = []
        defer { for suite in defaults { UserDefaults().removePersistentDomain(forName: suite) } }
        let bare = APIError.http(status: 401, code: "session_invalid", body: Data(#"{"error":"session_invalid","message":""}"#.utf8), retryAfter: nil)

        @Sendable func hear(_ engine: MessagesEngine) async {
            // Booted first: a new engine (a reinstall, a restart) has no token in memory until then.
            await engine.boot()
            _ = try? await engine.banRule()
        }
        @Sendable func signIn(_ engine: MessagesEngine) async {
            try? await engine.signInForDevelopment(name: "ana")
            // A file that names another account asks first; the person chooses this one.
            if await engine.pendingSwitch != nil { try? await engine.confirmAccountSwitch() }
        }
        @Sendable func signOut(_ engine: MessagesEngine) async {
            try? await engine.signOut()
            await engine.leavingTask?.value
        }
        func start(_ engine: MessagesEngine) async {
            await engine.boot()
            await engine.retryPendingSignOut()
            await engine.checkEndedAccount()
        }

        /// Where the phone will look for the token: read past any fault.
        func held() throws -> Bool {
            let (r, w, d) = (store.refusesRead, store.refusesWrite, store.refusesDelete)
            store.refusesRead = nil
            store.refusesWrite = nil
            store.refusesDelete = nil
            defer {
                store.refusesRead = r
                store.refusesWrite = w
                store.refusesDelete = d
            }
            // Every place the sweep reads (inventory rows T1 to T5; T8 and T9 are T1 kept differently), and the vault.
            if try store.read(.session) == proof || store.read(.endedSession) == proof { return true }
            for name in try store.resetProofNames() {
                if try store.read(.resetProof(name)) == proof { return true }
            }
            // A pending sign-out's item counts whether or not its list names it: the sweep finds
            // it by its item, and a reinstall lists it again.
            for id in try store.signOutTokenIDs() where try store.read(.signOutToken(id)) == proof { return true }
            return false
        }

        for (i, step) in plan.enumerated() {
            switch step {
            case .hear: await hear(engine)
            case .hearBare:
                await engine.boot()
                await engine.handleSessionError(bare)
            case .start: await start(engine)
            case .signIn:
                await signIn(engine)
                if stepsWork {
                    let now = await engine.session
                    #expect(now != nil && now?.invalid != true, "the sign-in was stopped after step \(i); \(note)")
                    #expect(try store.read(.session).map { $0 != proof } == true, "the sign-in kept no new session after step \(i); \(note)")
                }
            case .signOut:
                await signOut(engine)
                if stepsWork { #expect(await engine.session == nil, "the Sign Out was stopped after step \(i); \(note)") }
            case .retry:
                await engine.boot()
                await engine.retryPendingSignOut()
            case .reinstall:
                // Deleted and installed again: the files go, the Keychain stays.
                let suite = "ResetProofModelTests.\(UUID().uuidString)"
                defaults.append(suite)
                directory = try folder()
                secrets = FreshInstallSecrets(store, defaults: UserDefaults(suiteName: suite)!, directory: directory)
                var config = MessagesEngineConfiguration(
                    server: .dev, directory: directory, clientHeader: "ios/1/1",
                    secrets: secrets,
                    transport: server, devAuthSecret: "s"
                )
                config.baseURL = ResetProofTests.base
                config.accountKeyWait = 0.1
                config.accountKeyPoll = 0.05
                config.enrollRetryDelay = nil
                config.now = { clock.now }
                try await engine.closeForTest()
                engine = MessagesEngine(config)
            case .restart:
                // A relaunch ends the old process, so its engine is closed and its files released (batch b62: too many open files).
                try await engine.closeForTest()
                engine = relaunched()
                await start(engine)
            case .raceHearSignOut:
                let e = engine
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await hear(e) }
                    group.addTask { await signOut(e) }
                }
            case .raceHearSignIn:
                let e = engine
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await hear(e) }
                    group.addTask { await signIn(e) }
                }
            case .faults(let read, let write, let delete):
                store.refusesRead = ResetProofTests.refusing(read)
                store.refusesWrite = ResetProofTests.refusing(write)
                store.refusesDelete = ResetProofTests.refusing(delete)
            case .clock(let hours):
                clock.move(hours: hours)
            case .offline(let on):
                for path in ["/v1/devices/me/push", "/v1/auth/sign-out", "/v1/account/status"] { await server.fail(path, times: on ? 100_000 : 0) }
            }
            #expect(try held(), "lost after step \(i) (\(step)); \(note)")
        }

        // The faults stop and the network comes back; the phone hears whatever it has not heard,
        // and starts twice.
        for path in ["/v1/devices/me/push", "/v1/auth/sign-out", "/v1/account/status"] { await server.fail(path, times: 0) }
        store.refusesRead = nil
        store.refusesWrite = nil
        store.refusesDelete = nil
        await hear(engine)
        await start(engine)
        await start(engine)
        let names = try store.resetProofNames()
        let kept = try names.filter { $0.kind == .proof && $0.account == account }.contains { try store.read(.resetProof($0)) == proof }
        // Row T9 with no sign-in since: the session's file still names another account but not
        // the token in the session's item, so it cannot say who is signed in, and no proof is
        // kept for an account it may not be (`ResetProofVault.entry`). The server named its
        // account, so it waits as one to ask about under that account, and the account's Start
        // Fresh sends it.
        let waits = try row == .otherAccountFile
            && names.contains { $0.kind == .toAsk && $0.account == account && (try? store.read(.resetProof($0))) == proof }
            && ResetProofVault(store).startFreshTokens(account, nowMs: clock.now).contains(proof)
        #expect(kept || waits, "not a proof after recovery; \(note); names \(names.map(\.kind))")
        try await engine.closeForTest()
    }
}
