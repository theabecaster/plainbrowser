import Foundation

// Frameless mode's rules as plain values (docs/research/frameless-plan.md, section 2): the page
// alone on screen, with nothing of Plain's around it. The shell describes the state it is in and
// applies the answer; every "may it show, may it stay" is decided and tested here.

/// The site a page was on when the person went frameless.
///
/// With no address on screen, another site must never pass for the one that was read, so this is
/// the full origin. Only two differences are forgiven, since sites make them between their own
/// pages: a leading `www.`, and the move from http to https.
public struct FramelessOrigin: Equatable, Sendable {
    private let isSecure: Bool
    private let host: String
    private let port: Int

    /// Nil for anything that is not a web page with a host.
    public init?(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty
        else { return nil }
        if host.hasPrefix("www."), host.count > 4 { host.removeFirst(4) }
        isSecure = scheme == "https"
        self.host = host
        port = url.port ?? Self.defaultPort(isSecure: isSecure)
    }

    /// Whether `url` is still the site this origin was noted on.
    public func covers(_ url: URL?) -> Bool {
        guard let other = FramelessOrigin(url), other.host == host else { return false }
        if other.isSecure == isSecure { return other.port == port }
        // The upgrade, between the schemes' own ports only.
        return !isSecure && port == Self.defaultPort(isSecure: false) && other.port == Self.defaultPort(isSecure: true)
    }

    /// The origin to hold on to once `url` has committed: a site that moved to https stays there, and
    /// a page of it over http later is another site.
    public func committed(_ url: URL?) -> FramelessOrigin {
        guard !isSecure, covers(url), let other = FramelessOrigin(url), other.isSecure else { return self }
        return other
    }

    private static func defaultPort(isSecure: Bool) -> Int { isSecure ? 443 : 80 }
}

/// Why frameless ended (the `frameless.leave` signpost).
public enum FramelessEnd: String, Sendable, CaseIterable {
    /// The person tapped the bottom edge.
    case edge
    /// Escape on a keyboard.
    case escape
    /// A page of another site, or of none.
    case origin
    /// The page failed, crashed, or asks to send a form again.
    case page
    /// A field of the page took the keys.
    case field
    /// Another tab, or none, is on screen.
    case tab
    /// One of Plain's screens, a sheet or an alert came up.
    case screen
    /// A split or the side pane opened.
    case panes
    /// VoiceOver or Switch Control turned on.
    case accessibility
    /// The bar changed its kind (a fold, an unfold, a window resized across it).
    case barKind
    /// Something else asked for the bar.
    case bar
}

/// The window as frameless sees it.
public struct FramelessState: Equatable, Sendable {
    /// The page's address: the committed one, or the one a load is about to show.
    public var url: URL?
    public var condition = PageCondition.loaded
    /// A field of the page has the keys, on screen or on a keyboard.
    public var isPageFieldFocused = false
    /// Plain has something of its own over or instead of the page: the address field, Find, item
    /// picking, a sheet, a menu, the switcher, Messages, the post viewer, the reader.
    public var isCovered = false
    /// Two things are on screen: a split, or the side pane.
    public var hasOtherPane = false
    /// VoiceOver or Switch Control, which need the bar's buttons.
    public var usesAssistiveTech = false
    /// The bar is where reading leaves it, or on its way there: hidden at the bottom, the slim band
    /// at the top.
    public var isBarAway = false

    public init(
        url: URL? = nil, condition: PageCondition = .loaded, isPageFieldFocused: Bool = false, isCovered: Bool = false,
        hasOtherPane: Bool = false, usesAssistiveTech: Bool = false, isBarAway: Bool = false
    ) {
        self.url = url
        self.condition = condition
        self.isPageFieldFocused = isPageFieldFocused
        self.isCovered = isCovered
        self.hasOtherPane = hasOtherPane
        self.usesAssistiveTech = usesAssistiveTech
        self.isBarAway = isBarAway
    }
}

