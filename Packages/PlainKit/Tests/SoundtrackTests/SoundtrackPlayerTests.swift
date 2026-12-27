import BrowserCore
import Foundation
import os
@testable import Soundtrack
import Testing

/// The player with a stand-in for the session (the clock runs with no engine), and what it tells a
/// follower.
@Suite struct SoundtrackPlayerTests {
    private func collect(_ messages: [SoundtrackPlayer.Message], directory: URL? = nil, standIn: SoundtrackPlayer.StandIn? = { (false, false) }, until done: @escaping @Sendable (SoundtrackEvent) -> Bool) async throws -> [SoundtrackEvent] {
        let hub = SoundtrackEventHub()
        let events = hub.stream()
        let (stream, continuation) = AsyncStream.makeStream(of: SoundtrackPlayer.Message.self)
        let player = SoundtrackPlayer(directory: directory ?? SoundtrackScore.directory, silent: true, standIn: standIn, hub: hub, inbox: continuation) { _ in }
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
            // What an intro sounds has its own tests (IntroSoundTests).
            if case .sound = event { continue }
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
            .begin(run: 1, cue: .messages),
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
        #expect(timeline.generation == 1 && timeline.bpm == 96 && timeline.loopBeats == 64)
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
            .begin(run: 1, cue: .update(slide: 0, of: 3)),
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

    /// A page fell silent a moment ago and Done is tapped before the next look: no music starts just
    /// to end.
    @Test func anExitWhileSilentStartsNothing() async throws {
        let looks = OSAllocatedUnfairLock(initialState: 0)
        let events = try await collect([
            .begin(run: 1, cue: .splash),
            .event(.end(run: 1, .resolve)),
            .begin(run: 2, cue: .messages),
            .event(.end(run: 2, .cut)),
        ], standIn: { (false, looks.withLock { $0 += 1; return $0 } == 1) }, until: isStopped)
        guard case .started? = events.first else {
            Issue.record("the second run did not start")
            return
        }
        #expect(events.contains(.scene(generation: 1, scene: "messages", atBeat: 0)))
        #expect(!events.contains { if case .ending(_, .resolve) = $0 { true } else { false } })
    }

    @Test func aCommandCutsARingingEnd() async throws {
        let events = try await collect([
            .begin(run: 1, cue: .splash),
            .event(.end(run: 1, .resolve)),
            .event(.cutAll),
        ], until: isStopped)
        #expect(events.contains(.ending(generation: 1, .resolve)))
        #expect(events.last == .stopped(generation: 1, reason: .ended))
    }

    /// No manifest, or its audio files missing: silent for a failed engine, tried again, and the
    /// run's end is over at once.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func withoutItsFilesARunIsSilentAndEnds(_ manifest: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "soundtrack-empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        if manifest {
            let source = try #require(SoundtrackScore.directory)
            try FileManager.default.copyItem(at: source.appending(path: "score.json"), to: folder.appending(path: "score.json"))
        }
        let hub = SoundtrackEventHub()
        let events = hub.stream()
        let (stream, continuation) = AsyncStream.makeStream(of: SoundtrackPlayer.Message.self)
        let (states, state) = AsyncStream.makeStream(of: IntroSound.self)
        let player = SoundtrackPlayer(directory: folder, silent: true, hub: hub, inbox: continuation) { state.yield(IntroSound.decide($0)) }
        let running = Task { await player.run(stream) }
        continuation.yield(.begin(run: 1, cue: .splash))
        // The first try and the one at the due look.
        var tries = 0
        for await event in events where event == .sound(IntroSound(reason: .failed)) {
            tries += 1
            if tries == 2 { break }
        }
        continuation.yield(.event(.end(run: 1, .resolve)))
        continuation.finish()
        await running.value
        state.finish()
        let seen = await states.reduce(into: [IntroSound]()) { $0.append($1) }
        #expect(seen.contains { $0.reason == .failed } && seen.last?.reason == nil)
        // The button never blinks for a try.
        #expect(seen.allSatisfy { $0.button == .hidden }, "\(seen)")
    }
}
