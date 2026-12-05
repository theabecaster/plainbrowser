import BrowserCore
#if canImport(CoreHaptics)
import CoreHaptics
#endif
import Foundation

/// One touch of the haptic music (docs/research/intro-haptics.md §2.1).
struct HapticNote: Sendable, Equatable {
    /// Which part of the music it is. At a clash the lower one wins: a slide change's figure,
    /// then the bass, then the rhythm.
    enum Voice: Int, Sendable, Comparable {
        case stinger, ending, bass, rhythm
        static func < (a: Voice, b: Voice) -> Bool { a.rawValue < b.rawValue }
    }

    /// In a loop: the position in it. In a life: beats from the transport's start.
    var beat: Double
    var voice: Voice
    var intensity: Double
    var sharpness: Double
    /// Seconds. 0: a transient (a tap).
    var duration = 0.0
    /// Core Haptics' decay time for a pluck.
    var decay = 0.0
    /// The bass note nearest its bar's first beat: the one kept when a held scene thins.
    var anchorsBar = false

    /// How long the motor is on for it.
    var length: Double { duration > 0 ? duration : FixedChoices.introHapticsTransientLength }
}

/// A scene on the music's clock: where it begins to sound, and where its age counts from (a
/// scene's start, or the glyph turned on).
struct HapticSpan: Sendable, Equatable {
    var scene: String
    var startBeat: Double
    var ageOrigin: Double
}

/// A slide change's figure, scheduled by the soundtrack.
struct HapticStinger: Sendable, Equatable {
    var id: Int
    var clip: String
    var atBeat: Double
}

/// What is felt from a beat on: the scene going out (until the new one's beat), the scene now,
/// and the figures on top.
struct HapticArrangement: Sendable, Equatable {
    var outgoing: HapticSpan?
    var current: HapticSpan?
    var stingers: [HapticStinger] = []
}

/// The soundtrack's notes as touches: the bass as plucks, the cross-stick as taps, each slide
/// change's figure as four rising taps, the ending as one pluck. Pure: notes in, touches out.
/// The musical values (tempo, loop, notes, each scene's stems) come from score.json; what Plain
/// decides about the feel is in `FixedChoices` (`introHaptics…`).
struct HapticScore: Sendable {
    struct Voices: Sendable, Equatable {
        var bass: Bool
        var rhythm: Bool
    }

    var bpm: Double
    var loopBeats: Int
    var beatsPerBar: Int
    /// One pass of the loop, each sorted by beat.
    var bass: [HapticNote]
    var rhythm: [HapticNote]
    /// Scene name to the voices felt in it.
    var scenes: [String: Voices]
    /// A figure's clip to its notes' onsets, in beats from the clip's start.
    var stingers: [String: [Double]]
    /// Beats from the ending clip's start to its chord.
    var endingChordBeats: Double

    var secondsPerBeat: Double { 60 / bpm }

    // MARK: Reading score.json

    private struct File: Decodable {
        struct Note: Decodable {
            var onsetBeats: Double
            var lengthBeats: Double
            var pitch: Int
            var velocity: Int
            var instrument: String
            var drum: String?
        }
        struct Stem: Decodable {
            var name: String
            var notes: [Note]
        }
        struct Clip: Decodable {
            var name: String
            var accentBeats: Double?
            var notes: [Note]
        }
        var bpm: Double
        var loopBeats: Int
        var chords: [String]?
        var stems: [Stem]
        var scenes: [String: [Double]]
        var stingers: [String]
        var oneShots: [Clip]
    }

    static func load(from directory: URL) throws -> HapticScore {
        try HapticScore(json: Data(contentsOf: directory.appending(path: "score.json")))
    }

