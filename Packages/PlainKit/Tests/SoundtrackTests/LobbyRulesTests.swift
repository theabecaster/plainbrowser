import BrowserCore
@testable import Soundtrack
import Testing

/// Where and when Plain's places play music (docs/research/lobby-music.md §1 and §2): the one
/// test, the dwell, the holds and the grace, the idle rest, and the haptic music's pause under a
/// touch or a moving list.
@Suite struct LobbyRulesTests {
    private typealias Command = LobbyRules.Command
    private typealias Wake = LobbyRules.Wake

    /// The rules with a clock: commands are kept in order, wakes fire when their time comes.
    private struct Driver {
        var rules = LobbyRules()
        var now = 100.0
        var snapshot = LobbyRules.Snapshot()
        var wakes: [(at: Double, wake: Wake)] = []

        @discardableResult mutating func send(_ event: LobbyRules.Event) -> [Command] {
            var kept: [Command] = []
            for command in rules.handle(event, now: now) {
                if case let .wake(wake, after) = command { wakes.append((now + after, wake)) } else { kept.append(command) }
            }
            return kept
        }

        /// Changes the snapshot and hands it over, as the owner does on every change.
        @discardableResult mutating func set(_ change: (inout LobbyRules.Snapshot) -> Void) -> [Command] {
            change(&snapshot)
            return send(.snapshot(snapshot))
        }

        /// Fires every wake due by `seconds` from now, in time order (the owner hands over a
        /// fresh snapshot before each), and moves the clock there.
        @discardableResult mutating func advance(_ seconds: Double) -> [Command] {
            let end = now + seconds
            var made: [Command] = []
            while let index = wakes.indices.filter({ wakes[$0].at <= end + 1e-9 }).min(by: { wakes[$0].at < wakes[$1].at }) {
                let (at, wake) = wakes.remove(at: index)
                now = max(now, at)
                made += send(.snapshot(snapshot))
                made += send(.wake(wake))
            }
            now = end
            return made
        }
    }

    /// Every rule holds and a place is in front.
    private static var open: LobbyRules.Snapshot {
        var snapshot = LobbyRules.Snapshot()
        snapshot.enabled = true
        snapshot.placeInFront = true
        snapshot.pageShows = false
        snapshot.pageMedia = false
        snapshot.call = false
        return snapshot
    }

    /// A place in front with every rule holding, before the dwell ends.
    private func dwelling() -> Driver {
        var driver = Driver()
        driver.snapshot = Self.open
        driver.send(.snapshot(driver.snapshot))
        return driver
    }

    private func playing() -> Driver {
        var driver = dwelling()
        driver.advance(FixedChoices.lobbyDwell)
        return driver
    }

    // MARK: The dwell

    @Test func aPlaceInFrontPreparesAndBeginsAfterTheDwell() {
        var driver = Driver()
        driver.snapshot = Self.open
        #expect(driver.send(.snapshot(driver.snapshot)) == [.prepare(visit: 1)])
        #expect(driver.rules.phase == .dwelling(since: 100))
        #expect(!driver.rules.hasRun)
        // 2.9 s: quiet.
        #expect(driver.advance(2.9) == [])
        // 3.0 s: the run begins.
        #expect(driver.advance(0.1) == [.begin])
        #expect(driver.rules.phase == .playing && driver.rules.hasRun)
    }

    @Test func aQuickTripStaysQuietAndHoldsNothing() {
        var driver = dwelling()
        driver.advance(2)
        // Done after two seconds: the visit's files are released, nothing ever begins.
        #expect(driver.set { $0.placeInFront = false; $0.pageShows = true } == [.release(visit: 1)])
        #expect(driver.advance(10) == [])
        #expect(driver.rules.phase == .idle)
        // Twenty short visits: each prepared under its own number and released.
        for visit in 2...21 {
            #expect(driver.set { $0.placeInFront = true; $0.pageShows = false } == [.prepare(visit: visit)])
            driver.advance(1)
            #expect(driver.set { $0.placeInFront = false; $0.pageShows = true } == [.release(visit: visit)])
        }
        #expect(driver.advance(10) == [])
    }

    @Test func aFailedRuleResetsTheDwell() {
        var driver = dwelling()
        driver.advance(2.5)
        #expect(driver.set { $0.keyboard = true } == [.release(visit: 1), .gate(.keyboard)])
        driver.advance(1)
        // The keyboard down: a whole new dwell.
        #expect(driver.set { $0.keyboard = false } == [.prepare(visit: 2)])
        #expect(driver.advance(2.9) == [])
        #expect(driver.advance(0.1) == [.begin])
    }

    // MARK: Where it never plays

