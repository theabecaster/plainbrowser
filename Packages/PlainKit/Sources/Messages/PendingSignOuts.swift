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

    /// Reads the pending sign-out ids from `signouts.json`. Returns empty ONLY when the file is
    /// confirmed absent; throws on I/O errors or decode/malformed-JSON errors so unreadable or
    /// corrupt files are never treated as absent or empty.
    static func readChecked(in directory: URL) throws -> [ID16] {
        let url = directory.appending(path: fileName)
        return try FileRead.read(at: url) { data -> [ID16] in
            let names = try JSONDecoder().decode([String].self, from: data)
            return try names.map { name in
                guard let id = Hex.decode(name).flatMap(ID16.init) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return id
            }
        }.valueOrAbsent() ?? []
    }

    static func write(_ ids: [ID16], in directory: URL) throws {
        let url = directory.appending(path: fileName)
        if ids.isEmpty {
            try FileRead.removeIfPresent(at: url)
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(ids.map(\.hex)).write(to: url, options: [.atomic])
    }
}
