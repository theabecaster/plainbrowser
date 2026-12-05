// soundtrack.swift: composes, renders and checks Plain's intro soundtrack.
// See docs/research/intro-sound.md. Run through the wrappers:
//
//   scripts/soundtrack-samples.sh DIR      (fetches the sample libraries, builds sfizz)
//   scripts/make-soundtrack.sh --samples DIR [--audition DIR]
//   scripts/check-soundtrack.sh
//
// render: plays the score below as a quartet would (seeded, so the same every run): places
//   every note by the pattern's measured timing, each player's lag and a slow drift; picks the
//   recording for every note from multisampled instruments; renders each stem and one-shot
//   with sfizz; adds EQ, one real room (an impulse response, convolved with vDSP), gentle glue
//   (Apple's dynamics processor) and a little saturation; cuts the loop on exact samples, sets
//   levels from measured loudness, encodes AAC into the Soundtrack module's resources and
//   writes score.json (the manifest the engine reads, and every note for other consumers such
//   as haptics). Then it runs the check.
// check: decodes the shipped files and fails on a wrong length, clipping, a click at a loop
//   seam, a scene outside the loudness window, a true peak over the limit or a size over budget.
//   It needs no samples.
//
// sfizz and the sample libraries are render tools only. None ships and none is committed.
// Temporary SFZ, MIDI and WAV files live in a temp folder that is removed at the end.

import Accelerate
import AudioToolbox
import AVFAudio
import Foundation

// MARK: - The grid

let sampleRate = 48_000.0
let bpm = 96.0
/// 30 000 samples and 625 ms: every bar line is a whole sample and a whole millisecond.
let beatFrames = Int(sampleRate * 60 / bpm)
let beatsPerBar = 4
/// The form twice (A A'): 40 s, so a slide that is held hears the loop half as often.
let loopBars = 16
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
let sizeBudgetBytes = 3_500_000
/// Each stem alone, before the whole mix is scaled so the full band lands on `fullBandLUFS`.
let stemBalanceLUFS: [String: Double] = ["guitar": -23.5, "bass": -25.5, "brushes": -31.0, "rhodes": -30.5, "vibes": -26.5]
let lowPresence = 0.45
/// The one room every stem and clip is played in (Voxengo's IM Reverbs).
let roomName = "Small Drum Room"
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

/// The lobby's scenes (docs/research/lobby-music.md §3.1): the same stems, fewer players, each
/// mix placed on `lobbyLUFS`, about 6 dB under the intro's scenes.
let lobbyPresence: [(String, [String: Double])] = [
    ("lobby-a", ["guitar": 1, "bass": 1, "rhodes": lowPresence]),
    ("lobby-b", ["guitar": 1, "bass": 1, "rhodes": 1]),
    ("lobby-c", ["guitar": 1, "bass": 1, "brushes": lowPresence, "rhodes": 1]),
    ("lobby-d", ["guitar": 1, "bass": 1, "rhodes": lowPresence, "vibes": lowPresence]),
]
let lobbyLUFS = -26.0
let lobbyWindow = -27.0 ... -25.0

// MARK: - Small tools

/// The render's temp folder (SFZ, MIDI and WAV): removed on every exit, a failure included.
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
    /// The guitar's string, 1 (high E) to 6. One note sounds per string.
    var string: Int? = nil
    /// How it is played, for the sampler: thumb, finger, down, up, stir and the noises.
    var art: String? = nil
    /// A player's noise (a damped string, a hand moving): rendered, but not a note of the score.
    var texture = false
    /// Where its attack peaks in the rendered audio, in beats, and how hard it sounds there (as a
    /// velocity): measured for the notes the haptics follow, and exported instead of `beat` and
    /// `velocity` (see "As heard").
    var heard: Double? = nil
    var heardVelocity: Int? = nil
}

struct Part {
    var name: String
    var instrument: String
    var channel: UInt8
    var program: UInt8
    var notes: [Note]
}

/// The harmony, one chord a bar: I, I, ii, V, iii, vi, ii, V in D.
let chordNames = ["Dmaj9", "D6/9", "Em9", "A13", "F#m7", "Bm9", "Em9", "A13", "Dmaj9", "D6/9", "Em9", "A13", "F#m7", "Bm9", "Em9", "A13"]
/// The form is A A': the same eight chords twice, played differently the second time.
let formBars = 8

/// Eighth-note position in a bar to beats.
func eighth(_ bar: Int, _ position: Double) -> Double { Double(bar * beatsPerBar) + position / 2 }

/// One millisecond, in beats, at 96 BPM.
let msBeats = 0.0016

// MARK: The feel (docs/research/intro-sound.md §2, "Played, not sequenced")

/// Where a player sits against the grid. Nothing here is random per note except `jitter`: the
/// same place in the bar is early or late by the same amount every time, as a player's hands are.
struct Feel {
    /// The player's own lead (negative) or lag, in ms.
    var lag: Double
    /// Seeds the player's own drift and the small rest.
    var seed: UInt64
    /// The pattern's own timing, in ms, by eighth of the bar.
    var micro: [Double] = [0, 0, 0, 0, 0, 0, 0, 0]
    /// The rest, in ms: what is left when the pattern and the drift are taken out.
    var jitter = 1.2
}

/// Measured, not guessed: the medians of 36 bossa nova comping takes by six guitarists in
/// GuitarSet (Xi et al., CC BY 4.0; its annotations only), by eighth of the bar, each take
/// against its own median. scripts/soundtrack-guitarset.py prints them. The fingers push the
/// last eighth (the chord that anticipates the bar) 5 ms early; the thumb is late off the beat.
let fingerMicro: [Double] = [1.8, 3.2, 0.5, 3.2, 0.7, -1.1, -1.8, -5.2]
let thumbMicro: [Double] = [-1.0, 6.4, 0.9, 9.0, -3.0, 4.6, -2.4, -4.5]
/// Samba percussion plays the second half of each half bar early (Naveda 2009, Haugen 2014:
/// 12 and 18 ms at the sixteenth). Halved here, at the eighth, so the shaker and the guitar
/// stay within 20 ms of each other.
let percussionMicro: [Double] = [0, 0, -6, -9, 0, 0, -6, -9]

/// A table's value at a beat: between eighths it is interpolated.
func microtiming(_ beat: Double, _ table: [Double]) -> Double {
    let bar = Double(beatsPerBar)
    let place = (beat.truncatingRemainder(dividingBy: bar) + bar).truncatingRemainder(dividingBy: bar) * 2
    let index = min(7, Int(place)), fraction = place - Double(index)
    return table[index] * (1 - fraction) + table[(index + 1) % 8] * fraction
}

/// A slow wander with more of the slow than of the fast (1/f): five sines whose periods divide
/// the loop, so it comes back to where it began at the seam. Unit standard deviation.
func wander(_ beat: Double, seed: UInt64, loop: Int) -> Double {
    var random = Seeded(seed)
    var sum = 0.0, power = 0.0
    for k in 1 ... 5 {
        let phase = Double(random.next() >> 11) / Double(1 << 53) * 2 * .pi
        sum += sin(2 * .pi * Double(k) * beat / Double(loop) + phase) / Double(k)
        power += 0.5 / Double(k * k)
    }
    return sum / power.squareRoot()
}

/// The band's drift in ms: half shared (the band breathes together: a tempo arc under 0.5% that
/// is back on the grid at the seam), half the player's own. About 4 ms standard deviation, held
/// inside 9 ms so a figure on the engine's grid still lands with the band.
func drift(_ beat: Double, seed: UInt64, loop: Int) -> Double {
    let value = 2.8 * wander(beat, seed: 7, loop: loop) + 2.8 * wander(beat, seed: seed, loop: loop)
    return min(9, max(-9, value))
}

/// Places a part's notes as its player would. In a loop: the pattern's microtiming, the player's
/// lag, the drift, then the small rest. In a one-shot: the lag and the rest only.
func perform(_ notes: [Note], feel: Feel, loop: Int?, lag: (Note) -> Double = { _ in 0 }) -> [Note] {
    var random = Seeded(feel.seed &* 31 &+ 5)
    return notes.map { note in
        var note = note
        var ms = feel.lag + lag(note) + random.soft() * feel.jitter
        if let loop { ms += microtiming(note.beat, feel.micro) + drift(note.beat, seed: feel.seed, loop: loop) }
        note.beat += ms * msBeats
        return note
    }
}

/// A phrase breathes: each two bars swell by `depth` and fall back. Then a few steps of chance.
func shaped(_ notes: [Note], seed: UInt64, depth: Double = 8, chance: Double = 3, range: ClosedRange<Int> = 14 ... 112) -> [Note] {
    var random = Seeded(seed)
    return notes.map { note in
        var note = note
        guard !note.texture else { return note }
        let phrase = (note.beat.truncatingRemainder(dividingBy: 8) + 8).truncatingRemainder(dividingBy: 8) / 8
        let swell = depth * (2 * sin(.pi * phrase) - 1)
        note.velocity = min(range.upperBound, max(range.lowerBound, note.velocity + Int((swell + random.soft() * chance).rounded())))
        return note
    }
}

/// Moves each note a few milliseconds and a few velocity steps, the same way on every run.
/// One-shots only: the loop's parts use `perform`.
func humanize(_ notes: [Note], seed: UInt64, timing: Double, velocity: Double, late: Double = 0) -> [Note] {
    var random = Seeded(seed)
    return notes.map { note in
        var note = note
        note.beat += (random.soft() * timing + late) * msBeats
        note.velocity = min(110, max(12, note.velocity + Int((random.soft() * velocity).rounded())))
        return note
    }
}

