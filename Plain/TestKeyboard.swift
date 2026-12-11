#if DEBUG
import BrowserCore
import ObjectiveC
import UIKit

/// Isolated UI test runs in Debug builds: the software keyboard never minimizes for a hardware
/// keyboard. Release builds have none of this, so users' keyboards behave as the system decides.
///
/// Why: XCUITest's typing reaches a simulator as hardware key events, so every `typeText`
/// attaches a hardware keyboard and detaches it again (`_UIDeviceHardwareKeyboardAvailabilityDid
/// ChangeNotification`, twice, 0.3 to 0.8 s apart). The first makes UIKit minimize the software
/// keyboard to the iPad's shortcuts bar; when the second lands inside that 0.38 s move, the move's
/// animation state is freed with a start that never stopped, and XCUITest, which counts starts
/// against stops, then waits 60 s before every later step (docs/decisions.md, "UI test idle
/// stalls"). Without the minimize there is no move to interrupt. No simulator setting turns it
/// off: the keyboard preferences tried (`AutomaticMinimizationEnabled` in three domains,
/// `SoftwareKeyboardShownByTouch`) and CoreSimulator's hardware keyboard switch all left UIKit
/// minimizing.
///
/// How: UIKit's private questions answer NO: `-[UIKeyboardImpl _shouldMinimizeForHardwareKeyboard]`
/// and `_allowMinimizeForHardwareKeyboard` (on UIKit's class and on the accessibility one
/// XCUITest loads later) and `+[UIKeyboard shouldMinimizeForHardwareKeyboard]`.
@MainActor
enum TestKeyboard {
    private static let selectors = ["_shouldMinimizeForHardwareKeyboard", "_allowMinimizeForHardwareKeyboard"]
        .map(NSSelectorFromString)
    private static let classNames = ["UIKeyboardImpl", "UIKeyboardImplAccessibility"]
    private static let never: IMP = {
        let block: @convention(block) (AnyObject) -> Bool = { _ in false }
        return imp_implementationWithBlock(block)
    }()
    private static var observers: [NSObjectProtocol] = []

    static func keepSoftwareKeyboardIfTesting() {
        guard TestIsolation.isActive, observers.isEmpty else { return }
        patch()
        // Accessibility (which XCUITest turns on) installs its own version of the method once
        // its bundle loads, after launch: put ours back whenever a keyboard is about to show or
        // the app becomes active, before any typing.
        for name in [UIResponder.keyboardWillShowNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { patch() }
            })
        }
    }

    private static func patch() {
        for name in classNames {
            guard let type = NSClassFromString(name) else { continue }
            for selector in selectors { answerNo(type, selector) }
        }
        // UIKit's own question, asked of the class.
        if let keyboard = NSClassFromString("UIKeyboard"), let meta = object_getClass(keyboard) {
            answerNo(meta, NSSelectorFromString("shouldMinimizeForHardwareKeyboard"))
        }
    }

    /// `selector` on `type` answers NO: added when `type` only inherits it, replaced when it has
    /// its own.
    private static func answerNo(_ type: AnyClass, _ selector: Selector) {
        guard let method = class_getInstanceMethod(type, selector) else { return }
        if !class_addMethod(type, selector, never, method_getTypeEncoding(method)) {
            let own = class_getInstanceMethod(type, selector)!
            if method_getImplementation(own) != never { method_setImplementation(own, never) }
        }
    }
}
#endif
