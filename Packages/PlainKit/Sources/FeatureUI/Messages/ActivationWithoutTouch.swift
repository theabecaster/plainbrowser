#if os(iOS)
import UIKit

/// A control that acts on an assistive activation of its own (`accessibilityActivate`, a VoiceOver
/// double tap that is not delivered as a touch) says so first, with itself as the object: a shell
/// that closes something over it at a touch (the search sheet over the side pane) does the same
/// here, before the control acts.
public extension Notification.Name {
    static let plainActivatesWithoutTouch = Notification.Name("plain.activatesWithoutTouch")
}

enum ActivationWithoutTouch {
    @MainActor static func announce(_ view: UIView) {
        NotificationCenter.default.post(name: .plainActivatesWithoutTouch, object: view)
    }
}
#endif
