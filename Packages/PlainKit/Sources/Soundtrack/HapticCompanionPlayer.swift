import BrowserCore
import Foundation
import os
import PerfSignposts
#if os(iOS)
import CoreHaptics
#endif

/// What a haptic engine reports back, from any thread, with the generation it was started as.
enum HapticOutputReport: Sendable, Equatable {
    case started(Int)
    case failed(Int)
    /// Stopped by itself, or reset by the system.
    case stopped(Int)
}

/// What plays the patterns: the Taptic Engine, or a recorder (tests, the simulator). Made and
/// used only on the player's queue.
protocol HapticOutput: AnyObject {
    func startEngine(generation: Int, report: @escaping @Sendable (HapticOutputReport) -> Void)
    /// Starts the pattern at its time and stops the one before it at the same instant.
    /// false: the engine refused it.
    func play(_ segment: HapticSegment) -> Bool
    func setMuted(_ muted: Bool)
    /// The music's fade: applied to what plays now (new patterns carry their own curve).
    func setLevel(_ envelope: HapticEnvelope)
    func stopPlayer()
    func stopEngine()
}

/// Where the companion plays.
struct HapticBackend: Sendable {
    /// Whether this device has a Taptic Engine. Asked once, on the player's queue.
    var supportsHaptics: @Sendable () -> Bool
    var make: @Sendable () -> any HapticOutput

    /// The Taptic Engine. `log`: every call, for the device proofs.
    static func engine(log: (@Sendable (String) -> Void)? = nil) -> HapticBackend {
        #if os(iOS)
        HapticBackend(
            supportsHaptics: { CHHapticEngine.capabilitiesForHardware().supportsHaptics },
            make: { CoreHapticsOutput(log: log) }
        )
        #else
        HapticBackend(supportsHaptics: { false }, make: { RecordingHapticOutput(recording: HapticRecording()) })
        #endif
    }

    /// No engine: every command is kept (tests, UI tests in the simulator).
    static func recording(_ recording: HapticRecording) -> HapticBackend {
        HapticBackend(supportsHaptics: { true }, make: { RecordingHapticOutput(recording: recording) })
    }
}

/// Every command a recording output was given, in order. Any thread.
final class HapticRecording: Sendable {
    enum Entry: Sendable, Equatable {
        case startEngine(Int)
        case play(HapticSegment, muted: Bool)
        case mute(Bool)
        case level(HapticEnvelope)
        case stopPlayer
        case stopEngine
    }

    private let state = OSAllocatedUnfairLock(initialState: [Entry]())
    private let log: (@Sendable (String) -> Void)?

    init(log: (@Sendable (String) -> Void)? = nil) {
        self.log = log
    }

    var entries: [Entry] { state.withLock { $0 } }

    func clear() { state.withLock { $0 = [] } }

    func add(_ entry: Entry) {
        state.withLock { $0.append(entry) }
        guard let log else { return }
        switch entry {
        case .startEngine: log("haptics:engine")
        case let .play(segment, muted): log("haptics:\(segment.kind.rawValue):\(segment.scene):\(segment.pattern.touches.count)\(muted ? ":muted" : "")")
        case let .mute(muted): log(muted ? "haptics:mute" : "haptics:unmute")
        case let .level(envelope): log("haptics:level:\(String(format: "%.2f", envelope.to))")
        case .stopPlayer: log("haptics:stop")
        case .stopEngine: log("haptics:release")
        }
    }
}

final class RecordingHapticOutput: HapticOutput {
    private let recording: HapticRecording
    private var muted = false
    private var running = false

    init(recording: HapticRecording) {
        self.recording = recording
    }

    func startEngine(generation: Int, report: @escaping @Sendable (HapticOutputReport) -> Void) {
        running = true
        recording.add(.startEngine(generation))
        report(.started(generation))
    }

    func play(_ segment: HapticSegment) -> Bool {
        guard running else { return false }
        recording.add(.play(segment, muted: muted))
        return true
    }

    func setMuted(_ muted: Bool) {
        guard muted != self.muted || running else { return }
        self.muted = muted
        recording.add(.mute(muted))
    }

