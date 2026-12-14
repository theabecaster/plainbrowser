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
        /// The model wrote the decline mark (`FixedChoices.summaryDeclineMark`): it won't summarize.
        case declined
        /// Nothing usable: no point at all (headings alone, or nothing written).
        case empty
    }

    /// The draft so far, for the screen while the answer streams. Prose before the first
    /// heading or point (a preamble) is held back, and so is a last line that may be the decline
    /// mark on its way (`[[NO SUM`, `- **`); once the mark is written nothing shows. `sourceCount` is the
    /// number of sources a search's answer cites, 0 for a page's own summary (it cites nothing).
    public static func draft(from text: String, citing sourceCount: Int) -> SummaryDraft {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.contains(where: isDeclineMark) { return SummaryDraft() }
        // The line being written waits while it is only layout (`- **`) or could still become the mark.
        if let last = lines.last, !last.allSatisfy(\.isWhitespace),
           markCore(last).map({ FixedChoices.summaryDeclineMark.lowercased().hasPrefix($0.lowercased()) }) ?? true {
            lines.removeLast()
        }
        return parse(lines, citing: sourceCount).draft
    }

    /// The finished answer, decided once the model stops. A line that is only the decline mark
    /// (the whole answer, a point, or under a heading) is the model declining; the mark quoted
    /// inside a sentence is content. An answer without a heading or point is a summary in the
    /// wrong layout: each paragraph shows as a point. Plain never guesses a refusal from the
    /// model's wording or from how much it shares with the page (2026-12-03): wording works in
    /// one language only, and both turn some real summaries into errors.
    public static func ending(of text: String, citing sourceCount: Int) -> Ending {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.contains(where: isDeclineMark) { return .declined }
        let parsed = parse(lines, citing: sourceCount)
        if parsed.draft.hasPoints { return .summary(parsed.draft) }
        guard !parsed.structured else { return .empty }
        let paragraphs = parsed.prose.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return .empty }
        let points = paragraphs.prefix(FixedChoices.summaryMaxPoints).map { point($0, citing: sourceCount) }
        return .summary(SummaryDraft(sections: [SummaryDraft.Section(heading: "", points: points)]))
    }

    /// Whether a line is the decline mark and nothing else, in any case, once its layout goes.
    private static func isDeclineMark(_ line: Substring) -> Bool {
        markCore(line)?.caseInsensitiveCompare(FixedChoices.summaryDeclineMark) == .orderedSame
    }

    /// A line without its layout (`#` marks, bullets, bold and code marks and a period around
    /// it, spaces), or nil for a blank line.
    private static func markCore(_ line: Substring) -> String? {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text = text.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces) }
        text = bullet(text) ?? text
        // Wrapping marks go from both ends, one at a time, so a half-written `**[[NO SUMMARY]]*`
        // still reads as the mark.
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "*_`.").union(.whitespaces))
        return text.isEmpty ? nil : text
    }

    private struct Parsed {
        var draft = SummaryDraft()
        /// A heading or point line was seen.
        var structured = false
        /// Paragraphs before the first heading or point.
        var prose: [String] = []
    }

    private static func parse(_ lines: [Substring], citing sourceCount: Int) -> Parsed {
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
            parsed.draft.sections[last].points.append(point(raw, citing: sourceCount))
        }
        func startSection(_ heading: String) {
            closePoint()
            guard parsed.draft.sections.count < FixedChoices.summaryMaxSections else {
                full = true
                return
            }
            parsed.draft.sections.append(SummaryDraft.Section(heading: heading))
        }
        for rawLine in lines {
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

    private static let citationRegex = try! NSRegularExpression(pattern: #"\[\s*\d+(\s*[,;]\s*\d+)*\s*\]"#)
    private static let trailingCitationRegex = try! NSRegularExpression(pattern: #"\[[\d,;\s]*$"#)
    private static let spaceBeforePunctuationRegex = try! NSRegularExpression(pattern: #"\s+([.,;:!?])"#)

    /// A point from its raw text: its citations (`[1]`, `[1, 3]`, `[1][3]`) read and removed, an
    /// unfinished one at the end of a streaming answer dropped, bold marks removed.
    /// Only a search's answer cites (`sourceCount` > 0), and only brackets whose every number is a
    /// source are citations: a page's `[2026]` or a search's `[0, 1]` stays as written.
    private static func point(_ raw: String, citing sourceCount: Int) -> SummaryDraft.Point {
        var text = raw
        var sources: [Int] = []
        if sourceCount > 0, text.utf8.contains(UInt8(ascii: "[")) {
            var searchFrom = text.startIndex
            while searchFrom < text.endIndex,
                  let match = citationRegex.firstMatch(in: text, range: NSRange(searchFrom..<text.endIndex, in: text)),
                  let range = Range(match.range, in: text) {
                let numbers = text[range].split { !$0.isNumber }.compactMap { Int($0) }
                guard numbers.allSatisfy({ (1...sourceCount).contains($0) }) else {
                    searchFrom = range.upperBound
                    continue
                }
                sources += numbers
                let lower = range.lowerBound
                text.removeSubrange(range)
                searchFrom = lower
            }
            // A citation still being written at the end of a streaming answer.
            if text.utf8.contains(UInt8(ascii: "[")),
               let match = trailingCitationRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let range = Range(match.range, in: text) {
                text.removeSubrange(range)
            }
        }
        text = stripMarks(text)
        text = spaceBeforePunctuationRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1"
        )
        return SummaryDraft.Point(text: text.trimmingCharacters(in: .whitespaces), sources: sources)
    }

    private static func stripMarks(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
    }
}

private extension Substring {
    var nilIfEmpty: Substring? { isEmpty ? nil : self }
}
