import CoreGraphics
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
    /// Something else asked for the bar.
    case bar
}

/// What needs the bars for a while and then is over.
public enum FramelessPause: String, Sendable, CaseIterable {
    /// A question of the page's that needs the address.
    case question
    /// Typing in the page: the address says for whom.
    case field
    /// The reader, whose way out is in the bar.
    case reader
}

/// What becomes of frameless in the state the window is in.
public enum FramelessOutcome: Equatable, Sendable {
    case stay, pause(FramelessPause), end(FramelessEnd)
}

/// The window as frameless sees it.
public struct FramelessState: Equatable, Sendable {
    /// The page's address: the committed one, or the one a load is about to show.
    public var url: URL?
    public var condition = PageCondition.loaded
    /// The page has drawn something and can be scrolled, whatever of it still loads.
    public var isReadable = true
    /// A field of the page has the keys, on screen or on a keyboard.
    public var isPageFieldFocused = false
    /// Plain has something of its own over or instead of the page: the address field, item picking,
    /// the switcher, Messages, the post viewer, Post View.
    public var isCovered = false
    /// Find on Page, which has a bar of its own.
    public var isFindOpen = false
    public var isReaderOpen = false
    /// A question that needs the address waits for its answer.
    public var hasOpenQuestion = false
    /// Two things are on screen: a split, or the side pane.
    public var hasOtherPane = false
    /// VoiceOver or Switch Control, which need the bar's buttons.
    public var usesAssistiveTech = false
    /// The bar is where reading leaves it, or on its way there: hidden at the bottom, the slim band
    /// at the top.
    public var isBarAway = false
    /// The window is active, and no other window of Plain's lies over it (the private lock, an update intro).
    public var isInFront = true

    public init(
        url: URL? = nil, condition: PageCondition = .loaded, isReadable: Bool = true, isPageFieldFocused: Bool = false, isCovered: Bool = false,
        isFindOpen: Bool = false, isReaderOpen: Bool = false, hasOpenQuestion: Bool = false,
        hasOtherPane: Bool = false, usesAssistiveTech: Bool = false, isBarAway: Bool = false, isInFront: Bool = true
    ) {
        self.url = url
        self.condition = condition
        self.isReadable = isReadable
        self.isPageFieldFocused = isPageFieldFocused
        self.isCovered = isCovered
        self.isFindOpen = isFindOpen
        self.isReaderOpen = isReaderOpen
        self.hasOpenQuestion = hasOpenQuestion
        self.hasOtherPane = hasOtherPane
        self.usesAssistiveTech = usesAssistiveTech
        self.isBarAway = isBarAway
        self.isInFront = isInFront
    }

    /// There is a page to be alone with. The last of its ads may take a minute more.
    var isReady: Bool { condition == .loaded || condition == .loading && isReadable }
}

public enum FramelessRules {
    /// Whether the icon may come up by itself as the bar goes away.
    public static func mayOffer(_ state: FramelessState) -> Bool {
        guard state.isInFront, state.isBarAway, state.isReady, !state.isFindOpen, let origin = FramelessOrigin(state.url) else { return false }
        return outcome(state, origin: origin) == .stay
    }

    /// Whether the person may go frameless, by whichever way: a web page that can be read, with nothing in the way,
    /// wherever the bar is.
    public static func mayHide(_ state: FramelessState) -> Bool {
        var state = state
        state.isBarAway = true
        return mayOffer(state)
    }

    /// What becomes of frameless, begun on `origin`: an end wins over a pause. A load on the same site is
    /// no reason for either, nor is Find, and where the bar is does not matter: frameless holds it away.
    public static func outcome(_ state: FramelessState, origin: FramelessOrigin) -> FramelessOutcome {
        if state.usesAssistiveTech { return .end(.accessibility) }
        if !origin.covers(state.url) { return .end(.origin) }
        switch state.condition {
        case .loading, .loaded: break
        case .failed, .crashed, .awaitingResubmit: return .end(.page)
        }
        if state.isCovered { return .end(.screen) }
        if state.hasOtherPane { return .end(.panes) }
        if state.hasOpenQuestion { return .pause(.question) }
        if state.isPageFieldFocused { return .pause(.field) }
        if state.isReaderOpen { return .pause(.reader) }
        return .stay
    }