    func setLevel(_ envelope: HapticEnvelope) {
        if running { recording.add(.level(envelope)) }
    }

    func stopPlayer() {
        if running { recording.add(.stopPlayer) }
    }

    func stopEngine() {
        guard running else { return }
        running = false
        recording.add(.stopEngine)
    }
}

/// The two clocks: "The Core Haptics engine time doesn't correlate to time used in media playback
/// classes from other frameworks" (Apple, `CHHapticEngine.currentTime`).
enum HapticClock {
    /// One reading of the engine's clock between two of the host clock, all in seconds.
    typealias Sample = (before: Double, engine: Double, after: Double)

    /// Engine time minus host time, from the sample whose two host readings are closest (the
    /// one least disturbed), taking the engine's reading as the middle of them.
    static func offset(_ samples: [Sample]) -> Double? {
        guard let best = samples.min(by: { $0.after - $0.before < $1.after - $1.before }) else { return nil }
        return best.engine - (best.before + best.after) / 2
    }
}

#if os(iOS)
/// The Taptic Engine: one `CHHapticEngine`, haptics only, and one pattern player at a time.
/// Nothing here is Sendable and nothing leaves the player's queue; the engine's handlers only
/// send a report.
final class CoreHapticsOutput: HapticOutput {
    private let log: (@Sendable (String) -> Void)?
    private var engine: CHHapticEngine?
    private var player: (any CHHapticAdvancedPatternPlayer)?
    /// Patterns that were replaced and play on until their stop time (the engine's clock): they
    /// are still muted and stopped with the rest.
    private var retiring: [(player: any CHHapticAdvancedPatternPlayer, until: Double)] = []
    /// After a late swap (the engine's clock): no new touch before this, in this pattern or the
    /// next ones, because the old pattern played past the planned swap.
    private var clearUntil = -Double.infinity
    private var muted = false

    init(log: (@Sendable (String) -> Void)?) {
        self.log = log
    }

    func startEngine(generation: Int, report: @escaping @Sendable (HapticOutputReport) -> Void) {
        stopEngine()
        let interval = Signposts.signposter.beginInterval(Signposts.introHapticsStart)
        do {
            // nil: "when you need the engine only for playing haptics" (Apple). Its stops are its
            // own, never inferred from the soundtrack's session.
            let engine = try CHHapticEngine(audioSession: nil)
            // Ignores audio events and starts haptics sooner.
            engine.playsHapticsOnly = true
            // The companion stops the engine itself, when the run ends.
            engine.isAutoShutdownEnabled = false
            engine.stoppedHandler = { [log] reason in
                log?("engine stopped by the system: \(reason.rawValue)")
                report(.stopped(generation))
            }
            engine.resetHandler = { [log] in
                log?("engine reset")
                report(.stopped(generation))
            }
            self.engine = engine
            log?("engine start \(generation)")
            OwnAudioChanges.mark("haptic engine start")
            engine.start { [log] error in
                Signposts.signposter.endInterval(Signposts.introHapticsStart, interval)
                log?(error.map { "engine start failed: \(SoundtrackTrace.code($0))" } ?? "engine started \(generation)")
                report(error == nil ? .started(generation) : .failed(generation))
            }
        } catch {
            Signposts.signposter.endInterval(Signposts.introHapticsStart, interval)
            log?("engine failed: \(SoundtrackTrace.code(error))")
            report(.failed(generation))
        }
    }

    /// Engine time minus host time, read now: three samples, the tightest kept.
    private func clockOffset(_ engine: CHHapticEngine) -> Double {
        var samples: [HapticClock.Sample] = []
        for _ in 0..<3 {
            let before = HostClock.seconds(forTicks: HostClock.now)
            let time = engine.currentTime
            samples.append((before, time, HostClock.seconds(forTicks: HostClock.now)))
        }
        return HapticClock.offset(samples) ?? 0
    }

