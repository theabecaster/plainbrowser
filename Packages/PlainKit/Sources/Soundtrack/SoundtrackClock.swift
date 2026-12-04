import Darwin
import Foundation

/// The music's clock, for anything that follows it (the engine itself, and a haptic companion).
/// Beat 0 is the first downbeat. Times are **render times**: when a beat's samples leave the app.
/// They are heard `outputLatency` later; a follower that wants to land with the sound heard adds it.
public struct SoundtrackTimeline: Sendable, Equatable {
    /// Grows with every start of the transport. A restart (a return from the background, an
    /// interruption ending, a new route) is a new timeline from bar 1, never a continuation.
    public var generation: Int
    /// The host time (`mach_absolute_time` ticks) of beat 0.
    public var beatZeroHostTime: UInt64
    public var bpm: Double
    public var loopBeats: Int
    /// The route's output latency in seconds when the transport started (0 with no audio).
    public var outputLatency: TimeInterval
    /// False while the clock runs with no sound (VoiceOver, an audio failure): followers may
    /// still play.
    public var hasAudio: Bool

    public func hostTime(ofBeat beat: Double) -> UInt64 {
        let ticks = HostClock.ticks(forSeconds: beat * 60 / bpm)
        return ticks >= 0 ? beatZeroHostTime &+ UInt64(ticks) : beatZeroHostTime &- UInt64(-ticks)
    }

    public func beat(atHostTime hostTime: UInt64) -> Double {
        let seconds = hostTime >= beatZeroHostTime
            ? HostClock.seconds(forTicks: hostTime - beatZeroHostTime)
            : -HostClock.seconds(forTicks: beatZeroHostTime - hostTime)
        return seconds * bpm / 60
    }

    /// The position in the loop (0 ..< loopBeats) of a beat counted from the start.
    public func loopBeat(_ beat: Double) -> Double {
        let length = Double(loopBeats)
        let position = beat.truncatingRemainder(dividingBy: length)
        return position < 0 ? position + length : position
    }
}

enum HostClock {
    private static let timebase: (numer: Double, denom: Double) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (Double(info.numer), Double(info.denom))
    }()

    static var now: UInt64 { mach_absolute_time() }

    static func seconds(forTicks ticks: UInt64) -> Double {
        Double(ticks) * timebase.numer / timebase.denom / 1_000_000_000
    }

    static func ticks(forSeconds seconds: Double) -> Int64 {
        Int64((seconds * 1_000_000_000 * timebase.denom / timebase.numer).rounded())
    }
}

/// The scheduler's arithmetic, in frames of the music clock (48 kHz, frame 0 = beat 0).
enum SoundtrackMath {
    /// The first grid line at or after `frame + lead`.
    static func nextGridFrame(after frame: Int64, lead: Int64, grid: Int64) -> Int64 {
        let earliest = frame + lead
        let lines = earliest >= 0 ? (earliest + grid - 1) / grid : -((-earliest) / grid)
        return lines * grid
    }

    /// A stinger plays unless the last one began under `gap` frames before it.
    static func playsStinger(at frame: Int64, lastStinger: Int64?, gap: Int64) -> Bool {
        guard let lastStinger else { return true }
        return frame - lastStinger >= gap
    }

    static func smoothstep(_ t: Double) -> Double {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }
}

/// A level moving from one value to another over a stretch of the music clock.
struct SoundtrackRamp: Sendable, Equatable {
    var from: Double
    var to: Double
    var start: Int64
    var frames: Int64

    init(_ value: Double) {
        from = value; to = value; start = 0; frames = 0
    }

    func value(at frame: Int64) -> Double {
        guard frames > 0, frame < start + frames else { return to }
        guard frame > start else { return from }
        return from + (to - from) * SoundtrackMath.smoothstep(Double(frame - start) / Double(frames))
    }

    func isRunning(at frame: Int64) -> Bool { frames > 0 && frame < start + frames && from != to }

    /// A new target, from wherever the level is now (also in the middle of a ramp).
    mutating func move(to target: Double, at frame: Int64, over frames: Int64) {
        from = value(at: frame)
        to = target
        start = frame
        self.frames = frames
    }
}