    init(json: Data) throws {
        let file = try JSONDecoder().decode(File.self, from: json)
        guard file.bpm > 0, file.loopBeats > 0 else { throw CocoaError(.fileReadCorruptFile) }
        bpm = file.bpm
        loopBeats = file.loopBeats
        // One chord a bar.
        let bars = file.chords?.count ?? 0
        beatsPerBar = bars > 0 && file.loopBeats % bars == 0 ? file.loopBeats / bars : 4
        let loop = Double(file.loopBeats)
        func inLoop(_ beat: Double) -> Double { min(max(beat, 0), loop.nextDown) }

        let bassIndex = file.stems.firstIndex { $0.name == "bass" }
        let brushesIndex = file.stems.firstIndex { $0.name == "brushes" }
        var bass = (bassIndex.map { file.stems[$0].notes } ?? []).map { note in
            let c = FixedChoices.self
            let contour = min(1, max(0, Double(note.pitch - c.introHapticsBassSharpness.lowPitch) / Double(c.introHapticsBassSharpness.octave)))
            return HapticNote(
                beat: inLoop(note.onsetBeats), voice: .bass,
                intensity: min(c.introHapticsLoopIntensityCap, c.introHapticsBassIntensity.base + c.introHapticsBassIntensity.span * Double(note.velocity) / 127),
                sharpness: c.introHapticsBassSharpness.low + (c.introHapticsBassSharpness.high - c.introHapticsBassSharpness.low) * contour,
                duration: note.lengthBeats >= 1 ? c.introHapticsBassDuration : c.introHapticsBassPickupDuration,
                decay: c.introHapticsBassDecay
            )
        }.sorted { $0.beat < $1.beat }
        // The note nearest each bar's first beat, across the loop's seam too.
        for bar in 0..<max(1, file.loopBeats / beatsPerBar) {
            let downbeat = Double(bar * beatsPerBar)
            func distance(_ beat: Double) -> Double { min(abs(beat - downbeat), loop - abs(beat - downbeat)) }
            if let index = bass.indices.min(by: { distance(bass[$0].beat) < distance(bass[$1].beat) }), distance(bass[index].beat) < 1 {
                bass[index].anchorsBar = true
            }
        }
        self.bass = bass
        rhythm = (brushesIndex.map { file.stems[$0].notes } ?? [])
            .filter { $0.drum == FixedChoices.introHapticsRhythmDrum }
            .map { note in
                HapticNote(
                    beat: inLoop(note.onsetBeats), voice: .rhythm,
                    intensity: min(FixedChoices.introHapticsLoopIntensityCap,
                                   FixedChoices.introHapticsRhythmIntensity.base + FixedChoices.introHapticsRhythmIntensity.span * Double(note.velocity) / 127),
                    sharpness: FixedChoices.introHapticsRhythmSharpness
                )
            }
            .sorted { $0.beat < $1.beat }
        scenes = file.scenes.mapValues { gains in
            Voices(
                bass: bassIndex.map { $0 < gains.count && gains[$0] > 0 } ?? false,
                rhythm: brushesIndex.map { $0 < gains.count && gains[$0] > 0 } ?? false
            )
        }
        // A figure's tune: its first few lead notes, in order.
        var stingers: [String: [Double]] = [:]
        for name in file.stingers {
            guard let clip = file.oneShots.first(where: { $0.name == name }) else { continue }
            let lead = clip.notes.first?.instrument
            let onsets = clip.notes.filter { $0.instrument == lead }.map(\.onsetBeats).sorted()
            stingers[name] = Array(onsets.prefix(FixedChoices.introHapticsStingerNotes))
        }
        self.stingers = stingers
        endingChordBeats = file.oneShots.first { $0.name == SoundtrackScore.endingClip }?.accentBeats ?? 1
    }

    // MARK: A scene's felt life

