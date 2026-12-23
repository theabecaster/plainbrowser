import BrowserCore
import Foundation
import PerfSignposts
#if os(iOS)
import AVFAudio
import CoreHaptics
#endif

/// A short figure felt with an animation, outside the music: the launch splash's fold landing
/// and the dive's build-up (docs/decisions.md, "Launch splash: the fold first", "the fold on every splash"). Taps only, in
/// seconds from the cue's start, so it never buzzes.
public struct HapticCue: Sendable, Equatable {
    public struct Tap: Sendable, Equatable {
        public var time: Double
        public var intensity: Double
        public var sharpness: Double

        public init(time: Double, intensity: Double, sharpness: Double) {
            self.time = time
            self.intensity = intensity
            self.sharpness = sharpness
        }
    }

    /// A name for the signpost and the log.
    public var name: String
    public var taps: [Tap]

    public init(_ name: String, taps: [Tap]) {
        self.name = name
        self.taps = taps
    }

    /// Whether the cue keeps the haptic music's limits: taps at least `introHapticsMinimumGap`
    /// apart (and `after` before the first), within the motor's full range, and the motor on for
    /// at most `introHapticsMaxDuty` of `introHapticsDutyWindow` (a tap counts as
    /// `introHapticsTransientLength`).
    public func keepsLimits(after previous: Double? = nil) -> Bool {
        let times = taps.map(\.time)
        guard times == times.sorted() else { return false }
        if let previous, let first = times.first, first - previous < FixedChoices.introHapticsMinimumGap { return false }
        for (a, b) in zip(times, times.dropFirst()) where b - a < FixedChoices.introHapticsMinimumGap { return false }
        guard taps.allSatisfy({ (0...FixedChoices.introHapticsPeakIntensity).contains($0.intensity) && (0...1).contains($0.sharpness) }) else {
            return false
        }
        let on = Double(taps.count) * FixedChoices.introHapticsTransientLength
        return on <= FixedChoices.introHapticsMaxDuty * FixedChoices.introHapticsDutyWindow
    }

    var pattern: HapticPattern {
        HapticPattern(touches: taps.map { HapticPattern.Touch(time: $0.time, intensity: $0.intensity, sharpness: $0.sharpness) })
    }
}

/// Plays `HapticCue`s at their animation's own times, on a haptic engine of its own, off the main
/// thread. It follows the haptic music's rules (`HapticCompanion`): the intro's one glyph (off:
/// nothing), no Taptic Engine, Low Power Mode, a hot phone, another app's audio, and isolated
/// test runs all mean no player. The engine is set up as the companion's is (haptics only, no
/// audio session, stopped by its owner) and is released once the last cue has played.
///
/// `@unchecked Sendable`: every mutable property is touched only on `queue`.
public final class HapticCuePlayer: @unchecked Sendable {
    /// After the last tap the engine is kept this long, then released.
    static let releaseAfter = 0.3

    private let queue = DispatchQueue(label: "dev.plain.hapticCue", qos: .userInitiated)
    #if os(iOS)
    private var engine: CHHapticEngine?
    private var players: [any CHHapticPatternPlayer] = []
    #endif
    private var stopped = false
    /// The engine could not start; `wasStopped`: its owner ended it.
    private var isUnavailable = false
    private var wasStopped = false
    /// The last tap's time on the host clock, for the release.
    private var lastTap = 0.0
    /// The owner has sent its last cue: the engine goes once that has played.
    private var finished = false

    /// Whether cues may play, from what the main actor knows. The device's own answers (a Taptic
    /// Engine, another app's audio) are asked off the main thread when the engine starts.
    static func allowed(mode: HapticCompanion.Mode, on: Bool, lowPower: Bool, hot: Bool) -> Bool {
        guard mode == .live || mode == .liveLog, on else { return false }
        if FixedChoices.introHapticsOffInLowPower, lowPower { return false }
        if FixedChoices.introHapticsOffAtSeriousThermal, hot { return false }
        return true
    }

    /// A player whose engine starts now, off the main thread; nil when cues must not play.
    @MainActor
    public static func make(arguments: [String] = ProcessInfo.processInfo.arguments) -> HapticCuePlayer? {
        let process = ProcessInfo.processInfo
        let hot = process.thermalState == .serious || process.thermalState == .critical
        guard allowed(
            mode: HapticCompanion.launchMode(arguments: arguments), on: Soundtrack.shared.music != .off,
            lowPower: process.isLowPowerModeEnabled, hot: hot
        ) else { return nil }
        let player = HapticCuePlayer()
        player.queue.async { player.startEngine() }
        return player
    }

