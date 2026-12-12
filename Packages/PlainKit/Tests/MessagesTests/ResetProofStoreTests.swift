import Foundation
import MessagesCore
import Testing

/// The vault's items over many operations with the Keychain refusing deletes at random (a crash
/// between a write and its deletes is the same state): `ResetProofVault.plan` decides each step
/// from one listing, and these properties hold after every step, whatever was left before
/// (reviews rx-adv17 to rx-code20 each found one way the room, a move or a listing lost a token).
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

    /// One name per token, as readers see it: a proof first, then one under an account, then the
    /// first by item name; then per kind the newest `limit` by the place each was first kept.
    static func view(_ store: InMemorySecretStore) throws -> [Data: ResetProofName] {
        var byToken: [Data: ResetProofName] = [:]
        // Two names of one token share their place (a move keeps it), so which one is read first
        // never changes the place this compares.
        for name in try store.resetProofNames() {
            guard let token = try store.read(.resetProof(name)) else { continue }
            if let have = byToken[token] {
                let proofFirst = have.kind != name.kind && name.kind == ResetProofName.Kind.proof
                let accountFirst = have.kind == name.kind && have.account == ResetProofVault.unknownAccount && name.account != ResetProofVault.unknownAccount
                if proofFirst || accountFirst { byToken[token] = name }
            } else {
                byToken[token] = name
            }
        }
        var out: [Data: ResetProofName] = [:]
        for kind in [ResetProofName.Kind.proof, .toAsk] {
            let same = byToken.filter { $0.value.kind == kind }.sorted { $0.value.keptAtMs > $1.value.keptAtMs }
            for (token, name) in same.prefix(ResetProofName.limit) { out[token] = name }
        }
        return out
    }

    @Test(arguments: 0..<40)
    func noTokenIsRenewedOrLostButByTheServersNoOrTheRoom(seed: Int) throws {
        var rng = Mix(state: UInt64(seed) &* 7919 &+ 17)
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let tokens = (0..<12).map { _ in Crypto.random32() }
        let stale = ResetProofVault.Holder(fileAccount: Self.b, fileNamesToken: false, fileNamesSignedIn: false)
        let events: [ResetProofVault.Event] = [
            .found(.none), .answered(.cannotSay, .none), .answered(.proof(Self.a), .none),
            .answered(.proof(Self.a), stale), .found(.none), .answered(.proof(Self.a), .none), .answered(.no, .none),
        ]
        var now: UInt64 = 1_000
        for step in 0..<60 {
            let token = tokens[Int(rng.next() % UInt64(tokens.count))]
            let event = events[Int(rng.next() % UInt64(events.count))]
            // Deletes the Keychain refuses this step: none, the names of some tokens, or all.
            let fault = rng.next() % 10
            let refused = Set(tokens.filter { _ in rng.next() % 3 == 0 })
            let some: @Sendable (SecretItem) -> Bool = { item in
                guard case .resetProof = item, let data = try? store.read(item) else { return false }
                return refused.contains(data)
            }
            let all: @Sendable (SecretItem) -> Bool = { item in
                if case .resetProof = item { return true }
                return false
            }
            store.refusesDelete = fault < 5 ? nil : fault < 9 ? some : all
            let before = try Self.view(store)
            now += 1 + rng.next() % 5
            try vault.record(token, event, nowMs: now)
            store.refusesDelete = nil
            let after = try Self.view(store)
            let note = "seed \(seed) step \(step) \(event)"
            for (t, name) in before {
                if let still = after[t] {
                    #expect(still.keptAtMs == name.keptAtMs, "renewed: \(note)")
                    continue
                }
                if t == token, event == .answered(.no, .none) { continue }
                // Gone only past the room: at least `limit` newer tokens of a kind it could be.
                let newer = { (kind: ResetProofName.Kind) in after.values.filter { $0.kind == kind && $0.keptAtMs > name.keptAtMs }.count }
                #expect(newer(name.kind) >= ResetProofName.limit || newer(.proof) >= ResetProofName.limit, "lost: \(note)")
            }
        }
    }
}