    /// Whether a question asked in the name of `site` says whose it is: its host can be read.
    public static func namesItsSite(_ site: String) -> Bool { URL(string: site)?.host()?.isEmpty == false }

    /// Whether a question that names no site may be asked over the page on screen, whose address then says whose
    /// it is. Where the bars are away: only the page's own, with no sheet over it. With the bars here it is
    /// asked, as it always was.
    public static func mayAsk(
        from asker: (tab: TabID, origin: FramelessOrigin?), over shown: (tab: TabID, origin: FramelessOrigin?)?,
        barsAreAway: Bool, isUnderSheet: Bool
    ) -> Bool {
        guard barsAreAway else { return true }
        guard let shown, !isUnderSheet else { return false }
        return asker.tab == shown.tab && asker.origin == shown.origin
    }

    /// Whether a push begun on `origin` is still one: the same site, and controls that may go.
    public static func pushGoesOn(_ state: FramelessState, from origin: FramelessOrigin) -> Bool {
        origin.covers(state.url) && mayHide(state)
    }

    /// Whether more than a screen of the page is still to come: its last one has the footer and the way on. A short
    /// page has no other.
    public static func isClearOfTheEnd(offset: Double, pageHeight: Double, screenHeight: Double) -> Bool {
        pageHeight < screenHeight * FixedChoices.framelessShortPage || pageHeight - (offset + screenHeight) > screenHeight
    }

    /// Whether a top bar's reader has read far enough for the icon: as much past the slim band
    /// as hides the bottom bar past its pill.
    public static func hasReadEnough(pastBand travel: Double) -> Bool { travel >= FixedChoices.chromeHideDistance }
}

/// A site, for where the icon has been: looser than `FramelessOrigin`, which decides when the mode ends.
/// http or https, with `www.` or without, it is the same place to the person.
struct FramelessSite: Hashable {
    private let host: String
    private let port: Int?

    /// Nil for anything that is not a web page with a host.
    init?(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty
        else { return nil }
        if host.hasPrefix("www."), host.count > 4 { host.removeFirst(4) }
        self.host = host
        port = url.port == (scheme == "https" ? 443 : 80) ? nil : url.port
    }
}

/// How often the icon comes by itself on this device (`FramelessIconRecord`).
public enum FramelessIconHabit: Equatable, Sendable {
    /// At the first pause of each new page.
    case eachPage
    /// Once on each site, until the app is started again.
    case eachSite
    case never
}

/// Where the icon was seen in one window, in all its tabs, until the app is started again. What private tabs saw
/// is apart, and goes with the private session. Never saved.
public struct FramelessOffers {
    private struct Places {
        var sites = Set<FramelessSite>()
        /// The pages it stood its whole time on, by their address: a reload there is no new page.
        var pages = Set<URL>()
    }

    private var regular = Places()
    private var privately = Places()

    /// What one document has used up. Its tab keeps it, so another tab in between changes nothing, and the next
    /// document starts without it.
    public struct Page: Sendable {
        fileprivate var showings = 0
        fileprivate var isDone = false
        /// Since the reader last scrolled, the page moved the icon away once.
        private var wasDisturbed = false

        public init() {}

        /// The icon came up. It may again at the next pause, unless it is seen long enough (`FramelessOffers.seen`).
        public mutating func shown() { showings += 1 }

        /// The reader scrolled: the pause after it is a new one.
        public mutating func read() { wasDisturbed = false }

