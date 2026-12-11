import Foundation

// Layer 1's search (design §4.3, §18): BM25 over the build's articles, on the phone, in a few
// milliseconds. One index for every language (each language's keys and the Spanish answers are
// in it); the message's language only picks which answer shows. A port of the reference,
// scripts/help-eval.py, constant for constant; HelpEvalParityTests checks both agree on every
// eval row.

public enum HelpText {
    /// Folded, plural-trimmed forms (the trim runs first: "thi" is "this", "doe" is "does");
    /// removed for the search only. Both languages together. Mirrors `STOP_WORDS`.
    public static let stopWords: Set<String> = [
        // English
        "a", "an", "the", "i", "im", "ive", "id", "me", "my", "mine", "you", "your", "it", "itself", "is", "are", "was", "were", "be",
        "been", "am", "to", "of", "in", "on", "for", "and", "or", "but", "with", "thi", "that", "these", "those", "do", "doe", "did",
        "how", "what", "whats", "where", "when", "why", "which", "who", "can", "could", "would", "should", "will", "please", "just",
        "so", "at", "from", "by", "as", "into", "there", "here", "up", "we", "they", "them", "he", "she", "hi", "her", "our", "have",
        "ha", "had", "not", "no", "dont", "doesnt", "didnt", "cant", "wont", "isnt", "any", "some", "all", "get", "got", "make",
        "want", "need", "like", "know", "tell", "if", "then", "than", "too", "very", "really", "still", "now", "way", "plain",
        "thing", "one", "u", "pls", "plz", "also", "only", "anymore", "take",
        // Spanish
        "el", "la", "lo", "las", "un", "una", "uno", "unas", "de", "del", "al", "en", "y", "o", "que", "como", "donde", "cuando",
        "por", "para", "con", "sin", "se", "te", "le", "mi", "mis", "tu", "tus", "su", "sus", "es", "son", "esta", "este", "esto",
        "ese", "esa", "hay", "si", "ya", "muy", "mas", "pero", "quiero", "puedo", "tengo", "hago", "algo", "otro", "otra", "porque",
    ]

    /// Characters that mark a message as Spanish. Mirrors `SPANISH_CHARS`.
    public static let spanishCharacters = "¿¡ñáéíóúü"
    /// Folded words; two or more mark a message as Spanish. Mirrors `SPANISH_WORDS`.
    public static let spanishWords: Set<String> = [
        "como", "donde", "que", "mi", "mis", "el", "la", "los", "las", "una", "un", "es", "por", "para", "quiero", "no", "puedo", "se",
        "tengo", "hola", "gracias", "buena", "carga", "funciona", "pagina", "pestana", "cuenta", "esta", "eres", "sitio", "abre",
        "porque",
    ]

    /// The words of `s` as the help reads them: lowercased, accents off, apostrophes dropped
    /// ("won't" is "wont"), anything not a letter or digit a space, and words of four letters or
    /// more lose one trailing "s". Mirrors `fold`.
    public static func words(_ s: String) -> [String] {
        let decomposed = s.lowercased().decomposedStringWithCompatibilityMapping
        var out = String.UnicodeScalarView()
        for u in decomposed.unicodeScalars {
            if u.properties.generalCategory == .nonspacingMark || u.properties.generalCategory == .spacingMark
                || u.properties.generalCategory == .enclosingMark { continue }
            if u == "'" || u == "’" { continue }
            out.append(u.properties.isAlphabetic || u.properties.numericType != nil ? u : " ")
        }
        return String(out).split(separator: " ").map { word in
            var w = String(word)
            if w.count >= FixedChoices.helpPluralMinLength, w.hasSuffix("s") { w.removeLast() }
            return w
        }
    }

    /// The search terms of `s`: its words, stop words out. Mirrors `search_words`.
    public static func terms(_ s: String) -> [String] {
        words(s).filter { !stopWords.contains($0) }
    }

    /// Folded words that mark a message as Spanish on their own ("Hola", "Gracias"). Mirrors
    /// `SPANISH_ALONE`.
    public static let spanishAlone: Set<String> = [
        "hola", "gracia", "buena", "bueno", "adio", "chao", "holi",
        "escribe", "escribeme", "cuentame", "dime", "chiste", "poema", "receta", "cancion", // requests (r27)
    ]

