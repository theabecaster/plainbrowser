// soundtrack.swift: composes, renders and checks Plain's intro soundtrack.
// See docs/research/intro-sound.md. Run through the wrappers:
//
//   scripts/make-soundtrack.sh --soundfont /path/to/MuseScore_General.sf3 [--audition DIR]
//   scripts/check-soundtrack.sh
//
// render: writes MIDI from the score below (seeded, so the same every run), renders each stem
//   and one-shot with FluidSynth, polishes with Apple's EQ and reverb offline, cuts the loop on
//   exact samples, sets levels from measured loudness, encodes AAC into the Soundtrack module's
//   resources and writes score.json (the manifest the engine reads, and every note for other
//   consumers such as haptics). Then it runs the check.
// check: decodes the shipped files and fails on a wrong length, clipping, a click at a loop
//   seam, a scene outside the loudness window, a true peak over the limit or a size over budget.
//   It needs no soundfont.
//
// FluidSynth and the soundfont are render tools only. Neither ships; the soundfont is never
// committed. Temporary MIDI and WAV files live in a temp folder that is removed at the end.

import AVFAudio
import Foundation

// MARK: - The grid

let sampleRate = 48_000.0
let bpm = 96.0
/// 30 000 samples and 625 ms: every bar line is a whole sample, millisecond and FluidSynth block.
let beatFrames = Int(sampleRate * 60 / bpm)
let beatsPerBar = 4
let loopBars = 8
let loopBeats = loopBars * beatsPerBar
let loopFrames = loopBeats * beatFrames
let eighthFrames = beatFrames / 2
/// Each stem file holds this much of the loop's end before the loop and of its start after it,
/// so the AAC frames at both ends of the loop decode with their real neighbors.
let rollFrames = Int(sampleRate / 2)
let ppq = 480
let framesPerTick = Double(beatFrames) / Double(ppq)

let stemNames = ["guitar", "bass", "brushes", "rhodes", "vibes"]

// MARK: - Levels and budgets (docs/research/intro-sound.md §4)

let fullBandLUFS = -19.0
let sceneWindow = -22.0 ... -18.0
/// Sparse scenes are raised to at least this.
let sceneFloorLUFS = -21.0
let truePeakLimitDB = -1.0
let sizeBudgetBytes = 2_000_000
/// Each stem alone, before the whole mix is scaled so the full band lands on `fullBandLUFS`.
let stemBalanceLUFS: [String: Double] = ["guitar": -23.5, "bass": -25.5, "brushes": -31.0, "rhodes": -30.5, "vibes": -26.5]
let lowPresence = 0.45
/// One-shots, by their loudest 400 ms.
let oneShotMomentaryLUFS: [String: Double] = ["step-1": -24, "step-2": -24, "step-3": -24, "ending": -19.5, "stamp": -25]
let stemBitrates: [String: Int] = ["guitar": 128_000, "bass": 96_000, "brushes": 112_000, "rhodes": 96_000, "vibes": 96_000]
let monoStems: Set<String> = ["bass"]
let oneShotBitrate = 112_000

/// Which stems a scene plays: 1 in, `lowPresence` low, absent out. Order: the intro's steps, the
/// Messages cues, then the update intros' ladder.
let scenePresence: [(String, [String: Double])] = [
    ("splash", ["guitar": 1]),
    ("promise", ["guitar": 1, "bass": 1]),
    ("inside", ["guitar": 1, "bass": 1, "brushes": 1]),
    ("icon", ["guitar": 1, "bass": 1, "brushes": 1, "rhodes": 1]),
    ("blocking", ["guitar": 1, "bass": 1, "brushes": 1, "vibes": 1]),
    ("browseForMe", ["guitar": 1, "bass": 1, "brushes": 1, "rhodes": 1, "vibes": 1]),
    ("messages", ["guitar": 1, "bass": 1, "brushes": 1, "rhodes": 1, "vibes": lowPresence]),
    ("passportHandle", ["guitar": 1, "bass": 1, "rhodes": lowPresence]),
    ("passportPrint", ["guitar": 1, "bass": 1, "brushes": 1, "rhodes": 1, "vibes": 1]),
    ("defaultBrowser", ["guitar": 1, "bass": 1, "brushes": 1, "rhodes": 1, "vibes": 1]),
    ("update-1", ["guitar": 1, "bass": 1]),
    ("update-2", ["guitar": 1, "bass": 1, "brushes": 1]),
    ("update-3", ["guitar": 1, "bass": 1, "brushes": 1, "rhodes": 1]),
    ("update-4", ["guitar": 1, "bass": 1, "brushes": 1, "rhodes": 1, "vibes": lowPresence]),
    ("update-5", ["guitar": 1, "bass": 1, "brushes": 1, "rhodes": 1, "vibes": 1]),
]
let fullScene = "browseForMe"

// MARK: - Small tools

/// The render's temp folder (MIDI and WAV): removed on every exit, a failure included.
nonisolated(unsafe) var tempFolder: URL?

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("soundtrack: \(message)\n".utf8))
    if let tempFolder { try? FileManager.default.removeItem(at: tempFolder) }
    exit(1)
}

@discardableResult
func run(_ tool: String, _ arguments: [String], quiet: Bool = true) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    if quiet {
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
    }
    do { try process.run() } catch { fail("cannot run \(tool): \(error)") }
    process.waitUntilExit()
    return process.terminationStatus
}

/// SplitMix64: the same numbers on every machine and every run.
struct Seeded {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// -1 ... 1, bell shaped (the mean of three).
    mutating func soft() -> Double {
        var sum = 0.0
        for _ in 0 ..< 3 { sum += Double(next() >> 11) / Double(1 << 53) }
        return sum / 3 * 2 - 1
    }
}

func db(_ linear: Double) -> Double { linear > 0 ? 20 * log10(linear) : -200 }
func gain(_ decibels: Double) -> Double { pow(10, decibels / 20) }
func fmt(_ value: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", value) }

// MARK: - Audio in memory

/// Stereo audio, one array per channel.
struct Audio {
    var left: [Float]
    var right: [Float]
    var count: Int { left.count }

    init(left: [Float], right: [Float]) { self.left = left; self.right = right }
    init(silence frames: Int) { left = .init(repeating: 0, count: frames); right = left }

    func slice(_ range: Range<Int>) -> Audio { Audio(left: Array(left[range]), right: Array(right[range])) }

    func scaled(_ factor: Double) -> Audio {
        let f = Float(factor)
        return Audio(left: left.map { $0 * f }, right: right.map { $0 * f })
    }

    /// Adds `other` times `factor`, starting at `offset` (clipped to this audio's length).
    mutating func add(_ other: Audio, at offset: Int = 0, factor: Double = 1) {
        let f = Float(factor)
        let start = max(0, -offset)
        let end = min(other.count, count - offset)
        guard start < end else { return }
        for i in start ..< end {
            left[offset + i] += other.left[i] * f
            right[offset + i] += other.right[i] * f
        }
    }

    var samplePeak: Double {
        var peak: Float = 0
        for i in 0 ..< count { peak = max(peak, abs(left[i]), abs(right[i])) }
        return Double(peak)
    }
}

let floatFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!

func buffer(_ audio: Audio) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: AVAudioFrameCount(audio.count))!
    buffer.frameLength = AVAudioFrameCount(audio.count)
    audio.left.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: audio.count) }
    audio.right.withUnsafeBufferPointer { buffer.floatChannelData![1].update(from: $0.baseAddress!, count: audio.count) }
    return buffer
}

/// Reads any file AVAudioFile can (WAV, M4A) as stereo float at its own rate. A mono file is
/// copied to both channels, as the engine's mixer plays it.
func readAudio(_ url: URL) -> Audio {
    guard let file = try? AVAudioFile(forReading: url) else { fail("cannot read \(url.lastPathComponent)") }
    let format = file.processingFormat
    guard format.sampleRate == sampleRate else { fail("\(url.lastPathComponent) is not 48 kHz") }
    let frames = AVAudioFrameCount(file.length)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frames, 1)) else { fail("no buffer") }
    do { try file.read(into: buffer) } catch { fail("cannot decode \(url.lastPathComponent): \(error)") }
    let count = Int(buffer.frameLength)
    let left = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count))
    let right = format.channelCount > 1 ? Array(UnsafeBufferPointer(start: buffer.floatChannelData![1], count: count)) : left
    return Audio(left: left, right: right)
}

