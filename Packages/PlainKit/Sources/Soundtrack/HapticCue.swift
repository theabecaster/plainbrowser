import BrowserCore
import Foundation
import os
import PerfSignposts
import Synchronization
#if os(iOS)
import CoreHaptics
#endif

/// A short figure felt with an animation, outside the music: the launch splash's fold landing
/// and the dive's build-up (docs/decisions.md, "Launch splash: the fold first", "the fold on every splash"). Taps, in
/// seconds from the cue's start; one may have a short dying tail (`Tap.body`), never a held buzz.
public struct HapticCue: Sendable, Equatable {
    public struct Tap: Sendable, Equatable {
        public var time: Double
        public var intensity: Double
        public var sharpness: Double
        /// Seconds of a tail under the tap, full at once and dying away over its own length
        /// (`HapticPattern.Touch.struck`): a thump instead of a click. 0: the tap alone.
        public var body: Double

        public init(time: Double, intensity: Double, sharpness: Double, body: Double = 0) {
            self.time = time
            self.intensity = intensity
            self.sharpness = sharpness
            self.body = body
        }
    }

    /// A name for the signpost and the log.
    public var name: String
    public var taps: [Tap]
    /// Played from its first tap or not at all: a figure that means nothing cut short.
    public var whole: Bool

    public init(_ name: String, taps: [Tap], whole: Bool = false) {
        self.name = name
        self.taps = taps
        self.whole = whole
    }

    /// What is still played when the engine is `late` seconds past the cue's start.
    func left(late: Double) -> HapticPattern {
        if whole && late > 0 { return HapticPattern(touches: []) }
        return pattern.dropping(before: late)
    }

    /// Whether the cue keeps the haptic music's limits: taps at least `introHapticsMinimumGap`
    /// apart (and `after` before the first) and never over another's body, within the motor's full
    /// range, no body longer than `introHapticsMaxContinuous`, and the motor on for at most
    /// `introHapticsMaxDuty` of `introHapticsDutyWindow` (a tap counts as
    /// `introHapticsTransientLength`, one with a longer body as its body).
    public func keepsLimits(after previous: Double? = nil) -> Bool {
        let times = taps.map(\.time)
        guard times == times.sorted() else { return false }
        if let previous, let first = times.first, first - previous < FixedChoices.introHapticsMinimumGap { return false }
        for (a, b) in zip(times, times.dropFirst()) where b - a < FixedChoices.introHapticsMinimumGap { return false }
        for (a, b) in zip(taps, taps.dropFirst()) where b.time - a.time < a.body { return false }
        guard taps.allSatisfy({ (0...FixedChoices.introHapticsMaxContinuous).contains($0.body) }) else { return false }
        guard taps.allSatisfy({ (0...FixedChoices.introHapticsPeakIntensity).contains($0.intensity) && (0...1).contains($0.sharpness) }) else {
            return false
        }
        let on = taps.reduce(0) { $0 + max($1.body, FixedChoices.introHapticsTransientLength) }
        return on <= FixedChoices.introHapticsMaxDuty * FixedChoices.introHapticsDutyWindow
    }

    var pattern: HapticPattern {
        HapticPattern(touches: taps.map {
            .init(time: $0.time, intensity: $0.intensity, sharpness: $0.sharpness, duration: $0.body, decay: $0.body, struck: $0.body > 0)
        })
    }
}

/// Plays the launch splash's `HapticCue`s at their animation's own times, on a haptic engine of its
/// own, off the main thread. The splash is its only user.
///
/// It keeps the haptic music's rules (`HapticCompanion`) but one: the intro's one glyph (off:
/// nothing), no Taptic Engine, Low Power Mode, a hot phone and isolated test runs all mean no taps.
/// Another app's audio or a call does not (owner, 2026-12-24): the opening is felt whatever is
/// heard. The engine plays haptics only and no audio session is set or activated, so it cannot
/// duck, pause or interrupt that audio. iOS may still mute every app's haptics while the
/// microphone is in use, as in a call; nothing here can tell or change that.
///
/// An engine that does not start, or that the system stops or resets, is replaced once
/// (`splashHapticsEngineRestarts`), and what is still to come is sent to the new one. Whatever
/// leaves the opening silent says why in one log line (category `hapticCue`).
///
/// `@unchecked Sendable`: every mutable property is touched only on `queue`.
public final class HapticCuePlayer: @unchecked Sendable {
    /// After the last tap the engine is kept this long, then released.
    static let releaseAfter = 0.3
    private static let log = Logger(subsystem: Signposts.subsystem, category: "hapticCue")

