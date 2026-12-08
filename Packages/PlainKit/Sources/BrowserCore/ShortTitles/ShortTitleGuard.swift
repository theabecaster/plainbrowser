import Foundation

/// Checks a short title Apple's model wrote before any row shows it. The model is good at cutting
/// a title down and bad at facts (WWDC25 248), so its answer must only ever be a piece of the
/// title: shorter than the rules' result, one line, and one or two runs of the title's own words in
/// their order, cut cleanly. That turns away an invented word (a brand, "review", a leaked
/// instruction), a reordered phrase ("Fruit fly brain map") and telegraph style that drops the
/// small words ("Are you robot?", "Ban cars downtown"), all measured on the corpus
/// (docs/research/notes.md, "Short tab titles"). Anything else falls back to `TitleShortener`.
public enum ShortTitleGuard {
    /// The model's answer, cleaned (quotes, a trailing period, a "Title:" label), when it passes
    /// every check; nil when the rules' result should stand.
    public static func accept(_ answer: String, original: String, rules: ShortTitle) -> String? {
        var text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isNewline) else { return nil }
        for label in ["Short title:", "Title:", "short title:", "title:"] where text.hasPrefix(label) {
            text = String(text.dropFirst(label.count)).trimmingCharacters(in: .whitespaces)
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’`*"))
        if text.hasSuffix("."), !original.hasSuffix(".") { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.count <= FixedChoices.shortTitleModelMaximumLength else { return nil }
        // Shorter than what the rules already give, or there is nothing to gain.
        guard text.count < rules.core.count else { return nil }
        // The title's own words in order, in at most two runs, with no run broken only by small
        // words and no small word at the end.
        let source = words(of: original)
        let answerWords = words(of: text)
        guard let last = answerWords.last, !FixedChoices.shortTitleSmallWords.contains(last) else { return nil }
        guard let gaps = runs(of: answerWords, in: source),
              gaps.count + 1 <= FixedChoices.shortTitleModelRuns,
              gaps.allSatisfy({ gap in !gap.allSatisfy { FixedChoices.shortTitleSmallWords.contains($0) } })
        else { return nil }
        // A number that leads the title is its point ("123 Main St"): the answer keeps it.
        if let lead = words(of: rules.core).first, lead.first?.isNumber == true, !answerWords.contains(lead) { return nil }
        // It keeps the title's point: at least one of the rules' longer words.
        let key = Set(words(of: rules.core).filter { $0.count >= FixedChoices.shortTitleKeyWordLength })
        guard key.isEmpty || !key.isDisjoint(with: answerWords) else { return nil }
        // The site's name alone says nothing the row's icon doesn't.
        if let site = rules.site, SiteName.key(text) == SiteName.key(site) { return nil }
        return text
    }

    /// The fewest runs of `source` that spell `answer` in order, as the words skipped between
    /// them (one array per gap); nil when `answer` is not in `source` in order. A small dynamic
    /// program: titles have a few dozen words at most.
    static func runs(of answer: [String], in source: [String]) -> [[String]]? {
        guard !answer.isEmpty else { return nil }
        // best[i][j]: (runs, gaps) spelling answer[..<i] with answer[i-1] at source[j].
        struct Path { var runs: Int; var gaps: [[String]] }
        var best = [[Path?]](repeating: Array(repeating: nil, count: source.count), count: answer.count + 1)
        for j in source.indices where source[j] == answer[0] { best[1][j] = Path(runs: 1, gaps: []) }
        if answer.count > 1 {
            for i in 2...answer.count {
                for j in source.indices where source[j] == answer[i - 1] {
                    var pick: Path?
                    for k in 0..<j {
                        guard let previous = best[i - 1][k] else { continue }
                        let candidate = k == j - 1 ? previous : Path(runs: previous.runs + 1, gaps: previous.gaps + [Array(source[(k + 1)..<j])])
                        if pick == nil || candidate.runs < pick!.runs { pick = candidate }
                    }
                    best[i][j] = pick
                }
            }
        }
        return best[answer.count].compactMap { $0 }.min { $0.runs < $1.runs }?.gaps
    }

    /// Lowercased words, accents folded, punctuation around them dropped; "2nd", "USB-C", "C++"
    /// and "C#" stay whole (so "C++" never passes for "C"). Possessives fold to the word ("Apple's" is "apple").
    static func words(of text: String) -> [String] {
        text.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .split(whereSeparator: { $0.isWhitespace || "/|–—·•:,;()[]{}\"“”!?".contains($0) })
            .map { word in
                var word = String(word).trimmingCharacters(in: CharacterSet(charactersIn: ".'’-&*"))
                for suffix in ["'s", "’s"] where word.hasSuffix(suffix) { word.removeLast(2) }
                return word
            }
            .filter { !$0.isEmpty }
    }
}
