import Foundation

// The help's place catalog (docs/research/team-friend-design.md §6.2): every place in Plain that a
// Plain Team answer may open, defined by the app. Ids, titles and availability live here (no UIKit);
// the routes and the arrival mark live in the UI layer (ShellUI, `HelpPlaceRouter`). An id not in
// this list is never shown as a card, whoever sent it.

/// One place the help can open. The raw value is the wire id (`team.place`) and the help
/// articles' `place:`; it never changes once shipped.
public enum HelpPlace: String, CaseIterable, Sendable, Codable, Hashable {
    // Settings, scrolled to the row.
    case settingsSearchEngine = "settings.searchEngine"
    case settingsTabLayout = "settings.tabLayout"
    case settingsArchiveTabs = "settings.archiveTabs"
    case settingsAppearance = "settings.appearance"
    case settingsPageAppearance = "settings.pageAppearance"
    case settingsAppIcon = "settings.appIcon"
    case settingsImport = "settings.import"
    case settingsAutofill = "settings.autofill"
    case settingsPrivacyReport = "settings.privacyReport"
    case settingsClearHistory = "settings.clearHistory"
    case settingsAbout = "settings.about"

    // The page sheet (More), with the item marked.
    case pageMenu = "page.menu"
    case pageReader = "page.reader"
    case pageTranslate = "page.translate"
    case pageSummarize = "page.summarize"
    case pageFind = "page.find"
    case pageShare = "page.share"
    case pageFavorite = "page.favorite"
    case pageReadLater = "page.readLater"
    case pageSend = "page.send"
    case pageComments = "page.comments"
    case pageListen = "page.listen"

    // Site Settings, with the item marked.
    case pageSiteSettings = "page.siteSettings"
    case pageContentBlocking = "page.contentBlocking"
    case pageCookieBanners = "page.cookieBanners"
    case pageZoom = "page.zoom"
    case pagePopups = "page.popups"
    case pageDesktopSite = "page.desktopSite"
    case pagePermissions = "page.permissions"
    /// The pill glyph's Appearance menu, else Site Settings › Appearance.
    case pageAppearance = "page.appearance"

    // Tabs.
    case tabsSwitcher = "tabs.switcher"
    case tabsPrivate = "tabs.private"
    case tabsArchived = "tabs.archived"
    /// The tabs button's menu, Reopen Closed Tab marked.
    case tabsMenu = "tabs.menu"

    // Places.
    case history = "history"
    case readingList = "readingList"
    case favorites = "favorites"
    case downloads = "downloads"

    // Messages and the Passport.
    case messages = "messages"
    case messagesNew = "messages.new"
    case messagesAddFriends = "messages.addFriends"
    case passport = "passport"
    case passportReadReceipts = "passport.readReceipts"
    case passportNotifications = "passport.notifications"
    case passportSignOut = "passport.signOut"
    case passportDeleteAccount = "passport.deleteAccount"

    /// The id as written on the wire and in the help; nil for an id this build does not know.
    public init?(id: String) { self.init(rawValue: id) }
    public var id: String { rawValue }

    /// Where the place lives, which decides how it opens and what it needs.
    public enum Area: Sendable, Equatable {
        case settings, pageSheet, siteSettings, pageAppearance, tabs, places, messages
    }

    public var area: Area {
        switch self {
        case .settingsSearchEngine, .settingsTabLayout, .settingsArchiveTabs, .settingsAppearance,
             .settingsPageAppearance, .settingsAppIcon, .settingsImport, .settingsAutofill,
             .settingsPrivacyReport, .settingsClearHistory, .settingsAbout:
            .settings
        case .pageMenu, .pageReader, .pageTranslate, .pageSummarize, .pageFind, .pageShare,
             .pageFavorite, .pageReadLater, .pageSend, .pageComments, .pageListen:
            .pageSheet
        case .pageSiteSettings, .pageContentBlocking, .pageCookieBanners, .pageZoom, .pagePopups,
             .pageDesktopSite, .pagePermissions:
            .siteSettings
        case .pageAppearance: .pageAppearance
        case .tabsSwitcher, .tabsPrivate, .tabsArchived, .tabsMenu: .tabs
        case .history, .readingList, .favorites, .downloads: .places
        case .messages, .messagesNew, .messagesAddFriends, .passport, .passportReadReceipts,
             .passportNotifications, .passportSignOut, .passportDeleteAccount:
            .messages
        }
    }

