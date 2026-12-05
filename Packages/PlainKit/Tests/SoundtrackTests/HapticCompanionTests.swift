import BrowserCore
import Foundation
@testable import Soundtrack
import Testing

/// The companion's main-actor face with a recorder in place of the engine: the glyph's choice,
/// when it is available, and that a run reaches the player.
@MainActor
@Suite struct HapticCompanionTests {
    private let defaults: UserDefaults
    private let recording = HapticRecording()

    init() {
        let name = "haptic-companion-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
    }

    private func companion(_ mode: HapticCompanion.Mode = .fake, capable: Bool = true) -> HapticCompanion {
        var backend = HapticBackend.recording(recording)
        if !capable { backend.supportsHaptics = { false } }
        return HapticCompanion(mode: mode, defaults: defaults, soundtrack: nil, backend: backend)
    }

    private func timeline() -> SoundtrackTimeline {
        SoundtrackTimeline(generation: 1, beatZeroHostTime: HostClock.now, bpm: 96, loopBeats: 32, outputLatency: 0, hasAudio: true)
    }

    private var plays: [HapticSegment] {
        recording.entries.compactMap { if case let .play(segment, _) = $0 { segment } else { nil } }
    }

    @Test func onByDefaultAndRemembered() {
        let first = companion()
        #expect(first.isOn)
        #expect(defaults.object(forKey: FixedChoices.introHapticsOffKey) == nil)
        first.toggle()
        #expect(!first.isOn)
        #expect(defaults.bool(forKey: FixedChoices.introHapticsOffKey))
        // The same choice on the next screen and after a relaunch.
        #expect(!companion().isOn)
        first.setOn(true)
        #expect(companion().isOn)
    }

    @Test func modeComesFromTheLaunch() {
        #expect(HapticCompanion.launchMode(arguments: ["Plain"]) == .live)
        // Isolated test runs stay still unless they ask.
        #expect(HapticCompanion.launchMode(arguments: ["Plain", "-PlainInMemoryStore"]) == .off)
        #expect(HapticCompanion.launchMode(arguments: ["Plain", "-PlainInMemoryStore", "-PlainIntroHaptics", "fake"]) == .fake)
        #expect(HapticCompanion.launchMode(arguments: ["Plain", "-PlainTestStore", "-PlainIntroHaptics", "live-log"]) == .liveLog)
        #expect(HapticCompanion.launchMode(arguments: ["Plain", "-PlainTestStore", "-PlainIntroHaptics", "loud"]) == .off)
    }

    @Test func aRunReachesThePlayerAndTheGlyphFollowsIt() async {
        let companion = companion()
        #expect(!companion.isAvailable)
        companion.begin()
        await companion.settle()
        #expect(companion.isAvailable)
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        #expect(recording.entries.first == .startEngine(1))
        #expect(plays.count == 1 && plays[0].scene == "inside")

        // Off: the feel fades out on the mute's curve, then the pattern stops; the engine
        // idles, the glyph stays.
        companion.toggle()
        await companion.settle()
        if case let .level(envelope)? = recording.entries.last {
            #expect(envelope.to == 0 && envelope.length == FixedChoices.soundtrackMuteFade)
        } else {
            Issue.record("no fade-out: \(recording.entries)")
        }
        try? await Task.sleep(for: .seconds(FixedChoices.soundtrackMuteFade + 0.2))
        await companion.settle()
        #expect(recording.entries.last == .stopPlayer)
        #expect(companion.isAvailable && !companion.isOn)
        companion.toggle()
        await companion.settle()
        #expect(plays.count == 2)

        // A UI haptic mutes it; a sheet holds it.
        companion.uiHapticPlayed()
        companion.setSheetUp(true)
        await companion.settle()
        #expect(recording.entries.contains(.mute(true)))

        companion.end(.fade)
        await companion.settle()
        #expect(!companion.isAvailable)
        // The feel fades with the sound, then the engine goes.
        try? await Task.sleep(for: .seconds(FixedChoices.soundtrackEndFade + 0.2))
        await companion.settle()
        #expect(recording.entries.last == .stopEngine)
        // After the run: nothing more reaches the engine.
        let count = recording.entries.count
        companion.uiHapticPlayed()
        companion.receive(.scene(generation: 1, scene: "icon", atBeat: 4))
        await companion.settle()
        #expect(recording.entries.count == count)
    }

    /// A sheet up (or the keyboard) before the engine exists: the engine starts under that level.
    @Test func aHoldSetBeforeTheEngineStartsIsKept() async {
        let companion = companion()
        companion.begin()
        companion.setSheetUp(true)
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        let muted = recording.entries.compactMap { if case let .play(_, muted) = $0 { muted } else { nil } }
        #expect(muted == [true])
        #expect(recording.entries.firstIndex(of: .mute(true))! < recording.entries.firstIndex(of: .startEngine(1))!)
        companion.setSheetUp(false)
        await companion.settle()
        #expect(recording.entries.last == .mute(false))
    }

    /// An older run's end (its screen going away late) never ends the run that replaced it.
    @Test func anOlderRunsEndDoesNothingToTheRunNow() async {
        let companion = companion()
        let first = companion.begin()
        let second = companion.begin()
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        companion.end(.cut, run: first)
        await companion.settle()
        #expect(companion.isAvailable)
        #expect(!recording.entries.contains(.stopEngine))
        companion.end(.fade, run: second)
        try? await Task.sleep(for: .seconds(FixedChoices.soundtrackEndFade + 0.2))
        await companion.settle()
        #expect(recording.entries.last == .stopEngine)
        #expect(!companion.isAvailable)
    }

    @Test func theUsersAudioOrAPagesSoundHidesTheGlyph() async {
        let companion = companion()
        companion.begin()
        await companion.settle()
        #expect(companion.isAvailable)
        for reason in [SoundtrackAudibility.Reason.otherAudio, .pageAudio] {
            companion.audibility = .silent(reason)
            #expect(!companion.isAvailable)
            // VoiceOver, a pulled route, a failed audio engine: the feel carries it.
            for other in [SoundtrackAudibility.playing, .silent(.voiceOver), .silent(.routeLost), .silent(.failed), .silent(.inactive)] {
                companion.audibility = other
                #expect(companion.isAvailable)
            }
        }
    }

    @Test func noTapticEngineNoGlyphNoEngine() async {
        let companion = companion(capable: false)
        companion.begin()
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        #expect(!companion.isAvailable)
        #expect(recording.entries.isEmpty)
    }

    @Test func offMakesNothing() async {
        let companion = companion(.off)
        companion.prepare()
        companion.begin()
        companion.receive(.started(timeline()))
        companion.uiHapticPlayed()
        companion.end(.resolve)
        await companion.settle()
        #expect(!companion.isAvailable)
        #expect(recording.entries.isEmpty)
        // The choice still works, for the screens of a later launch.
        companion.toggle()
        #expect(!companion.isOn)
    }

    @Test func prepareAnswersBeforeTheRun() async {
        let companion = companion()
        companion.prepare()
        await companion.settle()
        // Known, but nothing shows outside a run.
        #expect(!companion.isAvailable)
        companion.begin()
        #expect(companion.isAvailable)
    }
}
