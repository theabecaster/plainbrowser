#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Soundtrack
import Testing
import UIKit

/// What counts as one of Plain's places on screen (docs/research/lobby-music.md §1.2, §1.3), and
/// what the place's glyph says.
@MainActor
@Suite struct LobbyPlaceTests {
    private typealias Detent = UISheetPresentationController.Detent.Identifier

    @Test func onlyAFullSheetOverADimmedPageIsAPlace() {
        func isPlace(_ presented: Bool, _ style: UIModalPresentationStyle, _ detents: [Detent] = [], _ selected: Detent? = nil) -> Bool {
            LobbyProbeController.isFullSheet(isPresented: presented, style: style, detents: detents, selected: selected)
        }
        // Settings, History and the rest: a form sheet (a page sheet on a phone, a card on a
        // wide screen), the page dimmed behind it.
        #expect(isPlace(true, .formSheet))
        #expect(isPlace(true, .pageSheet))
        #expect(isPlace(true, .pageSheet, [.large]))
        #expect(isPlace(true, .fullScreen))
        // The side pane beside a page (never presented), a popover, a medium detent: a page shows.
        #expect(!isPlace(false, .formSheet))
        #expect(!isPlace(true, .popover))
        #expect(!isPlace(true, .pageSheet, [.medium, .large]))
        #expect(!isPlace(true, .pageSheet, [.medium, .large], .medium))
        // Pulled up to its full size, the same sheet is one.
        #expect(isPlace(true, .pageSheet, [.medium, .large], .large))
        #expect(!isPlace(true, .custom))
    }

    @Test func theGlyphReadsEachChoiceAsItIs() {
        #expect(LobbyGlyph.value(sound: .automatic, haptics: true) == "Sound Automatic, Haptic Music On")
        #expect(LobbyGlyph.value(sound: .off, haptics: false) == "Sound Off, Haptic Music Off")
        // No Taptic Engine: the sound alone.
        #expect(LobbyGlyph.value(sound: .on, haptics: nil) == "Sound On")
    }

    @Test func anIsolatedRunHasNoLobbyMusic() {
        // No flags: nothing is observed, nothing begins, and the glyph never shows.
        let music = LobbyMusic(arguments: [TestIsolation.inMemoryArgument])
        music.enter(.settings, key: AnyHashable(1), window: nil, cancelledDismissal: false)
        #expect(!music.hasRun && !music.glyphShown)
        music.leave(key: AnyHashable(1))
    }

    @Test func theTouchWatchSeesTouchesAndTakesNone() {
        let watch = LobbyTouchWatch { _ in }
        #expect(!watch.cancelsTouchesInView && !watch.delaysTouchesBegan && !watch.delaysTouchesEnded)
        let other = UITapGestureRecognizer()
        #expect(!watch.canPrevent(other) && !watch.canBePrevented(by: other))
        #expect(watch.gestureRecognizer(watch, shouldRecognizeSimultaneouslyWith: other))
        #expect(!watch.isDown)
    }
}
#endif
