import Foundation
import MessagesCore

/// The words of countdowns (docs/research/chat-timer-plan.md §4.1). Plain's style: short, plain,
/// every word earns its place; no hints.
nonisolated public enum CountdownWording {
    /// A preset as the menus and the line old builds read say it: "5 min", "1 hour".
    public static func duration(_ seconds: Int) -> String {
        let minutes = seconds / 60
        if minutes >= 60, minutes % 60 == 0 { return minutes == 60 ? String(localized: "1 hour") : String(localized: "\(minutes / 60) hours") }
        return String(localized: "\(minutes) min")
    }

    /// What a countdown sent with nothing typed says, on every phone: "On in 20 min".
    public static func emptyText(_ seconds: Int) -> String { String(localized: "On in \(duration(seconds))") }

    public static let countdown = String(localized: "Countdown")
    public static let now = String(localized: "Now")
    public static let addFive = String(localized: "+5 Min")
    public static let cancel = String(localized: "Cancel Countdown")
    public static let nudge = String(localized: "Nudge")
    public static let answers = String(localized: "Answers")
    public static let removeCountdown = String(localized: "Remove Countdown")
    public static let endedAnnouncement = String(localized: "Countdown ended")
    /// The change messages' words (what every phone, old builds too, reads).
    public static let addedFive = String(localized: "+5 min")
    public static let cancelled = String(localized: "Cancelled the countdown")

    public static func answer(_ a: CountdownAnswer) -> String {
        switch a {
        case .going: String(localized: "I'm in")
        case .late: String(localized: "Late")
        case .out: String(localized: "Can't")
        }
    }

    /// The word on an answer button, after its emoji (owner, 2026-12-16, countdown-answers-clear:
    /// "👍 I'm in", "⏳ Late", "👎 Can't"). The app is English for now; the Spanish words wait in
    /// each comment for the catalog pass (docs/decisions.md, "Countdown answers you can see").
    public static func capsule(_ a: CountdownAnswer) -> String {
        switch a {
        case .going: String(localized: "I'm in", comment: "Countdown answer button. es: Voy")
        case .late: String(localized: "Late", comment: "Countdown answer button. es: Tarde")
        case .out: String(localized: "Can't", comment: "Countdown answer button. es: No puedo")
        }
    }

    /// Someone else's answer said after their name ("Ana Reyes: In"): the short word, as the
    /// chips' answers were always said (the buttons say "I'm in", which is the user's own voice).
    static func spokenShort(_ a: CountdownAnswer) -> String {
        switch a {
        case .going: String(localized: "In", comment: "Someone's countdown answer to VoiceOver. es: Va")
        case .late: String(localized: "Late", comment: "es: Tarde")
        case .out: String(localized: "Can't", comment: "es: No puede")
        }
    }

    /// The emoji on an answer button: the reaction the answer becomes (answers-as-reactions), so
    /// the button shows what tapping it makes. VoiceOver never says it.
    public static func emoji(_ a: CountdownAnswer) -> String { a.emoji }

    /// The one-time line over the first countdown a person can answer (owner, 2026-12-16): who
    /// started it (first name) and that the buttons are theirs to tap.
    public static func intro(sender: String) -> String {
        let first = sender.split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty
            ? String(localized: "A countdown started. Tap one to answer.", comment: "es: Empezó una cuenta atrás. Toca una para responder.")
            : String(localized: "\(first) started a countdown. Tap one to answer.", comment: "es: <nombre> inició una cuenta atrás. Toca una para responder.")
    }

    /// VoiceOver's name for the three buttons together: "Answer to Ana's countdown".
    public static func answersGroup(sender: String) -> String {
        let first = sender.split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty
            ? String(localized: "Answer to the countdown", comment: "es: Respuesta a la cuenta atrás")
            : String(localized: "Answer to \(first)'s countdown", comment: "es: Respuesta a la cuenta atrás de <nombre>")
    }

    /// Why Countdown is dimmed in the composer, as its menu's second line (owner, 2026-12-15):
    /// whose countdown runs here and its time left, "Ana · 18:32 left" (their first name), or
    /// "18:32 left" when the name is not known yet.
    public static func othersRunning(name: String, remaining: TimeInterval) -> String {
        let time = clock(remaining)
        let first = name.split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty ? String(localized: "\(time) left") : String(localized: "\(first) · \(time) left")
    }

    /// The time left on the bubble: "18:42", "1:05:00" above an hour.
    public static func clock(_ remaining: TimeInterval) -> String {
        let total = max(0, Int(remaining.rounded(.up)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// VoiceOver (§14 A1): "Countdown, 18 minutes left"; "Now"; "Ended"; "Cancelled".
    public static func spoken(_ c: ChatCountdown, at now: Date) -> String {
        if c.phase == .cancelled { return String(localized: "Countdown cancelled") }
        if c.phase == .replaced { return String(localized: "Countdown replaced") }
        if c.isNow(at: now) { return String(localized: "Countdown, now") }
        guard c.isRunning(at: now) else { return String(localized: "Countdown ended") }
        let left = c.end.timeIntervalSince(now)
        if left < 60 { return String(localized: "Countdown, less than a minute left") }
        let minutes = Int((left / 60).rounded(.up))
        return minutes == 1 ? String(localized: "Countdown, 1 minute left") : String(localized: "Countdown, \(minutes) minutes left")
    }

    /// VoiceOver's value for this account's answer: "Your answer: I'm in".
    public static func yourAnswer(_ a: CountdownAnswer) -> String { String(localized: "Your answer: \(answer(a))") }

    /// The settled record under the text: "Ended 9:20 PM · Ana, Leo in".
    public static func record(_ c: ChatCountdown) -> String {
        let time = c.end.formatted(date: .omitted, time: .shortened)
        let going = c.answers.filter { $0.answer == .going }.map(\.person.name)
        switch c.phase {
        case .cancelled: return String(localized: "Cancelled")
        case .replaced: return String(localized: "Replaced")
        default:
            let ended = String(localized: "Ended \(time)")
            return going.isEmpty ? ended : ended + " · " + going.joined(separator: ", ") + " " + String(localized: "in")
        }
    }

    /// The answers to VoiceOver, by name, each once: "Ana Reyes: In, Leo Park: Late" (the user's
    /// own is said apart, "Your answer: I'm in"). On screen the 👍, ⏳ and 👎 chips say it
    /// (answers-as-reactions, owner 2026-12-15).
    public static func answersByName(_ c: ChatCountdown) -> String {
        c.answers.filter { !$0.isMe }.map { "\($0.person.name): \(spokenShort($0.answer))" }.joined(separator: ", ")
    }

    /// The answers row to VoiceOver: "Ana and Leo in, Sam late".
    public static func answersSpoken(_ c: ChatCountdown) -> String {
        var parts: [String] = []
        for a in CountdownAnswer.allCases {
            // The user's own is said apart ("Your answer: I'm in"), never by their name.
            let names = c.answers.filter { $0.answer == a && !$0.isMe }.map(\.person.name)
            guard !names.isEmpty else { continue }
            let list = ListFormatter.localizedString(byJoining: names)
            switch a {
            case .going: parts.append(String(localized: "\(list) in"))
            case .late: parts.append(String(localized: "\(list) late"))
            case .out: parts.append(String(localized: "\(list) can't"))
            }
        }
        return parts.joined(separator: ", ")
    }
}

/// What a countdown's VoiceOver actions ask the conversation to do (§14 A2).
nonisolated enum CountdownCellAction: Hashable, Sendable {
    case answer(CountdownAnswer)
    case extend, cancel, nudge, answers
}
