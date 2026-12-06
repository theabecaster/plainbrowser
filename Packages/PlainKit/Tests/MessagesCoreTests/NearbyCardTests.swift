import Foundation
@testable import MessagesCore
import Testing

/// People Nearby's token and card (docs/research/nearby.md, wire §8A).
@Suite struct NearbyCardTests {
    let card = NearbyCard.Contents(name: "Ana Ruiz", handle: "ana", k: "AAAAAAAAAAAAAAAAAAAAAA")

    @Test func theBroadcastIsTheTokenAndNothingElse() {
        let token = NearbyCard.makeToken()
        #expect(token.count == 16)
        let name = NearbyCard.broadcast(token)
        #expect(name.utf8.count == NearbyCard.tokenCharacters)
        #expect(NearbyCard.token(fromBroadcast: name) == token)
        // Two tokens are never the same, and neither names the account.
        #expect(NearbyCard.makeToken() != token)
    }

    @Test func otherNamesAreNotTokens() {
        for name in ["", "Ana's iPhone", String(repeating: "A", count: 21), String(repeating: "A", count: 23), "AAAAAAAAAAAAAAAAAAAAA+", "AAAAAAAAAAAAAAAAAAAAAB"] {
            #expect(NearbyCard.token(fromBroadcast: name) == nil, "\(name)")
        }
    }

    @Test func theIDIsADomainSeparatedHash() {
        let token = Data(repeating: 7, count: 16)
        let id = NearbyCard.id(token)
        #expect(id.count == 32)
        #expect(id != Crypto.sha256(token).raw)
        #expect(NearbyCard.id(token) == id)
        #expect(NearbyCard.id(Data(repeating: 8, count: 16)) != id)
    }

    @Test func onlyTheTokenOpensTheCard() throws {
        let token = NearbyCard.makeToken()
        let sealed = try NearbyCard.seal(card, token: token)
        #expect(sealed.count <= NearbyCard.maxSealedBytes)
        #expect(sealed.range(of: Data("Ana".utf8)) == nil)
        #expect(sealed.range(of: Data("ana".utf8)) == nil)
        #expect(NearbyCard.open(sealed, token: token) == card)
        #expect(NearbyCard.open(sealed, token: NearbyCard.makeToken()) == nil)
        var bent = sealed
        bent[bent.count - 1] ^= 1
        #expect(NearbyCard.open(bent, token: token) == nil)
    }

    @Test func aLongNameIsCutAndControlsGo() throws {
        let token = NearbyCard.makeToken()
        let long = NearbyCard.Contents(name: String(repeating: "é", count: 200), handle: "ana", k: nil)
        let opened = try #require(NearbyCard.open(try NearbyCard.seal(long, token: token), token: token))
        #expect(opened.name.unicodeScalars.count == NearbyCard.maxNameScalars)
        // A card another phone wrote with direction marks and controls shows without them.
        let tricky = NearbyCard.Contents(name: "\u{202E}Ana\u{0007} ", handle: "ANA", k: nil)
        let plain = try JSONEncoder().encode(tricky)
        let raw = try ChaChaPolyFixture.seal(plain, token: token)
        let shown = try #require(NearbyCard.open(raw, token: token))
        #expect(shown.name == "Ana")
        #expect(shown.handle == "ana")
    }
}

import CryptoKit

/// Seals bytes as `NearbyCard.seal` would, without its checks: a card another client wrote.
enum ChaChaPolyFixture {
    static func seal(_ plain: Data, token: Data) throws -> Data {
        try ChaChaPoly.seal(plain, using: NearbyCard.key(token), authenticating: NearbyCard.id(token)).combined
    }
}
