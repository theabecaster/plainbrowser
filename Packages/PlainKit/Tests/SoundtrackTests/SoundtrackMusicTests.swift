import BrowserCore
import Foundation
import os
@testable import Soundtrack
import Testing

/// The music glyph's choice: on at every launch, a toggle, never saved (owner, 2026-12-05).
@MainActor
@Suite struct SoundtrackMusicTests {
    private func defaults() -> UserDefaults {
        let name = "SoundtrackMusicTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// On by default, a tap toggles, and a relaunch starts on again with nothing stored.
    @Test func onEveryLaunchNeverSaved() {
        let store = defaults()
        let first = Soundtrack(mode: .off, defaults: store)
        #expect(first.music == .on)
        first.toggleMusic()
        #expect(first.music == .off)
        _ = first.begin(.splash)
        #expect(first.music == .off, "the session keeps it")
        #expect(Soundtrack(mode: .off, defaults: store).music == .on)
        first.toggleMusic()
        #expect(first.music == .on)
        #expect(store.dictionaryRepresentation().keys.allSatisfy { !Soundtrack.retiredKeys.contains($0) })
    }

    /// What an earlier build saved (the music's Off or On, the haptic music's Off) is deleted.
    @Test func earlierSavedChoicesAreDeleted() {
        let store = defaults()
        store.set("off", forKey: "PlainIntroMusic")
        store.set(true, forKey: "PlainIntroHapticsOff")
        let soundtrack = Soundtrack(mode: .off, defaults: store)
        #expect(soundtrack.music == .on)
        #expect(store.object(forKey: "PlainIntroMusic") == nil)
        #expect(store.object(forKey: "PlainIntroHapticsOff") == nil)
    }

    @Test func theGlyphShowsOnlyWhileAChoiceCanBeHeard() {
        let soundtrack = Soundtrack(mode: .off, defaults: defaults())
        #expect(!soundtrack.canChooseMusic, "no run")
        // Every state the user can come back from keeps it: Off, a lock, a call.
        for shown in [SoundtrackAudibility.playing, .silent(.muted), .silent(.inactive), .silent(.interrupted)] {
            #expect(Soundtrack.canChooseMusic(shown), "\(shown)")
        }
        for hidden in [SoundtrackAudibility.off, .silent(.otherAudio), .silent(.pageAudio), .silent(.failed), .silent(.routeLost)] {
            #expect(!Soundtrack.canChooseMusic(hidden), "\(hidden)")
        }
    }

    /// The owner's Duo: a run that begins with the music Off was silent, still and had no
    /// glyph. It is a live clock run: the follower gets the clock and the scene, and the
    /// audibility (muted) keeps the music glyph and the haptic music.
    @Test nonisolated func offAtTheStartRunsTheClockAndKeepsTheGlyphs() async throws {
        let hub = SoundtrackEventHub()
        let events = hub.stream()
        let heard = OSAllocatedUnfairLock<[SoundtrackAudibility]>(initialState: [])
        let (stream, inbox) = AsyncStream.makeStream(of: SoundtrackPlayer.Message.self)
        let player = SoundtrackPlayer(directory: SoundtrackScore.directory, silent: true, hub: hub, inbox: inbox) { audibility in
            heard.withLock { $0.append(audibility) }
        }
        let running = Task { await player.run(stream) }
        inbox.yield(.event(.music(.off)))
        inbox.yield(.begin(run: 1, cue: .promise, pageAudio: false))
        var started: SoundtrackTimeline?
        for await event in events {
            if case let .started(timeline) = event { started = timeline }
            if case .scene = event { break }
        }
        inbox.finish()
        await running.value
        #expect(started.map { !$0.hasAudio } == true, "a clock run, no sound")
        #expect(heard.withLock { $0 }.first == .silent(.muted))
        #expect(Soundtrack.canChooseMusic(.silent(.muted)))
    }
}
