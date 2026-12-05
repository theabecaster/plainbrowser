import BrowserCore
import Foundation
@testable import Soundtrack
import Testing

/// The haptic companion's decisions (docs/research/intro-haptics.md §2 to §4): when the engine
/// runs, what is handed to it and when, the one level, the endings, and what never happens.
@Suite struct HapticCompanionRulesTests {
    private typealias Command = HapticCompanionRules.Command
    private typealias Wake = HapticCompanionRules.Wake

    /// The rules with a clock: commands are kept in order, wakes fire when their time comes.
    private struct Driver {
        var rules = HapticCompanionRules()
        var now = 100.0
        var commands: [Command] = []
        var wakes: [(at: Double, wake: Wake)] = []

        @discardableResult mutating func send(_ event: HapticCompanionRules.Event) -> [Command] {
            let made = rules.handle(event, now: now)
            var kept: [Command] = []
            for command in made {
                if case let .wake(wake, after) = command { wakes.append((now + after, wake)) } else { kept.append(command) }
            }
            commands += kept
            return kept
        }

        @discardableResult mutating func send(_ event: SoundtrackEvent) -> [Command] { send(.soundtrack(event)) }

        /// Fires every wake due by `seconds` from now, in time order, and moves the clock there.
        @discardableResult mutating func advance(_ seconds: Double = 0) -> [Command] {
            let end = now + seconds
            let before = commands.count
            while let index = wakes.indices.filter({ wakes[$0].at <= end }).min(by: { wakes[$0].at < wakes[$1].at }) {
                let (at, wake) = wakes.remove(at: index)
                now = max(now, at)
                send(.wake(wake))
            }
            now = end
            return Array(commands[before...])
        }

        var plays: [HapticSegment] {
            commands.compactMap { if case let .play(segment) = $0 { segment } else { nil } }
        }

        var engineStarts: Int { commands.filter { if case .startEngine = $0 { true } else { false } }.count }
        var engineStops: Int { commands.filter { $0 == .stopEngine }.count }
    }

    private let score: HapticScore
    private let beat = 0.625

    /// The level a fade goes to and over how long, from commands that hold exactly one fade.
    private func fade(_ commands: [Command]) -> (to: Double, over: Double)? {
        guard commands.count == 1, case let .level(envelope) = commands[0] else { return nil }
        return (envelope.to, envelope.length)
    }