    /// The card's title: the place's name exactly as the app shows it (§5.4 checks articles
    /// against these and the app's other strings).
    public var title: String {
        switch self {
        case .settingsSearchEngine: String(localized: "Search Engine")
        case .settingsTabLayout: String(localized: "Tab Layout")
        case .settingsArchiveTabs: String(localized: "Archive Tabs")
        case .settingsAppearance: String(localized: "Appearance")
        case .settingsPageAppearance: String(localized: "Page Appearance")
        case .settingsAppIcon: String(localized: "App Icon")
        case .settingsImport: String(localized: "Import from Another Browser")
        case .settingsAutofill: AutoFillRules.settingsTitle
        case .settingsPrivacyReport: String(localized: "Privacy Report")
        case .settingsClearHistory: String(localized: "Clear History and Data")
        case .settingsAbout: String(localized: "About")
        case .pageMenu: String(localized: "More")
        case .pageReader: String(localized: "Reader")
        case .pageTranslate: String(localized: "Translate")
        case .pageSummarize: String(localized: "Summarize")
        case .pageFind: String(localized: "Find on Page")
        case .pageShare: String(localized: "Share")
        case .pageFavorite: String(localized: "Add to Favorites")
        case .pageReadLater: String(localized: "Read Later")
        case .pageSend: String(localized: "Send")
        case .pageComments: String(localized: "Comments")
        case .pageListen: String(localized: "Listen to Page")
        case .pageSiteSettings: String(localized: "Site Settings")
        case .pageContentBlocking: String(localized: "Content Blocking")
        case .pageCookieBanners: String(localized: "Cookie Banner Blocking")
        case .pageZoom: String(localized: "Zoom")
        case .pagePopups: "Pop-ups"
        case .pageDesktopSite: String(localized: "Desktop Site")
        case .pagePermissions: String(localized: "Site Settings")
        // The page's own Appearance menu; named in full so it never reads as Plain's Appearance.
        case .pageAppearance: String(localized: "Page Appearance")
        case .tabsSwitcher: String(localized: "Tabs")
        case .tabsPrivate: String(localized: "Private")
        case .tabsArchived: String(localized: "Archived Tabs")
        case .tabsMenu: String(localized: "Reopen Closed Tab")
        case .history: String(localized: "History")
        case .readingList: String(localized: "Reading List")
        case .favorites: String(localized: "Favorites")
        case .downloads: String(localized: "Downloads")
        case .messages: String(localized: "Messages")
        case .messagesNew: String(localized: "New Message")
        case .messagesAddFriends: String(localized: "Add Friends")
        case .passport: String(localized: "Passport")
        case .passportReadReceipts: String(localized: "Read Receipts")
        case .passportNotifications: String(localized: "Notifications")
        case .passportSignOut: String(localized: "Sign Out")
        case .passportDeleteAccount: String(localized: "Delete Account")
        }
    }

    /// The card's second line: where the place is, in the app's words ("Settings", "Site
    /// Settings"); nil when the title says it all.
    public var whereLine: String? {
        switch area {
        case .settings: String(localized: "Settings")
        case .pageSheet: self == .pageMenu ? nil : String(localized: "More")
        case .siteSettings: self == .pageSiteSettings || self == .pagePermissions ? String(localized: "More") : String(localized: "Site Settings")
        case .pageAppearance: String(localized: "Site Settings")
        case .tabs: self == .tabsSwitcher ? nil : String(localized: "Tabs")
        case .places: String(localized: "More")
        case .messages:
            switch self {
            case .messages, .passport: nil
            case .messagesNew, .messagesAddFriends: String(localized: "Messages")
            default: String(localized: "Passport")
            }
        }
    }