    /// "es" or "en". Only picks which answer and lines show. Mirrors `language`.
    public static func language(of s: String) -> String {
        if s.lowercased().contains(where: { spanishCharacters.contains($0) }) { return "es" }
        let w = words(s)
        if w.contains(where: { spanishAlone.contains($0) }) { return "es" }
        return w.filter { spanishWords.contains($0) }.count >= 2 ? "es" : "en"
    }

    /// Whether `phrase` (folded) occurs in `words` as whole words in a row. Mirrors `has_phrase`.
    public static func contains(_ words: [String], phrase: [String]) -> Bool {
        guard !phrase.isEmpty, phrase.count <= words.count else { return false }
        for start in 0...(words.count - phrase.count) where Array(words[start..<(start + phrase.count)]) == phrase {
            return true
        }
        return false
    }

    /// The words of `words` outside every occurrence of the phrases, in order. Mirrors
    /// `outside_words`.
    public static func outside(_ words: [String], of phrases: [[String]]) -> [String] {
        var inside = [Bool](repeating: false, count: words.count)
        for phrase in phrases where !phrase.isEmpty && phrase.count <= words.count {
            for start in 0...(words.count - phrase.count) where Array(words[start..<(start + phrase.count)]) == phrase {
                for j in start..<(start + phrase.count) { inside[j] = true }
            }
        }
        return zip(words, inside).filter { !$0.1 }.map(\.0)
    }

    /// The message's clauses, each its raw text and folded words: cut at
    /// `FixedChoices.helpClauseMarks` unless a lower-case letter or a digit follows, at
    /// `helpClauseAlways`, and before every `helpReasonWords` word. Clauses with no word are
    /// dropped. Mirrors `clauses`.
    public static func clauses(_ message: String) -> [(raw: String, words: [String])] {
        let scalars = Array(message.unicodeScalars)
        var pieces: [String] = []
        var current = String.UnicodeScalarView()
        for (i, c) in scalars.enumerated() {
            let after = i + 1 < scalars.count ? scalars[i + 1] : nil
            let joins = after.map { $0.properties.isLowercase || $0.properties.numericType != nil } ?? false
            if FixedChoices.helpClauseAlways.contains(c) || (FixedChoices.helpClauseMarks.contains(c) && !joins) {
                pieces.append(String(current))
                current = String.UnicodeScalarView()
            } else {
                current.append(c)
            }
        }
        pieces.append(String(current))
        var out: [(raw: String, words: [String])] = []
        for raw in pieces {
            var part: [String] = []
            for word in words(raw) {
                if FixedChoices.helpReasonWords.contains(word), !part.isEmpty {
                    out.append((raw, part))
                    part = []
                }
                part.append(word)
            }
            if !part.isEmpty { out.append((raw, part)) }
        }
        return out
    }

    /// An @handle (an "@" right before a letter or digit) and a word about personal data:
    /// someone else's details, which the help never has. Mirrors `other_data`.
    public static func asksOtherData(_ message: String, words: [String]) -> Bool {
        let scalars = Array(message.unicodeScalars)
        let handle = scalars.indices.contains { i in
            scalars[i] == "@" && i + 1 < scalars.count
                && (scalars[i + 1].properties.isAlphabetic || scalars[i + 1].properties.numericType != nil)
        }
        return handle && words.contains { FixedChoices.helpOtherDataWords.contains($0) }
    }

    /// The punctuation and spaces an off-topic request may carry: any other symbol (an emoji,
    /// "🆘") is unclassified, so not sure (Codex r27). Mirrors `REQUEST_MARKS`, `REQUEST_SPACES`.
    static let requestMarks = Set(".,!?;:…-–—'’\"“”()¿¡@_".unicodeScalars)
    static let requestSpaces = Set(" \t\n\r\u{00A0}".unicodeScalars)