    func play(_ segment: HapticSegment) -> Bool {
        guard let engine else { return false }
        do {
            retiring.removeAll { $0.until < engine.currentTime }
            var start = segment.startHost + clockOffset(engine)
            // A late swap a moment ago still keeps its room.
            var pattern = HapticPattern(touches: segment.pattern.touches.filter { start + $0.time >= clearUntil }, level: segment.pattern.level)
            var new = try pattern.touches.isEmpty ? nil : engine.makeAdvancedPlayer(with: pattern.coreHapticsPattern())
            // Read after the pattern was made, just before it is submitted. Its moment has passed
            // (this queue was held up): what is late is dropped, the rest keeps its time.
            // Nothing plays late.
            let late = engine.currentTime - start
            if late > 0 {
                // The old pattern played on past the planned swap, so its last touches are not
                // in the rules' history: new touches keep a pluck's length clear of now, in this
                // pattern and in any that replaces it before then.
                clearUntil = start + late + FixedChoices.introHapticsMaxContinuous
                pattern = HapticPattern(touches: pattern.touches.filter { start + $0.time >= clearUntil }, level: pattern.level).dropping(before: late)
                start += late
                new = try pattern.touches.isEmpty ? nil : engine.makeAdvancedPlayer(with: pattern.coreHapticsPattern())
            }
            let dropped = segment.pattern.touches.count - pattern.touches.count
            if dropped > 0 { Signposts.signposter.emitEvent(Signposts.introHapticsDrop, "\(dropped)") }
            // Before its start is sent: its first touch can never escape a duck or a hold.
            new?.isMuted = muted
            try new?.start(atTime: start)
            // A submitted stop is never moved: the old pattern ends where the new one begins.
            if let old = player {
                try old.stop(atTime: start)
                retiring.append((old, start))
            }
            player = new
            let lead = Int((-late * 1000).rounded())
            Signposts.signposter.emitEvent(
                Signposts.introHapticsSegment,
                "\(segment.kind.rawValue, privacy: .public) \(segment.scene, privacy: .public) \(pattern.touches.count) \(lead)"
            )
            log?("play \(segment.kind.rawValue) \(segment.scene) touches \(pattern.touches.count) lead \(lead) ms muted \(muted) main \(Thread.isMainThread)")
            return true
        } catch {
            log?("play failed: \(SoundtrackTrace.code(error))")
            return false
        }
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        player?.isMuted = muted
        for old in retiring { old.player.isMuted = muted }
        log?(muted ? "mute" : "unmute")
    }

    func setLevel(_ envelope: HapticEnvelope) {
        let points = envelope.points(fromHost: HostClock.seconds(forTicks: HostClock.now))
        guard !points.isEmpty else {
            // Back at full: a flat curve at 1 replaces any fade under way.
            schedule([.init(time: 0, value: 1)])
            return
        }
        schedule(points)
    }

    private func schedule(_ points: [HapticPattern.LevelPoint]) {
        let curve = CHHapticParameterCurve(
            parameterID: .hapticIntensityControl,
            controlPoints: points.map { CHHapticParameterCurve.ControlPoint(relativeTime: $0.time, value: Float($0.value)) },
            relativeTime: 0
        )
        for target in retiring.map(\.player) + (player.map { [$0] } ?? []) {
            try? target.scheduleParameterCurve(curve, atTime: CHHapticTimeImmediate)
        }
        log?("level \(points.last.map { String(format: "%.2f", $0.value) } ?? "1")")
    }

    func stopPlayer() {
        // Every pattern still with the engine, the replaced ones too.
        let all = retiring.map(\.player) + (player.map { [$0] } ?? [])
        retiring = []
        player = nil
        guard !all.isEmpty else { return }
        for player in all {
            player.isMuted = true
            try? player.stop(atTime: CHHapticTimeImmediate)
        }
        log?("stop")
    }

    func stopEngine() {
        stopPlayer()
        guard let engine else { return }
        self.engine = nil
        clearUntil = -.infinity
        // Ours: no report for it.
        engine.stoppedHandler = { _ in }
        engine.resetHandler = {}
        let interval = Signposts.signposter.beginInterval(Signposts.introHapticsStop)
        // Kept until it has stopped, then released with this closure.
        nonisolated(unsafe) let stopping = engine
        OwnAudioChanges.mark("haptic engine stop")
        engine.stop { [log] _ in
            Signposts.signposter.endInterval(Signposts.introHapticsStop, interval)
            log?("engine released")
            _ = stopping
        }
    }
}
#endif