/// Makes a part safe to render and to export: every onset on a MIDI tick; a loop's note that was
/// moved before beat 0 goes to the loop's end (where the pass before plays it); and a note never
/// rings into the next note of its own pitch and string.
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
    for i in notes.indices where !notes[i].texture {
        // The next note of this pitch, around the loop when there is one.
        var next: Double?
        for j in notes.indices where j != i && !notes[j].texture && notes[j].pitch == notes[i].pitch && notes[j].drum == notes[i].drum {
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

func unit(_ random: inout Seeded) -> Double { Double(random.next() >> 11) / Double(1 << 53) }

func guitarPart() -> Part {
    // Thumb (root on 1, fifth on 3) and three fingers, rootless on top: x5465x, x5445x, x7577x,
    // 5x567x, 2x222x, x2422x. The thumb's lower note is on string 6, its higher on string 5; the
    // fingers hold strings 4, 3 and 2.
    let thumbs: [(Int, Int)] = [(50, 45), (50, 45), (52, 47), (45, 52), (42, 49), (47, 42), (52, 47), (45, 52)]
    let fingers: [[Int]] = [
        [54, 61, 64], [54, 59, 64], [55, 62, 66], [55, 61, 66], [52, 57, 61], [54, 57, 61], [55, 62, 66], [55, 61, 66],
    ]
    // The batida, bar by bar: (eighth, velocity). No two-bar cell is played twice the same way:
    // a hit is left out where the pushed chord still rings, one is added; bars 8 and 16 fill.
    let cells: [[(Double, Int)]] = [
        [(0, 60), (3, 64)], [(2, 62), (5, 60)], [(3, 64), (6, 54)], [(2, 62), (5, 60)],
        [(0, 60), (3, 64)], [(2, 62), (4, 52), (5, 60)], [(3, 64)], [(2, 62), (5, 60), (6, 54)],
        [(3, 64)], [(2, 62), (5, 60)], [(0, 58), (3, 64), (5, 54)], [(2, 62), (4, 52)],
        [(3, 64), (6, 56)], [(2, 62), (5, 60)], [(0, 60), (3, 64)], [(2, 62), (4, 54), (5, 60), (6, 56)],
    ]
    var random = Seeded(11)
    var fingerNotes: [Note] = [], thumbNotes: [Note] = [], noises: [Note] = []
    // Every finger hit of the loop, in order: (beat, bar whose chord it plays, velocity).
    var hits: [(Double, Int, Int)] = []
    for bar in 0 ..< loopBars {
        for (position, velocity) in cells[bar] { hits.append((eighth(bar, position), bar, velocity)) }
        // Every chord change is pushed: the next bar's chord lands an eighth early.
        hits.append((eighth(bar, 7), (bar + 1) % loopBars, bar % formBars == formBars - 1 ? 62 : 58))
    }
    for (index, (beat, bar, velocity)) in hits.enumerated() {
        var next = hits[(index + 1) % hits.count].0
        if next <= beat { next += Double(loopBeats) }
        // The fingers lift part of the way to the next hit (GuitarSet: 62% at the median, half
        // of all notes between 40 and 90%).
        let length = (next - beat) * min(0.9, max(0.38, 0.62 + 0.25 * random.soft()))
        // A pinch, not a roll: the fingers land within a few ms, in no fixed order (GuitarSet:
        // 4.5 ms at the median, 2 to 8 for half of them, low to high in only 29%). The top sings.
        let spread = 1.5 + 9 * pow(unit(&random), 1.6)
        for (finger, pitch) in fingers[bar % formBars].enumerated() {
            fingerNotes.append(Note(beat: beat + (unit(&random) - 0.5) * spread * msBeats, pitch: pitch,
                                    velocity: velocity + (finger == 2 ? 4 : 0) - (finger == 0 ? 3 : 0), length: length,
                                    string: 4 - finger, art: "finger"))
        }
        // The fingers damp the strings as they lift, now and then heard.
        if length > 0.3, unit(&random) < 0.45 {
            let string = 2 + Int(unit(&random) * 3)
            noises.append(Note(beat: beat + length + 0.02, pitch: string, velocity: 20 + Int(unit(&random) * 10), length: 0.3, art: "mute", texture: true))
        }
    }
    for bar in 0 ..< loopBars {
        let (root, fifth) = thumbs[bar % formBars]
        func string(_ pitch: Int) -> Int { pitch == min(root, fifth) ? 6 : 5 }
        // The accent is on 3, as the surdo's is.
        thumbNotes.append(Note(beat: eighth(bar, 0), pitch: root, velocity: 52, length: 1.7, string: string(root), art: "thumb"))
        thumbNotes.append(Note(beat: eighth(bar, 4), pitch: fifth, velocity: 62, length: 1.7, string: string(fifth), art: "thumb"))
        // A ghosted thumb on 4 here and there.
        if bar % 4 == 1 || bar == 14 { thumbNotes.append(Note(beat: eighth(bar, 6), pitch: root, velocity: 34, length: 0.4, string: string(root), art: "thumb")) }
        for beat in [eighth(bar, 0) + 1.7, eighth(bar, 4) + 1.7] where unit(&random) < 0.35 {
            noises.append(Note(beat: beat, pitch: beat < eighth(bar, 4) ? root : fifth, velocity: 22, length: 0.3, art: "release", texture: true))
        }
        // The left hand moves to the next chord: heard twice in each half.
        if bar % 4 == 3 {
            noises.append(Note(beat: eighth(bar, 7) - 0.2, pitch: bar, velocity: 20, length: 0.4, art: "shift", texture: true))
        }
    }
    // One player, one drift: the fingers and the thumb each keep their own place in the bar.
    let notes = perform(shaped(fingerNotes, seed: 12), feel: Feel(lag: 0, seed: 11, micro: fingerMicro), loop: loopBeats)
        + perform(shaped(thumbNotes, seed: 13, depth: 5), feel: Feel(lag: 0, seed: 11, micro: thumbMicro), loop: loopBeats)
        + perform(noises, feel: Feel(lag: 0, seed: 11), loop: loopBeats)
    return Part(name: "guitar", instrument: "Nylon String Guitar", channel: 0, program: 24, notes: settle(notes, loopBeats: loopBeats))
}

func bassPart() -> Part {
    // Root, fifth, then a step into the next bar's root.
    let form: [(Int, Int, Int)] = [
        (38, 33, 38), (38, 33, 39), (40, 35, 34), (33, 40, 43), (42, 37, 36), (35, 42, 41), (40, 35, 34), (33, 40, 37),
    ]
    var random = Seeded(23)
    var notes: [Note] = []
    for bar in 0 ..< loopBars {
        let (root, fifth, approach) = form[bar % formBars]
        // The first half alternates half notes with a dotted quarter and an eighth; the second
        // half turns that around. The accent is on 3.
        let halves = bar < formBars ? bar % 2 == 0 : bar % 2 == 1 && bar != loopBars - 1
        if halves {
            let steps = bar % 4 >= 2
            notes.append(Note(beat: eighth(bar, 0), pitch: root, velocity: 64, length: 1.8))
            notes.append(Note(beat: eighth(bar, 4), pitch: fifth, velocity: 74, length: steps ? 1.4 : 1.8))
            if steps { notes.append(Note(beat: eighth(bar, 7), pitch: approach, velocity: 52, length: 0.4)) }
        } else {
            let last = bar % formBars == formBars - 1
            notes.append(Note(beat: eighth(bar, 0), pitch: root, velocity: 64, length: 1.35))
            notes.append(Note(beat: eighth(bar, 3), pitch: fifth, velocity: 50, length: 0.4))
            notes.append(Note(beat: eighth(bar, 4), pitch: fifth, velocity: 74, length: last ? 0.9 : 1.35))
            // Bars 8 and 16 walk into the top: two eighths.
            if last { notes.append(Note(beat: eighth(bar, 6), pitch: fifth - 2, velocity: 56, length: 0.4)) }
            notes.append(Note(beat: eighth(bar, 7), pitch: approach, velocity: 54, length: 0.4))
        }
    }
    // The left hand on the string before a leap, now and then heard.
    let ordered = notes.sorted { $0.beat < $1.beat }
    for (index, note) in ordered.enumerated() {
        let before = ordered[(index + ordered.count - 1) % ordered.count]
        if abs(note.pitch - before.pitch) >= 4, unit(&random) < 0.4 {
            notes.append(Note(beat: note.beat - 0.14, pitch: note.pitch, velocity: 26 + Int(unit(&random) * 8), length: 0.3, art: "noise", texture: true))
        }
    }
    // The bass sits a little behind the guitar, and moves in the bar as the guitarist's thumb does.
    let felt = perform(shaped(notes, seed: 24, depth: 5), feel: Feel(lag: 5, seed: 23, micro: thumbMicro), loop: loopBeats)
    return Part(name: "bass", instrument: "Acoustic Bass", channel: 1, program: 32, notes: settle(felt, loopBeats: loopBeats))
}

func brushesPart() -> Part {
    // The brush taps answer the guitar's rhythm, with its changes; bar 8 fills.
    let taps: [[Double]] = [
        [0, 3, 6], [2, 5], [3, 6], [2, 5], [0, 3, 6], [2, 5], [0, 3], [2, 5, 6],
        [3, 6], [2, 5], [0, 3, 6], [2, 4], [3, 6], [2, 5], [0, 3], [2, 5, 6, 7],
    ]
    var shaker: [Note] = [], kit: [Note] = []
    for bar in 0 ..< loopBars {
        // Shaker eighths: down on the beat, up off it, the offbeats softer, 3 leaned on.
        for position in 0 ..< 8 {
            let accent = position == 4 ? 6 : position == 0 ? 2 : 0
            shaker.append(Note(beat: eighth(bar, Double(position)), pitch: 82, velocity: (position % 2 == 0 ? 44 : 34) + accent,
                               length: 0.3, drum: "shaker", art: position % 2 == 0 ? "down" : "up"))
        }
        // A ghosted sixteenth into 3, and into 1 of every second bar.
        shaker.append(Note(beat: eighth(bar, 3.5), pitch: 82, velocity: 22, length: 0.1, drum: "shaker", art: "up"))
        if bar % 2 == 1 { shaker.append(Note(beat: eighth(bar, 7.5), pitch: 82, velocity: 20, length: 0.1, drum: "shaker", art: "up")) }
        for position in taps[bar] {
            kit.append(Note(beat: eighth(bar, position), pitch: 37, velocity: position == 3 || position == 5 ? 44 : 40, length: 0.4, drum: "sideStick"))
        }
        // Ghost taps: the brush barely touching, a sixteenth before a tap.
        for position in bar % 2 == 0 ? [2.5] : [1.5, 4.5] {
            kit.append(Note(beat: eighth(bar, position), pitch: 38, velocity: 20, length: 0.1, drum: "brushGhost"))
        }
        // The other brush stirs the head all the time, and leans into 2 and 4.
        for position in [2.0, 6] {
            kit.append(Note(beat: eighth(bar, position), pitch: 40, velocity: 34, length: 1.6, drum: "brushSwirl", art: "stir"))
        }
    }
    let notes = perform(shaped(shaker, seed: 38, depth: 4), feel: Feel(lag: -8, seed: 37, micro: percussionMicro), loop: loopBeats)
        + perform(shaped(kit, seed: 39, depth: 5), feel: Feel(lag: 0, seed: 43, micro: percussionMicro), loop: loopBeats)
    return Part(name: "brushes", instrument: "Brush Kit", channel: 9, program: 40, notes: settle(notes, loopBeats: loopBeats))
}

func rhodesPart() -> Part {
    let voicings: [[Int]] = [
        [57, 61, 64], [57, 59, 64], [55, 59, 62, 66], [55, 61, 66], [57, 61, 64], [57, 62, 66], [55, 59, 62, 66], [55, 61, 66],
    ]
    var random = Seeded(41)
    var notes: [Note] = []
    func stab(_ beat: Double, _ voicing: [Int], velocity: Int, length: Double) {
        let spread = 4 + 8 * unit(&random)
        for pitch in voicing {
            notes.append(Note(beat: beat + unit(&random) * spread * msBeats, pitch: pitch, velocity: velocity, length: length))
        }
    }
    for bar in 0 ..< loopBars {
        let voicing = voicings[bar % formBars]
        // Short stabs, not pads: each bar's chord pushed an eighth early, with the guitar. The
        // first of each four bars is leaned on, where the tines bark a little.
        let before = (bar + loopBars - 1) % loopBars
        stab(eighth(before, 7), voicing, velocity: bar % 4 == 0 ? 58 : 44, length: 1.5)
        // An answer on the "and" of 2: in every second bar the first time, in the others the
        // second time; on the "and" of 3 in bars 8 and 16.
        let answers = bar < formBars ? bar % 2 == 1 : bar % 2 == 0 || bar == loopBars - 1
        if answers { stab(eighth(bar, bar % formBars == formBars - 1 ? 5 : 3), voicing, velocity: 40, length: 0.8) }
    }
    let felt = perform(shaped(notes, seed: 42, depth: 5, range: 35 ... 70), feel: Feel(lag: 12, seed: 41, micro: fingerMicro), loop: loopBeats)
    return Part(name: "rhodes", instrument: "Tine Electric Piano", channel: 2, program: 4, notes: settle(felt, loopBeats: loopBeats))
}

func vibesPart() -> Part {
    // (bar, eighth, pitch, length in eighths, velocity). Rests in bars 4, 8, 12 and 16. No F, G, G#, A#, C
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
        // The second time the line turns: it climbs first, then answers itself from above.
        (8, 2, 74, 2, 56), (8, 4, 76, 2, 58), (8, 6, 78, 2, 60),
        (9, 0, 81, 3, 64), (9, 3, 78, 5, 62),
        (10, 1, 76, 1, 54), (10, 2, 74, 2, 58), (10, 4, 71, 4, 62),
        (11, 0, 73, 4, 60),
        (12, 1, 76, 3, 64), (12, 4, 73, 2, 58), (12, 6, 69, 2, 56),
        (13, 0, 71, 3, 60), (13, 3, 74, 5, 62),
        (14, 1, 76, 1, 54), (14, 2, 78, 2, 58), (14, 4, 81, 4, 66),
        (15, 0, 78, 5, 62),
    ]
    let notes = tune.map { bar, position, pitch, eighths, velocity -> Note in
        let beat = eighth(bar, position)
        // The pedal is down inside a chord and lifts at the change: a note rings to the bar line
        // after its written end. The line is louder as it climbs.
        let barLine = ((beat + eighths / 2 - 0.01) / Double(beatsPerBar)).rounded(.up) * Double(beatsPerBar)
        return Note(beat: beat, pitch: pitch, velocity: velocity + Int((Double(pitch - 74) * 0.7).rounded()), length: barLine - 0.1 - beat,
                    art: eighths >= 3 ? "long" : nil)
    }
    // Laid back, and more so on the long notes.
    let felt = perform(shaped(notes, seed: 54, depth: 6), feel: Feel(lag: 10, seed: 53), loop: loopBeats) { $0.art == "long" ? 8 : 0 }
    return Part(name: "vibes", instrument: "Vibraphone", channel: 3, program: 11, notes: settle(felt, loopBeats: loopBeats))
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
            Part(name: "rhodes", instrument: "Tine Electric Piano", channel: 2, program: 4, notes: humanize(rhodes, seed: seed + 1, timing: 2, velocity: 2, late: 5)),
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
        // A real strum, thumb down the strings: about 25 ms a string.
        Part(name: "guitar", instrument: "Nylon String Guitar", channel: 0, program: 24, notes:
            [50, 54, 59, 64, 69].enumerated().map {
                Note(beat: 1 + Double($0.offset) * 0.04, pitch: $0.element, velocity: 60 + $0.offset * 2, length: 5, string: 5 - $0.offset, art: "thumb")
            }),
        Part(name: "rhodes", instrument: "Tine Electric Piano", channel: 2, program: 4, notes: [
            Note(beat: 1.03, pitch: 57, velocity: 40, length: 5), Note(beat: 1.03, pitch: 64, velocity: 40, length: 5),
        ]),
    ])
    let stamp = OneShot(name: "stamp", seconds: 1.6, parts: [
        Part(name: "vibes", instrument: "Vibraphone", channel: 3, program: 11, notes: [Note(beat: 0, pitch: 57, velocity: 56, length: 2)]),
        Part(name: "brushes", instrument: "Brush Kit", channel: 9, program: 40, notes: [Note(beat: 0, pitch: 38, velocity: 44, length: 0.4, drum: "brushTap")]),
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

/// The render's MIDI files are finer than the score's 480 ticks a beat: two samples a tick, so
/// a sample's own lead-in (a few ms before its attack) is placed exactly, on a whole sample.
let renderPPQ = 15_000

/// One MIDI event of a render: a key of a generated SFZ file, in beats from the pass's start.
struct KeyNote {
    var beat: Double
    var key: Int
    var velocity: Int
    var length: Double
}

/// A format 0 file: the notes `passes` times in a row (each pass `passBeats` long), then
/// `tailBeats` of nothing so the last notes ring out in the render.
func midiFile(_ notes: [KeyNote], passes: Int, passBeats: Int, tailBeats: Int) -> Data {
    // (tick, order, bytes): at the same tick, note-offs go first.
    var events: [(Int, Int, [UInt8])] = []
    for pass in 0 ..< passes {
        for note in notes {
            // A note that leads in before the very start begins at the start (the first pass
            // of a loop is never the one that is kept).
            let start = max(0, Int(((Double(pass * passBeats) + note.beat) * Double(renderPPQ)).rounded()))
            let end = start + max(1, Int((note.length * Double(renderPPQ)).rounded()))
            events.append((start, 2, [0x90, UInt8(note.key), UInt8(note.velocity)]))
            events.append((end, 1, [0x80, UInt8(note.key), 0]))
        }
    }
    let endTick = (passes * passBeats + tailBeats) * renderPPQ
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
    data.append(contentsOf: [0, 0, 0, 6, 0, 0, 0, 1, UInt8(renderPPQ >> 8), UInt8(renderPPQ & 0xFF)])
    data.append(Data("MTrk".utf8))
    let length = track.count
    data.append(contentsOf: [UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
    data.append(contentsOf: track)
    return data
}

// MARK: - The samples

/// The sample libraries and sfizz, as scripts/soundtrack-samples.sh lays them out.
struct Tools {
    var samples: URL
    var sfizz: String
    var temp: URL
}

/// One recording, measured: where its attack starts and how loud it is.
struct Sample {
    var url: URL
    var rate: Double
    var frames: Int
    /// The first frame over a tenth of the peak.
    var onset: Int
    /// The middle of its loudest 5 ms.
    var loudest: Int
    /// The peak of its attack (see "As heard"): where a pluck is heard, after the finger's noise.
    var attack: Int
    var peakDB: Double
    var rmsDB: Double
}

nonisolated(unsafe) var measured: [String: Sample] = [:]

func sample(_ url: URL) -> Sample {
    if let known = measured[url.path] { return known }
    guard let file = try? AVAudioFile(forReading: url) else { fail("cannot read the sample \(url.path)") }
    let format = file.processingFormat
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(file.length, 1))) else { fail("no buffer") }
    do { try file.read(into: buffer) } catch { fail("cannot decode \(url.lastPathComponent): \(error)") }
    let count = Int(buffer.frameLength), channels = Int(format.channelCount)
    var peak: Float = 0
    var power = 0.0
    var mono = [Float](repeating: 0, count: count)
    for c in 0 ..< channels {
        let data = buffer.floatChannelData![c]
        for i in 0 ..< count { mono[i] += data[i] / Float(channels) }
    }
    for value in mono { peak = max(peak, abs(value)); power += Double(value * value) }
    let onset = mono.firstIndex { abs($0) > peak * 0.1 } ?? 0
    let window = max(1, Int(0.005 * format.sampleRate))
    var loudest = 0, most = 0.0, at = 0
    while at + window <= count {
        var sum = 0.0
        for i in at ..< at + window { sum += Double(mono[i] * mono[i]) }
        if sum > most { most = sum; loudest = at + window / 2 }
        at += window / 2
    }
    let result = Sample(url: url, rate: format.sampleRate, frames: count, onset: onset, loudest: loudest,
                        attack: attackPeak(sharpness(mono, rate: format.sampleRate), in: 0 ..< max(1, min(count, Int(0.25 * format.sampleRate)))), peakDB: db(Double(peak)),
                        rmsDB: db((power / Double(max(count, 1))).squareRoot()))
    measured[url.path] = result
    return result
}

func files(_ folder: URL) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
}

/// "F#3", "bb2", "Eb4" to a MIDI pitch (C4 is 60).
func pitch(named name: String) -> Int? {
    let steps: [Character: Int] = ["c": 0, "d": 2, "e": 4, "f": 5, "g": 7, "a": 9, "b": 11]
    let text = Array(name.lowercased())
    guard let first = text.first, var step = steps[first] else { return nil }
    var index = 1
    if index < text.count, text[index] == "#" { step += 1; index += 1 } else if index < text.count, text[index] == "b" { step -= 1; index += 1 }
    guard let octave = Int(String(text[index...])) else { return nil }
    return (octave + 1) * 12 + step
}

/// One sample to be played: everything the sampler needs for it. Nothing is left to the
/// sampler's own chance: which recording, where in it, how far off pitch and how bright are all
/// drawn here from a seed, so every render and every pass of the loop is the same.
struct Trigger {
    /// Where the attack lands, in beats from the pass's start.
    var beat: Double
    /// In beats, to the note-off.
    var length: Double
    var velocity: Int
    var sample: Sample
    /// The level of the sample's own peak at full velocity, in dBFS.
    var level: Double = -30
    /// The peak the level is measured from, when a family of takes shares one (its mean).
    var referenceDB: Double? = nil
    var semitones = 0.0
    /// Seconds of the sample kept before its attack (a finger on the string, a brush landing).
    var lead = 0.002
    /// Start this many seconds into the sample instead of at its attack (a stir).
    var start: Double? = nil
    /// Play the sample whole, with this frame of it on the beat (a shaker's stroke is loudest at
    /// its end: that is what is heard as the beat).
    var anchor: Int? = nil
    /// The frame that is the note's attack, when it is not the sample's `onset` (a bass: the
    /// finger is on the string well before the pluck).
    var attackFrame: Int? = nil
    /// Extra frames skipped at the start: a little of the attack, never the same twice.
    var skip = 0
    var attack = 0.0015
    var decay: Double? = nil
    var sustain: Double? = nil
    var release = 0.2
    /// Low-pass corner in Hz at velocity 0, and the cents it opens by at full velocity.
    var cutoff: Double? = nil
    var cutoffTrack = 0.0
    /// -100 (left) to 100.
    var pan = 0.0
    /// Triggers that share a number cut each other off: one voice (a string, a bass, a head).
    var choke: Int? = nil
    /// The index of the part's note it plays, where the haptics follow that note.
    var note: Int? = nil

    var offset: Int {
        if anchor != nil { return 0 }
        if let start { return Int(start * sample.rate) }
        return max(0, (attackFrame ?? sample.onset) - Int(lead * sample.rate)) + skip
    }
    /// The seconds from the note-on to the attack (or to the anchor), at the speed the sample is
    /// played: a retuned sample runs faster or slower. The frames skipped are part of the attack.
    var leadIn: Double {
        let rate = sample.rate * pow(2, semitones / 12)
        if let anchor { return Double(anchor) / rate }
        return start != nil ? 0 : Double(max(0, (attackFrame ?? sample.onset) - offset)) / rate
    }

    /// The SFZ region that plays it, without its key.
    func region(file: String) -> String {
        let whole = semitones.rounded()
        let cents = ((semitones - whole) * 100).rounded()
        var text = "sample=\(file) pitch_keytrack=0 transpose=\(Int(whole)) tune=\(Int(cents)) loop_mode=no_loop amp_veltrack=100"
        text += " volume=\(fmt(level - (referenceDB ?? sample.peakDB), 2)) pan=\(fmt(pan, 1)) offset=\(offset)"
        text += " ampeg_attack=\(fmt(attack, 4)) ampeg_release=\(fmt(release, 3))"
        if let decay, let sustain { text += " ampeg_decay=\(fmt(decay, 3)) ampeg_sustain=\(fmt(sustain, 1))" }
        if let cutoff { text += " fil_type=lpf_2p cutoff=\(fmt(cutoff, 1)) fil_veltrack=\(Int(cutoffTrack))" }
        if let choke { text += " group=\(choke) off_by=\(choke) off_mode=normal" }
        return text
    }
}

/// Small differences from hit to hit, drawn from the seed in a few steps (so the same region
/// serves many notes): a few frames into the attack, a few cents, the filter a little open or shut.
func vary(_ trigger: inout Trigger, _ random: inout Seeded, cents: Double = 4, filterCents: Double = 100, skip: Int = 90) {
    trigger.semitones += (Double(Int(unit(&random) * 3)) - 1) * cents / 100
    trigger.skip = Int(unit(&random) * 2) * skip
    if let cutoff = trigger.cutoff { trigger.cutoff = cutoff * pow(2, (Double(Int(unit(&random) * 2)) - 0.5) * 2 * filterCents / 1200) }
}

/// A different take each time, never the one before: the next index of `count`.
func nextTake(_ last: inout [String: Int], _ key: String, count: Int, _ random: inout Seeded) -> Int {
    var take = Int(unit(&random) * Double(count))
    if count > 1, take == last[key] { take = (take + 1) % count }
    last[key] = take
    return take
}

func nearest<T>(_ items: [(Int, T)], to pitch: Int) -> (Int, T) {
    guard let found = items.min(by: { (abs($0.0 - pitch), $0.0) < (abs($1.0 - pitch), $1.0) }) else { fail("a sample folder is empty") }
    return found
}

/// Nylon guitar: FreePats' Spanish classical guitar (one take a note, nearly every semitone) with
/// the hand noises of Karoryfer's Shinyguitar. One voice a string. A repeated note takes its
/// sample from a neighboring fret, retuned: a different recording, as a different pluck is.
func guitarTriggers(_ notes: [Note], _ tools: Tools) -> [Trigger] {
    let folder = files(tools.samples.appendingPathComponent("guitar-freepats")).first { $0.hasDirectoryPath }?.appendingPathComponent("samples")
    guard let folder else { fail("no guitar samples") }
    let roots: [(Int, URL)] = files(folder).compactMap { url in pitch(named: url.deletingPathExtension().lastPathComponent).map { ($0, url) } }
    let noise = tools.samples.appendingPathComponent("shinyguitar/acoustic")
    let releases: [(Int, String)] = Set(files(noise).filter { $0.lastPathComponent.contains("_release_") }
        .map { String($0.lastPathComponent.split(separator: "_")[0]) }).compactMap { name in pitch(named: name).map { ($0, name) } }.sorted { $0.0 < $1.0 }
    guard !roots.isEmpty, !releases.isEmpty else { fail("no guitar samples in \(tools.samples.path)") }
    var random = Seeded(101)
    var last: [String: Int] = [:]
    var out: [Trigger] = []
    for note in notes {
        switch note.art {
        case "mute", "shift", "release":
            // Hand noises, far under the notes.
            let name: String
            if note.art == "mute" {
                name = "mute_string\(min(6, max(1, note.pitch)))_rr\(1 + nextTake(&last, "mute", count: 5, &random))_1.wav"
            } else if note.art == "shift" {
                name = "mute_strings\(1 + note.pitch % 4)_rr\(1 + nextTake(&last, "shift", count: 5, &random))_1.wav"
            } else {
                name = "\(nearest(releases, to: note.pitch).1)_release_rr\(1 + nextTake(&last, "release", count: 5, &random))_1.wav"
            }
            var trigger = Trigger(beat: note.beat, length: note.length, velocity: note.velocity, sample: sample(noise.appendingPathComponent(name)))
            trigger.level = note.art == "release" ? -30 : -36
            trigger.release = 0.15
            trigger.pan = -25
            out.append(trigger)
        default:
            // The same fret, the one below (tuned up) or the one above (tuned down).
            let shift = [0, -1, 1][nextTake(&last, "\(note.pitch)", count: 3, &random)]
            let (root, url) = nearest(roots, to: note.pitch + shift)
            var trigger = Trigger(beat: note.beat, length: note.length, velocity: note.velocity, sample: sample(url))
            trigger.semitones = Double(note.pitch - root)
            trigger.level = -24
            // The thumb's flesh is rounder than the fingers' nails; a harder pluck is brighter.
            trigger.cutoff = note.art == "thumb" ? 2000 : 2600
            trigger.cutoffTrack = 3000
            trigger.release = 0.14
            trigger.pan = -25
            trigger.choke = note.string
            vary(&trigger, &random)
            out.append(trigger)
        }
    }
    return out
}

/// Upright bass: Karoryfer's Sneakybass, fingered, four takes a note. Its own map gives each
/// take's tuning. Its keys are an octave over the sound (bass notation). One voice.
func bassTriggers(_ notes: [Note], _ tools: Tools) -> [Trigger] {
    let base = tools.samples.appendingPathComponent("sneakybass/Sneakybass")
    func map(_ name: String) -> [Int: [(URL, Double)]] {
        guard let text = try? String(contentsOf: base.appendingPathComponent("Programs/modules/maps/\(name)"), encoding: .utf8) else { fail("no \(name)") }
        var out: [Int: [(URL, Double)]] = [:]
        for block in text.components(separatedBy: "<region>").dropFirst() {
            var fields: [String: String] = [:]
            for line in block.split(whereSeparator: \.isNewline) {
                let pair = line.split(separator: "=", maxSplits: 1)
                if pair.count == 2 { fields[pair[0].trimmingCharacters(in: .whitespaces)] = pair[1].trimmingCharacters(in: .whitespaces) }
            }
            guard let file = fields["sample"], let key = Int(fields["lokey"] ?? ""), key == Int(fields["hikey"] ?? ""), let center = Int(fields["pitch_keycenter"] ?? "") else { continue }
            // The maps name their samples from the Programs folder that includes them.
            let url = base.appendingPathComponent("Programs").appendingPathComponent(file.replacingOccurrences(of: "\\", with: "/")).standardizedFileURL
            // The semitones this take is moved by to sound the key.
            out[key, default: []].append((url, Double(key - center) + (Double(fields["tune"] ?? "0") ?? 0) / 100))
        }
        return out
    }
    let fingers = map("sneakybass_finger_map.sfz"), noises = map("sneakybass_noise_map.sfz")
    var random = Seeded(103)
    var last: [String: Int] = [:]
    var out: [Trigger] = []
    for (index, note) in notes.enumerated() {
        let key = note.pitch + 12
        let texture = note.art == "noise"
        guard let takes = (texture ? noises : fingers)[key], !takes.isEmpty else { fail("the bass has no key \(key)") }
        let (url, semitones) = takes[nextTake(&last, "\(texture)\(key)", count: takes.count, &random)]
        var trigger = Trigger(beat: note.beat, length: note.length, velocity: note.velocity, sample: sample(url))
        trigger.semitones = semitones
        trigger.note = index
        if texture {
            trigger.level = -34
            trigger.release = 0.1
        } else {
            trigger.level = -20
            // The pluck is on the beat; the finger's approach to the string before it is part of
            // the note.
            trigger.attackFrame = trigger.sample.attack
            trigger.lead = 0.03
            trigger.cutoff = 900
            trigger.cutoffTrack = 3000
            trigger.release = note.length < 0.6 ? 0.07 : 0.16
            trigger.choke = 1
            vary(&trigger, &random, cents: 3, skip: 0)
        }
        out.append(trigger)
    }
    return out
}

/// Brushes and shaker: Karoryfer's Swirly Drums (the snare's close microphones only, top and
/// bottom; no room microphones: the room is added once, for everyone) and VCSL's small shaker.
func brushesTriggers(_ notes: [Note], _ tools: Tools) -> [Trigger] {
    let snare = tools.samples.appendingPathComponent("swirly/Samples")
    let shaker = tools.samples.appendingPathComponent("vcsl/Idiophones/Struck Idiophones/Shaker, Small")
    var random = Seeded(107)
    var last: [String: Int] = [:]
    var out: [Trigger] = []
    // One level for each family of takes, so a soft take stays softer than a hard one.
    func reference(_ urls: [URL]) -> Double { urls.map { sample($0).peakDB }.reduce(0, +) / Double(urls.count) }
    let layers = 12
    let tapReference = (1 ... layers).map { layer in reference((1 ... 4).map { snare.appendingPathComponent("snare_main/snare_hit_vl\(layer)_rr\($0)_top.wav") }) }
    let shakerNames = ["HighFaster_Down", "HighFaster_Up", "LowFaster_Down", "LowFaster_Up"]
    let shakerReference = Dictionary(uniqueKeysWithValues: shakerNames.map { name in
        (name, reference((1 ... 2).map { shaker.appendingPathComponent("Mid_Shaker\(name)_rr\($0).wav") }))
    })
    for (index, note) in notes.enumerated() {
        switch note.drum {
        case "shaker":
            // Down strokes on the beat, up strokes off it; the leaned-on strokes use the brighter shake.
            let name = (note.velocity >= 48 ? "HighFaster_" : "LowFaster_") + (note.art == "up" ? "Up" : "Down")
            let take = 1 + nextTake(&last, name, count: 2, &random)
            var trigger = Trigger(beat: note.beat, length: note.length, velocity: note.velocity, sample: sample(shaker.appendingPathComponent("Mid_Shaker\(name)_rr\(take).wav")))
            trigger.anchor = trigger.sample.loudest
            trigger.referenceDB = shakerReference[name]
            trigger.level = -26
            trigger.release = 0.15
            trigger.pan = 45
            vary(&trigger, &random, cents: 12, skip: 0)
            trigger.skip = 0
            out.append(trigger)
        case "brushSwirl":
            // The stir never stops: each one swells into its beat and thins under the next, from
            // a different place in a long recording of the brush going round.
            let level = 1 + nextTake(&last, "stirLevel", count: 2, &random)
            let take = 1 + nextTake(&last, "stir", count: 4, &random)
            let source = sample(snare.appendingPathComponent("snare_stir/stir_dl\(level)_rr\(take).wav"))
            let swell = 0.32
            var trigger = Trigger(beat: note.beat - swell / 60 * bpm, length: swell / 60 * bpm + note.length, velocity: note.velocity, sample: source)
            trigger.start = 0.5 + Double(Int(unit(&random) * 12)) * 0.5
            trigger.referenceDB = source.rmsDB + 12
            trigger.level = -30
            trigger.attack = swell
            trigger.decay = 0.5
            trigger.sustain = 45
            trigger.release = 0.7
            trigger.pan = 25
            out.append(trigger)
        default:
            // sideStick (the tap that answers the guitar), brushGhost, brushTap: the brush on the
            // head, softer or harder by which of the kit's twelve layers is played.
            let layer = min(layers, max(1, Int((Double(note.velocity) / 127 * Double(layers)).rounded(.up))))
            let take = 1 + nextTake(&last, "tap\(layer)", count: 4, &random)
            for (microphone, trim) in [("top", 0.0), ("btm", -5.0)] {
                var trigger = Trigger(beat: note.beat, length: note.length, velocity: note.velocity,
                                      sample: sample(snare.appendingPathComponent("snare_main/snare_hit_vl\(layer)_rr\(take)_\(microphone).wav")))
                // Both microphones start together, as they were recorded.
                trigger.start = 0
                trigger.note = index
                trigger.referenceDB = tapReference[layer - 1]
                trigger.level = -22 + trim
                trigger.release = 0.3
                trigger.pan = 25
                out.append(trigger)
            }
        }
    }
    return out
}

/// Rhodes: jRhodes3d (a 1977 Mark I Stage 73, five velocity layers). The softest layer is the
/// bell; the tines bark from the fourth up, so only the leaned-on stabs reach it.
func rhodesTriggers(_ notes: [Note], _ tools: Tools) -> [Trigger] {
    var layers: [Int: [(Int, URL)]] = [:]
    for url in files(tools.samples.appendingPathComponent("jrhodes/jRhodes3d-st")) where url.pathExtension == "flac" {
        // A_055__G3_5-ST.flac: the root key, then the layer (1 hardest, 5 softest).
        let parts = url.lastPathComponent.split(separator: "_")
        guard parts.count >= 4, let root = Int(parts[1]), let layer = parts.last?.first.flatMap({ Int(String($0)) }) else { continue }
        layers[layer, default: []].append((root, url))
    }
    guard layers[5] != nil else { fail("no Rhodes samples") }
    var random = Seeded(109)
    return notes.map { note in
        let wanted = note.velocity < 52 ? 5 : note.velocity < 76 ? 4 : note.velocity < 96 ? 3 : 2
        let (root, url) = nearest(layers[wanted] ?? layers[5]!, to: note.pitch)
        var trigger = Trigger(beat: note.beat, length: note.length, velocity: note.velocity, sample: sample(url))
        trigger.semitones = Double(note.pitch - root)
        trigger.level = -24
        trigger.release = 0.35
        trigger.pan = 35
        vary(&trigger, &random, cents: 2, skip: 0)
        return trigger
    }
}

/// Vibraphone: VCSL, soft mallets, motor off. Its file names are an octave under the sound. The
/// louder of its two layers is the clean one; a softer stroke is that take, darker.
func vibesTriggers(_ notes: [Note], _ tools: Tools) -> [Trigger] {
    let folder = tools.samples.appendingPathComponent("vcsl/Idiophones/Struck Idiophones/Vibraphone/Soft Mallets")
    let roots: [(Int, URL)] = files(folder).filter { $0.lastPathComponent.contains("_v2_") }.compactMap { url in
        let parts = url.lastPathComponent.split(separator: "_")
        return parts.count > 2 ? pitch(named: String(parts[2])).map { ($0 + 12, url) } : nil
    }
    guard !roots.isEmpty else { fail("no vibraphone samples") }
    var random = Seeded(113)
    return notes.map { note in
        let (root, url) = nearest(roots, to: note.pitch)
        var trigger = Trigger(beat: note.beat, length: note.length, velocity: note.velocity, sample: sample(url))
        trigger.semitones = Double(note.pitch - root)
        trigger.level = -24
        trigger.cutoff = 2200
        trigger.cutoffTrack = 3600
        // The damper bar comes down.
        trigger.release = 0.3
        trigger.pan = -40
        vary(&trigger, &random, cents: 0, filterCents: 80, skip: 0)
        return trigger
    }
}

func triggers(for part: Part, _ tools: Tools) -> [Trigger] {
    switch part.name {
    case "guitar": return guitarTriggers(part.notes, tools)
    case "bass": return bassTriggers(part.notes, tools)
    case "brushes": return brushesTriggers(part.notes, tools)
    case "rhodes": return rhodesTriggers(part.notes, tools)
    case "vibes": return vibesTriggers(part.notes, tools)
    default: fail("no sampler for \(part.name)")
    }
}

// MARK: - As heard

/// The haptics play the bass's notes and the brush taps that answer the guitar (`sideStick`).
/// A touch must land where the ear hears the note: at the peak of its attack in the audio, which
/// comes after the note-on (a bass string speaks 10 to 30 ms after the finger moves). So those
/// notes are exported with the time and the strength measured from the render.
func isFelt(_ note: Note, in part: String) -> Bool {
    !note.texture && (part == "bass" || (part == "brushes" && note.drum == "sideStick"))
}
/// A touch and the attack it follows may be this far apart.
let feltTolerance = 0.005
/// An attack is placed where its sharpness first comes within this share of its peak.
let attackFront: Float = 0.9

/// How sharp the sound is, sample by sample: the mean square of its first difference (which
/// leaves a ringing string out and keeps a pluck or a tap) over 3 ms, then held at its largest
/// value of the last 20 ms. A low string's wave is sharp once a period (18 ms for the lowest
/// bass note); the hold keeps that ripple from looking like new attacks, and leaves a climb
/// where it is.
func sharpness(_ mono: [Float], rate: Double = sampleRate) -> [Float] {
    let n = mono.count, window = max(2, Int(0.003 * rate)), hold = Int(0.020 * rate)
    var prefix = [Double](repeating: 0, count: n + 1)
    var last: Float = 0
    for i in 0 ..< n {
        let d = Double(mono[i] - last)
        last = mono[i]
        prefix[i + 1] = prefix[i] + d * d
    }
    var out = [Float](repeating: 0, count: n)
    // A sliding maximum: the indices of values that can still be the largest, in falling order.
    var queue = [Int](repeating: 0, count: n), head = 0, tail = 0
    var raw = [Float](repeating: 0, count: n)
    for i in 0 ..< n {
        let from = max(0, i - window / 2), to = min(n, i + window / 2)
        raw[i] = Float((prefix[to] - prefix[from]) / Double(window))
        while tail > head, raw[queue[tail - 1]] <= raw[i] { tail -= 1 }
        queue[tail] = i; tail += 1
        if queue[head] <= i - hold { head += 1 }
        out[i] = raw[queue[head]]
    }
    return out
}
func sharpness(_ audio: Audio) -> [Float] {
    var mono = [Float](repeating: 0, count: audio.count)
    for i in 0 ..< audio.count { mono[i] = (audio.left[i] + audio.right[i]) / 2 }
    return sharpness(mono)
}

/// The attack's peak in `range`: where the sharpness first comes within 90% of its largest value
/// there (the front of the peak, not a ripple on top of it).
func attackPeak(_ sharp: [Float], in range: Range<Int>) -> Int {
    var top = range.lowerBound
    for i in range where sharp[i] > sharp[top] { top = i }
    var at = top
    while at > range.lowerBound, sharp[at - 1] >= sharp[top] * attackFront { at -= 1 }
    return at
}

/// The lowest sharpness in the 40 ms before `frame`, looked at every millisecond.
func valley(_ sharp: [Float], before frame: Int) -> Float {
    let step = Int(sampleRate / 1000)
    var lowest = Float.infinity
    for back in 0 ... 40 where frame - back * step >= 0 && frame - back * step < sharp.count { lowest = min(lowest, sharp[frame - back * step]) }
    return lowest
}

/// Every plain attack in `range`, found with no help from the score: the sharpness climbs to
/// four times its lowest value of the 40 ms before (a string's ring only falls; a pluck or a
/// tap climbs), and to at least `floor` (a quarter of a middling note's attack: a ringing
/// string's own ripple is far under that). Climbs closer than 250 ms are one attack (a finger's
/// noise, its pluck, the string's first buzz; the closest felt notes are an eighth, 312 ms, apart). It misses a soft note played into a ringing one; it does not find
/// attacks that are not there.
func attacks(_ sharp: [Float], in range: Range<Int>, floor: Float) -> [Int] {
    let step = Int(sampleRate / 1000), reach = Int(0.06 * sampleRate), merge = 250
    var found: [Int] = []
    var i = range.lowerBound
    while i < range.upperBound {
        if sharp[i] > floor, sharp[i] > 4 * valley(sharp, before: i - 4 * step) {
            found.append(attackPeak(sharp, in: i ..< min(sharp.count, i + reach)))
            i += merge * step
        } else {
            i += step
        }
    }
    return found
}

/// Measures a part's felt notes in a render of those notes alone (three passes; the middle one
/// counts). Each note's `heard` time is its attack's peak in the audio, looked for from 10 ms
/// before its note-on to 30 ms after; its `heardVelocity` is its strength there. A soft note
/// played into a ringing one shows no climb of its own: it keeps its note-on, where the sampler
/// put its sample's own attack. Then every attack found without the score must belong to a felt
/// note (none is left for the haptics to miss). Returns how far those attacks are from the
/// notes' times, in ms, how many there were, and how many notes kept their note-on.
func hear(_ part: inout Part, in solo: Audio) -> (median: Double, max: Double, found: Int, kept: Int, apart: Int) {
    let sharp = sharpness(solo)
    let felt = part.notes.indices.filter { isFelt(part.notes[$0], in: part.name) }.sorted { part.notes[$0].beat < part.notes[$1].beat }
    let before = Int(0.010 * sampleRate), after = Int(0.030 * sampleRate)
    var kept = 0
    let ons = felt.map { loopFrames + Int((part.notes[$0].beat * Double(beatFrames)).rounded()) }
    var frames: [Int] = [], peaks: [Double] = [], tops: [Float] = []
    for (order, index) in felt.enumerated() {
        let on = ons[order]
        let next = order + 1 < ons.count ? ons[order + 1] : ons[0] + loopFrames
        let range = on - before ..< min(on + after, next - before)
        var at = attackPeak(sharp, in: range)
        let top = sharp[range].max() ?? 0
        guard top > 0 else { fail("\(part.name): the note at beat \(fmt(part.notes[index].beat, 3)) is silent") }
        if top <= 2.5 * valley(sharp, before: on - before) { at = on; kept += 1 }
        frames.append(at)
        tops.append(top)
        var peak: Float = 0
        for i in at ..< min(solo.count, at + Int(0.03 * sampleRate)) { peak = max(peak, abs(solo.left[i] + solo.right[i]) / 2) }
        peaks.append(Double(peak))
    }
    // The sampler's gain is the velocity squared: the strength heard, as a velocity, with the
    // voice's middle note left where it was played.
    let middlePeak = peaks.sorted()[peaks.count / 2]
    let middleVelocity = Double(felt.map { part.notes[$0].velocity }.sorted()[felt.count / 2])
    for (order, index) in felt.enumerated() {
        var beat = Double(frames[order] - loopFrames) / Double(beatFrames)
        if beat < 0 { beat += Double(loopBeats) }
        if beat >= Double(loopBeats) { beat -= Double(loopBeats) }
        part.notes[index].heard = beat
        part.notes[index].heardVelocity = min(127, max(1, Int((middleVelocity * (peaks[order] / max(middlePeak, 1e-9)).squareRoot()).rounded())))
    }
    // The attacks found without the score, over one pass: each is a felt note's.
    let found = attacks(sharp, in: loopFrames ..< 2 * loopFrames, floor: tops.sorted()[tops.count / 2] / 4)
    var errors: [Double] = []
    for frame in found {
        let nearest = frames.map { min(abs($0 - frame), abs($0 - loopFrames - frame), abs($0 + loopFrames - frame)) }.min() ?? Int.max
        let error = Double(nearest) / sampleRate
        if error > 0.1 { fail("\(part.name): an attack at beat \(fmt(Double(frame - loopFrames) / Double(beatFrames), 3)) has no note for the haptics") }
        errors.append(error * 1000)
    }
    errors.sort()
    return (errors.isEmpty ? 0 : errors[errors.count / 2], errors.last ?? 0, found.count, kept, errors.filter { $0 > feltTolerance * 1000 }.count)
}

// MARK: - Rendering with sfizz

/// Plays triggers through sfizz: writes SFZ files with one region per different sound (a key
/// each, at most `keysPerFile` a file), a MIDI file for each, renders and sums them. Triggers
/// that cut each other off share a file.
func play(_ triggers: [Trigger], name: String, passes: Int, passBeats: Int, tailBeats: Int, _ tools: Tools) -> Audio {
    let keysPerFile = 120, firstKey = 4
    struct Bank {
        var regions: [String: Int] = [:]
        var order: [String] = []
        var notes: [KeyNote] = []
        /// A voice has a file to itself.
        var choke: Int?
    }
    var banks: [Bank] = []
    var links: [String: String] = [:]
    func link(_ sample: Sample) -> String {
        if let known = links[sample.url.path] { return known }
        // A plain name in the temp folder: no spaces or commas for the SFZ file to trip on.
        let file = "\(name)-s\(links.count).\(sample.url.pathExtension)"
        do { try FileManager.default.createSymbolicLink(at: tools.temp.appendingPathComponent(file), withDestinationURL: sample.url) } catch {
            fail("cannot link \(sample.url.path): \(error)")
        }
        links[sample.url.path] = file
        return file
    }
    for trigger in triggers.sorted(by: { $0.beat < $1.beat }) {
        let region = trigger.region(file: link(trigger.sample))
        var index: Int?
        if let choke = trigger.choke {
            index = banks.firstIndex { $0.choke == choke }
            if let found = index, banks[found].regions[region] == nil, banks[found].regions.count >= keysPerFile {
                fail("\(name): more than \(keysPerFile) different sounds in one voice")
            }
        } else {
            index = banks.firstIndex { $0.choke == nil && $0.regions[region] != nil }
                ?? banks.firstIndex { $0.choke == nil && $0.regions.count < keysPerFile }
        }
        if index == nil { banks.append(Bank(choke: trigger.choke)); index = banks.count - 1 }
        let bank = index!
        if banks[bank].regions[region] == nil {
            banks[bank].regions[region] = firstKey + banks[bank].regions.count
            banks[bank].order.append(region)
        }
        // The note-on comes before the attack by the sample's own lead-in.
        let lead = trigger.leadIn / 60 * bpm
        banks[bank].notes.append(KeyNote(beat: trigger.beat - lead, key: banks[bank].regions[region]!, velocity: min(127, max(1, trigger.velocity)), length: trigger.length + lead))
    }
    let frames = Int((Double(passes * passBeats + tailBeats) * Double(beatFrames)).rounded())
    var out = Audio(silence: frames)
    for (number, var bank) in banks.enumerated() {
        // A key sounds one note at a time: a note ends before the next one on its key begins,
        // around the loop too.
        bank.notes.sort { ($0.key, $0.beat) < ($1.key, $1.beat) }
        let gap = 8 / Double(renderPPQ)
        for i in bank.notes.indices {
            var next: Double?
            if i + 1 < bank.notes.count, bank.notes[i + 1].key == bank.notes[i].key {
                next = bank.notes[i + 1].beat
            } else if passes > 1, let first = bank.notes.first(where: { $0.key == bank.notes[i].key }) {
                next = first.beat + Double(passBeats)
            }
            if let next, bank.notes[i].beat + bank.notes[i].length > next - gap { bank.notes[i].length = max(gap, next - gap - bank.notes[i].beat) }
        }
        let stem = "\(name)-\(number)"
        let sfz = tools.temp.appendingPathComponent(stem + ".sfz"), midi = tools.temp.appendingPathComponent(stem + ".mid")
        let wav = tools.temp.appendingPathComponent(stem + ".wav")
        var text = "<global> amp_veltrack=100\n"
        for region in bank.order { text += "<region> key=\(bank.regions[region]!) \(region)\n" }
        do {
            try text.write(to: sfz, atomically: true, encoding: .utf8)
            try midiFile(bank.notes, passes: passes, passBeats: passBeats, tailBeats: tailBeats).write(to: midi)
        } catch { fail("cannot write \(stem): \(error)") }
        let status = run(tools.sfizz, ["--sfz", sfz.path, "--midi", midi.path, "--wav", wav.path, "-s", "\(Int(sampleRate))", "-b", "256", "-p", "128", "-q", "8", "--use-eot"])
        guard status == 0, FileManager.default.fileExists(atPath: wav.path) else { fail("sfizz_render failed for \(stem)") }
        let audio = readAudio(wav)
        guard audio.count >= frames - Int(sampleRate) else { fail("\(stem): the render is too short (\(audio.count) of \(frames) frames)") }
        out.add(audio)
        try? FileManager.default.removeItem(at: wav)
    }
    return out
}

// MARK: - The room, the glue, the warmth

/// Runs audio through Apple's own units offline. A unit's latency is taken out.
func process(_ audio: Audio, through units: [AVAudioUnit]) -> Audio {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    engine.attach(player)
    for unit in units { engine.attach(unit) }
    let latency = Int((units.map { $0.auAudioUnit.latency }.reduce(0, +) * sampleRate).rounded())
    do {
        var last: AVAudioNode = player
        for unit in units { try engine.connectNode(last, to: unit, format: floatFormat); last = unit }
        try engine.connectNode(last, to: engine.mainMixerNode, format: floatFormat)
        try engine.enableManualRenderingMode(.offline, format: floatFormat, maximumFrameCount: 4096)
        try engine.start()
        player.scheduleBuffer(buffer(audio))
        try player.playAudio()
    } catch { fail("offline engine: \(error)") }
    let total = audio.count + latency
    var out = Audio(silence: audio.count)
    let chunk = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
    var done = 0
    while done < total {
        let frames = AVAudioFrameCount(min(4096, total - done))
        guard let status = try? engine.renderOffline(frames, to: chunk), status == .success else { fail("offline render failed") }
        let count = Int(chunk.frameLength)
        for i in 0 ..< count where done + i >= latency {
            out.left[done + i - latency] = chunk.floatChannelData![0][i]
            out.right[done + i - latency] = chunk.floatChannelData![1][i]
        }
        done += count
    }
    player.stop()
    engine.stop()
    return out
}

struct Polish {
    /// High-pass corner in Hz.
    var highPass: Float
    /// A gentle bell: frequency, gain in dB.
    var bell: (Float, Float)?
    /// The room's level under the dry sound, in dB.
    var room: Double
    /// A high shelf: frequency, gain in dB.
    var shelf: (Float, Float)? = nil
    /// Where the player sits: the first reflections off the walls nearest to them, as
    /// (milliseconds, dB, -1 left to 1 right).
    var reflections: [(Double, Double, Double)] = []
    /// The soft saturation's drive: the stem's own peak sits at this point of a tanh curve.
    var warmth = 0.7
}

/// A 1960s combo in a small room: guitar left of center, bass in the middle, brushes right,
/// vibraphone left, Rhodes right (the pans are in the samplers). The reflections follow.
let polishes: [String: Polish] = [
    "guitar": Polish(highPass: 80, bell: (2800, -1.5), room: -15, reflections: [(7, -15, -0.8), (13, -18, 0.6)]),
    // This bass was played very quietly: mostly fundamental, which a phone's speaker cannot
    // play. The bell brings up the string over the body, and it leans a little more on the
    // saturation than the others, for harmonics the speaker can play.
    "bass": Polish(highPass: 40, bell: (700, 2.5), room: -24, reflections: [(11, -20, 0)], warmth: 1.2),
    // The shaker is mostly air above 8 kHz: the shelf keeps it soft on a phone's speaker.
    "brushes": Polish(highPass: 160, bell: (6500, -2), room: -13, shelf: (8500, -4), reflections: [(6, -14, 0.8), (15, -18, -0.5)], warmth: 1.5),
    "rhodes": Polish(highPass: 120, bell: nil, room: -15, reflections: [(8, -16, 0.9), (17, -19, -0.4)]),
    "vibes": Polish(highPass: 180, bell: (3200, -1.5), room: -13, reflections: [(9, -15, -0.9), (16, -18, 0.5)]),
    // A clip lands on top of the band: its peaks lean on the saturation a little more.
    "oneShot": Polish(highPass: 60, bell: nil, room: -13, reflections: [(9, -16, -0.7), (14, -18, 0.7)], warmth: 1.3),
]

func equalizer(_ settings: Polish) -> AVAudioUnitEQ {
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
    return eq
}

/// Apple's dynamics processor, set as gentle glue: a soft knee well under the peaks, slow enough
/// to leave the attacks alone.
func glue() -> AVAudioUnitEffect {
    let unit = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
    ))
    func set(_ parameter: AudioUnitParameterID, _ value: Float) {
        guard AudioUnitSetParameter(unit.audioUnit, parameter, kAudioUnitScope_Global, 0, value, 0) == noErr else { fail("the dynamics processor refused parameter \(parameter)") }
    }
    set(kDynamicsProcessorParam_Threshold, glueThresholdDB)
    set(kDynamicsProcessorParam_HeadRoom, glueHeadRoomDB)
    set(kDynamicsProcessorParam_ExpansionRatio, 1)
    set(kDynamicsProcessorParam_AttackTime, 0.02)
    set(kDynamicsProcessorParam_ReleaseTime, 0.25)
    set(6, 0) // The make-up gain: none. Levels are set from measured loudness afterwards.
    return unit
}
/// Each stem meets the glue at this loudness, so the same settings mean the same for all.
let glueInputLUFS = -20.0
let glueThresholdDB: Float = -19
let glueHeadRoomDB: Float = 14

