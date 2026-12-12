import CryptoKit
import Foundation
@testable import MessagesCore
import Testing

/// Use Another Device (key-recovery-design §4.4): the code, its commitment and the sealed answer.
@Suite struct DeviceJoinTests {
    func code(
        account: ID16 = .random(), secret: Bytes32 = Bytes32(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))!,
        kind: DeviceJoin.Kind = .phone
    ) -> (DeviceJoin.Code, Curve25519.KeyAgreement.PrivateKey) {
        let en = Curve25519.KeyAgreement.PrivateKey()
        let dn = Curve25519.Signing.PrivateKey()
        let c = DeviceJoin.Code(
            account: account, join: .random(), secret: secret,
            recipient: Bytes32(en.publicKey.rawRepresentation)!, deviceKey: Bytes32(dn.publicKey.rawRepresentation)!, kind: kind
        )
        return (c, en)
    }

    let payload = DeviceJoin.Payload(
        seed: Bytes32(Data(repeating: 7, count: 32))!,
        checkpoint: .init(version: 12, listHash: Bytes32(Data(repeating: 9, count: 32))!)
    )

    @Test func theAnswerOpensOnlyOnTheDeviceThatShowedTheCode() throws {
        let (c, en) = code()
        let sealed = try DeviceJoin.seal(payload, to: c)
        #expect(try DeviceJoin.open(sealed, code: c, privateKey: en) == payload)
        // The seed never travels in the clear.
        #expect(sealed.blob.range(of: payload.seed.raw) == nil)
        // Another device's key opens nothing.
        #expect(throws: DeviceJoin.Failure.open) { try DeviceJoin.open(sealed, code: c, privateKey: .init()) }
    }

    @Test func aServerWithoutTheSecretCannotForgeAnAnswer() throws {
        let (c, en) = code()
        // The server knows everything but S (the join id, En, Dn and the commitment): an answer
        // sealed with any other secret does not open.
        let forged = DeviceJoin.Code(
            account: c.account, join: c.join, secret: Bytes32(Data(repeating: 0, count: 32))!,
            recipient: c.recipient, deviceKey: c.deviceKey, kind: c.kind
        )
        let sealed = try DeviceJoin.seal(payload, to: forged)
        #expect(throws: DeviceJoin.Failure.open) { try DeviceJoin.open(sealed, code: c, privateKey: en) }
    }

    @Test func anAnswerIsBoundToItsCode() throws {
        let (c, en) = code()
        let sealed = try DeviceJoin.seal(payload, to: c)
        // The same keys under another join id, account or device key: refused.
        for other in [
            DeviceJoin.Code(account: c.account, join: .random(), secret: c.secret, recipient: c.recipient, deviceKey: c.deviceKey, kind: c.kind),
            DeviceJoin.Code(account: .random(), join: c.join, secret: c.secret, recipient: c.recipient, deviceKey: c.deviceKey, kind: c.kind),
            DeviceJoin.Code(account: c.account, join: c.join, secret: c.secret, recipient: c.recipient,
                            deviceKey: Bytes32(Data(repeating: 1, count: 32))!, kind: c.kind),
        ] {
            #expect(throws: DeviceJoin.Failure.open) { try DeviceJoin.open(sealed, code: other, privateKey: en) }
        }
        // A changed byte anywhere: refused.
        var blob = sealed.blob
        blob[blob.startIndex + 3] ^= 1
        #expect(throws: DeviceJoin.Failure.open) {
            try DeviceJoin.open(.init(enc: sealed.enc, blob: blob), code: c, privateKey: en)
        }
    }

    @Test func theCodeTextRoundTripsAndRefusesEverythingElse() throws {
        let (c, _) = code(kind: .pad)
        #expect(c.text.hasPrefix("plainjoin1:"))
        #expect(DeviceJoin.Code(text: c.text) == c)
        #expect(DeviceJoin.Code(text: String(c.text.dropFirst(11))) == nil)
        #expect(DeviceJoin.Code(text: "plainjoin2:" + c.text.dropFirst(11)) == nil)
        #expect(DeviceJoin.Code(text: c.text + "A") == nil)
        #expect(DeviceJoin.Code(text: String(c.text.dropLast(2))) == nil)
        #expect(DeviceJoin.Code(text: "https://plainbrowser.com/@ana") == nil)
        // An unknown kind byte.
        var raw = Base64URL.decode(String(c.text.dropFirst(11)))!
        raw[raw.endIndex - 1] = 3
        #expect(DeviceJoin.Code(text: "plainjoin1:" + Base64URL.encode(raw)) == nil)
    }

    /// Fixture for the server and the future Android app: fixed bytes give fixed text and
    /// commitment (protocol §16).
    @Test func fixtureTextAndCommit() {
        func bytes(_ r: Range<UInt8>) -> Data { Data(r) }
        let c = DeviceJoin.Code(
            account: ID16(bytes(0..<16))!, join: ID16(bytes(16..<32))!, secret: Bytes32(bytes(32..<64))!,
            recipient: Bytes32(bytes(64..<96))!, deviceKey: Bytes32(bytes(96..<128))!, kind: .phone
        )
        #expect(c.text == "plainjoin1:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ1Njc4OTo7PD0-P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWltcXV5fYGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8B")
        #expect(c.commit.hex == "50083d02ffbf63ab52ca50bb5eeeafd979d6f3a421c4c8813923163a27dc438a")
    }

    /// An answer sealed by an independent RFC 9180 implementation (Go, PSK mode, fixed ephemeral
    /// key; key-recovery-design §4.4), so the PSK id, `info` and the plaintext's layout are the
    /// protocol's and not only this file's agreement with itself.
    @Test func opensAnIndependentlySealedFixture() throws {
        func bytes(_ r: Range<Int>) -> Data { Data(r.map { UInt8($0) }) }
        func hex(_ s: String) -> Data {
            var out = Data(), i = s.startIndex
            while i < s.endIndex {
                let j = s.index(i, offsetBy: 2)
                out.append(UInt8(s[i..<j], radix: 16)!)
                i = j
            }
            return out
        }
        let skR = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes(0x40..<0x60))
        #expect(skR.publicKey.rawRepresentation == hex("79a631eede1bf9c98f12032cdeadd0e7a079398fc786b88cc846ec89af85a51a"))
        let c = DeviceJoin.Code(
            account: ID16(bytes(0..<16))!, join: ID16(bytes(16..<32))!, secret: Bytes32(bytes(32..<64))!,
            recipient: Bytes32(skR.publicKey.rawRepresentation)!, deviceKey: Bytes32(bytes(96..<128))!, kind: .phone
        )
        let sealed = DeviceJoin.Sealed(
            enc: Bytes32(hex("736845d54e87de09d6bb114aa7042c50a4a015bd9901d1a0026f5956533a1519"))!,
            blob: hex("a16fe657c0d00256cd23dceebfef42375b34eb857b864f9f81b25ee49f5b9891e6590172156365cc31797a9aa588777b77fa85446e911861691839b117cc76a690da414ab2548b666c3023c965998655643630b63476fb82")
        )
        let payload = try DeviceJoin.open(sealed, code: c, privateKey: skR)
        #expect(payload == DeviceJoin.Payload(
            seed: Bytes32(bytes(0xA0..<0xC0))!, checkpoint: .init(version: 12, listHash: Bytes32(bytes(0xC0..<0xE0))!)
        ))
    }

    @Test func theCommitmentHoldsNoSecretAndNamesTheCode() {
        let (c, _) = code()
        let sameButSecret = DeviceJoin.Code(
            account: c.account, join: c.join, secret: Bytes32(Data(repeating: 5, count: 32))!,
            recipient: c.recipient, deviceKey: c.deviceKey, kind: c.kind
        )
        #expect(c.commit == sameButSecret.commit)
        let otherKind = DeviceJoin.Code(
            account: c.account, join: c.join, secret: c.secret, recipient: c.recipient, deviceKey: c.deviceKey, kind: .pad
        )
        #expect(c.commit != otherKind.commit)
    }

    /// The stream's join events (wire §4D): a code shown elsewhere, and its end.
    @Test func joinEventsParse() {
        var parser = Wire.EventStreamParser()
        let id = Base64URL.encode(Data(repeating: 7, count: 16))
        let text = "event: join\ndata: {\"join_id\":\"\(id)\",\"kind\":2,\"expires_in_s\":600}\n\n"
            + "event: join_ended\ndata: {\"join_id\":\"\(id)\",\"reason\":\"sent\"}\n\n"
            + "event: join_ended\ndata: {\"join_id\":\"short\",\"reason\":\"sent\"}\n\n"
        let events = parser.feed(Data(text.utf8))
        #expect(events == [
            .join(.init(joinID: Data(repeating: 7, count: 16), kind: 2, expiresInS: 600)),
            .joinEnded(joinID: Data(repeating: 7, count: 16), reason: "sent"),
            .malformed("join_ended"),
        ])
    }
}
