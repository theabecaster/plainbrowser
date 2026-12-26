import AVFAudio
import BrowserCore
import Foundation
import os
import PerfSignposts

/// What the soundtrack reports, in order, for anything that follows the music (a haptic
/// companion). Every event carries its transport's generation; a follower drops events of a
/// generation it is not following. Beats are counted from the transport's start and are render
/// times (`SoundtrackTimeline`). `scene` and `oneShot` are sent as soon as their beat is chosen,
/// at least the scheduling lead (about 20 to 30 ms) before it.
public enum SoundtrackEvent: Sendable, Equatable {
    /// A transport started, from bar 1.
    case started(SoundtrackTimeline)
    /// The mix moves to a scene (its name in score.json); `atBeat` is where its figure lands,
    /// whether or not one plays.
    case scene(generation: Int, scene: String, atBeat: Double)
    /// A one-shot was scheduled (a stinger, the stamp, the ending). With no audio it is chosen
    /// the same way, so a follower keeps its accents.
    case oneShot(generation: Int, id: Int, clip: String, atBeat: Double, hostTime: UInt64)
    /// One-shots that were cleared before or while they sounded.
    case cancelled(generation: Int, ids: [Int])
    /// The sound is faded down while Plain is not in front (the clock keeps running).
    case ducked(generation: Int, Bool)
    /// The music glyph faded the sound out (true) or back in. The clock keeps running.
    case muted(generation: Int, Bool)
    /// Beat 0's host time, read again from the audio engine's own clock (the players' position):
    /// a late first buffer or a drift moved it. Followers take every later time from it.
    case reanchored(generation: Int, beatZeroHostTime: UInt64)
    /// The first buffer of a transport with sound was rendered, `milliseconds` after its start
    /// was asked for: the fade-in's curve begins there (warm-up hidden in its quiet start).
    case firstBuffer(generation: Int, milliseconds: Int)
    /// The route's output latency changed without a restart.
    case latency(generation: Int, seconds: TimeInterval)
    /// What the intro sounds and feels now: at each run's start and on every change, before the
    /// transport follows it.
    case sound(IntroSound)
    /// An ending was accepted.
    case ending(generation: Int, SoundtrackEnding)
    /// The transport is over. A new `started` may follow (a new timeline).
    case stopped(generation: Int, reason: SoundtrackStopReason)
}

/// Fans the events out to every listener. Any thread.
final class SoundtrackEventHub: Sendable {
    private let listeners = OSAllocatedUnfairLock(initialState: [Int: AsyncStream<SoundtrackEvent>.Continuation]())
    private let nextID = OSAllocatedUnfairLock(initialState: 0)

    func stream() -> AsyncStream<SoundtrackEvent> {
        let id = nextID.withLock { value in value += 1; return value }
        return AsyncStream { continuation in
            listeners.withLock { $0[id] = continuation }
            continuation.onTermination = { [listeners] _ in listeners.withLock { $0[id] = nil } }
        }
    }

    func send(_ event: SoundtrackEvent) {
        let all = listeners.withLock { Array($0.values) }
        for continuation in all { continuation.yield(event) }
    }
}

