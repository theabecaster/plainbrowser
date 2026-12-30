import Foundation
import MessagesCore

/// The sign-outs the server has not confirmed yet. Each token is a Keychain item,
/// `.signOutToken(id)`, whose id is the start of the token's hash; `signouts.json` in Messages'
/// folder lists the ids only, never the tokens.
///
/// The engine keeps one at Sign Out, before it erases anything, and retries each at every start
/// until the server confirms. A fresh install adds the session a deleted install left
/// (`FreshInstallSecrets`).
nonisolated enum PendingSignOuts {
    static let fileName = "signouts.json"

    /// What `signouts.json` holds. `.absent` only when the file is confirmed missing; `.malformed`
    /// when it was read but did not decode; `.unreadable` for an I/O or permission failure.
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

    /// The pending sign-out ids. A missing file returns `[]`. An unreadable one throws and is left
    /// untouched. A malformed one is rebuilt from the Keychain's `.signOutToken` items when
    /// `secrets` is given (throwing if that read fails), else throws the decode error.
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

    /// Each item must hold a 32-byte token whose derived id matches its listed id; anything else
    /// throws, so the malformed file stays for a retry.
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
