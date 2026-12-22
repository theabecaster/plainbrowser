import Foundation

// Layer 1's search (design §4.3, §18): BM25 over the build's articles, raised by how close the
// question is to one an article already names (its titles, keys and asks), on the phone, in a few
// milliseconds. Each index holds every language; the message's language picks which answer shows,
// and whether words are read by their Spanish stems. A port of the reference,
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

    /// `s` cut after each ".", "!", "?" or ";" that a space follows. Mirrors `SENTENCE_END`.
    static func sentences(_ s: String) -> [String] {
        var out = [""]
        for c in s {
            if c.isWhitespace, let last = out.last?.last, ".!?;".contains(last) { out.append("") } else { out[out.count - 1].append(c) }
        }
        return out
    }

    /// A folded word without its Spanish ending; stop words stay whole. Mirrors `stem`.
    @Sendable static func stem(_ word: String) -> String {
        guard word.count >= FixedChoices.helpStemMinLength, !stopWords.contains(word) else { return word }
        for ending in FixedChoices.helpSpanishEndings where word.hasSuffix(ending) && word.count - ending.count >= FixedChoices.helpStemKeep {
            return String(word.dropLast(ending.count))
        }
        return word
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

    /// `words` with every occurrence of the phrases blanked out ("" in place). Mirrors `masked`.
    public static func masked(_ words: [String], of phrases: [[String]]) -> [String] {
        var out = words
        for phrase in phrases where !phrase.isEmpty && phrase.count <= words.count {
            for start in 0...(words.count - phrase.count) where Array(words[start..<(start + phrase.count)]) == phrase {
                for j in start..<(start + phrase.count) { out[j] = "" }
            }
        }
        return out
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
}

/// The index of one bundle. Built once (off the main thread), then read-only. A Spanish message is
/// searched by stems, any other by the words as written. Mirrors `Index`.
public struct HelpIndex: Sendable {
    public struct Hit: Sendable, Equatable {
        public var article: Int
        public var score: Double
        /// One of the article's titles, keys or asks has exactly the message's words.
        public var isAsked = false
    }

    private let written: LanguageIndex
    private let stems: LanguageIndex

    public init(_ bundle: HelpBundle) {
        let texts = bundle.articles.map(LanguageIndex.Texts.init)
        written = LanguageIndex(texts) { $0 }
        stems = LanguageIndex(texts, form: HelpText.stem)
    }

    /// Whether some article has this (folded) word. Mirrors `Index.knows`.
    public func knows(_ word: String) -> Bool { written.knows(word) }

    /// Every article by score, best first; ties by article id. Mirrors `Index.scores`.
    public func scores(_ query: String) -> [Hit] {
        (HelpText.language(of: query) == "es" ? stems : written).scores(HelpText.words(query))
    }
}

/// BM25 over the articles and the phrases each one names, with every word through `form`. Mirrors
/// `LanguageIndex`.
private struct LanguageIndex: Sendable {
    /// One article's words, folded once for both indexes.
    struct Texts {
        var id: String
        var kind: HelpArticle.Kind
        /// The searched fields and their weights.
        var fields: [(words: [String], weight: Int)]
        /// Titles, keys and asks, stop words in.
        var phrases: [[String]]
        /// The sentences of its answers, stop words in.
        var sentences: [[String]]

        init(_ article: HelpArticle) {
            id = article.id
            kind = article.kind
            let keys = ["en", "es"].map { (article.keys[$0] ?? []).map(HelpText.words) }
            fields = [(HelpText.words(article.title), FixedChoices.helpTitleWeight)]
            fields += keys.joined().map { ($0, FixedChoices.helpKeysWeight) }
            fields.append((HelpText.words(article.body["en"] ?? ""), FixedChoices.helpBodyWeight))
            fields.append((HelpText.words(article.answer["es"] ?? ""), FixedChoices.helpBodyWeight))
            phrases = ["en", "es"].map { HelpText.words(article.title(in: $0)) }
            sentences = ["en", "es"].flatMap { HelpText.sentences(article.answer[$0] ?? "").map(HelpText.words) }
            for (lang, keys) in zip(["en", "es"], keys) { phrases += keys + (article.asks[lang] ?? []).map(HelpText.words) }
        }
    }

    private struct Phrase {
        var article: Int
        var weight: Double
        var count: Int
    }

    private let form: @Sendable (String) -> String
    private let bags: [[String: Int]]
    private let lengths: [Double]
    private let ids: [String]
    private let kinds: [HelpArticle.Kind]
    private let idf: [String: Double]
    private let unknown: Double
    private let averageLength: Double
    private let phrases: [Phrase]
    /// The phrases each word is in, so a question reads only those that share a word with it.
    private let phrasesByWord: [String: [Int]]
    /// Per article, the words of each sentence of its answers.
    private let sentences: [[Set<String>]]

    init(_ texts: [Texts], form: @escaping @Sendable (String) -> String) {
        self.form = form
        var bags: [[String: Int]] = []
        var df: [String: Int] = [:]
        for article in texts {
            var bag: [String: Int] = [:]
            for (words, weight) in article.fields {
                for w in words where !HelpText.stopWords.contains(w) { bag[form(w), default: 0] += weight }
            }
            bags.append(bag)
            for w in bag.keys { df[w, default: 0] += 1 }
        }
        let n = Double(texts.count)
        let idf = df.mapValues { log(1 + (n - Double($0) + 0.5) / (Double($0) + 0.5)) }
        let unknown = log(1 + (n + 0.5) / 0.5)
        let lengths = bags.map { Double($0.values.reduce(0, +)) }
        var phrases: [Phrase] = []
        var byWord: [String: [Int]] = [:]
        for (i, article) in texts.enumerated() {
            for words in Set(article.phrases.map { Set($0.map(form)) }) where !words.isEmpty {
                for w in words { byWord[w, default: []].append(phrases.count) }
                phrases.append(Phrase(article: i, weight: Self.weight(words, idf: idf, unknown: unknown), count: words.count))
            }
        }
        self.bags = bags
        self.lengths = lengths
        ids = texts.map(\.id)
        kinds = texts.map(\.kind)
        self.idf = idf
        self.unknown = unknown
        averageLength = lengths.isEmpty ? 1 : lengths.reduce(0, +) / n
        self.phrases = phrases
        phrasesByWord = byWord
        sentences = texts.map { $0.sentences.map { Set($0.map(form)) } }
    }

    func knows(_ word: String) -> Bool { idf[word] != nil }

    /// Added in the words' order, as the script does, so both round alike.
    private static func weight(_ words: Set<String>, idf: [String: Double], unknown: Double) -> Double {
        words.sorted().reduce(0) { $0 + weight(of: $1, idf: idf, unknown: unknown) }
    }

    private static func weight(of word: String, idf: [String: Double], unknown: Double) -> Double {
        HelpText.stopWords.contains(word) ? FixedChoices.helpAskStopWeight : idf[word] ?? unknown
    }

    /// Per article, how close its closest phrase or answer sentence is to the question (0 to 1), and
    /// whether a phrase has exactly its words. Mirrors `closeness`.
    private func closeness(_ question: Set<String>) -> [(close: Double, isAsked: Bool)] {
        var shared: [Int: (weight: Double, count: Int)] = [:]
        let weights = question.sorted().map { (word: $0, weight: Self.weight(of: $0, idf: idf, unknown: unknown)) }
        for (w, weight) in weights {
            for p in phrasesByWord[w] ?? [] {
                let before = shared[p] ?? (0, 0)
                shared[p] = (before.weight + weight, before.count + 1)
            }
        }
        let questionWeight = weights.reduce(0) { $0 + $1.weight }
        var out = [(close: Double, isAsked: Bool)](repeating: (0, false), count: bags.count)
        for (p, common) in shared {
            let phrase = phrases[p]
            out[phrase.article].close = max(out[phrase.article].close, 2 * common.weight / (questionWeight + phrase.weight))
            if common.count == phrase.count, common.count == question.count { out[phrase.article].isAsked = true }
        }
        guard question.count(where: { !HelpText.stopWords.contains($0) }) >= FixedChoices.helpAnswerMinWords else { return out }
        for (i, sentences) in sentences.enumerated() {
            let held = sentences.map { s in weights.reduce(0) { s.contains($1.word) ? $0 + $1.weight : $0 } }.max() ?? 0
            out[i].close = max(out[i].close, FixedChoices.helpAnswerShare * held / questionWeight)
        }
        return out
    }

    /// - Parameter words: the question's folded words (`HelpText.words`).
    func scores(_ words: [String]) -> [HelpIndex.Hit] {
        let terms = Set(words.filter { !HelpText.stopWords.contains($0) }.map(form)).sorted()
        let isHow = FixedChoices.helpNegations.isDisjoint(with: words)
            && FixedChoices.helpHowPhrases.contains { HelpText.contains(words, phrase: HelpText.words($0)) }
        let near = closeness(Set(words.map(form)))
        let k1 = FixedChoices.helpBM25K1, b = FixedChoices.helpBM25B
        let boost = FixedChoices.helpAskBoost, floor = FixedChoices.helpAskFloor
        var hits: [HelpIndex.Hit] = []
        hits.reserveCapacity(bags.count)
        for (i, bag) in bags.enumerated() {
            var score = 0.0
            for t in terms {
                guard let f = bag[t].map(Double.init), f > 0 else { continue }
                score += (idf[t] ?? 0) * f * (k1 + 1) / (f + k1 * (1 - b + b * lengths[i] / averageLength))
            }
            let close = near[i].close
            score *= (1 + boost * close * close) / (1 + boost / 2)
            score += FixedChoices.helpAskBonus * max(0, close - floor) / (1 - floor)
            if kinds[i] == .fix { score *= FixedChoices.helpFixWeight }
            if isHow, FixedChoices.helpHowKinds.contains(kinds[i]) { score *= FixedChoices.helpHowWeight }
            hits.append(HelpIndex.Hit(article: i, score: score, isAsked: near[i].isAsked))
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : ids[$0.article] < ids[$1.article] }
        return hits
    }
}