    private let queue = DispatchQueue(label: "dev.plain.hapticCue", qos: .userInitiated)
    #if os(iOS)
    private var engine: CHHapticEngine?
    private var players: [any CHHapticPatternPlayer] = []
    /// Raised with every engine let go, so a late callback of an old one means nothing.
    private var generation = 0
    #endif
    /// Nothing more is played: refused, given up, stopped or done.
    private var stopped = false
    /// The owner has stopped: set at once, on the caller's thread, so nothing still waiting on `queue`
    /// (a cue behind an engine that is slow to start) plays after it.
    private let cancelled = Atomic(false)
    /// Every cue asked for, with its start on the host clock: a new engine gets what is left of them.
    private var asked: [(cue: HapticCue, host: Double)] = []
    /// The last tap's time on the host clock, for the release.
    private var lastTap = 0.0
    /// The owner has sent its last cue: the engine goes once that has played.
    private var finished = false
    private var restarts = 0
    /// A cue, or what was left of it, has gone to an engine.
    private var played = false

    /// Why cues may not play, from what the main actor knows; nil: they may. The device's own answer
    /// (a Taptic Engine) is asked off the main thread when the engine starts.
    static func refusal(mode: HapticCompanion.Mode, on: Bool, lowPower: Bool, hot: Bool) -> String? {
        guard mode == .live || mode == .liveLog else { return "isolated test run" }
        guard on else { return "the music glyph is off" }
        if FixedChoices.introHapticsOffInLowPower, lowPower { return "Low Power Mode" }
        if FixedChoices.introHapticsOffAtSeriousThermal, hot { return "the phone is hot" }
        return nil
    }

    /// What to do about a lost engine.
    enum Recovery: Equatable { case restart, giveUp, nothingLeft }

    /// - Parameters:
    ///   - restarts: how often it was replaced already.
    ///   - suspended: the app itself was suspended: the opening is over.
    ///   - left: a tap is still to come, or a cue still to be asked for.
    static func recovery(restarts: Int, suspended: Bool, left: Bool) -> Recovery {
        guard left else { return .nothingLeft }
        return suspended || restarts >= FixedChoices.splashHapticsEngineRestarts ? .giveUp : .restart
    }

    /// A player whose engine starts now, off the main thread; nil when cues must not play.
    @MainActor
    public static func make(arguments: [String] = ProcessInfo.processInfo.arguments) -> HapticCuePlayer? {
        let process = ProcessInfo.processInfo
        let hot = process.thermalState == .serious || process.thermalState == .critical
        if let why = refusal(
            mode: HapticCompanion.launchMode(arguments: arguments), on: Soundtrack.shared.music != .off,
            lowPower: process.isLowPowerModeEnabled, hot: hot
        ) {
            log.notice("no taps: \(why, privacy: .public)")
            return nil
        }
        let player = HapticCuePlayer()
        player.queue.async { player.startEngine() }
        return player
    }

    private init() {}

    /// Plays `cue` with its time 0 at `host` (seconds on `CACurrentMediaTime()`'s clock, which is
    /// the host clock). Taps whose moment has passed are dropped, never played late.
    /// - Parameter last: the owner's last cue: the engine is released once it has played. Until
    ///   then it is kept however long the next cue takes (or until `stop`).
    public func play(_ cue: HapticCue, atHost host: Double, last: Bool = true) {
        queue.async { [self] in
            guard !stopped else { return }
            asked.append((cue, host))
            lastTap = max(lastTap, host + (cue.taps.last?.time ?? 0))
            if last { finished = true }
            schedule(cue, at: host)
            // Released once the last cue has played, whether or not it had taps left to play.
            if finished { releaseWhenDone() }
        }
    }

    /// Stops what is scheduled and releases the engine, at once. Any thread.
    public func stop() {
        cancelled.store(true, ordering: .releasing)
        queue.async { [self] in
            if tapsLeft { giveUp("the opening ended early") }
            stopped = true
            release()
        }
    }

    private static var now: Double { HostClock.seconds(forTicks: HostClock.now) }

    private var tapsLeft: Bool { !finished || lastTap > Self.now }

    /// Silent from here on, and why: once, in one line.
    private func giveUp(_ why: String) {
        guard !stopped else { return }
        stopped = true
        Self.log.notice("no more taps: \(why, privacy: .public)")
        release()
    }

