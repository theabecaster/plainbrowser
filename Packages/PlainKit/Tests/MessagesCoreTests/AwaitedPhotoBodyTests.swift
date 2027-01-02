import Foundation
@testable import MessagesCore
import Testing

/// What a hostile sender can put into `later`, `edit` `object` and `can` (protocol §9).
@Suite struct AwaitedPhotoBodyTests {
    private static let target = ID16.random(), object = ID16.random()
    private static let hash = Base64URL.encode(Crypto.random32())

    private static func item(_ more: [String: Any], type: String = "image/jpeg") -> [String: Any] {
        var o: [String: Any] = [
            "id": object.uuidString, "key": Base64URL.encode(Crypto.random32()), "sha256": hash, "size": 1000, "type": type, "w": 40, "h": 30,
            "expires_at": 1_800_000_000_000,
        ]
        if type == "video/mp4" { o["duration_ms"] = 900 }
        return o.merging(more) { $1 }
    }

    private static func parse(_ o: [String: Any]) throws(BodyError) -> Body {
        try Body.parse((try? JSONSerialization.data(withJSONObject: o, options: .sortedKeys)) ?? Data())
    }

    private static func isLater(_ o: [String: Any]) throws -> Bool? {
        guard case .media(let items, _) = try parse(["t": "media", "items": [o]]) else { return nil }
        return items.first?.later
    }

    private static var edit: [String: Any] { [
        "t": "edit", "mode": "object", "target": target.uuidString, "index": 3, "sha256": hash, "id": object.uuidString, "expires_at": 1_800_000_000_000, "n": 7,
    ] }

    @Test func laterIsReadOfAPhotoOnly() throws {
        #expect(try Self.isLater(Self.item([:])) == false)
        #expect(try Self.isLater(Self.item(["later": false])) == false)
        #expect(try Self.isLater(Self.item(["later": true])) == true)
        #expect(try Self.isLater(Self.item(["later": true], type: "video/mp4")) == false)
    }

    @Test(arguments: ["1", "\"true\"", "null", "[]", "{}"], ["image/jpeg", "video/mp4"]) func laterOfAnotherTypeIsMalformed(value: String, type: String) throws {
        let later = try JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)
        #expect(throws: BodyError.malformed) { _ = try Self.parse(["t": "media", "items": [Self.item(["later": later], type: type)]]) }
    }

    /// The other places with an attachment ref stay as they are, whatever stands there.
    @Test func laterMeansNothingElsewhere() throws {
        let card = try Self.parse(["t": "card", "url": "https://example.com/", "image": Self.item(["later": "x"])])
        guard case .card(let data, _) = card else { Issue.record("a card"); return }
        #expect(data.image?.later == false)
        guard case .profile(_, .photo(let avatar)) = try Self.parse(["t": "profile", "name": "Ana", "avatar": Self.item(["later": true])]) else {
            Issue.record("a profile")
            return
        }
        #expect(!avatar.later)
    }

    @Test func theEditNamesAnObject() throws {
        guard case .editObject(let target, let edit) = try Self.parse(Self.edit) else { Issue.record("an edit"); return }
        #expect(target == Self.target)
        #expect(edit.index == 3 && edit.n == 7 && edit.id == Self.object && edit.expiresAt == 1_800_000_000_000)
        #expect(Base64URL.encode(edit.sha256.raw) == Self.hash)
        #expect(try Self.parse(Self.edit).kind == .edit)
    }

    @Test(arguments: ["target", "index", "sha256", "id", "expires_at", "n"]) func anEditMissesNothing(member: String) {
        var short = Self.edit
        short[member] = nil
        #expect(throws: BodyError.malformed) { _ = try Self.parse(short) }
        for wrong: Any in [true, "x", NSNull(), ["x"]] {
            #expect(throws: BodyError.malformed) { _ = try Self.parse(Self.edit.merging([member: wrong]) { $1 }) }
        }
    }

    @Test func itsNumbersHaveBounds() throws {
        for (member, good, bad) in [("index", [0, 9], [-1, 10]), ("n", [1, 1000], [0, -1, 1001])] {
            for value in good { #expect(throws: Never.self) { _ = try Self.parse(Self.edit.merging([member: value]) { $1 }) } }
            for value in bad { #expect(throws: BodyError.malformed) { _ = try Self.parse(Self.edit.merging([member: value]) { $1 }) } }
        }
        #expect(throws: BodyError.malformed) { _ = try Self.parse(Self.edit.merging(["sha256": Base64URL.encode(Data(count: 31))]) { $1 }) }
    }

    private static func receipt(_ can: Any?) -> [String: Any] {
        ["t": "receipt", "state": "delivered", "targets": [target.uuidString]].merging(can.map { ["can": $0] } ?? [:]) { $1 }
    }

    private static func sync(_ can: Any?) -> [String: Any] { ["t": "sync", "op": "can"].merging(can.map { ["can": $0] } ?? [:]) { $1 } }

    private static func abilities(_ o: [String: Any]) -> [String] {
        Body.abilities(in: (try? JSONSerialization.data(withJSONObject: o)) ?? Data())
    }

    @Test func aDeviceSaysWhatItTakes() throws {
        for make in [Self.receipt, Self.sync] {
            let all = ["later"] + (1..<16).map { "x\($0)" }
            #expect(throws: Never.self) { _ = try Self.parse(make(all)) }
            #expect(Self.abilities(make(all)) == all)
            #expect(Self.abilities(make([String(repeating: "é", count: 32)])).count == 1)
            for wrong: Any in [all + ["y"], [String(repeating: "a", count: 33)], [1], "later", true, NSNull(), ["later": true]] {
                #expect(throws: BodyError.malformed) { _ = try Self.parse(make(wrong)) }
                #expect(Self.abilities(make(wrong)).isEmpty)
            }
        }
        #expect(throws: Never.self) { _ = try Self.parse(Self.receipt(nil)) }
        #expect(Self.abilities(Self.receipt(nil)).isEmpty)
        #expect(throws: BodyError.malformed) { _ = try Self.parse(Self.sync(nil)) }
        // In every `sync`, and as strict there.
        #expect(throws: BodyError.malformed) { _ = try Self.parse(["t": "sync", "op": "prefs", "read_receipts": true, "can": 1]) }
    }

    @Test func theEditGoesAsAnyEdit() throws {
        let body = try Self.parse(Self.edit)
        #expect(EnvelopeMatrix.allows(kind: body.kind, envelopeClass: .control, notify: .none))
        #expect(EnvelopeMatrix.allows(kind: body.kind, envelopeClass: .selfCopy, notify: .none))
        #expect(!EnvelopeMatrix.allows(kind: body.kind, envelopeClass: .message, notify: .normal))
    }
}
