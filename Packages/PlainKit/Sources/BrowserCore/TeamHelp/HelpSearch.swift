import Foundation

// Layer 1's search (design §4.3, §18): BM25 over the build's articles, on the phone, in a few
// milliseconds. One index for every language (the keys of each language and the Spanish answers
// are in it); the message's language only picks which answer shows. Mirrored exactly by
// scripts/help-eval.py, which the eval runs; HelpSearchTests checks both agree.

public enum HelpText {
    /// Stop words, folded: words that say nothing about which article is meant.
    public static let stopWords: Set<String> = [
        // English
        "a", "an", "and", "are", "at", "be", "can", "do", "does", "for", "from", "how", "i", "if", "in", "is", "it", "its", "me",
        "my", "of", "on", "or", "so", "that", "the", "there", "this", "to", "what", "when", "where", "which", "why", "with", "you",
        "your", "want", "please", "just", "get", "make", "plain", "im", "dont", "cant", "would", "could", "should", "will",
        // Spanish
        "el", "la", "los", "las", "un", "una", "unos", "unas", "de", "del", "al", "y", "o", "en", "es", "por", "para", "con",
        "que", "como", "donde", "mi", "mis", "tu", "tus", "se", "lo", "le", "me", "yo", "quiero", "puedo", "hay",
    ]

    /// Spanish words that mark a message as Spanish when two or more are in it.
    public static let spanishWords: Set<String> = [
        "como", "donde", "que", "mi", "mis", "el", "la", "los", "las", "una", "un", "es", "por", "para", "quiero", "no", "puedo", "se",
        "tengo",
    ]

    /// Lowercased, accents and marks folded, anything but letters and digits made a space.
    public static func fold(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        var out = String.UnicodeScalarView()
        for u in folded.unicodeScalars {
            if u == "'" || u == "’" { continue }
            out.append(CharacterSet.alphanumerics.contains(u) ? u : " ")
        }
        return String(out)
    }

    /// The words of `s`, folded, in order (stop words kept: the phrase lists need them).
    public static func words(_ s: String) -> [String] {
        fold(s).split(separator: " ").map(String.init)
    }

    /// One word as the index keeps it: a trailing "s" trimmed on words over three letters.
    public static func stem(_ w: String) -> String {
        w.count > 3 && w.hasSuffix("s") && !w.hasSuffix("ss") ? String(w.dropLast()) : w
    }

    /// The search terms of `s`: folded, stop words out, stemmed.
    public static func terms(_ s: String) -> [String] {
        words(s).filter { !stopWords.contains($0) }.map(stem)
    }

    /// "es" or "en": Spanish when the message has ¿ ¡ ñ or an accented vowel, or two or more
    /// common Spanish words; otherwise English (the app's language today).
    public static func language(of s: String) -> String {
        let lower = s.lowercased()
        if lower.contains(where: { "¿¡ñáéíóú".contains($0) }) { return "es" }
        let hits = words(s).filter { spanishWords.contains($0) }.count
        return hits >= 2 ? "es" : "en"
    }

    /// Whether `phrase` occurs in `words` as whole words.
    public static func contains(_ words: [String], phrase: [String]) -> Bool {
        guard !phrase.isEmpty, phrase.count <= words.count else { return false }
        for start in 0...(words.count - phrase.count) where Array(words[start..<(start + phrase.count)]) == phrase {
            return true
        }
        return false
    }
}

/// The index of one bundle. Built once (off the main thread), then read-only.
public struct HelpIndex: Sendable {
    public struct Hit: Sendable, Equatable {
        public var article: Int
        public var score: Double
    }

    private let docs: [[String: Int]]
    private let lengths: [Double]
    private let averageLength: Double
    private let documentFrequency: [String: Int]

    public init(_ bundle: HelpBundle) {
        var docs: [[String: Int]] = []
        var lengths: [Double] = []
        var df: [String: Int] = [:]
        for article in bundle.articles {
            var terms: [String] = []
            let title = HelpText.terms(article.title)
            let keys = article.keys.keys.sorted().flatMap { lang in article.keys[lang, default: []].flatMap(HelpText.terms) }
            let body = HelpText.terms((article.body["en"] ?? "") + " " + (article.answer["es"] ?? ""))
            for _ in 0..<FixedChoices.helpTitleWeight { terms += title }
            for _ in 0..<FixedChoices.helpKeysWeight { terms += keys }
            for _ in 0..<FixedChoices.helpBodyWeight { terms += body }
            var counts: [String: Int] = [:]
            for t in terms { counts[t, default: 0] += 1 }
            for t in counts.keys { df[t, default: 0] += 1 }
            docs.append(counts)
            lengths.append(Double(terms.count))
        }
        self.docs = docs
        self.lengths = lengths
        averageLength = lengths.isEmpty ? 1 : max(1, lengths.reduce(0, +) / Double(lengths.count))
        documentFrequency = df
    }

    /// The articles by score, best first, only those that scored.
    public func search(_ query: String, limit: Int = 2) -> [Hit] {
        let terms = Array(Set(HelpText.terms(query)))
        guard !terms.isEmpty else { return [] }
        let n = Double(docs.count)
        let k1 = FixedChoices.helpBM25K1, b = FixedChoices.helpBM25B
        var hits: [Hit] = []
        for (i, doc) in docs.enumerated() {
            var score = 0.0
            for t in terms {
                guard let tf = doc[t].map(Double.init) else { continue }
                let df = Double(documentFrequency[t] ?? 0)
                let idf = log(1 + (n - df + 0.5) / (df + 0.5))
                score += idf * tf * (k1 + 1) / (tf + k1 * (1 - b + b * lengths[i] / averageLength))
            }
            if score > 0 { hits.append(Hit(article: i, score: score)) }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.article < $1.article }
        return Array(hits.prefix(limit))
    }
}