    /// The scene's touches from `from` (inclusive) to `until`, with beats counted from the
    /// transport's start. Each touch is chosen by the scene's age at its own onset: the full
    /// companion for `introHapticsFullTime`, one pluck a bar for `introHapticsThinTime`, then
    /// nothing. So a scene entered anywhere in the loop thins and stops at exact times.
    func life(_ span: HapticSpan, from: Double, until: Double = .infinity) -> [HapticNote] {
        guard let voices = scenes[span.scene], !FixedChoices.introHapticsQuietScenes.contains(span.scene),
              voices.bass || voices.rhythm else { return [] }
        let full = FixedChoices.introHapticsFullTime
        let felt = full + FixedChoices.introHapticsThinTime
        let first = max(from, span.startBeat, span.ageOrigin)
        let last = min(until, span.ageOrigin + felt / secondsPerBeat)
        guard first < last else { return [] }
        let loop = Double(loopBeats)
        var notes: [HapticNote] = []
        var pass = (first / loop).rounded(.down)
        while pass * loop < last {
            for source in [voices.bass ? bass : [], voices.rhythm ? rhythm : []] {
                for var note in source {
                    note.beat += pass * loop
                    guard note.beat >= first, note.beat < last else { continue }
                    let age = (note.beat - span.ageOrigin) * secondsPerBeat
                    guard age < full || (note.voice == .bass && note.anchorsBar) else { continue }
                    notes.append(note)
                }
            }
            pass += 1
        }
        return notes
    }

    /// A figure's taps: rising in sharpness, on its notes' onsets.
    func stinger(_ stinger: HapticStinger) -> [HapticNote] {
        (stingers[stinger.clip] ?? []).enumerated().map { index, onset in
            HapticNote(
                beat: stinger.atBeat + onset, voice: .stinger, intensity: FixedChoices.introHapticsStingerIntensity,
                sharpness: FixedChoices.introHapticsStingerSharpness.first + FixedChoices.introHapticsStingerSharpness.step * Double(index)
            )
        }
    }

    /// The ending's one pluck, on the chord of a clip that starts at `clipBeat`.
    func ending(clipBeat: Double) -> HapticNote {
        let c = FixedChoices.introHapticsEnding
        return HapticNote(beat: clipBeat + endingChordBeats, voice: .ending, intensity: c.intensity, sharpness: c.sharpness, duration: c.duration, decay: c.decay)
    }

    /// Everything felt from `from` on: the outgoing scene until the new one's beat, the new
    /// scene's life, the figures; merged so no two touches are closer than the rule allows.
    /// - Parameter carry: the last touch already handed to the engine before `from` (its beat
    ///   and how long it sounds), so the rule also holds across a swap of patterns.
    func touches(_ arrangement: HapticArrangement, from: Double, carry: (beat: Double, length: Double)? = nil) -> [HapticNote] {
        var notes: [HapticNote] = []
        if let current = arrangement.current {
            if let outgoing = arrangement.outgoing { notes += life(outgoing, from: from, until: current.startBeat) }
            notes += life(current, from: from)
        }
        for stinger in arrangement.stingers { notes += self.stinger(stinger).filter { $0.beat >= from } }
        return merge(notes, carry: carry)
    }

    /// Sorts the touches and drops any that would start under `introHapticsMinimumGap` after the
    /// one before it, or while that one still sounds. At a clash the higher voice stays.
    func merge(_ notes: [HapticNote], carry: (beat: Double, length: Double)? = nil) -> [HapticNote] {
        let sorted = notes.sorted { ($0.beat, $0.voice) < ($1.beat, $1.voice) }
        let gap = FixedChoices.introHapticsMinimumGap
        func clear(of beat: Double, _ length: Double, _ next: Double) -> Bool {
            // A hair of slack, so beats that are exactly a gap apart in seconds pass.
            (next - beat) * secondsPerBeat >= max(gap, length) - 1e-9
        }
        var kept: [HapticNote] = []
        for note in sorted {
            if let carry, !clear(of: carry.beat, carry.length, note.beat) { continue }
            guard let last = kept.last else {
                kept.append(note)
                continue
            }
            if clear(of: last.beat, last.duration, note.beat) {
                kept.append(note)
            } else if note.voice < last.voice {
                // The higher voice takes the place, if it is clear of the touch before that.
                let before = kept.dropLast().last
                if before.map({ clear(of: $0.beat, $0.duration, note.beat) }) ?? true { kept[kept.count - 1] = note }
            }
        }
        return kept
    }