    @Test func everyRuleAloneKeepsItQuiet() {
        let failures: [(String, (inout LobbyRules.Snapshot) -> Void)] = [
            ("no place", { $0.placeInFront = false }),
            ("a page shows", { $0.pageShows = true }),
            ("page media", { $0.pageMedia = true }),
            ("page media unknown", { $0.pageMedia = nil }),
            ("a call", { $0.call = true }),
            ("calls unknown", { $0.call = nil }),
            ("the keyboard", { $0.keyboard = true }),
            ("an intro", { $0.intro = true }),
            ("low power", { $0.lowPower = true }),
            ("hot", { $0.hot = true }),
            ("guided access", { $0.guidedAccess = true }),
            ("off", { $0.enabled = false }),
        ]
        for (name, fail) in failures {
            var driver = Driver()
            driver.snapshot = Self.open
            fail(&driver.snapshot)
            let made = driver.send(.snapshot(driver.snapshot)) + driver.advance(30)
            #expect(!made.contains(.begin), "\(name) began")
            #expect(!made.contains { if case .prepare = $0 { true } else { false } }, "\(name) prepared")
            #expect(driver.rules.phase == .idle, "\(name)")
        }
        // A snapshot nobody filled in blocks.
        var driver = Driver()
        #expect(driver.send(.snapshot(.init())) == [])
    }

    @Test func aRuleFailingMidRunEndsItAndItsReturnIsANewDwell() {
        let cuts: [(LobbyRules.Gate, (inout LobbyRules.Snapshot, Bool) -> Void)] = [
            (.pageMedia, { $0.pageMedia = $1 }), (.call, { $0.call = $1 }), (.intro, { $0.intro = $1 }),
        ]
        for (gate, set) in cuts {
            var driver = playing()
            #expect(driver.set { set(&$0, true) } == [.end(.cut), .gate(gate)])
            #expect(driver.rules.phase == .idle && !driver.rules.hasRun)
            #expect(driver.advance(20) == [])
            // Cleared with the place still in front: a new dwell, then bar 1.
            #expect(driver.set { set(&$0, false) } == [.prepare(visit: 2)])
            #expect(driver.advance(FixedChoices.lobbyDwell) == [.begin])
        }
        let rests: [(LobbyRules.Gate, (inout LobbyRules.Snapshot) -> Void)] = [
            (.lowPower, { $0.lowPower = true }), (.hot, { $0.hot = true }), (.guidedAccess, { $0.guidedAccess = true }),
        ]
        for (gate, set) in rests {
            var driver = playing()
            #expect(driver.set(set) == [.end(.rest), .gate(gate)])
            #expect(driver.rules.phase == .idle)
        }
    }

    // MARK: A page shows: the cut, the grace, the rejoin

    @Test func aPageShowingCutsAtOnceAndKeepsTheClockForTheGrace() {
        var driver = playing()
        driver.advance(10)
        // Done, a row that opens a page, a swipe-down's start.
        #expect(driver.set { $0.placeInFront = false; $0.pageShows = true } == [.hold(fade: FixedChoices.lobbyLeaveCut), .gate(.page)])
        #expect(FixedChoices.lobbyLeaveCut == 0.06)
        #expect(driver.rules.hasRun)
        // 14.9 s on: still held.
        #expect(driver.advance(14.9) == [])
        // The grace over: the run ends, the engines go.
        #expect(driver.advance(0.1) == [.end(.cut)])
        #expect(driver.rules.phase == .idle)
        // The next place is a new visit from bar 1.
        #expect(driver.set { $0.placeInFront = true; $0.pageShows = false } == [.prepare(visit: 2)])
        #expect(driver.advance(FixedChoices.lobbyDwell) == [.begin])
    }

    @Test func backWithinTheGraceRejoinsTheSameClockAfterADwell() {
        var driver = playing()
        driver.set { $0.placeInFront = false; $0.pageShows = true }
        driver.advance(5)
        // Settings, a page, History: the dwell again, with no new run and nothing prepared.
        #expect(driver.set { $0.placeInFront = true; $0.pageShows = false } == [])
        #expect(driver.advance(2.9) == [])
        #expect(driver.advance(0.1) == [.rejoin(fade: FixedChoices.lobbyReturnFade)])
        #expect(driver.rules.phase == .playing)
        // The old grace's timer does nothing now.
        #expect(driver.advance(30) == [])
    }

    @Test func aDwellStartedAtTheGracesEndExtendsIt() {
        var driver = playing()
        driver.set { $0.placeInFront = false; $0.pageShows = true }
        driver.advance(14.9)
        #expect(driver.set { $0.placeInFront = true; $0.pageShows = false } == [])
        // The grace's time passes inside the dwell: the run is kept, and rejoins.
        #expect(driver.advance(3) == [.rejoin(fade: FixedChoices.lobbyReturnFade)])
    }

