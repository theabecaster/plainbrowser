import BrowserCore
import Testing
@testable import WebEngine

/// The one answer to "does any page have media" (docs/research/lobby-music.md §1.1 rule 3).
@MainActor
@Suite struct PageMediaPresenceTests {
    @Test func anyTabWithMediaCountsUntilTheLastOneStops() {
        let presence = PageMediaPresence()
        var changes = 0
        presence.onChange = { changes += 1 }
        let a = TabID(), b = TabID()
        #expect(!presence.hasMedia && presence.generation == 0)
        presence.update(a, hasMedia: true)
        #expect(presence.hasMedia && changes == 1 && presence.generation == 1)
        // A second tab, a repeat and a tab that never had any change nothing.
        presence.update(b, hasMedia: true)
        presence.update(a, hasMedia: true)
        presence.update(TabID(), hasMedia: false)
        #expect(presence.hasMedia && changes == 1)
        presence.update(a, hasMedia: false)
        #expect(presence.hasMedia && changes == 1)
        presence.update(b, hasMedia: false)
        #expect(!presence.hasMedia && changes == 2 && presence.generation == 2)
    }

    #if canImport(UIKit)
    @Test func aTabsOwnFlagsReachTheSharedAnswer() async throws {
        let harness = try await Harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        let before = PageMediaPresence.shared.generation
        #expect(!tab.hasPageMedia)
        // Muted playback, picture in picture, fullscreen and capture all count.
        for keyPath in [\Tab.isPlayingMedia, \Tab.isInPictureInPicture, \Tab.isFullscreen, \Tab.isCapturingMedia, \Tab.isPlayingAudibly] {
            tab.set(keyPath, true)
            #expect(tab.hasPageMedia && PageMediaPresence.shared.hasMedia)
            tab.set(keyPath, false)
            #expect(!tab.hasPageMedia)
        }
        // A teardown clears the tab, and a closed tab is forgotten whatever it last said.
        tab.set(\.isPlayingMedia, true)
        tab.set(\.isCapturingMedia, true)
        tab.resetMediaState()
        #expect(!tab.hasPageMedia)
        tab.set(\.isFullscreen, true)
        let generation = PageMediaPresence.shared.generation
        #expect(generation > before)
        // A flag that is not media is not reported.
        tab.set(\.isPDF, true)
        #expect(PageMediaPresence.shared.generation == generation)
        harness.pool.close(tab)
        #expect(PageMediaPresence.shared.generation > generation)
    }
    #endif
}
