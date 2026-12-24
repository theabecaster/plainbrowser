import BrowserCore
import Foundation

// The rules of Messages' safety screens as plain values (docs/messages-moderation.md §3, §5.1,
// §7.4): the report categories, which messages a report sends, the note's normal form, the ban
// rules' titles and the words for the server's limits. No UIKit, so `swift test` runs them.

/// The report categories, in the app's words. The raw value is the manifest's `category`
/// (moderation §3).
nonisolated public enum ReportCategory: Int, CaseIterable, Identifiable, Sendable {
    case childSafety = 1, threats, harassment, spam, other

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .childSafety: String(localized: "Child safety")
        case .threats: String(localized: "Threats or self-harm")
        case .harassment: String(localized: "Harassment or unwanted sexual content")
        case .spam: String(localized: "Spam or scam")
        case .other: String(localized: "Something else")
        }
    }
}

/// The nine rules of "What is not allowed in Plain Messages" (moderation §3), by number. The ban
/// notice names the rule (§7.4).
nonisolated public enum MessagesRule {
    public static func title(_ number: Int) -> String? {
        switch number {
        case 1: String(localized: "Child safety")
        case 2: String(localized: "Threats and violence")
        case 3: String(localized: "Harassment")
        case 4: String(localized: "Private images and information")
        case 5: String(localized: "Sexual content sent to people who did not ask for it")
        case 6: String(localized: "Spam and scams")
        case 7: String(localized: "Illegal goods and services")
        case 8: String(localized: "Pretending to be someone else")
        case 9: String(localized: "Getting around Plain's limits or a ban")
        // Site Comments' own two (docs/messages-moderation.md: public comments only).
        case 10: String(localized: "Others' work")
        case 11: String(localized: "Explicit content in public")
        default: nil
        }
    }
}

/// One message a report could send: a message this device received and keeps evidence for
/// (storage D6). Own messages are never items: they were not sealed to the reporter, so they
/// could not be verified (protocol §12).
nonisolated public struct ReportCandidate: Identifiable, Hashable, Sendable {
    public let id: String
    public let senderID: String
    public let sentAt: Date
    /// The report items it becomes: its envelope and one per applied edit (protocol §12).
    public let items: Int

    public init(id: String, senderID: String, sentAt: Date, items: Int = 1) {
        self.id = id
        self.senderID = senderID
        self.sentAt = sentAt
        self.items = max(1, items)
    }
}

/// Which messages a report sends (moderation §5.1): the reporter's chosen ones, and up to 20 around
/// each as context (10 before, 10 after). Counted in items, as the server counts them: an edited
/// message is its envelope plus one per edit. At most 10 chosen items from at most 5 people, 40
/// context items, so at most 50 in all. Shown in full before Send, so the reporter sees exactly
/// what goes.
nonisolated public struct ReportSelection: Equatable, Sendable {
    /// Oldest first.
    public let candidates: [ReportCandidate]
    /// Oldest first, the order sent.
    public private(set) var chosen: [String] = []
    /// The last chosen message can't be unchosen: a report needs one. False when the report has
    /// other evidence (a People Nearby profile, report-gaps): every message may go.
    public let keepsOne: Bool

    public init(candidates: [ReportCandidate], chosen: [String], keepsOne: Bool = true) {
        self.candidates = candidates.sorted { ($0.sentAt, $0.id) < ($1.sentAt, $1.id) }
        self.keepsOne = keepsOne
        for id in chosen { _ = toggle(id) }
    }

    public enum Refusal: Equatable, Sendable { case tooManyMessages, tooManyPeople, notReportable }

    /// Chooses or unchooses a message. The last chosen message can't be unchosen: a report needs
    /// one (the sheet's Cancel is the way out).
    @discardableResult
    public mutating func toggle(_ id: String) -> Refusal? {
        if let index = chosen.firstIndex(of: id) {
            guard chosen.count > 1 || !keepsOne else { return .notReportable }
            chosen.remove(at: index)
            return nil
        }
        guard let candidate = candidates.first(where: { $0.id == id }) else { return .notReportable }
        guard chosenItems + candidate.items <= FixedChoices.messagesReportChosenMax else { return .tooManyMessages }
        let people = Set(reportedAccountIDs).union([candidate.senderID])
        guard people.count <= FixedChoices.messagesReportAccountsMax else { return .tooManyPeople }
        chosen.append(id)
        let order = Dictionary(uniqueKeysWithValues: candidates.enumerated().map { ($1.id, $0) })
        chosen.sort { order[$0, default: 0] < order[$1, default: 0] }
        return nil
    }

    public func isChosen(_ id: String) -> Bool { chosen.contains(id) }

    private var chosenItems: Int { chosen.reduce(0) { sum, id in sum + (candidates.first { $0.id == id }?.items ?? 1) } }

    /// The senders of the chosen messages, sorted (the manifest's order) and unique.
    public var reportedAccountIDs: [String] {
        let ids = Set(chosen.compactMap { id in candidates.first { $0.id == id }?.senderID })
        return ids.sorted()
    }

    /// The context messages, oldest first: within `reportContextEachSide` places of a chosen one,
    /// the nearest kept while their items fit in `reportContextMax`.
    public var context: [String] {
        let chosenIndexes = candidates.indices.filter { chosen.contains(candidates[$0].id) }
        guard !chosenIndexes.isEmpty else { return [] }
        var distance: [Int: Int] = [:]
        for c in chosenIndexes {
            let side = FixedChoices.messagesReportContextEachSide
            for i in max(0, c - side)...min(candidates.count - 1, c + side) where !chosenIndexes.contains(i) {
                distance[i] = min(distance[i] ?? .max, abs(i - c))
            }
        }
        var kept: [Int] = []
        var items = 0
        for (index, _) in distance.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }) {
            guard items + candidates[index].items <= FixedChoices.messagesReportContextMax else { continue }
            items += candidates[index].items
            kept.append(index)
        }
        return kept.sorted().map { candidates[$0].id }
    }

    /// Every message that goes, oldest first: the preview's rows.
    public var sent: [String] {
        let all = Set(chosen).union(context)
        return candidates.map(\.id).filter(all.contains)
    }
}

