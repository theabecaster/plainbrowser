import Foundation

/// What a window showed when the app last left the foreground, so the next launch's first frame can
/// show the same page before the database and the web view are back (docs/decisions.md, "Launch:
/// the last tab first"). Kept small: it is read on the main thread before the first frame, from
/// user defaults.
public struct LaunchHint: Codable, Equatable, Sendable {
    /// The tab on screen. Launch shows its picture only if the restored session selects it.
    public var tabID: UUID
    /// The window that showed it.
    public var windowID: UUID
    /// The page's picture, a file beside the thumbnails. A new name for each save, so a hint always
    /// names the picture written for it.
    public var picture: String
    public var url: URL
    public var leftAt: Date
    /// The bar as it rested over the page, so nothing in the bar moves when the restored page
    /// arrives.
    public var canGoBack: Bool
    public var canGoForward: Bool
    /// Open page tabs besides this one (the rules' `others`).
    public var others: Int
    /// The page was not secure (http, or a certificate the user bypassed).
    public var notSecure: Bool

    public init(
        tabID: UUID, windowID: UUID, picture: String = "", url: URL, leftAt: Date, canGoBack: Bool = false, canGoForward: Bool = false, others: Int = 0,
        notSecure: Bool = false
    ) {
        self.tabID = tabID
        self.windowID = windowID
        self.picture = picture
        self.url = url
        self.leftAt = leftAt
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.others = others
        self.notSecure = notSecure
    }
}

/// What the screen opens to (docs/state-rules.md, "Launch and return").
public enum OpeningScreen: Equatable, Sendable {
    /// Search first, keyboard up: there is no tab to go back to.
    case search
    /// The last tab, exactly as it was: bar resting, no keyboard.
    case lastTab
    /// A fresh search, keyboard up, over the last tab under frosted paper; swipe down or tap
    /// outside to get back to it.
    case searchOverLastTab

    /// The case's name for the launch signpost. Written out: `String(describing:)` reflects on the
    /// type the first time, a few milliseconds inside the launch's first frame.
    public var name: String {
        switch self {
        case .search: "search"
        case .lastTab: "lastTab"
        case .searchOverLastTab: "searchOverLastTab"
        }
    }
}

/// When Plain opens to the last tab and when to a fresh search over it.
public enum LaunchRules {
    /// A cold launch. `hint` is what the window showed when the app left. A link from another app
    /// is opened by the caller instead and never asks.
    public static func opening(hint: LaunchHint?, now: Date) -> OpeningScreen {
        guard let hint else { return .search }
        return isLongAway(since: hint.leftAt, now: now) ? .searchOverLastTab : .lastTab
    }

    /// A return from the background with the app still running. A long absence opens a fresh search
    /// over the page on screen, unless the user is in the middle of something (the gallery, a
    /// sheet, the search field) or the page is busy (media, fullscreen, a download).
    public static func onReturn(
        awayFrom leftAt: Date, now: Date, showsPage: Bool, isOccupied: Bool
    ) -> OpeningScreen? {
        guard isLongAway(since: leftAt, now: now), !isOccupied else { return nil }
        return showsPage ? .searchOverLastTab : .search
    }

    /// A clock that went backwards counts as a short absence.
    public static func isLongAway(since leftAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(leftAt) >= FixedChoices.freshSearchAfter
    }
}
