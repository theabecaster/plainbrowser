import Foundation
@testable import PlainSQLite
import Synchronization
import Testing

/// Differential fuzzing (lane Z): the GRDB backend is the oracle, the step 2 backend the subject.
///
/// Each seed makes one sequence of operations over a Plain-like schema. The sequence runs on both
/// backends from identical starting files (or identical in-memory schemas), and everything
/// visible is compared: every result and error, the `afterNextTransaction` callbacks, what each
/// observation settled on, and the final contents (storage class and exact bytes of every value,
/// `sqlite_sequence`, the FTS5 integrity check). A mismatch is shrunk to a small sequence and
/// printed with its seed.
///
///     swift test --filter FuzzDifferentialTests                      # a few hundred sequences
///     PLAIN_FUZZ_SECONDS=600 swift test --filter FuzzDifferentialTests
///     PLAIN_FUZZ_SEED=1234 PLAIN_FUZZ_SEQUENCES=1 swift test --filter FuzzDifferentialTests
@Suite struct FuzzDifferentialTests {
    /// The starting files every file-database run copies: one in rollback-journal mode (a fresh
    /// install opens it and switches to WAL), one already in WAL mode and cleanly closed.
    struct Templates: Sendable {
        let folder: FuzzFolder
        let paths: [String]

        init() throws {
            folder = try FuzzFolder()
            paths = [folder.path("journal.sqlite"), folder.path("wal.sqlite")]
            for (index, path) in paths.enumerated() {
                let raw = try RawSQLite(path: path)
                if index == 1 { try raw.execute("PRAGMA journal_mode = WAL") }
                try raw.execute(FuzzSchema.all)
            }
        }
    }

    static func kind(for seed: UInt64) -> WriterKind { seed % 5 < 3 ? .pool : .memory }

    /// Runs `ops` on both backends. Nil when they agree and no invariant broke.
    static func mismatch(_ ops: [FuzzOp], seed: UInt64, templates: Templates) async -> String? {
        let kind = kind(for: seed)
        var paths: [BackendKind: String] = [:]
        let folder: FuzzFolder?
        if kind == .pool {
            guard let created = try? FuzzFolder() else { return "could not create a temporary folder" }
            folder = created
            for backend in BackendKind.allCases {
                let path = created.path("\(backend.rawValue).sqlite")
                do {
                    try FileManager.default.copyItem(atPath: templates.paths[Int(seed / 5 % 2)], toPath: path)
                } catch { return "could not copy the starting file: \(error)" }
                paths[backend] = path
            }
        } else {
            folder = nil
        }
        defer { withExtendedLifetime(folder) {} }

        let grdbPath = paths[.grdb], nativePath = paths[.native]
        let (grdb, native) = await fuzzDeadline(120, "seed \(seed) (\(kind)) did not finish: deadlock or lost continuation") {
            async let grdb = FuzzRunner.run(ops, kind: kind, backend: .grdb, path: grdbPath)
            async let native = FuzzRunner.run(ops, kind: kind, backend: .native, path: nativePath)
            return await (grdb, native)
        }

        var report: [String] = []
        if !native.violations.isEmpty { report.append("native broke invariants:\n  " + native.violations.joined(separator: "\n  ")) }
        if !grdb.violations.isEmpty { report.append("GRDB broke invariants (the oracle!):\n  " + grdb.violations.joined(separator: "\n  ")) }
        if grdb.transcript != native.transcript {
            let count = min(grdb.transcript.count, native.transcript.count)
            let first = (0..<count).first { grdb.transcript[$0] != native.transcript[$0] } ?? count
            // The operation the difference belongs to, for context.
            let start = (0...min(first, max(count - 1, 0))).last { grdb.transcript[$0].hasPrefix("op ") || $0 == 0 } ?? 0
            var lines = ["transcripts differ at line \(first):"]
            for index in start..<first { lines.append("    \(grdb.transcript[index])") }
            for offset in 0..<4 where first + offset < grdb.transcript.count { lines.append("  grdb:   \(grdb.transcript[first + offset])") }
            for offset in 0..<4 where first + offset < native.transcript.count { lines.append("  native: \(native.transcript[first + offset])") }
            report.append(lines.joined(separator: "\n"))
        }
        return report.isEmpty ? nil : report.joined(separator: "\n")
    }

