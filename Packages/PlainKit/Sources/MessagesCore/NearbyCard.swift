import CryptoKit
import Foundation

/// People Nearby's token and card (docs/research/nearby.md, wire §8A).
///
/// A phone on the Passport's nearby view broadcasts a random 16-byte token over Wi-Fi (Bonjour), never
/// a handle or an account id. From the token come two values: the id the server knows it by
/// (SHA-256 under a domain prefix) and the key of the card (another SHA-256), which holds the
/// shown name, the handle and the account key's fingerprint. The server keeps the id and the
/// sealed card; only a phone that heard the token can ask for it and open the card.
public enum NearbyCard {
    public static let tokenBytes = 16
    /// The broadcast form: base64url without padding, 22 characters: the Bonjour service's
    /// instance name (at most 63 bytes).
    public static let tokenCharacters = 22
    /// The card's longest name, in Unicode scalars, as the profile's.
    public static let maxNameScalars = 64
    /// The server's limit on a sealed card (wire §8A).
    public static let maxSealedBytes = 512

    public struct Contents: Equatable, Sendable, Codable {
        public var name: String
        /// Lowercase, without `@`.
        public var handle: String
        /// `k`: the account key's fingerprint (protocol §13), so an Add can check the key the
        /// server hands over against the one this person's own phone sent. Nil before keys exist.
        public var k: String?

        public init(name: String, handle: String, k: String?) {
            self.name = name
            self.handle = handle
            self.k = k
        }
    }

    /// A fresh token, from the system's random generator.
    public static func makeToken() -> Data { Crypto.random32().prefix(tokenBytes) }

    public static func broadcast(_ token: Data) -> String { Base64URL.encode(token) }

    /// The token a heard broadcast carries; nil for anything else (another app's name, a cut one).
    public static func token(fromBroadcast name: String) -> Data? {
        guard name.utf8.count == tokenCharacters, let token = Base64URL.decode(name), token.count == tokenBytes,
              Base64URL.encode(token) == name
        else { return nil }
        return token
    }

    /// The id the server knows the token by.
    public static func id(_ token: Data) -> Data {
        Data(SHA256.hash(data: Data("plain.nearby.id.v1\u{0}".utf8) + token))
    }

    /// What an Add from People Nearby carries as `met`'s `n` (22 characters, like a code's
    /// number), so the phone that published `id` shows the add live. Both sides can make it: the
    /// phone that published the id, and a phone the server named the id to.
    public static func meetCode(_ id: Data) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data("plain.nearby.met.v1\u{0}".utf8) + id)).prefix(tokenBytes))
    }

    /// What the phone tells the server of its local network for `around`: a hash of its subnet
    /// ("192.168.1.0/24", or an IPv6 /64), 22 characters. With the public address, two homes
    /// behind one carrier's shared address don't match unless their subnets do too.
    public static func lanKey(_ subnet: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data("plain.nearby.lan.v1\u{0}".utf8) + Data(subnet.utf8))).prefix(tokenBytes))
    }

    static func key(_ token: Data) -> SymmetricKey {
        SymmetricKey(data: Data(SHA256.hash(data: Data("plain.nearby.card.v1\u{0}".utf8) + token)))
    }

    /// The card, sealed with ChaCha20-Poly1305 under the token's key, the id as associated data.
    /// The name is cut to `maxNameScalars`.
    public static func seal(_ contents: Contents, token: Data) throws -> Data {
        var contents = contents
        contents.name = String(String.UnicodeScalarView(contents.name.unicodeScalars.prefix(maxNameScalars)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let plain = try encoder.encode(contents)
        let sealed = try ChaChaPoly.seal(plain, using: key(token), authenticating: id(token)).combined
        guard sealed.count <= maxSealedBytes else { throw CardError.tooLarge }
        return sealed
    }

    /// The card a heard token opens; nil when it was not sealed under that token or is not a card.
    public static func open(_ sealed: Data, token: Data) -> Contents? {
        guard sealed.count <= maxSealedBytes,
              let box = try? ChaChaPoly.SealedBox(combined: sealed),
              let plain = try? ChaChaPoly.open(box, using: key(token), authenticating: id(token)),
              var contents = try? JSONDecoder().decode(Contents.self, from: plain)
        else { return nil }
        // Another phone wrote it: no controls or direction marks, at most the profile's length.
        let shown = contents.name.unicodeScalars
            .filter { ![.control, .format].contains($0.properties.generalCategory) }
            .prefix(maxNameScalars)
        contents.name = String(String.UnicodeScalarView(shown)).trimmingCharacters(in: .whitespacesAndNewlines)
        contents.handle = contents.handle.lowercased()
        guard !contents.handle.isEmpty else { return nil }
        return contents
    }

    public enum CardError: Error { case tooLarge }
}
