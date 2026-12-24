import Foundation

/// What Apple's model is told when it shortens a title. The instructions are fixed; the title is
/// the page's text and goes only in the prompt, never the instructions (WWDC25 248: instructions
/// outrank the prompt, and a page must never write them). `ShortTitleGuard` checks the answer.
nonisolated enum ShortTitlePrompt {
    static let instructions = """
        You shorten web page titles for a narrow list of browser tabs. \
        Reply with only the short title: 2 to 5 words, on one line, with no quotes and no period. \
        Keep the words that tell this page apart: the product, article subject, question or name. \
        Use only words that appear in the title, in their original language. \
        Leave out the website's name, prices, sizes, colors, ratings and selling words.
        """

    static func prompt(title: String, host: String?) -> String {
        var text = "Title: \(title)"
        if let host, !host.isEmpty { text += "\nWebsite: \(host)" }
        return text
    }
}