    init() throws {
        score = try HapticScore.load(from: #require(SoundtrackScore.directory))
    }

    private func timeline(_ generation: Int = 1, at seconds: Double = 100, latency: Double = 0) -> SoundtrackTimeline {
        SoundtrackTimeline(
            generation: generation, beatZeroHostTime: UInt64(HostClock.ticks(forSeconds: seconds)), bpm: 96, loopBeats: 64,
            outputLatency: latency, hasAudio: true
        )
    }

    /// A run on `scene` with the engine ready and its first pattern handed over.
    private func live(_ scene: String = "inside", on: Bool = true, capable: Bool = true) -> Driver {
        var driver = Driver()
        driver.rules.score = score
        driver.send(.begin)
        driver.send(.capable(capable))
        driver.send(.conditions(.init(on: on)))
        driver.send(.started(timeline()))
        driver.send(.scene(generation: 1, scene: scene, atBeat: 0))
        if case let .starting(generation) = driver.rules.engine { driver.send(.engineStarted(generation: generation)) }
        driver.advance()
        return driver
    }

    // MARK: Starting

    @Test func theEngineStartsWithTheMusicAndPlaysTheScene() {
        var driver = Driver()
        driver.rules.score = score
        // Nothing before a run.
        #expect(driver.send(.capable(true)) == [.available(true)])
        #expect(driver.send(.begin) == [])
        #expect(driver.send(.conditions(.init())) == [])
        // The music's clock starts: so does the engine.
        #expect(driver.send(.started(timeline())) == [.startEngine(generation: 1)])
        #expect(driver.send(.scene(generation: 1, scene: "promise", atBeat: 0)) == [])
        driver.now = 100.2
        #expect(driver.send(.engineStarted(generation: 1)) == [])
        let made = driver.advance()
        #expect(made.count == 1)
        let segment = driver.plays[0]
        #expect(segment.kind == .scene && segment.scene == "promise" && segment.engineGeneration == 1)
        // A late engine: the pattern is the scene's suffix, a lead from now. Nothing waits.
        #expect(abs(segment.startHost - (100.2 + FixedChoices.introHapticsLead)) < 1e-9)
        let first = segment.pattern.touches[0]
        let heard = segment.startHost + first.time
        let expected = (score.bass + score.strums).sorted { $0.beat < $1.beat }.first { 100 + $0.beat * beat >= segment.startHost }!
        #expect(abs(heard - (100 + expected.beat * beat)) < 1e-6)
        #expect(segment.pattern.touches.allSatisfy { $0.time >= 0 })
        // One pattern covers the pattern length, under 120 touches; a refresh is due before its end.
        #expect(segment.pattern.touches.count < 140)
        #expect(segment.pattern.touches.last!.time < FixedChoices.introHapticsPatternLength)
        #expect(driver.wakes.contains { $0.wake == .refresh(segment.revision) })
    }

    @Test func noTapticEngineMeansNothingIsMade() {
        var driver = live(capable: false)
        #expect(driver.engineStarts == 0)
        #expect(driver.plays.isEmpty)
        #expect(!driver.rules.isAvailable)
        #expect(driver.commands.contains(.available(false)))
        driver.send(.scene(generation: 1, scene: "icon", atBeat: 8))
        #expect(driver.advance().isEmpty)
    }

    @Test func aMissingScoreMeansNothingIsMade() {
        var driver = Driver()
        driver.send(.begin)
        driver.send(.capable(true))
        driver.send(.started(timeline()))
        #expect(driver.engineStarts == 0)
        #expect(!driver.rules.isAvailable)
    }

    @Test func theGlyphOffAtTheStartNeverStartsTheEngine() {
        var driver = live(on: false)
        #expect(driver.engineStarts == 0)
        // Still available: the glyph shows, in its off state.
        #expect(driver.rules.isAvailable)
        // Turned on mid-scene: the engine starts and the scene is felt from there.
        driver.now = 130
        #expect(driver.send(.conditions(.init(on: true))) == [.startEngine(generation: 1)])
        driver.send(.engineStarted(generation: 1))
        driver.advance()
        let segment = driver.plays[0]
        #expect(abs(segment.startHost - 130.025) < 1e-9)
        // A full pattern from the turn-on.
        let last = segment.startHost + segment.pattern.touches.last!.time
        #expect(last > 130 + FixedChoices.introHapticsPatternLength - 5 && last < 130.1 + FixedChoices.introHapticsPatternLength)
        #expect(segment.pattern.touches.filter { $0.time < 20 }.count > 40)
    }

    // MARK: One pattern at a time

    @Test func aSceneAndItsFigureMakeOnePattern() {
        var driver = live("promise")
        driver.now = 103
        let nowBeat = 3 / beat
        let target = (nowBeat * 2).rounded(.up) / 2 + 0.5
        driver.send(.scene(generation: 1, scene: "inside", atBeat: target))
        driver.send(.oneShot(generation: 1, id: 1, clip: "step-1", atBeat: target, hostTime: 0))
        let made = driver.advance()
        #expect(made.count == 1)
        let segment = driver.plays[1]
        #expect(segment.scene == "inside")
        #expect(segment.revision == driver.plays[0].revision + 1)
        #expect(abs(segment.startHost - 103.025) < 1e-9)
        // The four taps, rising, on the figure's onsets.
        let taps = segment.pattern.touches.filter { $0.intensity == FixedChoices.introHapticsStingerIntensity && $0.duration == 0 }
        #expect(zip(taps.prefix(4).map(\.sharpness), [0.6, 0.7, 0.8, 0.9]).allSatisfy { abs($0 - $1) < 1e-9 })
        #expect(abs(segment.startHost + taps[0].time - (100 + target * beat)) < 1e-6)
        // What is left of the outgoing scene (bass and the guitar's strums) comes first; the
        // cross-stick only after.
        let swap = 100 + target * beat - segment.startHost
        let strums = Set(score.strums.map { ($0.beat * 1000).rounded() })
        #expect(segment.pattern.touches.filter { $0.time < swap && $0.duration == 0 }.allSatisfy { touch in
            let heard = (segment.startHost + touch.time - 100) / beat
            return strums.contains((heard.truncatingRemainder(dividingBy: 64) * 1000).rounded())
        })
        #expect(segment.pattern.touches.contains { $0.time > swap && $0.duration == 0 && $0.sharpness == FixedChoices.introHapticsRhythmSharpness })
    }

    @Test func everyDecisionStartsALeadFromNowAndNothingIsMoved() {
        var driver = live()
        var expected = [driver.plays[0].startHost]
        // Decisions at every moment of a lead window: each is one new pattern from its own now.
        for step in 0..<12 {
            driver.now = 105 + Double(step) * 0.004
            driver.send(.scene(generation: 1, scene: step % 2 == 0 ? "icon" : "blocking", atBeat: 9 + Double(step) * 0.5))
            driver.advance()
            expected.append(driver.now + FixedChoices.introHapticsLead)
        }
        #expect(driver.plays.count == 13)
        #expect(zip(driver.plays.map(\.startHost), expected).allSatisfy { abs($0 - $1) < 1e-9 })
        #expect(driver.plays.map(\.revision) == Array(driver.plays[0].revision..<driver.plays[0].revision + 13))
        // The engine was never stopped or restarted for it, and no pattern was stopped early.
        #expect(driver.engineStarts == 1)
        #expect(!driver.commands.contains(.stopPlayer))
    }

    @Test func theGapHoldsAcrossASwapOfPatterns() {
        var driver = live("inside")
        // A decision just after a touch was handed over: the next pattern's first touch keeps
        // its distance from it.
        let first = driver.plays[0]
        let touch = first.pattern.touches[3]
        driver.now = first.startHost + touch.time + 0.01 - FixedChoices.introHapticsLead
        driver.send(.latency(generation: 1, seconds: 0))
        driver.advance()
        let second = driver.plays[1]
        let next = second.startHost + second.pattern.touches[0].time
        #expect(next - (first.startHost + touch.time) >= max(FixedChoices.introHapticsMinimumGap, touch.duration) - 1e-6)
    }

    @Test func aCancelledFigureIsRebuiltWithoutItsTaps() {
        var driver = live()
        driver.now = 104
        driver.send(.scene(generation: 1, scene: "icon", atBeat: 7))
        driver.send(.oneShot(generation: 1, id: 5, clip: "step-2", atBeat: 7, hostTime: 0))
        driver.advance()
        func taps(_ segment: HapticSegment) -> Int { segment.pattern.touches.filter { $0.intensity == FixedChoices.introHapticsStingerIntensity && $0.duration == 0 }.count }
        #expect(taps(driver.plays[1]) == 4)
        driver.now = 104.1
        // Another id: nothing to do.
        #expect(driver.send(.cancelled(generation: 1, ids: [9])) == [])
        #expect(driver.advance().isEmpty)
        driver.send(.cancelled(generation: 1, ids: [5]))
        driver.advance()
        #expect(driver.plays.count == 3)
        #expect(taps(driver.plays[2]) == 0)
    }

    /// The owner, on the Duo: "keep them going the whole time". A held slide is felt in full as
    /// long as it plays: each pattern is replaced by a fresh one before it runs out, with no gap
    /// and no touch felt twice.
    @Test func aHeldScenePlaysOnWithFreshPatterns() {
        var driver = live("browseForMe")
        var felt: [(start: Double, end: Double)] = []
        for _ in 0..<10 {
            let current = driver.plays.last!
            let count = driver.plays.count
            // One loop: a fresh pattern a lead before each loop's start.
            driver.advance(40)
            #expect(driver.plays.count == count + 1)
            let next = driver.plays.last!
            felt += current.pattern.touches.filter { current.startHost + $0.time < next.startHost }
                .map { (current.startHost + $0.time, current.startHost + $0.time + max($0.duration, FixedChoices.introHapticsTransientLength)) }
        }
        // Over six minutes of the scene: touches all the way, never more than a second apart.
        #expect(felt.last!.start > 100 + 9 * 40)
        let sorted = felt.sorted { $0.start < $1.start }
        #expect(zip(sorted, sorted.dropFirst()).allSatisfy { $1.start - $0.start >= FixedChoices.introHapticsMinimumGap - 1e-6 && $1.start - $0.start < 1 })
        #expect(HapticScore.worstOnTime(felt, window: 20) <= FixedChoices.introHapticsMaxDuty * 20 + 1e-6)
        #expect(driver.engineStarts == 1 && !driver.commands.contains(.stopPlayer))
    }

    @Test func typingAHandleIsStill() {
        var driver = live("messages")
        driver.now = 105
        driver.send(.scene(generation: 1, scene: "passportHandle", atBeat: 9))
        driver.advance()
        // The scene before it plays out to the swap; nothing after.
        let handle = driver.plays[1]
        #expect(handle.pattern.touches.allSatisfy { handle.startHost + $0.time < 100 + 9 * beat })
        driver.now = 107
        driver.send(.scene(generation: 1, scene: "passportHandle", atBeat: 12))
        // Back to the print: felt again, with a fresh age.
        driver.now = 110
        driver.send(.scene(generation: 1, scene: "passportPrint", atBeat: 16.5))
        driver.advance()
        let print = driver.plays.last!
        #expect(print.scene == "passportPrint")
        #expect(print.pattern.touches.count > 40)
        #expect(print.pattern.touches.allSatisfy { print.startHost + $0.time >= 100 + 16.5 * beat - 1e-6 })
    }

    @Test func theRoutesLatencyMovesTheTouchesToTheSoundHeard() {
        var driver = Driver()
        driver.rules.score = score
        driver.send(.begin)
        driver.send(.capable(true))
        driver.send(.started(timeline(latency: 0.15)))
        driver.send(.scene(generation: 1, scene: "promise", atBeat: 0))
        driver.send(.engineStarted(generation: 1))
        driver.advance()
        let segment = driver.plays[0]
        // The first bass note is heard 150 ms after it is rendered: the pluck lands there.
        #expect(abs(segment.startHost + segment.pattern.touches[0].time - (100 + score.bass[0].beat * beat + 0.15)) < 1e-6)
        #expect(abs(HapticCompanionRules.beat(heardAt: HapticCompanionRules.heardSeconds(ofBeat: 7.25, in: timeline(latency: 0.15)), in: timeline(latency: 0.15)) - 7.25) < 1e-6)
        // AirPods connect mid-run: rebuilt for the new latency.
        driver.now = 102
        driver.send(.latency(generation: 1, seconds: 0.2))
        driver.advance()
        let moved = driver.plays[1]
        let touch = moved.startHost + moved.pattern.touches[0].time - 100 - 0.2
        let notes = score.bass + score.rhythm + score.strums
        #expect(notes.contains { abs($0.beat * beat - touch.truncatingRemainder(dividingBy: 64 * beat)) < 1e-6 })
    }

    /// The route's latency grows just after a touch was felt: the same note, now due again a
    /// little later, is not felt twice.
    @Test func aLatencyChangeNeverReplaysATouch() {
        for extra in [0.02, 0.04, 0.07, 0.1] {
            var driver = live("inside")
            let first = driver.plays[0]
            let touch = first.pattern.touches[2]
            let felt = first.startHost + touch.time
            driver.now = felt + 0.001
            driver.send(.latency(generation: 1, seconds: extra))
            driver.advance()
            let second = driver.plays[1]
            let next = second.startHost + second.pattern.touches[0].time
            #expect(next - felt >= max(FixedChoices.introHapticsMinimumGap, touch.duration) - 1e-6, "latency +\(extra): \(next - felt)")
        }
    }

    @Test func aFigureIntoTypingAHandleIsNotFelt() {
        var driver = live("messages")
        driver.now = 105
        // As the soundtrack sends it: the scene, then its figure on the same beat.
        driver.send(.scene(generation: 1, scene: "passportHandle", atBeat: 9))
        driver.send(.oneShot(generation: 1, id: 4, clip: "step-1", atBeat: 9, hostTime: 0))
        driver.advance()
        let handle = driver.plays[1]
        #expect(handle.pattern.touches.allSatisfy { handle.startHost + $0.time < 100 + 9 * beat })
    }

    @Test func figuresInARowStayWithinTheDutyAcrossSwaps() {
        var driver = live("browseForMe")
        var felt: [(start: Double, end: Double)] = []
        var last = driver.plays[0]
        // A slide change every two beats, the fastest that still plays a figure.
        for step in 0..<16 {
            let at = 2.5 + Double(step) * 2
            driver.now = 100 + (at - 0.4) * beat
            felt += last.pattern.touches.filter { last.startHost + $0.time < driver.now + FixedChoices.introHapticsLead }
                .map { (last.startHost + $0.time, last.startHost + $0.time + max($0.duration, FixedChoices.introHapticsTransientLength)) }
            driver.send(.scene(generation: 1, scene: step % 2 == 0 ? "defaultBrowser" : "browseForMe", atBeat: at))
            driver.send(.oneShot(generation: 1, id: step, clip: "step-\(step % 3 + 1)", atBeat: at, hostTime: 0))
            driver.advance()
            last = driver.plays.last!
        }
        felt += last.pattern.touches.map { (last.startHost + $0.time, last.startHost + $0.time + max($0.duration, FixedChoices.introHapticsTransientLength)) }
        #expect(HapticScore.worstOnTime(felt, window: 20) <= FixedChoices.introHapticsMaxDuty * 20 + 1e-6)
        // Everything felt, across every swap, keeps its distance.
        let sorted = felt.sorted { $0.start < $1.start }
        #expect(zip(sorted, sorted.dropFirst()).allSatisfy { $1.start - $0.start >= FixedChoices.introHapticsMinimumGap - 1e-6 })
    }

    // MARK: The level

    /// A duck that ends in the middle of a pluck does not let the pluck's tail through: the
    /// level comes back when it has died, so the next thing felt is an onset.
    @Test func theLevelNeverComesBackInsideAPluck() {
        var driver = live("promise")
        let segment = driver.plays[0]
        let pluck = segment.pattern.touches.first { $0.duration > 0 && $0.time > 1 }!
        let onset = segment.startHost + pluck.time
        // The duck ends 30 ms into the pluck.
        driver.now = onset + 0.03 - FixedChoices.introHapticsDuckHold
        #expect(driver.send(.uiHaptic(at: driver.now)) == [.mute(true)])
        #expect(driver.advance(FixedChoices.introHapticsDuckHold + 0.001) == [])
        #expect(driver.rules.muted)
        let rest = driver.advance(pluck.duration)
        #expect(rest == [.mute(false)])
        #expect(driver.now >= onset + pluck.duration)
    }

    @Test func aUIHapticQuietsTheMusicBriefly() {
        var driver = live()
        driver.now = 101
        #expect(driver.send(.uiHaptic(at: 100.998)) == [.mute(true)])
        #expect(driver.rules.muted)
        // Another one extends it.
        driver.now = 101.1
        #expect(driver.send(.uiHaptic(at: 101.1)) == [])
        #expect(driver.advance(0.15) == [])
        // Back 180 ms after the last one (or a moment later, when a pluck is under way then).
        #expect(driver.advance(0.2) == [.mute(false)])
        #expect(!driver.rules.muted)
    }

    @Test func aPatternMadeDuringADuckStartsMuted() {
        var driver = live("promise")
        driver.now = 103
        driver.send(.uiHaptic(at: 103))
        driver.send(.scene(generation: 1, scene: "inside", atBeat: 5.5))
        driver.send(.oneShot(generation: 1, id: 1, clip: "step-1", atBeat: 5.5, hostTime: 0))
        let made = driver.advance()
        // The level was set before the pattern was handed over, and is still set.
        #expect(driver.commands.firstIndex(of: .mute(true))! < driver.commands.firstIndex(of: made[0])!)
        #expect(driver.rules.muted)
        #expect(driver.advance(0.2) == [.mute(false)])
    }

    // MARK: The lobby (docs/research/lobby-music.md §4)

    @Test func aLobbyRunIsCappedAStepUnderTheIntro() {
        var driver = Driver()
        driver.rules.score = score
        driver.send(.begin)
        driver.send(.profile(.lobby))
        driver.send(.capable(true))
        driver.send(.conditions(.init()))
        driver.send(.started(timeline()))
        driver.send(.scene(generation: 1, scene: "lobby-a", atBeat: 0))
        if case let .starting(generation) = driver.rules.engine { driver.send(.engineStarted(generation: generation)) }
        driver.advance()
        let touches = driver.plays[0].pattern.touches
        #expect(touches.count > 20)
        // Every touch at or under the downbeat's cap; most at or under the loop's.
        #expect(touches.allSatisfy { $0.intensity <= FixedChoices.lobbyHapticsDownbeat + 1e-9 })
        #expect(touches.contains { $0.intensity > FixedChoices.lobbyHapticsLoopCap })
        #expect(touches.filter { $0.intensity > FixedChoices.lobbyHapticsLoopCap + 1e-9 }.count <= 16 * 2)
        // The intro's run of the same scene is stronger, and a new run is the intro's again.
        var intro = live("lobby-a")
        #expect(intro.plays[0].pattern.touches.contains { $0.intensity > FixedChoices.lobbyHapticsDownbeat })
        driver.send(.begin)
        #expect(driver.rules.profile == .intro)
        _ = intro.advance()
    }

    @Test func aTouchOrAMovingListQuietsTheLobbysFeelUntilItsNextNote() {
        var driver = live("lobby-b")
        driver.now = 101
        var conditions = HapticCompanionRules.Conditions()
        conditions.touching = true
        #expect(driver.send(.conditions(conditions)) == [.mute(true)])
        #expect(driver.advance(8) .filter { if case .play = $0 { false } else { true } } == [])
        #expect(driver.rules.muted)
        conditions.touching = false
        // Back at once between notes, or when the pluck under way has died: never inside one.
        let back = driver.send(.conditions(conditions)) + driver.advance(0.2)
        #expect(back.contains(.mute(false)))
        #expect(!driver.rules.muted)
    }

    @Test func aHeldLobbyFadesTheFeelWithTheSoundAndBack() {
        var driver = live("lobby-a")
        driver.now = 104
        #expect(fade(driver.send(.held(generation: 1, true, fade: FixedChoices.lobbyLeaveCut)))! == (0, FixedChoices.lobbyLeaveCut))
        driver.now = 110
        #expect(fade(driver.send(.held(generation: 1, false, fade: FixedChoices.lobbyReturnFade)))! == (1, FixedChoices.lobbyReturnFade))
        // Another transport's hold is not this one's.
        #expect(driver.send(.held(generation: 9, true, fade: 0.06)) == [])
    }

    @Test func nothingBringsAHeldLobbysFeelBackButTheRejoin() {
        var driver = live("lobby-a")
        driver.now = 104
        driver.send(.held(generation: 1, true, fade: FixedChoices.lobbyLeaveCut))
        // Control Center over the page and away again: still held.
        driver.now = 105
        #expect(fade(driver.send(.ducked(generation: 1, true)))!.to == 0)
        driver.now = 106
        #expect(fade(driver.send(.ducked(generation: 1, false)))!.to == 0)
        // Haptic Music off and on from Settings: still held.
        var conditions = HapticCompanionRules.Conditions()
        conditions.on = false
        driver.send(.conditions(conditions))
        driver.advance(2)
        conditions.on = true
        let made = driver.send(.conditions(conditions))
        #expect(made.allSatisfy { if case let .level(envelope) = $0 { envelope.to == 0 } else { true } })
        #expect(driver.rules.envelope.to == 0)
        // The rejoin brings it back.
        driver.now = 112
        driver.send(.held(generation: 1, false, fade: FixedChoices.lobbyReturnFade))
        #expect(driver.rules.envelope.to == 1 && driver.rules.envelope.length == FixedChoices.lobbyReturnFade)
    }

    @Test func holdsStack() {
        var driver = live()
        // Plain resigns: the feel fades with the sound (a fade, not a mute).
        #expect(fade(driver.send(.ducked(generation: 1, true)))! == (0, FixedChoices.soundtrackDuckFade))
        #expect(driver.send(.uiHaptic(at: 100)) == [.mute(true)])
        #expect(driver.advance(0.3) == [.mute(false)])
        #expect(driver.send(.conditions(.init(sheet: true))) == [.mute(true)])
        // Back: in on the fade-in, still held by the sheet.
        #expect(fade(driver.send(.ducked(generation: 1, false)))! == (1, FixedChoices.soundtrackReturnFade))
        #expect(driver.send(.conditions(.init(keyboard: true))) == [])
        #expect(driver.send(.conditions(.init())) == [.mute(false)])
        // The pattern kept its place through all of it: nothing was stopped or rebuilt.
        #expect(driver.plays.count == 1)
        #expect(!driver.commands.contains(.stopPlayer))
    }

    // MARK: The glyph and the device

    @Test func theGlyphOffStopsThePatternAndKeepsTheEngine() {
        var driver = live()
        // Out on the mute's fade, the last hits softer; then the pattern stops.
        #expect(fade(driver.send(.conditions(.init(on: false))))! == (0, FixedChoices.soundtrackMuteFade))
        #expect(driver.advance(FixedChoices.soundtrackMuteFade) == [.stopPlayer])
        // Nothing more is scheduled while it is off.
        driver.now = 104
        driver.send(.scene(generation: 1, scene: "icon", atBeat: 7))
        #expect(driver.advance().isEmpty)
        // Ten taps in two seconds: one engine, a consistent end.
        for tap in 0..<10 {
            driver.now = 105 + Double(tap) * 0.2
            driver.send(.conditions(.init(on: tap % 2 == 0)))
            driver.advance()
        }
        driver.advance(2)
        #expect(driver.engineStarts == 1 && driver.engineStops == 0)
        #expect(driver.commands.last == .stopPlayer)
        // On: in on the fade-in, a fresh pattern that carries it.
        driver.send(.conditions(.init(on: true)))
        driver.advance()
        #expect(driver.plays.last!.pattern.level.first?.value ?? 1 < 0.1)
        #expect(driver.plays.last!.scene == "icon")
        #expect(abs(driver.plays.last!.startHost - (driver.now + 0.025)) < 1e-9)
    }

    @Test func lowPowerAndHeatStopTheEngineUntilTheyPass() {
        for condition in [HapticCompanionRules.Conditions(lowPower: true), .init(hot: true)] {
            var driver = live()
            #expect(driver.send(.conditions(condition)) == [.stopPlayer, .stopEngine])
            #expect(driver.rules.engine == .off)
            driver.now = 110
            // Back: a new engine, and the scene from where the music is.
            #expect(driver.send(.conditions(.init())) == [.startEngine(generation: 2)])
            driver.send(.engineStarted(generation: 2))
            driver.advance()
            let segment = driver.plays.last!
            #expect(segment.engineGeneration == 2)
            #expect(segment.startHost + segment.pattern.touches.last!.time < 110.03 + FixedChoices.introHapticsPatternLength)
        }
    }

    @Test func staleGenerationsDoNothing() {
        var driver = live()
        let before = driver.commands.count
        // An old transport's events.
        driver.send(.scene(generation: 0, scene: "icon", atBeat: 4))
        driver.send(.oneShot(generation: 0, id: 1, clip: "step-1", atBeat: 4, hostTime: 0))
        driver.send(.cancelled(generation: 0, ids: [1]))
        driver.send(.ducked(generation: 0, true))
        driver.send(.latency(generation: 0, seconds: 0.3))
        driver.send(.ending(generation: 0, .fade))
        driver.send(.stopped(generation: 0, reason: .ended))
        // An old engine's reports.
        driver.send(.engineStarted(generation: 0))
        driver.send(.engineFailed(generation: 7))
        driver.send(.engineStopped(generation: 7))
        driver.advance()
        #expect(driver.commands.count == before)
        #expect(driver.rules.phase == .live && driver.rules.engine == .ready(1))
    }

    @Test func theEngineRecoversOnceThenTheRunGoesWithout() {
        var driver = live()
        // The system stopped it (or reset the haptic server): one restart, from where the music is.
        #expect(driver.send(.engineStopped(generation: 1)) == [.stopPlayer, .stopEngine, .startEngine(generation: 2)])
        driver.send(.engineStarted(generation: 2))
        driver.advance()
        #expect(driver.plays.count == 2)
        #expect(driver.rules.isAvailable)
        // Again: off for the run, and the glyph goes.
        #expect(driver.send(.engineStopped(generation: 2)) == [.stopPlayer, .stopEngine, .available(false)])
        driver.send(.scene(generation: 1, scene: "icon", atBeat: 9))
        #expect(driver.advance().isEmpty)
        // The next run starts clean.
        #expect(driver.send(.begin) == [.available(true)])
        #expect(driver.send(.started(timeline(2, at: 200))) == [.startEngine(generation: 3)])
    }

    @Test func anEngineThatCannotStartOrPlayIsOffForTheRun() {
        var driver = Driver()
        driver.rules.score = score
        driver.send(.begin)
        driver.send(.capable(true))
        driver.send(.started(timeline()))
        #expect(driver.send(.engineFailed(generation: 1)) == [.stopPlayer, .stopEngine, .available(false)])
        #expect(driver.send(.scene(generation: 1, scene: "inside", atBeat: 0)) == [])
        #expect(driver.advance().isEmpty)
        #expect(driver.engineStarts == 1)
    }

    // MARK: The transport

    @Test func aStoppedTransportReleasesTheEngineAndANewOneStartsFresh() {
        var driver = live()
        // The background, a call: the music's clock stops.
        #expect(fade(driver.send(.stopped(generation: 1, reason: .inactive)))! == (0, FixedChoices.soundtrackDuckFade))
        #expect(driver.advance(1) == [.stopPlayer, .stopEngine])
        #expect(driver.rules.phase == .live)
        // Back: a new timeline from bar 1, a new engine, a fresh age.
        driver.now = 150
        #expect(driver.send(.started(timeline(2, at: 150))) == [.startEngine(generation: 2)])
        driver.send(.scene(generation: 2, scene: "inside", atBeat: 0))
        driver.send(.engineStarted(generation: 2))
        driver.advance()
        let segment = driver.plays.last!
        #expect(segment.pattern.touches.count > 50)
        // The new transport comes in on the fade-in, from its first heard moment.
        #expect(segment.pattern.level.first!.value < 0.1 && segment.pattern.level.last!.value == 1)
        #expect(segment.startHost + segment.pattern.touches.last!.time > 185)
    }

    @Test func theUsersAudioOrAPagesSoundStopsItForTheRun() {
        for reason in [SoundtrackStopReason.otherAudio, .pageAudio] {
            var driver = live()
            if reason == .otherAudio {
                // Out with the sound's 0.8 s, the last hits softer.
                #expect(fade(driver.send(.stopped(generation: 1, reason: reason)))! == (0, FixedChoices.soundtrackOtherAudioFade))
                #expect(driver.advance(1) == [.stopPlayer, .stopEngine])
            } else {
                // A page took the session: cut, as the sound is.
                #expect(driver.send(.stopped(generation: 1, reason: reason)) == [.stopPlayer, .stopEngine])
            }
            // The soundtrack sends no new transport in this run: nothing more happens.
            #expect(driver.advance(60).isEmpty)
            #expect(driver.rules.engine == .off)
        }
    }

    @Test func aRunThatEndsByItselfIsOver() {
        var driver = live()
        #expect(fade(driver.send(.stopped(generation: 1, reason: .ended)))! == (0, FixedChoices.soundtrackTakeoverFade))
        #expect(driver.rules.phase == .ended)
        #expect(driver.send(.scene(generation: 1, scene: "icon", atBeat: 4)) == [])
        #expect(driver.advance(5) == [.stopPlayer, .stopEngine])
    }

    /// The presenter's end and the soundtrack's events come from two senders: a start that
    /// arrives after the run's end does not bring the run back.
    @Test func aStartAfterTheRunsEndDoesNothing() {
        var driver = live()
        driver.send(.end(.fade))
        #expect(driver.rules.phase == .ended)
        #expect(driver.send(.started(timeline(2, at: 300))) == [])
        #expect(driver.send(.scene(generation: 2, scene: "inside", atBeat: 0)) == [])
        #expect(!driver.advance(5).contains { if case .play = $0 { true } else { false } })
        #expect(driver.rules.phase == .ended && driver.rules.engine == .off)
        // Before any run: the same.
        var idle = Driver()
        idle.rules.score = score
        idle.send(.capable(true))
        #expect(idle.send(.started(timeline())) == [])
        #expect(idle.rules.phase == .idle)
    }

    // MARK: Endings

    @Test func aFadeOrACutFadesWithTheSound() {
        for ending in [SoundtrackEnding.fade, .cut] {
            var driver = live()
            let seconds = ending == .cut ? FixedChoices.soundtrackTakeoverFade : FixedChoices.soundtrackEndFade
            #expect(fade(driver.send(.end(ending)))! == (0, seconds))
            #expect(driver.rules.phase == .ended)
            #expect(driver.advance(seconds) == [.stopPlayer, .stopEngine])
            // Nothing schedules again, whatever still arrives from the soundtrack.
            driver.send(.ending(generation: 1, ending))
            driver.send(.scene(generation: 1, scene: "icon", atBeat: 4))
            driver.send(.oneShot(generation: 1, id: 3, clip: "ending", atBeat: 6, hostTime: 0))
            driver.send(.stopped(generation: 1, reason: .ended))
            #expect(driver.advance(10).isEmpty)
        }
    }

    @Test func aResolvePlaysOnePluckOnTheChordThenReleases() {
        var driver = live()
        driver.now = 110
        // The scene's pattern stops at once.
        #expect(driver.send(.end(.resolve)) == [.stopPlayer])
        #expect(driver.rules.phase == .resolving)
        // The soundtrack says the same: nothing twice.
        #expect(driver.send(.ending(generation: 1, .resolve)) == [])
        driver.now = 110.01
        // The ending clip is scheduled for the next eighth; its chord is a beat later.
        let clipBeat = 16.5
        let made = driver.send(.oneShot(generation: 1, id: 9, clip: "ending", atBeat: clipBeat, hostTime: 0))
        #expect(made.count == 1)
        let pluck = driver.plays.last!
        #expect(pluck.kind == .ending)
        #expect(pluck.pattern.touches == [.init(time: 0, intensity: 1.0, sharpness: 0.10, duration: 0.20, decay: 0.8)])
        #expect(abs(pluck.startHost - (100 + (clipBeat + 1) * beat)) < 1e-6)
        // At least a beat after the tap, so clear of Let's Go's success.
        #expect(pluck.startHost - 110 >= beat)
        // A slide's figure arriving now is not felt.
        #expect(driver.send(.oneShot(generation: 1, id: 10, clip: "step-1", atBeat: 17, hostTime: 0)) == [])
        // The 0.5 s wait does nothing once the clip came.
        #expect(driver.advance(0.6).isEmpty)
        // Released when the pluck has died away, well inside 1.5 s of the tap.
        let rest = driver.advance(1)
        #expect(rest == [.stopPlayer, .stopEngine])
        #expect(driver.now - 110 <= 1.61)
        #expect(pluck.startHost + 0.2 + FixedChoices.introHapticsLead - 110 < 1.5)
        #expect(driver.rules.phase == .ended)
        // The soundtrack's own stop, seconds later, changes nothing.
        #expect(driver.send(.stopped(generation: 1, reason: .ended)) == [])
    }

    @Test func aResolveWithNoEndingClipJustEnds() {
        var driver = live()
        driver.send(.end(.resolve))
        #expect(driver.advance(0.49).isEmpty)
        #expect(driver.advance(0.02) == [.stopPlayer, .stopEngine])
        #expect(driver.rules.phase == .ended)
    }

    @Test func aCutRetiresThePluck() {
        var driver = live()
        driver.send(.end(.resolve))
        driver.send(.oneShot(generation: 1, id: 9, clip: "ending", atBeat: 4, hostTime: 0))
        // A second resolve or a fade does not change an ending; a cut does.
        #expect(driver.send(.end(.fade)) == [])
        #expect(driver.send(.end(.cut)) == [.stopPlayer, .stopEngine])
        #expect(driver.rules.phase == .ended)
        #expect(driver.advance(3).isEmpty)

        // The soundtrack cancelling the ending's clip does the same.
        var other = live()
        other.send(.end(.resolve))
        other.send(.oneShot(generation: 1, id: 9, clip: "ending", atBeat: 4, hostTime: 0))
        #expect(other.send(.cancelled(generation: 1, ids: [9])) == [.stopPlayer, .stopEngine])
        // And so does its transport stopping (a link arrived).
        var third = live()
        third.send(.end(.resolve))
        #expect(third.send(.stopped(generation: 1, reason: .ended)) == [.stopPlayer, .stopEngine])
        #expect(third.rules.phase == .ended)
    }

    @Test func aResolveWithTheGlyphOffOrNoEngineJustEnds() {
        var off = live()
        off.send(.conditions(.init(on: false)))
        #expect(off.send(.end(.resolve)) == [.stopPlayer, .stopEngine])
        #expect(off.rules.phase == .ended)
        var none = live(capable: false)
        #expect(none.send(.end(.resolve)) == [])
        #expect(none.rules.phase == .ended)
    }

    /// The pluck does not outlive the glyph turned off, Low Power Mode or heat.
    @Test func anEndingStopsWhenItMayNoLongerPlay() {
        for condition in [HapticCompanionRules.Conditions(on: false), .init(lowPower: true), .init(hot: true)] {
            // Before the ending's clip is scheduled.
            var early = live()
            early.send(.end(.resolve))
            #expect(early.send(.conditions(condition)) == [.stopPlayer, .stopEngine])
            #expect(early.rules.phase == .ended)
            #expect(early.send(.oneShot(generation: 1, id: 9, clip: "ending", atBeat: 4, hostTime: 0)) == [])
            // And with the pluck already handed over.
            var late = live()
            late.send(.end(.resolve))
            late.send(.oneShot(generation: 1, id: 9, clip: "ending", atBeat: 4, hostTime: 0))
            #expect(late.send(.conditions(condition)) == [.stopPlayer, .stopEngine])
            #expect(late.advance(3).isEmpty)
        }
        // A hold only mutes it.
        var held = live()
        held.send(.end(.resolve))
        #expect(held.send(.conditions(.init(sheet: true))) == [.mute(true)])
        #expect(held.rules.phase == .resolving)
    }

    /// A pluck's tail is not let through when the pattern that replaces it is empty.
    @Test func theLevelWaitsForAPluckThatAnEmptyPatternReplaces() {
        var driver = live("promise")
        let segment = driver.plays[0]
        let last = segment.pattern.touches.last!
        let onset = segment.startHost + last.time
        // Ducked over the scene's last pluck; the duck ends inside it, and a rebuild with
        // nothing left to play lands there too.
        driver.now = onset + 0.03 - FixedChoices.introHapticsDuckHold
        driver.send(.uiHaptic(at: driver.now))
        driver.advance(FixedChoices.introHapticsDuckHold - 0.02)
        driver.send(.latency(generation: 1, seconds: 0))
        #expect(!driver.advance(0.021).contains(.mute(false)))
        #expect(driver.rules.muted)
        #expect(driver.advance(last.duration).contains(.mute(false)))
    }

    @Test func noEndingPluckAfterAStretchThatUsedTheBudget() {
        var driver = live("browseForMe")
        for step in 0..<16 {
            let at = 2.5 + Double(step) * 2
            driver.now = 100 + (at - 0.4) * beat
            driver.send(.scene(generation: 1, scene: step % 2 == 0 ? "defaultBrowser" : "browseForMe", atBeat: at))
            driver.send(.oneShot(generation: 1, id: step, clip: "step-1", atBeat: at, hostTime: 0))
            driver.advance()
        }
        driver.now += 0.3
        driver.send(.end(.resolve))
        let clip = (HapticCompanionRules.beat(heardAt: driver.now, in: timeline()) * 2).rounded(.up) / 2
        let made = driver.send(.oneShot(generation: 1, id: 99, clip: "ending", atBeat: clip, hostTime: 0))
        // Either the pluck fits the budget or the run just ends; never over the limit.
        if case let .play(pluck)? = made.first {
            #expect(pluck.kind == .ending)
        } else {
            #expect(made == [.stopPlayer, .stopEngine])
        }
    }

    @Test func theSoundtracksOwnEndingEndsARunThePresenterDidNot() {
        var driver = live()
        #expect(fade(driver.send(.ending(generation: 1, .fade)))! == (0, FixedChoices.soundtrackEndFade))
        #expect(driver.rules.phase == .ended)
    }

    @Test func aNewRunCutsAnEndingStillPending() {
        var driver = live()
        driver.send(.end(.resolve))
        driver.send(.oneShot(generation: 1, id: 9, clip: "ending", atBeat: 4, hostTime: 0))
        #expect(driver.send(.begin) == [.stopPlayer, .stopEngine])
        #expect(driver.rules.phase == .live)
        // The old ending's wakes do nothing to the new run.
        driver.send(.started(timeline(2, at: 100.5)))
        driver.send(.engineStarted(generation: 2))
        #expect(driver.advance(3).allSatisfy { if case .play = $0 { true } else { false } })
        #expect(driver.rules.phase == .live && driver.rules.engine == .ready(2))
    }

    // MARK: Clocks

    @Test func theTightestClockSampleWins() {
        // (host before, engine, host after): the middle sample was read with no gap.
        let offset = HapticClock.offset([(10, 55.2, 10.4), (11, 56.0001, 11.0002), (12, 57.3, 12.1)])
        #expect(abs(offset! - (56.0001 - 11.0001)) < 1e-9)
        #expect(HapticClock.offset([]) == nil)
    }

    // MARK: Envelopes (owner, 2026-12-05: haptics follow the sound's fades)

    @Test func envelopesFollowTheSoundsCurve() {
        let rise = HapticEnvelope(from: 0, to: 1, startHost: 10, length: FixedChoices.soundtrackFadeIn)
        // Clearly there within 0.2 s, never a step, full at the end.
        #expect(rise.value(atHost: 10) == 0)
        #expect(rise.value(atHost: 10.2) > 0.18)
        #expect(rise.value(atHost: 10 + FixedChoices.soundtrackFadeIn) == 1)
        var last = 0.0
        for step in 1...160 {
            let value = rise.value(atHost: 10 + Double(step) * 0.01)
            #expect(value >= last && value - last < 0.02, "a step at \(step)")
            last = value
        }
        // A fall leaves gently: still most of its level a fifth of the way through.
        let fall = HapticEnvelope(from: 1, to: 0, startHost: 0, length: 1)
        #expect(fall.value(atHost: 0.2) > 0.9 && fall.value(atHost: 1) < 1e-9)
        // As control points from a pattern's start inside the fade: they begin where the level is.
        let points = rise.points(fromHost: 10.4)
        #expect(abs(points[0].value - rise.value(atHost: 10.4)) < 1e-9 && points.last!.value == 1 && points.count <= 16)
        #expect(rise.points(fromHost: 20).isEmpty)
        #expect(HapticEnvelope(from: 1, to: 0, startHost: 0, length: 1).points(fromHost: 5) == [.init(time: 0, value: 0)])
    }

    /// A fade-out's last hits are softer, never just stopped: what still plays during it carries
    /// the falling level, and the engine goes only once the level is at zero.
    @Test func aFadeOutSoftensTheLastHits() {
        var driver = live("browseForMe")
        driver.now = 110
        let out = driver.send(.stopped(generation: 1, reason: .otherAudio))
        guard case let .level(envelope)? = out.first else {
            Issue.record("no fade: \(out)")
            return
        }
        #expect(!driver.commands.contains(.stopPlayer), "nothing is cut while it fades")
        #expect(envelope.value(atHost: 110.4) > 0 && envelope.value(atHost: 110.4) < 1)
        #expect(envelope.value(atHost: 110 + FixedChoices.soundtrackOtherAudioFade) < 1e-9)
        #expect(driver.advance(FixedChoices.soundtrackOtherAudioFade) == [.stopPlayer, .stopEngine])
    }

    // MARK: Timing (owner, 2026-12-05: in time with the music)

    @Test func aTouchIsScheduledWhenItsSoundLeavesTheSpeaker() {
        let line = timeline(latency: 0.17)
        // Beat 0's render time, the beat on the tempo grid, the output path; nothing added up.
        #expect(abs(HapticCompanionRules.audioSeconds(ofBeat: 8, in: line) - (100 + 8 * beat + 0.17)) < 1e-9)
        #expect(abs(HapticCompanionRules.heardSeconds(ofBeat: 8, in: line) - (100 + 8 * beat + 0.17 + HapticTiming.touchOffset)) < 1e-9)
        #expect(abs(HapticCompanionRules.beat(heardAt: HapticCompanionRules.heardSeconds(ofBeat: 123.25, in: line), in: line) - 123.25) < 1e-9)
        // Ten minutes in: the same formula, no drift.
        #expect(abs(HapticCompanionRules.audioSeconds(ofBeat: 960, in: line) - (100 + 600 + 0.17)) < 1e-6)
        // The Debug offset for device variants.
        #expect(HapticTiming.offset(arguments: ["Plain", "-PlainIntroHapticsOffsetMs", "-20"]) == -0.02)
        #expect(HapticTiming.offset(arguments: ["Plain"]) == 0)
    }

    @Test func everyLoopStartsFromTheClock() {
        let line = timeline()
        // One second in: the next loop starts at 40 s (16 bars at 96 BPM), a lead before it.
        let delay = HapticCompanionRules.refreshDelay(now: 101, timeline: line)
        #expect(abs(delay - (39 - 2 * FixedChoices.introHapticsLead)) < 1e-6)
        // Just before a boundary: the one after it.
        #expect(HapticCompanionRules.refreshDelay(now: 139.6, timeline: line) > 39)
        #expect(delay <= FixedChoices.introHapticsRefresh)
        // A held scene's refreshes land a lead before each loop's first beat.
        var driver = live("browseForMe")
        let first = driver.plays.count
        driver.advance(81)
        let starts = driver.plays[first...].map(\.startHost)
        #expect(starts.count == 2)
        for start in starts {
            let beatThere = HapticCompanionRules.beat(heardAt: start, in: line)
            let toBoundary = (64 - beatThere.truncatingRemainder(dividingBy: 64)) * beat
            #expect(toBoundary < 0.1, "a refresh at beat \(beatThere)")
        }
    }

    @Test func aReanchorMovesEveryLaterTouch() {
        var driver = live("inside")
        let before = driver.plays.last!
        driver.now = 102
        driver.send(.reanchored(generation: 1, beatZeroHostTime: UInt64(HostClock.ticks(forSeconds: 100.012))))
        driver.advance()
        let after = driver.plays.last!
        #expect(after.revision > before.revision)
        // The same note, 12 ms later.
        let note = before.pattern.touches.map { before.startHost + $0.time }.first { $0 > 103 }!
        #expect(after.pattern.touches.map { after.startHost + $0.time }.contains { abs($0 - note - 0.012) < 1e-6 })
    }

    /// Review: a resign and return during the glyph's fade-out never brings the feel back, and
    /// the pattern still stops.
    @Test func offStaysOffThroughAResign() {
        var driver = live()
        driver.send(.conditions(.init(on: false)))
        driver.now = 100.4
        driver.send(.ducked(generation: 1, true))
        driver.now = 100.6
        let back = driver.send(.ducked(generation: 1, false))
        if case let .level(envelope)? = back.first { #expect(envelope.to == 0) }
        #expect(driver.advance(1.2).contains(.stopPlayer))
    }

    /// Review: the glyph turned on while the run's fade-out plays never cancels the engine's stop.
    @Test func aGlyphChangeDuringTheEndsFadeKeepsTheStop() {
        var driver = live()
        driver.send(.conditions(.init(on: false)))
        driver.send(.end(.fade))
        driver.send(.conditions(.init(on: true)))
        driver.advance(3)
        #expect(driver.engineStops == 1)
        #expect(driver.rules.engine == .off)
    }
}
