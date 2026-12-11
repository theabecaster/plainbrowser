import Foundation
@testable import MessagesCore
import Testing

/// The shared fixtures (docs/messages-fixtures), read from the repo so Swift, Go and later Android
/// test against the same files.
enum Fixtures {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/messages-fixtures")

    static func data(_ name: String) throws -> Data { try Data(contentsOf: directory.appendingPathComponent(name)) }
    static func json(_ name: String) throws -> JSONValue { try StrictJSON.parse(try data(name)) }
    static let vectors: JSONValue = try! json("protocol-vectors.json")
}

extension JSONValue {
    /// A member path, for vectors: `v["device_list", "v1", "dl"]`.
    subscript(_ path: String...) -> JSONValue {
        var v = self
        for name in path {
            guard let next = v.member(name) else { fatalError("no member \(name)") }
            v = next
        }
        return v
    }

    var str: String {
        guard case .string(let s) = self else { fatalError("not a string") }
        return s
    }

    var num: UInt64 {
        guard case .int(let v) = self else { fatalError("not an integer") }
        return v
    }

    var hex: Data { Hex.decode(str)! }
    var id: ID16 { ID16(hex)! }
    var uuid: ID16 { ID16(uuidString: str)! }
    var b32: Bytes32 { Bytes32(hex)! }
    var b64: Data { Base64URL.decode(str)! }
}

func id(_ n: UInt8) -> ID16 { ID16(Data(repeating: n, count: 16))! }

/// A small deterministic generator, so a failing property test names its seed.
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
        return z ^ z >> 31
    }
}

import CryptoKit

/// Seals arbitrary bytes the way an envelope is sealed, for plaintexts `Envelope.seal` refuses to make.
enum CryptoKitSeal {
    static func seal(_ plaintext: Data, to prekey: PrekeyPrivate, account: ID16, device: ID16) throws -> SealedEnvelope {
        var sender = try HPKE.Sender(
            recipientKey: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: prekey.publicKey.raw),
            ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: Envelope.info(recipientAccount: account, recipientDevice: device, prekeyID: prekey.prekeyID)
        )
        let ct = try sender.seal(plaintext)
        return SealedEnvelope(enc: Bytes32(sender.encapsulatedKey)!, ct: ct)
    }
}