        /// The page moved the icon away before it was seen, which counts for nothing. True: it comes again by
        /// itself, once for each pause of the reader's, so a page that keeps moving does not make it blink.
        public mutating func disturbed() -> Bool {
            guard !isDone else { return false }
            showings = max(0, showings - 1)
            defer { wasDisturbed = true }
            return !wasDisturbed
        }
    }

    public init() {}

    public func mayOffer(on page: Page, at url: URL?, isPrivate: Bool, habit: FramelessIconHabit) -> Bool {
        guard habit != .never, !page.isDone, page.showings < FixedChoices.framelessButtonShowings,
              let url, let site = FramelessSite(url) else { return false }
        let places = isPrivate ? privately : regular
        return !places.pages.contains(url) && (habit == .eachPage || !places.sites.contains(site))
    }

    /// The icon stood long enough to be read, or the person went frameless there or came back from it.
    /// `wholeTime`: they let it stand as long as it does.
    public mutating func seen(on page: inout Page, at url: URL?, isPrivate: Bool, wholeTime: Bool) {
        page.isDone = true
        guard let url, let site = FramelessSite(url) else { return }
        var places = isPrivate ? privately : regular
        places.sites.insert(site)
        if wholeTime { places.pages.insert(url) }
        if isPrivate { privately = places } else { regular = places }
    }

    public mutating func privateSessionEnded() { privately = Places() }
}

/// Whether a page is quiet enough to be alone again: two good looks in a row, with the page where it was.
public struct FramelessQuiet: Equatable, Sendable {
    private var last: Double?

    public init() {}

    /// `offset`: where the page is scrolled to; nil while something is still going on.
    public mutating func look(_ offset: Double?) -> Bool {
        defer { last = offset }
        return offset != nil && offset == last
    }
}

/// Whether the person used the bars while they are here for the reader only. The input that closes the reader
/// is no use of them, and it is the newest there is.
public struct FramelessControlUse: Equatable, Sendable {
    public private(set) var happened = false
    private var beforeNewest = false
    private var newest: TimeInterval?

    public init() {}

    /// A touch on them; `time` tells one touch from the next, which several watchers report.
    public mutating func touched(at time: TimeInterval) {
        guard time != newest else { return }
        newest = time
        beforeNewest = happened
        happened = true
    }

    public mutating func keyPressed() { beforeNewest = happened }

    public mutating func forgiveNewest() { happened = beforeNewest }
}

/// A push of the address off its own edge: from where the bar was, and back there if it is given up.
public struct FramelessPush: Equatable, Sendable {
    /// Where the bar was as the finger took it: how collapsed at the bottom, or how much of a top bar was away.
    public let start: Double
    /// Where it is off the screen.
    public let end: Double
    /// The points of travel that move it by 1.
    public let length: Double
    /// From this travel on, letting go hides the controls.
    public let distance: Double

    /// `room`: for the small pill and the slim band, the points from where the finger landed to the edge.
    /// Nil for the whole bar, which always has enough.
    public init(from start: Double, to end: Double, length: Double, room: Double? = nil) {
        self.start = start
        self.end = end
        self.length = max(1, length)
        let share = (room ?? .infinity) * FixedChoices.framelessPushRoomShare
        distance = min(FixedChoices.framelessPushDistance, max(FixedChoices.framelessPushLeast, share))
    }

    /// The bar under a finger that went `travel` points toward the edge.
    public func place(at travel: Double) -> Double { min(end, start + max(0, travel) / length) }

    /// Whether the address, pushed `travel` points and let go at `speed` that way, goes on into frameless.
    public func enters(travel: Double, speed: Double) -> Bool {
        if abs(speed) >= FixedChoices.framelessPushFlick { return speed > 0 && travel > 0 }
        return travel >= distance
    }
}

/// How often frameless stepped aside for one page lately.
public struct FramelessPauses: Equatable, Sendable {
    private var times: [ContinuousClock.Instant] = []

    public init() {}

    /// One more. False: it is one too many, and the bars stay.
    public mutating func comesBack(at now: ContinuousClock.Instant = .now) -> Bool {
        times = times.filter { $0 + .seconds(FixedChoices.framelessPauseWindow) > now } + [now]
        return times.count < FixedChoices.framelessPauseLimit
    }
}

