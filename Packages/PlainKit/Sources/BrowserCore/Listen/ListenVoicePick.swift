import Foundation

/// Which system voice reads a page (docs/decisions.md, "Listen to Page"): one in the page's
/// language, in the user's own accent of it where they have one, the best quality installed.
/// Pure, so it is tested on macOS with made-up voices; the player lists the real ones.
public enum ListenVoicePick {
    public struct Voice: Sendable, Equatable {
        public var identifier: String
        /// BCP 47, as the system names it ("en-US", "zh-TW").
        public var language: String
        /// 1 default, 2 enhanced, 3 premium (`AVSpeechSynthesisVoiceQuality`).
        public var quality: Int
        /// Novelty voices (Bells, Bubbles…) and the user's Personal Voice are never picked for
        /// someone else's words.
        public var isNovelty: Bool

        public init(identifier: String, language: String, quality: Int, isNovelty: Bool = false) {
            self.identifier = identifier
            self.language = language
            self.quality = quality
            self.isNovelty = isNovelty
        }
    }

    /// The language to read in: what the text itself is in (recognized from it), else what the
    /// page says it is in. Nil when neither is known: the system's own voice reads it.
    public static func language(recognized: String?, page: String?) -> String? {
        if let recognized, !PageLanguage.key(recognized).isEmpty { return recognized }
        if let page, let declared = PageLanguage.declared(page) { return declared }
        return nil
    }

    /// The voice for `language` among `voices`, or nil when none speaks it (the system's default
    /// voice reads it then). Same language (Chinese: same script); then the page's own region
    /// ("pt-BR" read in Brazilian Portuguese), else the region of the user's preferred language
    /// ("en-GB" for a British reader of an English page), else the system's default voice for the
    /// language (`systemDefault`); then the best quality.
    public static func voice(for language: String?, among voices: [Voice], preferred: [String], systemDefault: String? = nil) -> String? {
        guard let language else { return nil }
        let key = PageLanguage.key(language)
        guard !key.isEmpty else { return nil }
        let speaking = voices.filter { !$0.isNovelty && PageLanguage.key($0.language) == key }
        guard !speaking.isEmpty else { return nil }
        let pageRegion = region(of: language)
        let userRegion = preferred.first { PageLanguage.key($0) == key }.flatMap(region(of:))
        func rank(_ voice: Voice) -> (Int, Int) {
            let voiceRegion = region(of: voice.language)
            let place: Int
            if let pageRegion, voiceRegion == pageRegion {
                place = 3
            } else if pageRegion == nil, let userRegion, voiceRegion == userRegion {
                place = 3
            } else if voice.identifier == systemDefault {
                place = 2
            } else {
                place = 1
            }
            return (place, voice.quality)
        }
        return speaking.max { rank($0) < rank($1) }?.identifier
    }

    /// The region of a BCP 47 code ("en-GB" → "GB", "zh-Hant-TW" → "TW"), or nil.
    static func region(of code: String) -> String? {
        let parts = code.replacingOccurrences(of: "_", with: "-").split(separator: "-").dropFirst()
        return parts.first { ($0.count == 2 && $0.allSatisfy(\.isLetter)) || ($0.count == 3 && $0.allSatisfy(\.isNumber)) }
            .map { $0.uppercased() }
    }
}
