import CryptoKit
import Foundation

/// The account's own profile as sealed for the server (protocol §9A): the name and photo under a
/// key only the account key derives, so the server keeps it for the account's devices and never
/// reads it.
public enum ProfileSeal {
    public static let version: UInt8 = 1
    public static let format: UInt8 = 1
    public static let maxBlobBytes = MessagesRules.profileBlobMaxBytes
    /// version, key_id, nonce, tag.
    public static let minBlobBytes = 1 + 16 + 12 + 16
    static let padding = MessagesRules.profilePadding
    static let maxNameScalars = 64
    /// The largest photo a profile carries: with the JSON and the padding it stays under
    /// `maxBlobBytes`. The app's photos (320 pixels, JPEG) are a small part of it.
    public static let maxPhotoBytes = 150_000

    public struct Profile: Equatable, Sendable {
        public var name: String
        public var photo: Data?
        public var updatedAt: UInt64

        public init(name: String, photo: Data?, updatedAt: UInt64) {
            self.name = name
            self.photo = photo
            self.updatedAt = updatedAt
        }
    }

    public enum Opened: Equatable, Sendable {
        case profile(Profile)
        /// Sealed under a key this device does not hold (the account key was replaced, §6).
        case otherKey
        /// Written by a newer Plain: left alone.
        case newerVersion
        /// Fails to open or to parse.
        case unreadable
    }

    public enum SealError: Error, Equatable, Sendable {
        /// The photo makes the blob larger than the server keeps.
        case tooLarge
    }

    /// `key_id`: the first 16 bytes of `SHA-256(label("plain.profilekeyid.v1") || account_key)`.
    public static func keyID(accountKey: Bytes32) -> Data {
        var w = ByteWriter(capacity: 64)
        w.label("plain.profilekeyid.v1")
        w.b32(accountKey)
        return Crypto.sha256(w.data).raw.prefix(16)
    }

    /// HKDF-SHA256 over the account key's seed, salt the account id, info its own label.
    static func key(_ accountKey: AccountKey, account: ID16) -> SymmetricKey {
        var info = ByteWriter(capacity: 32)
        info.label("plain.profilekey.v1")
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: accountKey.signing.seed), salt: account.bytes, info: info.data, outputByteCount: 32
        )
    }

    static func aad(account: ID16, keyID: Data) -> Data {
        var w = ByteWriter(capacity: 64)
        w.label("plain.profile.v1")
        w.id(account)
        w.bytes(keyID)
        w.u8(version)
        return w.data
    }

    /// The plaintext: format, the JSON, the photo, zero padding to a multiple of 1,024.
    static func plaintext(_ profile: Profile) -> Data {
        let name = String(String.UnicodeScalarView(MessageText.sanitized(profile.name.precomposedStringWithCanonicalMapping).unicodeScalars.prefix(maxNameScalars)))
        let json = (try? JSONSerialization.data(
            withJSONObject: ["name": name, "updated_at": profile.updatedAt] as [String: Any], options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data("{}".utf8)
        let photo = profile.photo ?? Data()
        var w = ByteWriter(capacity: 16 + json.count + photo.count)
        w.u8(format)
        w.u32(UInt32(json.count))
        w.bytes(json)
        w.u32(UInt32(photo.count))
        w.bytes(photo)
        var data = w.data
        let padded = (data.count + padding - 1) / padding * padding
        data.append(Data(count: padded - data.count))
        return data
    }

    public static func seal(_ profile: Profile, accountKey: AccountKey, account: ID16) throws -> Data {
        let plain = plaintext(profile)
        guard minBlobBytes + plain.count <= maxBlobBytes else { throw SealError.tooLarge }
        let id = keyID(accountKey: accountKey.publicKey)
        // A fresh random nonce from CryptoKit for every seal.
        let box = try ChaChaPoly.seal(plain, using: key(accountKey, account: account), authenticating: aad(account: account, keyID: id))
        var w = ByteWriter(capacity: minBlobBytes + plain.count)
        w.u8(version)
        w.bytes(id)
        w.bytes(box.combined)
        return w.data
    }

    public static func open(_ blob: Data, accountKey: AccountKey, account: ID16) -> Opened {
        var r = ByteReader(blob)
        guard let v = try? r.u8() else { return .unreadable }
        guard v == version else { return v > version ? .newerVersion : .unreadable }
        guard blob.count >= minBlobBytes, blob.count <= maxBlobBytes, let id = try? r.bytes(16) else { return .unreadable }
        guard id == keyID(accountKey: accountKey.publicKey) else { return .otherKey }
        guard let combined = try? r.bytes(r.remaining), let box = try? ChaChaPoly.SealedBox(combined: combined),
              let plain = try? ChaChaPoly.open(box, using: key(accountKey, account: account), authenticating: aad(account: account, keyID: id))
        else { return .unreadable }
        return parse(plain).map(Opened.profile) ?? .unreadable
    }

    static func parse(_ plain: Data) -> Profile? {
        var r = ByteReader(plain)
        guard (try? r.u8()) == format, let n = try? r.u32(), let json = try? r.bytes(Int(n)),
              let m = try? r.u32(), let photo = try? r.bytes(Int(m)), let rest = try? r.bytes(r.remaining),
              rest.allSatisfy({ $0 == 0 }), plain.count % padding == 0,
              let value = try? StrictJSON.parse(json), !value.hasOtherNumber,
              case .string(let raw)? = value.member("name"), case .int(let at)? = value.member("updated_at")
        else { return nil }
        let name = MessageText.sanitized(raw.precomposedStringWithCanonicalMapping)
        guard name.unicodeScalars.count <= maxNameScalars else { return nil }
        return Profile(name: name, photo: photo.isEmpty ? nil : photo, updatedAt: at)
    }
}
