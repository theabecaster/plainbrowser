import AVFAudio
import Foundation

/// The audio: one engine, a player per stem and four one-shot voices, all started on the same
/// sample so their player times are one clock (the music clock: 48 kHz frames, frame 0 = beat 0).
/// It knows nothing about why it plays; `SoundtrackPlayer` drives it in real time and the tests
/// drive it offline. Not thread-safe: one owner, one queue.
final class SoundtrackGraph {
    /// What a stem plays, over and over.
    enum Source {
        /// The loop inside a file: streamed from disk, never whole in memory.
        case file(AVAudioFile, start: AVAudioFramePosition, frames: AVAudioFrameCount)
        /// A whole loop in memory (tests).
        case buffer(AVAudioPCMBuffer)

        var format: AVAudioFormat {
            switch self {
            case let .file(file, _, _): file.processingFormat
            case let .buffer(buffer): buffer.format
            }
        }
    }

    /// The one-shot voices: stingers alternate between two, so one's ring never cuts the next;
    /// the stamp and the ending each have their own.
    enum Voice: Int, CaseIterable { case stingerA, stingerB, stamp, ending }

    static let sampleRate = 48_000.0
    static let outputFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!

    private let engine = AVAudioEngine()
    private let stems: [AVAudioPlayerNode]
    private let voices: [AVAudioPlayerNode]
    private let sources: [Source]
    private let clips: [String: AVAudioPCMBuffer]
    private let offline: Bool
    /// 0 for a run that must make no sound (UI tests).
    private let outputScale: Float
    private let onPassConsumed: @Sendable (Int) -> Void
    private var configurationObserver: (any NSObjectProtocol)?
    private var isStopped = false
    private var renderedFrames: Int64 = 0
    /// The frame each voice's last clip starts at.
    private var voiceStarts: [Int64]

    // Levels. A stem's volume is its scene level times `stemLevel`; the mixer's output is
    // `duck` times `cut` times `mute` times `hold` times `speech`.
    private var sceneLevels: [SoundtrackRamp]
    private var stemLevel = SoundtrackRamp(0)
    private var stingerLevel = SoundtrackRamp(1)
    private var accentLevel = SoundtrackRamp(1)
    private var duck = SoundtrackRamp(1)
    private var cut = SoundtrackRamp(1)
    /// The music glyph: off fades the sound out, the players running on.
    private var mute = SoundtrackRamp(1)
    /// A run held by its owner: silent, the players running on.
    private var hold = SoundtrackRamp(1)
    /// VoiceOver: the music sits under speech (`FixedChoices.soundtrackVoiceOverLevel`).
    private var speech = SoundtrackRamp(1)
    private var applied: [Float]

