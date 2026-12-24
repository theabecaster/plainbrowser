import Foundation
import Messages
import Observation
import Testing
@testable import FeatureUI

/// Your Name in Comments under every interleaving (lead, 2026-12-11, after five review rounds of
/// races): a fake server holds the truth for two accounts; every read and removal the list makes
/// suspends, is processed by the server and is delivered as separate steps, in a seeded random
/// order, among random opens, pages, removals (taken or refused), rereads, account changes and
/// the phone's readiness. After every step:
///   1. the rows shown are the server's rows for the current account within the loaded range,
///      less the removals in flight;
///   2. once everything has settled, the count is the server's;
///   3. no row of another account ever shows;
///   4. a row the server still holds is never out of reach: shown, in flight, or past the loaded
///      range while a page remains;
///   5. once everything has settled, signed in and ready, the list is loaded;
///   6. a failed list shows no count (`value == nil`).
@MainActor
@Suite struct PassportNamesPropertyTests {
    /// SplitMix64: one seed, one run.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
    }

    /// A call the list made, waiting on the server.
    @MainActor final class Call {
        enum Kind { case read(cursor: String?), remove(UUID, refused: Bool) }
        let kind: Kind
        let account: String?
        /// The sign-in it was made under: an answer after another one is not given.
        let session: Int
        var processed: Any?
        var deliverRead: ((Result<CommentNamesPage, CommentsError>) -> Void)?
        var deliverRemove: ((Result<Void, CommentsError>) -> Void)?
        init(_ kind: Kind, account: String?, session: Int) {
            self.kind = kind
            self.account = account
            self.session = session
        }
        var removedID: UUID? { if case .remove(let id, _) = kind { id } else { nil } }
    }

    /// The server and the phone's Messages, scripted.
    @MainActor @Observable final class Server: CommentNamesSource {
        var sessionAccountID: String?
        var ready = true
        var canListNames: Bool { sessionAccountID != nil && ready }
        @ObservationIgnored var truth: [String: [CommentNameRow]] = [:]
        @ObservationIgnored var everyRow: [String: Set<UUID>] = [:]
        @ObservationIgnored var session = 0
        @ObservationIgnored var calls: [Call] = []
        @ObservationIgnored var refusals: [UUID: Bool] = [:]
        /// The server's own time for each row, to the microsecond; the phone gets milliseconds
        /// (the wire's `created_at`), as the real server sends (Codex round 37, item 1).
        @ObservationIgnored var precise: [UUID: Double] = [:]
        /// Whether the next read the server takes fails (offline), drawn by the run.
        @ObservationIgnored var failsRead: () -> Bool = { false }
        static let pageSize = 3

        func signIn(_ account: String?) {
            sessionAccountID = account
            session += 1
        }

        func namesInComments(cursor: String?, as account: String?) async throws(CommentsError) -> CommentNamesPage {
            let call = Call(.read(cursor: cursor), account: account, session: session)
            calls.append(call)
            let result = await withCheckedContinuation { (done: CheckedContinuation<Result<CommentNamesPage, CommentsError>, Never>) in
                call.deliverRead = { done.resume(returning: $0) }
            }
            return try result.get()
        }

        func removeMyName(fromComment id: UUID, as account: String?) async throws(CommentsError) {
            let call = Call(.remove(id, refused: refusals[id] ?? false), account: account, session: session)
            calls.append(call)
            let result = await withCheckedContinuation { (done: CheckedContinuation<Result<Void, CommentsError>, Never>) in
                call.deliverRemove = { done.resume(returning: $0) }
            }
            try result.get()
        }

        func key(_ row: CommentNameRow) -> String { "\(precise[row.commentID]!)|\(row.commentID.uuidString)" }

        func older(_ a: CommentNameRow, than key: String) -> Bool {
            let parts = key.split(separator: "|")
            let time = Double(parts[0])!, id = String(parts[1])
            let at = precise[a.commentID]!
            return at < time || (at == time && a.commentID.uuidString < id)
        }

        /// The server takes the call: reads what it holds now, or removes.
        func process(_ call: Call) {
            let mismatch = call.account == nil || call.account != sessionAccountID || call.session != session
            switch call.kind {
            case .read(let cursor):
                guard !mismatch, let account = call.account else { call.processed = Result<CommentNamesPage, CommentsError>.failure(.notSignedIn); return }
                if failsRead() { call.processed = Result<CommentNamesPage, CommentsError>.failure(.offline); return }
                let all = truth[account] ?? []
                let after = cursor.map { c in all.filter { older($0, than: c) } } ?? all
                let page = Array(after.prefix(Self.pageSize))
                let next = after.count > Self.pageSize ? page.last.map(key) : nil
                call.processed = Result<CommentNamesPage, CommentsError>.success(
                    CommentNamesPage(rows: page, cursor: next, count: cursor == nil ? all.count : nil)
                )
            case .remove(let id, let refused):
                guard !mismatch, let account = call.account else { call.processed = Result<Void, CommentsError>.failure(.notSignedIn); return }
                if refused {
                    call.processed = Result<Void, CommentsError>.failure(.offline)
                } else {
                    truth[account]?.removeAll { $0.commentID == id }
                    call.processed = Result<Void, CommentsError>.success(())
                }
            }
        }

        /// The answer reaches the phone: not given when another sign-in came meanwhile.
        func deliver(_ call: Call) {
            calls.removeAll { $0 === call }
            let stale = call.session != session
            switch call.kind {
            case .read:
                let result = call.processed as! Result<CommentNamesPage, CommentsError>
                call.deliverRead?(stale ? .failure(.notSignedIn) : result)
            case .remove:
                let result = call.processed as! Result<Void, CommentsError>
                call.deliverRemove?(stale ? .failure(.notSignedIn) : result)
            }
        }
    }

    /// One seeded run: its steps, then everything settled; the first broken invariant fails it
    /// with the seed and the steps that led there.
    func run(seed: UInt64, steps: Int) async -> String? {
        var random = Random(state: seed)
        let server = Server()
        let base = Date(timeIntervalSince1970: 1_000_000)
        var n = 0
        for account in ["a", "b"] {
            var list: [CommentNameRow] = []
            for i in 0..<(4 + random.below(6)) {
                n += 1
                // Rows close in time: some share a millisecond (on the phone) but not a
                // microsecond (on the server), and some share both: the server orders by its
                // own time, then the id, and the phone must never reorder by its rounded one.
                let micro = Double(random.below(3)) / 1_000_000
                let precise = base.timeIntervalSince1970 - Double(i / 2) / 1000 + micro
                let id = UUID(uuidString: String(format: "00000000-0000-7000-8000-%012d", 900 - n))!
                server.precise[id] = precise
                list.append(CommentNameRow(
                    commentID: id, host: "\(account).example", authorHandle: "w\(n)",
                    createdAt: Date(timeIntervalSince1970: (precise * 1000).rounded(.down) / 1000)
                ))
            }
            list.sort { a, b in
                let x = server.precise[a.commentID]!, y = server.precise[b.commentID]!
                return x != y ? x > y : a.commentID.uuidString > b.commentID.uuidString
            }
            server.truth[account] = list
            server.everyRow[account] = Set(list.map(\.commentID))
        }
        var failures = random
        server.failsRead = { failures.chance(12) }
        server.signIn("a")
        let model = PassportNamesModel(source: server)
        model.startFollowing()
        var log: [String] = []

        func settleTurns() async { for _ in 0..<30 { await Task.yield() } }

        /// `settled`: nothing is out, so a count shown must be the server's. `strict`: the
        /// network is back and the list was reopened, so it must be loaded with a count.
        func check(settled: Bool, strict: Bool = false) -> String? {
            let account = server.sessionAccountID
            let shown = model.rows.map(\.commentID)
            // 3. Nothing of another account.
            let own = account.flatMap { server.everyRow[$0] } ?? []
            if let stranger = shown.first(where: { !own.contains($0) }) { return "3: a row of another account shows (\(stranger))" }
            // 6. A failed list never shows a count (independent round 41).
            if model.phase == .failed, let value = model.value { return "6: failed, but value is \(value)" }
            guard let account, model.phase == .loaded else {
                if strict, server.canListNames { return "5: settled and ready, but the list is \(model.phase)" }
                return nil
            }
            let truth = server.truth[account] ?? []
            let inFlight = Set(server.calls.filter { $0.session == server.session }.compactMap(\.removedID))
            let reached = model.loadedThrough.map(server.key)
            let inRange = truth.filter { row in reached.map { !server.older(row, than: $0) } ?? false }
            // 1. The loaded range, less removals in flight.
            let expected = inRange.map(\.commentID).filter { !inFlight.contains($0) }
            if shown != expected { return "1: shows \(shown.map(Self.short)) but the server's range less in-flight is \(expected.map(Self.short))" }
            // 4. Nothing the server holds is out of reach.
            for row in truth where !shown.contains(row.commentID) && !inFlight.contains(row.commentID) {
                let past = reached.map { server.older(row, than: $0) } ?? true
                if !(model.hasMore && past) { return "4: \(Self.short(row.commentID)) is held but out of reach" }
            }
            // 2. A count shown is the server's once settled; a stale one is never shown.
            if settled, model.value != nil, model.count != truth.count { return "2: count \(String(describing: model.count)), server \(truth.count)" }
            return nil
        }

        for _ in 0..<steps {
            let roll = random.below(100)
            switch roll {
            case ..<10:
                log.append("open")
                Task { await model.refresh() }
            case ..<18:
                log.append("page")
                Task { await model.loadMore() }
            case ..<30:
                guard !model.rows.isEmpty else { continue }
                let row = model.rows[random.below(model.rows.count)]
                let refused = random.chance(35)
                server.refusals[row.commentID] = refused
                log.append("remove \(Self.short(row.commentID))\(refused ? " (refused)" : "")")
                Task { await model.remove(row) }
            case ..<35:
                // Another account, or none (the same one again is no change on a phone).
                let others = ["a", "b", nil].filter { $0 != server.sessionAccountID }
                let to = others[random.below(others.count)]
                log.append("account \(to ?? "none")")
                server.signIn(to)
            case ..<39:
                server.ready.toggle()
                log.append(server.ready ? "ready" : "not ready")
            default:
                guard !server.calls.isEmpty else { continue }
                let call = server.calls[random.below(server.calls.count)]
                if call.processed == nil {
                    server.process(call)
                    log.append("server takes \(Self.describe(call))")
                    if random.chance(30) { server.deliver(call); log.append("  and answers") }
                } else {
                    server.deliver(call)
                    log.append("answer to \(Self.describe(call))")
                }
            }
            await settleTurns()
            if let broken = check(settled: false) { return "seed \(seed): \(broken)\nsteps: \(log.joined(separator: "; "))" }
        }
        // Everything settles: the phone ready, every call taken and answered.
        if !server.ready { server.ready = true; log.append("ready") }
        for _ in 0..<500 {
            await settleTurns()
            guard !server.calls.isEmpty else { break }
            let call = server.calls[random.below(server.calls.count)]
            if call.processed == nil { server.process(call) }
            server.deliver(call)
            log.append("settle \(Self.describe(call))")
            await settleTurns()
            if let broken = check(settled: false) { return "seed \(seed): \(broken)\nsteps: \(log.joined(separator: "; "))" }
        }
        await settleTurns()
        guard server.calls.isEmpty else { return "seed \(seed): never settled" }
        // Settled, but a read may have failed (offline): any count shown must be the server's;
        // loaded and shown only once reopened below.
        if let broken = check(settled: true) { return "seed \(seed) (settled): \(broken)\nsteps: \(log.joined(separator: "; "))" }
        // The network back, the Passport opened again: every read answers, and the list ends
        // loaded with the server's count.
        server.failsRead = { false }
        if server.sessionAccountID == nil {
            server.signIn("a")
            log.append("account a")
        }
        log.append("open (online)")
        Task { await model.refresh() }
        for _ in 0..<200 {
            await settleTurns()
            guard let call = server.calls.first else { break }
            server.process(call)
            server.deliver(call)
        }
        await settleTurns()
        if let broken = check(settled: true, strict: true) { return "seed \(seed) (reopened): \(broken)\nsteps: \(log.joined(separator: "; "))" }
        if model.value == nil {
            return "seed \(seed) (reopened): no count shown (\(model.phase), count \(String(describing: model.count)))\nsteps: \(log.joined(separator: "; "))"
        }
        return nil
    }

    static func short(_ id: UUID) -> String { String(id.uuidString.suffix(3)) }

    static func describe(_ call: Call) -> String {
        switch call.kind {
        case .read(let cursor): "read \(call.account ?? "none") \(cursor == nil ? "first" : "page")"
        case .remove(let id, let refused): "remove \(short(id))\(refused ? " refused" : "")"
        }
    }

    @Test func everyInterleavingKeepsTheListTrue() async {
        var failures: [String] = []
        for seed in UInt64(1)...1_000 {
            if let failure = await run(seed: seed, steps: 80) {
                failures.append(failure)
                if failures.count >= 3 { break }
            }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n\n"))")
    }
}
