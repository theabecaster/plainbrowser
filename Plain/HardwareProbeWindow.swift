#if DEBUG && os(iOS)
import PerfSignposts
import FeatureUI
import UIKit

/// Debug's `-PlainHardwareProbe` (`scripts/phone-check.sh`): a window over every screen with one label,
/// `hardwareProbe`, that the phone check's UI tests read to prove the hardware answered
/// (`HardwareProbe.line`). It also starts and stops one haptic engine at launch, off the main thread.
/// The window lets every touch through.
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
