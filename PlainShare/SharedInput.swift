import Foundation
import Messages
import os
import UniformTypeIdentifiers

/// What the host app shared: one link (with the page's title when the host gave one) or text.
@MainActor
enum SharedInput {
    static func read(_ items: [Any]) async -> HandoffRecord.Content {
        var content = HandoffRecord.Content(url: nil, text: nil)
        for case let item as NSExtensionItem in items {
            let title = item.attributedTitle?.string ?? item.attributedContentText?.string
            for provider in item.attachments ?? [] {
                // What the sharing app offers, by type only (never its content): how a new app's
                // share is learned (docs/research/post-previews.md).
                Self.log.debug("share item types: \(provider.registeredTypeIdentifiers.joined(separator: " "), privacy: .public)")
                // The app's own preview picture of the link (some apps hand one over with it).
                if content.picture == nil, provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                   !provider.hasItemConformingToTypeIdentifier(UTType.url.identifier), let picture = await picture(provider) {
                    content.picture = picture
                    continue
                }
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
        // A link's text from the host is its title or a copy of the address, not a note from the
        // user: with no title from the item, a short text is the link's title.
        if content.url != nil {
            if content.title == nil, let text = content.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
               text != content.url?.absoluteString, !text.contains("://") {
                content.title = String(text.prefix(300))
            }
            content.text = nil
        } else {
            // A picture alone is not a link's preview: Plain's share takes links and text.
            content.picture = nil
        }
        if let text = content.text {
            content.text = String(String.UnicodeScalarView(text.unicodeScalars.prefix(ShareChoices.maxTextScalars)))
        }
        return content
    }

    private static let log = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser.share", category: "input")

    /// The picture as a card's (`CardBuilder.thumbnail`: at most 1,080 px, JPEG), made off the
    /// main thread; nil when it is too large to read here or no image.
    private static func picture(_ provider: NSItemProvider) async -> Data? {
        // As a file, checked for size and decoded from disk on the provider's own queue (the
        // file is gone when the handler returns): the whole picture is never in the extension's
        // memory.
        await withCheckedContinuation { done in
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { file, _ in
                done.resume(returning: file.flatMap {
                    CardBuilder.thumbnail(file: $0, wholeDecodePixels: CardBuilder.shareExtensionWholeDecodePixels)?.0
                })
            }
        }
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
