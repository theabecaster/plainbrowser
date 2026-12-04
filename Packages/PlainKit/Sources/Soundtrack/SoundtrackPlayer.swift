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
    /// The route's output latency changed without a restart.
    case latency(generation: Int, seconds: TimeInterval)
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
        case prepare
        /// A new run: the player reads whether other audio is playing, then begins.
        case begin(run: Int, cue: SoundtrackCue, pageAudio: Bool)
        /// Plain came back to the front: look again for the user's own audio.
        case recheckOtherAudio
        case event(SoundtrackRules.Event)
    }

    private struct HandedOver: Error {}

    /// A running clock, with or without sound.
    private struct Transport {
        var timeline: SoundtrackTimeline
        var graph: SoundtrackGraph?
        var lastStinger: Int64?
        var stingerCount = 0
        /// One-shots that may still sound: id, the frame they end at, and whether a stinger.
        var pending: [(id: Int, end: Int64, stinger: Bool)] = []
        var endInterval: OSSignpostIntervalState?

        var generation: Int { timeline.generation }

        /// Where the music clock is: the players' position, or the host clock with no sound (and
        /// in the moment before the players start).
        var frame: Int64 {
            if let frame = graph?.currentFrame { return frame }
            return Int64((timeline.beat(atHostTime: HostClock.now) * 60 / timeline.bpm * SoundtrackGraph.sampleRate).rounded())
        }
    }

    private let queue = DispatchSerialQueue(label: "plain.soundtrack", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let directory: URL?
    /// The whole engine runs with its output at zero (UI tests).
    private let silent: Bool
    private let hub: SoundtrackEventHub
    private let onAudibility: @Sendable (SoundtrackAudibility) -> Void

    private var rules = SoundtrackRules()
    private var score: SoundtrackScore?
    private var sources: [SoundtrackGraph.Source] = []
    private var clips: [String: AVAudioPCMBuffer] = [:]
    private var prepared = false
    private var transport: Transport?
    /// Graphs fading out after a stop, until they are released.
    private var fading: [SoundtrackGraph] = []
    private var isTicking = false
    private var nextOneShot = 0
    private var audibility = SoundtrackAudibility.off
    private var setCategory = false
    private var observers: [any NSObjectProtocol] = []

    init(directory: URL?, silent: Bool, hub: SoundtrackEventHub, onAudibility: @escaping @Sendable (SoundtrackAudibility) -> Void) {
        self.directory = directory
        self.silent = silent
        self.hub = hub
        self.onAudibility = onAudibility
    }

    /// Handles the facade's messages, in order, until the stream ends.
    func run(_ messages: AsyncStream<Message>) async {
        observeSession()
        for await message in messages {
            switch message {
            case .prepare:
                prepare()
            case let .begin(run, cue, pageAudio):
                handle(.begin(run: run, cue: cue, otherAudio: !pageAudio && otherAudioIsPlaying, pageAudio: pageAudio))
            case .recheckOtherAudio:
                handle(.otherAudio(otherAudioIsPlaying))
            case let .event(event):
                handle(event)
            }
        }
    }

    private func handle(_ event: SoundtrackRules.Event) {
        for command in rules.handle(event) { perform(command) }
        let now = rules.audibility
        if now != audibility {
            audibility = now
            onAudibility(now)
        }
    }

    // MARK: Preparing

    /// Opens the stems and decodes the one-shots. Once; a failure leaves the soundtrack off.
    private func prepare() {
        guard !prepared else { return }
        prepared = true
        guard let directory else { return }
        do {
            let score = try SoundtrackScore.load(from: directory)
            sources = try SoundtrackGraph.sources(for: score, in: directory)
            clips = try SoundtrackGraph.clips(for: score, in: directory)
            self.score = score
        } catch {
            score = nil
        }
    }

    // MARK: Commands

    private func perform(_ command: SoundtrackRules.Command) {
        switch command {
        case let .start(generation, audio, cue, ducked): start(generation: generation, audio: audio, cue: cue, ducked: ducked)
        case let .scene(cue): scene(cue)
        case .accent(.stamp): stamp()
        case let .duck(ducked): duck(ducked)
        case let .finish(ending): finish(ending)
        case let .stop(reason, fade): stop(reason, fade)
        }
    }

    private func frames(_ seconds: Double) -> Int64 { Int64((seconds * SoundtrackGraph.sampleRate).rounded()) }

    private func start(generation: Int, audio: Bool, cue: SoundtrackCue, ducked: Bool) {
        let interval = Signposts.signposter.beginInterval(Signposts.soundtrackStart, "\(audio ? "audio" : "clock", privacy: .public)")
        defer { Signposts.signposter.endInterval(Signposts.soundtrackStart, interval) }
        prepare()
        guard let score else {
            // No files: nothing to play and no clock to follow.
            if audio { handle(.failed(generation: generation)) }
            return
        }
        // A little ahead, so every player is told its start before that moment comes.
        let startHost = HostClock.now &+ UInt64(HostClock.ticks(forSeconds: audio ? 0.05 : leadSeconds))
        var graph: SoundtrackGraph?
        if audio {
            do {
                try takeSession()
                let made = try SoundtrackGraph(
                    sources: sources, clips: clips, silent: silent,
                    onPassConsumed: { [weak self] stem in Task { await self?.refill(stem: stem, generation: generation) } },
                    onConfigurationChange: { [weak self] in Task { await self?.handle(.configurationChanged(generation: generation)) } }
                )
                made.setScene(score.gains(for: cue), at: 0, over: 0)
                made.setStemLevel(1, at: 0, over: frames(FixedChoices.soundtrackFadeIn))
                made.setDuck(ducked ? 0 : 1, at: 0, over: 0)
                try made.start(atHostTime: startHost)
                graph = made
            } catch is HandedOver {
                handle(.pageAudioBegan)
                return
            } catch {
                // The rules go on with the clock alone.
                handle(.failed(generation: generation))
                return
            }
        }
        let timeline = SoundtrackTimeline(
            generation: generation, beatZeroHostTime: startHost, bpm: score.bpm, loopBeats: score.loopBeats,
            outputLatency: graph == nil ? 0 : outputLatency, hasAudio: graph != nil
        )
        transport = Transport(timeline: timeline, graph: graph)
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
        transport.graph?.setScene(score.gains(for: cue), at: now, over: frames(FixedChoices.soundtrackSceneFade))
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

    /// A resolve or a fade. The stems fade; for a resolve the ending clip lands on the next
    /// eighth note, never sooner than the cut fade, so cleared stingers are gone before it.
    private func finish(_ ending: SoundtrackEnding) {
        guard let score, var transport else { return }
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
        let wait = Double(over - now) / SoundtrackGraph.sampleRate + 0.05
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
            return
        }
        // The sound goes over the fade; then the engine is stopped and released. The session is
        // left as it is: an idle ambient session interrupts nobody, and a cleanup that touched it
        // could undo a session a page took in the meantime.
        let seconds = fade == .cut ? FixedChoices.soundtrackCutFade : FixedChoices.soundtrackDuckFade
        graph.setCut(0, at: now, over: frames(seconds))
        fading.append(graph)
        tick()
        let interval = transport.endInterval
        Task {
            try? await Task.sleep(for: .seconds(seconds + 0.03))
            graph.stop()
            fading.removeAll { $0 === graph }
            if let interval { Signposts.signposter.endInterval(Signposts.soundtrackEnd, interval) }
        }
    }

    /// A stem's queued pass was taken: queue one more, so one to two passes are always ahead.
    private func refill(stem: Int, generation: Int) {
        guard let transport, transport.generation == generation else { return }
        transport.graph?.schedulePass(stem: stem)
    }

    // MARK: Ramps

    /// Steps every moving level each 5 ms until all have arrived.
    private func tick() {
        guard !isTicking, applyLevels() else { return }
        isTicking = true
        Task {
            while applyLevels() { try? await Task.sleep(for: .milliseconds(5)) }
            isTicking = false
        }
    }

    private func applyLevels() -> Bool {
        var moving = false
        // Each step is set for the middle of the 5 ms it will hold, which halves its error.
        let half = frames(0.0025)
        if let transport, let graph = transport.graph { moving = graph.applyLevels(at: transport.frame + half) }
        for graph in fading {
            if let frame = graph.currentFrame, graph.applyLevels(at: frame + half) { moving = true }
        }
        return moving
    }

    // MARK: The audio session

    /// How far ahead a one-shot is scheduled: two I/O buffers and 10 ms, so it is never asked
    /// for a moment that has already been rendered.
    private var leadSeconds: Double {
        #if os(iOS)
        return min(0.06, AVAudioSession.sharedInstance().ioBufferDuration * 2 + 0.01)
        #else
        return 0.03
        #endif
    }

    private var outputLatency: TimeInterval {
        #if os(iOS)
        return AVAudioSession.sharedInstance().outputLatency
        #else
        return 0
        #endif
    }

    /// The user's own audio is playing: the run stays silent.
    private var otherAudioIsPlaying: Bool {
        #if os(iOS)
        // A run that makes no sound is never in anyone's way.
        guard !silent else { return false }
        let session = AVAudioSession.sharedInstance()
        return session.secondaryAudioShouldBeSilencedHint || session.isOtherAudioPlaying
        #else
        return false
        #endif
    }

    /// Ambient: the Silent switch mutes it, it mixes with the user's audio and never interrupts
    /// or ducks it. Starting the engine activates the session. Plain never deactivates it and
    /// never puts a category back. If someone else has changed the category since (a page
    /// playing, dictation), the session is theirs.
    private func takeSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if setCategory, session.category != .ambient { throw HandedOver() }
        if session.category == .playAndRecord || session.category == .record { throw HandedOver() }
        if session.category != .ambient { try session.setCategory(.ambient, mode: .default, options: []) }
        setCategory = true
        #endif
    }

    private func observeSession() {
        #if os(iOS)
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ body: @escaping @Sendable (Notification) -> SoundtrackRules.Event?) {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                guard let event = body(notification) else { return }
                Task { await self?.handle(event) }
            })
        }
        // The user's own audio began. (Its end is not waited for: see the rules.)
        observe(AVAudioSession.silenceSecondaryAudioHintNotification) { notification in
            let raw = notification.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt
            return raw.flatMap(AVAudioSession.SilenceSecondaryAudioHintType.init) == .begin ? .otherAudio(true) : nil
        }
        // iOS 27's lifecycle: the system took the session (a call, Siri, an alarm) ...
        observe(AVAudioSession.didBecomeInactiveNotification) { notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            return context?.source == .system ? .interrupted(true) : nil
        }
        // ... and says when playing again is right.
        observe(AVAudioSession.resumptionRecommendationNotification) { notification in
            let context = notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            return context?.recommendation == .shouldResume ? .interrupted(false) : nil
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
            Task { await self?.mediaServicesWereReset() }
            return nil
        }
        observe(AVAudioSession.routeChangeNotification) { [weak self] notification in
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            // Headphones pulled: the sound must not jump to the speaker.
            if raw.flatMap(AVAudioSession.RouteChangeReason.init) == .oldDeviceUnavailable { return .routeLost }
            Task { await self?.latencyMayHaveChanged() }
            return nil
        }
        #endif
    }

    private func mediaServicesWereReset() {
        guard let transport, transport.graph != nil else { return }
        handle(.failed(generation: transport.generation))
    }

    /// A new route that did not restart the engine can still have a new latency.
    private func latencyMayHaveChanged() {
        guard var transport, transport.graph != nil else { return }
        let latency = outputLatency
        guard abs(latency - transport.timeline.outputLatency) > 0.001 else { return }
        transport.timeline.outputLatency = latency
        self.transport = transport
        hub.send(.latency(generation: transport.generation, seconds: latency))
    }
}
