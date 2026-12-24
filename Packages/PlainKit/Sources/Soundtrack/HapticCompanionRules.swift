import BrowserCore
import Foundation

/// One pattern handed to the haptic engine.
struct HapticSegment: Sendable, Equatable {
    enum Kind: String, Sendable { case scene, ending }

    var kind: Kind
    var scene: String
    var pattern: HapticPattern
    /// When the pattern's time 0 is, in host-clock seconds: the moment its first beat is heard.
    var startHost: Double
    var engineGeneration: Int
    /// Grows with every decision; work tagged with an older one does nothing.
    var revision: Int
}

/// How strong a run's haptic music may be: the intro's own strengths.
public struct HapticProfile: Sendable, Equatable {
    /// The most any touch of the loop is felt at.
    public var loopCap: Double
    /// The most a bar's first bass note is felt at.
    public var downbeat: Double

    public static let intro = HapticProfile(loopCap: FixedChoices.introHapticsPeakIntensity, downbeat: FixedChoices.introHapticsPeakIntensity)

    func capped(_ note: HapticNote) -> HapticNote {
        var note = note
        note.intensity = min(note.intensity, note.anchorsBar ? downbeat : loopCap)
        return note
    }
}

/// The haptic companion's decisions (docs/research/intro-haptics.md), with no engine and no
/// clock in it: events and the time in, commands out. The player owns one and does what it says.
///
/// It follows the soundtrack's events. While a run is live and every condition allows, the
/// engine runs and one pattern plays at a time; every decision replaces it with a new one that
/// starts `introHapticsLead` from now, so nothing is ever moved once handed over.
struct HapticCompanionRules: Sendable {
    enum Phase: Sendable, Equatable {
        /// No run yet.
        case idle
        case live
        /// After a resolve: only the ending's pluck may still play.
        case resolving
        /// The run is over: nothing plays, the engine is released.
        case ended
    }

    enum Engine: Sendable, Equatable {
        case off
        case starting(Int)
        case ready(Int)

        var generation: Int? {
            switch self {
            case .off: nil
            case let .starting(generation), let .ready(generation): generation
            }
        }
    }

    /// What the app says. All of it can change during a run.
    struct Conditions: Sendable, Equatable {
        /// The glyph.
        var on = true
        /// The music is heard: the device's volume is above zero and the sound is not lost
        /// (headphones pulled, a failed engine). With nothing heard the haptic music follows
        /// nothing, so it stops at once and comes back on the fade-in (owner, 2026-12-17).
        var heard = true

        /// The haptic music may play: the glyph on and the music heard.
        var felt: Bool { on && heard }
        var lowPower = false
        /// Thermal state serious or critical.
        var hot = false
        /// A sheet of Plain's is over the step.
        var sheet = false
        var keyboard = false
    }

    enum Wake: Sendable, Equatable {
        /// Several events of one moment (a scene and its figure) make one pattern.
        case rebuild
        case duck
        case endingWait(Int)
        case endingDone(Int)
        /// The pattern of this revision is running out: a fresh one from now.
        case refresh(Int)
        /// A fade-out of the music is over: the engine goes (the token says which fade).
        case fadedOut(Int)
        /// The glyph's fade-out is over: the pattern stops.
        case glyphFadedOut(Int)
    }

    enum Event: Sendable, Equatable {
        /// A new run of music begins.
        case begin
        /// The run's strengths (after `begin`, which puts the intro's back).
        case profile(HapticProfile)
        /// Whether the device has a Taptic Engine and the score could be read.
        case capable(Bool)
        case conditions(Conditions)
        case soundtrack(SoundtrackEvent)
        /// The presenter ended the run (called beside `SoundtrackRun.end`).
        case end(SoundtrackEnding)
        /// A UI haptic played at this host time.
        case uiHaptic(at: Double)
        case engineStarted(generation: Int)
        /// The engine could not start, or a pattern could not be played.
        case engineFailed(generation: Int)
        /// The engine stopped by itself, or was reset by the system.
        case engineStopped(generation: Int)
        case wake(Wake)
    }

    enum Command: Sendable, Equatable {
        case startEngine(generation: Int)
        /// Start this pattern at its time and stop the one before it at the same instant.
        case play(HapticSegment)
        /// The only on-off level: applied to the playing pattern and to every later one before it
        /// starts (a UI haptic, a sheet, the keyboard).
        case mute(Bool)
        /// The music's fade, on the sound's curve: applied to what plays now (every new pattern
        /// carries it as its level curve).
        case level(HapticEnvelope)
        /// Mute and stop what plays, now.
        case stopPlayer
        /// Stop and release the engine.
        case stopEngine
        case wake(Wake, after: Double)
        /// Whether the companion can play in this run at all (the glyph hides when not).
        case available(Bool)
    }