/// x convolved with h, as long as x. One FFT of the whole signal (vDSP).
func convolve(_ x: [Float], _ h: [Float]) -> [Float] {
    let needed = x.count + h.count
    let log2n = vDSP_Length(max(4, Int(log2(Double(needed)).rounded(.up))))
    let n = 1 << Int(log2n)
    guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { fail("no FFT of 2^\(log2n)") }
    defer { vDSP_destroy_fftsetup(setup) }
    func spectrum(_ signal: [Float]) -> ([Float], [Float]) {
        var real = signal + [Float](repeating: 0, count: n - signal.count)
        var imaginary = [Float](repeating: 0, count: n)
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
            }
        }
        return (real, imaginary)
    }
    var (xr, xi) = spectrum(x)
    var (hr, hi) = spectrum(h)
    var outReal = [Float](repeating: 0, count: n), outImaginary = outReal
    xr.withUnsafeMutableBufferPointer { a in xi.withUnsafeMutableBufferPointer { b in
        hr.withUnsafeMutableBufferPointer { c in hi.withUnsafeMutableBufferPointer { d in
            outReal.withUnsafeMutableBufferPointer { e in outImaginary.withUnsafeMutableBufferPointer { f in
                var first = DSPSplitComplex(realp: a.baseAddress!, imagp: b.baseAddress!)
                var second = DSPSplitComplex(realp: c.baseAddress!, imagp: d.baseAddress!)
                var product = DSPSplitComplex(realp: e.baseAddress!, imagp: f.baseAddress!)
                vDSP_zvmul(&first, 1, &second, 1, &product, 1, vDSP_Length(n), 1)
                vDSP_fft_zip(setup, &product, 1, log2n, FFTDirection(kFFTDirection_Inverse))
            } }
        } }
    } }
    var scale = 1 / Float(n)
    var out = [Float](repeating: 0, count: x.count)
    vDSP_vsmul(outReal, 1, &scale, &out, 1, vDSP_Length(x.count))
    return out
}

