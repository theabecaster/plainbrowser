import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The vault's items over many steps: answers about tokens, sweeps of the places that hold them
/// (pending sign-outs' items, the check credential), places that go, and the Keychain refusing
/// deletes at random (a crash between a write and its deletes is the same state).
/// `ResetProofVault.plan` decides each step from one listing; a model kept beside it, never
/// capped, says what each token's place was when the vault first kept it (reviews rx-adv17 to
/// rx-adv21 each found a token lost or renewed between steps, or after it was found again).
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

    static func rank(_ kind: ResetProofName.Kind) -> Int {
        switch kind {
        case .proof: 2
        case .toAsk: 1
        case .gone: 0
        }
    }

    /// One name per token as the vault keeps it, every kind, uncapped.
    static func names(_ store: InMemorySecretStore) throws -> [Data: ResetProofName] {
        var byToken: [Data: ResetProofName] = [:]
        for name in try store.resetProofNames() {
            guard let token = try store.read(.resetProof(name)) else { continue }
            guard let have = byToken[token] else {
                byToken[token] = name
                continue
            }
            let better = rank(name.kind) > rank(have.kind)
                || (name.kind == have.kind && have.account == ResetProofVault.unknownAccount && name.account != ResetProofVault.unknownAccount)
            if better { byToken[token] = name }
        }
        return byToken
    }

    /// What readers see: per kind, the newest `limit` by place.
    static func view(_ all: [Data: ResetProofName]) -> [Data: ResetProofName] {
        var out: [Data: ResetProofName] = [:]
        for kind in [ResetProofName.Kind.proof, .toAsk] {
            let same = all.filter { $0.value.kind == kind }.sorted { $0.value.keptAtMs > $1.value.keptAtMs }
            for (token, name) in same.prefix(ResetProofName.limit) { out[token] = name }
        }
        return out
    }

    @Test(arguments: 0..<40)
    func noTokenIsRenewedOrLostButByTheServersNoOrTheRoom(seed: Int) throws {
        var rng = Mix(state: UInt64(seed) &* 7919 &+ 17)
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let tokens = (0..<14).map { _ in Crypto.random32() }
        let stale = ResetProofVault.Holder(fileAccount: Self.b, fileNamesToken: false, fileNamesSignedIn: false)
        let events: [ResetProofVault.Event] = [
            .found(.none), .answered(.cannotSay, .none), .answered(.proof(Self.a), .none),
            .answered(.proof(Self.a), stale), .answered(.proof(Self.a), .none), .answered(.no, .none),
        ]
        // The model: each token's first place, while the vault keeps it or a place still holds it.
        var first: [Data: UInt64] = [:]
        // Tokens no place and no name holds any more: nothing can find them again.
        var dead: Set<Data> = []
        var now: UInt64 = 1_000
        for step in 0..<80 {
            let token = tokens[Int(rng.next() % UInt64(tokens.count))]
            guard !dead.contains(token) else { continue }
            let id = try #require(PendingSignOuts.id(of: token))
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
            let before = Self.view(try Self.names(store))
            now += 1 + rng.next() % 5
            let op = rng.next() % 10
            var said: ResetProofVault.Event?
            store.refusesDelete = fault < 5 ? nil : fault < 9 ? some : all
            switch op {
            case 0, 1:
                // A place gets the token (a Sign Out kept it pending, or it became the check).
                if rng.next() % 2 == 0 { try store.write(.signOutToken(id), token) } else { try store.write(.endedSession, token) }
                store.refusesDelete = nil
                continue
            case 2:
                // A place lets it go (the sign-out was confirmed, the check answered).
                store.refusesDelete = nil
                try store.delete(.signOutToken(id))
                if try store.read(.endedSession) == token { try store.delete(.endedSession) }
                continue
            case 3, 4:
                try vault.sweep(holder: { _ in .none }, liveSession: true, nowMs: now)
            default:
                // An answer, about a token some place or the vault holds.
                let held = try store.read(.signOutToken(id)) == token || store.read(.endedSession) == token || vault.holds(token)
                guard held else { store.refusesDelete = nil; continue }
                let event = events[Int(rng.next() % UInt64(events.count))]
                said = event
                try vault.record(token, event, nowMs: now)
            }
            store.refusesDelete = nil
            let names = try Self.names(store)
            let after = Self.view(names)
            let note = "seed \(seed) step \(step) op \(op) \(String(describing: said))"
            if case .answered(.no, _)? = said { first[token] = nil }
            // Never renewed: a token the vault keeps in any kind has the place it first had.
            for (t, name) in names {
                if let place = first[t] {
                    #expect(name.keptAtMs == place, "renewed: \(note)")
                } else {
                    first[t] = name.keptAtMs
                }
            }
            for t in tokens where first[t] != nil && names[t] == nil {
                let id = try #require(PendingSignOuts.id(of: t))
                if try store.read(.signOutToken(id)) != t, try store.read(.endedSession) != t {
                    dead.insert(t)
                    first[t] = nil
                }
            }
            // Never lost but by the server's no or the room, by first places.
            for (t, name) in before where after[t] == nil {
                if t == token, case .answered(.no, _)? = said { continue }
                let place = first[t] ?? name.keptAtMs
                let newer = { (kind: ResetProofName.Kind) in after.filter { $0.value.kind == kind && (first[$0.key] ?? $0.value.keptAtMs) > place }.count }
                #expect(newer(name.kind) >= ResetProofName.limit || newer(.proof) >= ResetProofName.limit, "lost: \(note)")
            }
        }
    }
}
