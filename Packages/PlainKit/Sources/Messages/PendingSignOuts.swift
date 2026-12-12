import Foundation
import MessagesCore

/// The sign-outs the server has not confirmed yet (review M15). Each token is a Keychain item,
/// `.signOutToken(id)`, whose id is the start of the token's hash; the ids are listed in
/// `signouts.json` in Messages' folder, beside the session file. Ids only, never the tokens.
///
/// The engine keeps one at Sign Out, before it erases anything, and retries each at every start
/// until the server confirms. A fresh install keeps the session a deleted install left, so the
/// old device entry signs out instead of staying as a ghost (review, account minors).
nonisolated enum PendingSignOuts {
    static let fileName = "signouts.json"

    /// The id of a 32-byte token: its hash's first 16 bytes.
    static func id(of raw: Data) -> ID16? {
        guard raw.count == 32 else { return nil }
        return ID16(Crypto.sha256(raw).raw.prefix(16))
    }

    /// Reads the pending sign-out ids from `signouts.json`. Returns empty when the file does not
    /// exist or does not decode (malformed JSON is reconciled from durable `.signOutToken`
    /// items); throws on I/O errors so unreadable files are never treated as absent.
    static func readChecked(in directory: URL) throws -> [ID16] {
        let url = directory.appending(path: fileName)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        guard let names = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return names.compactMap { Hex.decode($0).flatMap(ID16.init) }
    }

    static func read(in directory: URL) -> [ID16] {
        (try? readChecked(in: directory)) ?? []
    }

    static func write(_ ids: [ID16], in directory: URL) throws {
        let url = directory.appending(path: fileName)
        if ids.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(ids.map(\.hex)).write(to: url, options: [.atomic])
    }
}
