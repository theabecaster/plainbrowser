import Foundation

/// The words of one dictation, across its pauses. The recogniser's results replace each other while
/// someone speaks; after a pause it can start over with only the new words (reported on iOS 17 and
/// 18), or run on with all of them. Either way the words said before the pause stay. In doubt they
/// stay too: a word shown twice can be deleted, one that is gone was spoken for nothing.
public nonisolated struct DictationTranscript: Sendable, Equatable {
    /// What the recognisers before this one heard: nothing changes it.
    private var kept = ""
    /// One utterance, and when it ended in the recogniser's audio, where that is said.
    private struct Utterance: Equatable {
        var text = ""
        var end: TimeInterval?
    }
    /// This recogniser's utterances that are over.
    private var utterances: [Utterance] = []
    /// The utterance being heard.
    private var current = Utterance()

    public init() {}

    public var text: String { Self.join([kept] + utterances.map(\.text) + [current.text]) }

    /// The words alone, with no case or punctuation: what changes when a word is new.
    public var words: [String] { Self.words(text) }

    /// A result. `endsUtterance`: the recogniser marked it as the end of an utterance.
    /// `afterPause`: it came `FixedChoices.dictationPause` or more after the last new word.
    /// `span`: when its words were said, in the recogniser's audio, where it gives times.
    public mutating func hear(
        _ next: String, endsUtterance: Bool = false, afterPause: Bool = false, span: ClosedRange<TimeInterval>? = nil
    ) {
        let next = next.trimmingCharacters(in: .whitespacesAndNewlines)
        if !next.isEmpty {
            func isAfter(_ utterance: Utterance) -> Bool {
                if let span, let end = utterance.end { span.lowerBound >= end } else { false }
            }
            // No times this time, but the one it goes on from had them: it was placed then.
            let isPlaced = span == nil && current.end != nil && Self.runsOn(next, from: current.text)
            if !isPlaced, let first = utterances.indices.first(where: { index in
                !isAfter(utterances[index]) && Self.runsOn(next, from: Self.join(utterances[index...].map(\.text) + [current.text]))
            }) {
                // It repeats what is over, from that utterance on.
                utterances.removeSubrange(first...)
                current.end = nil
            } else if isAfter(current) || (afterPause && !Self.runsOn(next, from: current.text)) {
                settle()
            }
            current = Utterance(text: next, end: span?.upperBound ?? current.end)
        }
        if endsUtterance { settle() }
    }

    /// The recogniser ended and a new one goes on: it knows none of these words.
    public mutating func recogniserEnded() {
        kept = text
        utterances = []
        current = Utterance()
    }

    private mutating func settle() {
        guard !current.text.isEmpty else { return }
        utterances.append(current)
        current = Utterance()
    }

    /// `next` says the words of `earlier` again, corrected or with more after them: at least half
    /// of them in the same places, or more than half where it is shorter or all of them moved by
    /// one ("I am" to "I'm").
    private static func runsOn(_ next: String, from earlier: String) -> Bool {
        let next = words(next), earlier = words(earlier)
        guard !earlier.isEmpty else { return true }
        let same = zip(next, earlier).count { $0 == $1 } * 2
        if next.count >= earlier.count, same >= earlier.count { return true }
        let moved = max(zip(next.dropFirst(), earlier).count { $0 == $1 }, zip(next, earlier.dropFirst()).count { $0 == $1 }) * 2
        return max(same, moved) > earlier.count
    }

    /// Chinese, Japanese and Thai put no spaces between words: each character counts as one there.
    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "\u{2019}" }.flatMap { word in
            var parts: [String] = []
            var joins = false
            for character in word {
                let isAlone = hasNoSpaces(character)
                if joins, !isAlone { parts[parts.count - 1].append(character) } else { parts.append(String(character)) }
                joins = !isAlone
            }
            return parts
        }
    }

    private static func join(_ parts: [String]) -> String {
        parts.reduce(into: "") { text, part in
            guard let next = part.first else { return }
            if let last = text.last, !(hasNoSpaces(last) && hasNoSpaces(next)) { text += " " }
            text += part
        }
    }

    /// A character of a script written with no spaces between words, or its punctuation.
    private static func hasNoSpaces(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return switch scalar {
        // Thai and Lao; Myanmar; Khmer.
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF: true
        // Chinese and Japanese: punctuation, kana, ideographs, full-width forms (not Hangul, which has spaces).
        case 0x3000...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFF9F: true
        case 0x20000...0x3FFFF: true
        default: false
        }
    }
}
