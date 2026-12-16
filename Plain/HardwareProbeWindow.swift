#if DEBUG && os(iOS)
import PerfSignposts
import FeatureUI
import UIKit

/// Debug's `-PlainHardwareProbe` (the phone check, `scripts/phone-check.sh`): a window over every
/// screen holding one label, `hardwareProbe`, with `HardwareProbe.line`, read by the phone check's
/// UI tests to prove the hardware answered (motion samples, haptics, the haptic engine, camera
/// frames). It also starts and stops one haptic engine at launch, off the main thread. Never
/// touches input: the window lets every touch through.
enum HardwareProbeWindow {
    private static var window: UIWindow?
    private static var timer: Timer?
    private static var label: UILabel?

    static func attach(to scene: UIWindowScene) {
        guard HardwareProbe.isOn, window == nil else { return }
        let window = PassThroughWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.isUserInteractionEnabled = false
        let root = UIViewController()
        root.view.backgroundColor = .clear
        let label = UILabel(frame: CGRect(x: 0, y: 0, width: 4, height: 4))
        label.alpha = 0.02
        label.accessibilityIdentifier = "hardwareProbe"
        label.isAccessibilityElement = true
        root.view.addSubview(label)
        window.rootViewController = root
        window.isHidden = false
        self.window = window
        self.label = label
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in MainActor.assumeIsolated { refresh() } }
        DispatchQueue.global(qos: .utility).async { _ = HardwareProbeHaptics.startEngine() }
    }

    private static func refresh() {
        label?.accessibilityLabel = HardwareProbe.line
        label?.text = "."
    }

    private final class PassThroughWindow: UIWindow {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    }
}
#endif
