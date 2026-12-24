import Foundation

/// When a remembered page's picture gives way to the live page (the last tab after a launch, a
/// post opened from Messages or from a proof): never to a blank page (fix-relaunch-white, design
/// lead 2026-12-16). It leaves once the page has painted, when the load failed (its error page
/// shows), when the load ended with no paint seen, or when the person went somewhere else or
/// touched it (the hotfix of 2026-12-17: a picture that never left froze the page under it);
/// a load stopped before it painted keeps the
/// picture, eased, with Reload in the bar. A load that never begins is started
/// once; if that brings nothing either, the tab's error state shows. Past
/// `FixedChoices.launchPictureMaxHold` the picture eases back so it reads as the remembered page
/// while the bar shows the load. Pure: the browser asks it every beat.
public enum LaunchHoldRules {
    /// What the tab under the picture is doing, read at one beat.
    public struct State: Equatable, Sendable {
        /// Seconds since the picture went up.
        public var held: TimeInterval
        /// Seconds since the tab under the picture is the one on screen (a launch: since the saved
        /// session came back); nil until then.
        public var restoredFor: TimeInterval?
        /// A navigation of the tab began since it came under the picture (or is running): a web
        /// view made for it is not enough, its restore may never start.
        public var hasBegun: Bool
        public var isLoading: Bool
        /// The current navigation has painted something (first contentful paint, or its finish
        /// and two frames).
        public var hasPainted: Bool
        /// The load failed or waits for a resubmit: the error page is what shows.
        public var failed: Bool
        /// The person stopped the load before the page painted: the picture stays, eased, with
        /// Reload in the bar (a stopped page that never painted is white).
        public var stopped: Bool
        /// Seconds since the hold asked the tab to load; nil while it has not.
        public var askedFor: TimeInterval?
        /// Seconds since the tab's load ended with no paint seen; nil while it loads or before
        /// any load began.
        public var loadEndedFor: TimeInterval?

        public init(
            held: TimeInterval, restoredFor: TimeInterval?, hasBegun: Bool, isLoading: Bool, hasPainted: Bool,
            failed: Bool = false, stopped: Bool = false, askedFor: TimeInterval? = nil, loadEndedFor: TimeInterval? = nil
        ) {
            self.held = held
            self.restoredFor = restoredFor
            self.hasBegun = hasBegun
            self.isLoading = isLoading
            self.hasPainted = hasPainted
            self.failed = failed
            self.stopped = stopped
            self.askedFor = askedFor
            self.loadEndedFor = loadEndedFor
        }

        /// Nothing under the picture has begun: no navigation, no load, no paint.
        var nothingBegun: Bool { !hasBegun && !isLoading && !hasPainted }
    }

    public enum Step: Equatable, Sendable {
        /// Keep the picture.
        case hold
        /// Keep it, and start the tab's load: nothing else did.
        case startLoad
        /// Let it go, for this reason (the handoff signpost's).
        case drop(Reason)
    }

    public enum Reason: String, Sendable {
        /// The live page has painted.
        case painted
        /// The load failed: its error page shows.
        case failed
        /// Nothing began even when asked (or the session never came back): the tab's error state
        /// with Reload shows.
        case neverStarted
        /// The load ended and no paint was seen (`FixedChoices.launchHoldAfterLoad`): the page is
        /// what there is.
        case loaded
        /// The person touched the picture: the page is theirs now, as it is.
        case touched
        /// The hold has a limit of its own (`FixedChoices.cardFaceMaxHold`) and it passed.
        case tooLong
    }

    public static func step(_ s: State) -> Step {
        if s.failed { return .drop(.failed) }
        if s.hasPainted { return .drop(.painted) }
        if s.stopped { return .hold }
        guard let restored = s.restoredFor else {
            // The session (or the tab) never arrived: nothing will start under the picture.
            return s.held >= FixedChoices.launchHoldNeverStarted ? .drop(.neverStarted) : .hold
        }
        guard s.nothingBegun else {
            if !s.isLoading, let ended = s.loadEndedFor, ended >= FixedChoices.launchHoldAfterLoad { return .drop(.loaded) }
            return .hold
        }
        if let asked = s.askedFor {
            return asked >= FixedChoices.launchHoldNeverStarted ? .drop(.neverStarted) : .hold
        }
        return restored >= FixedChoices.launchHoldStartAfter ? .startLoad : .hold
    }

    /// Past the first moments, or once the person stopped the load, the picture eases back (about
    /// half strength over the page's paper), so it reads as the remembered page, not the live one.
    public static func isEased(_ s: State) -> Bool {
        let first = FixedChoices.launchPictureMaxHold.components
        return s.stopped || s.held >= Double(first.seconds) + Double(first.attoseconds) / 1e18
    }
}