/// Owns the haptic engine and the companion's rules, on its own serial queue: no Core Haptics
/// call ever runs on the main thread. The main actor's `HapticCompanion` and the soundtrack's
/// events only send it messages, which it handles in the order sent.
actor HapticCompanionPlayer {
    enum Message: Sendable {
        /// Find out whether this device can play (the hardware, the score), ahead of a run.
        case prepare
        case event(HapticCompanionRules.Event)
        case report(HapticOutputReport)
        /// Resumes once everything sent before it has been handled (tests).
        case settled(CheckedContinuation<Void, Never>)
    }

    private let queue = DispatchSerialQueue(label: "plain.introHaptics", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let backend: HapticBackend
    /// Nil: the soundtrack's own resources (found on this queue, never on the main thread).
    private let directory: URL?
    private let inbox: AsyncStream<Message>.Continuation
    private let onAvailable: @Sendable (Bool) -> Void

    private var rules = HapticCompanionRules()
    private var output: (any HapticOutput)?
    /// The level as the rules last set it: an output made later starts under it.
    private var muted = false
    private var checked = false

    init(backend: HapticBackend, directory: URL? = nil, inbox: AsyncStream<Message>.Continuation, onAvailable: @escaping @Sendable (Bool) -> Void) {
        self.backend = backend
        self.directory = directory
        self.inbox = inbox
        self.onAvailable = onAvailable
    }

    /// Handles messages until the stream ends (the facade went away): then the engine goes.
    func run(_ messages: AsyncStream<Message>) async {
        defer { output?.stopEngine() }
        for await message in messages {
            switch message {
            case .prepare:
                check()
            case let .event(event):
                check()
                handle(event)
            case let .report(report):
                switch report {
                case let .started(generation): handle(.engineStarted(generation: generation))
                case let .failed(generation): handle(.engineFailed(generation: generation))
                case let .stopped(generation): handle(.engineStopped(generation: generation))
                }
            case let .settled(continuation):
                continuation.resume()
            }
        }
    }

    /// Once: is there a Taptic Engine, and can the notes be read. With neither, nothing else is
    /// ever made.
    private func check() {
        guard !checked else { return }
        checked = true
        guard backend.supportsHaptics(), let directory = directory ?? SoundtrackScore.directory else {
            handle(.capable(false))
            return
        }
        rules.score = try? HapticScore.load(from: directory)
        handle(.capable(rules.score != nil))
    }

    private func handle(_ event: HapticCompanionRules.Event) {
        let now = HostClock.seconds(forTicks: HostClock.now)
        if case let .uiHaptic(at) = event {
            Signposts.signposter.emitEvent(Signposts.introHapticsDuck, "\(String(format: "%.2f", (now - at) * 1000), privacy: .public)")
        }
        let commands = rules.handle(event, now: now)
        if commands.contains(.stopEngine) { SoundtrackTrace.log("haptics stopped after \(event)") }
        for command in commands { perform(command) }
    }

    private func perform(_ command: HapticCompanionRules.Command) {
        switch command {
        case let .startEngine(generation):
            let output = output ?? backend.make()
            if self.output == nil { output.setMuted(muted) }
            self.output = output
            output.startEngine(generation: generation) { [inbox] report in inbox.yield(.report(report)) }
        case let .play(segment):
            if output?.play(segment) != true { handle(.engineFailed(generation: segment.engineGeneration)) }
        case let .mute(muted):
            self.muted = muted
            output?.setMuted(muted)
        case let .level(envelope):
            output?.setLevel(envelope)
        case .stopPlayer:
            output?.stopPlayer()
        case .stopEngine:
            output?.stopEngine()
        case let .wake(wake, after):
            guard after > 0 else {
                // Behind whatever is already waiting: events of one moment make one pattern.
                inbox.yield(.event(.wake(wake)))
                return
            }
            Task { [inbox] in
                try? await Task.sleep(for: .seconds(after))
                inbox.yield(.event(.wake(wake)))
            }
        case let .available(available):
            onAvailable(available)
        }
    }
}
