import BrowserCore
import Foundation
@testable import Soundtrack
import Testing

/// The music glyph's choice: Automatic by default, the tap's cycle, one remembered choice.
@MainActor
@Suite struct SoundtrackMusicTests {
    private func defaults() -> UserDefaults {
        let name = "SoundtrackMusicTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func automaticByDefaultAndRemembered() {
        let store = defaults()
        let first = Soundtrack(mode: .off, defaults: store)
        #expect(first.music == .automatic)
        #expect(store.object(forKey: FixedChoices.soundtrackMusicKey) == nil)
        first.cycleMusic()
        #expect(first.music == .off)
        #expect(Soundtrack(mode: .off, defaults: store).music == .off)
        first.cycleMusic()
        #expect(first.music == .on)
        #expect(Soundtrack(mode: .off, defaults: store).music == .on)
        // Back to Automatic only by name (no tap goes there): the key goes.
        first.setMusic(.automatic)
        #expect(store.object(forKey: FixedChoices.soundtrackMusicKey) == nil)
    }

    @Test func theGlyphShowsOnlyWhileAChoiceCanBeHeard() {
        let soundtrack = Soundtrack(mode: .off, defaults: defaults())
        #expect(!soundtrack.canChooseMusic, "no run")
    }
}
