import BrowserCore
import Foundation
@testable import MessagesCore
import Testing

/// The quick row's rule (`FixedChoices.messagesReactionHalfLife`) and the merge that lets two phones
/// of one account note uses at once (any-emoji-reactions).
@Suite struct ReactionUsesTests {
    let defaults = FixedChoices.messagesQuickReactions // ❤️ 👍 👎 😂 ‼️ ❓
    let now: UInt64 = 1_800_000_000
    let day: UInt64 = 24 * 3600

    @Test func aNewAccountHasTheDefaults() {
        #expect(ReactionUses().quickRow(now: now) == defaults)
    }

    /// One use of a new emoji takes the last default's slot, in place.
    @Test func oneUseReplacesTheRightmostDefault() {
        var uses = ReactionUses()
        uses.note("🔥", at: now)
        #expect(uses.quickRow(now: now) == ["❤️", "👍", "👎", "😂", "‼️", "🔥"])
        uses.note("🙏", at: now - 60)
        #expect(uses.quickRow(now: now) == ["❤️", "👍", "👎", "😂", "🔥", "🙏"])
    }

    /// A default the person uses stays; the unused ones give way, each newcomer in the slot left
    /// by the default it beat, the best newcomer leftmost. What stays never moves.
    @Test func usedDefaultsStayAndKeepTheirSlots() {
        var uses = ReactionUses()
        for i in 0..<5 { uses.note("❓", at: now - UInt64(i) * day) }
        uses.note("🔥", at: now)
        uses.note("🔥", at: now - day)
        uses.note("🙏", at: now)
        let row = uses.quickRow(now: now)
        #expect(row == ["❤️", "👍", "👎", "🔥", "🙏", "❓"])
        #expect(row.count == defaults.count)
        // Kept defaults are where they were.
        for (i, emoji) in row.enumerated() where defaults.contains(emoji) { #expect(defaults[i] == emoji) }
    }

    /// One use fades: about two weeks later the default it replaced is back.
    @Test func aSingleUseFades() {
        var uses = ReactionUses()
        uses.note("🔥", at: now)
        #expect(uses.quickRow(now: now + 15 * day).contains("🔥"))
        #expect(uses.quickRow(now: now + 17 * day) == defaults)
    }

    /// Six emoji used every day replace every default, but never more than the row holds.
    @Test func theRowNeverGrows() {
        var uses = ReactionUses()
        let mine = ["🔥", "🙏", "🥹", "💯", "🫠", "👀", "🎉"]
        for (n, emoji) in mine.enumerated() {
            for d in 0..<(8 - n) { uses.note(emoji, at: now - UInt64(d) * day) }
        }
        let row = uses.quickRow(now: now)
        #expect(row.count == 6)
        #expect(Set(row) == Set(mine.prefix(6)))
        #expect(row.first == "🔥", "the best newcomer takes the leftmost free slot")
    }

    /// The row is a function of the uses and the time: the same inputs, the same row, in any
    /// order the uses were noted.
    @Test func theRowIsStable() {
        var a = ReactionUses(), b = ReactionUses()
        let events: [(String, UInt64)] = [("🔥", now), ("🙏", now - 10), ("🔥", now - day), ("👍", now - 5)]
        for e in events { a.note(e.0, at: e.1) }
        for e in events.reversed() { b.note(e.0, at: e.1) }
        #expect(a == b)
        #expect(a.quickRow(now: now) == b.quickRow(now: now))
    }

    /// The menu's five: the same rule, the six's lowest-ranked left out, the rest in row order.
    @Test func theMenuHoldsFiveOfTheSix() {
        #expect(QuickReactions.defaults.menu(fitting: 5) == ["❤️", "👍", "👎", "😂", "‼️"])
        var uses = ReactionUses()
        uses.note("🦖", at: now)
        let both = uses.quickReactions(now: now)
        #expect(both.row == ["❤️", "👍", "👎", "😂", "‼️", "🦖"])
        #expect(both.menu(fitting: 5) == ["❤️", "👍", "👎", "😂", "🦖"])
        // A used ❓ outranks the unused defaults in the menu too.
        uses.note("❓", at: now); uses.note("❓", at: now - 1)
        #expect(uses.quickReactions(now: now).menu(fitting: 5) == ["❤️", "👍", "👎", "🦖", "❓"])
        // Fewer where the menu is narrower: the lowest-ranked go first, the rest in row order.
        #expect(both.menu(fitting: 4) == ["❤️", "👍", "👎", "🦖"])
        #expect(both.menu(fitting: 1) == ["🦖"], "the one just used ranks first")
        for row in [both.row, both.menu(fitting: 5)] { #expect(Set(row).count == row.count) }
    }

    /// The user's own reaction shows in the row (the last slot) when the row does not hold it.
    @Test func theUsersOwnReactionShows() {
        #expect(ReactionUses.row(defaults, showing: "🦖") == ["❤️", "👍", "👎", "😂", "‼️", "🦖"])
        #expect(ReactionUses.row(defaults, showing: "👍") == defaults)
        #expect(ReactionUses.row(defaults, showing: nil) == defaults)
    }

    // MARK: Merge (account data)

    /// Union, then the same cut: idempotent, commutative, associative.
    @Test func mergingIsACRDT() {
        var a = ReactionUses(), b = ReactionUses(), c = ReactionUses()
        a.note("🔥", at: 1); a.note("🙏", at: 5)
        b.note("🔥", at: 2); b.note("🔥", at: 1)
        c.note("🥹", at: 9)
        #expect(a.merged(a) == a)
        #expect(a.merged(b) == b.merged(a))
        #expect(a.merged(b).merged(c) == a.merged(b.merged(c)))
        #expect(a.merged(b).times["🔥"] == [2, 1])
    }

    /// Kept: the newest uses per emoji, and the emoji used last; the cut is the same whatever merged.
    @Test func theRecordStaysSmall() {
        var uses = ReactionUses()
        for t in 0..<20 { uses.note("🔥", at: UInt64(t)) }
        #expect(uses.times["🔥"] == (12..<20).reversed().map(UInt64.init))
        let many = (0x1F600...0x1F640).compactMap(Unicode.Scalar.init).map { String(Character($0)) }
        for (i, emoji) in many.enumerated() { uses.note(emoji, at: 100 + UInt64(i)) }
        #expect(uses.times.count == FixedChoices.messagesReactionEmojiKept)
        #expect(uses.times[many.last!] != nil)
        #expect(uses.times["🔥"] == nil, "the emoji used longest ago went")
        let data = try? JSONSerialization.data(withJSONObject: uses.json)
        #expect((data?.count ?? .max) < 4_096)
    }

    /// From the record's JSON: what is not an emoji or not a time is skipped, the rest kept.
    @Test func readsTheRecordForgivingly() {
        let json: [String: Any] = ["🔥": [NSNumber(value: 5), NSNumber(value: 3)], "lol": [NSNumber(value: 1)], "🙏": "x", "👍": [NSNumber(value: 2), "y"]]
        let uses = ReactionUses(json: json)
        #expect(uses.times == ["🔥": [5, 3], "👍": [2]])
        #expect(ReactionUses(json: nil).isEmpty)
        #expect(ReactionUses(json: ["🔥": [1]]).json == ["🔥": [1]])
        // Round trip through the record's JSON.
        let data = try! JSONSerialization.data(withJSONObject: uses.json)
        #expect(ReactionUses(json: try! JSONSerialization.jsonObject(with: data)) == uses)
        // Not a time: a boolean, a negative, a fraction, the far future (Codex review 1).
        let odd = try! JSONSerialization.jsonObject(with: Data(#"{"🔥":[true,-5,1.5,99999999999,7]}"#.utf8))
        #expect(ReactionUses(json: odd, now: 1_000).times == ["🔥": [7]])
    }

    /// A write takes its uses out of the unsent; one noted meanwhile stays.
    @Test func writtenUsesLeaveTheUnsent() {
        var unsent = ReactionUses(["🔥": [20, 10], "🙏": [5]])
        let written = unsent
        unsent.note("🔥", at: 30)
        #expect(unsent.removing(written).times == ["🔥": [30]])
        #expect(written.removing(written).isEmpty)
    }

    /// A note of something that is not an emoji changes nothing.
    @Test func textIsNotNoted() {
        var uses = ReactionUses()
        uses.note("ok", at: now)
        #expect(uses.isEmpty)
    }
}