func writeWAV(_ audio: Audio, to url: URL, mono: Bool = false) {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: mono ? 1 : 2,
        AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
    ]
    try? FileManager.default.removeItem(at: url)
    do {
        if mono {
            let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.count))!
            buffer.frameLength = AVAudioFrameCount(audio.count)
            for i in 0 ..< audio.count { buffer.floatChannelData![0][i] = (audio.left[i] + audio.right[i]) / 2 }
            try file.write(from: buffer)
        } else {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer(audio))
        }
    } catch { fail("cannot write \(url.lastPathComponent): \(error)") }
}

func encodeAAC(_ wav: URL, to m4a: URL, bitrate: Int) {
    try? FileManager.default.removeItem(at: m4a)
    let status = run("/usr/bin/afconvert", ["-f", "m4af", "-d", "aac", "-b", "\(bitrate)", "-q", "127", "-s", "0", wav.path, m4a.path])
    guard status == 0 else { fail("afconvert failed for \(m4a.lastPathComponent)") }
}

// MARK: - Measuring (ITU-R BS.1770-4)

struct Biquad {
    var b0, b1, b2, a1, a2: Double
    func apply(_ input: [Float]) -> [Double] {
        var out = [Double](repeating: 0, count: input.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0 ..< input.count {
            let x = Double(input[i])
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            out[i] = y
        }
        return out
    }
    func apply(_ input: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: input.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0 ..< input.count {
            let x = input[i]
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            out[i] = y
        }
        return out
    }
}

/// The K-weighting filter at 48 kHz (the standard's own coefficients).
let kShelf = Biquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285, a1: -1.69065929318241, a2: 0.73248077421585)
let kHighPass = Biquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)

/// The loudness of every 400 ms block, 100 ms apart.
func blockLoudness(_ audio: Audio) -> [Double] {
    let l = kHighPass.apply(kShelf.apply(audio.left))
    let r = kHighPass.apply(kShelf.apply(audio.right))
    let block = Int(sampleRate * 0.4), step = Int(sampleRate * 0.1)
    guard audio.count >= block else { return [] }
    var prefix = [Double](repeating: 0, count: audio.count + 1)
    for i in 0 ..< audio.count { prefix[i + 1] = prefix[i] + l[i] * l[i] + r[i] * r[i] }
    var out: [Double] = []
    var start = 0
    while start + block <= audio.count {
        let power = (prefix[start + block] - prefix[start]) / Double(block)
        out.append(power > 0 ? -0.691 + 10 * log10(power) : -200)
        start += step
    }
    return out
}

/// Integrated loudness, with the standard's two gates.
func integratedLUFS(_ audio: Audio) -> Double {
    let blocks = blockLoudness(audio).filter { $0 > -70 }
    guard !blocks.isEmpty else { return -200 }
    func mean(_ list: [Double]) -> Double { 10 * log10(list.map { pow(10, $0 / 10) }.reduce(0, +) / Double(list.count)) }
    let gate = mean(blocks) - 10
    let kept = blocks.filter { $0 > gate }
    return kept.isEmpty ? -200 : mean(kept)
}

func momentaryMaxLUFS(_ audio: Audio) -> Double { blockLoudness(audio).max() ?? -200 }

/// The 4x interpolation filter of BS.1770-4 Annex 2's method: 12 taps per phase, windowed sinc.
let peakPhases = 4, peakTaps = 12
let peakKernel: [[Float]] = (0 ..< peakPhases).map { p in
    (0 ..< peakTaps).map { t in
        let x = Double(t - peakTaps / 2) + 1 - Double(p) / Double(peakPhases)
        let sinc = x == 0 ? 1 : sin(.pi * x) / (.pi * x)
        let window = abs(x) < Double(peakTaps / 2) ? 0.5 + 0.5 * cos(.pi * x / Double(peakTaps / 2)) : 0
        return Float(sinc * window)
    }
}

/// One channel at four times the rate. The ends are padded with the channel's other end when
/// `wrap` (a loop: its seam is measured as it plays) and with silence otherwise, so no sample
/// near an edge is left out.
func oversampled(_ channel: [Float], wrap: Bool) -> [Float] {
    let n = channel.count, pad = peakTaps
    guard n > 0 else { return [] }
    var padded = [Float](repeating: 0, count: n + 2 * pad)
    for i in 0 ..< n { padded[pad + i] = channel[i] }
    if wrap { for i in 0 ..< pad { padded[i] = channel[(n - pad + i) % n]; padded[pad + n + i] = channel[i % n] } }
    var out = [Float](repeating: 0, count: n * peakPhases)
    padded.withUnsafeBufferPointer { source in
        for i in 0 ..< n {
            // Output sample i, phase p sits between input i and i + 1.
            let base = i + pad - peakTaps / 2 + 1
            for p in 0 ..< peakPhases {
                var sum: Float = 0
                for t in 0 ..< peakTaps { sum += source[base + t] * peakKernel[p][t] }
                out[i * peakPhases + p] = sum
            }
        }
    }
    return out
}

/// True peak in dBTP: the largest value of the signal at four times the sample rate, and never
/// less than the largest sample.
func truePeakDB(_ audio: Audio, wrap: Bool = false) -> Double {
    var peak = Float(audio.samplePeak)
    // Not a loop: silence on both sides, so the filter's ring before the first sample and after
    // the last is measured too.
    let silence = [Float](repeating: 0, count: wrap ? 0 : peakTaps)
    for channel in [audio.left, audio.right] {
        for value in oversampled(silence + channel + silence, wrap: wrap) { peak = max(peak, abs(value)) }
    }
    return db(Double(peak))
}

/// A loop's seam, as it plays: the loop's last sample followed by its first. A click is a burst
/// of high-frequency energy there that the music around it does not have. The measure is the
/// energy of the second difference (a high-pass) in a 2.7 ms window. Returns the seam's window
/// over the loop's own 99.9th percentile window: under 1, the seam holds nothing the music does
/// not hold in its own attacks. The reference is only ever the loop itself.
func seamRatio(_ loop: Audio) -> Double {
    let window = 128, hop = 32
    var worst = 0.0
    for channel in [loop.left, loop.right] {
        let n = channel.count
        guard n > 4 * window else { continue }
        func energy(_ at: Int) -> Double {
            // `at` may run past the end: the loop wraps, as it plays.
            var sum = 0.0
            for i in 0 ..< window {
                let a = Double(channel[(at + i) % n]), b = Double(channel[(at + i + 1) % n]), c = Double(channel[(at + i + 2) % n])
                sum += (c - 2 * b + a) * (c - 2 * b + a)
            }
            return sum
        }
        var all: [Double] = []
        all.reserveCapacity(n / hop)
        var at = 0
        // Windows that do not touch the seam.
        while at + window + 2 < n { all.append(energy(at)); at += hop }
        all.sort()
        let normal = all[Int(Double(all.count) * 0.999)]
        // The windows that hold the seam, at every hop.
        var seam = 0.0
        var start = n - window
        while start < n { seam = max(seam, energy(start)); start += hop / 4 }
        // A channel with almost no high frequencies of its own (silence, a slow slope) is held to
        // a fixed floor instead: the energy of a -80 dBFS step. A step at its seam still shows.
        let floor = 2e-8
        worst = max(worst, (seam / max(normal, floor)).squareRoot())
    }
    return worst
}
let seamLimit = 1.0

