#if os(iOS)
@testable import FeatureUI
import Soundtrack
import Testing

/// The music glyph with the device's volume (owner, 2026-12-17): Off at zero volume, and a tap
/// that opens the system's volume slider rather than changing the user's choice.
@MainActor
@Suite struct MusicToggleTests {
    @Test func zeroVolumeShowsOff() {
        #expect(!MusicToggle.isOff(.on, volumeSilent: false))
        #expect(MusicToggle.isOff(.on, volumeSilent: true))
        #expect(MusicToggle.isOff(.off, volumeSilent: false))
        #expect(MusicToggle.value(off: true) == "Off")
        #expect(MusicToggle.symbol(off: true) == MusicToggle.offSymbol)
    }

    @Test func aTapAtZeroVolumeOpensTheSliderAndNeverChangesTheChoice() {
        #expect(MusicToggle.tapAction(music: .on, volumeSilent: true, sliderShown: false) == .slider(open: true))
        #expect(MusicToggle.tapAction(music: .on, volumeSilent: true, sliderShown: true) == .slider(open: false))
    }

    @Test func theUsersOwnOffIsUndoneByOneTap() {
        #expect(MusicToggle.tapAction(music: .off, volumeSilent: false, sliderShown: false) == .toggle(openSlider: false))
        // Both: the music comes on and the slider opens, so the tap is never one that changes
        // nothing heard.
        #expect(MusicToggle.tapAction(music: .off, volumeSilent: true, sliderShown: false) == .toggle(openSlider: true))
        #expect(MusicToggle.tapAction(music: .on, volumeSilent: false, sliderShown: false) == .toggle(openSlider: false))
    }
}
#endif