/// Where a page is under the icon.
public struct FramelessPlace: Equatable, Sendable {
    public let offset: CGPoint
    public let zoom: CGFloat

    public init(offset: CGPoint, zoom: CGFloat) {
        self.offset = offset
        self.zoom = zoom
    }

    /// Whether something else is under the icon once the page is at `place`: it moved, whichever way, or was zoomed.
    public func isLeft(at place: FramelessPlace) -> Bool {
        let far = CGFloat(FixedChoices.framelessButtonScroll)
        return abs(place.offset.x - offset.x) > far || abs(place.offset.y - offset.y) > far || abs(place.zoom - zoom) > 0.01
    }
}

/// The icon's one return, owed after Plain ended frameless itself: for another site, or a page that failed or
/// crashed. A field owes none: frameless comes back by itself after it.
public struct FramelessReturn: Equatable, Sendable {
    private var isOwed = false
    /// After a failure or a crash: only on the same site.
    private var origin: FramelessOrigin?
    /// The page it comes back on has replaced the one that was left.
    private var isThere = false

    public init() {}

    public mutating func ended(_ reason: FramelessEnd, on origin: FramelessOrigin?) {
        self = FramelessReturn()
        isOwed = [.origin, .page].contains(reason)
        if reason == .page { self.origin = origin }
    }

    /// Another document is on screen: the one it waits for, or one more, which ends it.
    public mutating func documentArrived() {
        if isThere { drop() } else { isThere = isOwed }
    }

    /// The document that was to follow is not coming: its load failed, was cancelled, or another took its place.
    /// After a failure or a crash the page is still to be loaded again.
    public mutating func documentIsNotComing() {
        if !isThere, origin == nil { drop() }
    }

    /// Used, or no longer owed: nothing is kept of where it was.
    public mutating func drop() { self = FramelessReturn() }

    /// Whether the icon comes back now. Never on the page that was left: that one may still show and say "loaded".
    public func isDue(_ state: FramelessState) -> Bool {
        isThere && FramelessRules.mayHide(state) && origin?.covers(state.url) != false
    }
}

/// How often the icon still comes by itself on this device: less, and then never, once it was passed over
/// several times in a row. More's Hide Controls stays.
@MainActor
public final class FramelessIconRecord {
    /// One for all windows.
    public static let shared = FramelessIconRecord(defaults: TestIsolation.defaults)

    /// Not `framelessIcon.ignoredInARow`: that one counted icons nobody had the time to read (builds before the
    /// first release, 2026-12-25).
    static let ignoredKey = "framelessIcon.passedOverInARow"
    static let takenKey = "framelessIcon.wasTaken"

    private let defaults: UserDefaults
    private var takes = 0

    init(defaults: UserDefaults) { self.defaults = defaults }

    public var habit: FramelessIconHabit {
        let ignored = defaults.integer(forKey: Self.ignoredKey)
        if ignored < FixedChoices.framelessIgnoredLimit { return .eachPage }
        return ignored < FixedChoices.framelessIgnoredLimitForGood ? .eachSite : .never
    }

    /// The person has used it, and knows it without its words.
    public var wasTaken: Bool { defaults.bool(forKey: Self.takenKey) }

    /// The icon comes up: what `ignored(_:)` wants to know later.
    public func shown() -> Int { takes }

    /// It stood its whole time and was passed over. Nothing if it was taken in another window meanwhile.
    public func ignored(_ showing: Int) {
        guard showing == takes else { return }
        defaults.set(defaults.integer(forKey: Self.ignoredKey) + 1, forKey: Self.ignoredKey)
    }

    /// The person went frameless by the icon.
    public func taken() {
        takes += 1
        defaults.set(true, forKey: Self.takenKey)
        defaults.set(0, forKey: Self.ignoredKey)
    }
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
