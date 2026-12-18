import ShellUI
import UIKit

/// Plain's application object, for one thing: a tab switch's key hand-off still waiting runs
/// before a hardware key is dispatched (`KeyHandoff`). UIKit fixes a key's responder as the
/// application dispatches it, so a window's own `sendEvent` would be too late: the key could reach
/// the page the switch took off screen.
final class PlainApplication: UIApplication {
    override func sendEvent(_ event: UIEvent) {
        if event is UIPressesEvent { KeyHandoff.settleBeforeKey() }
        super.sendEvent(event)
    }
}
