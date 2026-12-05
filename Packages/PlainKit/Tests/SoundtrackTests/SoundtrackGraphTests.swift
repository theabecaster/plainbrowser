import AVFAudio
import Foundation
import os
@testable import Soundtrack
import Testing

/// The real graph, rendered offline from the shipped clips: what the engine would play, sample
/// by sample, with no speaker and no wall clock.
@Suite struct SoundtrackGraphTests {
    /// Passes the players report as taken; the test queues the next ones between render chunks,
    /// as the player does from its queue.
    private final class Consumed: Sendable {
        private let stems = OSAllocatedUnfairLock(initialState: [Int]())
        func add(_ stem: Int) { stems.withLock { $0.append(stem) } }
        func take() -> [Int] { stems.withLock { taken in defer { taken = [] }; return taken } }
    }

    private struct Rendered {
        var left: [Float] = []
        var right: [Float] = []
        /// Passes queued after the first two of each stem.
        var refills = 0
    }

    private let directory: URL
    private let score: SoundtrackScore
    /// 5 ms: the player's tick.
    private let chunk = 240

    init() throws {
        directory = try #require(SoundtrackScore.directory)
        score = try SoundtrackScore.load(from: directory)
    }

    /// Renders `frames` frames in 5 ms chunks. Before each chunk `step` may change levels or
    /// schedule clips (it gets the graph and the chunk's first frame); levels are then applied
    /// for the chunk's middle and taken passes are refilled.
    private func render(
        _ graph: SoundtrackGraph, consumed: Consumed, frames: Int, refill: Bool = true,
        step: (SoundtrackGraph, Int64) -> Void = { _, _ in }
    ) throws -> Rendered {
        var out = Rendered()
        out.left.reserveCapacity(frames)
        out.right.reserveCapacity(frames)
        try graph.start(lead: nil)
        var frame = 0
        while frame < frames {
            step(graph, Int64(frame))
            graph.applyLevels(at: Int64(frame + chunk / 2))
            let count = min(chunk, frames - frame)
            try graph.render(count, left: &out.left, right: &out.right)
            frame += count
            for stem in consumed.take() where refill {
                graph.schedulePass(stem: stem)
                out.refills += 1
            }
        }
        graph.stop()
        return out
    }

    private func fileGraph(_ consumed: Consumed) throws -> SoundtrackGraph {
        try SoundtrackGraph(
            sources: SoundtrackGraph.sources(for: score, in: directory), clips: SoundtrackGraph.clips(for: score, in: directory),
            offline: true, onPassConsumed: { consumed.add($0) }
        )
    }