/// The note's normal form (moderation §5.1): escaped line breaks and tabs become spaces, every character the
/// owner's tool would escape (C0 and C1 controls, bidi controls, U+FEFF) goes, white space at
/// either end goes, and it is cut to 280 scalars and 1,120 UTF-8 bytes. Nothing else changes,
/// and no Unicode normalization form: the device signs these exact bytes.
nonisolated public enum ReportNote {
    public static func escaped(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0..<0x20, 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: true
        default: false
        }
    }

    public static func normalize(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            // Escaped breaks become a space, so words stay apart; U+2028 and U+2029 are not
            // escaped and stay as typed.
            case "\n", "\r", "\t", "\u{85}": scalars.append(" ")
            default: if !escaped(scalar) { scalars.append(scalar) }
            }
        }
        var result = trimmed(scalars)
        // Cut by scalars, then by bytes, never inside a scalar; then trim again, since a cut can
        // leave a space at the end.
        if result.count > FixedChoices.messagesReportNoteScalars {
            result = String.UnicodeScalarView(result.prefix(FixedChoices.messagesReportNoteScalars))
        }
        while String(result).utf8.count > FixedChoices.messagesReportNoteBytes { result.removeLast() }
        return String(trimmed(result))
    }

    private static func trimmed(_ scalars: String.UnicodeScalarView) -> String.UnicodeScalarView {
        var view = Substring.UnicodeScalarView(scalars)
        while let first = view.first, first.properties.isWhitespace { view.removeFirst() }
        while let last = view.last, last.properties.isWhitespace { view.removeLast() }
        return String.UnicodeScalarView(view)
    }
}

/// What the server's limits say to the person (moderation §4.1, §5.2 step 4; wire §14 `429`).
/// Sends never show a limit: the outbox waits and the message shows "Waiting to send".
nonisolated public enum MessagesLimit: Sendable {
    case reports, requests, groups, groupAdds, lookups

    /// The words for a `429 rate_limited` with `retry_after_s`.
    public func message(retryAfter seconds: TimeInterval) -> String {
        switch self {
        // The spec's words: a report's day ends at midnight UTC, close enough to "tomorrow".
        case .reports: String(localized: "You can send more reports tomorrow. You can still block.")
        case .requests: String(localized: "You can message more new people \(Self.when(seconds)).")
        case .groups: String(localized: "You can create more groups \(Self.when(seconds)).")
        case .groupAdds: String(localized: "You can add more people \(Self.when(seconds)).")
        case .lookups: String(localized: "Too many searches. Try again \(Self.when(seconds)).")
        }
    }

    /// "in a minute", "in 12 minutes", "in 3 hours": always rounded up, so the promise holds. Each
    /// is a whole phrase ("en un minuto"), so the sentence around it reads in any language.
    static func when(_ seconds: TimeInterval) -> String {
        let minutes = Int((max(seconds, 1) / 60).rounded(.up))
        if minutes <= 1 { return String(localized: "in a minute") }
        if minutes < 60 { return String(localized: "in \(minutes) minutes") }
        let hours = Int((Double(minutes) / 60).rounded(.up))
        return hours == 1 ? String(localized: "in an hour") : String(localized: "in \(hours) hours")
    }
}
