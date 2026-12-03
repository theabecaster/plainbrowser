import Foundation

/// Reads the model's plain-text answer into a `SummaryDraft` (2026-12-03). Summaries are written
/// as text, not a generated type: Apple's permissive guardrails, meant for summarizing what the
/// user chose to read, apply only to text answers, and with a generated type the on-device model
/// refused ordinary news (docs/decisions.md). The instructions ask for `## Heading` lines and
/// `- point` lines, a search's points ending with `[1, 3]`. The reader is lenient about what the
/// model really writes: `## **Heading**`, `**Heading**`, `- - point`, `*`, `•` or `1.` bullets,
/// `[1][3]` citations, a line wrapped under its point.
public nonisolated enum SummaryText {
    /// What a finished answer is.
    public enum Ending: Sendable, Equatable {
        case summary(SummaryDraft)
        /// One short paragraph with no heading or point: the model's own refusal.
        case declined
        /// Nothing usable: no point at all (headings alone, or nothing written).
        case empty
    }

    /// The draft so far, for the screen while the answer streams. Prose before the first
    /// heading or point (a preamble, or a refusal on its way) is held back.
    public static func draft(from text: String) -> SummaryDraft {
        parse(text).draft
    }

    /// The finished answer, decided once the model stops.
    public static func ending(of text: String) -> Ending {
        let parsed = parse(text)
        if parsed.draft.hasPoints { return .summary(parsed.draft) }
        guard !parsed.structured else { return .empty }
        let paragraphs = parsed.prose.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return .empty }
        if paragraphs.count == 1, paragraphs[0].count < FixedChoices.summaryRefusalMaxCharacters { return .declined }
        // A summary in the wrong layout: each paragraph a point, under no heading.
        let points = paragraphs.prefix(FixedChoices.summaryMaxPoints).map(point)
        return .summary(SummaryDraft(sections: [SummaryDraft.Section(heading: "", points: points)]))
    }

    private struct Parsed {
        var draft = SummaryDraft()
        /// A heading or point line was seen.
        var structured = false
        /// Paragraphs before the first heading or point.
        var prose: [String] = []
    }

    private static func parse(_ text: String) -> Parsed {
        var parsed = Parsed()
        var proseParagraph = ""
        /// The raw text of the point being written, so a wrapped line can join it.
        var openPoint: String?
        var full = false
        func closePoint() {
            guard let raw = openPoint else { return }
            openPoint = nil
            let last = parsed.draft.sections.count - 1
            guard last >= 0, parsed.draft.sections[last].points.count < FixedChoices.summaryMaxPoints else { return }
            parsed.draft.sections[last].points.append(point(raw))
        }
        func startSection(_ heading: String) {
            closePoint()
            guard parsed.draft.sections.count < FixedChoices.summaryMaxSections else {
                full = true
                return
            }
            parsed.draft.sections.append(SummaryDraft.Section(heading: heading))
        }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard !full else { break }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                closePoint()
                if !proseParagraph.isEmpty {
                    parsed.prose.append(proseParagraph)
                    proseParagraph = ""
                }
                continue
            }
            if let heading = heading(line) {
                parsed.structured = true
                startSection(heading)
            } else if let body = bullet(line) {
                parsed.structured = true
                closePoint()
                if parsed.draft.sections.isEmpty { startSection("") }
                openPoint = body
            } else if let open = openPoint, !line.hasPrefix("**") {
                // A wrapped line joins its point; one that opens in bold is a point of its own.
                openPoint = open + " " + line
            } else if parsed.structured {
                // Plain lines once the layout has started are points of their own.
                closePoint()
                if parsed.draft.sections.isEmpty { startSection("") }
                openPoint = line
            } else {
                proseParagraph += proseParagraph.isEmpty ? line : " " + line
            }
        }
        closePoint()
        if !proseParagraph.isEmpty { parsed.prose.append(proseParagraph) }
        return parsed
    }

    /// The heading a line holds (`#` marks, or the whole line in bold), without its marks.
    private static func heading(_ line: String) -> String? {
        var text = Substring(line)
        if text.hasPrefix("#") {
            text = text.drop { $0 == "#" }
        } else if text.hasPrefix("**") || text.hasPrefix("__") {
            // A bold line is a heading; one that goes on after its bold ("**Term:** text") is a point.
            let marker = text.prefix(2)
            let inner = text.dropFirst(2)
            if let close = inner.range(of: marker) {
                let after = inner[close.upperBound...].trimmingCharacters(in: .whitespaces)
                guard after.isEmpty || after == ":" else { return nil }
            }
        } else {
            return nil
        }
        return stripMarks(String(text)).trimmingCharacters(in: CharacterSet(charactersIn: ":").union(.whitespaces))
    }

    /// The text after a line's bullets (`-`, `*`, `•`, `–`, `1.`), or nil for a line without one.
    /// Repeated bullets (`- - point`) all go.
    private static func bullet(_ line: String) -> String? {
        var text = Substring(line)
        var found = false
        while true {
            if let first = text.first, "-*•–—".contains(first), text.dropFirst().first?.isWhitespace ?? (text.count == 1) {
                text = text.dropFirst()
            } else if let digits = text.prefix(while: \.isNumber).nilIfEmpty, digits.count <= 2,
                      let mark = text.dropFirst(digits.count).first, mark == "." || mark == ")",
                      text.dropFirst(digits.count + 1).first?.isWhitespace ?? true {
                text = text.dropFirst(digits.count + 1)
            } else {
                break
            }
            found = true
            text = text.drop(while: \.isWhitespace)
        }
        return found ? String(text) : nil
    }

    /// A point from its raw text: its citations (`[1]`, `[1, 3]`, `[1][3]`) read and removed, an
    /// unfinished one at the end of a streaming answer dropped, bold marks removed.
    private static func point(_ raw: String) -> SummaryDraft.Point {
        var text = raw
        var sources: [Int] = []
        while let range = text.range(of: #"\[\s*\d+(\s*[,;]\s*\d+)*\s*\]"#, options: .regularExpression) {
            sources += text[range].split { !$0.isNumber }.compactMap { Int($0) }
            text.removeSubrange(range)
        }
        if let range = text.range(of: #"\[[\d,;\s]*$"#, options: .regularExpression) { text.removeSubrange(range) }
        text = stripMarks(text).replacingOccurrences(of: #"\s+([.,;:!?])"#, with: "$1", options: .regularExpression)
        return SummaryDraft.Point(text: text.trimmingCharacters(in: .whitespaces), sources: sources)
    }

    private static func stripMarks(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
    }
}

private extension Substring {
    var nilIfEmpty: Substring? { isEmpty ? nil : self }
}
