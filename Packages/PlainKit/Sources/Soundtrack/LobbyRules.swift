import BrowserCore
import Foundation

/// When Plain's own places play music (docs/research/lobby-music.md), with no audio, no clock
/// and no UI in it: what the app says and the time in, commands out. `LobbyMusic` (FeatureUI)
/// owns one and does what it says.
///
/// One *visit* is a stretch with a place in front. Its music begins after a dwell, is held
/// (silent, the clock running on) while a page shows or the keyboard is up, rejoins the same
/// clock on a return, and ends when a rule forbids it or the hold outlasts its limit.
public struct LobbyRules: Sendable {
    /// Everything the rules read (§1.1), as one value: the owner hands over a fresh one on every
    /// change and before every wake, so a begin or a rejoin is never decided on a stale input.
    /// An input nobody has reported yet blocks.
    public struct Snapshot: Sendable, Equatable {
        /// A lobby place is the topmost thing in a foreground-active window, its open transition
        /// finished and no dismissal of it started.
        public var placeInFront = false
        /// A web page can be seen in a foreground window, other than dimmed behind the place's
        /// full sheet (owner decision 1).
        public var pageShows = true
        /// A tab plays media, is in picture in picture or fullscreen, or uses the camera or the
        /// microphone. nil: not reported yet.
        public var pageMedia: Bool?
        /// A call is in progress. nil: not asked yet.
        public var call: Bool?
        /// The keyboard is up (typing and dictation, which iOS does not report).
        public var keyboard = false
        /// An intro's music is live or still ringing out.
        public var intro = false
        public var lowPower = false
        /// Thermal state serious or critical.
        public var hot = false
        public var guidedAccess = false
        /// Lobby music exists in this launch (`FixedChoices.lobbyMusicEnabled`, and not an
        /// isolated test run without the flags that ask for it).
        public var enabled = false

        public init() {}
    }

    /// The rule that keeps the music from playing, for the `lobby.gate` signpost.
    public enum Gate: String, Sendable {
        case off, intro, pageMedia, call, lowPower, hot, guidedAccess, page, keyboard
    }

    public enum Phase: Sendable, Equatable {
        /// No place in front, or a rule forbids the music.
        case idle
        /// A place is in front and every rule holds: the music begins at `since + lobbyDwell`.
        case dwelling(since: Double)
        case playing
        /// A page shows: silent, the clock kept until `until` (the grace).
        case heldForPage(until: Double)
        /// Back in a place inside the grace: the dwell runs again, then the music rejoins.
        case returning(since: Double, graceUntil: Double)
        /// The keyboard is up: silent, the clock kept until `until`.
        case heldForKeyboard(until: Double)
        /// Nobody touched Plain for `lobbyIdleRest`: ended; the next touch starts a new dwell.
        case resting
    }

    public enum Wake: Sendable, Equatable {
        case dwell(Int)
        case grace(Int)
        case holdLimit(Int)
        case idle(Int)
        case touchQuiet(Int)
    }

    public enum Event: Sendable, Equatable {
        case snapshot(Snapshot)
        /// The dismissal that hid the place was cancelled (the sheet sprang back): the snapshot
        /// that follows rejoins with no dwell.
        case dismissalCancelled
        /// A finger went down in a window of Plain's (true), or the last one left (false).
        case touch(Bool)
        /// A list is still moving after the finger left (true), or every list is still (false).
        case listMoving(Bool)
        /// The music's run was ended from outside (a link arrived and cut everything).
        case runLost
        case wake(Wake)
    }

    public enum EndFade: Sendable, Equatable {
        /// Silent at once, in `lobbyLeaveCut` (a call, page media, an intro, the grace over).
        case cut
        /// A fade (the idle rest, Low Power Mode, heat).
        case rest
    }

    public enum Command: Sendable, Equatable {
        /// Open the music's files, off the main thread, for this visit.
        case prepare(visit: Int)
        /// The visit ended with no run: its files may close.
        case release(visit: Int)
        /// Start the lobby run, from bar 1, with the soundtrack's fade-in.
        case begin
        /// Mixer to zero over `fade`; the clock runs on.
        case hold(fade: Double)
        /// Back on the running clock over `fade`.
        case rejoin(fade: Double)
        case end(EndFade)
        /// The haptic music is quiet (a touch, a moving list) or may come back on its next note.
        case feelHeld(Bool)
        case wake(Wake, after: Double)
        case gate(Gate)
    }