    /// The SF Symbol on the card, the one the place itself shows (checked against the app
    /// 2026-12-09: the sheet's Summarize, Comments, Site Settings' items, the places' Favorites,
    /// the switcher's Private side, the bar's Messages).
    public var glyph: String {
        switch self {
        case .settingsSearchEngine: "magnifyingglass"
        case .settingsTabLayout: "sidebar.left"
        case .settingsArchiveTabs: "archivebox"
        case .settingsAppearance: "paintpalette"
        case .settingsPageAppearance, .pageAppearance: "circle.lefthalf.filled"
        case .settingsAppIcon: "apps.iphone"
        case .settingsImport: "square.and.arrow.down"
        case .settingsAutofill: "rectangle.and.pencil.and.ellipsis"
        case .settingsPrivacyReport: "shield.lefthalf.filled"
        case .settingsClearHistory: "trash"
        case .settingsAbout: "info.circle"
        case .pageMenu: "ellipsis"
        case .pageReader: "doc.plaintext"
        case .pageTranslate: "translate"
        case .pageSummarize: "text.line.3.summary"
        case .pageFind: "doc.text.magnifyingglass"
        case .pageShare: "square.and.arrow.up"
        case .pageFavorite: "star"
        case .pageReadLater: "eyeglasses"
        case .pageSend: "paperplane"
        case .pageComments: "text.bubble"
        case .pageListen: "headphones"
        case .pageSiteSettings, .pagePermissions: "slider.horizontal.3"
        case .pageContentBlocking: "shield.lefthalf.filled"
        case .pageCookieBanners: "bubble.left.and.exclamationmark.bubble.right"
        case .pageZoom: "textformat.size"
        case .pagePopups: "rectangle.on.rectangle.angled"
        case .pageDesktopSite: "desktopcomputer"
        case .tabsSwitcher: "square.on.square"
        case .tabsPrivate: "plain.private"
        case .tabsArchived: "archivebox"
        case .tabsMenu: "arrow.uturn.backward"
        case .history: "clock"
        case .readingList: "eyeglasses"
        case .favorites: "star.square.on.square"
        case .downloads: "arrow.down.circle"
        case .messages: "bubble.left.and.bubble.right"
        case .messagesNew: "square.and.pencil"
        case .messagesAddFriends: "person.badge.plus"
        case .passport: "person.crop.circle"
        case .passportReadReceipts: "checkmark.message"
        case .passportNotifications: "bell"
        case .passportSignOut: "rectangle.portrait.and.arrow.right"
        case .passportDeleteAccount: "person.crop.circle.badge.minus"
        }
    }

    /// `places` without a card that reads the same as one before it: two articles may open the same
    /// place, and two places may look alike (Site Settings and its permissions).
    public static func distinctCards(_ places: [HelpPlace]) -> [HelpPlace] {
        var shown: [HelpPlace] = []
        for place in places where !shown.contains(where: { $0.title == place.title && $0.whereLine == place.whereLine }) {
            shown.append(place)
        }
        return shown
    }

    /// The first build that has the place (`since`, §6.2). Every place in this list shipped by
    /// the build that brought the catalog; a later place gets its own build number here.
    public var since: Int { HelpPlace.catalogSince }
    public static let catalogSince = 2612091530
}

/// What the app knows about the moment a card is drawn or tapped, for availability.
public struct HelpPlaceContext: Sendable, Equatable {
    /// A page is on screen in the window the place would open in.
    public var pageOpen: Bool
    /// The page is a regular web page (http or https, loaded or loading), not an error page, a
    /// PDF or the reader.
    public var regularPage: Bool
    /// Signed in to Messages.
    public var signedIn: Bool
    /// The page sheet items that show in the current state (`docs/state-rules.md` §4), by place.
    public var pageSheetItems: Set<HelpPlace>
    /// The Downloads list has a row.
    public var downloadsListed: Bool
    /// The app icon can change on this device.
    public var appIconChangeable: Bool
    /// The tab layout setting applies (a wide screen).
    public var tabLayoutApplies: Bool
    /// The switcher has a card to show (a tab of the user's, or the page on screen).
    public var switcherOpens: Bool

