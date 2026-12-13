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
        let presenter = presenter ?? { [weak self] in self?.navigationController ?? self }
        PassportHost.shared.install(messages: messages, presenter: presenter)
        // Messages' privacy rows (Blocked, Read Receipts, Notifications) are the safety lane's:
        // the Passport shows the rows and presents their screens.
        PassportHost.shared.entries = {
            // Your Name in Comments: the comment where it stands, as a card's tap with no page (the
            // Passport gives way first), in the window the Passport is over: the front one when the
            // row is tapped, never the one that installed it (Codex code round 33, item 1).
            MessagesSafety.passportEntries(
                messages: messages,
                openComment: Self.frontOpener(BrowserViewController.self, presenter: presenter) { $0.openCommentFromPassport($1) }
            ).map { entry in
                PassportEntry(
                    id: entry.id, title: entry.title, systemImage: entry.systemImage, value: entry.value,
                    isShown: entry.isShown, makeViewController: entry.makeViewController
                )
            }
        }
    }

    /// The window controller a presenter's answer belongs to: the controller itself, or the root
    /// of its navigation controller.
    static func root<Window: UIViewController>(_ type: Window.Type, in controller: UIViewController?) -> Window? {
        if let window = controller as? Window { return window }
        return (controller as? UINavigationController)?.viewControllers.first as? Window
    }

    /// An open that asks `presenter` for the window at each tap: the front one then, and
    /// nothing once there is none.
    static func frontOpener<Window: UIViewController>(
        _ type: Window.Type, presenter: @escaping () -> UIViewController?, open: @escaping @MainActor (Window, CommentMentionTarget) -> Void
    ) -> @MainActor (CommentMentionTarget) -> Void {
        { target in
            guard let window = root(type, in: presenter()) else { return }
            open(window, target)
        }
    }

    /// A Your Name in Comments row tapped (design §1.4a): a tab at the site's root, the comment
    /// sheet at the comment. The Passport and its list give way first (`openCommentMention`).
    func openCommentFromPassport(_ target: CommentMentionTarget) {
        let ticket = sidePaneTicket()
        openCommentMention(
            target, check: { true }, otherwise: {}, signpost: CommentMentionSignpost(source: "passport"),
            cause: .late(ticket, door: "passport.commentMention")
        )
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
        // Notices' links in a tab here, as the app's own wiring does (AppMessages.swift).
        if PassportHost.debugScenario != nil, PassportHost.shared.prepareOpenURL == nil && PassportHost.shared.onOpenURL == nil {
            PassportHost.shared.prepareOpenURL = { [weak self] _ in
                let ticket = self?.sidePaneTicket()
                return { [weak self] url in
                    guard let self, let ticket else { return }
                    self.open(externalURL: url, cause: .late(ticket, door: "passport.url"))
                }
            }
        }
        PassportHost.shared.startDebug { [weak self] in self?.navigationController ?? self }
    }
    #endif
}
#endif
