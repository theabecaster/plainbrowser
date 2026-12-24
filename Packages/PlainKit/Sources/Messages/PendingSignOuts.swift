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

    /// Outcome of reading `signouts.json` before any malformed-file rebuild:
    /// - `.present`: file existed and decoded cleanly.
    /// - `.absent`: file confirmed absent (`ENOENT` / `NSFileReadNoSuchFileError`).
    /// - `.malformed`: file was read, but its bytes did not decode as a pending sign-out list.
    /// - `.unreadable`: I/O or permission failure reading an existing file.
    enum ReadResult: Sendable {
        case present([ID16])
        case absent
        case malformed(any Error)
        case unreadable(any Error)
    }

    /// The id of a 32-byte token: its hash's first 16 bytes.
    static func id(of raw: Data) -> ID16? {
        guard raw.count == 32 else { return nil }
        return ID16(Crypto.sha256(raw).raw.prefix(16))
    }

    /// Splits `signouts.json` reads into confirmed absence, valid decode, malformed bytes, and
    /// I/O-unreadable failure.
    static func readResult(in directory: URL) -> ReadResult {
        let url = directory.appending(path: fileName)
        switch FileRead.bytes(at: url) {
        case .absent:
            return .absent
        case .unreadable(let error):
            return .unreadable(error)
        case .present(let data):
            do {
                let names = try JSONDecoder().decode([String].self, from: data)
                let ids = try names.map { name -> ID16 in
                    guard let id = Hex.decode(name).flatMap(ID16.init) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    return id
                }
                return .present(ids)
            } catch {
                return .malformed(error)
            }
        }
    }

    /// Reads the pending sign-out ids from `signouts.json`.
    /// - Confirmed absent returns `[]`.
    /// - I/O failure reading an existing file is UNREADABLE: throws and leaves the file untouched.
    /// - Malformed content (file read, decode failed): when `secrets` is provided, treats the list
    ///   content as lost, rebuilds it from durable Keychain `.signOutToken` items via the Keychain
    ///   three-way primitive (staying unreadable and throwing if that Keychain read fails),
    ///   rewrites valid JSON, and returns the rebuilt list (review round 31). Without `secrets`,
    ///   throws the decode error.
    static func readChecked(
        in directory: URL,
        secrets: (any SecretStore)? = nil,
        rewrite: (([ID16]) throws -> Void)? = nil
    ) throws -> [ID16] {
        switch readResult(in: directory) {
        case .absent:
            return []
        case .present(let ids):
            return ids
        case .unreadable(let error):
            throw error
        case .malformed(let error):
            guard let secrets else { throw error }
            let rebuilt = try rebuildFromKeychain(secrets)
            if let rewrite {
                try rewrite(rebuilt)
            } else {
                try write(rebuilt, in: directory)
            }
            return rebuilt
        }
    }

    /// Rebuilds the pending sign-out id list from durable Keychain `.signOutToken` items using
    /// the Keychain three-way read primitive. Requires valid 32-byte token bytes whose derived id
    /// matches each listed item id; anything else (unreadable, missing, wrong length, or
    /// mismatched id) throws so the malformed file stays untouched for retry.
    static func rebuildFromKeychain(_ secrets: any SecretStore) throws -> [ID16] {
        let listed = try secrets.readSignOutTokenIDsThreeWay().valueOrAbsent() ?? []
        var rebuilt: [ID16] = []
        for id in listed {
            guard let raw = try secrets.readThreeWay(.signOutToken(id)).valueOrAbsent(),
                  raw.count == 32,
                  PendingSignOuts.id(of: raw) == id
            else {
                throw SecretStoreError.badLength
            }
            if !rebuilt.contains(id) {
                rebuilt.append(id)
            }
        }
        return rebuilt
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