    @Test func aDwellFailingAfterTheGraceEndsTheRun() {
        var driver = playing()
        driver.set { $0.placeInFront = false; $0.pageShows = true }
        driver.advance(14.9)
        driver.set { $0.placeInFront = true; $0.pageShows = false }
        driver.advance(1)
        // Gone again after the grace ran out: nothing to keep.
        #expect(driver.set { $0.placeInFront = false; $0.pageShows = true } == [.end(.cut)])
        // And inside it: held on, for what is left of the same grace.
        var other = playing()
        other.set { $0.placeInFront = false; $0.pageShows = true }
        other.advance(5)
        other.set { $0.placeInFront = true; $0.pageShows = false }
        other.advance(1)
        #expect(other.set { $0.placeInFront = false; $0.pageShows = true } == [])
        #expect(other.advance(8.9) == [])
        #expect(other.advance(0.1) == [.end(.cut)])
    }

    @Test func aHoldPastItsDeadlineNeverRejoins() {
        // Plain was suspended through the grace: its timer has not fired when the place is back.
        var driver = playing()
        driver.set { $0.placeInFront = false; $0.pageShows = true }
        driver.now += 40
        #expect(driver.set { $0.placeInFront = true; $0.pageShows = false } == [.end(.cut), .prepare(visit: 2)])
        #expect(driver.rules.phase == .dwelling(since: driver.now))
        #expect(driver.advance(FixedChoices.lobbyDwell) == [.begin])
        // The same for a keyboard left up past its limit.
        driver.set { $0.keyboard = true }
        driver.now += 90
        #expect(driver.set { $0.keyboard = false } == [.end(.cut), .prepare(visit: 3)])
        // And a cancelled swipe after the grace is a new visit too, not a rejoin.
        var other = playing()
        other.set { $0.placeInFront = false; $0.pageShows = true }
        other.now += 16
        other.send(.dismissalCancelled)
        #expect(other.set { $0.placeInFront = true; $0.pageShows = false } == [.end(.cut), .prepare(visit: 2)])
    }

    @Test func aCancelledSwipeRejoinsWithNoDwell() {
        var driver = playing()
        #expect(driver.set { $0.placeInFront = false; $0.pageShows = true } == [.hold(fade: FixedChoices.lobbyLeaveCut), .gate(.page)])
        driver.advance(0.3)
        // The sheet springs back.
        #expect(driver.send(.dismissalCancelled) == [])
        #expect(driver.set { $0.placeInFront = true; $0.pageShows = false } == [.rejoin(fade: FixedChoices.lobbyReturnFade)])
        #expect(driver.rules.phase == .playing)
        #expect(driver.advance(30) == [])
    }

    @Test func placeToPlaceChangesNothing() {
        var driver = playing()
        // Another place takes the front in the same turn: the snapshot is the same.
        #expect(driver.send(.snapshot(driver.snapshot)) == [])
        #expect(driver.rules.phase == .playing)
    }

    // MARK: The keyboard

    @Test func theKeyboardHoldsAndItsLeavingRejoins() {
        var driver = playing()
        #expect(driver.set { $0.keyboard = true } == [.hold(fade: FixedChoices.lobbyKeyboardFade), .gate(.keyboard)])
        driver.advance(20)
        #expect(driver.set { $0.keyboard = false } == [.rejoin(fade: FixedChoices.lobbyReturnFade)])
        #expect(driver.rules.phase == .playing)
        // Left up past the limit: the run ends, and the keyboard's leaving is a new dwell.
        driver.set { $0.keyboard = true }
        #expect(driver.advance(FixedChoices.lobbyHoldLimit) == [.end(.cut)])
        #expect(driver.set { $0.keyboard = false } == [.prepare(visit: 2)])
    }

    @Test func aPageShowingUnderTheKeyboardStartsTheGrace() {
        var driver = playing()
        driver.set { $0.keyboard = true }
        // Already silent: no second fade, the grace runs from here.
        #expect(driver.set { $0.placeInFront = false; $0.pageShows = true; $0.keyboard = false } == [.gate(.page)])
        #expect(driver.advance(FixedChoices.lobbyGrace) == [.end(.cut)])
    }

    // MARK: Fades (docs/decisions.md, "Intro music: always recoverable, one saved choice, fades, timing")