    public private(set) var phase = Phase.idle
    public private(set) var snapshot = Snapshot()
    /// A finger is down in a window of Plain's.
    public private(set) var fingerDown = false
    public private(set) var listMoving = false
    /// The haptic music is quiet for a touch or a moving list, until `lobbyTouchQuiet` after.
    public private(set) var feelHeld = false
    /// Counts the visits; a visit's files are asked for and released under its number.
    public private(set) var visit = 0

    private var dwellToken = 0
    private var graceToken = 0
    private var holdToken = 0
    private var idleToken = 0
    private var touchToken = 0
    private var cancelledDismissal = false
    private var lastActivity = -Double.infinity
    private var lastGate: Gate?

    public init() {}

    /// A run exists (heard, felt or held): the place's glyph may show.
    public var hasRun: Bool {
        switch phase {
        case .playing, .heldForPage, .returning, .heldForKeyboard: true
        case .idle, .dwelling, .resting: false
        }
    }

    /// The first rule that forbids the music outright (it ends a run; the keyboard and a page
    /// only hold one).
    private var forbidding: Gate? {
        let s = snapshot
        if !s.enabled { return .off }
        if s.intro { return .intro }
        if s.pageMedia != false { return .pageMedia }
        if s.call != false { return .call }
        if FixedChoices.lobbyOffInLowPower, s.lowPower { return .lowPower }
        if FixedChoices.lobbyOffAtSeriousThermal, s.hot { return .hot }
        if FixedChoices.lobbyQuietUnderGuidedAccess, s.guidedAccess { return .guidedAccess }
        return nil
    }

    private var inPlace: Bool { snapshot.placeInFront && !snapshot.pageShows }

    /// - Parameter now: any steady clock, in seconds.
    public mutating func handle(_ event: Event, now: Double) -> [Command] {
        switch event {
        case let .snapshot(new):
            snapshot = new
            defer { cancelledDismissal = false }
            return reconcile(now: now)

        case .dismissalCancelled:
            cancelledDismissal = true
            return []

        case let .touch(down):
            fingerDown = down
            if down {
                lastActivity = now
                // The next touch after the idle rest starts a new dwell.
                if phase == .resting {
                    phase = .idle
                    return touchChanged(now: now) + reconcile(now: now)
                }
            }
            return touchChanged(now: now)

        case let .listMoving(moving):
            listMoving = moving
            if moving { lastActivity = now }
            return touchChanged(now: now)

        case .runLost:
            guard hasRun else { return [] }
            invalidate()
            phase = .idle
            return reconcile(now: now)

        case let .wake(wake):
            return woke(wake, now: now)
        }
    }

    // MARK: The snapshot

    private mutating func reconcile(now: Double) -> [Command] {
        let forbidding = forbidding, inPlace = inPlace, keyboard = snapshot.keyboard
        switch phase {
        case .idle:
            guard forbidding == nil, inPlace, !keyboard else {
                return inPlace ? gate(forbidding ?? .keyboard) : []
            }
            lastGate = nil
            visit += 1
            dwellToken += 1
            phase = .dwelling(since: now)
            return [.prepare(visit: visit), .wake(.dwell(dwellToken), after: FixedChoices.lobbyDwell)]

        case .dwelling:
            // Place to place keeps the dwell; any failure resets it.
            guard forbidding != nil || !inPlace || keyboard else { return [] }
            dwellToken += 1
            phase = .idle
            return [.release(visit: visit)] + (inPlace ? gate(forbidding ?? .keyboard) : [])

        case .resting:
            if forbidding != nil || !inPlace { phase = .idle }
            return []

        case .playing:
            if let forbidding { return end(for: forbidding) }
            if !inPlace {
                graceToken += 1
                phase = .heldForPage(until: now + FixedChoices.lobbyGrace)
                return [.hold(fade: FixedChoices.lobbyLeaveCut), .wake(.grace(graceToken), after: FixedChoices.lobbyGrace)] + gate(.page)
            }
            if keyboard { return holdForKeyboard(now: now, silent: false) }
            return []

        case let .heldForPage(until):
            if let forbidding { return end(for: forbidding) }
            guard inPlace else { return [] }
            lastGate = nil
            // Back after the grace ran out with its timer not yet fired (Plain was suspended):
            // the run is over, and this is a new visit.
            if now >= until { return end(.cut) + reconcile(now: now) }
            if keyboard {
                graceToken += 1
                return holdForKeyboard(now: now, silent: true)
            }
            if cancelledDismissal {
                // The sheet sprang back: no dwell.
                graceToken += 1
                phase = .playing
                return [.rejoin(fade: FixedChoices.lobbyReturnFade)]
            }
            dwellToken += 1
            phase = .returning(since: now, graceUntil: until)
            return [.wake(.dwell(dwellToken), after: FixedChoices.lobbyDwell)]

        case let .returning(_, graceUntil):
            if let forbidding { return end(for: forbidding) }
            if !inPlace {
                dwellToken += 1
                // The grace was only extended for the dwell: failing after it ends the run.
                guard now < graceUntil else { return end(.cut) }
                phase = .heldForPage(until: graceUntil)
                return []
            }
            if keyboard {
                dwellToken += 1
                graceToken += 1
                return holdForKeyboard(now: now, silent: true)
            }
            return []

        case let .heldForKeyboard(until):
            if let forbidding { return end(for: forbidding) }
            // Past its limit with the timer not yet fired: over, whatever comes next.
            if now >= until { return end(.cut) + reconcile(now: now) }
            if !inPlace {
                holdToken += 1
                graceToken += 1
                phase = .heldForPage(until: now + FixedChoices.lobbyGrace)
                return [.wake(.grace(graceToken), after: FixedChoices.lobbyGrace)] + gate(.page)
            }
            guard !keyboard else { return [] }
            holdToken += 1
            lastGate = nil
            phase = .playing
            return [.rejoin(fade: FixedChoices.lobbyReturnFade)]
        }
    }

