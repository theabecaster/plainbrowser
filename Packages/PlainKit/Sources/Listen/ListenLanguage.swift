import BrowserCore
import Foundation
import NaturalLanguage

/// The language the text to read is in, recognized from the text itself (a translated page reads
/// in the translation's language, a page that names the wrong one in its own), off the main thread.
enum ListenLanguage {
    /// The text's language when the recognizer is sure enough, else nil (the page's own then).
    @concurrent static func recognize(_ text: String) async -> String? {
        recognizeNow(text)
    }

    static func recognizeNow(_ text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(FixedChoices.listenLanguageSample)))
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence >= FixedChoices.listenLanguageConfidence, language != .undetermined
        else { return nil }
        return language.rawValue
    }

    /// The language to read in, with the page's region where the page names the same language
    /// ("en" recognized on a page that says "en-GB" reads in a British voice).
    static func choose(recognized: String?, page: String?) -> String? {
        let picked = ListenVoicePick.language(recognized: recognized, page: page)
        guard let picked, let page, let declared = PageLanguage.declared(page),
              PageLanguage.key(declared) == PageLanguage.key(picked) else { return picked }
        return declared
    }
}
