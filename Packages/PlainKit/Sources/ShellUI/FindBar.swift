/// What to do at each look at the system's find bar while it is open (`watchFindBar`).
///
/// UIKit can lose the bar: a keyboard that wakes with Command-F, or goes, makes it rebuild the
/// keyboard's area, which holds the bar. It takes the bar out and puts it back without the keys, counts
/// it as closed, and the bar's own Close does nothing (iOS 27.2). Asked for again, it works again.
struct FindBarWatch {
    enum Step { case wait, askAgain, end }

    /// Looks to wait for a bar that is on its way.
    let patience: Int
    /// UIKit took the bar out with its keys, and it does not show again yet.
    private(set) var isLost = false
    private var hasShown = false
    private var checks = 0
    /// Once for each Find, and once more for each keyboard that connects.
    private var mayAskAgain = true

    init(patience: Int) { self.patience = patience }

    mutating func keyboardConnected() { mayAskAgain = true }

    /// Never a close by the person: the bar stays in its window for that until it is gone.
    mutating func barTakenOut() {
        guard mayAskAgain else { return }
        isLost = true
        hasShown = false
        checks = 0
    }

    /// - Parameters:
    ///   - isSamePage: The page Find was asked on is still the one on screen.
    ///   - isBack: The bar is in a window.
    ///   - isCovered: Something over the page has the keys now, or a sheet is up.
    mutating func check(isSamePage: Bool, shows: Bool, isBack: Bool, isCovered: Bool) -> Step {
        guard isSamePage else { return .end }
        checks += 1
        if shows {
            hasShown = true
            isLost = false
        } else if isLost, isBack, mayAskAgain {
            guard !isCovered else { return .end }
            mayAskAgain = false
            return .askAgain
        }
        return !shows && (hasShown || checks >= patience) ? .end : .wait
    }
}

#if canImport(UIKit)
import BrowserCore
import UIKit

/// The system's find bar from the moment Find is asked for until it closes.
@MainActor final class FindBar: NSObject {
    /// The page or the reader Find was asked on. Only this one is ever asked again.
    private(set) weak var interaction: UIFindInteraction?
    private(set) var watch: FindBarWatch
    private weak var view: UIView?
    /// The bar's own field, the system's.
    private weak var field: UITextField?

    init(on interaction: UIFindInteraction?, over view: UIView) {
        self.interaction = interaction
        self.view = view
        watch = FindBarWatch(patience: Int((FixedChoices.findBarShowWait / FixedChoices.findBarCloseCheck).rounded(.up)))
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(fieldBegan), name: UITextField.textDidBeginEditingNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillHide), name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    func keyboardConnected() { watch.keyboardConnected() }

    private var shows: Bool { interaction?.isFindNavigatorVisible == true }

    /// One look, and what it asks for: the bar again, at most. False once Find is over.
    func isStillOn(_ current: UIFindInteraction?, isCovered: Bool) -> Bool {
        let isSamePage = interaction != nil && interaction === current
        switch watch.check(isSamePage: isSamePage, shows: shows, isBack: field?.window != nil, isCovered: isCovered) {
        case .wait: return true
        case .end: return false
        case .askAgain:
            interaction?.presentFindNavigator(showingReplace: false)
            return true
        }
    }

    /// Find's field is in a window of the system's in this browser's scene, and takes the keys while
    /// Find shows. A page's prompt is in the browser's own window.
    @objc private func fieldBegan(_ notification: Notification) {
        guard shows, let began = notification.object as? UITextField, let window = began.window, let own = view?.window,
              window !== own, window.windowScene === own.windowScene else { return }
        field = began
    }

    /// Sent while UIKit has the bar out of its window. When a person closes Find, it is still in.
    @objc private func keyboardWillHide() {
        guard let field, field.window == nil, !shows else { return }
        watch.barTakenOut()
    }
}
#endif
