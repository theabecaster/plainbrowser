#if os(iOS)
import UIKit

/// Posted by a control, with itself as the object, before it acts on an assistive activation that
/// is not delivered as a touch (`accessibilityActivate`): a shell that closes something at a touch
/// (the search sheet over the side pane) closes it then too.
public extension Notification.Name {
    static let plainActivatesWithoutTouch = Notification.Name("plain.activatesWithoutTouch")
}

enum ActivationWithoutTouch {
    @MainActor static func announce(_ view: UIView) {
        NotificationCenter.default.post(name: .plainActivatesWithoutTouch, object: view)
    }
}
#endif
