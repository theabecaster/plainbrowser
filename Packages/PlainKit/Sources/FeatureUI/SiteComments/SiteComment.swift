#if os(iOS) && DEBUG
import BrowserCore
import DesignSystem
import Foundation
import SwiftUI

// Site Comments, the design prototype (docs/research/site-comments.md, section 8; captures in
// docs/research/site-comments-design.md). Debug builds only, on fake data: nothing here is
// compiled into Release. Phase 1b builds on these files: it drops the `DEBUG` condition, gives
// the model a real `SiteCommentsClient`, and moves the values of `SiteCommentsChoices` into
// `FixedChoices` ("Site Comments").

/// One comment or reply as the sheet shows it.
nonisolated public struct SiteComment: Identifiable, Equatable, Sendable {
    public enum State: Sendable { case visible, deleted }

    public let id: UUID
    /// The author's handle, without the "@"; nil for a deleted parent.
    public var handle: String?
    public var isOwn: Bool
    /// Replies only: the handle replied to when it is not the parent's author ("@ana" before the text).
    public var replyTo: String?
    public var body: String
    public var created: Date
    public var likeCount: Int
    /// This phone liked it (the heart is the phone's memory, section 5).
    public var isLiked: Bool
    public var replyCount: Int
    public var state: State
    /// Sent, not yet answered by the server: drawn at 60 %.
    public var isPending: Bool

    public init(
        id: UUID = UUID(), handle: String?, isOwn: Bool = false, replyTo: String? = nil, body: String, created: Date,
        likeCount: Int = 0, isLiked: Bool = false, replyCount: Int = 0, state: State = .visible, isPending: Bool = false
    ) {
        self.id = id
        self.handle = handle
        self.isOwn = isOwn
        self.replyTo = replyTo
        self.body = body
        self.created = created
        self.likeCount = likeCount
        self.isLiked = isLiked
        self.replyCount = replyCount
        self.state = state
        self.isPending = isPending
    }
}

/// What the sheet shows in the list's place.
nonisolated public enum SiteCommentsPhase: Equatable, Sendable {
    /// Before the first answer: nothing for `SiteCommentsChoices.loadingDelay`, then the spinner.
    case loading
    /// The thread, with comments or empty.
    case thread
    /// The read failed; Try Again reads again.
    case failed(SiteCommentsLoadFailure)
    /// No thread to show, and no button: these win over everything else in the sheet.
    case off(SiteCommentsOff)
}

nonisolated public enum SiteCommentsLoadFailure: Equatable, Sendable {
    case offline, server
}

nonisolated public enum SiteCommentsOff: Equatable, Sendable {
    /// The owner switched this host off (`comments host <host> off`).
    case host
    /// The site's owner asked for Site Comments off (the global opted-out list).
    case optedOut
    /// `comments mode off`.
    case everywhere
}

/// Who is looking, for what the composer's place holds and which actions lead to sign-in.
nonisolated public enum SiteCommentsAccount: Equatable, Sendable {
    case signedOut
    /// A Passport with a handle. `hasConversations`: Send in Messages has somewhere to go.
    case signedIn(handle: String, hasConversations: Bool)
    /// A banned account reads; its composer is moderation's notice line.
    case banned(rule: Int)
}

/// A post the server refused or that did not arrive.
nonisolated public enum SiteCommentsPostFailure: Error, Equatable, Sendable {
    case offline, server
    case blockedText, linksNotAllowed, tooManyLinks, blockedLink, duplicate
    /// A limit, with the server's `retry_after_s`.
    case limited(seconds: Int)

    /// Try Again shows only where a retry can help.
    public var canRetry: Bool {
        switch self {
        case .offline, .server: true
        default: false
        }
    }
}

/// The report categories (messages-moderation.md §3), in the app's words.
nonisolated public enum SiteCommentReportCategory: Int, CaseIterable, Identifiable, Sendable {
    case childSafety = 1, threats, harassment, spam, other

    public var id: Int { rawValue }

    var title: String {
        switch self {
        case .childSafety: String(localized: "Child safety")
        case .threats: String(localized: "Threats or self-harm")
        case .harassment: String(localized: "Harassment or unwanted sexual content")
        case .spam: String(localized: "Spam or scam")
        case .other: String(localized: "Something else")
        }
    }
}

/// The values Plain decides for Site Comments. They move to `FixedChoices` with phase 1b.
nonisolated public enum SiteCommentsChoices {
    /// A comment's longest text, in Unicode scalars (section 7).
    public static let bodyLimit = 500
    /// The counter shows from here: the last 50 characters, when the limit starts to matter.
    public static let counterFrom = 450
    /// A report's note (section 10).
    public static let noteLimit = 280
    /// Nothing shows for this long while the thread loads: a fast answer never flashes a spinner.
    public static let loadingDelay: Duration = .milliseconds(500)
    /// The field grows to this many lines, or a quarter of the sheet, whichever is less.
    public static let composerLines = 5
    public static let composerShare: CGFloat = 0.25
    /// A link shows as its host and this much of its path.
    public static let linkPathLength = 24
    /// A comment opened from a card keeps the accent on its ground for this long, at this strength.
    public static let sharedTintHold: Duration = .seconds(1)
    public static let sharedTintOpacity = 0.12
    /// A pending comment's opacity until the server answers.
    public static let pendingOpacity = 0.6
    /// The text column's widest, as the summary's: a line a reader's eye can follow on an iPad.
    public static let readingWidth: CGFloat = 680
    /// A sub-thread's indent (`Spacing.l`).
    public static let replyIndent: CGFloat = 16
}

