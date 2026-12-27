#if os(iOS)
@testable import FeatureUI
import Soundtrack
import Testing

/// The music glyph with the device's volume (owner, 2026-12-17): a tap at zero
/// volume opens the system's volume slider rather than changes the user's choice.
@MainActor
@Suite struct MusicToggleTests {
    @Test func aTapAtZeroVolumeOpensTheSliderAndNeverChangesTheChoice() {
        #expect(MusicToggle.tapAction(button: .volumeOff, volumeSilent: true, sliderShown: false) == .slider(open: true))
        #expect(MusicToggle.tapAction(button: .volumeOff, volumeSilent: true, sliderShown: true) == .slider(open: false))
    }

    @Test func theUsersOwnOffIsUndoneByOneTap() {
        #expect(MusicToggle.tapAction(button: .off, volumeSilent: false, sliderShown: false) == .toggle(openSlider: false))
        // Both: the music comes on and the slider opens, so the tap is never one that changes
        // nothing heard.
        #expect(MusicToggle.tapAction(button: .off, volumeSilent: true, sliderShown: false) == .toggle(openSlider: true))
        #expect(MusicToggle.tapAction(button: .on, volumeSilent: false, sliderShown: false) == .toggle(openSlider: false))
    }
}
#endif