    private(set) var phase = Phase.idle
    private(set) var engine = Engine.off
    private(set) var conditions = Conditions()
    private(set) var capable = false
    /// Off for the rest of the run: the engine failed and its one recovery is used.
    private(set) var failed = false
    private(set) var timeline: SoundtrackTimeline?
    private(set) var arrangement = HapticArrangement()
    private(set) var muted = false
    private(set) var revision = 0
    private(set) var profile = HapticProfile.intro

    var score: HapticScore?

    private var engineGeneration = 0
    private var restarts = 0
    private var inactive = false
    /// The run's owner holds the music (silent, the clock running on): nothing
    /// brings the feel back up until it lets go.
    private var heldBySound = false
    /// The music's fades (owner, 2026-12-05: haptics follow the sound's envelopes).
    private(set) var envelope = HapticEnvelope.full
    /// The fade-out before the engine stops; any stop or newer one makes an older wake do nothing.
    private var fadeToken = 0
    /// The glyph's fade-out before the pattern stops: its own token, so a lifecycle fade never
    /// cancels it, and it never cancels the engine's.
    private var glyphToken = 0
    private var duckUntil = -Double.infinity
    private var rebuildPending = false
    /// The touches handed to the engine in the last `introHapticsDutyWindow`: when each is felt
    /// (host seconds, so a change of the route's latency cannot move them) and how long a pluck
    /// sounds (0: a tap). Those still ahead are replaced by the next pattern.
    private var handedOver: [(host: Double, length: Double)] = []
    /// A pattern is with the engine (playing or about to).
    private var hasPlayer = false
    private var endingToken = 0
    private var endingClip: Int?
    private var lastAvailable: Bool?

    /// Whether the companion can play in this run (hardware, the score, the engine).
    var isAvailable: Bool { capable && !failed && score != nil }

    private var allowed: Bool {
        isAvailable && conditions.felt && timeline?.hasAudio != false
            && !(FixedChoices.introHapticsOffInLowPower && conditions.lowPower)
            && !(FixedChoices.introHapticsOffAtSeriousThermal && conditions.hot)
    }

    private var isReady: Bool { if case .ready = engine { true } else { false } }

    // MARK: Time

    /// The host-clock second at which a beat is heard: its render time plus the route's latency.
    static func heardSeconds(ofBeat beat: Double, in timeline: SoundtrackTimeline) -> Double {
        audioSeconds(ofBeat: beat, in: timeline) + HapticTiming.touchOffset
    }

    /// When the sound of `beat` leaves the speaker: beat 0's render host time (re-anchored from
    /// the audio engine's own clock), the beat's place on the tempo grid, and the route's output
    /// path (its latency and one I/O buffer, read again on every route change). Never a sum of
    /// intervals, so nothing drifts.
    static func audioSeconds(ofBeat beat: Double, in timeline: SoundtrackTimeline) -> Double {
        HostClock.seconds(forTicks: timeline.beatZeroHostTime) + beat * 60 / timeline.bpm + timeline.outputLatency
    }

    /// The beat heard at a host-clock second.
    static func beat(heardAt seconds: Double, in timeline: SoundtrackTimeline) -> Double {
        (seconds - HapticTiming.touchOffset - timeline.outputLatency - HostClock.seconds(forTicks: timeline.beatZeroHostTime)) * timeline.bpm / 60
    }

    // MARK: Events

    /// - Parameter now: the host clock, in seconds.
    mutating func handle(_ event: Event, now: Double) -> [Command] {
        var commands = decide(event, now: now)
        // The level first, so a pattern made by this event starts under it.
        // Plain not active is a fade (the envelope), not a mute.
        var wantsMute = conditions.sheet || conditions.keyboard || now < duckUntil
        // Never back in the middle of a pluck (it would be felt half-way through, off the note):
        // the level comes back when the pluck under way has died, so the next thing felt is an onset.
        if !wantsMute, muted, let sounding = handedOver.first(where: { $0.length > 0 && $0.host <= now && now < $0.host + $0.length }) {
            wantsMute = true
            commands.append(.wake(.duck, after: sounding.host + sounding.length - now + 0.001))
        }
        if wantsMute != muted {
            muted = wantsMute
            commands.insert(.mute(wantsMute), at: 0)
        }
        if lastAvailable != isAvailable {
            lastAvailable = isAvailable
            commands.append(.available(isAvailable))
        }
        return commands
    }

