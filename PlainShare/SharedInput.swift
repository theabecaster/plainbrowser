import Foundation
import Messages
import UniformTypeIdentifiers

/// What the host app shared: one link (with the page's title when the host gave one) or text.
@MainActor
enum SharedInput {
    static func read(_ items: [Any]) async -> HandoffRecord.Content {
        var content = HandoffRecord.Content(url: nil, text: nil)
        for case let item as NSExtensionItem in items {
            let title = item.attributedTitle?.string ?? item.attributedContentText?.string
            for provider in item.attachments ?? [] {
                if content.url == nil, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let url = await url(provider), url.scheme == "https" || url.scheme == "http" {
                    content.url = url
                    if let title, !title.isEmpty, title != url.absoluteString { content.title = String(title.prefix(300)) }
                } else if content.text == nil, provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          let text = await text(provider) {
                    content.text = text
                }
            }
        }
        // Text that is only a link is a link.
        if content.url == nil, let text = content.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.contains(where: \.isWhitespace), let url = URL(string: text), url.scheme == "https" || url.scheme == "http", url.host() != nil {
            content.url = url
            content.text = nil
        }
        // A link's text from the host is its title or a copy of the address, not a note from the user.
        if content.url != nil { content.text = nil }
        if let text = content.text {
            content.text = String(String.UnicodeScalarView(text.unicodeScalars.prefix(ShareChoices.maxTextScalars)))
        }
        return content
    }

    private static func url(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
        }
    }

    private static func text(_ provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: String.self) { text, _ in done.resume(returning: text) }
        }
    }
}
