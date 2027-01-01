import Foundation

// Plain Team's answers in a report (docs/messages-moderation.md §5.1). They are not messages: the
// help chat keeps them, so the report sheet gives the engine what it showed.

public struct ReportedAnswer: Sendable, Equatable {
    /// As `MessageItem.id`: lowercased, the help log entry's own.
    public let id: String
    /// The words on screen, within what an answer may hold (`fitting`).
    public let text: String
    /// Shown as AI; otherwise as Automatic.
    public let ai: Bool
    public let shownAt: Date
    /// The signed envelope it came in; nil for a line the app made itself.
    public let evidence: Data?

    public init(id: String, text: String, ai: Bool, shownAt: Date, evidence: Data?) {
        self.id = id
        self.text = Self.fitting(text)
        self.ai = ai
        self.shownAt = shownAt
        self.evidence = evidence
    }

    /// The longest answer Plain Team gives.
    public static let maxScalars = 1000

    /// By an answer's own rules, so what the sheet shows is exactly what goes.
    static func fitting(_ text: String) -> String {
        let clean = MessageText.sanitized(text)
        guard clean.unicodeScalars.count > maxScalars else { return clean }
        return String(String.UnicodeScalarView(clean.unicodeScalars.prefix(maxScalars)))
    }

    /// The body of an answer no envelope proves. The person's question is never among its members.
    public var shownBody: Data { TeamBodies.json(["t": "team_shown", "v": 1, "text": text, "ai": ai]) }

    /// A label of its own, so no real envelope of the person's passes as a shown answer, nor a
    /// shown answer as an envelope.
    public static func signedBytes(header: Data) -> Data {
        var w = ByteWriter(capacity: 16 + header.count)
        w.label("plain.shown.v1")
        w.bytes(header)
        return w.data
    }
}

/// An answer's signed envelope lives in the help log for 30 days, like any message's evidence.
public enum TeamLogEvidence {
    public static let keep: TimeInterval = 30 * 24 * 3600

    /// Nil when nothing expired.
    static func expired(in log: Data, now: Date) -> Data? {
        guard var file = (try? JSONSerialization.jsonObject(with: log)) as? [String: Any],
              var entries = file["entries"] as? [[String: Any]] else { return nil }
        var dropped = false
        for i in entries.indices where entries[i]["evidence"] != nil {
            // `JSONEncoder` writes a date as seconds since the reference date. One that does not
            // read keeps nothing.
            if let date = (entries[i]["date"] as? NSNumber)?.doubleValue, now.timeIntervalSinceReferenceDate - date < keep { continue }
            entries[i]["evidence"] = nil
            dropped = true
        }
        guard dropped else { return nil }
        file["entries"] = entries
        return try? JSONSerialization.data(withJSONObject: file)
    }
}