/// Owns the audio: the rules, the graph, the session and every fade, on its own serial queue so
/// no blocking audio call ever runs on the main thread or the shared pool. The main actor's
/// `Soundtrack` only sends it messages, which it handles in the order sent.
actor SoundtrackPlayer {
    enum Message: Sendable {
        /// Open the files ahead of a run, which takes them over.
        case prepare
        /// A new run: the player looks who else is heard, then begins.
        case begin(run: Int, cue: SoundtrackCue)
        /// Something may have changed who else is heard: look now, and once more when the look is
        /// due (iOS can say so before its own answer has changed).
        case look
        /// The one scheduled look is due.
        case lookDue
        case event(SoundtrackRules.Event)
        /// A stem's queued pass was taken by its player.
        case refill(stem: Int, generation: Int)
        case mediaServicesWereReset
        /// A new route that did not restart the engine can still have a new latency.
        case routeChanged
        /// Read beat 0's place from the audio engine's clock again (after the first buffer, then
        /// once a loop).
        case anchorCheck(generation: Int)
        /// VoiceOver turned on or off (and its state at each run's start): the music sits
        /// under speech while it runs. A level only: it never starts or stops a run.
        case voiceOver(Bool)
    }

    typealias StandIn = @Sendable () -> (otherAudio: Bool, pageSound: Bool)

    /// A running clock, with or without sound.
    private struct Transport {
        var timeline: SoundtrackTimeline
        var graph: SoundtrackGraph?
        var lastStinger: Int64?
        var stingerCount = 0
        /// One-shots that may still sound: id, the frame they end at, and whether a stinger.
        var pending: [(id: Int, end: Int64, stinger: Bool)] = []
        var endInterval: OSSignpostIntervalState?
        /// When the start was asked for; nil once the first buffer was reported.
        var askedAt: ContinuousClock.Instant?

        var generation: Int { timeline.generation }

        /// Where the music clock is: the players' position, or the host clock with no sound (and
        /// in the moment before the players start).
        var frame: Int64 {
            if let frame = graph?.currentFrame { return frame }
            return Int64((timeline.beat(atHostTime: HostClock.now) * 60 / timeline.bpm * SoundtrackGraph.sampleRate).rounded())
        }
    }

    private static let log = Logger(subsystem: Signposts.subsystem, category: "soundtrack")
    private let queue = DispatchSerialQueue(label: "plain.soundtrack", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Nil: the module's own resources (found on this queue, never on the main thread).
    private let directory: URL?
    /// The whole engine runs with its output at zero (UI tests).
    private let silent: Bool
    /// Unit tests: who else is heard, in place of the session. The clock then runs with no engine.
    private let standIn: StandIn?
    private let hub: SoundtrackEventHub
    /// The player's own inbox: what the system and the players report goes through the same
    /// ordered stream as the facade's messages, so nothing overtakes a `begin`.
    private let inbox: AsyncStream<Message>.Continuation
    private let onReadings: @Sendable (IntroSound.Readings) -> Void

    private var rules = SoundtrackRules()
    private var score: SoundtrackScore?
    private var sources: [SoundtrackGraph.Source] = []
    private var clips: [String: AVAudioPCMBuffer] = [:]
    /// The stems are open and the one-shots decoded.
    private var assetsReady = false
    private var transport: Transport?
    /// The mixer's speech level (`Message.voiceOver`), kept for the next graph.
    private var speechLevel: Double = 1
    /// Graphs fading out after a stop, until they are released.
    private var fading: [SoundtrackGraph] = []
    private var isTicking = false
    private var lookScheduled = false
    /// When the answer's reason last changed: a look is due only a whole `soundtrackLook` later.
    private var reasonSince = ContinuousClock.now
    private var nextOneShot = 0
    /// What the followers were last sent, and what the main actor was last told.
    private var sent = IntroSound()
    private var told = IntroSound.Readings()
    private var observers: [any NSObjectProtocol] = []
    #if os(iOS)
    private var callWatch: CallWatch?
    #endif

    init(
        directory: URL? = nil, silent: Bool, standIn: StandIn? = nil, hub: SoundtrackEventHub, inbox: AsyncStream<Message>.Continuation,
        onReadings: @escaping @Sendable (IntroSound.Readings) -> Void
    ) {
        self.inbox = inbox
        self.directory = directory
        self.silent = silent
        self.standIn = standIn
        self.hub = hub
        self.onReadings = onReadings
    }

    /// Handles the facade's messages, in order, until the stream ends (the facade went away):
    /// then whatever sounds is cut and nothing is left listening.
    func run(_ messages: AsyncStream<Message>) async {
        observeSession()
        handle(.device)
        defer {
            handle(.cutAll)
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            #if os(iOS)
            callWatch = nil
            #endif
        }
        for await message in messages {
            switch message {
            case .prepare:
                prepare()
            case let .begin(run, cue):
                look()
                // The run owns the files from here: they close when it ends.
                handle(.begin(run: run, cue: cue))
            case .look:
                look()
                scheduleLook()
            case .lookDue:
                // Only the scheduled look clears its flag: an immediate one never starts a second
                // chain.
                lookScheduled = false
                look(due: ContinuousClock.now - reasonSince >= .seconds(FixedChoices.soundtrackLook))
            case let .event(event):
                // What ends a call or an interruption may start the sound: never over someone
                // else's, which can have begun unheard meanwhile.
                switch event {
                case .call(false), .interrupted(false), .active(true), .foreground(true): if rules.answer.waits { look() }
                default: break
                }
                handle(event)
            case let .refill(stem, generation):
                refill(stem: stem, generation: generation)
            case .mediaServicesWereReset:
                mediaServicesWereReset()
            case .routeChanged:
                latencyMayHaveChanged()
            case let .anchorCheck(generation):
                checkAnchor(generation)
            case let .voiceOver(running):
                voiceOver(running)
            }
        }
    }

    private func handle(_ event: SoundtrackRules.Event) {
        let wasIdle = rules.phase == .idle
        let commands = rules.handle(event)
        // First, so a follower knows why the transport starts or stops.
        let answer = rules.answer
        var begins = false
        if case .begin = event { begins = true }
        if begins || answer != sent {
            if answer.reason != sent.reason { reasonSince = .now }
            sent = answer
            hub.send(.sound(answer))
        }
        for command in commands { perform(command) }
        // Nothing plays and nothing fades: the files close. (Not between `prepare` and the run
        // it was for, when nothing has begun yet.)
        if !(wasIdle && rules.phase == .idle) || event == .cutAll { releaseAssetsIfIdle() }
        if rules.readings != told {
            if rules.answer != IntroSound.decide(told) { log(rules.answer, after: event) }
            told = rules.readings
            onReadings(told)
        }
        if rules.answer.waits { scheduleLook() }
    }

    // MARK: Who else is heard

    private func look(due: Bool = false) {
        let heard = standIn?() ?? (otherAudio: otherAudioIsPlaying, pageSound: PageAudio.isHeard || isRecording)
        handle(.look(otherAudio: heard.otherAudio, pageSound: heard.pageSound, due: due))
    }

    private func scheduleLook() {
        guard !lookScheduled, rules.phase != .idle, rules.readings.foreground else { return }
        lookScheduled = true
        Task { [inbox] in
            try? await Task.sleep(for: .seconds(FixedChoices.soundtrackLook))
            inbox.yield(.lookDue)
        }
    }

    /// One line for every change of what an intro sounds and feels, in every build: a silent start
    /// says why. Nothing about the user or their audio but that there is some.
    private func log(_ answer: IntroSound, after event: SoundtrackRules.Event) {
        let line = "sound \(answer.sound) haptics \(answer.haptics) button \(answer.button) reason \(answer.reason?.rawValue ?? "none")"
        Self.log.notice("\(line, privacy: .public)")
        SoundtrackTrace.log("\(line) after \(event) \(sessionTrace)")
    }

    /// The session as the trace shows it.
    private var sessionTrace: String {
        #if os(iOS) && DEBUG
        guard SoundtrackTrace.isOn else { return "" }
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
        return "hint=\(session.secondaryAudioShouldBeSilencedHint) other=\(session.isOtherAudioPlaying) category=\(session.category.rawValue) options=\(session.categoryOptions.rawValue) route=\(route)"
        #else
        return ""
        #endif
    }

    // MARK: Preparing

    /// Reads the manifest (kept once read), opens the stems and decodes the one-shots.
    private func prepare() {
        guard let directory = directory ?? SoundtrackScore.directory else { return }
        if score == nil { score = try? SoundtrackScore.load(from: directory) }
        guard let score, !assetsReady else { return }
        do {
            sources = try SoundtrackGraph.sources(for: score, in: directory)
            clips = try SoundtrackGraph.clips(for: score, in: directory)
            assetsReady = true
        } catch {
            releaseAssets()
        }
    }

    /// Closes the stem files and frees the one-shots once nothing plays or fades any more. The
    /// next run opens them again.
    private func releaseAssetsIfIdle() {
        guard transport == nil, fading.isEmpty else { return }
        releaseAssets()
    }

    private func releaseAssets() {
        sources = []
        clips = [:]
        assetsReady = false
    }

    // MARK: Commands

    private func perform(_ command: SoundtrackRules.Command) {
        switch command {
        case let .start(generation, cue, ducked): start(generation: generation, cue: cue, ducked: ducked)
        case let .mute(muted): mute(muted)
        case let .scene(cue): scene(cue)
        case .accent(.stamp): stamp()
        case let .duck(ducked): duck(ducked)
        case let .finish(ending): finish(ending)
        case let .stop(reason, fade): stop(reason, fade)
        }
    }

    private func frames(_ seconds: Double) -> Int64 { Int64((seconds * SoundtrackGraph.sampleRate).rounded()) }

    private func start(generation: Int, cue: SoundtrackCue, ducked: Bool) {
        let interval = Signposts.signposter.beginInterval(Signposts.soundtrackStart)
        let askedAt = ContinuousClock.now
        defer { Signposts.signposter.endInterval(Signposts.soundtrackStart, interval) }
        prepare()
        guard let score else {
            // No files: nothing to play and no clock to follow.
            handle(.failed(generation: generation))
            return
        }
        var startHost = HostClock.now &+ UInt64(HostClock.ticks(forSeconds: leadSeconds))
        var graph: SoundtrackGraph?
        if standIn == nil {
            do {
                guard assetsReady else { throw CocoaError(.fileReadUnknown) }
                try takeSession()
                let made = try SoundtrackGraph(
                    sources: sources, clips: clips, silent: silent,
                    onPassConsumed: { [inbox] stem in inbox.yield(.refill(stem: stem, generation: generation)) },
                    onConfigurationChange: { [inbox] in inbox.yield(.event(.configurationChanged(generation: generation))) }
                )
                made.setScene(score.gains(forScene: cue.scene), at: 0, over: 0)
                // From the first rendered sample (frame 0 of the music clock), so a late first
                // buffer only delays the quiet start of the curve: never a jump.
                made.setStemLevel(1, at: 0, over: frames(FixedChoices.soundtrackFadeIn), curve: .equalPower)
                made.setDuck(ducked ? 0 : 1, at: 0, over: 0)
                made.setSpeech(speechLevel, at: 0, over: 0)
                // Beat 0 is set once the engine runs, a little ahead of that moment.
                startHost = try made.start(lead: FixedChoices.soundtrackStartLead)
                graph = made
            } catch {
                handle(.failed(generation: generation))
                return
            }
        }
        let timeline = SoundtrackTimeline(
            generation: generation, beatZeroHostTime: startHost, bpm: score.bpm, loopBeats: score.loopBeats,
            outputLatency: graph == nil ? 0 : outputLatency
        )
        transport = Transport(timeline: timeline, graph: graph, askedAt: graph == nil ? nil : askedAt)
        hub.send(.started(timeline))
        hub.send(.scene(generation: generation, scene: cue.scene, atBeat: 0))
        if ducked { hub.send(.ducked(generation: generation, true)) }
        tick()
    }

    /// A slide change: the mix starts to move now; its figure lands on the next eighth note.
    private func scene(_ cue: SoundtrackCue) {
        guard let score, var transport else { return }
        let now = transport.frame
        let target = SoundtrackMath.nextGridFrame(after: now, lead: frames(leadSeconds), grid: Int64(score.beatFrames / 2))
        let gap = Int64(FixedChoices.soundtrackStingerGapBeats * Double(score.beatFrames))
        let plays = !score.stingers.isEmpty && SoundtrackMath.playsStinger(at: target, lastStinger: transport.lastStinger, gap: gap)
        transport.graph?.setScene(score.gains(forScene: cue.scene), at: now, over: frames(FixedChoices.soundtrackSceneFade))
        hub.send(.scene(generation: transport.generation, scene: cue.scene, atBeat: Double(target) / Double(score.beatFrames)))
        if plays {
            let name = score.stingers[transport.stingerCount % score.stingers.count]
            let voice: SoundtrackGraph.Voice = transport.stingerCount % 2 == 0 ? .stingerA : .stingerB
            transport.stingerCount += 1
            transport.lastStinger = target
            oneShot(name, on: voice, at: target, stinger: true, in: &transport)
        }
        let delay = plays ? "\(Int((Double(target - now) / SoundtrackGraph.sampleRate * 1000).rounded()))" : "none"
        Signposts.signposter.emitEvent(Signposts.soundtrackScene, "\(cue.scene, privacy: .public) \(delay, privacy: .public)")
        self.transport = transport
        tick()
    }

    /// The stamp lands at once: one note is free of the grid.
    private func stamp() {
        guard var transport else { return }
        oneShot(SoundtrackScore.stampClip, on: .stamp, at: transport.frame + frames(leadSeconds), stinger: false, in: &transport)
        self.transport = transport
    }

    private func oneShot(_ name: String, on voice: SoundtrackGraph.Voice, at frame: Int64, stinger: Bool, in transport: inout Transport) {
        guard let score, let clip = score.clip(name) else { return }
        nextOneShot += 1
        transport.graph?.schedule(clip: name, on: voice, at: frame)
        let now = transport.frame
        transport.pending.removeAll { $0.end <= now }
        transport.pending.append((nextOneShot, frame + Int64(clip.frames), stinger))
        let beat = Double(frame) / Double(score.beatFrames)
        let host = transport.graph?.hostTime(ofFrame: frame) ?? transport.timeline.hostTime(ofBeat: beat)
        hub.send(.oneShot(generation: transport.generation, id: nextOneShot, clip: name, atBeat: beat, hostTime: host))
    }

    private func duck(_ ducked: Bool) {
        guard let transport else { return }
        let seconds = ducked ? FixedChoices.soundtrackDuckFade : FixedChoices.soundtrackReturnFade
        transport.graph?.setDuck(ducked ? 0 : 1, at: transport.frame, over: frames(seconds))
        hub.send(.ducked(generation: transport.generation, ducked))
        tick()
    }

    /// The music button changed while the sound runs: the sound fades out or back in while the
    /// clock runs on. Only the level moves: the session is left as it is.
    private func mute(_ muted: Bool) {
        guard let transport else { return }
        transport.graph?.setMute(muted ? 0 : 1, at: transport.frame, over: frames(muted ? FixedChoices.soundtrackMuteFade : FixedChoices.soundtrackFadeIn))
        hub.send(.muted(generation: transport.generation, muted))
        tick()
    }

    /// VoiceOver came or went: the music moves to its level under speech, or back.
    private func voiceOver(_ running: Bool) {
        let level = running ? FixedChoices.soundtrackVoiceOverLevel : 1
        guard level != speechLevel else { return }
        speechLevel = level
        guard let transport, let graph = transport.graph else { return }
        graph.setSpeech(level, at: transport.frame, over: frames(FixedChoices.soundtrackVoiceOverFade))
        tick()
    }

    /// A resolve or a fade. The stems fade; for a resolve the ending clip lands on the next
    /// eighth note, never sooner than the cut fade, so cleared stingers are gone before it.
    private func finish(_ ending: SoundtrackEnding) {
        guard let score, var transport else {
            // Nothing runs (no manifest): the ending is over as it begins.
            handle(.endingFinished(generation: rules.generation))
            return
        }
        let generation = transport.generation
        let now = transport.frame
        transport.endInterval = Signposts.signposter.beginInterval(Signposts.soundtrackEnd, "\(String(describing: ending), privacy: .public)")
        hub.send(.ending(generation: generation, ending))
        let fade = frames(FixedChoices.soundtrackEndFade), cut = frames(FixedChoices.soundtrackCutFade)
        let resolves = ending == .resolve && score.clip(SoundtrackScore.endingClip) != nil
        // What is cleared: ringing and waiting stingers; for a fade, the stamp too.
        let cleared = transport.pending.filter { $0.end > now && ($0.stinger || !resolves) }
        if !cleared.isEmpty { hub.send(.cancelled(generation: generation, ids: cleared.map(\.id))) }
        transport.pending.removeAll { item in cleared.contains { $0.id == item.id } }
        transport.graph?.setStemLevel(0, at: now, over: fade)
        transport.graph?.clearStingers(at: now, over: resolves ? cut : fade)
        var over = now + fade
        if resolves {
            let target = SoundtrackMath.nextGridFrame(after: now, lead: max(frames(leadSeconds), cut), grid: Int64(score.beatFrames / 2))
            oneShot(SoundtrackScore.endingClip, on: .ending, at: target, stinger: false, in: &transport)
            over = max(over, transport.pending.map(\.end).max() ?? over)
        } else {
            transport.graph?.setAccentLevel(0, at: now, over: fade)
        }
        self.transport = transport
        tick()
        let wait = Double(over - now) / SoundtrackGraph.sampleRate + FixedChoices.soundtrackReleasePadding
        Task {
            try? await Task.sleep(for: .seconds(wait))
            handle(.endingFinished(generation: generation))
        }
    }

    private func stop(_ reason: SoundtrackStopReason, _ fade: SoundtrackRules.Fade) {
        guard let transport else { return }
        self.transport = nil
        let now = transport.frame
        let ids = transport.pending.filter { $0.end > now }.map(\.id)
        if !ids.isEmpty { hub.send(.cancelled(generation: transport.generation, ids: ids)) }
        hub.send(.stopped(generation: transport.generation, reason: reason))
        guard let graph = transport.graph else {
            if let interval = transport.endInterval { Signposts.signposter.endInterval(Signposts.soundtrackEnd, interval) }
            releaseAssetsIfIdle()
            return
        }
        // The sound goes over the fade; then the engine is stopped and released. The session is
        // left as it is: an idle ambient session interrupts nobody, and a cleanup that touched it
        // could undo a session a page took in the meantime.
        let seconds = switch fade {
        case .cut: FixedChoices.soundtrackCutFade
        case .quick: FixedChoices.soundtrackOtherAudioFade
        case .takeover: FixedChoices.soundtrackTakeoverFade
        }
        graph.setCut(0, at: now, over: frames(seconds))
        fading.append(graph)
        tick()
        let interval = transport.endInterval
        Task {
            try? await Task.sleep(for: .seconds(seconds + FixedChoices.soundtrackReleasePadding))
            graph.stop()
            fading.removeAll { $0 === graph }
            if let interval { Signposts.signposter.endInterval(Signposts.soundtrackEnd, interval) }
            releaseAssetsIfIdle()
        }
    }

    /// A stem's queued pass was taken: queue one more, so one to two passes are always ahead.
    private func refill(stem: Int, generation: Int) {
        guard let transport, transport.generation == generation else { return }
        transport.graph?.schedulePass(stem: stem)
    }

    // MARK: Ramps

    /// Steps every moving level each `soundtrackLevelStep` until all have arrived.
    private func tick() {
        guard !isTicking, applyLevels() else { return }
        isTicking = true
        Task {
            while applyLevels() { try? await Task.sleep(for: .seconds(FixedChoices.soundtrackLevelStep)) }
            isTicking = false
        }
    }

    private func applyLevels() -> Bool {
        var moving = false
        // Each step is set for the middle of the time it will hold, which halves its error.
        let half = frames(FixedChoices.soundtrackLevelStep / 2)
        if let transport, let graph = transport.graph {
            moving = graph.applyLevels(at: transport.frame + half)
            if let askedAt = transport.askedAt, graph.currentFrame != nil {
                self.transport?.askedAt = nil
                let ms = Int(((ContinuousClock.now - askedAt) / .milliseconds(1)).rounded())
                SoundtrackTrace.log("first buffer \(ms) ms after the start was asked; the fade-in begins there")
                hub.send(.firstBuffer(generation: transport.generation, milliseconds: ms))
                inbox.yield(.anchorCheck(generation: transport.generation))
            }
        }
        for graph in fading {
            if let frame = graph.currentFrame, graph.applyLevels(at: frame + half) { moving = true }
        }
        return moving
    }

    // MARK: The audio session

    /// How far ahead a one-shot is scheduled: two I/O buffers and a margin, so it is never
    /// asked for a moment that has already been rendered.
    private var leadSeconds: Double {
        #if os(iOS)
        let buffers = AVAudioSession.sharedInstance().ioBufferDuration * 2
        #else
        let buffers = 0.02
        #endif
        return min(FixedChoices.soundtrackCutFade, buffers + FixedChoices.soundtrackSchedulingMargin)
    }

    /// From a buffer's render to the speaker: the route's latency and one I/O buffer. Read
    /// again on every route change (AirPods add 150 to 250 ms).
    private var outputLatency: TimeInterval {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        return session.outputLatency + session.ioBufferDuration
        #else
        return 0
        #endif
    }

    /// iOS reports that another app plays: true for one that streams silence too, and there is no
    /// public way to tell. Only `isOtherAudioPlaying`, not the hint, which can follow Plain's own
    /// changes (its notification is only a reason to look).
    private var otherAudioIsPlaying: Bool {
        #if os(iOS)
        // A run that makes no sound is never in anyone's way.
        guard !silent else { return false }
        return AVAudioSession.sharedInstance().isOtherAudioPlaying
        #else
        return false
        #endif
    }

    /// Dictation has the microphone; the session is its own until it gives it back.
    private var isRecording: Bool {
        #if os(iOS)
        let category = AVAudioSession.sharedInstance().category
        return !silent && (category == .record || category == .playAndRecord)
        #else
        return false
        #endif
    }

    /// Playback mixed with others, always (owner, 2026-12-05: the ringer does not matter): heard
    /// whether the ringer is on or off, mixed with the user's audio, never interrupting or ducking
    /// it. Starting the engine activates the session. Whoever had it before (a chat's video) is
    /// done with it: the music never starts while someone else in Plain is heard. It never
    /// deactivates the session and never puts a category back.
    private func takeSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || session.mode != .default || session.categoryOptions != .mixWithOthers {
            try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
        }
        #endif
    }

    private func observeSession() {
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ body: @escaping @Sendable (Notification) -> Message?) {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [inbox] notification in
                if let message = body(notification) { inbox.yield(message) }
            })
        }
        observe(.NSProcessInfoPowerStateDidChange) { _ in .event(.device) }
        observe(ProcessInfo.thermalStateDidChangeNotification) { _ in .event(.device) }
        // A page, a chat's video or Listen to Page is heard. The looks say when it is over.
        observe(PageAudio.began) { _ in .look }
        #if os(iOS)
        // A run that makes no sound is never in a call's way.
        if !silent { callWatch = CallWatch { [inbox] in inbox.yield(.event(.call($0))) } }
        // Another app's audio may have begun or ended.
        observe(AVAudioSession.silenceSecondaryAudioHintNotification) { _ in .look }
        // iOS 27's lifecycle: the system took the session (a call, Siri, an alarm) ...
        observe(AVAudioSession.didBecomeInactiveNotification) { notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            return context?.source == .system ? .event(.interrupted(true)) : nil
        }
        // ... and says when playing again is right.
        observe(AVAudioSession.resumptionRecommendationNotification) { notification in
            let context = notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            return context?.recommendation == .shouldResume ? .event(.interrupted(false)) : nil
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { _ in .mediaServicesWereReset }
        observe(AVAudioSession.routeChangeNotification) { notification in
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            // Headphones pulled: the sound must not jump to the speaker.
            return raw.flatMap(AVAudioSession.RouteChangeReason.init) == .oldDeviceUnavailable ? .event(.routeLost) : .routeChanged
        }
        #endif
    }

    /// Where the players say beat 0 was rendered, against the timeline's: a difference over half
    /// a millisecond moves the timeline (and every follower) to the engine's clock. Then again
    /// in a loop's time, so nothing accumulates.
    private func checkAnchor(_ generation: Int) {
        guard var transport, transport.generation == generation, let graph = transport.graph else { return }
        if let actual = graph.hostTime(ofFrame: 0) {
            let difference = HostClock.seconds(forTicks: actual) - HostClock.seconds(forTicks: transport.timeline.beatZeroHostTime)
            SoundtrackTrace.log(String(format: "anchor: beat 0 rendered %.2f ms from the timeline", difference * 1000))
            if abs(difference) > 0.0005 {
                transport.timeline.beatZeroHostTime = actual
                self.transport = transport
                hub.send(.reanchored(generation: generation, beatZeroHostTime: actual))
            }
        }
        let loop = Double(transport.timeline.loopBeats) * 60 / transport.timeline.bpm
        Task { [inbox] in
            try? await Task.sleep(for: .seconds(loop))
            inbox.yield(.anchorCheck(generation: generation))
        }
    }

    private func mediaServicesWereReset() {
        guard let transport, transport.graph != nil else { return }
        handle(.failed(generation: transport.generation))
    }

    private func latencyMayHaveChanged() {
        guard var transport, transport.graph != nil else { return }
        let latency = outputLatency
        guard abs(latency - transport.timeline.outputLatency) > 0.001 else { return }
        transport.timeline.outputLatency = latency
        self.transport = transport
        hub.send(.latency(generation: transport.generation, seconds: latency))
    }
}
