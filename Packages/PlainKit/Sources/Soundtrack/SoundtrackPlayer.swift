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
    /// The run's owner held the music (true: the mix goes to nothing over `fade` seconds, the
    /// clock running on) or let it back in. A follower fades with it.
    case held(generation: Int, Bool, fade: TimeInterval)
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
        /// Open the files for `owner` (0: the intro's screens, whose run takes them over).
        case prepare(owner: Int)
        /// `owner` needs the files no more (a lobby dwell that ended with no run): they close
        /// when nobody else asked for them and nothing plays.
        case releasePrepared(owner: Int)
        /// A lobby transport's next arrangement step is due (a pass of the loop began).
        case lobbyStep(generation: Int)
        /// A lobby transport's look at other apps' audio is due (every beat).
        case watchOtherAudio(generation: Int)
        /// A new run: the player reads whether other audio is playing, then begins.
        case begin(run: Int, cue: SoundtrackCue, pageAudio: Bool)
        /// Plain came back to the front, a quiet window after Plain's own change ended, or the
        /// run is silent for the user's audio: look again whether another app plays.
        case recheckOtherAudio
        /// The silence-secondary-audio hint: true at its begin, false at its end.
        case otherAudioHint(Bool)
        /// The one scheduled look at the user's own audio is due.
        case pollOtherAudio
        case event(SoundtrackRules.Event)
        /// A stem's queued pass was taken by its player.
        case refill(stem: Int, generation: Int)
        case mediaServicesWereReset
        /// A new route that did not restart the engine can still have a new latency.
        case routeChanged
        /// Read beat 0's place from the audio engine's clock again (after the first buffer, then
        /// once a loop).
        case anchorCheck(generation: Int)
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

    private let queue = DispatchSerialQueue(label: "plain.soundtrack", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Nil: the module's own resources (found on this queue, never on the main thread).
    private let directory: URL?
    /// The whole engine runs with its output at zero (UI tests).
    private let silent: Bool
    private let hub: SoundtrackEventHub
    /// The player's own inbox: what the system and the players report goes through the same
    /// ordered stream as the facade's messages, so nothing overtakes a `begin`.
    private let inbox: AsyncStream<Message>.Continuation
    private let onAudibility: @Sendable (SoundtrackAudibility) -> Void

    private var rules = SoundtrackRules()
    private var score: SoundtrackScore?
    private var sources: [SoundtrackGraph.Source] = []
    private var clips: [String: AVAudioPCMBuffer] = [:]
    private var scoreLoaded = false
    /// The stems are open and the one-shots decoded.
    private var assetsReady = false
    private var transport: Transport?
    /// Graphs fading out after a stop, until they are released.
    private var fading: [SoundtrackGraph] = []
    private var isTicking = false
    /// A look at the user's own audio is on its way.
    private var recheckScheduled = false
    private var nextOneShot = 0
    /// Who asked for the files to be open ahead of a run.
    private var preparedFor: Set<Int> = []
    /// The lobby's arrangement step, kept for the launch: a new visit starts on the step after
    /// the last one played.
    private var lobbyStep = 0
    private var lobbyHasPlayed = false
    private var audibility = SoundtrackAudibility.off
    #if os(iOS)
    /// The category and options Plain last set, if it set them.
    private var ours: (category: AVAudioSession.Category, options: AVAudioSession.CategoryOptions)?
    #endif
    private var observers: [any NSObjectProtocol] = []

    init(
        directory: URL? = nil, silent: Bool, hub: SoundtrackEventHub, inbox: AsyncStream<Message>.Continuation,
        onAudibility: @escaping @Sendable (SoundtrackAudibility) -> Void
    ) {
        self.inbox = inbox
        self.directory = directory
        self.silent = silent
        self.hub = hub
        self.onAudibility = onAudibility
    }

    /// Handles the facade's messages, in order, until the stream ends (the facade went away):
    /// then whatever sounds is cut and nothing is left listening.
    func run(_ messages: AsyncStream<Message>) async {
        observeSession()
        defer {
            handle(.cutAll)
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }
        for await message in messages {
            switch message {
            case let .prepare(owner):
                preparedFor.insert(owner)
                prepare()
            case let .releasePrepared(owner):
                preparedFor.remove(owner)
                if preparedFor.isEmpty, rules.phase == .idle { releaseAssetsIfIdle() }
            case let .lobbyStep(generation):
                stepLobby(generation)
            case let .watchOtherAudio(generation):
                watchOtherAudio(generation)
            case let .begin(run, cue, pageAudio):
                // The run owns the files from here: they close when it ends.
                preparedFor = []
                if cue == .lobby, lobbyHasPlayed { lobbyStep += 1 }
                handle(.begin(run: run, cue: cue, otherAudio: !pageAudio && otherAudioIsPlaying, pageAudio: pageAudio))
            case .recheckOtherAudio:
                handle(.otherAudio(otherAudioIsPlaying))
            case .pollOtherAudio:
                // Only the scheduled look clears its flag: an immediate one (a return to the
                // front) never starts a second chain.
                recheckScheduled = false
                handle(.otherAudio(otherAudioIsPlaying))
            case let .otherAudioHint(begin):
                otherAudioHint(begin)
            case let .event(event):
                handle(event)
            case let .refill(stem, generation):
                refill(stem: stem, generation: generation)
            case .mediaServicesWereReset:
                mediaServicesWereReset()
            case .routeChanged:
                latencyMayHaveChanged()
            case let .anchorCheck(generation):
                checkAnchor(generation)
            }
        }
    }

    private func handle(_ event: SoundtrackRules.Event) {
        let wasIdle = rules.phase == .idle
        for command in rules.handle(event) { perform(command) }
        // Nothing plays and nothing fades: the files close. (Not between `prepare` and the run
        // it was for, when nothing has begun yet.)
        if !(wasIdle && rules.phase == .idle) || event == .cutAll { releaseAssetsIfIdle() }
        let now = rules.audibility
        if now != audibility {
            SoundtrackTrace.log("audibility \(audibility) -> \(now) after \(event) \(sessionTrace)")
            audibility = now
            onAudibility(now)
        }
        // Silent for the user's audio: ask now and then whether it still plays.
        if now == .silent(.otherAudio) { scheduleRecheck(after: FixedChoices.soundtrackOtherAudioPoll) }
    }

    // MARK: The user's own audio

    /// The hint can be Plain's own doing (its category, its engines): within the quiet window
    /// after one of those it is only a reason to look again once the window is over. Otherwise it
    /// is believed only when another app is playing.
    private func otherAudioHint(_ begin: Bool) {
        let decision = OtherAudioHint.decide(begin: begin, sinceOwnChange: OwnAudioChanges.secondsSinceLast)
        SoundtrackTrace.log("hint \(begin ? "begin" : "end") -> \(decision) \(sessionTrace)")
        switch decision {
        case .began:
            if otherAudioIsPlaying {
                handle(.otherAudio(true))
            } else {
                scheduleRecheck(after: FixedChoices.soundtrackOwnChangeQuiet)
            }
        case let .recheck(after):
            scheduleRecheck(after: after)
        case .ended:
            handle(.otherAudio(otherAudioIsPlaying))
        }
    }

    private func scheduleRecheck(after seconds: Double) {
        guard !recheckScheduled, rules.phase != .idle else { return }
        recheckScheduled = true
        Task { [inbox] in
            try? await Task.sleep(for: .seconds(seconds))
            inbox.yield(.pollOtherAudio)
        }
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

    /// Reads the manifest (once), opens the stems and decodes the one-shots. The manifest is
    /// kept whatever happens to the audio: with it alone the clock still runs for followers.
    private func prepare() {
        guard let directory = directory ?? SoundtrackScore.directory else { return }
        if !scoreLoaded {
            scoreLoaded = true
            score = try? SoundtrackScore.load(from: directory)
        }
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
        case let .start(generation, audio, cue, ducked, music): start(generation: generation, audio: audio, cue: cue, ducked: ducked, music: music)
        case let .music(music): setMusic(music)
        case let .scene(cue): scene(cue)
        case .accent(.stamp): stamp()
        case let .duck(ducked): duck(ducked)
        case let .hold(held, fade): hold(held, fade: fade)
        case let .finish(ending): finish(ending)
        case let .stop(reason, fade): stop(reason, fade)
        }
    }

    private func frames(_ seconds: Double) -> Int64 { Int64((seconds * SoundtrackGraph.sampleRate).rounded()) }

    private func start(generation: Int, audio: Bool, cue: SoundtrackCue, ducked: Bool, music: SoundtrackMusic) {
        let interval = Signposts.signposter.beginInterval(Signposts.soundtrackStart, "\(audio ? "audio" : "clock", privacy: .public)")
        let askedAt = ContinuousClock.now
        defer { Signposts.signposter.endInterval(Signposts.soundtrackStart, interval) }
        prepare()
        guard let score else {
            // No files: nothing to play and no clock to follow.
            if audio { handle(.failed(generation: generation)) }
            return
        }
        var startHost = HostClock.now &+ UInt64(HostClock.ticks(forSeconds: leadSeconds))
        var graph: SoundtrackGraph?
        if audio {
            do {
                guard assetsReady else { throw CocoaError(.fileReadUnknown) }
                try takeSession(for: music)
                let made = try SoundtrackGraph(
                    sources: sources, clips: clips, silent: silent,
                    onPassConsumed: { [inbox] stem in inbox.yield(.refill(stem: stem, generation: generation)) },
                    onConfigurationChange: { [inbox] in inbox.yield(.event(.configurationChanged(generation: generation))) }
                )
                made.setScene(score.gains(forScene: sceneName(cue)), at: 0, over: 0)
                // From the first rendered sample (frame 0 of the music clock), so a late first
                // buffer only delays the quiet start of the curve: never a jump.
                made.setStemLevel(1, at: 0, over: frames(FixedChoices.soundtrackFadeIn), curve: .equalPower)
                made.setDuck(ducked ? 0 : 1, at: 0, over: 0)
                made.setMute(music == .off ? 0 : 1, at: 0, over: 0)
                // Beat 0 is set once the engine runs, a little ahead of that moment.
                OwnAudioChanges.mark("engine start")
                startHost = try made.start(lead: FixedChoices.soundtrackStartLead)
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
        transport = Transport(timeline: timeline, graph: graph, askedAt: graph == nil ? nil : askedAt)
        hub.send(.started(timeline))
        hub.send(.scene(generation: generation, scene: sceneName(cue), atBeat: 0))
        if ducked { hub.send(.ducked(generation: generation, true)) }
        tick()
        if cue == .lobby {
            lobbyHasPlayed = true
            scheduleLobbyStep(generation: generation)
            scheduleOtherAudioWatch(generation: generation)
        }
    }

    /// The scene a cue plays now: the lobby's is its arrangement's step.
    private func sceneName(_ cue: SoundtrackCue) -> String {
        cue == .lobby ? LobbyArrangement.scene(step: lobbyStep) : cue.scene
    }

    // MARK: The lobby

    /// Wakes at the next pass of the loop, where the arrangement steps.
    private func scheduleLobbyStep(generation: Int) {
        guard let score, let transport, transport.generation == generation else { return }
        let now = transport.frame
        let target = LobbyArrangement.nextStepFrame(after: now, loopFrames: Int64(score.loopFrames))
        Task { [inbox] in
            try? await Task.sleep(for: .seconds(Double(target - now) / SoundtrackGraph.sampleRate))
            inbox.yield(.lobbyStep(generation: generation))
        }
    }

    /// The arrangement's next scene, from the bar line the loop just crossed: a slow ramp, no
    /// figure. Held or muted, it still steps: the clock is one.
    private func stepLobby(_ generation: Int) {
        guard let score, let transport, transport.generation == generation, case .live(_, .lobby) = rules.phase else { return }
        lobbyStep += 1
        let now = transport.frame, scene = LobbyArrangement.scene(step: lobbyStep)
        transport.graph?.setScene(score.gains(forScene: scene), at: now, over: frames(FixedChoices.lobbySceneFade))
        hub.send(.scene(generation: generation, scene: scene, atBeat: Double(now) / Double(score.beatFrames)))
        Signposts.signposter.emitEvent(Signposts.soundtrackScene, "\(scene, privacy: .public) none")
        tick()
        scheduleLobbyStep(generation: generation)
    }

    private func scheduleOtherAudioWatch(generation: Int) {
        Task { [inbox] in
            try? await Task.sleep(for: .seconds(FixedChoices.lobbyOtherAudioCheck))
            inbox.yield(.watchOtherAudio(generation: generation))
        }
    }

    /// iOS reports only audio that does not mix. While a lobby transport runs (heard or felt),
    /// one property read a beat finds the rest within about a second.
    private func watchOtherAudio(_ generation: Int) {
        guard let transport, transport.generation == generation, case .live(_, .lobby) = rules.phase else { return }
        if otherAudioIsPlaying {
            handle(.otherAudio(true))
        } else {
            scheduleOtherAudioWatch(generation: generation)
        }
    }

    /// The owner holds the run or lets it back in: the mixer's level only, on the same engine
    /// and clock.
    private func hold(_ held: Bool, fade: Double) {
        guard let transport else { return }
        transport.graph?.setHold(held ? 0 : 1, at: transport.frame, over: frames(fade))
        hub.send(.held(generation: transport.generation, held, fade: fade))
        tick()
    }

    /// A slide change: the mix starts to move now; its figure lands on the next eighth note.
    private func scene(_ cue: SoundtrackCue) {
        guard let score, var transport else { return }
        let now = transport.frame
        let target = SoundtrackMath.nextGridFrame(after: now, lead: frames(leadSeconds), grid: Int64(score.beatFrames / 2))
        let gap = Int64(FixedChoices.soundtrackStingerGapBeats * Double(score.beatFrames))
        let plays = cue.playsFigures && !score.stingers.isEmpty && SoundtrackMath.playsStinger(at: target, lastStinger: transport.lastStinger, gap: gap)
        transport.graph?.setScene(score.gains(forScene: sceneName(cue)), at: now, over: frames(FixedChoices.soundtrackSceneFade))
        hub.send(.scene(generation: transport.generation, scene: sceneName(cue), atBeat: Double(target) / Double(score.beatFrames)))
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

    /// The music glyph changed while the sound runs: the session follows the choice, and the
    /// sound fades out or back in with the duck's fades while the clock runs on.
    private func setMusic(_ music: SoundtrackMusic) {
        guard let transport, let graph = transport.graph else { return }
        // Off only fades the level: the session is left as it is. (Touching it is what iOS can
        // report back as other audio.)
        if music != .off {
            do {
                try takeSession(for: music)
            } catch is HandedOver {
                SoundtrackTrace.log("music \(music): session handed over \(sessionTrace)")
                handle(.pageAudioBegan)
                return
            } catch {
                // The category could not change: the level still does.
            }
        }
        let off = music == .off
        graph.setMute(off ? 0 : 1, at: transport.frame, over: frames(off ? FixedChoices.soundtrackMuteFade : FixedChoices.soundtrackFadeIn))
        hub.send(.muted(generation: transport.generation, off))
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
            OwnAudioChanges.mark("engine stop")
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

    /// Another app is playing: the run stays silent. Only `isOtherAudioPlaying`, not the hint,
    /// which can follow Plain's own changes (the hint's notification is only a reason to ask).
    private var otherAudioIsPlaying: Bool {
        #if os(iOS)
        // A run that makes no sound is never in anyone's way.
        guard !silent else { return false }
        return AVAudioSession.sharedInstance().isOtherAudioPlaying
        #else
        return false
        #endif
    }

    /// Automatic (and off): ambient, so the Silent switch mutes it. On: playback mixed with
    /// others, so the Silent switch does not. Either way it mixes with the user's audio and never
    /// interrupts or ducks it. Starting the engine activates the session. Plain never deactivates
    /// it and never puts a category back. If someone else has changed the category since Plain
    /// set it (a page playing, dictation), the session is theirs.
    private func takeSession(for music: SoundtrackMusic) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let category: AVAudioSession.Category = music == .on ? .playback : .ambient
        let options: AVAudioSession.CategoryOptions = music == .on ? [.mixWithOthers] : []
        // Category and options together, as the session reported them after Plain set them (iOS
        // reports options of its own: ambient reads back as mixing with others): a page's
        // `.playback` is not Plain's mixed one.
        if let ours, session.category != ours.category || session.categoryOptions != ours.options {
            SoundtrackTrace.log("session not ours: had \(ours.category.rawValue)/\(ours.options.rawValue) \(sessionTrace)")
            throw HandedOver()
        }
        if session.category == .playAndRecord || session.category == .record { throw HandedOver() }
        if session.category != category || !session.categoryOptions.isSuperset(of: options) {
            OwnAudioChanges.mark("category \(category.rawValue)")
            try session.setCategory(category, mode: .default, options: options)
        }
        ours = (session.category, session.categoryOptions)
        #endif
    }

    private func observeSession() {
        #if os(iOS)
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ body: @escaping @Sendable (Notification) -> Message?) {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [inbox] notification in
                if let message = body(notification) { inbox.yield(message) }
            })
        }
        // The user's own audio began or ended (checked against Plain's own changes first).
        observe(AVAudioSession.silenceSecondaryAudioHintNotification) { notification in
            let raw = notification.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt
            guard let type = raw.flatMap(AVAudioSession.SilenceSecondaryAudioHintType.init) else { return nil }
            return .otherAudioHint(type == .begin)
        }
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