    /// The largest share of any `window` seconds the motor is on for these touches.
    func duty(of notes: [HapticNote], window: Double = 20) -> Double {
        let intervals = notes.map { (start: $0.beat * secondsPerBeat, end: $0.beat * secondsPerBeat + $0.length) }.sorted { $0.start < $1.start }
        var worst = 0.0
        // The worst window starts at some touch's start.
        for (index, first) in intervals.enumerated() {
            var on = 0.0, covered = first.start
            for interval in intervals[index...] where interval.start < first.start + window {
                let start = max(interval.start, covered), end = min(interval.end, first.start + window)
                if end > start { on += end - start; covered = end }
            }
            worst = max(worst, on / window)
        }
        return worst
    }
}

/// A pattern for the haptic engine: touches with times in seconds from the pattern's start.
/// Its dictionary and JSON are AHAP (Apple Haptic and Audio Pattern), so a golden file opens in
/// any AHAP previewer.
struct HapticPattern: Sendable, Equatable {
    struct Touch: Sendable, Equatable {
        var time: Double
        var intensity: Double
        var sharpness: Double
        var duration = 0.0
        var decay = 0.0
    }

    var touches: [Touch]

    init(touches: [Touch]) { self.touches = touches }

    /// - Parameter startBeat: the beat the pattern's time 0 is.
    init(_ notes: [HapticNote], startBeat: Double, secondsPerBeat: Double) {
        touches = notes.map {
            Touch(time: max(0, ($0.beat - startBeat) * secondsPerBeat), intensity: $0.intensity, sharpness: $0.sharpness, duration: $0.duration, decay: $0.decay)
        }
    }

    /// The touches at or after `seconds`, with time 0 moved there (a late start drops what has
    /// passed; it never plays it late).
    func dropping(before seconds: Double) -> HapticPattern {
        guard seconds > 0 else { return self }
        return HapticPattern(touches: touches.filter { $0.time >= seconds }.map { var touch = $0; touch.time -= seconds; return touch })
    }

    /// The AHAP dictionary (`CHHapticPattern(dictionary:)` takes it as is).
    var ahap: [String: Any] {
        func parameter(_ id: String, _ value: Double) -> [String: Any] { ["ParameterID": id, "ParameterValue": Self.rounded(value)] }
        let events: [[String: Any]] = touches.map { touch in
            var event: [String: Any] = ["Time": Self.rounded(touch.time), "EventType": touch.duration > 0 ? "HapticContinuous" : "HapticTransient"]
            var parameters = [parameter("HapticIntensity", touch.intensity), parameter("HapticSharpness", touch.sharpness)]
            if touch.duration > 0 {
                event["EventDuration"] = Self.rounded(touch.duration)
                // A pluck: full at once, then dying away; never held.
                parameters += [parameter("AttackTime", 0), parameter("DecayTime", touch.decay), parameter("Sustained", 0)]
            }
            event["EventParameters"] = parameters
            return ["Event": event]
        }
        return ["Version": 1.0, "Pattern": events]
    }

    func ahapJSON() throws -> Data {
        try JSONSerialization.data(withJSONObject: ahap, options: [.prettyPrinted, .sortedKeys])
    }

    /// Four decimals: 0.1 ms and 0.0001 of a level, so the golden files do not churn on the
    /// last bits of a double.
    private static func rounded(_ value: Double) -> Double { (value * 10000).rounded() / 10000 }
}

#if canImport(CoreHaptics)
extension HapticPattern {
    /// The pattern as Core Haptics takes it. Needs no engine, so `swift test` checks every
    /// pattern the generator makes.
    func coreHapticsPattern() throws -> CHHapticPattern {
        try CHHapticPattern(dictionary: Self.keyed(ahap))
    }

    /// The AHAP dictionary with Core Haptics' own key type, at every depth.
    private static func keyed(_ dictionary: [String: Any]) -> [CHHapticPattern.Key: Any] {
        var result: [CHHapticPattern.Key: Any] = [:]
        for (name, value) in dictionary {
            let key = CHHapticPattern.Key(rawValue: name)
            if let list = value as? [[String: Any]] {
                result[key] = list.map { keyed($0) }
            } else if let nested = value as? [String: Any] {
                result[key] = keyed(nested)
            } else {
                result[key] = value
            }
        }
        return result
    }
}
#endif
