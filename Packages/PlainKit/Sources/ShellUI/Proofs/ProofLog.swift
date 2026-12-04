#if canImport(UIKit) && DEBUG
import BrowserCore
import Foundation
import Network
import os

/// Where the Messages phase 0 proofs keep their results and state (docs/research/messages-proofs.md):
/// the isolated run's folder (`TestIsolation`, `-PlainTestStore` on the device), never the
/// owner's. Every read and write runs here, off the main thread.
actor ProofLog {
    /// `<container>/tmp/PlainUITestStore/PlainProofs` on the device under `-PlainTestStore`.
    nonisolated let folder: URL?

    init() {
        folder = TestIsolation.folder("PlainProofs")
    }

    /// Writes `value` as pretty JSON to `<name>.json`; returns the file's name.
    @discardableResult
    func write(_ value: some Encodable & Sendable, as name: String) -> String? {
        guard let folder else { return nil }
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
    func read<T: Decodable & Sendable>(_ type: T.Type, from name: String) -> T? {
        guard let folder, let data = try? Data(contentsOf: folder.appending(path: "\(name).json")) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    /// Appends a line to `<name>.csv`, creating it with `header` first.
    func append(line: String, to name: String, header: String) {
        guard let folder else { return }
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

    func remove(_ name: String) {
        guard let folder else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: name))
    }

    func exists(_ name: String) -> Bool {
        guard let folder else { return false }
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
