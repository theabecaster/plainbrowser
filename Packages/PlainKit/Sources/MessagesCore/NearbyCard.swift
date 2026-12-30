import CryptoKit
import Foundation

/// People Nearby's token and card (wire §8A).
///
/// A phone on the nearby view broadcasts a random token over Wi-Fi (Bonjour), never a handle or an
/// account id. The token gives the id the server knows it by and the key of the card, so only a
/// phone that heard the token can ask for the card and open it.
public enum NearbyCard {
    public static let tokenBytes = 16
    /// The Bonjour service's instance name (at most 63 bytes): base64url without padding.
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
        /// server hands over. Nil before keys exist.
        public var k: String?

        public init(name: String, handle: String, k: String?) {
            self.name = name
            self.handle = handle
            self.k = k
        }
    }

    public static func makeToken() -> Data { Crypto.random32().prefix(tokenBytes) }

    public static func broadcast(_ token: Data) -> String { Base64URL.encode(token) }

    /// Nil for another app's name or a cut one.
    public static func token(fromBroadcast name: String) -> Data? {
        guard name.utf8.count == tokenCharacters, let token = Base64URL.decode(name), token.count == tokenBytes,
              Base64URL.encode(token) == name
        else { return nil }
        return token
    }

    public static func id(_ token: Data) -> Data {
        Data(SHA256.hash(data: Data("plain.nearby.id.v1\u{0}".utf8) + token))
    }

    /// An Add's `met` number, so the phone that published `id` shows the add live. Only that phone
    /// and one the server named the id to can make it.
    public static func meetCode(_ id: Data) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data("plain.nearby.met.v1\u{0}".utf8) + id)).prefix(tokenBytes))
    }

    /// A hash of the phone's subnet, for `around`: it keeps two homes behind one carrier's shared
    /// public address from matching.
    public static func lanKey(_ subnet: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data("plain.nearby.lan.v1\u{0}".utf8) + Data(subnet.utf8))).prefix(tokenBytes))
    }

    static func key(_ token: Data) -> SymmetricKey {
        SymmetricKey(data: Data(SHA256.hash(data: Data("plain.nearby.card.v1\u{0}".utf8) + token)))
    }

    /// ChaCha20-Poly1305 under the token's key, the id as associated data. The name is cut to
    /// `maxNameScalars`.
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

    /// Nil when it was not sealed under that token or is not a card.
    public static func open(_ sealed: Data, token: Data) -> Contents? {
        guard sealed.count <= maxSealedBytes,
              let box = try? ChaChaPoly.SealedBox(combined: sealed),
              let plain = try? ChaChaPoly.open(box, using: key(token), authenticating: id(token)),
              var contents = try? JSONDecoder().decode(Contents.self, from: plain)
        else { return nil }
        // Another phone wrote it.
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
