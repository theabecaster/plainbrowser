import Foundation

/// Facebook's video embed and Threads' embed answer a post they will not show (removed, private, a
/// wrong id) with a page of their own that sends the same messages and height as a post. Only the
/// embed's document tells them apart: Plain reads it once, with its own request (no cookies,
/// nothing of the user's), and such a post falls back to its page.
public enum EmbedDocumentCheck {
    public static func applies(to link: SocialLink) -> Bool {
        #if DEBUG
        // The test site's embeds are its own stand-ins.
        if PostViewTestSite.origin != nil { return false }
        #endif
        return link.platform == .facebook || link.platform == .threads
    }

    /// Whether the read may follow a redirect to `url`: https, on the platform's own site only
    /// (Facebook's video embed redirects `www.` to `m.facebook.com`). Anything else ends the read,
    /// which then shows the post.
    public static func mayFollow(_ url: URL?, on platform: SocialLink.Platform) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host()?.lowercased() else { return false }
        let sites: [String] = switch platform {
        case .facebook: ["facebook.com"]
        case .threads: ["threads.com", "threads.net"]
        default: []
        }
        return sites.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Whether the embed's document shows the post, by its structure, not its words, which follow
    /// the visitor's language.
    /// - Facebook: a video it plays names it (`videoID`) and its file (`.mp4`); the refusal has
    ///   neither.
    /// - Threads: the refusal is its `ErrorText` block and no post body (`BodyTextContainer`).
    /// When unsure (a document that has changed shape), the post shows.
    public static func showsPost(_ document: String, on platform: SocialLink.Platform) -> Bool {
        switch platform {
        case .facebook:
            let refused = document.contains("Video Unavailable") || document.contains("_496d")
            return document.contains("videoID") || document.contains(".mp4") || !refused
        case .threads:
            return document.contains("BodyTextContainer") || !document.contains("class=\"ErrorText\"")
        default:
            return true
        }
    }
}
