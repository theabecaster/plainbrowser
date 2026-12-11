import Foundation
@testable import MessagesCore
import Testing

/// The accept statement (protocol §10A) against docs/messages-fixtures/accept-proof.json, the
/// file the server's tests read too.
struct AcceptStatementTests {
    let f = try! Fixtures.json("accept-proof.json")

    private var create: SignedCommit { try! SignedCommit(c: f["create", "c"].hex, sig: f["create", "sig"].hex) }
    private var requester: ID16 { f["requester", "account"].id }
    private var acceptor: ID16 { f["acceptor", "account"].id }
    private var key: Bytes32 { Bytes32(f["acceptor", "device_key"].hex)! }

    /// Everything a requester checks, with the acceptor's one device key.
    private func holds(_ ap: Data, _ sig: Data) -> Bool {
        guard let signed = try? SignedAccept(ap: ap, sig: sig) else { return false }
        return signed.answers(create, own: requester, peer: acceptor, nowMs: f["now_ms"].num)
            && signed.statement.acceptorDevice == f["acceptor", "device"].id && signed.isSigned(by: key)
    }

    @Test func theFixtureStatementHolds() throws {
        let ap = f["accept", "ap"].hex, sig = f["accept", "sig"].hex
        #expect(ap.count == AcceptStatement.encodedLength)
        let signed = try SignedAccept(ap: ap, sig: sig)
        #expect(signed.statement.encoded() == ap)
        #expect(signed.statement.conversationID == f["conversation_id"].id)
        #expect(signed.statement.requestHash == create.commitHash)
        #expect(signed.statement.issuedAt == f["accept", "issued_at"].num)
        #expect(holds(ap, sig))
        // The fixture's seed is the key that signed it, and a statement signed here holds too
        // (CryptoKit's signatures are randomized, so the bytes differ).
        let device = try DeviceKey(seed: f["acceptor", "device_seed"].hex)
        #expect(device.publicKey == key)
        let again = try SignedAccept(signing: signed.statement, with: device)
        #expect(again.ap == ap && holds(again.ap, again.sig))
    }

    @Test func theWireFormIsTheSameBytes() throws {
        let json = try JSONSerialization.data(withJSONObject: ["proof": ["ap": f["wire", "proof", "ap"].str, "sig": f["wire", "proof", "sig"].str]])
        let request = try Wire.decode(Wire.AcceptRequest.self, from: json)
        guard case .signed(let signed) = request.proof else {
            Issue.record("unreadable")
            return
        }
        #expect(signed.ap == f["accept", "ap"].hex && signed.sig == f["accept", "sig"].hex)
        let back = try JSONSerialization.jsonObject(with: try Wire.encode(request)) as? [String: [String: String]]
        #expect(back?["proof"]?["ap"] == f["wire", "proof", "ap"].str && back?["proof"]?["sig"] == f["wire", "proof", "sig"].str)
    }

    @Test func everyRefusedStatementFails() throws {
        guard case .array(let refused) = f["refused"] else {
            Issue.record("no refused cases")
            return
        }
        #expect(refused.count >= 8)
        for r in refused {
            #expect(!holds(r["ap"].hex, r["sig"].hex), "\(r["why"].str)")
        }
    }

    /// Too late is refused too: more than 10 minutes ahead of the checker's clock.
    @Test func aStatementFromTheFutureFails() throws {
        let signed = try SignedAccept(ap: f["accept", "ap"].hex, sig: f["accept", "sig"].hex)
        #expect(!signed.answers(create, own: requester, peer: acceptor, nowMs: f["accept", "issued_at"].num - 600_001))
        #expect(signed.answers(create, own: requester, peer: acceptor, nowMs: f["accept", "issued_at"].num - 600_000))
        // Not for the acceptor's own use, nor for a third account.
        #expect(!signed.answers(create, own: acceptor, peer: requester, nowMs: f["now_ms"].num))
        #expect(!signed.answers(create, own: requester, peer: ID16.random(), nowMs: f["now_ms"].num))
    }

    /// A row or a member with a `proof` that does not read is `unreadable`, never "no proof".
    @Test func aProofThatDoesNotReadIsNotAbsent() throws {
        let c = "00000000-0000-4000-8000-000000000001", a = "00000000-0000-4000-8000-000000000002"
        func row(_ proof: String) throws -> Wire.RequestAcceptedRow {
            try Wire.decode(Wire.RequestAcceptedRow.self, from: Data(#"{"kind":"request_accepted","q":1,"at":1,"conversation_id":"\#(c)","account_id":"\#(a)"\#(proof)}"#.utf8))
        }
        #expect(try row("").proof == nil)
        #expect(try row(#","proof":null"#).proof == nil)
        for bad in [#","proof":7"#, #","proof":{}"#, #","proof":{"ap":"eA","sig":"eA"}"#, #","proof":{"ap":"!","sig":"!"}"#] {
            guard case .unreadable? = try row(bad).proof else {
                Issue.record("\(bad) read as something else")
                continue
            }
        }
    }
}
