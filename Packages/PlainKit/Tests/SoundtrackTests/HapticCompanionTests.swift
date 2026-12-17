import BrowserCore
import Foundation
@testable import Soundtrack
import Testing

/// The companion's main-actor face with a recorder in place of the engine: the music glyph's
/// choice, when it is available, and that a run reaches the player.
@MainActor
@Suite struct HapticCompanionTests {
    private let recording = HapticRecording()

    private func companion(_ mode: HapticCompanion.Mode = .fake, capable: Bool = true) -> HapticCompanion {
        var backend = HapticBackend.recording(recording)
        if !capable { backend.supportsHaptics = { false } }
        return HapticCompanion(mode: mode, soundtrack: nil, backend: backend)
    }

    private func timeline() -> SoundtrackTimeline {
        SoundtrackTimeline(generation: 1, beatZeroHostTime: HostClock.now, bpm: 96, loopBeats: 32, outputLatency: 0, hasAudio: true)
    }

    private var plays: [HapticSegment] {
        recording.entries.compactMap { if case let .play(segment, _) = $0 { segment } else { nil } }
    }

    /// The music glyph's choice: on in a new session, and the companion follows the soundtrack's.
    @Test func followsTheMusicGlyph() {
        let soundtrack = Soundtrack(mode: .off, defaults: UserDefaults(suiteName: "haptic-companion-\(UUID().uuidString)")!)
        let follower = HapticCompanion(mode: .off, soundtrack: soundtrack, backend: .recording(recording))
        #expect(soundtrack.music == .on)
        #expect(follower.followsOn)
        soundtrack.toggleMusic()
        let later = HapticCompanion(mode: .off, soundtrack: soundtrack, backend: .recording(recording))
        #expect(!later.followsOn)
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
        companion.followMusic(.off)
        await companion.settle()
        if case let .level(envelope)? = recording.entries.last {
            #expect(envelope.to == 0 && envelope.length == FixedChoices.soundtrackMuteFade)
        } else {
            Issue.record("no fade-out: \(recording.entries)")
        }
        try? await Task.sleep(for: .seconds(FixedChoices.soundtrackMuteFade + 0.2))
        await companion.settle()
        #expect(recording.entries.last == .stopPlayer)
        #expect(companion.isAvailable && !companion.followsOn)
        // On: back on the fade-in.
        companion.followMusic(.on)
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
            // A pulled route, a failed audio engine: the glyph stays (the feel waits for the sound).
            for other in [SoundtrackAudibility.playing, .silent(.routeLost), .silent(.failed), .silent(.inactive)] {
                companion.audibility = other
                #expect(companion.isAvailable)
            }
        }
    }

    // MARK: Heard, or not felt (owner, 2026-12-17)

    private func companion(volume: SystemVolume) -> HapticCompanion {
        HapticCompanion(mode: .fake, soundtrack: nil, backend: .recording(recording), volume: volume)
    }

    /// The device's volume at zero: the music is not heard, so nothing of the haptic music is
    /// handed to the engine, whatever the run does.
    @Test func atZeroVolumeNothingIsScheduled() async {
        let volume = SystemVolume(fake: 0)
        let companion = companion(volume: volume)
        companion.begin()
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        companion.receive(.scene(generation: 1, scene: "icon", atBeat: 4))
        await companion.settle()
        #expect(plays.isEmpty, "\(recording.entries)")
        // The glyph still shows: turning the volume up brings it all back.
        #expect(companion.isAvailable)
    }

    /// Any volume above zero: the haptic music plays.
    @Test func aboveZeroVolumeItPlays() async {
        let volume = SystemVolume(fake: 0.0625)
        let companion = companion(volume: volume)
        companion.begin()
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        #expect(plays.count == 1 && plays[0].scene == "inside")
    }

    /// The volume goes to zero mid-intro: what was handed over stops at once (the sound already
    /// stopped, so there is no fade to follow), the engine idles; up again, it comes back.
    @Test func aDropToZeroMidIntroStopsItAndRaisingBringsItBack() async {
        let volume = SystemVolume(fake: 0.5)
        let companion = companion(volume: volume)
        companion.begin()
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        #expect(plays.count == 1)
        recording.clear()

        volume.set(0)
        await companion.settle()
        #expect(recording.entries == [.stopPlayer], "\(recording.entries)")
        companion.receive(.scene(generation: 1, scene: "icon", atBeat: 8))
        await companion.settle()
        #expect(plays.isEmpty)
        #expect(!recording.entries.contains(.stopEngine))

        volume.set(0.25)
        await companion.settle()
        #expect(plays.count == 1 && plays[0].scene == "icon")
    }

    /// The volume drops while the glyph's fade-out is under way: it stops at once, not at the
    /// fade's end.
    @Test func aDropDuringTheGlyphsFadeStopsAtOnce() async {
        let volume = SystemVolume(fake: 0.5)
        let companion = companion(volume: volume)
        companion.begin()
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        companion.followMusic(.off)
        await companion.settle()
        recording.clear()
        volume.set(0)
        await companion.settle()
        #expect(recording.entries == [.stopPlayer], "\(recording.entries)")
        // The fade's own stop finds nothing left to stop.
        try? await Task.sleep(for: .seconds(FixedChoices.soundtrackMuteFade + 0.2))
        await companion.settle()
        #expect(recording.entries == [.stopPlayer], "\(recording.entries)")
    }

    /// Until the first reading of the volume, nothing is felt: it might be zero.
    @Test func anUnknownVolumeWaits() async {
        let volume = SystemVolume(fake: nil)
        let companion = companion(volume: volume)
        companion.begin()
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        #expect(plays.isEmpty)
        volume.set(0.5)
        await companion.settle()
        #expect(plays.count == 1)
    }

    /// A transport with no sound (the clock alone) is never felt, even before its reason arrives.
    @Test func aClockWithNoSoundIsNotFelt() async {
        let companion = companion()
        companion.begin()
        var clockOnly = timeline()
        clockOnly.hasAudio = false
        companion.receive(.started(clockOnly))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        #expect(plays.isEmpty, "\(recording.entries)")
        #expect(!recording.entries.contains(.startEngine(1)), "an engine for nothing heard")
    }

    /// Headphones pulled or the audio engine failed: the clock runs on with no sound, so the
    /// haptic music stops with it.
    @Test func noSoundNoFeel() async {
        let companion = companion()
        companion.begin()
        companion.receive(.started(timeline()))
        companion.receive(.scene(generation: 1, scene: "inside", atBeat: 0))
        await companion.settle()
        #expect(plays.count == 1)
        for reason in [SoundtrackAudibility.Reason.routeLost, .failed] {
            recording.clear()
            companion.audibility = .silent(reason)
            await companion.settle()
            #expect(recording.entries == [.stopPlayer], "\(reason): \(recording.entries)")
            companion.audibility = .playing
            await companion.settle()
            #expect(plays.count == 1, "\(reason)")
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