    /// True when `message` (NFC) holds only letters, digits, `requestSpaces` and `requestMarks`.
    /// Mirrors `plain_text`.
    public static func isPlainText(_ message: String) -> Bool {
        message.precomposedStringWithCanonicalMapping.unicodeScalars.allSatisfy { c in
            switch c.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                true
            default:
                requestSpaces.contains(c) || requestMarks.contains(c)
            }
        }
    }

    /// `raw` with every @handle span made a space, and how many there were. A span is "@",
    /// handle characters (ASCII letters, digits, "_"; MessagesCore Mentions) with single inner
    /// dots, and a possessive "'s" ("@ana's"). Text next to a handle stays: "@ana,desperate"
    /// keeps "desperate" (Codex r26). Mirrors `strip_handles`.
    public static func strippingHandles(_ raw: String) -> (rest: String, handles: Int) {
        let s = Array(raw.unicodeScalars)
        func handleChar(_ c: Unicode.Scalar) -> Bool {
            c.isASCII && (c.properties.isAlphabetic || ("0"..."9").contains(c) || c == "_")
        }
        func alnum(_ c: Unicode.Scalar) -> Bool { c.properties.isAlphabetic || c.properties.numericType != nil }
        var out = String.UnicodeScalarView()
        var i = 0
        var n = 0
        while i < s.count {
            if s[i] == "@", i + 1 < s.count, handleChar(s[i + 1]) {
                var j = i + 1
                while j < s.count, handleChar(s[j]) || (s[j] == "." && j + 1 < s.count && handleChar(s[j + 1])) { j += 1 }
                if j + 1 < s.count, s[j] == "'" || s[j] == "\u{2019}", s[j + 1] == "s" || s[j + 1] == "S",
                   j + 2 == s.count || !alnum(s[j + 2]) {
                    j += 2
                }
                out.append(" ")
                n += 1
                i = j
            } else {
                out.append(s[i])
                i += 1
            }
        }
        return (String(out), n)
    }
}

/// The index of one bundle. Built once (off the main thread), then read-only. Mirrors `Index`.
public struct HelpIndex: Sendable {
    public struct Hit: Sendable, Equatable {
        public var article: Int
        public var score: Double
    }

    private let bags: [[String: Int]]
    private let lengths: [Double]
    private let ids: [String]
    private let idf: [String: Double]
    private let averageLength: Double

    public init(_ bundle: HelpBundle) {
        var bags: [[String: Int]] = []
        var lengths: [Double] = []
        var df: [String: Int] = [:]
        for article in bundle.articles {
            var bag: [String: Int] = [:]
            func add(_ text: String, _ weight: Int) {
                for w in HelpText.terms(text) { bag[w, default: 0] += weight }
            }
            add(article.title, FixedChoices.helpTitleWeight)
            for lang in ["en", "es"] {
                for key in article.keys[lang] ?? [] { add(key, FixedChoices.helpKeysWeight) }
            }
            add(article.body["en"] ?? "", FixedChoices.helpBodyWeight)
            add(article.answer["es"] ?? "", FixedChoices.helpBodyWeight)
            bags.append(bag)
            lengths.append(Double(bag.values.reduce(0, +)))
            for w in bag.keys { df[w, default: 0] += 1 }
        }
        let n = Double(bundle.articles.count)
        self.bags = bags
        self.lengths = lengths
        ids = bundle.articles.map(\.id)
        idf = df.mapValues { log(1 + (n - Double($0) + 0.5) / (Double($0) + 0.5)) }
        averageLength = lengths.isEmpty ? 1 : lengths.reduce(0, +) / Double(lengths.count)
    }

    /// Whether some article has this (folded) word. Mirrors `Index.knows`.
    public func knows(_ word: String) -> Bool { idf[word] != nil }

    /// Every article by score, best first; ties by article id. Mirrors `Index.scores`.
    public func scores(_ query: String) -> [Hit] {
        let terms = Set(HelpText.terms(query)).sorted()
        let k1 = FixedChoices.helpBM25K1, b = FixedChoices.helpBM25B
        var hits: [Hit] = []
        hits.reserveCapacity(bags.count)
        for (i, bag) in bags.enumerated() {
            var score = 0.0
            for t in terms {
                guard let f = bag[t].map(Double.init), f > 0 else { continue }
                score += (idf[t] ?? 0) * f * (k1 + 1) / (f + k1 * (1 - b + b * lengths[i] / averageLength))
            }
            hits.append(Hit(article: i, score: score))
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : ids[$0.article] < ids[$1.article] }
        return hits
    }
}
