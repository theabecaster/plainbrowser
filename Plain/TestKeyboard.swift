#if DEBUG
import BrowserCore
import ObjectiveC
import UIKit

/// Isolated UI test runs in Debug builds: the software keyboard never minimizes for a hardware
/// keyboard.
///
/// XCUITest's typing reaches a simulator as hardware key events, so every `typeText` attaches a
/// hardware keyboard and detaches it again. When the detach lands inside the software keyboard's
/// minimize, its animation state is freed with a start that never stopped, and XCUITest waits 60 s
/// before every later step (docs/decisions.md, "UI test idle stalls"). No simulator setting turns
/// the minimize off, so UIKit's private questions answer NO here, on its own class and on the
/// accessibility one XCUITest loads later.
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
        // Accessibility installs its own version of the method once its bundle loads, after launch:
        // put ours back whenever a keyboard is about to show or the app becomes active.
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
        if let keyboard = NSClassFromString("UIKeyboard"), let meta = object_getClass(keyboard) {
            answerNo(meta, NSSelectorFromString("shouldMinimizeForHardwareKeyboard"))
        }
    }

    private static func answerNo(_ type: AnyClass, _ selector: Selector) {
        guard let method = class_getInstanceMethod(type, selector) else { return }
        if !class_addMethod(type, selector, never, method_getTypeEncoding(method)) {
            let own = class_getInstanceMethod(type, selector)!
            if method_getImplementation(own) != never { method_setImplementation(own, never) }
        }
    }
}
#endif
