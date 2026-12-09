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
}