/// The measuring tools, measured: known signals with known answers. A check that cannot tell a
/// click from a clean seam, or reads a true peak wrong, fails here before it judges the music.
func selfTest() -> Bool {
    var ok = true
    func expect(_ condition: Bool, _ what: String) { if !condition { print("  FAIL self-test: \(what)"); ok = false } }
    // True peak (BS.1770-4 Annex 2's example): a sine at a quarter of the rate, sampled 45 degrees
    // off its crests. The samples reach 0.707; the signal reaches 1.
    var sine = Audio(silence: 4800)
    for i in 0 ..< sine.count { sine.left[i] = Float(sin(Double(i) * .pi / 2 + .pi / 4)); sine.right[i] = sine.left[i] }
    expect(abs(db(sine.samplePeak) + 3.01) < 0.05, "sample peak of the test sine")
    expect(abs(truePeakDB(sine, wrap: true)) < 0.4, "true peak of the test sine is \(fmt(truePeakDB(sine, wrap: true), 2)) dBTP, not 0")
    // A peak at the very start is seen.
    var edge = Audio(silence: 4800)
    edge.left[0] = 0.5
    expect(truePeakDB(edge) >= db(0.5) - 0.01, "a peak on the first sample")
    // Loudness: a 997 Hz sine at -20 dBFS peak in both channels reads -20 LUFS (within 0.1).
    var tone = Audio(silence: Int(sampleRate) * 10)
    for i in 0 ..< tone.count { tone.left[i] = Float(0.1 * sin(2 * .pi * 997 * Double(i) / sampleRate)); tone.right[i] = tone.left[i] }
    let lufs = integratedLUFS(tone)
    expect(abs(lufs + 20.0) < 0.15, "loudness of the reference tone is \(fmt(lufs, 2)) LUFS, not -20")
    // Seam: a signal that is periodic over the loop has none (it is quiet at the seam and busy
    // in the middle, as music is); the same signal cut a little early has one.
    let period = 960, length = period * 100
    var clean = Audio(silence: length)
    for i in 0 ..< length {
        let t = Double(i) / Double(period)
        let swell = (1 - 0.8 * cos(2 * .pi * Double(i) / Double(length))) / 1.8
        clean.left[i] = Float(swell * (0.2 * sin(2 * .pi * t) + 0.05 * sin(2 * .pi * 7 * t))); clean.right[i] = clean.left[i]
    }
    expect(seamRatio(clean) < 0.5, "a clean seam reads \(fmt(seamRatio(clean), 2))")
    let broken = clean.slice(0 ..< clean.count - period / 3)
    expect(seamRatio(broken) > 3, "a broken seam reads \(fmt(seamRatio(broken), 2))")
    // A small step at the seam and nowhere else (-46 dBFS, reached by a slow slope) is found.
    var stepped = clean
    for i in 0 ..< 4800 {
        let offset = Float(0.005 * smoothstep(Double(i) / 4800))
        stepped.left[length - 4800 + i] += offset; stepped.right[length - 4800 + i] += offset
    }
    expect(seamRatio(stepped) > 3, "a -46 dBFS step at the seam reads \(fmt(seamRatio(stepped), 2))")
    // A slow slope with no high frequencies of its own, ending in a step at the seam.
    var slope = Audio(silence: length)
    for i in 0 ..< length { slope.left[i] = Float(0.1 * Double(i) / Double(length)); slope.right[i] = slope.left[i] }
    expect(seamRatio(slope) > 3, "a slope's step at the seam reads \(fmt(seamRatio(slope), 2))")
    expect(seamRatio(Audio(silence: length)) < 0.01, "silence has a seam")
    // A burst at the very start rings before the first sample: that ring is measured.
    var burst = Audio(silence: 4800)
    for (i, value) in [1, -0.95702, 0.67516, 0.11291, 0.28459, -0.62819].enumerated() { burst.left[i] = Float(value) }
    expect(truePeakDB(burst) > 0.5, "the ring before the first sample reads \(fmt(truePeakDB(burst), 2)) dBTP")
    return ok
}

// MARK: - The score

struct Note {
    /// In beats from the loop's (or the clip's) start.
    var beat: Double
    var pitch: Int
    var velocity: Int
    /// In beats.
    var length: Double
    var drum: String? = nil
}

struct Part {
    var name: String
    var instrument: String
    var channel: UInt8
    var program: UInt8
    var notes: [Note]
}

/// The harmony, one chord a bar: I, I, ii, V, iii, vi, ii, V in D.
let chordNames = ["Dmaj9", "D6/9", "Em9", "A13", "F#m7", "Bm9", "Em9", "A13"]

/// Eighth-note position in a bar to beats.
func eighth(_ bar: Int, _ position: Double) -> Double { Double(bar * beatsPerBar) + position / 2 }

/// Moves each note a few milliseconds and a few velocity steps, the same way on every run.
func humanize(_ notes: [Note], seed: UInt64, timing: Double, velocity: Double, late: Double = 0) -> [Note] {
    var random = Seeded(seed)
    return notes.map { note in
        var note = note
        // In beats: 1 ms is 0.0016 of a beat at 96 BPM.
        note.beat += (random.soft() * timing + late) * 0.0016
        note.velocity = min(110, max(12, note.velocity + Int((random.soft() * velocity).rounded())))
        return note
    }
}

/// Makes a part safe to render and to export: every onset on a MIDI tick; a loop's note that was
/// moved before beat 0 goes to the loop's end (where the pass before plays it); and a note never
/// rings into the next note of its own pitch, because that note's start would end both (a
/// synthesizer has one voice per key), cutting the second one short when the first one's end
/// arrives.
func settle(_ notes: [Note], loopBeats: Int?) -> [Note] {
    let tick = 1 / Double(ppq)
    var notes = notes.map { note -> Note in
        var note = note
        note.beat = (note.beat * Double(ppq)).rounded() * tick
        note.length = max(tick, (note.length * Double(ppq)).rounded() * tick)
        if let loopBeats {
            if note.beat < 0 { note.beat += Double(loopBeats) }
            if note.beat >= Double(loopBeats) { note.beat -= Double(loopBeats) }
        } else {
            note.beat = max(0, note.beat)
        }
        return note
    }
    notes.sort { ($0.beat, $0.pitch) < ($1.beat, $1.pitch) }
    let gap = 4 * tick
    for i in notes.indices {
        // The next note of this pitch, around the loop when there is one.
        var next: Double?
        for j in notes.indices where j != i && notes[j].pitch == notes[i].pitch && notes[j].drum == notes[i].drum {
            var onset = notes[j].beat
            if onset <= notes[i].beat {
                guard let loopBeats else { continue }
                onset += Double(loopBeats)
            }
            next = min(next ?? onset, onset)
        }
        if let next, notes[i].beat + notes[i].length > next - gap {
            notes[i].length = max(tick, next - gap - notes[i].beat)
        }
    }
    return notes
}

func guitarPart() -> Part {
    // Thumb (root on 1, fifth on 3) and three fingers, rootless on top: x5465x, x5445x, x7577x,
    // 5x567x, 2x222x, x2422x.
    let thumbs: [(Int, Int)] = [(50, 45), (50, 45), (52, 47), (45, 52), (42, 49), (47, 42), (52, 47), (45, 52)]
    let fingers: [[Int]] = [
        [54, 61, 64], [54, 59, 64], [55, 62, 66], [55, 61, 66], [52, 57, 61], [54, 57, 61], [55, 62, 66], [55, 61, 66],
    ]
    var notes: [Note] = []
    for bar in 0 ..< loopBars {
        let (root, fifth) = thumbs[bar]
        notes.append(Note(beat: eighth(bar, 0), pitch: root, velocity: 64, length: 1.7))
        notes.append(Note(beat: eighth(bar, 4), pitch: fifth, velocity: 58, length: 1.7))
        // The bossa rhythm over two bars: 1, the "and" of 2, 4 | the "and" of 1 ... (0 3 6 | 2 5).
        let hits: [(Double, Int, Double)] = bar % 2 == 0
            ? [(0, 62, 1.1), (3, 66, 1.2), (6, 60, 0.8)]
            : [(2, 64, 1.2), (5, 61, 1.3)]
        for (position, velocity, length) in hits {
            for (string, pitch) in fingers[bar].enumerated() {
                // A slight roll from the low string up, and the top note sings a little.
                notes.append(Note(beat: eighth(bar, position) + Double(string) * 0.012, pitch: pitch,
                                  velocity: velocity + (string == 2 ? 4 : 0) - (string == 0 ? 3 : 0), length: length))
            }
        }
        // The next bar's chord, early and soft, on the last "and" of every second bar.
        if bar % 2 == 1 {
            for (string, pitch) in fingers[(bar + 1) % loopBars].enumerated() {
                notes.append(Note(beat: eighth(bar, 7) + Double(string) * 0.012, pitch: pitch, velocity: 50, length: 0.45))
            }
        }
    }
    return Part(name: "guitar", instrument: "Nylon String Guitar", channel: 0, program: 24,
                notes: settle(humanize(notes, seed: 11, timing: 7, velocity: 5), loopBeats: loopBeats))
}

