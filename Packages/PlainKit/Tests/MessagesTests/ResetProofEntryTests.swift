import Foundation
import MessagesCore
import Testing

/// `ResetProofVault.entry` decides what the vault keeps of a token and under which account. Pure,
/// so every order of what can happen to one token is tried: what the phone's files say and what the
/// server answers.
@Suite struct ResetProofEntryTests {
    typealias Vault = ResetProofVault
    static let a = ID16(Data(repeating: 0xA1, count: 16))!
    static let b = ID16(Data(repeating: 0xB2, count: 16))!
    static let unknown = Vault.unknownAccount

    /// What the phone's files can say of a token of account A.
    static let holders: [(String, Vault.Holder)] = [
        ("no file", .none),
        ("A names it", Vault.Holder(fileAccount: a, fileNamesToken: true, fileNamesSignedIn: true)),
        ("A, another token", Vault.Holder(fileAccount: a, fileNamesToken: false, fileNamesSignedIn: true)),
        ("B signed in", Vault.Holder(fileAccount: b, fileNamesToken: false, fileNamesSignedIn: true)),
        // An older build's file, or a switch whose file write failed (T9).
        ("B, stale file", Vault.Holder(fileAccount: b, fileNamesToken: false, fileNamesSignedIn: false)),
    ]

    static var honest: [(String, Vault.Event)] {
        holders.flatMap { name, holder in
            [("found, \(name)", Vault.Event.found(holder)),
             ("cannot say, \(name)", .answered(.cannotSay, holder)),
             ("proof A, \(name)", .answered(.proof(a, endedMs: 1), holder))]
        }
    }

    static func run(_ events: [Vault.Event], from start: Vault.Entry? = nil) -> Vault.Entry? {
        events.reduce(start) { Vault.entry($0, after: $1) }
    }

    /// Dropped on purpose: proofs are the signed-in account's only.
    static func drops(_ event: Vault.Event) -> Bool {
        if case .answered(.proof(a, _), let holder) = event, holder.fileAccount == b, holder.fileNamesSignedIn { return true }
        return false
    }

    static func startFreshSends(_ entry: Vault.Entry?, for account: ID16) -> Bool {
        guard let entry else { return false }
        return entry.kind == .proof ? entry.account == account : entry.account == account || entry.account == unknown
    }

    /// Up to three honest events in every order. A token of A's is lost only when B is signed in
    /// here as the server names it A's. Once named, it is A's proof where the files allow, else
    /// kept under A to ask about. No order changes the result.
    @Test func everyOrderOfHonestEventsKeepsTheToken() {
        let events = Self.honest
        var sequences: [[Int]] = events.indices.map { [$0] }
        var longest = sequences
        for _ in 1..<3 {
            longest = longest.flatMap { s in events.indices.map { s + [$0] } }
            sequences += longest
        }
        for indices in sequences {
            let sequence = indices.map { events[$0].1 }
            let name = indices.map { events[$0].0 }.joined(separator: " then ")
            let end = Self.run(sequence)
            let dropped = sequence.contains(where: Self.drops)
            let namedHere = sequence.contains {
                if case .answered(.proof(Self.a, _), let holder) = $0 { return holder.fileAccount == nil || holder.fileAccount == Self.a }
                return false
            }
            let namedStale = sequence.contains {
                if case .answered(.proof(Self.a, _), let holder) = $0 { return holder.fileAccount == Self.b && !holder.fileNamesSignedIn }
                return false
            }
            // Nothing kept only when B was signed in at the server's last word, with no proof of
            // A's kept before it and nothing found again after it.
            if let end {
                #expect(Self.startFreshSends(end, for: Self.a), "A's Start Fresh would not send it: \(name) -> \(end)")
            } else {
                let last = sequence.lastIndex(where: Self.drops)
                #expect(last != nil, "lost: \(name)")
                if let last {
                    #expect(sequence[(last + 1)...].allSatisfy(Self.drops), "lost though found again: \(name)")
                    #expect(Self.run(Array(sequence[..<last]))?.kind != .proof, "a proof dropped: \(name)")
                }
            }
            if !dropped, namedHere { #expect(end == Vault.Entry(.proof, Self.a), "not A's proof: \(name) -> \(String(describing: end))") }
            if !dropped, namedStale { #expect(end?.account == Self.a, "not under A: \(name) -> \(String(describing: end))") }
            if !dropped {
                for order in Self.orders(of: sequence) {
                    #expect(Self.run(order) == end, "order changes the end: \(name)")
                }
            }
        }
    }

    @Test func theServersNoEndsWhatWasKept() {
        for (name, event) in Self.honest {
            #expect(Vault.entry(Self.run([event]), after: .answered(.no, .none)) == nil, "kept after no: \(name)")
        }
    }

    @Test func anotherAccountNamedLaterChangesNoProof() {
        for (name, holder) in Self.holders {
            let proof = Vault.Entry(.proof, Self.a)
            #expect(Vault.entry(proof, after: .answered(.proof(Self.b, endedMs: 1), holder)) == proof, "moved: \(name)")
            #expect(Vault.entry(proof, after: .answered(.cannotSay, holder)) == proof, "changed on cannot say: \(name)")
            #expect(Vault.entry(proof, after: .found(holder)) == proof, "changed when found: \(name)")
        }
    }

    /// Each place a token can be found, then the server's word.
    @Test func eachRowOfTheInventory() {
        let a = Self.a, mine = Self.holders[1].1, older = Self.holders[2].1
        let bSignedIn = Self.holders[3].1, stale = Self.holders[4].1
        let rows: [(String, [Vault.Event], Vault.Entry?)] = [
            ("T1", [.found(mine), .answered(.proof(a, endedMs: 1), mine)], Vault.Entry(.proof, a)),
            // No file: kept under no account, then the server names A.
            ("T4", [.found(.none), .answered(.proof(a, endedMs: 1), .none)], Vault.Entry(.proof, a)),
            ("T5 bare", [.found(.none), .answered(.cannotSay, .none)], Vault.Entry(.toAsk, Self.unknown)),
            ("T9", [.found(stale), .answered(.proof(a, endedMs: 1), stale)], Vault.Entry(.toAsk, a)),
            ("T9, then signed out", [.found(stale), .answered(.proof(a, endedMs: 1), stale), .answered(.proof(a, endedMs: 1), .none)], Vault.Entry(.proof, a)),
            ("B signed in", [.found(bSignedIn), .answered(.proof(a, endedMs: 1), bSignedIn)], nil),
            ("A, older token", [.found(older), .answered(.proof(a, endedMs: 1), older)], Vault.Entry(.proof, a)),
        ]
        for (name, events, expected) in rows {
            #expect(Self.run(events) == expected, "\(name)")
        }
    }

    static func orders<T>(of items: [T]) -> [[T]] {
        guard items.count > 1 else { return [items] }
        return items.indices.flatMap { i in
            var rest = items
            let first = rest.remove(at: i)
            return orders(of: rest).map { [first] + $0 }
        }
    }
}
