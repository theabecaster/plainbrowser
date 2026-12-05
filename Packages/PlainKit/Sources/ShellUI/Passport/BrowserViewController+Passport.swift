#if canImport(UIKit)
import FeatureUI
import Messages
import UIKit

/// The Passport in the shell (docs/research/messages.md §7): the account behind the avatar in
/// Messages, and the place Passport links land (`plainbrowser.com/@handle`, `/join#code`, and
/// Plain's own scheme), from anywhere, a cold launch included.
extension BrowserViewController {
    /// Once, when the window's Messages engine exists: the Passport can then be shown from the
    /// chip, the avatar or a link.
    /// - Parameter presenter: the window the Passport shows over, asked at each presentation (the
    ///   app's front window); nil means this window.
    public func installPassport(messages: MessagesService, presenter: (() -> UIViewController?)? = nil) {
        PassportHost.shared.install(messages: messages, presenter: presenter ?? { [weak self] in self?.navigationController ?? self })
        // Messages' privacy rows (Blocked, Read Receipts, Notifications) are the safety lane's:
        // the Passport shows the rows and presents their screens.
        PassportHost.shared.entries = {
            MessagesSafety.passportEntries(messages: messages).map { entry in
                PassportEntry(
                    id: entry.id, title: entry.title, systemImage: entry.systemImage, value: entry.value,
                    makeViewController: entry.makeViewController
                )
            }
        }
    }

    /// Shows the Passport over this window.
    public func showPassport() {
        PassportHost.shared.present()
    }

    #if DEBUG
    /// `-PlainPassport <scenario>`: the Passport on a scripted account (`PassportHost.startDebug`).
    func startPassportIfRequested() {
        PassportHost.shared.startDebug { [weak self] in self?.navigationController ?? self }
    }
    #endif
}
#endif
