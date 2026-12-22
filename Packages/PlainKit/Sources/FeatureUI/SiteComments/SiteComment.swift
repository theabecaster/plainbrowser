#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import SwiftUI

// Site Comments (docs/research/site-comments.md, section 8; the design and its captures in
// docs/research/site-comments-design.md): the sheet's types, motion and words. The values Plain
// decides are in `FixedChoices` ("Site Comments").

/// One comment or reply as the sheet shows it.
nonisolated public struct SiteComment: Identifiable, Equatable, Sendable {
    public enum State: Sendable { case visible, deleted }

    public let id: UUID
    /// The author's account (what Block and a reply's `reply_to` name); nil for a deleted parent.
    public var authorID: String?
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
    /// The friends it mentions, as the server stored them (comment mentions, design §1.1): each
    /// shows by its name over its words `@handle`. Empty with the feature off.
    public var mentions: [SiteCommentMention]
    /// The site's owner hid it: it shows under "Hidden by" the site, not in the thread.
    public var isHidden = false
    /// The site's owner pinned it: first in the thread, with `pin.fill` before the username.
    public var isPinned = false

    public init(
        id: UUID = UUID(), authorID: String? = nil, handle: String?, isOwn: Bool = false, replyTo: String? = nil, body: String, created: Date,
        likeCount: Int = 0, isLiked: Bool = false, replyCount: Int = 0, state: State = .visible, isPending: Bool = false,
        mentions: [SiteCommentMention] = []
    ) {
        self.id = id
        self.authorID = authorID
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
        self.mentions = mentions
    }
}

/// What the sheet shows in the list's place.
nonisolated public enum SiteCommentsPhase: Equatable, Sendable {
    /// Before the first answer: nothing for `FixedChoices.commentsLoadingDelay`, then the spinner.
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
    /// Signed in, this phone still setting up Messages (review §4): the composer says so, never
    /// "Sign In to Comment" to someone who just did.
    case settingUp
    /// A banned account reads; its composer is moderation's notice line. `rule` is nil until the
    /// server has said which.
    case banned(rule: Int?)
}

/// What an answer said about the thread or the account, beyond the action that asked: the sheet
/// takes the new state, and says nothing more about the action.
nonisolated public enum SiteCommentsChange: Equatable, Sendable {
    /// Commenting is paused (`read_only`).
    case readOnly
    /// The thread turned off: the sheet reads again and shows that state alone.
    case off
    case signedOut
    case banned
    /// The comment acted on (or a reply's parent) is no longer here.
    case gone
}

/// A post the server refused or that did not arrive.
nonisolated public enum SiteCommentsPostFailure: Error, Equatable, Sendable {
    case offline, server
    case blockedText, linksNotAllowed, tooManyLinks, blockedLink, duplicate
    /// A limit, with the server's `retry_after_s`.
    case limited(seconds: Int)
    /// The draft stays; the sheet shows the new state in the composer's place.
    case changed(SiteCommentsChange)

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
    /// A root with replies turning into "Deleted comment" in place.
    static var inPlace: Animation { crossfade }
    /// The tint on the comment the sheet opened at (design lead, 2026-12-10): the tint alone is
    /// the signal, no scale on a full-width row. It comes in as a small state change (`quick`)
    /// and goes on the crossfade. Under Reduce Motion the same tint, in and out on plain linear
    /// fades.
    static var tintIn: Animation { Motion.prefersCrossfade ? .linear(duration: Motion.suggestionFade) : Motion.quick }
    static var tintOut: Animation { Motion.prefersCrossfade ? .linear(duration: Motion.crossfadeDuration) : crossfade }
}

/// Every sentence Site Comments shows (docs/research/site-comments.md, "Strings").
enum SiteCommentsWording {
    static let title = String(localized: "Site Comments")
    /// Whose words these are, and whose they are not: the site's name, never "this site".
    static func publicLine(host: String) -> String {
        String(localized: "Public comments from people who use Plain. Not run by \(host).")
    }
    /// The same for a site whose owner manages its comments (site claims, docs/research/
    /// site-claim-design.md §3.4): what the site can do, never who does it.
    static func claimedLine(host: String) -> String {
        String(localized: "Public comments from people who use Plain. \(host) can hide comments.")
    }
    static func hiddenRow(_ count: Int, host: String) -> String {
        count == 1 ? String(localized: "1 Hidden by \(host)") : String(localized: "\(count) Hidden by \(host)")
    }
    static func spokenHiddenRow(_ count: Int, host: String) -> String {
        count == 1 ? String(localized: "1 comment hidden by \(host)") : String(localized: "\(count) comments hidden by \(host)")
    }
    static func hiddenTitle(host: String) -> String { String(localized: "Hidden by \(host)") }