    private init() {}

    /// Plays `cue` with its time 0 at `host` (seconds on `CACurrentMediaTime()`'s clock, which is
    /// the host clock). Taps whose moment has passed are dropped, never played late.
    /// - Parameter last: the owner's last cue: the engine is released once it has played. Until
    ///   then it is kept however long the next cue takes (or until `stop`).
    /// - Parameter otherwise: for a cue that reports something: called at the first tap's moment
    ///   when this phone's engine cannot play (no engine, another app's audio). Not after `stop`.
    public func play(_ cue: HapticCue, atHost host: Double, last: Bool = true, otherwise: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [self] in
            if isUnavailable, let otherwise {
                let wait = host + (cue.taps.first?.time ?? 0) - HostClock.seconds(forTicks: HostClock.now)
                queue.asyncAfter(deadline: .now() + max(wait, 0)) { [self] in
                    guard !wasStopped else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { otherwise() } }
                }
                return
            }
            if last { finished = true }
            schedule(cue, at: host)
        }
    }

    /// Stops what is scheduled and releases the engine, at once. Any thread.
    public func stop() {
        queue.async { [self] in
            stopped = true
            wasStopped = true
            release()
        }
    }

    #if os(iOS)
    /// The phone check's proof that the haptic engine answers (`HardwareProbe`): one engine started
    /// and stopped, off the main thread. False where there is no haptic hardware (a simulator).
    public nonisolated static func probeEngineStart() -> Bool {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics,
              let engine = try? CHHapticEngine(audioSession: nil) else { return false }
        engine.playsHapticsOnly = true
        do { try engine.start() } catch { return false }
        HardwareProbe.hapticEngineStarts.add(1, ordering: .relaxed)
        engine.stop()
        return true
    }

    private func startEngine() {
        guard !stopped else { return }
        // Asked here, not on the main thread: both are calls into the system.
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics, !AVAudioSession.sharedInstance().isOtherAudioPlaying else {
            stopped = true
            isUnavailable = true
            return
        }
        do {
            let engine = try CHHapticEngine(audioSession: nil)
            engine.playsHapticsOnly = true
            engine.isAutoShutdownEnabled = false
            engine.stoppedHandler = { _ in }
            engine.resetHandler = {}
            try engine.start()
            self.engine = engine
        } catch {
            stopped = true
            isUnavailable = true
        }
    }

    private func schedule(_ cue: HapticCue, at host: Double) {
        guard !stopped, let engine else { return }
        // Released once the last cue has played, whether or not this one had taps left to play.
        defer { if finished { releaseWhenDone() } }
        // Engine time minus host time: three samples, the tightest kept (as the companion does).
        var samples: [HapticClock.Sample] = []
        for _ in 0..<3 {
            let before = HostClock.seconds(forTicks: HostClock.now)
            let time = engine.currentTime
            samples.append((before, time, HostClock.seconds(forTicks: HostClock.now)))
        }
        let start = host + (HapticClock.offset(samples) ?? 0)
        let late = engine.currentTime + FixedChoices.introHapticsLead - start
        let pattern = cue.pattern.dropping(before: late)
        let begin = start + max(late, 0)
        let ahead = Int(((begin - engine.currentTime) * 1000).rounded())
        Signposts.signposter.emitEvent(Signposts.hapticCue, "\(cue.name, privacy: .public) \(pattern.touches.count) \(ahead)")
        guard !pattern.touches.isEmpty, let made = try? engine.makePlayer(with: pattern.coreHapticsPattern()) else { return }
        do {
            try made.start(atTime: begin)
            players.append(made)
        } catch {
            return
        }
        lastTap = max(lastTap, host + (cue.taps.last?.time ?? 0))
    }

    private func releaseWhenDone() {
        let due = lastTap + Self.releaseAfter - HostClock.seconds(forTicks: HostClock.now)
        queue.asyncAfter(deadline: .now() + max(due, 0)) { [self] in release() }
    }

    private func release() {
        for player in players { try? player.stop(atTime: CHHapticTimeImmediate) }
        players = []
        guard let engine else { return }
        self.engine = nil
        // Kept until it has stopped, then released with this closure.
        nonisolated(unsafe) let stopping = engine
        engine.stop { _ in _ = stopping }
    }
    #else
    private func startEngine() {
        stopped = true
        isUnavailable = true
    }
    private func schedule(_ cue: HapticCue, at host: Double) {}
    private func release() {}
    #endif
}