public enum FramelessRules {
    /// Whether the icon may show, and a tap on it go frameless.
    public static func mayOffer(_ state: FramelessState) -> Bool {
        guard state.isBarAway, state.condition == .loaded, let origin = FramelessOrigin(state.url) else { return false }
        return ending(state, origin: origin) == nil
    }

    /// Whether the icon may come back by itself, over the bars, after Plain ended frameless for another
    /// site or a field: once the page is ready, wherever the bar is.
    public static func mayOfferAgain(_ state: FramelessState) -> Bool {
        var state = state
        state.isBarAway = true
        return mayOffer(state)
    }

    /// Why a new layout of the window ends frameless; nil: it stays. A window that widens brings back
    /// a saved split with the same bar.
    public static func ending(keepsBarKind: Bool, showsSplit: Bool) -> FramelessEnd? {
        if !keepsBarKind { return .barKind }
        return showsSplit ? .panes : nil
    }

    /// Why frameless, begun on `origin`, must end now; nil: it stays. A load on the same site is no
    /// reason, and where the bar is does not matter: frameless holds it away.
    public static func ending(_ state: FramelessState, origin: FramelessOrigin) -> FramelessEnd? {
        if state.usesAssistiveTech { return .accessibility }
        if !origin.covers(state.url) { return .origin }
        switch state.condition {
        case .loading, .loaded: break
        case .failed, .crashed, .awaitingResubmit: return .page
        }
        if state.isPageFieldFocused { return .field }
        if state.isCovered { return .screen }
        if state.hasOtherPane { return .panes }
        return nil
    }

    /// Whether a top bar's reader has read far enough for the icon: a page long enough, and as much
    /// reading past the slim band as hides the bottom bar past its pill.
    public static func hasReadEnough(pastBand travel: Double, pageHeight: Double, screenHeight: Double) -> Bool {
        screenHeight > 0 && pageHeight >= screenHeight * FixedChoices.framelessMinimumScreens
            && travel >= FixedChoices.chromeHideDistance
    }
}

/// When the icon comes up on one page: once each time the bar goes away, and no more after
/// `FixedChoices.framelessOffersPerPage` offers nobody took, until another page loads.
public struct FramelessOffers {
    private var made = 0
    private var isMadeThisTime = false

    public init() {}

    public var mayOffer: Bool { !isMadeThisTime && made < FixedChoices.framelessOffersPerPage }

    public mutating func offered() {
        made += 1
        isMadeThisTime = true
    }

    /// The person went frameless: the page's offers are wanted.
    public mutating func taken() { made = 0 }

    public mutating func barCameBack() { isMadeThisTime = false }

    /// Another page loads, or another tab shows.
    public mutating func pageChanged() { made = 0 }
}

/// Whether the hint about the way back is done for good: it shows on each entry until the person has
/// come back by the bottom edge once, in an entry where the hint was on screen long enough to be read
/// (`FixedChoices.framelessHintRead`). A tap on the edge before that may be an accident, and says
/// nothing about knowing the way. Its × closes it for that time only.
public enum FramelessHintRecord {
    static let learnedKey = "framelessHint.readAndUsed"
    /// Set by any tap on the edge, also before the hint had shown; only builds before the first release
    /// wrote it (2026-12-24).
    static let retiredKey = "framelessHint.learned"

    /// From `defaults` (`TestIsolation.defaults`: an isolated run never sees the owner's record).
    public static func mayShow(in defaults: UserDefaults) -> Bool {
        if defaults.object(forKey: retiredKey) != nil { defaults.removeObject(forKey: retiredKey) }
        return !defaults.bool(forKey: learnedKey)
    }

    /// The bars are back. `wasRead`: the hint was up in this entry, for its reading time.
    public static func cameBack(_ end: FramelessEnd, wasRead: Bool, in defaults: UserDefaults) {
        if end == .edge, wasRead { defaults.set(true, forKey: learnedKey) }
    }
}
