import Foundation

/// When a remembered page's picture gives way to the live page (the last tab after a launch, a
/// post opened from Messages or from a proof): never to a blank page (fix-relaunch-white, design
/// lead 2026-12-16). It leaves once the page has painted, when the load failed (its error page
/// shows), when the person stopped it or went somewhere else. A load that never begins is started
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
        /// The tab's web view is live (attached to a page, not discarded).
        public var isLive: Bool
        public var isLoading: Bool
        /// The current navigation has painted something (first contentful paint, or its finish
        /// and two frames).
        public var hasPainted: Bool
        /// The load failed or waits for a resubmit: the error page is what shows.
        public var failed: Bool
        /// The person stopped the load.
        public var stopped: Bool
        /// Seconds since the hold asked the tab to load; nil while it has not.
        public var askedFor: TimeInterval?

        public init(
            held: TimeInterval, restoredFor: TimeInterval?, isLive: Bool, isLoading: Bool, hasPainted: Bool,
            failed: Bool = false, stopped: Bool = false, askedFor: TimeInterval? = nil
        ) {
            self.held = held
            self.restoredFor = restoredFor
            self.isLive = isLive
            self.isLoading = isLoading
            self.hasPainted = hasPainted
            self.failed = failed
            self.stopped = stopped
            self.askedFor = askedFor
        }

        /// Nothing under the picture has begun: no live page, no load.
        var nothingBegun: Bool { !isLive && !isLoading && !hasPainted }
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
        /// The person stopped it: the tab's stopped state shows.
        case stopped
        /// Nothing began even when asked (or the session never came back): the tab's error state
        /// with Reload shows.
        case neverStarted
    }

    public static func step(_ s: State) -> Step {
        if s.failed { return .drop(.failed) }
        if s.stopped { return .drop(.stopped) }
        if s.hasPainted { return .drop(.painted) }
        guard let restored = s.restoredFor else {
            // The session (or the tab) never arrived: nothing will start under the picture.
            return s.held >= FixedChoices.launchHoldNeverStarted ? .drop(.neverStarted) : .hold
        }
        guard s.nothingBegun else { return .hold }
        if let asked = s.askedFor {
            return asked >= FixedChoices.launchHoldNeverStarted ? .drop(.neverStarted) : .hold
        }
        return restored >= FixedChoices.launchHoldStartAfter ? .startLoad : .hold
    }

    /// Past the first moments the picture eases back (about half strength over the page's
    /// paper), so it reads as the remembered page, not the live one.
    public static func isEased(held: TimeInterval) -> Bool {
        held >= Double(FixedChoices.launchPictureMaxHold.components.seconds)
            + Double(FixedChoices.launchPictureMaxHold.components.attoseconds) / 1e18
    }
}
