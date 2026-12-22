import Foundation
import MessagesCore
import Testing

/// `ResetProofVault.entry`, the one place that decides what the vault keeps of a token and under
/// which account, over every order of what can happen to one token: what the phone's files say
/// (inventory rows T1 to T9) and what the server answers. Pure, so every order is tried.
@Suite struct ResetProofEntryTests {
    typealias Vault = ResetProofVault
    static let a = ID16(Data(repeating: 0xA1, count: 16))!
    static let b = ID16(Data(repeating: 0xB2, count: 16))!
    static let unknown = Vault.unknownAccount

    /// What the phone's files can say of a token of account A (the token's truth).
    static let holders: [(String, Vault.Holder)] = [
        // No session file: signed out, reinstalled, a pending sign-out's token (T2, T4, T5).
        ("no file", .none),
        // A's file names this token, the one in the session's item (T1, T3, T8).
        ("A names it", Vault.Holder(fileAccount: a, fileNamesToken: true, fileNamesSignedIn: true)),
        // A's file names another token of A's (a later session of A; this one is older).
        ("A, another token", Vault.Holder(fileAccount: a, fileNamesToken: false, fileNamesSignedIn: true)),
        // B's file names the token in the item: B is signed in here.
        ("B signed in", Vault.Holder(fileAccount: b, fileNamesToken: false, fileNamesSignedIn: true)),
        // B's file names neither (an older build's file, a switch whose file write failed: T9).
        ("B, stale file", Vault.Holder(fileAccount: b, fileNamesToken: false, fileNamesSignedIn: false)),
    ]

    /// Every event an honest server and the sweeps can bring for a token of A's.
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

    /// B signed in here, the server naming A a proof: dropped on purpose (proofs are the signed-in
    /// account's only; another account's sign-in forgets them too).
    static func drops(_ event: Vault.Event) -> Bool {
        if case .answered(.proof(a, _), let holder) = event, holder.fileAccount == b, holder.fileNamesSignedIn { return true }
        return false
    }

    static func startFreshSends(_ entry: Vault.Entry?, for account: ID16) -> Bool {
        guard let entry else { return false }
        return entry.kind == .proof ? entry.account == account : entry.account == account || entry.account == unknown
    }

    /// Every sequence of up to three honest events, in every order: a token of A's is never
    /// lost unless B is signed in here when the server names it A's; once the server has named it
    /// where the files allow, it is A's proof; once the server has named it while the files cannot
    /// say who is signed in, it is under A; and no order gives another result than another.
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
            // Nothing kept only when B was signed in at the server's last word, with no proof
            // of A's kept before it and nothing found again after it.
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
            // Every order of the same events ends the same.
            if !dropped {
                for order in Self.orders(of: sequence) {
                    #expect(Self.run(order) == end, "order changes the end: \(name)")
                }
            }
        }
    }

    /// The server's no ends whatever was kept, in any place of a sequence: what follows decides.
    @Test func theServersNoEndsWhatWasKept() {
        for (name, event) in Self.honest {
            #expect(Vault.entry(Self.run([event]), after: .answered(.no, .none)) == nil, "kept after no: \(name)")
        }
    }

    /// A server that names another account never moves or drops a proof kept (reviews rx-adv12,
    /// rx-adv13), whatever the files say.
    @Test func anotherAccountNamedLaterChangesNoProof() {
        for (name, holder) in Self.holders {
            let proof = Vault.Entry(.proof, Self.a)
            #expect(Vault.entry(proof, after: .answered(.proof(Self.b, endedMs: 1), holder)) == proof, "moved: \(name)")
            #expect(Vault.entry(proof, after: .answered(.cannotSay, holder)) == proof, "changed on cannot say: \(name)")
            #expect(Vault.entry(proof, after: .found(holder)) == proof, "changed when found: \(name)")
        }
    }

    /// The inventory's rows, each as the phone meets it, then the server's word.
    @Test func eachRowOfTheInventory() {
        let a = Self.a, mine = Self.holders[1].1, older = Self.holders[2].1
        let bSignedIn = Self.holders[3].1, stale = Self.holders[4].1
        let rows: [(String, [Vault.Event], Vault.Entry?)] = [
            // T1, T3, T8: this build's file names the token.
            ("T1", [.found(mine), .answered(.proof(a, endedMs: 1), mine)], Vault.Entry(.proof, a)),
            // T2, T4, T5: no file; kept under no account, then the server names A.
            ("T4", [.found(.none), .answered(.proof(a, endedMs: 1), .none)], Vault.Entry(.proof, a)),
            ("T5 bare", [.found(.none), .answered(.cannotSay, .none)], Vault.Entry(.toAsk, Self.unknown)),
            // T9: the file names B but not the item's token: to ask about, then under A.
            ("T9", [.found(stale), .answered(.proof(a, endedMs: 1), stale)], Vault.Entry(.toAsk, a)),
            ("T9, then signed out", [.found(stale), .answered(.proof(a, endedMs: 1), stale), .answered(.proof(a, endedMs: 1), .none)], Vault.Entry(.proof, a)),
            // B signed in here: A's token is no proof here.
            ("B signed in", [.found(bSignedIn), .answered(.proof(a, endedMs: 1), bSignedIn)], nil),
            // A's file names a later token: the older token is still A's.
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
