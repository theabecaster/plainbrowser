import Foundation
import Synchronization

/// What the phone's hardware answered, for the phone check before each TestFlight cut
/// (`scripts/phone-check.sh`, docs/testing.md "The phone check"): a simulator has no motion, no
/// haptic engine and no camera, so a test there can pass while a phone fails (b91). Each count goes
/// up where the hardware answers, in Debug builds only (Release never counts); the app shows them
/// under Debug's `-PlainHardwareProbe` (`HardwareProbeWindow` in the app).
public enum HardwareProbe {
    /// Device-motion samples delivered (the Passport card's tilt).
    public static let motionSamples = Atomic<Int>(0)
    /// Haptics asked of the system (`Haptic.fire`: a held message's lift, a menu).
    public static let hapticFires = Atomic<Int>(0)
    /// Haptic engines that started (`CHHapticEngine.start` returned without error).
    public static let hapticEngineStarts = Atomic<Int>(0)
    /// Camera frames delivered (the Passport scanner, under the probe only).
    public static let cameraFrames = Atomic<Int>(0)

    /// `-PlainHardwareProbe` (Debug builds read it; Release never shows the counts).
    public static let isOn: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-PlainHardwareProbe")
        #else
        false
        #endif
    }()

    /// One line of the counts, as the probe's label reads.
    public static var line: String {
        "motion=\(motionSamples.load(ordering: .relaxed)) hapticFires=\(hapticFires.load(ordering: .relaxed)) "
            + "hapticEngine=\(hapticEngineStarts.load(ordering: .relaxed)) cameraFrames=\(cameraFrames.load(ordering: .relaxed))"
    }
}
