import BrowserCore
import Foundation
@testable import Soundtrack
import Testing

/// The haptic music's generator (docs/research/intro-haptics.md §5): the soundtrack's notes as
/// touches, and the limits every pattern keeps.
@Suite struct HapticScoreTests {
    private let score: HapticScore
    private let scenes: [String]
    private var loop: Double { Double(score.loopBeats) }
    private var eighths: [Double] { stride(from: 0, to: loop, by: 0.5).map { $0 } }

    init() throws {
        score = try HapticScore.load(from: #require(SoundtrackScore.directory))
        scenes = score.scenes.keys.sorted()
    }

    private func span(_ scene: String, at beat: Double = 0) -> HapticSpan {
        HapticSpan(scene: scene, startBeat: beat)
    }

    private func life(_ scene: String, at beat: Double = 0) -> [HapticNote] {
        score.touches(HapticArrangement(current: span(scene, at: beat)), from: beat)
    }

    private func seconds(_ note: HapticNote, from beat: Double = 0) -> Double { (note.beat - beat) * score.secondsPerBeat }

    /// No touch starts under the gap after the one before it, or while that one still sounds.
    private func expectSpaced(_ notes: [HapticNote], _ comment: Comment) {
        for (a, b) in zip(notes, notes.dropFirst()) {
            let gap = (b.beat - a.beat) * score.secondsPerBeat
            #expect(gap >= max(FixedChoices.introHapticsMinimumGap, a.duration) - 1e-6, "\(comment): \(a.beat) then \(b.beat)")
        }
    }

    @Test func readsTheMusicFromTheScore() {
        #expect(score.bpm == 96)
        #expect(score.loopBeats == 64)
        #expect(score.beatsPerBar == 4)
        #expect(score.bass.count == 55)
        // The cross-stick only: not the shaker's eighths, not the swirl.
        #expect(score.rhythm.count == 38)
        #expect(score.stingers.keys.sorted() == ["step-1", "step-2", "step-3"])
        #expect(score.stingers.values.allSatisfy { $0.count == 4 && $0 == $0.sorted() && $0[3] < 1 })
        #expect(score.endingChordBeats == 1)
        // One bass note a bar anchors it: the chord change, struck at the full motor.
        #expect(score.bass.filter(\.anchorsBar).count == 16)
        #expect(score.bass.filter(\.anchorsBar).allSatisfy { $0.intensity == FixedChoices.introHapticsDownbeat.intensity })
        // The guitar's strums the bass does not double: one tap each, as the rhythm.
        #expect(!score.strums.isEmpty && score.strums.allSatisfy { $0.voice == .rhythm })
        #expect(score.strums.allSatisfy { strum in !score.bass.contains { abs($0.beat - strum.beat) < FixedChoices.introHapticsGuitarStrumBeats } })
    }

    @Test func aSceneFeelsOnlyTheStemsItPlays() {
        for scene in scenes {
            let voices = Set(life(scene).map(\.voice))
            let stems = score.scenes[scene]!
            if FixedChoices.introHapticsQuietScenes.contains(scene) {
                #expect(voices.isEmpty, "\(scene)")
                continue
            }
            #expect(voices.contains(.bass) == stems.bass, "\(scene)")
            #expect(voices.contains(.rhythm) == (stems.rhythm || stems.strums), "\(scene)")
            #expect(!voices.contains(.stinger) && !voices.contains(.ending))
        }
        // The splash is the guitar alone; typing a handle is the keyboard's.
        #expect(life("splash").isEmpty)
        #expect(life("passportHandle").isEmpty)
        // Where the brushes rest, the guitar's strums are the rhythm.
        #expect(Set(life("promise").map(\.voice)) == [.bass, .rhythm])
        #expect(life("promise").filter { $0.voice == .rhythm }.allSatisfy { note in score.strums.contains { abs($0.beat - note.beat.truncatingRemainder(dividingBy: Double(score.loopBeats))) < 1e-9 } })
        #expect(Set(life("inside").map(\.voice)) == [.bass, .rhythm])
    }

    @Test func everyTouchKeepsTheLimits() {
        for scene in scenes {
            let notes = life(scene)
            for note in notes {
                // Only the downbeat's accent reaches past the loop's cap, to the peak.
                #expect(note.intensity <= (note.anchorsBar ? FixedChoices.introHapticsPeakIntensity : FixedChoices.introHapticsLoopIntensityCap))
                #expect(note.intensity >= 0.2)
                #expect((0...1).contains(note.sharpness))
                #expect(note.duration <= FixedChoices.introHapticsMaxContinuous)
            }
            expectSpaced(notes, "\(scene)")
            // The motor is on under a fifth of any 20 s.
            #expect(score.duty(of: notes) <= FixedChoices.introHapticsMaxDuty, "\(scene): \(score.duty(of: notes))")
        }
    }

    @Test func aboutTwoTouchesASecond() {
        let full = life("browseForMe").filter { seconds($0) < 20 }
        // The 16-bar score's sparser bass: about two touches a second all the same.
        #expect((1.8...2.4).contains(Double(full.count) / 20), "\(full.count)")
        // The bass wins where the cross-stick lands with it; both are felt.
        #expect(full.filter { $0.voice == .bass }.count >= 24)
        #expect(full.filter { $0.voice == .rhythm }.count >= 12)
        // Under 18 % for the fullest scene.
        #expect(score.duty(of: full) < 0.18)
    }

    @Test func bassPlucksFollowTheLine() {
        let bass = score.bass
        // D2 is the roundest; the line's high notes are crisper.
        let line = bass.filter { !$0.anchorsBar }
        #expect(abs(line.map(\.sharpness).min()! - FixedChoices.introHapticsBassSharpness.low) < 1e-9)
        #expect(line.map(\.sharpness).max()! <= FixedChoices.introHapticsBassSharpness.high + 1e-9)
        #expect(line.map(\.sharpness).max()! > 0.32)
        // The downbeat is a little crisper than the line under it.
        #expect(bass.filter(\.anchorsBar).allSatisfy { $0.sharpness >= FixedChoices.introHapticsBassSharpness.low + FixedChoices.introHapticsDownbeat.sharpness - 1e-9 })
        // Each note is a tap on its onset with a brief tail: a defined beat, not a swell.
        #expect(bass.allSatisfy { $0.struck && $0.duration <= 0.06 })
        // Held notes get the long pluck, pickups the short one.
        #expect(Set(bass.map(\.duration)) == [FixedChoices.introHapticsBassDuration, FixedChoices.introHapticsBassPickupDuration])
        #expect(bass.filter(\.anchorsBar).allSatisfy { $0.duration == FixedChoices.introHapticsBassDuration })
    }

    @Test func timesComeFromTheTempo() {
        let note = life("promise")[1]
        let pattern = HapticPattern([note], startBeat: 0, secondsPerBeat: score.secondsPerBeat)
        #expect(abs(pattern.touches[0].time - note.beat * 60 / score.bpm) < 1e-9)
        var slow = score
        slow.bpm = 48
        #expect(abs(HapticPattern([note], startBeat: 0, secondsPerBeat: slow.secondsPerBeat).touches[0].time - note.beat * 60 / 48) < 1e-9)
    }

    /// Entered at any eighth of the loop, a scene is felt in full for as long as it plays: one
    /// pattern covers `introHapticsPatternLength`, and a later one is the same music.
    @Test func aHeldSceneIsFeltInFullAsLongAsItPlays() {
        let length = FixedChoices.introHapticsPatternLength
        for start in eighths {
            let notes = life("defaultBrowser", at: start + 64)
            let ages = notes.map { seconds($0, from: start + 64) }
            #expect(ages.allSatisfy { $0 >= 0 && $0 < length }, "from \(start)")
            // Never a gap: every second of the pattern has a touch near it.
            #expect(zip(ages, ages.dropFirst()).allSatisfy { $1 - $0 < 1 }, "from \(start)")
            #expect(ages.last! > length - 1, "from \(start)")
            let late = notes.filter { seconds($0, from: start + 64) >= length / 2 }
            #expect(late.filter { $0.voice == .bass }.count >= 24, "from \(start): \(late.count)")
            expectSpaced(notes, "from \(start)")
        }
        // Ten minutes in, the scene is the same music.
        let later = score.touches(HapticArrangement(current: span("defaultBrowser")), from: 960)
        let first = life("defaultBrowser")
        #expect(later.count == first.count)
        #expect(zip(later, first).allSatisfy { abs($0.beat - 960 - $1.beat) < 1e-6 && $0.voice == $1.voice && $0.intensity == $1.intensity })
        // The loop's seam is inside the life: touches on both sides of it.
        let across = life("inside", at: 30)
        #expect(across.contains { $0.beat < 32 } && across.contains { $0.beat >= 32 && $0.beat < 34 })
    }

    /// A late start, the glyph turned on, a refresh or a rebuild is the same music from a later beat.
    @Test func aSuffixKeepsEveryLaterTouch() {
        let whole = life("messages")
        for from in eighths.map({ $0 + 3 }) + [40.25, 63.9] {
            let suffix = score.touches(HapticArrangement(current: span("messages")), from: from)
            // A later pattern reaches further; where both reach, they are the same touches.
            // (A touch the whole life dropped for its neighbor before `from` may lead the suffix.)
            let shared = suffix.filter { $0.beat <= whole.last!.beat }
            let tail = whole.filter { $0.beat >= from }
            #expect(shared == tail || Array(shared.dropFirst()) == tail, "from \(from)")
        }
    }

    /// A slide change's figure lands whole at any eighth, also across the loop's seam, and what
    /// it lands on makes room for it.
    @Test func aFigureIsFeltWholeAtEveryEighth() {
        for (index, start) in (eighths + [31.5, 63.5]).enumerated() {
            let clip = "step-\(index % 3 + 1)"
            let arrangement = HapticArrangement(
                outgoing: span("inside"), current: span("blocking", at: start),
                stingers: [HapticStinger(id: 1, clip: clip, atBeat: start)]
            )
            let notes = score.touches(arrangement, from: max(0, start - 2))
            let taps = notes.filter { $0.voice == .stinger }
            #expect(taps.count == 4, "at \(start)")
            #expect(taps.map(\.sharpness) == taps.map(\.sharpness).sorted(), "rising")
            #expect(taps.allSatisfy { $0.intensity == FixedChoices.introHapticsStingerIntensity })
            #expect(taps.map(\.intensity).max()! <= FixedChoices.introHapticsPeakIntensity)
            expectSpaced(notes, "figure at \(start)")
        }
    }

    /// Figures on every other beat over the fullest scene (the fastest the soundtrack plays
    /// them) would push the motor past a fifth of the time: taps, then plucks, give way, and
    /// every figure stays whole.
    @Test func figuresOnAFullSceneStayWithinTheDuty() {
        for count in [5, 6, 12] {
            let stingers = (0..<count).map { HapticStinger(id: $0, clip: "step-\($0 % 3 + 1)", atBeat: 2.5 + Double($0) * 2) }
            let arrangement = HapticArrangement(current: span("browseForMe"), stingers: stingers)
            let notes = score.touches(arrangement, from: 0)
            #expect(score.duty(of: notes) <= FixedChoices.introHapticsMaxDuty + 1e-9, "\(count) figures: \(score.duty(of: notes))")
            #expect(notes.filter { $0.voice == .stinger }.count == 4 * count, "these few figures stay whole")
            #expect(notes.contains { $0.voice == .bass })
            expectSpaced(notes, "\(count) figures")
            // Where the unthinned touches are over the limit the rule did the work; where they
            // are not (the bass's tail is short), nothing was dropped.
            let raw = score.merge(score.life(span("browseForMe"), from: 0) + stingers.flatMap { score.stinger($0) })
            #expect(score.duty(of: raw) > FixedChoices.introHapticsMaxDuty || notes == raw)
        }
        // What was already handed over counts: after a stretch that was over the limit, the
        // next pattern waits until the motor has had its rest.
        let busy = (0..<40).map { (beat: Double($0) * 0.8, length: 0.12) }
        let after = score.touches(HapticArrangement(current: span("browseForMe")), from: 32, history: busy)
        let fresh = score.touches(HapticArrangement(current: span("browseForMe")), from: 32)
        #expect(after.count < fresh.count)
        #expect(after.first!.beat > fresh.first!.beat + 1)
    }

    /// Typing a handle is the keyboard's: no figure is felt over it either, while one that lands
    /// before it (on the scene going out) still is.
    @Test func noFigureOverAQuietScene() {
        let into = HapticArrangement(outgoing: span("messages"), current: span("passportHandle", at: 8), stingers: [HapticStinger(id: 1, clip: "step-1", atBeat: 8)])
        let notes = score.touches(into, from: 4)
        #expect(!notes.isEmpty)
        #expect(notes.allSatisfy { $0.beat < 8 && $0.voice != .stinger })
        let early = HapticArrangement(outgoing: span("messages"), current: span("passportHandle", at: 8), stingers: [HapticStinger(id: 1, clip: "step-1", atBeat: 7.5)])
        #expect(score.touches(early, from: 4).filter { $0.voice == .stinger }.map(\.beat).allSatisfy { $0 < 8 })
        #expect(score.touches(early, from: 4).contains { $0.voice == .stinger })
        // Out of it: the figure into the next scene is felt.
        let out = HapticArrangement(outgoing: span("passportHandle"), current: span("passportPrint", at: 8), stingers: [HapticStinger(id: 2, clip: "step-2", atBeat: 8)])
        #expect(score.touches(out, from: 4).filter { $0.voice == .stinger }.count == 4)
    }

    @Test func theOutgoingSceneIsFeltUntilTheNewOnesBeat() {
        // promise (bass) goes out, inside (bass and rhythm) comes in at beat 10.
        let arrangement = HapticArrangement(outgoing: span("promise"), current: span("inside", at: 10))
        let notes = score.touches(arrangement, from: 6)
        // Before it, promise's bass and the guitar's strums (no cross-stick there).
        #expect(notes.filter { $0.beat < 10 }.allSatisfy { note in note.voice == .bass || score.strums.contains { abs($0.beat - note.beat) < 1e-9 } })
        #expect(notes.contains { $0.beat < 10 })
        #expect(notes.contains { $0.beat >= 10 && $0.voice == .rhythm })
        // One pattern covers the pattern length from where it starts.
        #expect(abs(seconds(notes.last!, from: 10) - FixedChoices.introHapticsPatternLength) < 1)
    }

    @Test func aTouchAlreadyHandedOverIsNotCrowded() {
        let first = life("inside").first { $0.beat >= 3 }!
        // The pattern before played a touch 30 ms before this one: this one is dropped.
        let crowded = score.touches(HapticArrangement(current: span("inside")), from: first.beat, history: [(first.beat - 0.03 / score.secondsPerBeat, 0)])
        #expect(crowded.first!.beat > first.beat)
        // A pluck still sounding counts for its whole length.
        let sounding = score.touches(HapticArrangement(current: span("inside")), from: first.beat, history: [(first.beat - 0.1 / score.secondsPerBeat, 0.12)])
        #expect(sounding.first!.beat > first.beat)
        let clear = score.touches(HapticArrangement(current: span("inside")), from: first.beat, history: [(first.beat - 0.2 / score.secondsPerBeat, 0.12)])
        #expect(clear.first!.beat == first.beat)
    }

    @Test func atAClashTheHigherVoiceStays() {
        func note(_ beat: Double, _ voice: HapticNote.Voice, duration: Double = 0) -> HapticNote {
            HapticNote(beat: beat, voice: voice, intensity: 0.3, sharpness: 0.5, duration: duration)
        }
        let step = 0.01 / score.secondsPerBeat
        #expect(score.merge([note(1, .rhythm), note(1 + step, .bass)]).map(\.voice) == [.bass])
        #expect(score.merge([note(1, .bass), note(1 + step, .rhythm)]).map(\.voice) == [.bass])
        #expect(score.merge([note(1, .bass, duration: 0.12), note(1 + 8 * step, .stinger)]).map(\.voice) == [.stinger])
        #expect(score.merge([note(1, .rhythm), note(1 + step, .stinger), note(1 + 2 * step, .bass)]).map(\.voice) == [.stinger])
        // 60 ms apart is two touches.
        #expect(score.merge([note(1, .rhythm), note(1 + 0.06 / score.secondsPerBeat, .rhythm)]).count == 2)
    }

    @Test func theEndingIsOnePluckOnTheChord() {
        let note = score.ending(clipBeat: 12.5)
        #expect(note.beat == 13.5)
        #expect(note.voice == .ending)
        #expect(note.duration == 0.20 && note.intensity == 1.0 && note.sharpness == 0.10)
        // A warm close: no tap on it.
        #expect(!note.struck)
        #expect(note.intensity <= FixedChoices.introHapticsPeakIntensity)
    }

    @Test func dutyIsTheWorstWindow() {
        func pluck(_ second: Double) -> HapticNote {
            HapticNote(beat: second / score.secondsPerBeat, voice: .bass, intensity: 0.3, sharpness: 0.1, duration: 0.1)
        }
        #expect(abs(score.duty(of: (0..<10).map { pluck(Double($0)) }) - 0.05) < 1e-9)
        #expect(score.duty(of: []) == 0)
        // A buzz would fail the limit.
        #expect(score.duty(of: (0..<100).map { pluck(Double($0) * 0.12) }) > FixedChoices.introHapticsMaxDuty)
    }

    @Test func aLateStartDropsWhatHasPassed() {
        let pattern = HapticPattern(touches: [.init(time: 0, intensity: 0.3, sharpness: 0.1), .init(time: 0.5, intensity: 0.3, sharpness: 0.1)])
        #expect(pattern.dropping(before: 0) == pattern)
        let late = pattern.dropping(before: 0.1)
        #expect(late.touches.count == 1)
        #expect(abs(late.touches[0].time - 0.4) < 1e-9)
    }

    // MARK: AHAP

    /// A struck pluck is a tap and its tail at the same moment; the tail is the weaker.
    @Test func aStruckPluckIsATapAndATail() throws {
        let touch = HapticPattern.Touch(time: 1, intensity: 0.9, sharpness: 0.4, duration: 0.06, decay: 0.06, struck: true)
        let events = try #require(HapticPattern(touches: [touch]).ahap["Pattern"] as? [[String: Any]]).compactMap { $0["Event"] as? [String: Any] }
        #expect(events.map { $0["EventType"] as? String } == ["HapticTransient", "HapticContinuous"])
        #expect(events.allSatisfy { $0["Time"] as? Double == 1 })
        func intensity(_ event: [String: Any]) -> Double? {
            (event["EventParameters"] as? [[String: Any]])?.first { $0["ParameterID"] as? String == "HapticIntensity" }?["ParameterValue"] as? Double
        }
        #expect(intensity(events[0]) == 0.9)
        #expect(abs(intensity(events[1])! - 0.9 * FixedChoices.introHapticsBassTailLevel) < 1e-4)
    }

    #if canImport(CoreHaptics)
    @Test func coreHapticsTakesEveryPattern() throws {
        for scene in scenes {
            let notes = life(scene)
            guard !notes.isEmpty else { continue }
            let pattern = HapticPattern(notes, startBeat: 0, secondsPerBeat: score.secondsPerBeat)
            let made = try pattern.coreHapticsPattern()
            #expect(made.duration > FixedChoices.introHapticsPatternLength - 10 && made.duration < FixedChoices.introHapticsPatternLength + 0.3, "\(scene): \(made.duration)")
        }
        for clip in score.stingers.keys {
            _ = try HapticPattern(score.stinger(HapticStinger(id: 1, clip: clip, atBeat: 0)), startBeat: 0, secondsPerBeat: score.secondsPerBeat).coreHapticsPattern()
        }
        _ = try HapticPattern([score.ending(clipBeat: 0)], startBeat: 1, secondsPerBeat: score.secondsPerBeat).coreHapticsPattern()
    }
    #endif

    /// The lives a scene can have from the loop's beat 0 (bass and the guitar's strums; bass and
    /// the cross-stick), each
    /// figure and the ending, as AHAP files in Fixtures/haptics: real AHAP, so a change of the
    /// score or of the feel shows as a diff.
    /// `PLAIN_REWRITE_HAPTIC_GOLDENS=1 swift test --filter HapticScoreTests` rewrites them.
    @Test func goldenFilesMatch() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/haptics")
        var patterns: [String: HapticPattern] = [:]
        for scene in scenes {
            let notes = life(scene)
            guard !notes.isEmpty else { continue }
            let name = score.scenes[scene]!.rhythm ? "scene-bass-rhythm" : score.scenes[scene]!.strums ? "scene-bass-strums" : "scene-bass"
            let pattern = HapticPattern(notes, startBeat: 0, secondsPerBeat: score.secondsPerBeat)
            // Scenes with the same stems feel the same.
            if let same = patterns[name] { #expect(same == pattern, "\(scene)") }
            patterns[name] = pattern
        }
        for clip in score.stingers.keys {
            patterns[clip] = HapticPattern(score.stinger(HapticStinger(id: 1, clip: clip, atBeat: 0)), startBeat: 0, secondsPerBeat: score.secondsPerBeat)
        }
        patterns["ending"] = HapticPattern([score.ending(clipBeat: 0)], startBeat: score.endingChordBeats, secondsPerBeat: score.secondsPerBeat)
        let rewrite = ProcessInfo.processInfo.environment["PLAIN_REWRITE_HAPTIC_GOLDENS"] == "1"
        if rewrite { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for (name, pattern) in patterns {
            let file = folder.appending(path: "\(name).ahap")
            let made = try pattern.ahapJSON()
            if rewrite {
                try made.write(to: file)
                continue
            }
            let golden = try Data(contentsOf: file)
            #expect(String(decoding: made, as: UTF8.self) == String(decoding: golden, as: UTF8.self), "\(name).ahap differs: rewrite the goldens if the change is meant")
        }
        if !rewrite {
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path()).filter { $0.hasSuffix(".ahap") }
            #expect(Set(files) == Set(patterns.keys.map { "\($0).ahap" }))
        }
    }
}