    @Test func everyReturnIsTheSoundtracksFadeInAndOnlyAPageIsACut() {
        #expect(FixedChoices.lobbyReturnFade == FixedChoices.soundtrackFadeIn && FixedChoices.soundtrackFadeIn == 1.6)
        #expect(FixedChoices.lobbyLeaveCut == FixedChoices.soundtrackCutFade)
        #expect(FixedChoices.lobbyRestFade == FixedChoices.soundtrackMuteFade)
        #expect(FixedChoices.lobbyDwell == 3 && FixedChoices.lobbyGrace == 15 && FixedChoices.lobbyTouchQuiet == 1)
    }

    // MARK: The idle rest

    @Test func nobodyThereEndsTheRunUntilTheNextTouch() {
        var driver = playing()
        // A touch at four minutes moves the rest out.
        driver.advance(240)
        driver.send(.touch(true))
        driver.send(.touch(false))
        #expect(driver.advance(60).filter { $0 != .feelHeld(false) } == [])
        #expect(driver.rules.phase == .playing)
        #expect(driver.advance(240) == [.end(.rest)])
        #expect(driver.rules.phase == .resting)
        #expect(driver.advance(600) == [])
        // The next touch: a new dwell.
        #expect(driver.send(.touch(true)) == [.feelHeld(true), .prepare(visit: 2)])
        driver.send(.touch(false))
        #expect(driver.advance(FixedChoices.lobbyDwell).contains(.begin))
    }

    // MARK: The haptic music under a touch

    @Test func theFeelPausesUnderAFingerAndComesBackASecondAfter() {
        var driver = playing()
        #expect(driver.send(.touch(true)) == [.feelHeld(true)])
        #expect(driver.advance(5) == [])
        #expect(driver.send(.touch(false)) == [])
        #expect(driver.advance(0.9) == [])
        #expect(driver.advance(0.1) == [.feelHeld(false)])
        #expect(!driver.rules.feelHeld)
    }

    @Test func aMovingListKeepsItPausedAfterTheFingerLeft() {
        var driver = playing()
        driver.send(.touch(true))
        driver.send(.touch(false))
        driver.advance(0.5)
        // The list is still coasting.
        #expect(driver.send(.listMoving(true)) == [])
        #expect(driver.advance(4) == [])
        #expect(driver.send(.listMoving(false)) == [])
        #expect(driver.advance(0.9) == [])
        #expect(driver.advance(0.1) == [.feelHeld(false)])
    }

    @Test func aSecondTouchInsideTheQuietSecondStartsItAgain() {
        var driver = playing()
        driver.send(.touch(true))
        driver.send(.touch(false))
        driver.advance(0.8)
        #expect(driver.send(.touch(true)) == [])
        driver.send(.touch(false))
        // The first touch's timer is stale.
        #expect(driver.advance(0.9) == [])
        #expect(driver.advance(0.1) == [.feelHeld(false)])
    }

    @Test func aRunThatBeginsUnderAFingerBeginsWithTheFeelHeld() {
        var driver = dwelling()
        driver.advance(2)
        #expect(driver.send(.touch(true)) == [.feelHeld(true)])
        #expect(driver.advance(1) == [.begin, .feelHeld(true)])
    }

    // MARK: Lost runs and stale timers

    @Test func aRunCutFromOutsideIsForgotten() {
        var driver = playing()
        // A link arrived and cut everything; the sheet is still up for a moment.
        #expect(driver.send(.runLost) == [.prepare(visit: 2)])
        #expect(driver.set { $0.placeInFront = false; $0.pageShows = true } == [.release(visit: 2)])
        #expect(driver.advance(60) == [])
    }

    @Test func staleTimersDoNothing() {
        var driver = playing()
        driver.set { $0.placeInFront = false; $0.pageShows = true }
        driver.advance(1)
        driver.set { $0.pageMedia = true }
        #expect(driver.rules.phase == .idle)
        // The grace of the run that ended, its idle rest and a made-up dwell.
        #expect(driver.advance(400) == [])
        #expect(driver.send(.wake(.dwell(99))) == [] && driver.send(.wake(.grace(1))) == [] && driver.send(.wake(.holdLimit(1))) == [])
    }
}

