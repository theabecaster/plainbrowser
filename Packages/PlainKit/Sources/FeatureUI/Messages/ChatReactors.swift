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
        var id: String { emoji }
    }

    var groups: [Group]

    /// Everyone in the card, in order.
    var rows: [Row] { groups.flatMap(\.rows) }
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
                rows.append(Row(person: person, emoji: reaction.emoji, isMine: false))
            }
            guard !rows.isEmpty else { continue }
            let answer = countdown ? CountdownAnswer.allCases.first { $0.emoji == reaction.emoji } : nil
            groups.append(Group(emoji: reaction.emoji, title: answer.map(CountdownWording.capsule), rows: rows))
        }
        if countdown {
            // In, Late, Can't, then the rest as they came.
            let rank = { (g: Group) in CountdownAnswer.allCases.firstIndex { $0.emoji == g.emoji } ?? CountdownAnswer.allCases.count }
            groups = groups.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        } else if let mine = groups.firstIndex(where: { $0.rows.first?.isMine == true }), mine > 0 {
            groups.insert(groups.remove(at: mine), at: 0)
        }
        self.groups = groups
    }

    /// What VoiceOver says for a filter's tab: "All, 12", "👍, 5", on a countdown "In, 3".
    static func spokenTab(_ group: Group?, total: Int) -> String {
        guard let group else { return "\(MessagesWording.reactionsAll), \(total)" }
        return "\(group.title ?? group.emoji), \(group.rows.count)"
    }

    /// What VoiceOver says for a row: "You, 👍", "Ana Reyes, In".
    static func spoken(_ row: Row, title: String?) -> String {
        let who = row.isMine ? String(localized: "You") : row.person.name
        return "\(who), \(title ?? row.emoji)"
    }
}