    private mutating func decide(_ event: Event, now: Double) -> [Command] {
        switch event {
        case .begin:
            return begin()

        case let .profile(new):
            guard new != profile else { return [] }
            profile = new
            return phase == .live && hasPlayer ? askRebuild() : []

        case let .capable(value):
            capable = value
            return reconcile()

        case let .conditions(new):
            let turnedOn = new.felt && !conditions.felt
            let turnedOff = !new.felt && conditions.felt
            // The volume at zero (or the sound lost): nothing is heard to fade with, so what was
            // handed over stops now. The glyph turned off fades with the music instead.
            // Checked on its own: the volume can drop during the glyph's or an ending's fade.
            let unheard = conditions.heard && !new.heard
            conditions = new
            // An ending's pluck does not outlive the glyph turned off, Low Power or heat.
            if phase == .resolving, !allowed { return finish() }
            var commands = reconcile()
            if unheard, phase == .live || phase == .ended {
                // Any glyph fade under way is over too.
                glyphToken += 1
                envelope = envelope.moving(to: 0, at: now, over: 0)
                guard hasPlayer else { return commands }
                hasPlayer = false
                handedOver.removeAll { $0.host > now }
                return commands + [.stopPlayer]
            } else if turnedOff, phase == .live, hasPlayer {
                // Out on the mute's fade, the last hits softer; then the pattern stops.
                envelope = envelope.moving(to: 0, at: now, over: FixedChoices.soundtrackMuteFade)
                glyphToken += 1
                commands += [.level(envelope), .wake(.glyphFadedOut(glyphToken), after: FixedChoices.soundtrackMuteFade)]
            } else if turnedOn, phase == .live, isReady {
                envelope = envelope.moving(to: heldBySound || inactive ? 0 : 1, at: now, over: FixedChoices.soundtrackFadeIn)
                glyphToken += 1
                commands += [.level(envelope)] + askRebuild()
            } else if turnedOn, phase == .live {
                // The engine starts first; the scene comes in on the fade-in from then.
                envelope = HapticEnvelope(from: 0, to: 1, startHost: now, length: FixedChoices.soundtrackFadeIn)
            }
            return commands

        case let .soundtrack(event):
            return soundtrack(event, now: now)

        case let .end(ending):
            return end(ending, now: now)

        case let .uiHaptic(at):
            guard phase == .live || phase == .resolving, engine != .off else { return [] }
            let until = at + FixedChoices.introHapticsDuckHold
            guard until > duckUntil else { return [] }
            duckUntil = until
            return [.wake(.duck, after: max(0, until - now))]

        case let .engineStarted(generation):
            guard engine == .starting(generation) else { return [] }
            engine = .ready(generation)
            return phase == .live ? askRebuild() : []

        case let .engineFailed(generation):
            guard engine.generation == generation else { return [] }
            failed = true
            return stopEngine()

        case let .engineStopped(generation):
            guard engine.generation == generation else { return [] }
            var commands = stopEngine()
            guard phase == .live, restarts < FixedChoices.introHapticsEngineRestarts else {
                // A second failure in the run (or one during an ending): the intro matters more.
                if phase == .live { failed = true }
                if phase == .resolving { phase = .ended }
                return commands
            }
            restarts += 1
            commands += reconcile()
            return commands

        case let .wake(wake):
            switch wake {
            case .rebuild:
                rebuildPending = false
                return rebuild(now: now)
            case .duck:
                // The level is set by `handle`; a later UI haptic has its own wake.
                return []
            case let .endingWait(token):
                guard phase == .resolving, token == endingToken, endingClip == nil else { return [] }
                return finish()
            case let .endingDone(token):
                guard phase == .resolving, token == endingToken else { return [] }
                return finish()
            case let .fadedOut(token):
                guard token == fadeToken, timeline == nil || phase == .ended else { return [] }
                return stopEngine()
            case let .glyphFadedOut(token):
                guard token == glyphToken, !conditions.felt, phase == .live, hasPlayer else { return [] }
                hasPlayer = false
                handedOver.removeAll { $0.host > now }
                return [.stopPlayer]
            case let .refresh(token):
                // A newer pattern has its own refresh.
                guard token == revision else { return [] }
                return rebuild(now: now)
            }
        }
    }