func bassPart() -> Part {
    // Root, fifth, fifth, then a step into the next bar's root.
    let bars: [(Int, Int, Int)] = [
        (38, 33, 38), (38, 33, 39), (40, 35, 34), (33, 40, 43), (42, 37, 36), (35, 42, 41), (40, 35, 34), (33, 40, 37),
    ]
    var notes: [Note] = []
    for (bar, (root, fifth, approach)) in bars.enumerated() {
        notes.append(Note(beat: eighth(bar, 0), pitch: root, velocity: 74, length: 1.4))
        notes.append(Note(beat: eighth(bar, 3), pitch: fifth, velocity: 56, length: 0.45))
        notes.append(Note(beat: eighth(bar, 4), pitch: fifth, velocity: 68, length: 1.4))
        notes.append(Note(beat: eighth(bar, 7), pitch: approach, velocity: 54, length: 0.45))
    }
    return Part(name: "bass", instrument: "Acoustic Bass", channel: 1, program: 32,
                notes: settle(humanize(notes, seed: 23, timing: 5, velocity: 4, late: 4), loopBeats: loopBeats))
}

func brushesPart() -> Part {
    var notes: [Note] = []
    for bar in 0 ..< loopBars {
        // Shaker eighths, the offbeats softer.
        for position in 0 ..< 8 {
            notes.append(Note(beat: eighth(bar, Double(position)), pitch: 82, velocity: position % 2 == 0 ? 46 : 34,
                              length: 0.2, drum: "shaker"))
        }
        // The cross-stick answers the guitar's rhythm.
        for position in bar % 2 == 0 ? [0.0, 3, 6] : [2.0, 5] {
            notes.append(Note(beat: eighth(bar, position), pitch: 37, velocity: 40, length: 0.2, drum: "sideStick"))
        }
        // A brush swirl leans into 2 and 4.
        for position in [2.0, 6] {
            notes.append(Note(beat: eighth(bar, position), pitch: 40, velocity: 34, length: 0.9, drum: "brushSwirl"))
        }
    }
    return Part(name: "brushes", instrument: "Brush Kit", channel: 9, program: 40,
                notes: settle(humanize(notes, seed: 37, timing: 6, velocity: 5), loopBeats: loopBeats))
}

func rhodesPart() -> Part {
    let voicings: [[Int]] = [
        [57, 61, 64], [57, 59, 64], [55, 59, 62, 66], [55, 61, 66], [57, 61, 64], [57, 62, 66], [55, 59, 62, 66], [55, 61, 66],
    ]
    var notes: [Note] = []
    for (bar, voicing) in voicings.enumerated() {
        for pitch in voicing {
            notes.append(Note(beat: eighth(bar, 0) + 0.04, pitch: pitch, velocity: 46, length: 3.7))
        }
    }
    return Part(name: "rhodes", instrument: "Tine Electric Piano", channel: 2, program: 4,
                notes: settle(humanize(notes, seed: 41, timing: 8, velocity: 4, late: 6), loopBeats: loopBeats))
}

func vibesPart() -> Part {
    // (bar, eighth, pitch, length in eighths, velocity). Rests in bars 4 and 8. No F, G, G#, A#, C
    // or D#: each is a semitone from a stinger's note (E, F#, A, B), on the same instrument.
    let tune: [(Int, Double, Int, Double, Int)] = [
        (0, 1, 78, 3, 64), (0, 4, 76, 2, 58), (0, 6, 73, 2, 56),
        (1, 0, 71, 3, 60), (1, 3, 69, 5, 62),
        (2, 1, 71, 1, 54), (2, 2, 74, 2, 58), (2, 4, 78, 4, 66),
        (3, 0, 76, 4, 60),
        (4, 1, 81, 3, 66), (4, 4, 76, 2, 58), (4, 6, 73, 2, 56),
        (5, 0, 74, 3, 60), (5, 3, 73, 5, 62),
        (6, 1, 71, 1, 54), (6, 2, 74, 2, 58), (6, 4, 76, 1, 58), (6, 5, 78, 3, 64),
        (7, 0, 76, 5, 62),
    ]
    let notes = tune.map { Note(beat: eighth($0.0, $0.1), pitch: $0.2, velocity: $0.4, length: $0.3 / 2) }
    return Part(name: "vibes", instrument: "Vibraphone", channel: 3, program: 11,
                notes: settle(humanize(notes, seed: 53, timing: 9, velocity: 4, late: 8), loopBeats: loopBeats))
}

struct OneShot {
    var name: String
    var seconds: Double
    var parts: [Part]
}

func oneShots() -> [OneShot] {
    // E, F#, A, B: in key over every chord of the loop (docs/research/intro-sound.md §1).
    func figure(_ name: String, _ pitches: [Int], seed: UInt64) -> OneShot {
        var vibes: [Note] = []
        for (index, pitch) in pitches.enumerated() {
            vibes.append(Note(beat: Double(index) * 0.25, pitch: pitch, velocity: 50 + index * 4, length: 1.5))
        }
        let rhodes = [Note(beat: 0, pitch: pitches[0] - 12, velocity: 38, length: 1.2),
                      Note(beat: 0.75, pitch: pitches[3] - 12, velocity: 36, length: 1.5)]
        return OneShot(name: name, seconds: 2.5, parts: [
            Part(name: "vibes", instrument: "Vibraphone", channel: 3, program: 11,
                 notes: humanize(vibes, seed: seed, timing: 4, velocity: 3)),
            Part(name: "rhodes", instrument: "Tine Electric Piano", channel: 2, program: 4, notes: rhodes),
        ])
    }
    let ending = OneShot(name: "ending", seconds: 4.6, parts: [
        // One beat of pickup, then the chord a beat in, when the stems are nearly gone.
        Part(name: "bass", instrument: "Acoustic Bass", channel: 1, program: 32, notes: [
            Note(beat: 0, pitch: 38, velocity: 58, length: 0.9), Note(beat: 1, pitch: 38, velocity: 70, length: 4),
        ]),
        Part(name: "vibes", instrument: "Vibraphone", channel: 3, program: 11, notes: [
            Note(beat: 0.25, pitch: 76, velocity: 50, length: 0.7), Note(beat: 0.5, pitch: 78, velocity: 54, length: 0.6),
            Note(beat: 0.75, pitch: 81, velocity: 58, length: 0.5),
            Note(beat: 1, pitch: 78, velocity: 62, length: 5), Note(beat: 1, pitch: 83, velocity: 64, length: 5),
            Note(beat: 1.5, pitch: 88, velocity: 52, length: 4.5),
        ]),
        Part(name: "guitar", instrument: "Nylon String Guitar", channel: 0, program: 24, notes:
            [50, 54, 59, 64, 69].enumerated().map { Note(beat: 1 + Double($0.offset) * 0.04, pitch: $0.element, velocity: 60 + $0.offset * 2, length: 5) }),
        Part(name: "rhodes", instrument: "Tine Electric Piano", channel: 2, program: 4, notes: [
            Note(beat: 1.03, pitch: 57, velocity: 40, length: 5), Note(beat: 1.03, pitch: 64, velocity: 40, length: 5),
        ]),
    ])
    let stamp = OneShot(name: "stamp", seconds: 1.6, parts: [
        Part(name: "vibes", instrument: "Vibraphone", channel: 3, program: 11, notes: [Note(beat: 0, pitch: 57, velocity: 56, length: 2)]),
        Part(name: "brushes", instrument: "Brush Kit", channel: 9, program: 40, notes: [Note(beat: 0, pitch: 38, velocity: 44, length: 0.2, drum: "brushTap")]),
    ])
    return [
        figure("step-1", [76, 81, 83, 88], seed: 61), figure("step-2", [69, 76, 78, 83], seed: 67),
        figure("step-3", [71, 76, 81, 83], seed: 71), ending, stamp,
    ].map { shot in
        var shot = shot
        shot.parts = shot.parts.map { part in var part = part; part.notes = settle(part.notes, loopBeats: nil); return part }
        return shot
    }
}

// MARK: - MIDI

func variableLength(_ value: Int) -> [UInt8] {
    var bytes: [UInt8] = [UInt8(value & 0x7F)]
    var rest = value >> 7
    while rest > 0 {
        bytes.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
        rest >>= 7
    }
    return bytes
}