/// Site Comments' motion, every value from `Motion` (docs/research/site-comments.md, "Motion and
/// haptics"). Under Reduce Motion nothing moves: a change that would move something applies at
/// once (no animation here) inside the sheet's `Motion.crossfadeDuration` crossfade
/// (`SiteCommentsCrossfade`), as `Motion.crossfade` does for UIKit.
enum SiteCommentsMotion {
    private static var crossfade: Animation { .easeInOut(duration: Motion.crossfadeDuration) }
    private static func unlessReduced(_ animation: Animation) -> Animation? {
        Motion.prefersCrossfade ? nil : animation
    }

    /// Rows arriving (the first page, more replies, a later page): they fade in where they stand,
    /// as the address bar's suggestions do. No stagger.
    static var arrive: Animation { .linear(duration: Motion.suggestionFade) }
    /// The list making or closing room: a sub-thread opening or closing, a pending comment taking
    /// its place, a deleted or reported row going. The gallery's reflow.
    static var reflow: Animation? { unlessReduced(Motion.reflow) }
    /// Small changes in place: a pending row turning full, Post and the reply capsule coming and
    /// going, the counter.
    static var quick: Animation? { unlessReduced(Motion.quick) }
    /// The heart's fill: a small spring with a little give, the one move here a finger starts.
    static var like: Animation? { unlessReduced(Motion.cardReturn) }
    /// One state's content leaving before the next arrives (a thread that turned off, a retry):
    /// the import screen's step change, so two states' words never show at once.
    static var stateLeave: Animation { .linear(duration: Motion.stepFadeOut) }
    static var stateArrive: Animation { .linear(duration: Motion.suggestionFade).delay(Motion.stepFadeOut) }
    /// A root with replies turning into "Deleted comment" in place, and the shared comment's tint
    /// fading.
    static var inPlace: Animation { crossfade }
}

/// Every sentence Site Comments shows (docs/research/site-comments.md, "Strings").
enum SiteCommentsWording {
    static let title = String(localized: "Site Comments")
    static let publicLine = String(localized: "Public. Not affiliated with this site.")
    static let empty = String(localized: "No comments yet.")
    static let field = String(localized: "Add a comment")
    static let posting = String(localized: "Posting…")
    static let signIn = String(localized: "Sign In to Comment")
    static let paused = String(localized: "Commenting is paused right now.")
    static let deleted = String(localized: "Deleted comment")
    static let gone = String(localized: "This comment is no longer here.")
    static let moreReplies = String(localized: "More Replies")
    static let hideReplies = String(localized: "Hide Replies")
    static let tryAgain = String(localized: "Try Again")

    static func replying(to handle: String) -> String { String(localized: "Replying to @\(handle)") }
    static func replies(_ count: Int) -> String {
        count == 1 ? String(localized: "1 Reply") : String(localized: "\(count) Replies")
    }
    static func moreReplies(_ count: Int) -> String {
        count == 1 ? String(localized: "1 More Reply") : String(localized: "\(count) More Replies")
    }
    static func banned(rule: Int) -> String { String(localized: "Your account was ended for breaking rule \(rule).") }

    static func message(_ failure: SiteCommentsLoadFailure) -> String {
        switch failure {
        case .offline: String(localized: "You're offline.")
        case .server: String(localized: "Site Comments couldn't load.")
        }
    }

    static func message(_ off: SiteCommentsOff) -> String {
        switch off {
        case .host: String(localized: "Comments are off for this site.")
        case .optedOut: String(localized: "This site's owner turned off Site Comments.")
        case .everywhere: String(localized: "Site Comments are off right now.")
        }
    }

    static func message(_ failure: SiteCommentsPostFailure) -> String {
        switch failure {
        case .offline: String(localized: "You're offline.")
        case .server: String(localized: "Couldn't post.")
        case .blockedText: String(localized: "This comment can't be posted.")
        case .linksNotAllowed: String(localized: "Links can be posted after your first week.")
        case .tooManyLinks: String(localized: "Only 2 links fit in a comment.")
        case .blockedLink: String(localized: "This link can't be posted.")
        case .duplicate: String(localized: "You already posted this.")
        case .limited(let seconds): String(localized: "You can post again in \(wait(seconds)).")
        }
    }

    /// The real wait: seconds under a minute, minutes under an hour, then hours.
    static func wait(_ seconds: Int) -> String {
        if seconds < 60 { return String(localized: "\(max(1, seconds)) s") }
        if seconds < 3600 { return String(localized: "\(Int((Double(seconds) / 60).rounded(.up))) min") }
        return String(localized: "\(Int((Double(seconds) / 3600).rounded(.up))) h")
    }

    /// A comment's age beside its handle: "now", "4m", "4h", "3d", "11mo", "2y".
    static func age(of date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return String(localized: "now")
        case ..<3600: return String(localized: "\(Int(seconds / 60))m")
        case ..<86400: return String(localized: "\(Int(seconds / 3600))h")
        case ..<(86400 * 30): return String(localized: "\(Int(seconds / 86400))d")
        case ..<(86400 * 365): return String(localized: "\(Int(seconds / (86400 * 30)))mo")
        default: return String(localized: "\(Int(seconds / (86400 * 365)))y")
        }
    }

    /// The same for VoiceOver: "4 hours ago".
    static func spokenAge(of date: Date, now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func likes(_ count: Int) -> String {
        count == 1 ? String(localized: "1 like") : String(localized: "\(count) likes")
    }
    static func spokenReplies(_ count: Int) -> String {
        count == 1 ? String(localized: "1 reply") : String(localized: "\(count) replies")
    }
    static func charactersLeft(_ count: Int) -> String {
        count == 1 ? String(localized: "1 character left") : String(localized: "\(count) characters left")
    }
}
#endif
