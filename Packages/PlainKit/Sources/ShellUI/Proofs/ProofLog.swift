#if canImport(UIKit) && DEBUG
import BrowserCore
import Foundation
import Network
import os

/// Where the Messages phase 0 proofs keep their results and state (docs/research/messages-proofs.md):
/// the isolated run's folder (`TestIsolation`, `-PlainTestStore` on the device), never the
/// owner's. Every read and write runs here, off the main thread.
actor ProofLog {
    /// `-PlainProofsRun <id>` (the unattended run, `scripts/proofs-duo.sh run-all`): results go to
    /// a folder of that run's own, beside the test store, so a driver's `-PlainResetStore` between
    /// proofs empties the proofs' state but never the results already written.
    static let runArgument = "-PlainProofsRun"

    enum Place: Sendable {
        /// Results: JSON and CSV the lead pulls.
        case results
        /// State that a reset must empty: the zoom's openers, the memory run's marker.
        case state
    }

    /// `<container>/tmp/PlainUITestStore/PlainProofs` on the device under `-PlainTestStore`.
    nonisolated let folder: URL?
    /// `<container>/tmp/PlainProofResults/<run>` with `-PlainProofsRun`, else `folder`.
    nonisolated let results: URL?

    init() {
        folder = TestIsolation.folder("PlainProofs")
        if let run = Self.runID, folder != nil {
            let all = FileManager.default.temporaryDirectory.appending(path: "PlainProofResults", directoryHint: .isDirectory)
            results = all.appending(path: run, directoryHint: .isDirectory)
        } else {
            results = folder
        }
    }

    /// The unattended run's id: letters, digits and dashes only (it names a folder).
    nonisolated static var runID: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: runArgument), index + 1 < arguments.count else { return nil }
        let run = arguments[index + 1]
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        guard !run.isEmpty, run.count <= 64, run.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return run
    }

    /// Unattended runs kept besides this one: a run whose pull failed can still be pulled
    /// (`scripts/proofs-duo.sh pull-run <id>`) after the next run started.
    static let keptRuns = 3

    /// Older unattended runs' folders go, all but the newest `keptRuns` (ids sort by time).
    func removeOtherRuns() {
        guard let results, results != folder else { return }
        let all = results.deletingLastPathComponent()
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: all.path)) ?? [])
            .filter { $0 != results.lastPathComponent }
            .sorted()
        for name in names.dropLast(Self.keptRuns) {
            try? FileManager.default.removeItem(at: all.appending(path: name))
        }
    }

    private func place(_ place: Place) -> URL? {
        place == .results ? results : folder
    }

    /// Writes `value` as pretty JSON to `<name>.json`; returns the file's name.
    @discardableResult
    func write(_ value: some Encodable & Sendable, as name: String, in where: Place = .results) -> String? {
        guard let folder = place(`where`) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "\(name).json")
            try encoder.encode(value).write(to: file, options: .atomic)
            return file.lastPathComponent
        } catch {
            Logger.proofs.error("proof write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Reads `<name>.json`, or nil.
    func read<T: Decodable & Sendable>(_ type: T.Type, from name: String, in where: Place = .results) -> T? {
        guard let folder = place(`where`), let data = try? Data(contentsOf: folder.appending(path: "\(name).json")) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    /// Appends a line to `<name>.csv`, creating it with `header` first.
    func append(line: String, to name: String, header: String) {
        guard let folder = results else { return }
        let file = folder.appending(path: "\(name).csv")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) {
                try Data((header + "\n").utf8).write(to: file)
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line + "\n").utf8))
        } catch {
            Logger.proofs.error("proof append failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func remove(_ name: String, in where: Place = .results) {
        guard let folder = place(`where`) else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: name))
    }

    func exists(_ name: String, in where: Place = .results) -> Bool {
        guard let folder = place(`where`) else { return false }
        return FileManager.default.fileExists(atPath: folder.appending(path: name).path)
    }

    /// A file name stamp, sortable.
    nonisolated static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}

/// Where a run happened: the network and region, written with every result (§14 asks for two
/// regions and LTE).
nonisolated struct ProofContext: Codable, Sendable {
    var network: String
    var region: String
    var note: String
    var system: String
    var date: Date
    /// How the proofs measure, bumped when a measure changes meaning, so the summary never
    /// scores an older result by today's rules. 2: playing needs sound, the memory proof counts
    /// live seconds, a back zoom records its card's shift.
    var harness = ProofContext.harnessVersion

    static let harnessVersion = 2
}

/// Watches the network path for the results' `network` field, off the main thread.
nonisolated final class ProofNetwork: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var current = "unknown"

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let name: String
            if path.status != .satisfied {
                name = "offline"
            } else if path.usesInterfaceType(.cellular) {
                name = "cellular"
            } else if path.usesInterfaceType(.wifi) {
                name = "wifi"
            } else if path.usesInterfaceType(.wiredEthernet) {
                name = "wired"
            } else {
                name = "other"
            }
            self?.set(name)
        }
        monitor.start(queue: DispatchQueue(label: "plain.proofs.network", qos: .utility))
    }

    deinit { monitor.cancel() }

    var name: String { lock.withLock { current } }

    private func set(_ name: String) {
        lock.withLock { current = name }
    }
}

extension Logger {
    nonisolated static let proofs = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "proofs")
}
#endif
