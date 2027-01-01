/// What to do at each look at the system's find bar while it is open (`watchFindBar`).
///
/// UIKit can lose the bar (iOS 27.2): a keyboard that wakes with Command-F, or goes, makes it take the bar out and put it back without the
/// keys, counted as closed, and the bar's own Close does nothing. Asked for again, it works again.
struct FindBarWatch {
    enum Step { case wait, askAgain, end }

    /// Looks to wait for a bar on its way.
    let patience: Int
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

/// From the moment Find is asked for until it closes.
@MainActor final class FindBar: NSObject {
    /// The page or the reader Find was asked on. Only this one is ever asked again.
    private(set) weak var interaction: UIFindInteraction?
    private(set) var watch: FindBarWatch
    private weak var view: UIView?
    /// The system's.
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

    /// False once Find is over.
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

    /// Find's field is in a window of the system's in this browser's scene; a page's prompt is in the browser's own window.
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
