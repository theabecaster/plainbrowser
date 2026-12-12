#if canImport(UIKit)
import FeatureUI
import Messages
import MessagesCore
import PerfSignposts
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
        PassportHost.shared.entries = { [weak self] in
            MessagesSafety.passportEntries(messages: messages) { target in
                // Your Name in Comments: the comment where it stands, in the front window, as a
                // card's tap with no page (the Passport gives way first).
                self?.openCommentFromPassport(target)
            }.map { entry in
                PassportEntry(
                    id: entry.id, title: entry.title, systemImage: entry.systemImage, value: entry.value,
                    isShown: entry.isShown, makeViewController: entry.makeViewController
                )
            }
        }
    }

    /// A Your Name in Comments row tapped (design §1.4a): a tab at the site's root, the comment
    /// sheet at the comment. The Passport and its list give way first (`openCommentMention`).
    func openCommentFromPassport(_ target: CommentMentionTarget) {
        openCommentMention(target, check: { true }, otherwise: {}, signpost: CommentMentionSignpost(source: "passport"))
    }

    /// Shows the Passport over this window.
    public func showPassport() {
        PassportHost.shared.present()
    }

    /// Settings' first row (docs/ui-reference.md, "Settings"): the Passport's own account, and a
    /// tap that shows the Passport over Settings. A sign-in there comes back to Settings, not
    /// to Messages: the person was in Settings. Nil while the Passport isn't installed (no
    /// Messages in this build or launch), so the row is never a dead one.
    func settingsPassport() -> SettingsPassport? {
        guard let service = PassportHost.shared.installedService else { return nil }
        return SettingsPassport(service: service) {
            Signposts.signposter.emitEvent(Signposts.settingsPassport)
            // A sign-in here skips the host's onSignedIn and onSignedUp (they open Messages), so
            // it keeps their one lasting effect: the Messages update intro never comes after one.
            PassportHost.shared.present(onClosed: { [weak service] in
                if service?.account.account != nil { UpdateIntroGate.markSeen(.messages) }
            })
        }
    }

    #if DEBUG
    /// `-PlainPassport <scenario>`: the Passport on a scripted account (`PassportHost.startDebug`).
    func startPassportIfRequested() {
        PassportHost.shared.debugOpenComment = { [weak self] target in self?.openCommentFromPassport(target) }
        PassportHost.shared.startDebug { [weak self] in self?.navigationController ?? self }
    }
    #endif
}
#endif