/// A format 0 file: the parts' notes `passes` times in a row (each pass `passBeats` long), then
/// `tailBeats` of nothing so the last notes ring out in the render.
func midiFile(_ parts: [Part], passes: Int, passBeats: Int, tailBeats: Int) -> Data {
    // (tick, order, bytes): at the same tick, note-offs go first.
    var events: [(Int, Int, [UInt8])] = []
    for part in parts {
        events.append((0, 0, [0xC0 | part.channel, part.program]))
        for pass in 0 ..< passes {
            for note in part.notes {
                let start = Int(((Double(pass * passBeats) + note.beat) * Double(ppq)).rounded())
                let end = start + max(1, Int((note.length * Double(ppq)).rounded()))
                events.append((start, 2, [0x90 | part.channel, UInt8(note.pitch), UInt8(note.velocity)]))
                events.append((end, 1, [0x80 | part.channel, UInt8(note.pitch), 0]))
            }
        }
    }
    let endTick = (passes * passBeats + tailBeats) * ppq
    // Something at the very end, so the player renders the tail.
    events.append((endTick, 3, [0xBF, 7, 100]))
    events.sort { ($0.0, $0.1) < ($1.0, $1.1) }
    var track: [UInt8] = [0x00, 0xFF, 0x51, 0x03]
    let tempo = Int(60_000_000 / bpm)
    track += [UInt8(tempo >> 16 & 0xFF), UInt8(tempo >> 8 & 0xFF), UInt8(tempo & 0xFF)]
    var last = 0
    for (tick, _, bytes) in events {
        track += variableLength(tick - last) + bytes
        last = tick
    }
    track += [0x00, 0xFF, 0x2F, 0x00]
    var data = Data("MThd".utf8)
    data.append(contentsOf: [0, 0, 0, 6, 0, 0, 0, 1, UInt8(ppq >> 8), UInt8(ppq & 0xFF)])
    data.append(Data("MTrk".utf8))
    let length = track.count
    data.append(contentsOf: [UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
    data.append(contentsOf: track)
    return data
}

// MARK: - Render and polish

func fluidsynth(_ midi: URL, to wav: URL, soundfont: String) {
    let tool = ["/opt/homebrew/bin/fluidsynth", "/usr/local/bin/fluidsynth"].first { FileManager.default.isExecutableFile(atPath: $0) }
    guard let tool else { fail("fluidsynth not found (brew install fluid-synth)") }
    // The synth's own reverb and chorus are off: Apple's reverb is applied afterwards.
    let status = run(tool, ["-ni", "-F", wav.path, "-T", "wav", "-O", "float", "-r", "\(Int(sampleRate))", "-g", "0.5",
                            "-R", "0", "-C", "0", soundfont, midi.path])
    guard status == 0, FileManager.default.fileExists(atPath: wav.path) else { fail("fluidsynth failed for \(midi.lastPathComponent)") }
}

struct Polish {
    /// High-pass corner in Hz.
    var highPass: Float
    /// A gentle bell: frequency, gain in dB.
    var bell: (Float, Float)?
    /// Reverb mix, 0 to 100.
    var reverb: Float
    /// A high shelf: frequency, gain in dB.
    var shelf: (Float, Float)? = nil
}

let polishes: [String: Polish] = [
    "guitar": Polish(highPass: 80, bell: (2800, -2), reverb: 14),
    "bass": Polish(highPass: 35, bell: (220, -1.5), reverb: 4),
    // The shaker is mostly air above 8 kHz: the shelf keeps it soft on a phone's speaker.
    "brushes": Polish(highPass: 160, bell: (6500, -2.5), reverb: 12, shelf: (8500, -5)),
    "rhodes": Polish(highPass: 120, bell: nil, reverb: 18),
    "vibes": Polish(highPass: 180, bell: (3200, -1.5), reverb: 22),
    "oneShot": Polish(highPass: 60, bell: nil, reverb: 20),
]

/// EQ and one plate reverb, rendered offline through Apple's own units.
func polish(_ audio: Audio, _ settings: Polish, tail: Int) -> Audio {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let eq = AVAudioUnitEQ(numberOfBands: 3)
    eq.bands[0].filterType = .highPass
    eq.bands[0].frequency = settings.highPass
    eq.bands[0].bypass = false
    eq.bands[1].filterType = .parametric
    eq.bands[1].frequency = settings.bell?.0 ?? 1000
    eq.bands[1].gain = settings.bell?.1 ?? 0
    eq.bands[1].bandwidth = 1.2
    eq.bands[1].bypass = settings.bell == nil
    eq.bands[2].filterType = .highShelf
    eq.bands[2].frequency = settings.shelf?.0 ?? 8000
    eq.bands[2].gain = settings.shelf?.1 ?? 0
    eq.bands[2].bypass = settings.shelf == nil
    let reverb = AVAudioUnitReverb()
    reverb.loadFactoryPreset(.plate)
    reverb.wetDryMix = settings.reverb
    engine.attach(player); engine.attach(eq); engine.attach(reverb)
    do {
        try engine.connectNode(player, to: eq, format: floatFormat)
        try engine.connectNode(eq, to: reverb, format: floatFormat)
        try engine.connectNode(reverb, to: engine.mainMixerNode, format: floatFormat)
        try engine.enableManualRenderingMode(.offline, format: floatFormat, maximumFrameCount: 4096)
        try engine.start()
        player.scheduleBuffer(buffer(audio))
        try player.playAudio()
    } catch { fail("offline engine: \(error)") }
    let total = audio.count + tail
    var out = Audio(silence: total)
    let chunk = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
    var done = 0
    while done < total {
        let frames = AVAudioFrameCount(min(4096, total - done))
        guard let status = try? engine.renderOffline(frames, to: chunk), status == .success else { fail("offline render failed") }
        let count = Int(chunk.frameLength)
        for i in 0 ..< count {
            out.left[done + i] = chunk.floatChannelData![0][i]
            out.right[done + i] = chunk.floatChannelData![1][i]
        }
        done += count
    }
    player.stop()
    engine.stop()
    return out
}

// MARK: - The manifest and the note data (score.json)

struct ScoreFile: Codable {
    struct Stem: Codable {
        var name: String
        var file: String
        var instrument: String
        /// Frames in the file before the loop begins (the pre-roll).
        var loopStart: Int
        var notes: [NoteData]
    }
    struct Clip: Codable {
        var name: String
        var file: String
        var frames: Int
        /// The beat (from the clip's start) its main note or chord lands on.
        var accentBeats: Double
        var notes: [NoteData]
    }
    struct NoteData: Codable {
        var instrument: String
        var pitch: Int
        /// The kit's piece, a stable name: shaker, sideStick (the cross-stick), brushSwirl, brushTap.
        var drum: String?
        var velocity: Int
        var onsetBeats: Double
        var lengthBeats: Double
        var onsetSamples: Int
        var lengthSamples: Int
        /// The note rings past the loop's end into the next pass.
        var wraps: Bool?
    }
    var version: Int
    var sampleRate: Int
    var bpm: Double
    var beatFrames: Int
    var loopBeats: Int
    var loopFrames: Int
    var chords: [String]
    var stems: [Stem]
    /// Scene name to each stem's volume (0 to 1), in the order of `stems`.
    var scenes: [String: [Double]]
    var stingers: [String]
    var oneShots: [Clip]
}

func noteData(_ part: Part, loop: Bool) -> [ScoreFile.NoteData] {
    part.notes.map { note in
        // `settle` put every onset and length on a tick.
        let onset = Int((note.beat * Double(ppq)).rounded())
        let length = Int((note.length * Double(ppq)).rounded())
        let onsetSamples = Int((Double(onset) * framesPerTick).rounded())
        let lengthSamples = Int((Double(length) * framesPerTick).rounded())
        return ScoreFile.NoteData(
            instrument: part.instrument, pitch: note.pitch, drum: note.drum, velocity: note.velocity,
            onsetBeats: Double(onset) / Double(ppq), lengthBeats: Double(length) / Double(ppq),
            onsetSamples: onsetSamples, lengthSamples: lengthSamples,
            wraps: loop && onsetSamples + lengthSamples > loopFrames ? true : nil
        )
    }.sorted { ($0.onsetSamples, $0.pitch) < ($1.onsetSamples, $1.pitch) }
}

// MARK: - Checking the shipped files

func smoothstep(_ t: Double) -> Double { let x = min(1, max(0, t)); return x * x * (3 - 2 * x) }

func loadScore(_ directory: URL) -> ScoreFile {
    guard let data = try? Data(contentsOf: directory.appendingPathComponent("score.json")),
          let score = try? JSONDecoder().decode(ScoreFile.self, from: data) else { fail("cannot read score.json in \(directory.path)") }
    return score
}

func sceneMix(_ loops: [Audio], _ gains: [Double]) -> Audio {
    var mix = Audio(silence: loops[0].count)
    for (loop, gain) in zip(loops, gains) where gain > 0 { mix.add(loop, factor: gain) }
    return mix
}

/// Decodes what ships and holds it to docs/research/intro-sound.md §4. Returns false on a miss.
func check(_ directory: URL) -> Bool {
    let score = loadScore(directory)
    var ok = true
    func miss(_ message: String) { print("  FAIL \(message)"); ok = false }
    print("Soundtrack check: \(directory.path)")
    if !selfTest() { ok = false }
    // The grid is this script's, not the manifest's: a wrong manifest cannot agree with itself.
    if score.version != 1 || score.sampleRate != Int(sampleRate) || score.bpm != bpm || score.beatFrames != beatFrames
        || score.loopBeats != loopBeats || score.loopFrames != loopFrames || score.loopFrames != 960_000 {
        miss("score.json's grid is not 48 kHz, 96 BPM, 32 beats, 960 000 frames")
    }
    if score.stems.map(\.name) != stemNames { miss("score.json's stems are not \(stemNames)") }
    for stem in score.stems where stem.loopStart != rollFrames || stem.loopStart != 24_000 { miss("\(stem.name): the loop does not start at frame 24 000") }
    if score.stingers != ["step-1", "step-2", "step-3"] { miss("score.json's stingers changed") }

    var loops: [Audio] = []
    var bytes = 0
    print("Stems (loop of \(score.loopFrames) frames, \(fmt(Double(score.loopFrames) / sampleRate, 3)) s):")
    for stem in score.stems {
        let url = directory.appendingPathComponent(stem.file)
        let audio = readAudio(url)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        bytes += size
        let expected = stem.loopStart + score.loopFrames + stem.loopStart
        if audio.count != expected { miss("\(stem.file): \(audio.count) frames, expected \(expected)") }
        guard audio.count >= stem.loopStart + score.loopFrames else { loops.append(Audio(silence: score.loopFrames)); continue }
        let loop = audio.slice(stem.loopStart ..< stem.loopStart + score.loopFrames)
        loops.append(loop)
        let seam = seamRatio(loop)
        let peak = truePeakDB(loop, wrap: true)
        print("  \(stem.name): \(size / 1000) kB, \(fmt(integratedLUFS(loop))) LUFS, true peak \(fmt(peak)) dBTP, "
            + "seam \(fmt(seam, 2)) (a click is over \(seamLimit))")
        if audio.samplePeak >= 0.999 { miss("\(stem.file) clips") }
        if seam > seamLimit { miss("\(stem.file): a click at the loop seam") }
    }

    var clips: [String: Audio] = [:]
    print("One-shots:")
    for clip in score.oneShots {
        let url = directory.appendingPathComponent(clip.file)
        let audio = readAudio(url)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        bytes += size
        clips[clip.name] = audio
        if audio.count != clip.frames { miss("\(clip.file): \(audio.count) frames, expected \(clip.frames)") }
        if audio.samplePeak >= 0.999 { miss("\(clip.file) clips") }
        let edge = max(abs(audio.left.last ?? 0), abs(audio.right.last ?? 0), abs(audio.left.first ?? 0), abs(audio.right.first ?? 0))
        if edge > 0.002 { miss("\(clip.file) does not start and end in silence") }
        print("  \(clip.name): \(size / 1000) kB, \(fmt(Double(audio.count) / sampleRate, 2)) s, loudest 400 ms "
            + "\(fmt(momentaryMaxLUFS(audio))) LUFS, true peak \(fmt(truePeakDB(audio))) dBTP")
    }

    print("Scenes (window \(Int(sceneWindow.lowerBound)) to \(Int(sceneWindow.upperBound)) LUFS, true peak under \(fmt(truePeakLimitDB)) dBTP):")
    var loudest = ("", -200.0)
    for (name, _) in scenePresence {
        guard let gains = score.scenes[name], gains.count == loops.count else { miss("scene \(name) is missing"); continue }
        if gains.contains(where: { $0 > 1.0001 || $0 < 0 }) { miss("scene \(name): a volume outside 0 to 1") }
        let mix = sceneMix(loops, gains)
        // Two passes, so the gate sees the loop as it plays.
        var twice = Audio(silence: mix.count * 2)
        twice.add(mix); twice.add(mix, at: mix.count)
        let loudness = integratedLUFS(twice)
        let peak = truePeakDB(mix, wrap: true)
        print("  \(name): \(fmt(loudness)) LUFS, true peak \(fmt(peak)) dBTP")
        if !sceneWindow.contains(loudness) { miss("scene \(name) is at \(fmt(loudness)) LUFS") }
        if peak > truePeakLimitDB { miss("scene \(name) peaks at \(fmt(peak)) dBTP") }
        if loudness > loudest.1 { loudest = (name, loudness) }
    }
    if let full = score.scenes[fullScene] {
        var twice = Audio(silence: score.loopFrames * 2)
        let mix = sceneMix(loops, full)
        twice.add(mix); twice.add(mix, at: mix.count)
        let loudness = integratedLUFS(twice)
        if abs(loudness - fullBandLUFS) > 0.7 { miss("the full band is at \(fmt(loudness)) LUFS, not \(fullBandLUFS)") }
    }

    // The loudest thing that can sound, measured at four times the rate (true peak), for every
    // scene, at every eighth note of the loop:
    //   playing: the scene, two stingers 4 to 7 eighths apart (closer is not allowed, further
    //     does not overlap; three never overlap), and the stamp at any moment (it is off the
    //     grid, so its own true peak is added whole);
    //   ending: the scene fading out, the ending clip and the stamp. Ringing stingers are faded
    //     out in the 60 ms before the ending clip may start (the engine's rule), so they never
    //     sound with it.
    // A mix between two scenes (a ramp) is, sample by sample, between the two, so it is covered.
    let required = score.stingers + ["ending", "stamp"]
    for name in required where clips[name] == nil { miss("one-shot \(name) is missing") }
    if ok, let stamp = clips["stamp"], let ending = clips["ending"] {
        func over(_ audio: Audio, wrap: Bool) -> (l: [Float], r: [Float]) { (oversampled(audio.left, wrap: wrap), oversampled(audio.right, wrap: wrap)) }
        let stemsOver = loops.map { over($0, wrap: true) }
        let stingersOver = score.stingers.map { over(clips[$0]!, wrap: false) }
        let endingOver = over(ending, wrap: false)
        let stampPeak = gain(truePeakDB(stamp))
        let stingerPeak = score.stingers.map { gain(truePeakDB(clips[$0]!)) }
        let limit = gain(truePeakLimitDB)
        let x = peakPhases, eighthOver = score.beatFrames / 2 * x, loopOver = score.loopFrames * x
        var seen: Set<[Double]> = []
        var worstPlaying = (0.0, ""), worstEnding = (0.0, "")
        for (name, _) in scenePresence {
            guard let gains = score.scenes[name], seen.insert(gains).inserted else { continue }
            var mixL = [Float](repeating: 0, count: loopOver), mixR = mixL
            for (stem, g) in zip(stemsOver, gains) where g > 0 {
                let f = Float(g)
                for i in 0 ..< loopOver { mixL[i] += stem.l[i] * f; mixR[i] += stem.r[i] * f }
            }
            // The scene's own peak in each eighth, to skip the places that cannot matter.
            let slots = loopOver / eighthOver
            var slotPeak = [Float](repeating: 0, count: slots)
            for i in 0 ..< loopOver { slotPeak[i / eighthOver] = max(slotPeak[i / eighthOver], abs(mixL[i]), abs(mixR[i])) }
            for slot in 0 ..< slots {
                let at = slot * eighthOver
                for (index, first) in stingersOver.enumerated() {
                    let secondIndex = (index + 1) % stingersOver.count
                    let second = stingersOver[secondIndex]
                    for gap in 4 ... 7 {
                        let length = gap * eighthOver + second.l.count
                        // Cannot beat the worst so far? Then it need not be added up.
                        var reach: Float = 0
                        for k in 0 ... (length / eighthOver) { reach = max(reach, slotPeak[(slot + k) % slots]) }
                        if Double(reach) + stingerPeak[index] + stingerPeak[secondIndex] + stampPeak <= worstPlaying.0 { continue }
                        var peak: Float = 0
                        let offset = gap * eighthOver
                        for i in 0 ..< length {
                            var l = mixL[(at + i) % loopOver], r = mixR[(at + i) % loopOver]
                            if i < first.l.count { l += first.l[i]; r += first.r[i] }
                            if i >= offset { l += second.l[i - offset]; r += second.r[i - offset] }
                            peak = max(peak, abs(l), abs(r))
                        }
                        let total = Double(peak) + stampPeak
                        if total > worstPlaying.0 {
                            worstPlaying = (total, "\(name), \(score.stingers[index]) then \(score.stingers[secondIndex]) \(gap) eighths later, from eighth \(slot), plus the stamp")
                        }
                    }
                }
                // The ending from this eighth.
                // The fade began 60 to 400 ms before the clip, so the scene's gain at each sample is
                // somewhere from 0 to 1 until the fade's length has passed. The sum is linear in
                // that gain, so its largest value is at one end: the scene whole, or gone.
                let fade = Int(0.7 * sampleRate) * x
                var endingPeak: Float = 0
                for i in 0 ..< endingOver.l.count {
                    let el = endingOver.l[i], er = endingOver.r[i]
                    endingPeak = max(endingPeak, abs(el), abs(er))
                    if i < fade { endingPeak = max(endingPeak, abs(mixL[(at + i) % loopOver] + el), abs(mixR[(at + i) % loopOver] + er)) }
                }
                let total = Double(endingPeak) + stampPeak
                if total > worstEnding.0 { worstEnding = (total, "\(name), from eighth \(slot)") }
            }
        }
        print("Worst case while playing: true peak \(fmt(db(worstPlaying.0))) dBTP (\(worstPlaying.1))")
        print("Worst case at the ending: true peak \(fmt(db(worstEnding.0))) dBTP (\(worstEnding.1))")
        if worstPlaying.0 > limit { miss("the worst case while playing is over \(fmt(truePeakLimitDB)) dBTP") }
        if worstEnding.0 > limit { miss("the worst case at the ending is over \(fmt(truePeakLimitDB)) dBTP") }
    }

    for name in ["score.json", "NOTICE.txt"] {
        let size = (try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)[.size] as? Int) ?? 0
        if size == 0 { miss("\(name) is missing") }
        bytes += size
    }
    print("Total shipped: \(bytes / 1000) kB (budget \(sizeBudgetBytes / 1000) kB)")
    if bytes > sizeBudgetBytes { miss("over the size budget") }
    print(ok ? "Soundtrack check passed." : "Soundtrack check FAILED.")
    return ok
}

// MARK: - Audition

/// What the engine would play for a walk through `cues`, each held `hold` seconds: the loop
/// running, the mix ramping on each change, a stinger on the next eighth, then the ending.
func audition(_ directory: URL, cues: [(String, Double)], fadeIn: Double = 1.2) -> Audio {
    let score = loadScore(directory)
    let loops = score.stems.map { readAudio(directory.appendingPathComponent($0.file)).slice($0.loopStart ..< $0.loopStart + score.loopFrames) }
    var clips: [String: Audio] = [:]
    for clip in score.oneShots { clips[clip.name] = readAudio(directory.appendingPathComponent(clip.file)) }
    let total = Int((cues.map(\.1).reduce(0, +) + 6) * sampleRate)
    var out = Audio(silence: total)
    // Each stem's volume, sample by sample.
    var envelopes = [[Float]](repeating: [Float](repeating: 0, count: total), count: loops.count)
    var current = [Double](repeating: 0, count: loops.count)
    var time = 0
    var oneShotStarts: [(String, Int)] = []
    var stinger = 0
    func ramp(to target: [Double], from start: Int, seconds: Double) {
        let frames = Int(seconds * sampleRate)
        for s in 0 ..< loops.count {
            // From where the stem is now, also in the middle of a ramp.
            current[s] = start > 0 ? Double(envelopes[s][start]) : 0
            for i in start ..< total {
                let t = smoothstep(Double(i - start) / Double(frames))
                envelopes[s][i] = Float(current[s] + (target[s] - current[s]) * t)
                if i - start > frames { envelopes[s].replaceSubrange(i ..< total, with: repeatElement(Float(target[s]), count: total - i)); break }
            }
        }
        current = target
    }
    func nextEighth(after frame: Int) -> Int {
        let lead = Int(0.025 * sampleRate), grid = score.beatFrames / 2
        return ((frame + lead + grid - 1) / grid) * grid
    }
    for (index, (cue, hold)) in cues.enumerated() {
        guard let gains = score.scenes[cue] else { fail("no scene \(cue)") }
        ramp(to: gains, from: time, seconds: index == 0 ? fadeIn : 0.6)
        if index > 0 {
            oneShotStarts.append((score.stingers[stinger % score.stingers.count], nextEighth(after: time)))
            stinger += 1
        }
        time += Int(hold * sampleRate)
    }
    ramp(to: [Double](repeating: 0, count: loops.count), from: time, seconds: 0.7)
    oneShotStarts.append(("ending", nextEighth(after: time)))
    for (s, loop) in loops.enumerated() {
        for i in 0 ..< total where envelopes[s][i] > 0 {
            out.left[i] += loop.left[i % loop.count] * envelopes[s][i]
            out.right[i] += loop.right[i % loop.count] * envelopes[s][i]
        }
    }
    for (name, at) in oneShotStarts { if let clip = clips[name] { out.add(clip, at: at) } }
    return out
}

func writeAuditions(from directory: URL, to folder: URL) {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let score = loadScore(directory)
    func save(_ audio: Audio, _ name: String) {
        let wav = folder.appendingPathComponent(name + ".wav")
        writeWAV(audio, to: wav)
        encodeAAC(wav, to: folder.appendingPathComponent(name + ".m4a"), bitrate: 192_000)
        try? FileManager.default.removeItem(at: wav)
        print("  \(folder.appendingPathComponent(name + ".m4a").path)")
    }
    print("Audition files:")
    let intro = ["promise", "inside", "icon", "blocking", "browseForMe", "messages", "defaultBrowser"]
    save(audition(directory, cues: [("splash", 1.4)] + intro.map { ($0, 8.0) }), "onboarding-demo")
    save(audition(directory, cues: [("update-1", 8), ("update-3", 8), ("update-5", 8)]), "update-intro-3-slides-demo")
    save(audition(directory, cues: [("update-4", 10), ("passportHandle", 8), ("passportPrint", 8)]), "messages-update-demo")
    let loops = score.stems.map { readAudio(directory.appendingPathComponent($0.file)).slice($0.loopStart ..< $0.loopStart + score.loopFrames) }
    for (name, _) in scenePresence {
        guard let gains = score.scenes[name] else { continue }
        save(sceneMix(loops, gains), "slide-\(name)")
    }
    for clip in score.oneShots {
        save(readAudio(directory.appendingPathComponent(clip.file)), "oneshot-\(clip.name)")
    }
}

// MARK: - Render

func render(soundfont: String, to directory: URL) {
    guard FileManager.default.fileExists(atPath: soundfont) else { fail("no soundfont at \(soundfont)") }
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("plain-soundtrack-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    tempFolder = temp
    defer { try? FileManager.default.removeItem(at: temp); tempFolder = nil }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    // Stems: three passes in a row; the middle one is the loop, with the first one's tails in it.
    let parts = [guitarPart(), bassPart(), brushesPart(), rhodesPart(), vibesPart()]
    var loops: [Audio] = []
    print("Rendering stems:")
    for part in parts {
        let midi = temp.appendingPathComponent(part.name + ".mid")
        let wav = temp.appendingPathComponent(part.name + ".wav")
        try? midiFile([part], passes: 3, passBeats: loopBeats, tailBeats: 8).write(to: midi)
        fluidsynth(midi, to: wav, soundfont: soundfont)
        let dry = readAudio(wav)
        guard dry.count >= 3 * loopFrames else { fail("\(part.name): the render is too short") }
        let wet = polish(dry.slice(0 ..< 3 * loopFrames), polishes[part.name]!, tail: 0)
        var loop = wet.slice(loopFrames ..< 2 * loopFrames)
        let third = wet.slice(2 * loopFrames ..< 3 * loopFrames)
        // Is the render periodic? Pass 2 against pass 3.
        var difference = 0.0
        for i in 0 ..< loopFrames { difference = max(difference, Double(abs(loop.left[i] - third.left[i])), Double(abs(loop.right[i] - third.right[i]))) }
        let relative = db(difference) - db(max(loop.samplePeak, 1e-9))
        var note = "periodic (pass 2 against pass 3: \(fmt(relative)) dB)"
        if relative > -60 {
            // Not exactly: bend the loop's last 30 ms onto the samples that come before its start
            // (the end of pass 1), so its end runs into its start with no step.
            let fade = Int(0.03 * sampleRate)
            let before = wet.slice(loopFrames - fade ..< loopFrames)
            for i in 0 ..< fade {
                let w = Float(smoothstep(Double(i) / Double(fade)))
                loop.left[loopFrames - fade + i] = loop.left[loopFrames - fade + i] * (1 - w) + before.left[i] * w
                loop.right[loopFrames - fade + i] = loop.right[loopFrames - fade + i] * (1 - w) + before.right[i] * w
            }
            note = "pass 2 against pass 3 differ by \(fmt(relative)) dB (the reverb's own movement): seam crossfaded over 30 ms"
        }
        print("  \(part.name): \(part.notes.count) notes, \(note)")
        loops.append(loop)
    }

    // Balance: each stem to its place, then everything so the full band lands on the target.
    var balanced: [Audio] = []
    for (index, name) in stemNames.enumerated() {
        let loop = loops[index]
        var twice = Audio(silence: loopFrames * 2)
        twice.add(loop); twice.add(loop, at: loopFrames)
        balanced.append(loop.scaled(gain(stemBalanceLUFS[name]! - integratedLUFS(twice))))
    }
    func loudness(_ gains: [Double]) -> Double {
        let mix = sceneMix(balanced, gains)
        var twice = Audio(silence: loopFrames * 2)
        twice.add(mix); twice.add(mix, at: loopFrames)
        return integratedLUFS(twice)
    }
    func presence(_ scene: String) -> [Double] {
        let map = scenePresence.first { $0.0 == scene }!.1
        return stemNames.map { map[$0] ?? 0 }
    }
    let master = gain(fullBandLUFS - loudness(presence(fullScene)))
    balanced = balanced.map { $0.scaled(master) }
    // Each scene's wanted level for each stem: its presence, raised as a whole when the scene is
    // sparse and would sit under the floor.
    var wanted: [String: [Double]] = [:]
    for (scene, _) in scenePresence {
        let base = presence(scene)
        let level = loudness(base)
        let lift = level < sceneFloorLUFS ? gain(min(6, sceneFloorLUFS - level)) : 1
        wanted[scene] = base.map { $0 * lift }
    }
    // A node's volume tops out at 1, so each file is as loud as its loudest scene needs.
    var scenes: [String: [Double]] = [:]
    let baked = stemNames.indices.map { stem in wanted.values.map { $0[stem] }.max() ?? 1 }
    for (scene, levels) in wanted {
        scenes[scene] = levels.enumerated().map { (($0.element / baked[$0.offset]) * 10000).rounded() / 10000 }
    }

    var stems: [ScoreFile.Stem] = []
    for (index, part) in parts.enumerated() {
        let loop = balanced[index].scaled(baked[index])
        // The loop's end, the loop, the loop's start.
        var file = Audio(silence: rollFrames + loopFrames + rollFrames)
        file.add(loop.slice(loopFrames - rollFrames ..< loopFrames))
        file.add(loop, at: rollFrames)
        file.add(loop.slice(0 ..< rollFrames), at: rollFrames + loopFrames)
        let wav = temp.appendingPathComponent(part.name + "-loop.wav")
        writeWAV(file, to: wav, mono: monoStems.contains(part.name))
        encodeAAC(wav, to: directory.appendingPathComponent(part.name + ".m4a"), bitrate: stemBitrates[part.name]!)
        stems.append(.init(name: part.name, file: part.name + ".m4a", instrument: part.instrument, loopStart: rollFrames,
                           notes: noteData(part, loop: true)))
    }

    print("Rendering one-shots:")
    var clips: [ScoreFile.Clip] = []
    for shot in oneShots() {
        let midi = temp.appendingPathComponent(shot.name + ".mid")
        let wav = temp.appendingPathComponent(shot.name + ".wav")
        let frames = Int(shot.seconds * sampleRate)
        try? midiFile(shot.parts, passes: 1, passBeats: 0, tailBeats: Int(shot.seconds * bpm / 60) + 4).write(to: midi)
        fluidsynth(midi, to: wav, soundfont: soundfont)
        var dry = readAudio(wav)
        if dry.count < frames { dry.add(Audio(silence: 0)); dry = Audio(left: dry.left + [Float](repeating: 0, count: frames - dry.count), right: dry.right + [Float](repeating: 0, count: frames - dry.count)) }
        var clip = polish(dry.slice(0 ..< frames), polishes["oneShot"]!, tail: 0)
        // Out to silence over the last 0.4 s.
        let fade = Int(0.4 * sampleRate)
        for i in 0 ..< fade {
            let g = Float(1 - smoothstep(Double(i) / Double(fade - 1)))
            clip.left[frames - fade + i] *= g
            clip.right[frames - fade + i] *= g
        }
        clip = clip.scaled(gain(oneShotMomentaryLUFS[shot.name]! - momentaryMaxLUFS(clip)))
        let out = temp.appendingPathComponent(shot.name + "-clip.wav")
        writeWAV(clip, to: out)
        encodeAAC(out, to: directory.appendingPathComponent(shot.name + ".m4a"), bitrate: oneShotBitrate)
        clips.append(.init(name: shot.name, file: shot.name + ".m4a", frames: frames, accentBeats: shot.name == "ending" ? 1 : 0, notes: shot.parts.flatMap { noteData($0, loop: false) }))
        print("  \(shot.name)")
    }

    let score = ScoreFile(
        version: 1, sampleRate: Int(sampleRate), bpm: bpm, beatFrames: beatFrames, loopBeats: loopBeats, loopFrames: loopFrames,
        chords: chordNames, stems: stems, scenes: scenes, stingers: ["step-1", "step-2", "step-3"], oneShots: clips
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let json = try? encoder.encode(score) else { fail("cannot encode score.json") }
    try? json.write(to: directory.appendingPathComponent("score.json"))
}

// MARK: - Main

let defaultDirectory = "Packages/PlainKit/Sources/Soundtrack/Resources/Soundtrack"
var arguments = Array(CommandLine.arguments.dropFirst())
guard !arguments.isEmpty else { fail("usage: soundtrack render --soundfont FILE [--out DIR] [--audition DIR] | check [--dir DIR] | audition --to DIR [--dir DIR]") }
let command = arguments.removeFirst()
var options: [String: String] = [:]
while arguments.count >= 2 {
    options[arguments[0]] = arguments[1]
    arguments.removeFirst(2)
}
switch command {
case "render":
    guard let soundfont = options["--soundfont"] else { fail("render needs --soundfont FILE") }
    let directory = URL(fileURLWithPath: options["--out"] ?? defaultDirectory)
    render(soundfont: soundfont, to: directory)
    let passed = check(directory)
    if let folder = options["--audition"] { writeAuditions(from: directory, to: URL(fileURLWithPath: folder)) }
    exit(passed ? 0 : 1)
case "check":
    exit(check(URL(fileURLWithPath: options["--dir"] ?? defaultDirectory)) ? 0 : 1)
case "audition":
    guard let folder = options["--to"] else { fail("audition needs --to DIR") }
    writeAuditions(from: URL(fileURLWithPath: options["--dir"] ?? defaultDirectory), to: URL(fileURLWithPath: folder))
default:
    fail("unknown command \(command)")
}