    /// A stem's loop as one continuous decode of its file: what the engine's passes must equal.
    private func loop(_ stem: SoundtrackScore.Stem) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: directory.appending(path: stem.file))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let range = stem.loopStart ..< stem.loopStart + score.loopFrames
        let left = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))[range])
        let right = file.processingFormat.channelCount > 1
            ? Array(UnsafeBufferPointer(start: buffer.floatChannelData![1], count: Int(buffer.frameLength))[range]) : left
        return (left, right)
    }

    private func clip(_ name: String) throws -> (left: [Float], right: [Float]) {
        let buffer = try #require(try SoundtrackGraph.clips(for: score, in: directory)[name])
        let count = Int(buffer.frameLength)
        return (Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count)),
                Array(UnsafeBufferPointer(start: buffer.floatChannelData![1], count: count)))
    }

    private func peak(_ samples: ArraySlice<Float>) -> Float { samples.reduce(0) { max($0, abs($1)) } }

    @Test func theManifestMatchesTheFiles() throws {
        #expect(score.sampleRate == 48_000 && score.bpm == 96 && score.beatFrames == 30_000)
        #expect(score.loopBeats == 64 && score.loopFrames == 1_920_000)
        #expect(score.stems.map(\.name) == ["guitar", "bass", "brushes", "rhodes", "vibes"])
        for stem in score.stems {
            let file = try AVAudioFile(forReading: directory.appending(path: stem.file))
            #expect(file.processingFormat.sampleRate == 48_000)
            // The loop, with its end before it and its start after it.
            #expect(file.length == AVAudioFramePosition(stem.loopStart * 2 + score.loopFrames))
        }
        for clip in score.oneShots {
            let file = try AVAudioFile(forReading: directory.appending(path: clip.file))
            #expect(file.length == AVAudioFramePosition(clip.frames))
        }
        // Every cue a screen can ask for has a scene, with a volume from 0 to 1 for each stem.
        let cues: [SoundtrackCue] = [.splash, .promise, .inside, .icon, .blocking, .browseForMe, .defaultBrowser, .messages,
                                     .passportHandle, .passportPrint] + (0 ..< 5).map { .update(slide: $0, of: 5) }
        for cue in cues {
            let gains = try #require(score.scenes[cue.scene], "no scene \(cue.scene)")
            #expect(gains.count == score.stems.count && gains.allSatisfy { (0 ... 1).contains($0) } && gains.contains { $0 > 0 })
        }
        #expect(score.stingers.count == 3)
        #expect(score.clip(SoundtrackScore.endingClip) != nil && score.clip(SoundtrackScore.stampClip) != nil)
        // A stinger is shorter than two stinger gaps, so two voices are enough.
        for name in score.stingers { #expect(try #require(score.clip(name)).frames <= 4 * score.beatFrames) }
        #expect(SoundtrackCredits.noticeURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)
    }

    /// The note data other consumers (haptics) read from the same file.
    @Test func theScoreCarriesEveryNote() throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appending(path: "score.json"))) as? [String: Any]
        let stems = try #require(json?["stems"] as? [[String: Any]])
        for stem in stems {
            let notes = try #require(stem["notes"] as? [[String: Any]])
            #expect(notes.count > 10)
            for note in notes {
                let onset = try #require(note["onsetBeats"] as? Double), samples = try #require(note["onsetSamples"] as? Int)
                #expect(onset >= 0 && onset < Double(score.loopBeats) && abs(onset * 30_000 - Double(samples)) <= 1)
                #expect(note["pitch"] is Int && note["velocity"] is Int && note["lengthBeats"] is Double && note["instrument"] is String)
            }
        }
        // The kit names its pieces; the cross-stick is "sideStick".
        let kit = try #require(stems.first { $0["name"] as? String == "brushes" }?["notes"] as? [[String: Any]])
        #expect(kit.allSatisfy { $0["drum"] is String })
        #expect(kit.contains { $0["drum"] as? String == "sideStick" })
        // The ending says where its chord lands.
        let clips = try #require(json?["oneShots"] as? [[String: Any]])
        #expect(clips.first { $0["name"] as? String == "ending" }?["accentBeats"] as? Double == 1)
    }

    /// Five passes of every stem at once: the refill path runs three times per stem, the stems
    /// stay on one clock, and every pass (its seam included) equals a continuous decode.
    @Test func loopsHoldInSyncAndSeamlessly() throws {
        let consumed = Consumed()
        let graph = try fileGraph(consumed)
        graph.setScene([Double](repeating: 1, count: score.stems.count), at: 0, over: 0)
        graph.setStemLevel(1, at: 0, over: 0)
        let passes = 5
        let out = try render(graph, consumed: consumed, frames: passes * score.loopFrames)
        #expect(out.refills >= 3 * score.stems.count)

        var left = [Float](repeating: 0, count: score.loopFrames), right = left
        for stem in score.stems {
            let loop = try loop(stem)
            for i in 0 ..< score.loopFrames { left[i] += loop.left[i]; right[i] += loop.right[i] }
        }
        let level = peak(left[...])
        #expect(level > 0.1)
        var worst: Float = 0, worstSeam: Float = 0
        for pass in 0 ..< passes {
            let base = pass * score.loopFrames
            for i in 0 ..< score.loopFrames {
                let error = max(abs(out.left[base + i] - left[i]), abs(out.right[base + i] - right[i]))
                worst = max(worst, error)
                // The 10 ms on each side of a seam.
                if i < 480 || i >= score.loopFrames - 480 { worstSeam = max(worstSeam, error) }
            }
        }
        // Within -60 dB of the mix's peak everywhere, the seams included: no pass drifts by even
        // a sample (a one-sample slip of this music is far larger), and no seam adds a click.
        #expect(worst < level * 0.001, "passes differ from the file by \(worst) (peak \(level))")
        #expect(worstSeam < level * 0.001, "a seam differs from the file by \(worstSeam)")
    }

    /// A one-shot starts on exactly the frame asked for, and two overlapping stingers both ring.
    @Test func oneShotsLandOnTheirSampleAndOverlap() throws {
        let consumed = Consumed()
        let graph = try fileGraph(consumed)
        let first = try clip(score.stingers[0]), second = try clip(score.stingers[1])
        let firstAt = 45_000, secondAt = 45_000 + 2 * score.beatFrames
        let frames = secondAt + second.left.count + 4_800
        // The stems stay silent (no scene), so only the one-shots are heard.
        let out = try render(graph, consumed: consumed, frames: frames) { graph, frame in
            if frame == 0 {
                graph.schedule(clip: score.stingers[0], on: .stingerA, at: Int64(firstAt))
                graph.schedule(clip: score.stingers[1], on: .stingerB, at: Int64(secondAt))
            }
        }
        #expect(peak(out.left[..<firstAt]) == 0, "sound before the asked frame")
        var worst: Float = 0
        for i in 0 ..< frames {
            var l: Float = 0, r: Float = 0
            if i >= firstAt, i - firstAt < first.left.count { l += first.left[i - firstAt]; r += first.right[i - firstAt] }
            if i >= secondAt, i - secondAt < second.left.count { l += second.left[i - secondAt]; r += second.right[i - secondAt] }
            worst = max(worst, abs(out.left[i] - l), abs(out.right[i] - r))
        }
        #expect(worst < 1e-5, "one-shots differ from their clips by \(worst)")
        // The overlap is real: the first is still ringing when the second starts.
        #expect(peak(first.left[(secondAt - firstAt)...]) > 0.001)
    }

    /// Clearing the stingers (an ending) silences a ringing one and one still waiting: not one
    /// sample of the waiting one is heard.
    @Test func clearedStingersAreSilent() throws {
        let consumed = Consumed()
        let graph = try fileGraph(consumed)
        let cut = Int64(0.06 * 48_000)
        let out = try render(graph, consumed: consumed, frames: 240_000) { graph, frame in
            if frame == 0 {
                graph.schedule(clip: score.stingers[0], on: .stingerA, at: 15_000)
                graph.schedule(clip: score.stingers[1], on: .stingerB, at: 90_000)
            }
            if frame == 48_000 { graph.clearStingers(at: frame, over: cut) }
        }
        #expect(peak(out.left[15_000 ..< 48_000]) > 0.01)
        #expect(peak(out.left[(48_000 + Int(cut) + 480)...]) == 0)
    }

    /// A level ramp is smooth: a tone under a 0.4 s ramp stays within -40 dB (RMS, against the
    /// full-level tone) of the same tone under the ideal ramp. No zipper noise.
    @Test func rampsAddNoZipperNoise() throws {
        let format = SoundtrackGraph.outputFormat
        let tone = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        tone.frameLength = 48_000
        for i in 0 ..< 48_000 {
            let value = Float(0.5 * sin(2 * Double.pi * 1_000 * Double(i) / 48_000))
            tone.floatChannelData![0][i] = value
            tone.floatChannelData![1][i] = value
        }
        let consumed = Consumed()
        let graph = try SoundtrackGraph(sources: [.buffer(tone)], clips: [:], offline: true, onPassConsumed: { consumed.add($0) })
        graph.setScene([1], at: 0, over: 0)
        graph.setStemLevel(1, at: 0, over: 0)
        let start = 24_000, length = Int(0.4 * 48_000)
        let out = try render(graph, consumed: consumed, frames: 72_000) { graph, frame in
            if frame == Int64(start) { graph.setScene([0], at: frame, over: Int64(length)) }
        }
        var ideal = SoundtrackRamp(1)
        ideal.move(to: 0, at: Int64(start), over: Int64(length))
        var error = 0.0, full = 0.0
        for i in start ..< start + length {
            let wanted = Double(tone.floatChannelData![0][i % 48_000]) * ideal.value(at: Int64(i))
            error += pow(Double(out.left[i]) - wanted, 2)
            full += pow(Double(tone.floatChannelData![0][i % 48_000]), 2)
        }
        let decibels = 10 * log10(error / full)
        #expect(decibels < -40, "the ramp's error is \(decibels) dB under the tone")
        // Before the ramp the tone is whole; after it there is nothing.
        #expect(abs(peak(out.left[..<start]) - 0.5) < 0.001)
        #expect(peak(out.left[(start + length + 480)...]) == 0)
    }
}
