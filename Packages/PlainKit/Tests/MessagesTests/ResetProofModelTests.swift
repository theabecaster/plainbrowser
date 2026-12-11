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

    enum Step: CustomStringConvertible {
        case hear, hearBare, start, signIn, signOut, reinstall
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
    ]

    @Test(arguments: Array(lostCopies.indices)) func theClassOfLostCopiesIsNeverLost(index: Int) async throws {
        let plan = Self.lostCopies[index]
        try await Self.run(plan, note: "fixed run \(index): \(plan)")
    }

    static func run(_ plan: [Step], note: String) async throws {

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
        // phone is in the background and hears nothing by itself, so each step's path is the one
        // that meets the end (review rx-code5).
        await old.engine.setActive(false)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        await server.setProofOnReplace(false)

        var engine = old.engine
        // The secrets the current install reads through: a reinstall's check wraps the Keychain,
        // and a restart keeps the install's wrapper (review rx-code7).
        var secrets: any SecretStore = store
        var defaults: [String] = []
        defer { for suite in defaults { UserDefaults().removePersistentDomain(forName: suite) } }
        let bare = APIError.http(status: 401, code: "session_invalid", body: Data(#"{"error":"session_invalid","message":""}"#.utf8), retryAfter: nil)

        @Sendable func hear(_ engine: MessagesEngine) async {
            // Booted first: a new engine (a reinstall, a restart) has no token in memory until then.
            await engine.boot()
            _ = try? await engine.banRule()
        }
        @Sendable func signIn(_ engine: MessagesEngine) async { try? await engine.signInForDevelopment(name: "ana") }
        @Sendable func signOut(_ engine: MessagesEngine) async {
            try? await engine.signOut()
            await engine.leavingTask?.value
        }
        func start(_ engine: MessagesEngine) async {
            await engine.boot()
            await engine.checkEndedAccount()
            await engine.retryPendingSignOut()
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
            if try store.read(.session) == proof { return true }
            for name in try store.resetProofNames() {
                if try store.read(.resetProof(name)) == proof { return true }
            }
            // A pending sign-out counts only when its list names it: the list is what is retried.
            if let id = PendingSignOuts.id(of: proof), try store.read(.signOutToken(id)) == proof,
               PendingSignOuts.read(in: directory).contains(id)
            {
                return true
            }
            return false
        }

        for (i, step) in plan.enumerated() {
            switch step {
            case .hear: await hear(engine)
            case .hearBare:
                await engine.boot()
                await engine.handleSessionError(bare)
            case .start: await start(engine)
            case .signIn: await signIn(engine)
            case .signOut: await signOut(engine)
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
                engine = MessagesEngine(config)
            case .restart:
                var config = MessagesEngineConfiguration(
                    server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: secrets, transport: server, devAuthSecret: "s"
                )
                config.baseURL = ResetProofTests.base
                config.accountKeyWait = 0.1
                config.accountKeyPoll = 0.05
                config.enrollRetryDelay = nil
                config.now = { clock.now }
                engine = MessagesEngine(config)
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
        #expect(kept, "not a proof after recovery; \(note); names \(names.map(\.kind))")
    }
}
