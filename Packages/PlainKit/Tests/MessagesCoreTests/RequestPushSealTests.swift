import CryptoKit
import Foundation
@testable import MessagesCore
import Testing

/// A friend-request push's sealed `h` (wire §13, kind `r`), against a seal made by the server's
/// own `devices.SealRequest` (Go), and the kind's members.
@Suite struct RequestPushSealTests {
    static let secret = Data(repeating: 0x11, count: 32)
    /// `devices.SealRequest(0x11 × 32, 05… , C5…, "plain.ana_1")`, made by the server's code.
    static let fromServer = "IFe0uQn55s9kP4abjUECrse4OxFQ_OoIfZ52n0dX63_yknYPbYHSLD1G_4rw2JFnyGhNvgi4ggO_d24UwvJqGQUS8Gk5HrevcoNVNuFXF_7Letylm9NLDHu-POAZn2C9VL2uNW3TnaNO2Q4QbkVLi3No-XR7aGiHNsWFimJnn14yfko8JA"

    /// Seals as the server does, for the cases the server never makes.
    static func seal(_ json: String, secret: Data = secret) throws -> Data {
        var w = ByteWriter()
        w.label("plain.pushreq.v1")
        let key = SymmetricKey(data: Crypto.hmacSHA256(key: secret, w.data).raw)
        guard let combined = try AES.GCM.seal(Data(json.utf8), using: key, authenticating: Data("plain.pushreq.v1".utf8)).combined else {
            throw CancellationError()
        }
        return combined
    }

    @Test func opensTheServersSeal() throws {
        let sealed = try #require(Base64URL.decode(Self.fromServer))
        let opened = try #require(RequestPushSeal.open(sealed, pushSecret: Self.secret))
        #expect(opened.account == ID16(Data(repeating: 0x05, count: 16)))
        #expect(opened.conversation == ID16(Data(repeating: 0xC5, count: 16)))
        #expect(opened.handle == "plain.ana_1")
    }

    @Test func anythingElseDoesNotOpen() throws {
        let sealed = try #require(Base64URL.decode(Self.fromServer))
        // Another device's secret, a changed byte, a cut box.
        #expect(RequestPushSeal.open(sealed, pushSecret: Data(repeating: 0x12, count: 32)) == nil)
        var changed = sealed
        changed[changed.count - 1] ^= 1
        #expect(RequestPushSeal.open(changed, pushSecret: Self.secret) == nil)
        #expect(RequestPushSeal.open(sealed.prefix(20), pushSecret: Self.secret) == nil)
        // Sealed right, but not a request: a handle that is not one, an extra member, a bad id.
        let a = ID16.random().uuidString, c = ID16.random().uuidString
        #expect(RequestPushSeal.open(try Self.seal(#"{"a":"\#(a)","c":"\#(c)","h":"ana"}"#), pushSecret: Self.secret) != nil)
        for bad in [
            #"{"a":"\#(a)","c":"\#(c)","h":"Ana wants money"}"#, #"{"a":"\#(a)","c":"\#(c)","h":""}"#,
            #"{"a":"\#(a)","c":"\#(c)","h":"ana","t":"hi"}"#, #"{"a":"x","c":"\#(c)","h":"ana"}"#, #"{"a":"\#(a)","h":"ana"}"#,
        ] {
            #expect(RequestPushSeal.open(try Self.seal(bad), pushSecret: Self.secret) == nil, "\(bad)")
        }
    }

    @Test func aRequestCarriesOnlyItsSeal() throws {
        func info(_ json: String) throws -> Wire.PushPayload.Info { try Wire.decode(Wire.PushPayload.Info.self, from: Data(json.utf8)) }
        let r = try info(#"{"k":"r","r":"x","s":0,"rs":0,"h":"AAAA"}"#)
        #expect(r.k == .request && r.h != nil)
        #expect(throws: (any Error).self) { try info(#"{"k":"r","r":"x","s":0,"rs":0}"#) }
        #expect(throws: (any Error).self) { try info(#"{"k":"r","r":"x","s":0,"rs":0,"h":"AAAA","e":"AAAA"}"#) }
        #expect(throws: (any Error).self) { try info(#"{"k":"r","r":"x","s":0,"rs":0,"h":"AAAA","n":1,"w":0}"#) }
        #expect(throws: (any Error).self) { try info(#"{"k":"c","r":"x","s":0,"rs":0,"h":"AAAA"}"#) }
        // The whole payload, as the server builds it: a plain body, no target, no relevance.
        let payload = #"{"aps":{"alert":{"body":"New friend request"},"badge":0,"category":"req","interruption-level":"active","mutable-content":1,"sound":"default","thread-id":"requests"},"p":{"h":"AAAA","k":"r","r":"x","rs":0,"s":0}}"#
        let p = try Wire.decode(Wire.PushPayload.self, from: Data(payload.utf8))
        #expect(p.aps.alert.body == "New friend request" && p.aps.alert.locKey == nil && p.aps.targetContentID == nil)
        #expect(p.aps.sound == "default" && p.aps.interruptionLevel == "active")
    }
}