    private func releaseWhenDone() {
        queue.asyncAfter(deadline: .now() + max(lastTap + Self.releaseAfter - Self.now, 0)) { [self] in
            if !played { giveUp("the engine came too late for every tap") }
            stopped = true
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
        // Started again after the last tap: nothing to start for (`releaseWhenDone` ends it).
        guard !stopped, !cancelled.load(ordering: .acquiring), tapsLeft else { return }
        // Asked here, not on the main thread: a call into the system.
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return giveUp("no Taptic Engine") }
        do {
            // nil and haptics only: the app's audio session is neither set nor activated.
            let engine = try CHHapticEngine(audioSession: nil)
            engine.playsHapticsOnly = true
            engine.isAutoShutdownEnabled = false
            let started = generation
            engine.stoppedHandler = { [weak self] reason in
                self?.queue.async { [weak self] in
                    guard let self, started == generation else { return }
                    engineLost("the system stopped the engine, reason \(reason.rawValue)", suspended: reason == .applicationSuspended)
                }
            }
            engine.resetHandler = { [weak self] in
                self?.queue.async { [weak self] in
                    guard let self, started == generation else { return }
                    engineLost("the haptic server reset")
                }
            }
            guard !cancelled.load(ordering: .acquiring) else { return }
            try engine.start()
            // Stopped meanwhile: `stop`'s own turn on this queue is next and releases it.
            self.engine = engine
        } catch {
            return engineLost("the engine did not start, \(Self.short(error))")
        }
        // Asked for while there was no engine, or lost with the last one.
        for (cue, host) in asked where engine != nil && host + (cue.taps.last?.time ?? 0) > Self.now { schedule(cue, at: host) }
    }

    /// The engine is gone. A new one, once, a moment later; the taps that pass meanwhile are lost.
    private func engineLost(_ why: String, suspended: Bool = false) {
        guard !stopped else { return }
        release()
        switch Self.recovery(restarts: restarts, suspended: suspended, left: tapsLeft) {
        case .nothingLeft:
            if !played { giveUp(why) }
            stopped = true
        case .giveUp: giveUp(why)
        case .restart:
            restarts += 1
            Self.log.notice("\(why, privacy: .public): starting it again")
            queue.asyncAfter(deadline: .now() + FixedChoices.splashHapticsRestartDelay) { [self] in startEngine() }
        }
    }

    private static func short(_ error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }

    private func schedule(_ cue: HapticCue, at host: Double) {
        // No engine yet: `startEngine` sends what was asked for.
        guard !stopped, let engine else { return }
        // Engine time minus host time: three samples, the tightest kept (as the companion does).
        var samples: [HapticClock.Sample] = []
        for _ in 0..<3 {
            let before = HostClock.seconds(forTicks: HostClock.now)
            let time = engine.currentTime
            samples.append((before, time, HostClock.seconds(forTicks: HostClock.now)))
        }
        let start = host + (HapticClock.offset(samples) ?? 0)
        do {
            // Making the player takes time. Past its start by then, Core Haptics would play it at once
            // and every tap late: made again from what is left now.
            while !cancelled.load(ordering: .acquiring) {
                let late = engine.currentTime + FixedChoices.introHapticsLead - start
                let pattern = cue.left(late: late), begin = start + max(late, 0)
                let made = pattern.touches.isEmpty ? nil : try engine.makePlayer(with: pattern.coreHapticsPattern())
                let ahead = begin - engine.currentTime
                if made != nil, ahead <= 0 { continue }
                guard !cancelled.load(ordering: .acquiring) else { return }
                Signposts.signposter.emitEvent(Signposts.hapticCue, "\(cue.name, privacy: .public) \(pattern.touches.count) \(Int((ahead * 1000).rounded()))")
                guard let made else {
                    Self.log.notice("\(cue.name, privacy: .public) not played: \(Int((late * 1000).rounded())) ms late")
                    return
                }
                try made.start(atTime: begin)
                players.append(made)
                played = true
                return
            }
        } catch {
            engineLost("\(cue.name) was refused, \(Self.short(error))")
        }
    }

    private func release() {
        generation += 1
        for player in players { try? player.stop(atTime: CHHapticTimeImmediate) }
        players = []
        guard let engine else { return }
        self.engine = nil
        // Kept until it has stopped, then released with this closure.
        nonisolated(unsafe) let stopping = engine
        engine.stop { _ in _ = stopping }
    }
    #else
    private func startEngine() { stopped = true }
    private func schedule(_ cue: HapticCue, at host: Double) {}
    private func release() {}
    #endif
}
