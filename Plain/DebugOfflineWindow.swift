#if DEBUG && os(iOS)
import BrowserCore
import UIKit

/// Debug's offline switch for a UI test (`-PlainOfflineSwitch`, `DebugNetwork`): one small button,
/// `debug.offline`, in a window over every screen at the middle of the leading edge (not the top
/// corner: the status bar takes touches there, and a test's tap never reached it, live run
/// 2026-12-16). Its value says
/// "online" or "offline"; a tap flips Messages' network. Nothing else in the window takes a touch.
enum DebugOfflineWindow {
    private static var window: UIWindow?

    static func attach(to scene: UIWindowScene) {
        guard DebugNetwork.isSwitchOn, window == nil else { return }
        let window = ButtonOnlyWindow(windowScene: scene)
        window.windowLevel = .alert + 2
        let root = UIViewController()
        root.view.backgroundColor = .clear
        let button = UIButton(type: .system)
        button.frame = CGRect(x: 0, y: window.bounds.midY - 12, width: 24, height: 24)
        button.autoresizingMask = [.flexibleTopMargin, .flexibleBottomMargin]
        button.alpha = 0.05
        button.accessibilityIdentifier = "debug.offline"
        button.accessibilityLabel = "Offline switch"
        button.accessibilityValue = "online"
        button.addAction(UIAction { [weak button] _ in
            let now = !DebugNetwork.isOffline
            DebugNetwork.offline.store(now, ordering: .relaxed)
            button?.accessibilityValue = now ? "offline" : "online"
        }, for: .touchUpInside)
        root.view.addSubview(button)
        window.rootViewController = root
        window.isHidden = false
        self.window = window
    }

    /// Takes a touch only on its button; everything else goes to the app below.
    private final class ButtonOnlyWindow: UIWindow {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            return hit is UIButton ? hit : nil
        }
    }
}
#endif