    private mutating func holdForKeyboard(now: Double, silent: Bool) -> [Command] {
        holdToken += 1
        phase = .heldForKeyboard(until: now + FixedChoices.lobbyHoldLimit)
        let hold: [Command] = silent ? [] : [.hold(fade: FixedChoices.lobbyKeyboardFade)]
        return hold + [.wake(.holdLimit(holdToken), after: FixedChoices.lobbyHoldLimit)] + gate(.keyboard)
    }

    /// The signpost's event, once per reason.
    private mutating func gate(_ gate: Gate) -> [Command] {
        guard gate != lastGate else { return [] }
        lastGate = gate
        return [.gate(gate)]
    }

    private mutating func end(for forbidding: Gate) -> [Command] {
        let fade: EndFade = switch forbidding {
        case .lowPower, .hot, .guidedAccess, .off: .rest
        case .intro, .pageMedia, .call, .page, .keyboard: .cut
        }
        return end(fade) + gate(forbidding)
    }

    private mutating func end(_ fade: EndFade, resting: Bool = false) -> [Command] {
        invalidate()
        phase = resting ? .resting : .idle
        return [.end(fade)]
    }

    /// Every timer of the run that is over does nothing when it fires.
    private mutating func invalidate() {
        dwellToken += 1
        graceToken += 1
        holdToken += 1
        idleToken += 1
    }

    // MARK: Timers

    private mutating func woke(_ wake: Wake, now: Double) -> [Command] {
        switch wake {
        case let .dwell(token):
            guard token == dwellToken else { return [] }
            switch phase {
            case .dwelling:
                phase = .playing
                idleToken += 1
                // The dwell itself is no touch: the rest counts from the begin at the latest.
                lastActivity = max(lastActivity, now)
                var commands: [Command] = [.begin]
                if feelHeld { commands.append(.feelHeld(true)) }
                commands.append(.wake(.idle(idleToken), after: FixedChoices.lobbyIdleRest))
                return commands
            case .returning:
                phase = .playing
                return [.rejoin(fade: FixedChoices.lobbyReturnFade)]
            default:
                return []
            }

        case let .grace(token):
            // A dwell that started inside the grace extends it (`returning`).
            guard token == graceToken, case .heldForPage = phase else { return [] }
            return end(.cut)

        case let .holdLimit(token):
            guard token == holdToken, case .heldForKeyboard = phase else { return [] }
            return end(.cut)

        case let .idle(token):
            guard token == idleToken, hasRun else { return [] }
            let left = lastActivity + FixedChoices.lobbyIdleRest - now
            if left > 0.001 { return [.wake(.idle(idleToken), after: left)] }
            return end(.rest, resting: inPlace)

        case let .touchQuiet(token):
            guard token == touchToken, feelHeld, !fingerDown, !listMoving else { return [] }
            feelHeld = false
            return [.feelHeld(false)]
        }
    }

    // MARK: Touches

    /// Quiet at once under a finger or a moving list; back `lobbyTouchQuiet` after both ended.
    private mutating func touchChanged(now: Double) -> [Command] {
        touchToken += 1
        if fingerDown || listMoving {
            guard !feelHeld else { return [] }
            feelHeld = true
            return [.feelHeld(true)]
        }
        guard feelHeld else { return [] }
        return [.wake(.touchQuiet(touchToken), after: FixedChoices.lobbyTouchQuiet)]
    }
}
