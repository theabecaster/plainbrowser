import BrowserCore
import Foundation

/// The emoji the person reacted with, and when: what the quick row adapts to
/// (any-emoji-reactions, owner 2026-12-19; `FixedChoices.messagesReactionHalfLife`). Account data:
/// kept in the account's settings record as `reaction_uses` (protocol §9B), sealed, so the row
/// follows the person to a new phone and the server never reads it.
///
/// Merging is a union of times, then the same cut (the newest uses per emoji, the emoji used
/// last): idempotent and commutative, so a write put on the record twice changes nothing. The cut
/// makes it not quite associative, so each phone reads the record's value with only its own
/// unsent uses on top (`MessagesEngine.adoptReactionUses`), never a union it kept itself.
public struct ReactionUses: Sendable, Equatable {
    /// Each emoji's uses, seconds since 1970, newest first, each once.
    public private(set) var times: [String: [UInt64]]

    public init(_ times: [String: [UInt64]] = [:]) {
        self.times = Self.cut(times.reduce(into: [:]) { out, pair in
            guard let emoji = ReactionEmoji.single(pair.key) else { return }
            out[emoji, default: []] += pair.value
        })
    }

    /// From the record's JSON (`reaction_uses`): anything that is not an emoji and its seconds is
    /// skipped, never the whole value. A time must be whole seconds, not a boolean, not negative,
    /// and not more than a day ahead of `now` (one from the far future would never fade).
    public init(json: Any?, now: UInt64 = UInt64(Date().timeIntervalSince1970)) {
        guard let object = json as? [String: Any] else {
            self.init()
            return
        }
        let latest = now + 86_400
        var raw: [String: [UInt64]] = [:]
        for (emoji, list) in object {
            raw[emoji] = ((list as? [Any]) ?? []).compactMap { value -> UInt64? in
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
                let d = n.doubleValue
                guard d >= 0, d.rounded() == d, d <= Double(latest) else { return nil }
                return UInt64(d)
            }
        }
        self.init(raw)
    }

    /// For the record's JSON.
    public var json: [String: [UInt64]] { times }

    public var isEmpty: Bool { times.isEmpty }

    /// A reaction with `emoji` at `seconds`.
    public mutating func note(_ emoji: String, at seconds: UInt64) {
        guard let emoji = ReactionEmoji.single(emoji) else { return }
        var all = times
        all[emoji, default: []].append(seconds)
        times = Self.cut(all)
    }

    public mutating func merge(_ other: ReactionUses) {
        var all = times
        for (emoji, list) in other.times { all[emoji, default: []] += list }
        times = Self.cut(all)
    }

    /// These uses without `other`'s (the ones a write put on the record).
    public func removing(_ other: ReactionUses) -> ReactionUses {
        var left = times
        for (emoji, list) in other.times {
            let gone = Set(list)
            left[emoji] = left[emoji]?.filter { !gone.contains($0) }
        }
        return ReactionUses(left)
    }

    public func merged(_ other: ReactionUses) -> ReactionUses {
        var out = self
        out.merge(other)
        return out
    }

    private static func cut(_ all: [String: [UInt64]]) -> [String: [UInt64]] {
        let each = all.compactMapValues { list -> [UInt64]? in
            let newest = Array(Set(list).sorted(by: >).prefix(FixedChoices.messagesReactionUsesPerEmoji))
            return newest.isEmpty ? nil : newest
        }
        guard each.count > FixedChoices.messagesReactionEmojiKept else { return each }
        let kept = each.sorted { a, b in a.value[0] != b.value[0] ? a.value[0] > b.value[0] : a.key < b.key }
            .prefix(FixedChoices.messagesReactionEmojiKept)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    // MARK: The quick row

    /// The score of an emoji's uses at `now`: each worth 1 when new, half that every half-life.
    public func score(_ emoji: String, now: UInt64) -> Double {
        (times[emoji] ?? []).reduce(0) { sum, t in
            let age = now > t ? Double(now - t) : 0
            return sum + pow(0.5, age / FixedChoices.messagesReactionHalfLife)
        }
    }

    /// The row the message menu and the double tap show: as many emoji as `defaults`, by the rule
    /// in `FixedChoices.messagesReactionHalfLife`. Defaults that stay keep their slots; each
    /// newcomer takes a slot a default left, the best newcomer the leftmost.
    /// `count`: fewer slots than defaults (the message menu holds five and the emoji button): the
    /// same rule, the lowest-ranked of the six left out, the rest in their row order.
    public func quickRow(defaults: [String] = FixedChoices.messagesQuickReactions, count: Int? = nil, now: UInt64) -> [String] {
        var totals: [String: Double] = [:]
        for (i, emoji) in defaults.enumerated() {
            totals[emoji] = FixedChoices.messagesReactionDefaultWeight - FixedChoices.messagesReactionDefaultStep * Double(i) + score(emoji, now: now)
        }
        for emoji in times.keys where totals[emoji] == nil { totals[emoji] = score(emoji, now: now) }
        let place = Dictionary(defaults.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let ranked = totals.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            let pa = place[a.key] ?? .max, pb = place[b.key] ?? .max
            if pa != pb { return pa < pb }
            let ta = times[a.key]?.first ?? 0, tb = times[b.key]?.first ?? 0
            if ta != tb { return ta > tb }
            return a.key < b.key
        }.prefix(min(count ?? defaults.count, defaults.count)).map(\.key)
        let chosen = Set(ranked)
        var newcomers = ranked.filter { place[$0] == nil }.makeIterator()
        return defaults.compactMap { chosen.contains($0) ? $0 : newcomers.next() }
    }

    /// Both rows: the double tap's card (six) and the message menu's (`messagesMenuQuickReactions`).
    public func quickReactions(now: UInt64) -> QuickReactions {
        QuickReactions(row: quickRow(now: now), menu: quickRow(count: FixedChoices.messagesMenuQuickReactions, now: now))
    }

    /// The row with the person's own reaction on this message in it: one that is not in the row
    /// takes the last slot, so it shows picked and a tap takes it back.
    public static func row(_ row: [String], showing mine: String?) -> [String] {
        guard let mine, !row.isEmpty, !row.contains(mine) else { return row }
        return row.dropLast() + [mine]
    }
}

/// The quick reactions as shown: the double tap's card holds six, the message menu five (UIKit's
/// menu is about 250 pt wide: six small emoji and the emoji button do not fit, the button was cut
/// off). Both follow the same rule; the menu leaves out the six's lowest-ranked.
public struct QuickReactions: Sendable, Equatable {
    public var row: [String]
    public var menu: [String]

    public init(row: [String], menu: [String]) {
        self.row = row
        self.menu = menu
    }

    public static let defaults = ReactionUses().quickReactions(now: 0)
}