/// The lobby's arrangement and the soundtrack's hold.
@Suite struct LobbySoundtrackTests {
    @Test func theArrangementStepsThroughItsScenesAndWraps() throws {
        let scenes = FixedChoices.lobbyArrangement
        #expect(scenes == ["lobby-a", "lobby-b", "lobby-a", "lobby-d", "lobby-b", "lobby-c"])
        for step in 0..<(scenes.count * 2) { #expect(LobbyArrangement.scene(step: step) == scenes[step % scenes.count]) }
        #expect(SoundtrackCue.lobby.scene == "lobby-a" && !SoundtrackCue.lobby.playsFigures && SoundtrackCue.promise.playsFigures)
        // Every step is a scene of the shipped score: fewer stems than the full band, about
        // 6 dB under it (half the level), and never the brushes at full.
        let score = try SoundtrackScore.load(from: #require(SoundtrackScore.directory))
        let full = try #require(score.scenes["browseForMe"])
        for scene in Set(scenes) {
            let gains = try #require(score.scenes[scene])
            #expect(gains.filter { $0 > 0 }.count < full.count)
            #expect(gains[0] > 0 && gains[1] > 0)
            for (gain, top) in zip(gains, full) { #expect(gain <= top * 0.56) }
        }
    }

    @Test func aStepLandsOnTheNextPassOfTheLoop() {
        let loop: Int64 = 1_920_000
        #expect(LobbyArrangement.nextStepFrame(after: 0, loopFrames: loop) == loop)
        #expect(LobbyArrangement.nextStepFrame(after: 1, loopFrames: loop) == loop)
        #expect(LobbyArrangement.nextStepFrame(after: loop - 1, loopFrames: loop) == loop)
        // On the line: the next one, never now.
        #expect(LobbyArrangement.nextStepFrame(after: loop, loopFrames: loop) == 2 * loop)
        #expect(LobbyArrangement.nextStepFrame(after: -500, loopFrames: loop) == loop)
    }

    @Test func aHoldKeepsTheClockAndARejoinBringsItBack() {
        var rules = SoundtrackRules()
        #expect(rules.handle(.begin(run: 1, cue: .lobby, otherAudio: false, pageAudio: false))
            == [.start(generation: 1, audio: true, cue: .lobby, ducked: false, music: .automatic)])
        #expect(rules.handle(.hold(run: 1, true, fade: 0.06)) == [.hold(true, fade: 0.06)])
        // Twice is once; another run's hold is nothing.
        #expect(rules.handle(.hold(run: 1, true, fade: 0.06)) == [])
        #expect(rules.handle(.hold(run: 2, false, fade: 1.6)) == [])
        #expect(rules.generation == 1 && rules.audibility == .playing)
        #expect(rules.handle(.hold(run: 1, false, fade: 1.6)) == [.hold(false, fade: 1.6)])
    }

    @Test func aTransportThatStartsUnderAHoldStartsSilent() {
        var rules = SoundtrackRules()
        _ = rules.handle(.begin(run: 1, cue: .lobby, otherAudio: false, pageAudio: false))
        _ = rules.handle(.hold(run: 1, true, fade: 0.06))
        // Away and back while held: the new transport keeps the hold until the owner rejoins.
        #expect(rules.handle(.foreground(false)) == [.stop(.inactive, .cut)])
        #expect(rules.handle(.foreground(true))
            == [.start(generation: 2, audio: true, cue: .lobby, ducked: false, music: .automatic), .hold(true, fade: 0)])
        #expect(rules.handle(.hold(run: 1, false, fade: 1.6)) == [.hold(false, fade: 1.6)])
        // A new run is never held.
        _ = rules.handle(.hold(run: 1, true, fade: 0.06))
        #expect(rules.handle(.begin(run: 2, cue: .lobby, otherAudio: false, pageAudio: false))
            == [.stop(.replaced, .cut), .start(generation: 3, audio: true, cue: .lobby, ducked: false, music: .automatic)])
        #expect(!rules.held)
    }

    @Test func everythingRecoversForALobbyRun() {
        // Another app's audio, a lock, an interruption: the run stays live and comes back.
        var rules = SoundtrackRules()
        _ = rules.handle(.begin(run: 1, cue: .lobby, otherAudio: false, pageAudio: false))
        #expect(rules.handle(.otherAudio(true)) == [.stop(.otherAudio, .quick)])
        #expect(rules.handle(.otherAudio(false)) == [.start(generation: 2, audio: true, cue: .lobby, ducked: false, music: .automatic)])
        #expect(rules.handle(.active(false)) == [.duck(true)])
        #expect(rules.handle(.active(true)) == [.duck(false)])
        #expect(rules.handle(.interrupted(true)) == [.stop(.interrupted, .cut)])
        #expect(rules.handle(.active(true)) == [.start(generation: 3, audio: true, cue: .lobby, ducked: false, music: .automatic)])
        // Off shows Off and one tap brings it back, on the same clock.
        #expect(rules.handle(.music(.off)) == [.music(.off)])
        #expect(rules.audibility == .silent(.muted))
        #expect(rules.handle(.music(.on)) == [.music(.on)])
        #expect(rules.generation == 3)
    }
}
