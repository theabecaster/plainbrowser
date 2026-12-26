import CoreGraphics
import Foundation

// Frameless mode's rules as plain values (docs/research/frameless-plan.md, section 2): the page
// alone on screen, with nothing of Plain's around it. The shell describes the state it is in and
// applies the answer; every "may it show, may it stay" is decided and tested here.

/// The site a page is on, for a question that names none and for a push under way.
///
/// With no address on screen, another site must never pass for the one that asks, so this is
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

    private static func defaultPort(isSecure: Bool) -> Int { isSecure ? 443 : 80 }
}

/// Why frameless ended (the `frameless.leave` signpost): the person's doing, all of them. The page never ends it.
public enum FramelessEnd: String, Sendable, CaseIterable {
    /// The person tapped the bottom edge.
    case edge
    /// Escape on a keyboard.
    case escape
    /// VoiceOver or Switch Control turned on.
    case accessibility
}

/// What needs the bars for a while and then is over: they go again by themselves, on whatever page is there by then.
public enum FramelessPause: String, Sendable, CaseIterable {
    /// A question of the page's that needs the address.
    case question
    /// Typing in the page: the address says for whom.
    case field
    /// The reader, whose way out is in the bar.
    case reader
    /// No web page to be alone with: Start, one that failed or crashed, or one that asks to send a form again.
    case page
    /// One of Plain's screens is there, or was asked for.
    case screen
    /// A split or the side pane.
    case panes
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
    /// The page has drawn something, whatever of it still loads.
    public var hasDrawn = true
    /// The keyboard is on screen for the page.
    public var isKeyboardUp = false
    /// The person is in a field of the page. A page that only put the focus there itself has nobody typing.
    public var isInPageField = false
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
    /// The window is active, and no other window of Plain's lies over it (the private lock, an update intro).
    public var isInFront = true

    public init(
        url: URL? = nil, condition: PageCondition = .loaded, hasDrawn: Bool = true, isKeyboardUp: Bool = false,
        isInPageField: Bool = false, isCovered: Bool = false, isFindOpen: Bool = false, isReaderOpen: Bool = false, hasOpenQuestion: Bool = false,
        hasOtherPane: Bool = false, usesAssistiveTech: Bool = false, isInFront: Bool = true
    ) {
        self.url = url
        self.condition = condition
        self.hasDrawn = hasDrawn
        self.isKeyboardUp = isKeyboardUp
        self.isInPageField = isInPageField
        self.isCovered = isCovered
        self.isFindOpen = isFindOpen
        self.isReaderOpen = isReaderOpen
        self.hasOpenQuestion = hasOpenQuestion
        self.hasOtherPane = hasOtherPane
        self.usesAssistiveTech = usesAssistiveTech
        self.isInFront = isInFront
    }

    fileprivate var isWebPage: Bool { FramelessOrigin(url) != nil }
}

public enum FramelessRules {
    /// Whether the person may go frameless, by whichever way: any web page on screen with nothing in the way, short
    /// or long, loading or not, and wherever the bar is. Asking for it says more than a field with the focus and no
    /// keyboard up.
    public static func mayHide(_ state: FramelessState) -> Bool {
        var state = state
        state.isInPageField = false
        return state.isInFront && !state.isFindOpen && state.isWebPage && outcome(state) == .stay
    }

    /// Whether the bars may go again by themselves: there is something to see once they are gone.
    public static func mayReturn(_ state: FramelessState) -> Bool {
        mayHide(state) && outcome(state) == .stay && (state.condition == .loaded || state.hasDrawn)
    }

    /// What becomes of frameless. Another site, another tab, a load and Find are no reason for anything, and where the
    /// bar is does not matter: frameless holds it away.
    public static func outcome(_ state: FramelessState) -> FramelessOutcome {
        if state.usesAssistiveTech { return .end(.accessibility) }
        switch state.condition {
        // A link's new tab has no address before its first page is there.
        case .loading: break
        case .loaded where state.isWebPage: break
        default: return .pause(.page)
        }
        if state.isCovered { return .pause(.screen) }
        if state.hasOtherPane { return .pause(.panes) }
        if state.hasOpenQuestion { return .pause(.question) }
        if state.isKeyboardUp || state.isInPageField { return .pause(.field) }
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
        return mayWarn(of: asker.tab, over: shown?.tab, barsAreAway: true, isUnderSheet: isUnderSheet) && asker.origin == shown?.origin
    }

    /// Whether the certificate warning may be asked. It names its own host, where the load was going, so the
    /// address on screen is not compared. Where the bars are away: only in the tab on screen, with no sheet over
    /// it, or the bars that come back would show another page's address under it. With the bars here, always.
    public static func mayWarn(of tab: TabID, over shown: TabID?, barsAreAway: Bool, isUnderSheet: Bool) -> Bool {
        !barsAreAway || tab == shown && !isUnderSheet
    }

    /// Whether a push begun on `origin` is still one: the same site, and controls that may go.
    public static func pushGoesOn(_ state: FramelessState, from origin: FramelessOrigin) -> Bool {
        origin.covers(state.url) && mayHide(state)
    }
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

/// Whether the person used the bars while they are here for a while, which means that they stay. The input that
/// closes the reader is no use of them, and it is the newest there is.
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

/// How often one page brought the bars back lately.
public struct FramelessPauses: Equatable, Sendable {
    private var times: [ContinuousClock.Instant] = []

    public init() {}

    /// One more. Where it is one too many, the bars stay at least until the instant this answers.
    public mutating func another(at now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
        let window = Duration.seconds(FixedChoices.framelessPauseWindow)
        times = times.filter { $0 + window > now } + [now]
        guard times.count >= FixedChoices.framelessPauseLimit else { return nil }
        return times[times.count - FixedChoices.framelessPauseLimit] + window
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