    // The site's owner's tools (site claims).
    static let hide = String(localized: "Hide")
    static let unhide = String(localized: "Unhide")
    static let pin = String(localized: "Pin")
    static let unpin = String(localized: "Unpin")
    static let pinned = String(localized: "Pinned")
    static let thisIsMySite = String(localized: "This Is My Site")
    static let yourSite = String(localized: "Your Site")
    static let slowMode = String(localized: "Slow Mode")
    static let turnOff = String(localized: "Turn Off Comments")
    static let turnOn = String(localized: "Turn On Comments")
    static func turnOffQuestion(host: String) -> String { String(localized: "Turn Off Comments for \(host)") }
    static let couldNotHide = String(localized: "Couldn't hide.")
    static let couldNotPin = String(localized: "Couldn't pin.")
    static let couldNotChange = String(localized: "Couldn't change that.")

    static let reported = String(localized: "Report sent. Thank you.")
    static let empty = String(localized: "No comments yet.")
    static let field = String(localized: "Add a comment")
    static let posting = String(localized: "Posting…")
    static let signIn = String(localized: "Sign In to Comment")
    static let paused = String(localized: "Commenting is paused right now.")
    /// A phone signed in but not set up yet (docs/research/new-device-keys.md §3.2): the way to
    /// finish, in the field's place, never a sentence with nothing to tap.
    static let settingUp = String(localized: "Finish Setting Up to Comment")
    static let deleted = String(localized: "Deleted comment")
    static let gone = String(localized: "This comment is no longer here.")
    static let moreReplies = String(localized: "More Replies")
    static let hideReplies = String(localized: "Hide Replies")
    static let tryAgain = String(localized: "Try Again")
    /// The username's VoiceOver label, and its hint where a tap opens the person.
    static func commenter(_ handle: String) -> String { String(localized: "@\(handle), commenter") }
    static let openHint = String(localized: "Double-tap to open.")

    // Comment mentions (docs/research/comment-mentions-design.md §5, "Strings").
    /// The comment's menu, for a reader the comment mentions; an incoming mention card's menu.
    static let removeMyName = String(localized: "Remove My Name")
    static let removeMyNameGlyph = "person.crop.circle.badge.minus"
    static let couldNotRemoveName = String(localized: "Couldn't remove your name.")
    static let ok = String(localized: "OK")
    /// The page capsule's `xmark`, for VoiceOver.
    static let leaveOutPage = String(localized: "Leave Out Page")
    /// The page capsule: the address to be sent, its scheme left out, everything else as sent.
    static func shownPage(_ page: String) -> String {
        page.hasPrefix("https://") ? String(page.dropFirst("https://".count)) : page
    }
    /// The page capsule, for VoiceOver: "Page, " and the address.
    static func spokenPage(_ page: String) -> String { String(localized: "Page, \(shownPage(page))") }

    static func replying(to handle: String) -> String { String(localized: "Replying to @\(handle)") }
    static func replies(_ count: Int) -> String {
        count == 1 ? String(localized: "1 Reply") : String(localized: "\(count) Replies")
    }
    static func moreReplies(_ count: Int) -> String {
        count == 1 ? String(localized: "1 More Reply") : String(localized: "\(count) More Replies")
    }
    /// The rule by its name, never its number: a number means nothing to the person reading it.
    static func banned(rule: Int?) -> String {
        guard let title = rule.flatMap(MessagesRule.title) else {
            return String(localized: "Your account was closed for breaking Plain's rules.")
        }
        return String(localized: "Your account was closed for breaking a rule: \(title).")
    }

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
        // Each refusal says how to post after all: the draft stays in the field.
        case .blockedText: String(localized: "This comment can't be posted. Change it and try again.")
        case .linksNotAllowed: String(localized: "New accounts can post links after a week. Remove the link to post now.")
        case .tooManyLinks: String(localized: "A comment can have 2 links. Remove the others to post.")
        case .blockedLink: String(localized: "This link can't be posted. Remove it to post.")
        case .duplicate: String(localized: "You already posted this.")
        case .limited(let seconds): String(localized: "You can post again in \(wait(seconds)).")
        // No line: the composer's place shows the new state.
        case .changed: ""
        }
    }

    /// A limit's line at `now`, counting down to `end`: "You can post again in 4 min.", then
    /// "3 min", down to the last seconds.
    static func limitLine(until end: Date, now: Date) -> String {
        message(SiteCommentsPostFailure.limited(seconds: max(1, Int(end.timeIntervalSince(now).rounded(.up)))))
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
    /// The server's clock can run a little ahead of the phone's: a fresh comment says "now", as
    /// it reads, never "in 0 seconds".
    static func spokenAge(of date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return String(localized: "now") }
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
    /// Past the limit, VoiceOver hears by how much, not "0 characters left" (review §4).
    static func charactersOver(_ count: Int) -> String {
        count == 1 ? String(localized: "1 character over the limit") : String(localized: "\(count) characters over the limit")
    }
    /// The counter, spoken: what is left, or how far over.
    static func counter(_ left: Int) -> String { left < 0 ? charactersOver(-left) : charactersLeft(left) }
    static let moreFailed = String(localized: "Couldn't load more comments.")
    /// Under an empty list while the thread has more pages that showed nothing here (every
    /// comment by a blocked account): the next page, asked by hand (bug audit W10).
    static let loadMore = String(localized: "Load More")
}
#endif