    /// - Parameters:
    ///   - onPassConsumed: a stem's queued pass was taken by the player (any thread): queue one more.
    ///   - onConfigurationChange: the engine stopped itself for a new route or rate (any thread).
    init(
        sources: [Source], clips: [String: AVAudioPCMBuffer], offline: Bool = false, silent: Bool = false,
        onPassConsumed: @escaping @Sendable (Int) -> Void, onConfigurationChange: @escaping @Sendable () -> Void = {}
    ) throws {
        self.sources = sources
        self.clips = clips
        self.offline = offline
        outputScale = silent ? 0 : 1
        self.onPassConsumed = onPassConsumed
        stems = sources.map { _ in AVAudioPlayerNode() }
        voices = Voice.allCases.map { _ in AVAudioPlayerNode() }
        voiceStarts = Voice.allCases.map { _ in .min }
        sceneLevels = sources.map { _ in SoundtrackRamp(0) }
        applied = [Float](repeating: -1, count: sources.count + Voice.allCases.count + 1)
        if offline {
            try engine.enableManualRenderingMode(.offline, format: Self.outputFormat, maximumFrameCount: 4096)
        }
        // Each player is connected in its source's own format (48 kHz); the mixer converts to the
        // hardware's rate, so player times are always 48 kHz frames.
        for (node, source) in zip(stems, sources) {
            guard source.format.sampleRate == Self.sampleRate else { throw CocoaError(.fileReadCorruptFile) }
            engine.attach(node)
            try Self.connect(engine, node, format: source.format)
        }
        for node in voices {
            engine.attach(node)
            try Self.connect(engine, node, format: Self.outputFormat)
        }
        if !offline {
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { _ in onConfigurationChange() }
        }
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    // The engine's throwing calls are new in the 27 SDKs; macOS 15 (where `swift test` builds
    // this) has only the older ones.
    private static func connect(_ engine: AVAudioEngine, _ node: AVAudioNode, format: AVAudioFormat) throws {
        #if os(macOS)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        #else
        try engine.connectNode(node, to: engine.mainMixerNode, format: format)
        #endif
    }

    private static func play(_ node: AVAudioPlayerNode, at time: AVAudioTime?) throws {
        #if os(macOS)
        node.play(at: time)
        #else
        try node.playAudio(at: time)
        #endif
    }

    /// Starts the engine and every player on one sample: `lead` seconds after the engine is
    /// running and the loops are queued (so the moment is still ahead however long that took),
    /// or (offline, nil) at the first rendered frame. Returns that moment's host time: beat 0.
    /// Two passes of each loop are queued; each one taken queues one more.
    @discardableResult
    func start(lead: Double?) throws -> UInt64 {
        applyLevels(at: 0)
        engine.prepare()
        try engine.start()
        for index in stems.indices {
            schedulePass(stem: index)
            schedulePass(stem: index)
        }
        let hostTime = HostClock.now &+ UInt64(HostClock.ticks(forSeconds: lead ?? 0))
        let time = lead == nil ? nil : AVAudioTime(hostTime: hostTime)
        for node in stems + voices { try Self.play(node, at: time) }
        return hostTime
    }

    func schedulePass(stem index: Int) {
        guard !isStopped, stems.indices.contains(index) else { return }
        let handler = onPassConsumed
        switch sources[index] {
        case let .file(file, start, frames):
            stems[index].scheduleSegment(file, startingFrame: start, frameCount: frames, at: nil, completionCallbackType: .dataConsumed) { _ in
                handler(index)
            }
        case let .buffer(buffer):
            stems[index].scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataConsumed) { _ in handler(index) }
        }
    }

    /// The engine still renders (the system can stop it without a word).
    var isRunning: Bool { offline || engine.isRunning }

    /// Where the music clock is: the players' own position. Nil before the first render.
    var currentFrame: Int64? {
        if offline { return renderedFrames }
        guard let render = stems.first?.lastRenderTime, render.isSampleTimeValid,
              let player = stems.first?.playerTime(forNodeTime: render) else { return nil }
        return player.sampleTime
    }

    /// The host time a frame of the music clock is rendered at, from the players' position now.
    func hostTime(ofFrame frame: Int64) -> UInt64? {
        guard !offline, let render = stems.first?.lastRenderTime, render.isSampleTimeValid, render.isHostTimeValid,
              let player = stems.first?.playerTime(forNodeTime: render) else { return nil }
        let ticks = HostClock.ticks(forSeconds: Double(frame - player.sampleTime) / Self.sampleRate)
        return ticks >= 0 ? render.hostTime &+ UInt64(ticks) : render.hostTime &- UInt64(-ticks)
    }

    /// Plays a one-shot so that its first sample is frame `frame` of the music clock.
    func schedule(clip name: String, on voice: Voice, at frame: Int64) {
        guard !isStopped, let buffer = clips[name] else { return }
        voices[voice.rawValue].scheduleBuffer(buffer, at: AVAudioTime(sampleTime: frame, atRate: Self.sampleRate), options: [])
        voiceStarts[voice.rawValue] = frame
    }

    /// Silences the stingers for good (an ending): a ringing one fades over `frames`; one that
    /// has not started is taken off its player, because a player that starts to sound after its
    /// volume changed plays its first few milliseconds at the old volume.
    func clearStingers(at frame: Int64, over frames: Int64) {
        stingerLevel.move(to: 0, at: frame, over: frames)
        for voice in [Voice.stingerA, .stingerB] where voiceStarts[voice.rawValue] > frame {
            voices[voice.rawValue].stop()
        }
    }

    // MARK: Levels

    func setScene(_ gains: [Double], at frame: Int64, over frames: Int64) {
        for index in sceneLevels.indices { sceneLevels[index].move(to: index < gains.count ? gains[index] : 0, at: frame, over: frames) }
    }

