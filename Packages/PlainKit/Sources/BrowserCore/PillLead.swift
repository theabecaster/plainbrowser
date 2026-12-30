/// The quiet word the resting address pill puts before the host ("Not Secure — host")
/// (docs/decisions.md, "The pill's lead word"). At most one shows, so the host always keeps its
/// room.
///
/// Precedence: Private, then Reader, Post View or Translated, then Not Secure. A wrong guess about
/// Private costs most. Reader and Translated say that what is on screen is not the page as the site
/// sent it. The page sheet's host still says Not Secure under any other word.
public enum PillLead: Equatable, Sendable {
    case `private`
    case reader
    /// Post View: Plain's own view of a social post in place of its page.
    case postView
    case translated
    case notSecure

    /// The lead for a page in this state; nil when the host stands alone.
    public static func resolve(
        isPrivate: Bool, isReader: Bool, isTranslated: Bool, notSecure: Bool, isPostView: Bool = false
    ) -> PillLead? {
        if isPrivate { return .private }
        // The reader shows the article's text; a translated page under it is not what is on screen.
        if isReader { return .reader }
        if isPostView { return .postView }
        if isTranslated { return .translated }
        if notSecure { return .notSecure }
        return nil
    }

    public var word: String {
        switch self {
        case .private: Words.private
        case .reader: Words.reader
        case .postView: Words.postView
        case .translated: Words.translated
        case .notSecure: Words.notSecure
        }
    }

    /// Looked up once: the pill asks for its word on every layout.
    private enum Words {
        static let `private` = String(localized: "pill.private", defaultValue: "Private", comment: "The pill's word before the host: this tab is private")
        static let reader = String(localized: "Reader")
        static let postView = String(localized: "Post View")
        static let translated = String(localized: "Translated")
        static let notSecure = String(localized: "Not Secure")
    }
}
