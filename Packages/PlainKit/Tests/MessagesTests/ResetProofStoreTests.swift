import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The vault's items over many steps: answers about tokens (late ones too, for a token no place
/// holds any more), sweeps of the places that hold them (pending sign-outs' items, the check
/// credential), places that come and go, another account signing in, and the Keychain refusing
/// deletes of single names at random (a crash between a write and its deletes is the same state).
/// The oracle knows only what the server knows: each token's end time, fixed. It never asks the
/// vault how it ranks names (reviews rx-adv17 to rx-adv22 each found a token renewed when its
/// place was the phone's own bookkeeping).
@Suite struct ResetProofStoreTests {
    struct Mix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static let a = ID16(Data(repeating: 0xA1, count: 16))!
    static let b = ID16(Data(repeating: 0xB2, count: 16))!

    @Test(arguments: 0..<40)
    func noTokenIsRenewedOrLostButByTheServersNoOrTheRoom(seed: Int) throws {
        var rng = Mix(state: UInt64(seed) &* 7919 &+ 17)
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        // Enough tokens to fill the proof room twice over, each with the time the server ended it.
        let tokens = (0..<24).map { _ in Crypto.random32() }
        var endedMs: [Data: UInt64] = [:]
        for (i, t) in tokens.shuffled(using: &rng).enumerated() { endedMs[t] = 1_000 + UInt64(i) * 10 }
        let stale = ResetProofVault.Holder(fileAccount: Self.b, fileNamesToken: false, fileNamesSignedIn: false)
        func events(_ t: Data) -> [ResetProofVault.Event] {
            let proof = ResetProofVault.Word.proof(Self.a, endedMs: endedMs[t]!)
            return [.found(.none), .answered(.cannotSay, .none), .answered(proof, .none), .answered(proof, stale),
                    .answered(proof, .none), .answered(.no, .none)]
        }
        var now: UInt64 = 100_000
        func proofs() throws -> Set<Data> { Set(try vault.proofs(Self.a, nowMs: now)) }
        func toAsk() throws -> Set<Data> { Set(try vault.toAsk(nowMs: now)) }
        for step in 0..<120 {
            let token = tokens[Int(rng.next() % UInt64(tokens.count))]
            let id = try #require(PendingSignOuts.id(of: token))
            let beforeProofs = try proofs(), beforeAsk = try toAsk()
            // Deletes refused for single names: a token's proof name, its other name, or both.
            let fault = rng.next() % 10
            let refused = Set(tokens.filter { _ in rng.next() % 3 == 0 })
            let kind: ResetProofName.Kind? = fault < 7 ? nil : fault == 7 ? .proof : fault == 8 ? .toAsk : nil
            let anyKind = fault == 9
            if kind != nil || anyKind {
                store.refusesDelete = { item in
                    guard case .resetProof(let name) = item, let data = try? store.read(item), refused.contains(data) else { return false }
                    return anyKind || name.kind == kind
                }
            }
            now += 1 + rng.next() % 5
            let op = rng.next() % 12
            var said: ResetProofVault.Event?
            var forgot = false
            switch op {
            case 0, 1:
                // A place gets the token (a Sign Out kept it pending, or it became the check).
                if rng.next() % 2 == 0 { try store.write(.signOutToken(id), token) } else { try store.write(.endedSession, token) }
            case 2:
                // A place lets it go (the sign-out was confirmed, the check answered).
                try? store.delete(.signOutToken(id))
                if try store.read(.endedSession) == token { try? store.delete(.endedSession) }
            case 3, 4:
                try? vault.sweep(holder: { _ in .none }, liveSession: true, nowMs: now)
            case 5:
                // Another account signs in: its tokens stay, this one's go.
                if rng.next() % 4 == 0 {
                    _ = try? vault.forget(except: Self.b)
                    forgot = true
                }
            default:
                // An answer, whether or not anything holds the token any more (a late one).
                let all = events(token)
                let event = all[Int(rng.next() % UInt64(all.count))]
                said = event
                try? vault.record(token, event, nowMs: now)
            }
            store.refusesDelete = nil
            let afterProofs = try proofs(), afterAsk = try toAsk()
            let note = "seed \(seed) step \(step) op \(op) \(String(describing: said))"
            let saidNo: Bool = if case .answered(.no, _)? = said { true } else { false }
            #expect(afterProofs.count <= ResetProofName.limit, "over the room: \(note)")
            // Never renewed: each proof stands in the server's place for it, whatever happened.
            for name in try store.resetProofNames() where name.kind == .proof {
                guard let t = try store.read(.resetProof(name)) else { continue }
                #expect(name.keptAtMs == endedMs[t], "a proof out of its place: \(note)")
            }
            // The room holds the newest: no proof outside it is newer than one inside it.
            let oldestKept = afterProofs.map { endedMs[$0]! }.min() ?? 0
            for t in beforeProofs.subtracting(afterProofs) where afterProofs.count == ResetProofName.limit && !(t == token && saidNo) {
                #expect(endedMs[t]! < oldestKept || forgot, "a newer proof went for an older one: \(note)")
            }
            if forgot { continue }
            // Never lost but by the server's no or the room.
            for t in beforeProofs.subtracting(afterProofs) {
                if t == token, saidNo { continue }
                let newer = afterProofs.filter { endedMs[$0]! > endedMs[t]! }.count
                #expect(newer >= ResetProofName.limit, "a proof lost: \(note)")
            }
            for t in beforeAsk.subtracting(afterAsk).subtracting(afterProofs) {
                if t == token, saidNo { continue }
                let answeredProof: Bool = if case .answered(.proof, _)? = said, t == token { true } else { false }
                let newer = afterProofs.filter { endedMs[$0]! > endedMs[t]! }.count
                #expect(answeredProof && newer >= ResetProofName.limit, "a token to ask about lost: \(note)")
            }
            if case .answered(.proof(let account, let e), .none)? = said, account == Self.a,
               afterProofs.filter({ endedMs[$0]! > e }).count < ResetProofName.limit
            {
                #expect(afterProofs.contains(token), "a qualifying proof did not appear: \(note)")
            }
            // A Start Fresh sends every proof and the newest to ask about.
            let sent = try vault.startFreshTokens(Self.a, nowMs: now)
            #expect(sent.count <= ResetProofName.sendLimit && afterProofs.isSubset(of: Set(sent)), "a proof went unsent: \(note)")
            let askForA = Set(try store.resetProofNames()
                .filter { $0.kind == .toAsk && ($0.account == Self.a || $0.account == ResetProofVault.unknownAccount) }
                .compactMap { try store.read(.resetProof($0)) })
            if afterProofs.count + askForA.count <= ResetProofName.sendLimit {
                #expect(afterProofs.union(askForA).isSubset(of: Set(sent)), "a candidate that fit went unsent: \(note)")
            }
        }
    }
}