    func setStemLevel(_ level: Double, at frame: Int64, over frames: Int64, curve: SoundtrackRamp.Curve = .smooth) {
        stemLevel.move(to: level, at: frame, over: frames, curve: curve)
    }
    func setAccentLevel(_ level: Double, at frame: Int64, over frames: Int64) { accentLevel.move(to: level, at: frame, over: frames) }
    func setDuck(_ level: Double, at frame: Int64, over frames: Int64) { duck.move(to: level, at: frame, over: frames, curve: .equalPower) }
    func setCut(_ level: Double, at frame: Int64, over frames: Int64) { cut.move(to: level, at: frame, over: frames, curve: .equalPower) }
    func setMute(_ level: Double, at frame: Int64, over frames: Int64) { mute.move(to: level, at: frame, over: frames, curve: .equalPower) }
    func setHold(_ level: Double, at frame: Int64, over frames: Int64) { hold.move(to: level, at: frame, over: frames, curve: .equalPower) }
    func setSpeech(_ level: Double, at frame: Int64, over frames: Int64) { speech.move(to: level, at: frame, over: frames, curve: .equalPower) }

    /// Sets every node's volume for `frame`. Returns whether a ramp is still moving.
    @discardableResult
    func applyLevels(at frame: Int64) -> Bool {
        func set(_ slot: Int, _ value: Double, _ apply: (Float) -> Void) {
            let value = Float(value)
            guard applied[slot] != value else { return }
            applied[slot] = value
            apply(value)
        }
        let stemsNow = stemLevel.value(at: frame)
        for index in stems.indices {
            set(index, sceneLevels[index].value(at: frame) * stemsNow) { stems[index].volume = $0 }
        }
        let stingers = stingerLevel.value(at: frame), accents = accentLevel.value(at: frame)
        for voice in Voice.allCases {
            let level = voice == .stingerA || voice == .stingerB ? stingers : accents
            set(stems.count + voice.rawValue, level) { voices[voice.rawValue].volume = $0 }
        }
        set(applied.count - 1, duck.value(at: frame) * cut.value(at: frame) * mute.value(at: frame) * hold.value(at: frame) * speech.value(at: frame)) { engine.mainMixerNode.outputVolume = $0 * outputScale }
        return sceneLevels.contains { $0.isRunning(at: frame) } || stemLevel.isRunning(at: frame) || stingerLevel.isRunning(at: frame)
            || accentLevel.isRunning(at: frame) || duck.isRunning(at: frame) || cut.isRunning(at: frame) || mute.isRunning(at: frame) || hold.isRunning(at: frame)
            || speech.isRunning(at: frame)
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        for node in stems + voices { node.stop() }
        engine.stop()
    }

    // MARK: Offline

    /// Renders the next `frames` frames (offline graphs only) and appends them to `left` and `right`.
    func render(_ frames: Int, left: inout [Float], right: inout [Float]) throws {
        let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: AVAudioFrameCount(frames))!
        var remaining = frames
        while remaining > 0 {
            let status = try engine.renderOffline(AVAudioFrameCount(min(remaining, 4096)), to: buffer)
            guard status == .success, buffer.frameLength > 0 else { throw CocoaError(.fileReadUnknown) }
            let count = Int(buffer.frameLength)
            left.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count))
            right.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![1], count: count))
            renderedFrames += Int64(count)
            remaining -= count
        }
    }

    // MARK: Loading

    /// Opens each stem's file (nothing is decoded yet).
    static func sources(for score: SoundtrackScore, in directory: URL) throws -> [Source] {
        try score.stems.map { stem in
            let file = try AVAudioFile(forReading: directory.appending(path: stem.file))
            guard file.processingFormat.sampleRate == sampleRate, file.length >= AVAudioFramePosition(stem.loopStart + score.loopFrames)
            else { throw CocoaError(.fileReadCorruptFile) }
            return .file(file, start: AVAudioFramePosition(stem.loopStart), frames: AVAudioFrameCount(score.loopFrames))
        }
    }

    /// Decodes the one-shots (about 1 MB in all).
    static func clips(for score: SoundtrackScore, in directory: URL) throws -> [String: AVAudioPCMBuffer] {
        var clips: [String: AVAudioPCMBuffer] = [:]
        for clip in score.oneShots {
            let file = try AVAudioFile(forReading: directory.appending(path: clip.file))
            guard file.processingFormat.sampleRate == sampleRate, file.processingFormat.channelCount == 2,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
            else { throw CocoaError(.fileReadCorruptFile) }
            try file.read(into: buffer)
            clips[clip.name] = buffer
        }
        return clips
    }
}
