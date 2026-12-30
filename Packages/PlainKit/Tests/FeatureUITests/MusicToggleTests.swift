#if os(iOS)
@testable import FeatureUI
import Soundtrack
import Testing

/// A tap at zero volume opens the system's volume slider rather than changing the user's choice.
@MainActor
@Suite struct MusicToggleTests {
    @Test func aTapAtZeroVolumeOpensTheSliderAndNeverChangesTheChoice() {
        #expect(MusicToggle.tapAction(button: .volumeOff, volumeSilent: true, sliderShown: false) == .slider(open: true))
        #expect(MusicToggle.tapAction(button: .volumeOff, volumeSilent: true, sliderShown: true) == .slider(open: false))
    }

    @Test func theUsersOwnOffIsUndoneByOneTap() {
        #expect(MusicToggle.tapAction(button: .off, volumeSilent: false, sliderShown: false) == .toggle(openSlider: false))
        // So the tap is never one that changes nothing heard.
        #expect(MusicToggle.tapAction(button: .off, volumeSilent: true, sliderShown: false) == .toggle(openSlider: true))
        #expect(MusicToggle.tapAction(button: .on, volumeSilent: false, sliderShown: false) == .toggle(openSlider: false))
    }
}
#endif
