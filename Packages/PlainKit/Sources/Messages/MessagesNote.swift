import Foundation
import MessagesCore

/// A note sent with a link or a shared text, as one message's text (review M7): the link (or the
/// shared text) is kept whole and the note is cut to the room left, at a character's end, so a
/// long note never cuts the link. Send in Plain and the share extension say when the note was cut.
public enum MessagesNote {
    /// `note`, a new line, then `tail`, within the text limit (`MessagesRules.maxTextScalars`,
    /// counted after the cleaning the engine does). `tail` is cut only when it alone is over.
    /// - Returns: the text, and whether the note lost anything.
    public static func join(_ note: String, _ tail: String, limit: Int = MessagesRules.maxTextScalars) -> (text: String, noteCut: Bool) {
        let tail = BodyEncoder.clean(tail)
        let note = BodyEncoder.clean(note).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return (prefix(tail, scalars: limit), false) }
        guard !tail.isEmpty else {
            let fitted = prefix(note, scalars: limit)
            return (fitted, fitted.unicodeScalars.count < note.unicodeScalars.count)
        }
        let room = limit - tail.unicodeScalars.count - 1
        let fitted = room > 0 ? prefix(note, scalars: room).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let cut = fitted.unicodeScalars.count < note.unicodeScalars.count
        return (fitted.isEmpty ? prefix(tail, scalars: limit) : fitted + "\n" + tail, cut)
    }

    /// How many scalars a note may have beside `tail`.
    public static func room(beside tail: String, limit: Int = MessagesRules.maxTextScalars) -> Int {
        let tail = BodyEncoder.clean(tail)
        return tail.isEmpty ? limit : max(0, limit - tail.unicodeScalars.count - 1)
    }

    /// The longest start of `text` with at most `scalars` Unicode scalars that ends on a whole
    /// character (an emoji or an accented letter is never split).
    public static func prefix(_ text: String, scalars: Int) -> String {
        guard text.unicodeScalars.count > scalars else { return text }
        var count = 0
        var end = text.startIndex
        for index in text.indices {
            let next = text.index(after: index)
            count += text[index..<next].unicodeScalars.count
            guard count <= scalars else { break }
            end = next
        }
        return String(text[..<end])
    }
}
