import Foundation
import MessagesCore
import Testing
@testable import FeatureUI

/// Who reacted with what (reaction-who): the reactions' card lists everyone in a stable order, the
/// user first; on a countdown the same rows read In, Late and Can't.
@Suite struct ChatReactorsTests {
    static let me = ChatPerson(id: UUID(), name: "Abe", handle: "abe")
    static let ana = ChatPerson(id: UUID(), name: "Ana Reyes", handle: "ana")
    static let leo = ChatPerson(id: UUID(), name: "Leo Park", handle: "leo")
    static let mia = ChatPerson(id: UUID(), name: "Mia Chen", handle: "mia")

    @Test func ownGroupFirstThenChipOrderAndTimeInside() {
        let reactions = [
            ChatReaction(emoji: "❤️", count: 1, isMine: false, people: [Self.mia]),
            ChatReaction(emoji: "👍", count: 3, isMine: true, people: [Self.leo, Self.ana]),
        ]
        let list = ChatReactors(reactions, me: Self.me, countdown: false)
        #expect(list.groups.map(\.emoji) == ["👍", "❤️"])
        #expect(list.rows.map(\.person.name) == ["Abe", "Leo Park", "Ana Reyes", "Mia Chen"])
        #expect(list.rows.first?.isMine == true)
        #expect(list.groups.allSatisfy { $0.title == nil })
    }

    @Test func oneToOneTheirsOnly() {
        let list = ChatReactors([ChatReaction(emoji: "😂", count: 1, isMine: false, people: [Self.ana])], me: Self.me, countdown: false)
        #expect(list.rows.count == 1)
        #expect(list.rows.first?.isMine == false)
    }

    @Test func countdownReadsAsAnswers() {
        let reactions = [
            ChatReaction(emoji: "🔥", count: 1, isMine: false, people: [Self.mia]),
            ChatReaction(emoji: "👎", count: 1, isMine: false, people: [Self.leo]),
            ChatReaction(emoji: "👍", count: 2, isMine: true, people: [Self.ana]),
            ChatReaction(emoji: "⏳", count: 1, isMine: false, people: [Self.mia]),
        ]
        let list = ChatReactors(reactions, me: Self.me, countdown: true)
        #expect(list.groups.map(\.emoji) == ["👍", "⏳", "👎", "🔥"])
        #expect(list.groups.map(\.title) == [
            CountdownWording.capsule(.going), CountdownWording.capsule(.late), CountdownWording.capsule(.out), nil,
        ])
        #expect(list.groups.first?.rows.first?.isMine == true)
    }

    @Test func emptyAndDuplicatePeopleLeftOut() {
        // A count with nobody this phone may name (a blocked person is never in `people`).
        let list = ChatReactors([
            ChatReaction(emoji: "👍", count: 2, isMine: false, people: []),
            ChatReaction(emoji: "❤️", count: 2, isMine: true, people: [Self.me, Self.ana, Self.ana]),
        ], me: Self.me, countdown: false)
        #expect(list.groups.map(\.emoji) == ["❤️"])
        #expect(list.rows.map(\.person.name) == ["Abe", "Ana Reyes"])
    }

    @Test func spokenNamesTheAnswer() {
        let row = ChatReactors.Row(person: Self.ana, emoji: "👍", isMine: false)
        #expect(ChatReactors.spoken(row, title: CountdownWording.capsule(.going)) == "Ana Reyes, \(CountdownWording.capsule(.going))")
        #expect(ChatReactors.spoken(row, title: nil) == "Ana Reyes, 👍")
    }

    /// The filter (reaction-details): only with two kinds or more; All shows every group, an
    /// emoji its own, a gone emoji falls back to All; each tab says its count.
    @Test func filterByEmojiWithCounts() {
        let one = ChatReactors([ChatReaction(emoji: "👍", count: 2, isMine: false, people: [Self.ana, Self.leo])], me: Self.me, countdown: false)
        #expect(!one.filters)
        let list = ChatReactors([
            ChatReaction(emoji: "👍", count: 3, isMine: true, people: [Self.leo, Self.ana]),
            ChatReaction(emoji: "❤️", count: 1, isMine: false, people: [Self.mia]),
        ], me: Self.me, countdown: false)
        #expect(list.filters)
        #expect(list.shown(nil).map(\.emoji) == ["👍", "❤️"])
        #expect(list.shown("❤️").map(\.emoji) == ["❤️"])
        #expect(list.shown("🔥").map(\.emoji) == ["👍", "❤️"])
        #expect(ChatReactors.spokenTab(nil, total: list.rows.count) == "\(MessagesWording.reactionsAll), 4")
        #expect(ChatReactors.spokenTab(list.groups[0], total: 4) == "👍, 3")
        // A countdown's tab names the answer.
        let countdown = ChatReactors([
            ChatReaction(emoji: "👍", count: 1, isMine: false, people: [Self.ana]),
            ChatReaction(emoji: "⏳", count: 1, isMine: false, people: [Self.leo]),
        ], me: Self.me, countdown: true)
        #expect(ChatReactors.spokenTab(countdown.groups[1], total: 2) == "\(CountdownWording.capsule(.late)), 1")
    }

    /// The read named nobody (owner, 2026-12-19: a tap did nothing): the card still opens, with
    /// the chips' emoji and counts, the user's own row first, the rest as one row.
    @Test func countsWhenNobodyIsNamed() {
        let reactions = [
            ChatReaction(emoji: "❤️", count: 2, isMine: false),
            ChatReaction(emoji: "👍", count: 3, isMine: true),
            ChatReaction(emoji: "😂", count: 0, isMine: false),
        ]
        let list = ChatReactors.counts(reactions, me: Self.me, countdown: false)
        #expect(list.groups.map(\.emoji) == ["👍", "❤️"])
        #expect(list.rows.map(\.person.name) == ["Abe", MessagesWording.reactionsUnnamed(2), MessagesWording.reactionsUnnamed(2)])
        #expect(list.rows.map(\.isMine) == [true, false, false])
        #expect(list.filters)
        // The filter's counts are the chips': All 5, 👍 3, ❤️ 2.
        #expect(list.groups.map(\.count) == [3, 2] && list.count == 5)
        #expect(ChatReactors.spokenTab(list.groups[0], total: list.count) == "👍, 3")
        #expect(Set(list.rows.map(\.id)).count == list.rows.count)
        #expect(ChatReactors.counts([ChatReaction(emoji: "👍", count: 1, isMine: true)], me: Self.me, countdown: false).rows.count == 1)
        #expect(ChatReactors.counts([], me: Self.me, countdown: false).isEmpty)
        // A countdown keeps its order and words.
        let countdown = ChatReactors.counts([
            ChatReaction(emoji: "👎", count: 1, isMine: false), ChatReaction(emoji: "👍", count: 1, isMine: false),
        ], me: Self.me, countdown: true)
        #expect(countdown.groups.map(\.title) == [CountdownWording.capsule(.going), CountdownWording.capsule(.out)])
    }

    /// Someone with neither a name nor a username here: a word, never a blank row.
    @Test func aBlankNameReadsSomeone() {
        let gone = ChatPerson(id: UUID(), name: " ", handle: "")
        let list = ChatReactors([ChatReaction(emoji: "👍", count: 1, isMine: false, people: [gone])], me: Self.me, countdown: false)
        #expect(list.rows.map(\.person.name) == [MessagesWording.reactionsUnnamed(1)])
    }
}