    private mutating func begin() -> [Command] {
        let commands = stopEngine()
        phase = .live
        failed = false
        restarts = 0
        timeline = nil
        arrangement = HapticArrangement()
        inactive = false
        duckUntil = -.infinity
        endingClip = nil
        endingToken += 1
        envelope = .full
        profile = .intro
        heldBySound = false
        return commands
    }

    private mutating func soundtrack(_ event: SoundtrackEvent, now: Double) -> [Command] {
        switch event {
        case let .started(new):
            // Only inside a run that was begun: a start that arrives after the run's end (the
            // two come from different senders) must not bring it back.
            guard phase == .live else { return [] }
            let commands = stopEngine()
            // The haptic engine stops with the sound in a call, and may have failed to start in
            // it: the music is back, so it is tried again.
            failed = false
            restarts = 0
            timeline = new
            arrangement = HapticArrangement()
            inactive = false
            // A transport that starts under a hold says so right after.
            heldBySound = false
            // In with the sound's fade-in, from its first heard moment.
            envelope = HapticEnvelope(from: 0, to: 1, startHost: Self.heardSeconds(ofBeat: 0, in: new), length: FixedChoices.soundtrackFadeIn)
            return commands + reconcile()

        case let .scene(generation, scene, atBeat):
            guard phase == .live, let timeline, timeline.generation == generation else { return [] }
            let nowBeat = Self.beat(heardAt: now, in: timeline)
            // A scene that has begun to sound goes out as the new one comes in; one that never
            // began is just replaced.
            if let current = arrangement.current, current.startBeat <= nowBeat || arrangement.outgoing == nil {
                arrangement.outgoing = current
            }
            arrangement.current = HapticSpan(scene: scene, startBeat: atBeat)
            // Figures that have rung out are forgotten.
            arrangement.stingers.removeAll { $0.atBeat + 2 < nowBeat }
            return askRebuild()

        case let .oneShot(generation, id, clip, atBeat, _):
            guard let timeline, timeline.generation == generation else { return [] }
            if phase == .live, score?.stingers[clip] != nil {
                arrangement.stingers.append(HapticStinger(id: id, clip: clip, atBeat: atBeat))
                return askRebuild()
            }
            if phase == .resolving, clip == SoundtrackScore.endingClip, endingClip == nil {
                return pluck(id: id, clipBeat: atBeat, now: now)
            }
            return []

        case let .cancelled(generation, ids):
            guard let timeline, timeline.generation == generation else { return [] }
            if phase == .resolving, let endingClip, ids.contains(endingClip) { return finish() }
            guard phase == .live else { return [] }
            let before = arrangement.stingers.count
            arrangement.stingers.removeAll { ids.contains($0.id) }
            return arrangement.stingers.count == before ? [] : askRebuild()

        case .muted, .firstBuffer:
            // The sound's level is not the feel's: the music's clock runs on, and so does it.
            return []

        case let .ducked(generation, value):
            guard let timeline, timeline.generation == generation else { return [] }
            inactive = value
            // Out with the sound when Plain resigns, back on the fade-in, never above what the
            // glyph allows (off stays off; its pending stop still comes).
            let target: Double = value || !conditions.felt || heldBySound ? 0 : 1
            envelope = envelope.moving(to: target, at: now, over: value ? FixedChoices.soundtrackDuckFade : FixedChoices.soundtrackReturnFade)
            return hasPlayer ? [.level(envelope)] : []

        case let .held(generation, value, fade):
            guard let timeline, timeline.generation == generation else { return [] }
            heldBySound = value
            // Out and back with the sound, never above what the glyph or Plain resigning allows.
            let target: Double = value || inactive || !conditions.felt ? 0 : 1
            envelope = envelope.moving(to: target, at: now, over: fade)
            return hasPlayer ? [.level(envelope)] : []

        case let .latency(generation, seconds):
            guard phase == .live, timeline?.generation == generation else { return [] }
            timeline?.outputLatency = seconds
            return askRebuild()

        case let .reanchored(generation, hostTime):
            // The audio engine's own clock says where beat 0 is: every later touch from there.
            guard phase == .live, timeline?.generation == generation else { return [] }
            timeline?.beatZeroHostTime = hostTime
            return askRebuild()

        case let .ending(generation, ending):
            guard timeline?.generation == generation else { return [] }
            return end(ending, now: now)

        case let .stopped(generation, reason):
            guard let timeline, timeline.generation == generation else { return [] }
            self.timeline = nil
            arrangement = HapticArrangement()
            inactive = false
            // The run's own end, or an ending cut short. Any other stop may be followed by a new
            // `started` (back from the background, a call over).
            let ends = reason == .ended || phase == .resolving
            // Where the sound fades, the feel fades with it: the last hits softer, then the
            // engine goes. Where the sound is cut (a call, headphones), so is the feel.
            if phase == .live, hasPlayer, isReady, let fade = Self.fadeOut(for: reason) {
                if ends { phase = .ended }
                rebuildPending = false
                envelope = envelope.moving(to: 0, at: now, over: fade)
                fadeToken += 1
                return [.level(envelope), .wake(.fadedOut(fadeToken), after: fade)]
            }
            let commands = stopEngine()
            if ends { phase = .ended }
            return commands
        }
    }