    /// Removes operations, then statements, while the sequence still fails.
    static func shrink(_ ops: [FuzzOp], seed: UInt64, templates: Templates) async -> [FuzzOp] {
        var current = ops
        var trials = 0
        func stillFails(_ candidate: [FuzzOp]) async -> Bool {
            trials += 1
            return await mismatch(candidate, seed: seed, templates: templates) != nil
        }
        var progress = true
        while progress && trials < 600 {
            progress = false
            var chunk = max(current.count / 2, 1)
            while chunk >= 1 && trials < 600 {
                var index = 0
                while index < current.count && trials < 600 {
                    var candidate = current
                    candidate.removeSubrange(index..<min(index + chunk, current.count))
                    if await stillFails(candidate) {
                        current = candidate
                        progress = true
                    } else {
                        index += chunk
                    }
                }
                if chunk == 1 { break }
                chunk /= 2
            }
            for opIndex in current.indices {
                guard var statements = current[opIndex].statements else { continue }
                var index = 0
                while index < statements.count && statements.count > 1 && trials < 600 {
                    var fewer = statements
                    fewer.remove(at: index)
                    var candidate = current
                    candidate[opIndex] = current[opIndex].replacing(fewer)
                    if await stillFails(candidate) {
                        statements = fewer
                        current = candidate
                        progress = true
                    } else {
                        index += 1
                    }
                }
            }
        }
        return current
    }

    /// One seed: generate, compare, and on a mismatch shrink and describe it.
    static func check(seed: UInt64, templates: Templates) async -> String? {
        var generator = FuzzGenerator(seed: seed, kind: kind(for: seed))
        let ops = generator.sequence()
        if FuzzConfig.trace { FileHandle.standardError.write(Data("fuzz seed \(seed) (\(kind(for: seed)), \(ops.count) ops)\n".utf8)) }
        guard let first = await mismatch(ops, seed: seed, templates: templates) else { return nil }
        let minimal = await shrink(ops, seed: seed, templates: templates)
        let detail = await mismatch(minimal, seed: seed, templates: templates)
            ?? "the shrunk sequence did not fail again (timing-dependent); the first failure was:\n\(first)"
        return """
            FUZZ MISMATCH seed \(seed), \(kind(for: seed)) database, \(ops.count) operations shrunk to \(minimal.count)
            rerun: PLAIN_FUZZ_SEED=\(seed) PLAIN_FUZZ_SEQUENCES=1 swift test --filter FuzzDifferentialTests
            \(detail)
            minimal sequence:
            \(minimal.map(\.description).joined(separator: "\n"))
            """
    }

    @Test func sequencesMatchGRDB() async throws {
        let templates = try Templates()
        let failures = Mutex<[String]>([])
        let next = Atomic<UInt64>(FuzzConfig.firstSeed)
        let started = Date()
        let limit = FuzzConfig.firstSeed + UInt64(FuzzConfig.sequences)
        let deadline = FuzzConfig.seconds.map { started.addingTimeInterval(Double($0)) }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(8, ProcessInfo.processInfo.activeProcessorCount) {
                group.addTask {
                    while failures.withLock({ $0.count }) < 3 {
                        let seed = next.add(1, ordering: .relaxed).oldValue
                        if let deadline { if Date() > deadline { return } } else if seed >= limit { return }
                        if let failure = await Self.check(seed: seed, templates: templates) {
                            failures.withLock { $0.append(failure) }
                        }
                    }
                }
            }
        }

        let ran = next.load(ordering: .relaxed) - FuzzConfig.firstSeed
        let summary = "fuzz: \(min(ran, deadline == nil ? UInt64(FuzzConfig.sequences) : ran)) sequences from seed \(FuzzConfig.firstSeed) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s"
        FileHandle.standardError.write(Data((summary + "\n").utf8))
        for failure in failures.withLock({ $0 }) {
            FileHandle.standardError.write(Data((failure + "\n\n").utf8))
            Issue.record(Comment(rawValue: failure))
        }
    }
}

extension FuzzOp {
    var statements: [FuzzStatement]? {
        switch self {
        case .write(let statements), .writeWithoutTransaction(let statements), .read(let statements),
             .bootstrapWrite(let statements), .bootstrapRead(let statements):
            statements
        default: nil
        }
    }

    func replacing(_ statements: [FuzzStatement]) -> FuzzOp {
        switch self {
        case .write: .write(statements)
        case .writeWithoutTransaction: .writeWithoutTransaction(statements)
        case .read: .read(statements)
        case .bootstrapWrite: .bootstrapWrite(statements)
        case .bootstrapRead: .bootstrapRead(statements)
        default: self
        }
    }
}