/// The room's impulse response at 48 kHz: its silence before the first sound removed, its end
/// faded, and scaled so that a sound and its room are equally loud before the send level.
func loadRoom(_ url: URL) -> Audio {
    guard let file = try? AVAudioFile(forReading: url) else { fail("cannot read the room \(url.path)") }
    let format = file.processingFormat
    guard let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)),
          let converter = AVAudioConverter(from: format, to: floatFormat) else { fail("cannot convert the room") }
    do { try file.read(into: source) } catch { fail("cannot decode the room: \(error)") }
    let capacity = AVAudioFrameCount(Double(file.length) * sampleRate / format.sampleRate) + 4096
    let converted = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: capacity)!
    var given = false
    var error: NSError?
    converter.convert(to: converted, error: &error) { _, status in
        if given { status.pointee = .endOfStream; return nil }
        given = true
        status.pointee = .haveData
        return source
    }
    if let error { fail("cannot resample the room: \(error)") }
    let count = Int(converted.frameLength)
    var room = Audio(left: Array(UnsafeBufferPointer(start: converted.floatChannelData![0], count: count)),
                     right: Array(UnsafeBufferPointer(start: converted.floatChannelData![1], count: count)))
    let peak = Float(room.samplePeak)
    guard peak > 0 else { fail("the room is silent") }
    let first = (0 ..< count).first { abs(room.left[$0]) > peak * 0.01 || abs(room.right[$0]) > peak * 0.01 } ?? 0
    room = room.slice(first ..< count)
    let fade = min(room.count, Int(0.02 * sampleRate))
    for i in 0 ..< fade {
        let g = Float(1 - smoothstep(Double(i) / Double(fade)))
        room.left[room.count - fade + i] *= g; room.right[room.count - fade + i] *= g
    }
    var energy = 0.0
    for i in 0 ..< room.count { energy += Double(room.left[i] * room.left[i] + room.right[i] * room.right[i]) / 2 }
    return room.scaled(1 / energy.squareRoot())
}