    private mutating func end(_ ending: SoundtrackEnding, now: Double) -> [Command] {
        switch phase {
        case .live:
            if ending != .resolve, isReady, hasPlayer {
                // Skip, Not Now, a link: out on the sound's own fade, the last hits softer.
                let fade = ending == .cut ? FixedChoices.soundtrackTakeoverFade : FixedChoices.soundtrackEndFade
                phase = .ended
                timeline = nil
                arrangement = HapticArrangement()
                rebuildPending = false
                envelope = envelope.moving(to: 0, at: now, over: fade)
                fadeToken += 1
                return [.level(envelope), .wake(.fadedOut(fadeToken), after: fade)]
            }
            guard ending == .resolve, isReady, allowed, timeline != nil else { return finish() }
            // The scene's pattern stops at once; only the pluck on the ending's chord is left.
            phase = .resolving
            endingToken += 1
            endingClip = nil
            var commands: [Command] = []
            if hasPlayer { commands.append(.stopPlayer) }
            hasPlayer = false
            handedOver.removeAll { $0.host > now }
            commands.append(.wake(.endingWait(endingToken), after: FixedChoices.introHapticsEndingWait))
            return commands
        case .resolving:
            // Only upward: a cut retires the pluck.
            return ending == .cut ? finish() : []
        case .idle, .ended:
            return []
        }
    }

    /// The ending's one pluck, on the chord of the clip the soundtrack just scheduled.
    private mutating func pluck(id: Int, clipBeat: Double, now: Double) -> [Command] {
        guard let score, let timeline, case let .ready(generation) = engine else { return finish() }
        let note = score.ending(clipBeat: clipBeat)
        let start = Self.heardSeconds(ofBeat: note.beat, in: timeline)
        guard start >= now else { return finish() }
        // The motor's budget holds for the ending too: after a very busy stretch, no pluck.
        let history = handedOver.filter { $0.host > start - FixedChoices.introHapticsDutyWindow }
            .map { (beat: Self.beat(heardAt: $0.host, in: timeline), length: $0.length) }
        guard !score.withinDuty([note], history: history).isEmpty else { return finish() }
        endingClip = id
        revision += 1
        hasPlayer = true
        handedOver.append((start, note.duration))
        let pattern = HapticPattern([note], startBeat: note.beat, secondsPerBeat: score.secondsPerBeat)
        let segment = HapticSegment(kind: .ending, scene: SoundtrackScore.endingClip, pattern: pattern, startHost: start, engineGeneration: generation, revision: revision)
        // Released once the pluck has died away.
        return [.play(segment), .wake(.endingDone(endingToken), after: start - now + note.duration + FixedChoices.introHapticsLead)]
    }

    private mutating func finish() -> [Command] {
        let commands = stopEngine()
        phase = .ended
        timeline = nil
        arrangement = HapticArrangement()
        return commands
    }

    // MARK: The engine and the pattern

    /// How long the feel fades when the sound stops for `reason`; nil where it is cut.
    static func fadeOut(for reason: SoundtrackStopReason) -> Double? {
        switch reason {
        case .otherAudio: FixedChoices.soundtrackOtherAudioFade
        case .ended: FixedChoices.soundtrackTakeoverFade
        case .inactive: FixedChoices.soundtrackDuckFade
        case .replaced, .interrupted, .routeLost, .pageAudio, .failed, .routeChanged, .music: nil
        }
    }

    private mutating func stopEngine() -> [Command] {
        fadeToken += 1
        hasPlayer = false
        handedOver = []
        rebuildPending = false
        duckUntil = -.infinity
        guard engine != .off else { return [] }
        engine = .off
        return [.stopPlayer, .stopEngine]
    }

