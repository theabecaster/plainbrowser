import BrowserCore
import Foundation
@testable import Soundtrack
import Testing

@MainActor
@Suite struct SoundtrackMusicTests {
    private func defaults() -> UserDefaults {
        let name = "SoundtrackMusicTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func onEveryLaunchNeverSaved() {
        let store = defaults()
        let first = Soundtrack(mode: .off, defaults: store)
        #expect(first.readings.choice == nil)
        first.toggleMusic()
        #expect(first.readings.choice == .off && !first.openingTaps)
        _ = first.begin(.splash)
        #expect(first.readings.choice == .off, "the session keeps it")
        #expect(Soundtrack(mode: .off, defaults: store).readings.choice == nil)
        first.toggleMusic()
        #expect(first.readings.choice == .on)
        #expect(store.dictionaryRepresentation().keys.allSatisfy { !Soundtrack.retiredKeys.contains($0) })
    }

    @Test func earlierSavedChoicesAreDeleted() {
        let store = defaults()
        store.set("off", forKey: "PlainIntroMusic")
        store.set(true, forKey: "PlainIntroHapticsOff")
        let soundtrack = Soundtrack(mode: .off, defaults: store)
        #expect(soundtrack.readings.choice == nil)
        #expect(store.object(forKey: "PlainIntroMusic") == nil)
        #expect(store.object(forKey: "PlainIntroHapticsOff") == nil)
    }
}
