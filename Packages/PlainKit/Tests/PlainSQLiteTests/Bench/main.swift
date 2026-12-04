// `swift run -c release PlainSQLiteBench [rounds]`: every benchmark, both backends, alternating
// order per round, a fresh database folder per sample. Prints medians and spreads.
// `PlainSQLiteBench memory <GRDB|PlainSQLite>` runs the memory workload once in this process
// (the driver starts one process per sample, so the backends never share a heap).

import Foundation

let backends: [any BenchBackend] = [GRDBBench(), NativeBench()]

func freshDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "PlainSQLiteBench-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

func withDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
    let directory = try freshDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(directory)
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return .nan }
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

func format(_ value: Double) -> String { String(format: value < 10 ? "%.3f" : "%.2f", value) }

struct ResultRow {
    var metric: String
    var unit: String
    var values: [String: [Double]] = [:]
}

func runTimings(rounds: Int) async throws {
    typealias Scalar = @Sendable (any BenchBackend, URL) async throws -> Double
    typealias Latency = @Sendable (any BenchBackend, URL) async throws -> [Double]
    let scalars: [(String, Scalar)] = [
        ("cursor decode, 10k rows", { try await $0.cursorDecode($1) }),
        ("record fetchAll, 10k", { try await $0.recordFetchAll($1) }),
        ("20k cached inserts, 1 tx", { try await $0.cachedInserts($1) }),
        ("20k cached updates, 1 tx", { try await $0.cachedUpdates($1) }),
        ("1k-statement write tx", { try await $0.thousandStatementWrite($1) }),
        ("20k lookups by id, 1 read", { try await $0.lookups($1) }),
        ("8 concurrent readers x 250 reads", { try await $0.contention($1) }),
        ("open + migrate (12 migrations)", { try await $0.openAndMigrate($1) }),
    ]
    let latencies: [(String, Latency)] = [
        ("awaited trivial read", { try await $0.readLatencies($1) }),
        ("observation delivery", { try await $0.observationLatencies($1) }),
    ]
    var rows: [ResultRow] = []
    for (name, body) in scalars {
        var row = ResultRow(metric: name, unit: "ms")
        for round in 0..<rounds {
            let order = round % 2 == 0 ? backends : backends.reversed()
            for backend in order {
                let value = try await withDirectory { try await body(backend, $0) }
                row.values[backend.name, default: []].append(value)
            }
        }
        rows.append(row)
        print("done: \(name)")
    }
    for (name, body) in latencies {
        var p50 = ResultRow(metric: "\(name) p50", unit: "µs")
        var p95 = ResultRow(metric: "\(name) p95", unit: "µs")
        for round in 0..<rounds {
            let order = round % 2 == 0 ? backends : backends.reversed()
            for backend in order {
                let samples = try await withDirectory { try await body(backend, $0) }
                p50.values[backend.name, default: []].append(percentile(samples, 0.5))
                p95.values[backend.name, default: []].append(percentile(samples, 0.95))
            }
        }
        rows += [p50, p95]
        print("done: \(name)")
    }
    print("\n| metric | unit | GRDB median [min-max] | PlainSQLite median [min-max] | ratio |")
    print("|---|---|---|---|---|")
    for row in rows {
        let grdb = row.values["GRDB"]!, native = row.values["PlainSQLite"]!
        let g = percentile(grdb, 0.5), n = percentile(native, 0.5)
        print("| \(row.metric) | \(row.unit) | \(format(g)) [\(format(grdb.min()!))-\(format(grdb.max()!))] | \(format(n)) [\(format(native.min()!))-\(format(native.max()!))] | \(String(format: "%.2f", n / g)) |")
    }
}

func runMemory(samples: Int) throws {
    var results: [String: [Double]] = [:]
    for sample in 0..<samples {
        let order = sample % 2 == 0 ? backends : backends.reversed()
        for backend in order {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["memory", backend.name]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            if let value = Double(output.trimmingCharacters(in: .whitespacesAndNewlines)) {
                results[backend.name, default: []].append(value)
            }
        }
    }
    let grdb = results["GRDB"] ?? [], native = results["PlainSQLite"] ?? []
    print("| footprint growth after mixed workload | MB | \(format(percentile(grdb, 0.5))) [\(format(grdb.min() ?? .nan))-\(format(grdb.max() ?? .nan))] | \(format(percentile(native, 0.5))) [\(format(native.min() ?? .nan))-\(format(native.max() ?? .nan))] | \(String(format: "%.2f", percentile(native, 0.5) / percentile(grdb, 0.5))) |")
}

let arguments = CommandLine.arguments
if arguments.count >= 3, arguments[1] == "profile" {
    // `profile <GRDB|PlainSQLite>`: repeats the cursor and record benchmarks, for `sample`.
    let backend = backends.first { $0.name == arguments[2] }!
    try await withDirectory { try await backend.profileReads($0) }
} else if arguments.count >= 3, arguments[1] == "memory" {
    let backend = backends.first { $0.name == arguments[2] }!
    let growth = try await withDirectory { try await backend.mixedWorkloadMemory($0) }
    print(growth)
    if ProcessInfo.processInfo.environment["BENCH_HOLD"] != nil { // for `heap <pid>`
        fflush(stdout)
        try await Task.sleep(for: .seconds(4))
    }
} else {
    let rounds = arguments.count >= 2 ? Int(arguments[1]) ?? 7 : 7
    try await runTimings(rounds: rounds)
    try runMemory(samples: rounds)
}