/// A stem or a clip, from the sampler to the master: EQ; the player's first reflections and the
/// one room every stem shares (so the stems still sum to the mix); gentle glue; a little
/// saturation. Returns the audio and the glue's largest gain reduction in dB.
func master(_ dry: Audio, _ settings: Polish, room: Audio) -> (Audio, Double) {
    var audio = process(dry, through: [equalizer(settings)])
    // The room hears the player from one place: the stem's sum, sent to both of its sides.
    var mono = [Float](repeating: 0, count: audio.count)
    for i in 0 ..< audio.count { mono[i] = (audio.left[i] + audio.right[i]) / 2 }
    let send = Float(gain(settings.room))
    let wetLeft = convolve(mono, room.left), wetRight = convolve(mono, room.right)
    for (ms, level, side) in settings.reflections {
        let delay = Int(ms / 1000 * sampleRate), g = gain(level)
        let left = Float(g * (1 - max(0, side)) ), right = Float(g * (1 + min(0, side)))
        for i in delay ..< audio.count { audio.left[i] += mono[i - delay] * left; audio.right[i] += mono[i - delay] * right }
    }
    for i in 0 ..< audio.count { audio.left[i] += wetLeft[i] * send; audio.right[i] += wetRight[i] * send }
    // Glue, with every stem at the same loudness going in.
    audio = audio.scaled(gain(glueInputLUFS - integratedLUFS(audio)))
    let before = audio
    audio = process(audio, through: [glue()])
    // The largest reduction: the loudest 50 ms before against the same 50 ms after.
    var reduction = 0.0
    let window = Int(0.05 * sampleRate)
    var at = 0, loudest = (0.0, 0)
    func power(_ a: Audio, _ start: Int) -> Double {
        var sum = 0.0
        for i in start ..< start + window { sum += Double(a.left[i] * a.left[i] + a.right[i] * a.right[i]) }
        return sum
    }
    while at + window <= before.count { let p = power(before, at); if p > loudest.0 { loudest = (p, at) }; at += window }
    if loudest.0 > 0 { reduction = 10 * log10(loudest.0 / max(power(audio, loudest.1), 1e-12)) }
    // Warmth: a tanh curve the stem's peak only leans on.
    let drive = Float(settings.warmth / max(audio.samplePeak, 1e-6))
    for i in 0 ..< audio.count {
        audio.left[i] = tanh(audio.left[i] * drive) / drive
        audio.right[i] = tanh(audio.right[i] * drive) / drive
    }
    return (audio, reduction)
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
        /// The kit's piece, a stable name: shaker, sideStick (the tap that answers the guitar),
        /// brushGhost, brushSwirl, brushTap.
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
    part.notes.filter { !$0.texture }.map { note in
        // `settle` put every onset and length on a tick.
        // A felt note is exported where and as hard as it is heard ("As heard").
        let onset = Int(((note.heard ?? note.beat) * Double(ppq)).rounded()) % (loop ? loopBeats * ppq : Int.max)
        let length = Int((note.length * Double(ppq)).rounded())
        let onsetSamples = Int((Double(onset) * framesPerTick).rounded())
        let lengthSamples = Int((Double(length) * framesPerTick).rounded())
        return ScoreFile.NoteData(
            instrument: part.instrument, pitch: note.pitch, drum: note.drum, velocity: note.heardVelocity ?? note.velocity,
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
        || score.loopBeats != loopBeats || score.loopFrames != loopFrames || score.loopFrames != 1_920_000 {
        miss("score.json's grid is not 48 kHz, 96 BPM, 64 beats, 1 920 000 frames")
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
    print("Lobby scenes (window \(Int(lobbyWindow.lowerBound)) to \(Int(lobbyWindow.upperBound)) LUFS):")
    for (name, _) in lobbyPresence {
        guard let gains = score.scenes[name], gains.count == loops.count else { miss("scene \(name) is missing"); continue }
        if gains.contains(where: { $0 > 1.0001 || $0 < 0 }) { miss("scene \(name): a volume outside 0 to 1") }
        let mix = sceneMix(loops, gains)
        var twice = Audio(silence: mix.count * 2)
        twice.add(mix); twice.add(mix, at: mix.count)
        let loudness = integratedLUFS(twice)
        let peak = truePeakDB(mix, wrap: true)
        print("  \(name): \(fmt(loudness)) LUFS, true peak \(fmt(peak)) dBTP")
        if !lobbyWindow.contains(loudness) { miss("scene \(name) is at \(fmt(loudness)) LUFS") }
        if peak > truePeakLimitDB { miss("scene \(name) peaks at \(fmt(peak)) dBTP") }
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

    // The haptics follow the bass's notes: they must be where the shipped stem's attacks are
    // heard, and the stem must hold no attack without a note. (The brush taps share their stem
    // with the shaker, so they are held in the render, on their own.)
    if let bass = score.stems.first(where: { $0.name == "bass" }) {
        let whole = readAudio(directory.appendingPathComponent(bass.file))
        let sharp = sharpness(whole)
        let window = Int(0.03 * sampleRate)
        var errors: [Double] = []
        var times: [Int] = [], tops: [Float] = []
        for note in bass.notes {
            // The file holds half a second of the loop on each side, so no window leaves it.
            let at = bass.loopStart + note.onsetSamples
            times.append(at)
            guard at - window >= 0, at + window < sharp.count else { miss("bass: a note outside the stem"); continue }
            tops.append(sharp[at - window ..< at + window].max() ?? 0)
            let error = Double(abs(attackPeak(sharp, in: at - window ..< at + window) - at)) / sampleRate
            errors.append(error * 1000)
        }
        let found = tops.isEmpty ? [] : attacks(sharp, in: bass.loopStart ..< bass.loopStart + score.loopFrames, floor: tops.sorted()[tops.count / 2] / 4)
        for frame in found {
            let nearest = times.map { min(abs($0 - frame), abs($0 - score.loopFrames - frame), abs($0 + score.loopFrames - frame)) }.min() ?? Int.max
            if Double(nearest) / sampleRate > 0.1 { miss("bass: an attack at beat \(fmt(Double(frame - bass.loopStart) / Double(score.beatFrames), 3)) of the stem has no note") }
        }
        // In the finished stem a soft note sits in the ring of the one before, the room and the
        // player's noises, so its own peak cannot always be told apart. The whole is held: most
        // notes on their attack and the middle one within 2 ms. A score that is not this audio's
        // (a late stem, grid times) fails. Each note alone is held in the render.
        errors.sort()
        if !errors.isEmpty {
            let close = errors.filter { $0 <= feltTolerance * 1000 }.count
            print("Felt notes against the shipped bass stem: \(close) of \(errors.count) within \(Int(feltTolerance * 1000)) ms of an attack's peak, "
                + "median \(fmt(errors[errors.count / 2], 2)) ms; \(found.count) attacks found without the score, none without a note")
            if errors[errors.count / 2] > 2 || close * 3 < errors.count * 2 { miss("the bass's notes are not where the stem's attacks are") }
        }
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

func writeAuditions(from directory: URL, to folder: URL, against old: URL? = nil) {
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
    // An earlier render's full band, a second of nothing, then this one's.
    if let old {
        let before = loadScore(old)
        let oldLoops = before.stems.map { readAudio(old.appendingPathComponent($0.file)).slice($0.loopStart ..< $0.loopStart + before.loopFrames) }
        guard let oldGains = before.scenes[fullScene], let gains = score.scenes[fullScene] else { fail("no scene \(fullScene)") }
        let first = sceneMix(oldLoops, oldGains), second = sceneMix(loops, gains)
        var both = Audio(silence: first.count + Int(sampleRate) + second.count)
        both.add(first); both.add(second, at: first.count + Int(sampleRate))
        save(both, "ab-old-then-new-\(fullScene)")
    }
}

// MARK: - Render

func render(samples: String, to directory: URL) {
    let library = URL(fileURLWithPath: samples)
    let sfizz = library.appendingPathComponent("sfizz/build/library/bin/sfizz_render").path
    guard FileManager.default.isExecutableFile(atPath: sfizz) else { fail("no sfizz_render at \(sfizz) (scripts/soundtrack-samples.sh builds it)") }
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("plain-soundtrack-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    tempFolder = temp
    defer { try? FileManager.default.removeItem(at: temp); tempFolder = nil }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let tools = Tools(samples: library, sfizz: sfizz, temp: temp)
    let room = loadRoom(library.appendingPathComponent("imreverbs/\(roomName).wav"))
    print("Room: \(roomName), \(fmt(Double(room.count) / sampleRate, 2)) s")

    // Stems: three passes in a row; the middle one is the loop, with the first one's tails in it.
    var parts = [guitarPart(), bassPart(), brushesPart(), rhodesPart(), vibesPart()]
    var loops: [Audio] = []
    var feltReport: [String] = []
    print("Rendering stems:")
    for index in parts.indices {
        let played = triggers(for: parts[index], tools)
        // The notes the haptics follow, alone (the very same samples): where each is heard.
        let felt = played.filter { trigger in trigger.note.map { isFelt(parts[index].notes[$0], in: parts[index].name) } ?? false }
        if !felt.isEmpty {
            let solo = play(felt, name: parts[index].name + "-felt", passes: 3, passBeats: loopBeats, tailBeats: 8, tools)
            let errors = hear(&parts[index], in: solo)
            let notes = parts[index].notes.filter { $0.heard != nil }
            let late = notes.map { note -> Double in
                var beats = note.heard! - note.beat
                if beats > Double(loopBeats) / 2 { beats -= Double(loopBeats) }
                if beats < -Double(loopBeats) / 2 { beats += Double(loopBeats) }
                return beats / msBeats
            }.sorted()
            feltReport.append("  \(parts[index].name): \(notes.count) felt notes, each at its attack's peak: \(fmt(late[late.count / 2])) ms after the note-on at the median "
                + "(\(fmt(late.first!)) to \(fmt(late.last!))), \(errors.kept) with no climb of their own left on their note-on; "
                + "\(errors.found) attacks found without the score, every one a felt note, \(fmt(errors.median, 2)) ms from the note's time at the median, \(fmt(errors.max, 2)) at most (\(errors.apart) over \(Int(feltTolerance * 1000)) ms)")
        }
        let part = parts[index]
        let dry = play(played, name: part.name, passes: 3, passBeats: loopBeats, tailBeats: 8, tools)
        let (wet, reduction) = master(dry.slice(0 ..< 3 * loopFrames), polishes[part.name]!, room: room)
        var loop = wet.slice(loopFrames ..< 2 * loopFrames)
        let third = wet.slice(2 * loopFrames ..< 3 * loopFrames)
        // Is the render periodic? Pass 2 against pass 3.
        var difference = 0.0
        // (Not the last 10 ms: the offline engine's own edge at the end of what it was given.)
        for i in 0 ..< loopFrames - 480 { difference = max(difference, Double(abs(loop.left[i] - third.left[i])), Double(abs(loop.right[i] - third.right[i]))) }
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
            note = "pass 2 against pass 3 differ by \(fmt(relative)) dB (sfizz places a note within a sample): seam crossfaded over 30 ms"
        }
        print("  \(part.name): \(part.notes.filter { !$0.texture }.count) notes, \(played.count) samples played, glue \(fmt(reduction)) dB at most, \(note)")
        loops.append(loop)
    }

    print("Felt notes, as heard:")
    for line in feltReport { print(line) }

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
        let map = (scenePresence + lobbyPresence).first { $0.0 == scene }!.1
        return stemNames.map { map[$0] ?? 0 }
    }
    let overall = gain(fullBandLUFS - loudness(presence(fullScene)))
    balanced = balanced.map { $0.scaled(overall) }
    // Each scene's wanted level for each stem: its presence, raised as a whole when the scene is
    // sparse and would sit under the floor.
    var wanted: [String: [Double]] = [:]
    for (scene, _) in scenePresence {
        let base = presence(scene)
        let level = loudness(base)
        let lift = level < sceneFloorLUFS ? gain(min(6, sceneFloorLUFS - level)) : 1
        wanted[scene] = base.map { $0 * lift }
    }
    // The lobby's scenes sit on their own, lower level.
    for (scene, _) in lobbyPresence {
        let base = presence(scene)
        let scale = gain(lobbyLUFS - loudness(base))
        wanted[scene] = base.map { $0 * scale }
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
        let frames = Int(shot.seconds * sampleRate)
        // Each player from their own place, then the room for all of them at once.
        var dry = Audio(silence: frames)
        for part in shot.parts {
            // Played a beat late and cut back, so a sample's lead-in before the clip's first
            // note is rendered, not lost.
            let late = triggers(for: part, tools).map { trigger -> Trigger in var trigger = trigger; trigger.beat += 1; return trigger }
            let played = play(late, name: "\(shot.name)-\(part.name)", passes: 1, passBeats: 0, tailBeats: Int(shot.seconds * bpm / 60) + 5, tools)
            dry.add(played.slice(beatFrames ..< played.count))
        }
        var (clip, _) = master(dry, polishes["oneShot"]!, room: room)
        // Out to silence over the last 0.4 s.
        let fade = Int(0.4 * sampleRate)
        for i in 0 ..< fade {
            let g = Float(1 - smoothstep(Double(i) / Double(fade - 1)))
            clip.left[frames - fade + i] *= g
            clip.right[frames - fade + i] *= g
        }
        // And in from silence over the first millisecond: a sample's lead-in may not start at zero.
        for i in 0 ..< 48 { let g = Float(i) / 48; clip.left[i] *= g; clip.right[i] *= g }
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

/// Writes the lobby's scenes into a shipped score.json from the shipped stems (no samples
/// needed): each scene's presence, in the full band's balance, scaled onto `lobbyLUFS`.
func writeLobbyScenes(_ directory: URL) {
    var score = loadScore(directory)
    guard let full = score.scenes[fullScene], full.count == score.stems.count else { fail("no scene \(fullScene)") }
    let loops = score.stems.map { readAudio(directory.appendingPathComponent($0.file)).slice($0.loopStart ..< $0.loopStart + score.loopFrames) }
    for (name, map) in lobbyPresence {
        // The full band plays every stem at presence 1, so its volumes are the files' balance.
        let base = score.stems.indices.map { (map[score.stems[$0].name] ?? 0) * full[$0] }
        let mix = sceneMix(loops, base)
        var twice = Audio(silence: mix.count * 2)
        twice.add(mix); twice.add(mix, at: mix.count)
        let scale = gain(lobbyLUFS - integratedLUFS(twice))
        score.scenes[name] = base.map { (($0 * scale) * 10000).rounded() / 10000 }
        print("  \(name): \(score.scenes[name]!)")
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let json = try? encoder.encode(score) else { fail("cannot encode score.json") }
    try? json.write(to: directory.appendingPathComponent("score.json"))
}

// MARK: - Main

let defaultDirectory = "Packages/PlainKit/Sources/Soundtrack/Resources/Soundtrack"
var arguments = Array(CommandLine.arguments.dropFirst())
guard !arguments.isEmpty else { fail("usage: soundtrack render --samples DIR [--out DIR] [--audition DIR] | check [--dir DIR] | lobby [--dir DIR] | audition --to DIR [--dir DIR] [--against OLDDIR]") }
let command = arguments.removeFirst()
var options: [String: String] = [:]
while arguments.count >= 2 {
    options[arguments[0]] = arguments[1]
    arguments.removeFirst(2)
}
switch command {
case "render":
    guard let samples = options["--samples"] else { fail("render needs --samples DIR (see scripts/soundtrack-samples.sh)") }
    let directory = URL(fileURLWithPath: options["--out"] ?? defaultDirectory)
    render(samples: samples, to: directory)
    let passed = check(directory)
    if let folder = options["--audition"] { writeAuditions(from: directory, to: URL(fileURLWithPath: folder)) }
    exit(passed ? 0 : 1)
case "check":
    exit(check(URL(fileURLWithPath: options["--dir"] ?? defaultDirectory)) ? 0 : 1)
case "lobby":
    let directory = URL(fileURLWithPath: options["--dir"] ?? defaultDirectory)
    writeLobbyScenes(directory)
    exit(check(directory) ? 0 : 1)
case "audition":
    guard let folder = options["--to"] else { fail("audition needs --to DIR") }
    writeAuditions(from: URL(fileURLWithPath: options["--dir"] ?? defaultDirectory), to: URL(fileURLWithPath: folder),
                   against: options["--against"].map { URL(fileURLWithPath: $0) })
default:
    fail("unknown command \(command)")
}
