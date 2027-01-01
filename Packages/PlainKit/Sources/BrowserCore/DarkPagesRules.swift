import Foundation
import Synchronization

// How websites look, separate from Plain's own Appearance (docs/decisions.md, "Page appearance").
// The engine converts pages; these say what each site gets and whether to ask.

/// How a website is shown.
public enum PageAppearance: String, Sendable, Equatable, Codable, CaseIterable {
    /// As the site made it: a site with a light and a dark design follows Plain's colors.
    case off
    /// The site's own dark design where it has one, Plain's darkening where it doesn't.
    case dark
    /// The site's own light design where it has one, Plain's lightening where it doesn't.
    case light
}

/// The default for every site, and the sites with a choice of their own.
public struct PageAppearanceChoices: Sendable, Equatable, Codable {
    /// Nil until the user sets one for all sites (it then behaves as `.off`).
    public var defaultAppearance: PageAppearance?
    /// Each site's own choice (an exception to the default).
    public var sites: [String: PageAppearance]

    public init(defaultAppearance: PageAppearance? = nil, sites: [String: PageAppearance] = [:]) {
        self.defaultAppearance = defaultAppearance
        self.sites = sites
    }

    /// What `site` gets: its own choice, else the default.
    public func appearance(for site: String) -> PageAppearance {
        sites[site] ?? defaultAppearance ?? .off
    }

    /// Whether `site` has a choice of its own (the control says "This Site").
    public func hasOwnChoice(_ site: String) -> Bool { sites[site] != nil }

    /// For that site only; never changes the default. Picking what the default already is (Off with
    /// none) clears the site's own choice, so it follows the default again.
    public mutating func choose(_ appearance: PageAppearance, for site: String) {
        sites[site] = appearance == (defaultAppearance ?? .off) ? nil : appearance
    }

    public mutating func useForAllSites(from site: String) {
        defaultAppearance = appearance(for: site)
        sites[site] = nil
        // A site's own choice stays even when it now matches: it must survive the next change of
        // the default.
    }
}

/// The one suggestion to choose a page appearance, until the user answers it. One answer covers
/// both directions. An answer stays through Clear History and Data; the name of the site the card was left
/// unanswered on is browsing and goes (`DarkPagesSuggestionStore.forgetSite`).
public enum DarkPagesSuggestion: Sendable, Equatable, Codable {
    case neverAsked
    /// Shown and not answered (it left by itself, or something replaced it).
    case ignored(site: String, session: Int)
    /// No Thanks.
    case declined
    /// Use Dark or Use Light, a default chosen in Settings, or a page appearance picked by hand.
    case accepted

    /// By the answer so far; the page itself is the shell's and the engine's to check. After being
    /// ignored, it waits for another site in a later session.
    public func mayShow(onSite site: String, session: Int) -> Bool {
        switch self {
        case .neverAsked: true
        case .ignored(let last, let lastSession): last != site && session > lastSession
        case .declined, .accepted: false
        }
    }

    /// It showed on `site`: until answered, it counts as ignored.
    public func shown(onSite site: String, session: Int) -> DarkPagesSuggestion {
        switch self {
        case .neverAsked, .ignored: .ignored(site: site, session: session)
        case .declined, .accepted: self
        }
    }

    public var isAnswered: Bool { self == .declined || self == .accepted }

    /// Everything the shell knows when the suggestion's moment comes.
    public struct Moment: Sendable, Equatable {
        /// The page on screen: only `.available` asks.
        public var page: DarkPagesPage
        public var isPrivate: Bool
        /// The saved settings were read, so Turn On saves over what the user really has.
        public var settingsLoaded: Bool
        /// The bar shows whole (not collapsed or hidden), so the card has the pill to sit by.
        public var isBarShowing: Bool
        /// The keyboard, a sheet, the gallery, a menu, the reader, Find or another toast is up.
        public var isBusy: Bool
        /// The user already chose how websites look (a default page appearance): nothing to ask.
        public var hasDefault: Bool

        public init(
            page: DarkPagesPage, isPrivate: Bool, settingsLoaded: Bool, isBarShowing: Bool, isBusy: Bool,
            hasDefault: Bool = false
        ) {
            self.hasDefault = hasDefault
            self.page = page
            self.isPrivate = isPrivate
            self.settingsLoaded = settingsLoaded
            self.isBarShowing = isBarShowing
            self.isBusy = isBusy
        }
    }

    /// Never in a private tab (the answer is app-wide and remembered), never over something else.
    public func shouldShow(onSite site: String, session: Int, at moment: Moment) -> Bool {
        moment.page == .available && !moment.hasDefault && !moment.isPrivate && moment.settingsLoaded && moment.isBarShowing
            && !moment.isBusy && mayShow(onSite: site, session: session)
    }
}

public final class DarkPagesSuggestionStore: @unchecked Sendable {
    static let key = "PlainDarkPagesSuggestion"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = TestIsolation.defaults) {
        self.defaults = defaults
    }

    public var state: DarkPagesSuggestion {
        get { kept }
        set { Self.changes.withLock { _ in kept = newValue } }
    }

    /// The main thread writes here and a clear does off it, through every window's store: one change at a time.
    private static let changes = Mutex(())

    private var kept: DarkPagesSuggestion {
        get {
            guard let data = defaults.data(forKey: Self.key),
                  let state = try? JSONDecoder().decode(DarkPagesSuggestion.self, from: data) else { return .neverAsked }
            return state
        }
        set {
            guard newValue != kept, let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    static let sessionKey = "PlainDarkPagesSession"

    /// One per launch and per return from the background, kept across launches so "a later session"
    /// survives a relaunch.
    public var session: Int { defaults.integer(forKey: Self.sessionKey) }

    public func beginSession() {
        defaults.set(session + 1, forKey: Self.sessionKey)
    }

    /// Every clear of history. No page's site is empty, so the card may come on any site in a later session.
    public func forgetSite() {
        Self.changes.withLock { _ in
            guard case .ignored(_, let session) = kept else { return }
            kept = .ignored(site: "", session: session)
        }
    }

    /// An answer is final: once answered, nothing moves it back.
    public func answer(_ accepted: Bool) {
        Self.changes.withLock { _ in
            guard !kept.isAnswered else { return }
            kept = accepted ? .accepted : .declined
        }
    }
}
