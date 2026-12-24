import BrowserCore
import Foundation
import os
@testable import Soundtrack
import Testing

/// The player with the clock alone (the music off from the start: no engine, no sound), and what it
/// tells a follower.
@Suite struct SoundtrackPlayerTests {
    private func collect(_ messages: [SoundtrackPlayer.Message], directory: URL? = nil, until done: @escaping @Sendable (SoundtrackEvent) -> Bool) async throws -> [SoundtrackEvent] {
        let hub = SoundtrackEventHub()
        let events = hub.stream()
        let (stream, continuation) = AsyncStream.makeStream(of: SoundtrackPlayer.Message.self)
        let player = SoundtrackPlayer(directory: directory ?? SoundtrackScore.directory, silent: true, hub: hub, inbox: continuation) { _ in }
        let running = Task { await player.run(stream) }
        for message in messages { continuation.yield(message) }
        // Bounded: a missing last event fails the test instead of hanging the suite.
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            continuation.finish()
            hub.send(.stopped(generation: -1, reason: .failed))
        }
        var seen: [SoundtrackEvent] = []
        for await event in events {
            if event == .stopped(generation: -1, reason: .failed) {
                Issue.record("timed out after \(seen)")
                break
            }
            seen.append(event)
            if done(event) { break }
        }
        timeout.cancel()
        continuation.finish()
        await running.value
        return seen
    }

    private func isStopped(_ event: SoundtrackEvent) -> Bool {
        if case .stopped = event { return true }
        return false
    }

    @Test func aFollowerGetsTheClockAndEveryTransitionWithNoSound() async throws {
        let before = HostClock.now
        let events = try await collect([
            .event(.music(.off)),
            .begin(run: 1, cue: .messages, pageAudio: false),
            .event(.move(run: 1, cue: .passportHandle)),
            .event(.accent(run: 1, .stamp)),
            // Inside two beats of the first: the mix moves, no second figure.
            .event(.move(run: 1, cue: .passportPrint)),
            .event(.end(run: 1, .resolve)),
            .event(.end(run: 1, .cut)),
        ], until: isStopped)

        guard case let .started(timeline) = try #require(events.first) else {
            Issue.record("the first event is not started")
            return
        }
        #expect(timeline.generation == 1 && !timeline.hasAudio && timeline.bpm == 96 && timeline.loopBeats == 64)
        #expect(timeline.beatZeroHostTime >= before)
        #expect(events[1] == .scene(generation: 1, scene: "messages", atBeat: 0))

        // The move: a scene on the eighth-note grid, and its figure on the same beat.
        guard case let .scene(_, scene, beat) = events[2], case let .oneShot(_, stingerID, clip, at, host) = events[3] else {
            Issue.record("no scene and figure after the move: \(events)")
            return
        }
        #expect(scene == "passportHandle" && clip == "step-1")
        #expect(beat == at && (beat * 2).rounded() == beat * 2 && beat >= 0)
        #expect(host == timeline.hostTime(ofBeat: at))
        // It is announced before its beat.
        #expect(host > before)

        guard case let .oneShot(_, stampID, stamp, _, _) = events[4] else {
            Issue.record("no stamp: \(events)")
            return
        }
        #expect(stamp == "stamp" && stampID != stingerID)

        // The second move, too soon for a figure: the scene alone.
        guard case let .scene(_, second, _) = events[5] else {
            Issue.record("no second scene: \(events)")
            return
        }
        #expect(second == "passportPrint")

        // The resolve: accepted, the stinger cleared (the stamp rings on), the ending on the grid.
        #expect(events[6] == .ending(generation: 1, .resolve))
        #expect(events[7] == .cancelled(generation: 1, ids: [stingerID]))
        guard case let .oneShot(_, endingID, ending, endingBeat, _) = events[8] else {
            Issue.record("no ending: \(events)")
            return
        }
        #expect(ending == "ending" && (endingBeat * 2).rounded() == endingBeat * 2 && endingBeat >= at)

        // The cut: what was still to sound is cancelled, then the transport stops.
        #expect(events[9] == .cancelled(generation: 1, ids: [stampID, endingID]))
        #expect(events[10] == .stopped(generation: 1, reason: .ended))
        #expect(events.count == 11)
    }

    @Test func aFadeEndsByItselfAndCancelsWhatWasWaiting() async throws {
        let events = try await collect([
            .event(.music(.off)),
            .begin(run: 1, cue: .update(slide: 0, of: 3), pageAudio: false),
            .event(.move(run: 1, cue: .update(slide: 1, of: 3))),
            .event(.end(run: 1, .fade)),
        ], until: isStopped)
        #expect(events.contains(.scene(generation: 1, scene: "update-1", atBeat: 0)))
        #expect(events.contains(.ending(generation: 1, .fade)))
        #expect(events.contains { if case .cancelled = $0 { true } else { false } })
        // No ending clip on a fade.
        #expect(!events.contains { if case let .oneShot(_, _, clip, _, _) = $0 { clip == "ending" } else { false } })
        #expect(events.last == .stopped(generation: 1, reason: .ended))
    }

    @Test func aRunOverTheUsersAudioSaysNothing() async throws {
        // A page's audio: no transport, so a follower hears nothing; the next run is heard.
        let events = try await collect([
            .event(.music(.off)),
            .begin(run: 1, cue: .messages, pageAudio: true),
            .event(.move(run: 1, cue: .passportHandle)),
            .event(.end(run: 1, .resolve)),
            .begin(run: 2, cue: .splash, pageAudio: false),
            .event(.end(run: 2, .cut)),
        ], until: isStopped)
        #expect(events.count == 3)
        #expect(events[1] == .scene(generation: 1, scene: "splash", atBeat: 0))
        #expect(events[2] == .stopped(generation: 1, reason: .ended))
    }

    /// The player asks by itself: once no page sounds the run comes back, on the scene it is on by
    /// then, with nothing sent to it.
    @Test func aPageThatWentQuietBringsTheRunBack() async throws {
        let page = UUID()
        PageAudio.setSounding(true, by: page)
        #expect(PageAudio.isSounding)
        PageAudio.setSounding(false, by: page)
        let events = try await collect([
            .event(.music(.off)),
            .begin(run: 1, cue: .messages, pageAudio: true),
            .event(.move(run: 1, cue: .passportHandle)),
        ]) { if case .scene = $0 { true } else { false } }
        guard case .started = try #require(events.first) else {
            Issue.record("no start: \(events)")
            return
        }
        #expect(events.last == .scene(generation: 1, scene: "passportHandle", atBeat: 0))
    }

    /// The manifest alone (the audio files missing): the clock still runs and an ending still ends.
    @Test func withoutItsAudioFilesTheClockStillRunsAndEnds() async throws {
        let source = try #require(SoundtrackScore.directory)
        let folder = FileManager.default.temporaryDirectory.appending(path: "soundtrack-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.copyItem(at: source.appending(path: "score.json"), to: folder.appending(path: "score.json"))
        // No VoiceOver here: the rules ask for sound, the files fail, the clock takes over.
        let events = try await collect([
            .begin(run: 1, cue: .splash, pageAudio: false),
            .event(.move(run: 1, cue: .promise)),
            .event(.end(run: 1, .fade)),
        ], directory: folder, until: isStopped)
        guard case let .started(timeline) = try #require(events.first) else {
            Issue.record("no clock: \(events)")
            return
        }
        #expect(!timeline.hasAudio)
        #expect(events.contains(.ending(generation: timeline.generation, .fade)))
        #expect(events.last == .stopped(generation: timeline.generation, reason: .ended))
    }

    @Test func aCommandCutsARingingEnd() async throws {
        let events = try await collect([
            .event(.music(.off)),
            .begin(run: 1, cue: .splash, pageAudio: false),
            .event(.end(run: 1, .resolve)),
            .event(.cutAll),
        ], until: isStopped)
        #expect(events.contains(.ending(generation: 1, .resolve)))
        #expect(events.last == .stopped(generation: 1, reason: .ended))
    }

    /// No manifest at all: nothing runs, and an ending is still over (the next run is heard).
    @Test func withNoManifestAnEndingStillEnds() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "soundtrack-empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let hub = SoundtrackEventHub()
        let (stream, continuation) = AsyncStream.makeStream(of: SoundtrackPlayer.Message.self)
        let states = OSAllocatedUnfairLock(initialState: [SoundtrackAudibility]())
        let player = SoundtrackPlayer(directory: folder, silent: true, hub: hub, inbox: continuation) { state in states.withLock { $0.append(state) } }
        let running = Task { await player.run(stream) }
        continuation.yield(.begin(run: 1, cue: .splash, pageAudio: false))
        continuation.yield(.event(.end(run: 1, .resolve)))
        // Off by the ending itself, while the player still runs (ending the stream would cut).
        for _ in 0 ..< 200 where states.withLock({ $0.last }) != .off { try await Task.sleep(for: .milliseconds(10)) }
        #expect(states.withLock { $0 } == [.silent(.failed), .off])
        continuation.finish()
        await running.value
    }
}
