import Foundation
import MessagesCore

/// Who reacted to a message with what: what the reactions' card lists (a tap on a message's
/// reactions). One list for every message: on a countdown the same rows read as its answers, the
/// 👍, ⏳ and 👎 of each person under "In", "Late" and "Can't".
///
/// Order, stable while the card is open: the reactions in the order of the chips (the first
/// reaction of each emoji first), the user's own reaction's group first; inside a group, the user
/// first, then everyone else by when they reacted. On a countdown the answers come first, In,
/// Late, Can't, then any other reaction.
nonisolated struct ChatReactors: Equatable {
    struct Row: Equatable, Identifiable {
        /// The user's own row has the user's own id.
        var person: ChatPerson
        var emoji: String
        var isMine: Bool
        var id: String { "\(person.id.uuidString)|\(emoji)" }
    }

    struct Group: Equatable, Identifiable {
        var emoji: String
        /// The countdown's word for it ("In", "Late", "Can't"); nil for a reaction.
        var title: String?
        var rows: [Row]
        /// People counted beyond the rows: the counts-only card's one row for "3 people" stands
        /// for 3, so the filter's counts stay the chips'.
        var extra = 0
        var id: String { emoji }
        /// How many reacted with it, as the chips say.
        var count: Int { rows.count + extra }
    }

    var groups: [Group]

    /// Everyone in the card, in order.
    var rows: [Row] { groups.flatMap(\.rows) }
    /// How many reacted in all, as the chips say (the filter's All).
    var count: Int { groups.reduce(0) { $0 + $1.count } }
    var isEmpty: Bool { groups.isEmpty }

    /// The card's filter by emoji (All, then each emoji with its count, as Apple's Messages
    /// has): only where there are two kinds or more; with one, the one tab would say what the
    /// list already says.
    var filters: Bool { groups.count > 1 }

    /// The groups a filter shows: `emoji` nil (All), or one that is gone, shows every group.
    func shown(_ emoji: String?) -> [Group] {
        guard let emoji, let group = groups.first(where: { $0.emoji == emoji }) else { return groups }
        return [group]
    }

    init(groups: [Group]) { self.groups = groups }

    /// The card's list for `reactions` (a message's, as the chips show them). `me`: the user, for
    /// their own row. `countdown`: the message is a countdown.
    init(_ reactions: [ChatReaction], me: ChatPerson, countdown: Bool) {
        var groups: [Group] = []
        for reaction in reactions {
            var rows: [Row] = []
            if reaction.isMine { rows.append(Row(person: me, emoji: reaction.emoji, isMine: true)) }
            var seen: Set<UUID> = [me.id]
            for person in reaction.people where seen.insert(person.id).inserted {
                // Someone with neither a name nor a username here (an account gone): never a blank row.
                var named = person
                if named.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { named.name = MessagesWording.reactionsUnnamed(1) }
                rows.append(Row(person: named, emoji: reaction.emoji, isMine: false))
            }
            guard !rows.isEmpty else { continue }
            groups.append(Self.group(reaction.emoji, rows: rows, countdown: countdown))
        }
        self.groups = Self.ordered(groups, countdown: countdown)
    }

    /// The card when the read names nobody (the store has no one for this message): the chips'
    /// emoji and counts, the user's own row, and the rest as "3 people". Never an empty card
    /// while the message shows reactions.
    static func counts(_ reactions: [ChatReaction], me: ChatPerson, countdown: Bool) -> ChatReactors {
        var groups: [Group] = []
        for reaction in reactions where reaction.count > 0 {
            var rows: [Row] = []
            if reaction.isMine { rows.append(Row(person: me, emoji: reaction.emoji, isMine: true)) }
            let others = reaction.count - rows.count
            if others > 0 {
                // One row for them all; its id is the emoji's (`Row.id`), so it never meets a person's.
                let unnamed = ChatPerson(id: Self.unnamed, name: MessagesWording.reactionsUnnamed(others), handle: "")
                rows.append(Row(person: unnamed, emoji: reaction.emoji, isMine: false))
            }
            guard !rows.isEmpty else { continue }
            var made = group(reaction.emoji, rows: rows, countdown: countdown)
            made.extra = max(0, others - 1)
            groups.append(made)
        }
        return ChatReactors(groups: ordered(groups, countdown: countdown))
    }

    /// The people the store cannot name, as one row.
    static let unnamed = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private static func group(_ emoji: String, rows: [Row], countdown: Bool) -> Group {
        let answer = countdown ? CountdownAnswer.allCases.first { $0.emoji == emoji } : nil
        return Group(emoji: emoji, title: answer.map(CountdownWording.capsule), rows: rows)
    }

    private static func ordered(_ groups: [Group], countdown: Bool) -> [Group] {
        var groups = groups
        if countdown {
            // In, Late, Can't, then the rest as they came.
            let rank = { (g: Group) in CountdownAnswer.allCases.firstIndex { $0.emoji == g.emoji } ?? CountdownAnswer.allCases.count }
            groups = groups.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        } else if let mine = groups.firstIndex(where: { $0.rows.first?.isMine == true }), mine > 0 {
            groups.insert(groups.remove(at: mine), at: 0)
        }
        return groups
    }

    /// What VoiceOver says for a filter's tab: "All, 12", "👍, 5", on a countdown "In, 3".
    static func spokenTab(_ group: Group?, total: Int) -> String {
        guard let group else { return "\(MessagesWording.reactionsAll), \(total)" }
        return "\(group.title ?? group.emoji), \(group.count)"
    }

    /// What VoiceOver says for a row: "You, 👍", "Ana Reyes, In".
    static func spoken(_ row: Row, title: String?) -> String {
        let who = row.isMine ? String(localized: "You") : row.person.name
        return "\(who), \(title ?? row.emoji)"
    }
}