    /// Starts the engine when a live run may play, stops it when it may not. Turning the glyph
    /// off only stops the pattern: the engine idles until the run ends, so ten taps on the glyph
    /// never start ten engines.
    private mutating func reconcile() -> [Command] {
        guard phase == .live else { return [] }
        if allowed, timeline != nil {
            guard engine == .off else { return [] }
            engineGeneration += 1
            engine = .starting(engineGeneration)
            return [.startEngine(generation: engineGeneration)]
        }
        // Off by the glyph or by the volume only: the engine idles, so the volume buttons pressed
        // up and down never start and stop engines.
        let offByTheGlyphOnly = !conditions.felt && timeline != nil && isAvailable
            && !(FixedChoices.introHapticsOffInLowPower && conditions.lowPower)
            && !(FixedChoices.introHapticsOffAtSeriousThermal && conditions.hot)
        return offByTheGlyphOnly ? [] : stopEngine()
    }

    private mutating func askRebuild() -> [Command] {
        guard !rebuildPending else { return [] }
        rebuildPending = true
        return [.wake(.rebuild, after: 0)]
    }

    /// One pattern from `now + lead`: what is left of the outgoing scene, the scene now with its
    /// age, the figures. It replaces the pattern before it at its own start.
    private mutating func rebuild(now: Double) -> [Command] {
        guard phase == .live, allowed, case let .ready(generation) = engine, let score, let timeline, arrangement.current != nil else { return [] }
        let start = now + FixedChoices.introHapticsLead
        let from = Self.beat(heardAt: start, in: timeline)
        // The outgoing scene is over once the new one has begun.
        if let current = arrangement.current, current.startBeat <= from { arrangement.outgoing = nil }
        // What was felt (or is about to be, before this pattern starts) stays as it was handed
        // over; everything after is replaced. Kept in host time and read back through the
        // timeline as it is now, so the spacing and the duty hold across the swap.
        let history = handedOver.filter { $0.host < start && $0.host > start - FixedChoices.introHapticsDutyWindow }
        let notes = score.touches(arrangement, from: from, history: history.map { (Self.beat(heardAt: $0.host, in: timeline), $0.length) })
            .map(profile.capped)
        // Nothing left to feel (a rest, a quiet scene) and nothing playing: nothing to do.
        guard !notes.isEmpty || hasPlayer else { return [] }
        revision += 1
        hasPlayer = !notes.isEmpty
        handedOver = history + notes.map { (Self.heardSeconds(ofBeat: $0.beat, in: timeline), $0.duration) }
        // An empty pattern only stops the one before it, at the same instant.
        var pattern = HapticPattern(notes, startBeat: from, secondsPerBeat: score.secondsPerBeat)
        pattern.level = envelope.points(fromHost: start)
        let play = Command.play(HapticSegment(kind: .scene, scene: arrangement.current?.scene ?? "", pattern: pattern, startHost: start, engineGeneration: generation, revision: revision))
        if SoundtrackTrace.isOn {
            for note in notes {
                let felt = Self.heardSeconds(ofBeat: note.beat, in: timeline), heard = Self.audioSeconds(ofBeat: note.beat, in: timeline)
                SoundtrackTrace.log(String(format: "haptic %@ beat %.3f scheduled %.4f audio %.4f diff %.1f ms", "\(note.voice)", note.beat, felt, heard, (felt - heard) * 1000))
            }
        }
        // The scene plays on: a fresh pattern from the next loop's start (re-anchored there from
        // the same clock), never later than the refresh.
        guard !notes.isEmpty else { return [play] }
        return [play, .wake(.refresh(revision), after: Self.refreshDelay(now: now, timeline: timeline))]
    }

    /// Seconds until a fresh pattern is made: at the next loop boundary (a lead before it), so
    /// every loop starts from the clock, at most `introHapticsRefresh`.
    static func refreshDelay(now: Double, timeline: SoundtrackTimeline) -> Double {
        let loop = Double(timeline.loopBeats)
        var boundary = (beat(heardAt: now, in: timeline) / loop).rounded(.down) * loop + loop
        var delay = heardSeconds(ofBeat: boundary, in: timeline) - now - 2 * FixedChoices.introHapticsLead
        if delay < 1 {
            boundary += loop
            delay = heardSeconds(ofBeat: boundary, in: timeline) - now - 2 * FixedChoices.introHapticsLead
        }
        return min(delay, FixedChoices.introHapticsRefresh)
    }
}