    public init(pageOpen: Bool = false, regularPage: Bool = false, signedIn: Bool = false,
                pageSheetItems: Set<HelpPlace> = [], downloadsListed: Bool = false,
                appIconChangeable: Bool = true, tabLayoutApplies: Bool = true, switcherOpens: Bool = true) {
        self.pageOpen = pageOpen
        self.regularPage = regularPage
        self.signedIn = signedIn
        self.pageSheetItems = pageSheetItems
        self.downloadsListed = downloadsListed
        self.appIconChangeable = appIconChangeable
        self.tabLayoutApplies = tabLayoutApplies
        self.switcherOpens = switcherOpens
    }
}

/// Whether a card's Open works now, and if not, the one line said in its place (§2.4).
public enum HelpPlaceAvailability: Sendable, Equatable {
    case available
    /// Needs a page on screen: "Open a page first."
    case needsPage
    /// Needs this kind of page (the control does not show on the page on screen).
    case notOnThisPage
    /// Needs Messages: "Sign in to Messages first."
    case needsSignIn
    /// Not on this device or screen (an app icon that cannot change, Tab Layout on a phone).
    case notHere

    /// The line shown in place of Open; nil when it opens.
    public var line: String? {
        switch self {
        case .available: nil
        case .needsPage: String(localized: "Open a page first.")
        case .notOnThisPage: String(localized: "Not on this page.")
        case .needsSignIn: String(localized: "Sign in to Messages first.")
        case .notHere: String(localized: "Not available here.")
        }
    }
}

extension HelpPlace {
    /// Every way `availability(in:)` can answer for this place, whatever the window: a card is
    /// measured for the longest of them, so it never changes size or cuts its words when the
    /// answer changes under it.
    public var possibleAvailabilities: [HelpPlaceAvailability] {
        switch area {
        case .settings: self == .settingsAppIcon || self == .settingsTabLayout ? [.available, .notHere] : [.available]
        case .pageSheet: self == .pageMenu ? [.available, .needsPage] : [.available, .needsPage, .notOnThisPage]
        case .siteSettings, .pageAppearance: [.available, .needsPage, .notOnThisPage]
        case .tabs: self == .tabsSwitcher || self == .tabsPrivate ? [.available, .needsPage] : [.available]
        case .places: self == .downloads ? [.available, .notHere] : [.available]
        case .messages: [.available, .needsSignIn]
        }
    }

    /// The rule of §6.2's last column, checked when the card shows and again at the tap.
    public func availability(in context: HelpPlaceContext) -> HelpPlaceAvailability {
        switch area {
        case .settings:
            if self == .settingsAppIcon, !context.appIconChangeable { return .notHere }
            if self == .settingsTabLayout, !context.tabLayoutApplies { return .notHere }
            return .available
        case .pageSheet:
            guard context.pageOpen else { return .needsPage }
            if self == .pageMenu { return .available }
            return context.pageSheetItems.contains(self) ? .available : .notOnThisPage
        case .siteSettings, .pageAppearance:
            guard context.pageOpen else { return .needsPage }
            return context.regularPage ? .available : .notOnThisPage
        case .tabs:
            // With no tab of the user's the switcher has nothing to show: a page opened is one.
            if self == .tabsSwitcher || self == .tabsPrivate, !context.switcherOpens { return .needsPage }
            return .available
        case .places:
            if self == .downloads, !context.downloadsListed { return .notHere }
            return .available
        case .messages:
            return context.signedIn ? .available : .needsSignIn
        }
    }
}
