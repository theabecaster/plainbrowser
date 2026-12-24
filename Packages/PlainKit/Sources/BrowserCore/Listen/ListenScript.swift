import Foundation

/// A page's text as Listen to Page reads it: the title, then the paragraphs, each cut into
/// sentences, the units the voice speaks one at a time and the places it can go back to. Pure
/// (Foundation's sentence breaks), so it is tested on macOS.
public struct ListenScript: Sendable, Equatable {
    public struct Sentence: Sendable, Equatable {
        public var text: String
        /// The paragraph it belongs to (the title is paragraph 0 when there is one).
        public var paragraph: Int
        /// Characters before it in the whole script: the lock screen's progress.
        public var offset: Int
    }

    public let sentences: [Sentence]
    /// The index of each paragraph's first sentence, in order.
    public let paragraphStarts: [Int]
    public let characterCount: Int

    public var isEmpty: Bool { sentences.isEmpty }

    /// - Parameters:
    ///   - title: read first, unless the text already begins with it.
    ///   - text: paragraphs separated by blank lines (`ReaderText.text`).
    ///   - maxSentenceLength: a longer sentence is cut at a space into parts.
    public init(title: String?, text: String, maxSentenceLength: Int = FixedChoices.listenMaxSentenceLength) {
        var paragraphs = text.components(separatedBy: "\n\n").map(Self.clean).filter { !$0.isEmpty }
        if let title = title.map(Self.clean), !title.isEmpty,
           paragraphs.first?.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame {
            paragraphs.insert(title, at: 0)
        }
        var sentences: [Sentence] = []
        var starts: [Int] = []
        var offset = 0
        for paragraph in paragraphs {
            let parts = Self.sentences(in: paragraph).flatMap { Self.split($0, limit: maxSentenceLength) }
            guard !parts.isEmpty else { continue }
            starts.append(sentences.count)
            for part in parts {
                sentences.append(Sentence(text: part, paragraph: starts.count - 1, offset: offset))
                offset += part.count + 1
            }
        }
        self.sentences = sentences
        paragraphStarts = starts
        characterCount = max(0, offset - 1)
    }

    /// The first sentence of the paragraph after the one `index` is in, or nil from the last one.
    public func nextParagraph(after index: Int) -> Int? {
        guard sentences.indices.contains(index) else { return nil }
        let next = sentences[index].paragraph + 1
        return paragraphStarts.indices.contains(next) ? paragraphStarts[next] : nil
    }

    /// Back, as a player's Previous: to the start of the paragraph `index` is in, or, from its
    /// first sentence, to the start of the one before (the first stays the first).
    public func previousParagraph(before index: Int) -> Int {
        guard sentences.indices.contains(index) else { return 0 }
        let paragraph = sentences[index].paragraph
        let start = paragraphStarts[paragraph]
        if index > start { return start }
        return paragraphStarts[max(0, paragraph - 1)]
    }

    /// How far into the script `index` begins, 0 to 1.
    public func progress(at index: Int) -> Double {
        guard characterCount > 0, sentences.indices.contains(index) else { return 0 }
        return Double(sentences[index].offset) / Double(characterCount)
    }

    /// Estimated seconds to read `characters` at `speed` (`FixedChoices.listenCharactersPerSecond`).
    public static func seconds(forCharacters characters: Int, speed: Double) -> Double {
        Double(characters) / (FixedChoices.listenCharactersPerSecond * max(speed, 0.1))
    }

    /// The whole script's estimated length at normal pace, and how much of it lies before `index`.
    public func estimatedTimes(at index: Int) -> (elapsed: Double, duration: Double) {
        let before = sentences.indices.contains(index) ? sentences[index].offset : 0
        return (Self.seconds(forCharacters: before, speed: 1), Self.seconds(forCharacters: characterCount, speed: 1))
    }

    // MARK: Pieces

    /// One line: runs of white space (line breaks inside a block too) become one space.
    static func clean(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Foundation's sentence breaks (ICU), trimmed, empty ones left out.
    static func sentences(in paragraph: String) -> [String] {
        var result: [String] = []
        paragraph.enumerateSubstrings(in: paragraph.startIndex..<paragraph.endIndex, options: [.bySentences, .localized]) { sentence, _, _, _ in
            guard let sentence else { return }
            let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result.append(trimmed) }
        }
        return result.isEmpty && !paragraph.isEmpty ? [paragraph] : result
    }

    /// `sentence` in parts of at most `limit` characters, each cut at its last space (a word longer
    /// than the limit is cut where it reaches it).
    static func split(_ sentence: String, limit: Int) -> [String] {
        guard limit > 0, sentence.count > limit else { return [sentence] }
        var parts: [String] = []
        var rest = Substring(sentence)
        while rest.count > limit {
            let end = rest.index(rest.startIndex, offsetBy: limit)
            let cut = rest[..<end].lastIndex(where: { $0 == " " }) ?? end
            let part = rest[..<cut].trimmingCharacters(in: .whitespaces)
            if !part.isEmpty { parts.append(part) }
            rest = rest[cut...].drop(while: { $0 == " " })
        }
        if !rest.isEmpty { parts.append(String(rest)) }
        return parts
    }
}
