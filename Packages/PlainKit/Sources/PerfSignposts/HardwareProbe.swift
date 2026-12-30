import Foundation
import Synchronization

/// What the phone's hardware answered, for `scripts/phone-check.sh` (docs/testing.md, "The phone
/// check"): a simulator has no motion, no haptic engine and no camera, so a test there can pass while
/// a phone fails. Counted in Debug builds only; shown under `-PlainHardwareProbe`.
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

    /// The counts, as the probe's label reads them.
    public static var line: String {
        "motion=\(motionSamples.load(ordering: .relaxed)) hapticFires=\(hapticFires.load(ordering: .relaxed)) "
            + "hapticEngine=\(hapticEngineStarts.load(ordering: .relaxed)) cameraFrames=\(cameraFrames.load(ordering: .relaxed))"
    }
}
