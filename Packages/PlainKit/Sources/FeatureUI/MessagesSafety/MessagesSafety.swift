#if os(iOS)
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UIKit

/// Messages' safety, as the other Messages screens use it (docs/messages-moderation.md): the
/// report sheet, Block and Unblock for menus, the Blocked list and privacy rows for the Passport,
/// and the ban notice. One per Messages surface; it holds no state of its own.
///
/// Msg-ui's message, conversation and profile menus call `reportSheet(for:)` and
/// `blockAction(for:presenter:)`; msg-passport links `blockedPeopleViewController()` or puts
/// `privacyModel()` in `MessagesPrivacyRows`.
public final class MessagesSafety {
    private let engine: any MessagesSafetyEngine
    /// The account was banned while acting (a `403 account_banned`): show `bannedNotice`.
    public var onBanned: (Int?) -> Void = { _ in }

    public init(engine: any MessagesSafetyEngine) {
        self.engine = engine
    }

    // MARK: Report

    /// The report sheet for a message, a conversation or a person. Present it modally.
    public func reportSheet(for target: ReportTarget) -> UIViewController {
        let model = ReportModel(target: target, engine: engine)
        weak var host: UIViewController?
        model.onBanned = { [weak self] rule in
            host?.dismiss(animated: true) { self?.onBanned(rule) }
        }
        // The sheet's content ends at the keyboard's top: hosted as is, the report's list kept no
        // room for the keyboard and the note stayed under it (keyboard pass, 2026-12-05).
        // Its room follows the keyboard live (`KeyboardFittingSheet.followsKeyboardLive`).
        let controller = KeyboardFittingSheet(rootView: ReportView(model: model) { host?.dismiss(animated: true) }, followsKeyboardLive: true)
        host = controller
        controller.modalPresentationStyle = .formSheet
        controller.sheetPresentationController?.prefersGrabberVisible = false
        controller.view.accessibilityIdentifier = "reportSheet"
        return controller
    }

    /// Whether a message menu offers Report… on `item`: only where the sheet has it to send
    /// (`MessagesSafetyEngine.canReport`).
    public func offersReport(on item: MessageItem) -> Bool { engine.canReport(item) }

    /// "Report…" for a menu: opens the report sheet over `presenter`.
    public func reportAction(for target: ReportTarget, presenter: @escaping () -> UIViewController?) -> UIAction {
        let action = UIAction(title: String(localized: "Report…"), image: UIImage(glyph: .report)) { [weak self] _ in
            guard let self, let presenter = presenter() else { return }
            presenter.present(self.reportSheet(for: target), animated: true)
        }
        action.accessibilityIdentifier = "menu.report"
        return action
    }

    // MARK: Block

    /// Block (confirmed first) or Unblock (at once), by the person's state. `presenter` is where
    /// the confirmation shows; nil uses the menu's own window.
    public func blockAction(for person: Friend, presenter: (() -> UIViewController?)? = nil) -> UIAction {
        let action: UIAction
        if person.isBlocked {
            action = UIAction(title: String(localized: "Unblock \(person.atHandle)"), image: UIImage(glyph: .unblock)) { [weak self] sent in
                guard let self else { return }
                let from = presenter?() ?? Self.presenter(for: sent.sender)
                Task { await self.setBlocked(false, person: person, from: from) }
            }
        } else {
            action = UIAction(
                title: String(localized: "Block \(person.atHandle)"), image: UIImage(glyph: .block), attributes: .destructive
            ) { [weak self] sent in
                guard let self, let from = presenter?() ?? Self.presenter(for: sent.sender) else { return }
                self.confirmBlock(person, from: from)
            }
        }
        action.accessibilityIdentifier = person.isBlocked ? "menu.unblock" : "menu.block"
        return action
    }

    /// Asks once: a block stops messages both ways and is not undone by itself (placement §5).
    public func confirmBlock(_ person: Friend, from presenter: UIViewController, completion: ((Bool) -> Void)? = nil) {
        let alert = UIAlertController(
            title: String(localized: "Block \(person.atHandle)?"),
            message: String(localized: "They can't message you or add you to groups. They aren't told."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Block"), style: .destructive) { [weak self, weak presenter] _ in
            guard let self else { return }
            Task {
                let done = await self.setBlocked(true, person: person, from: presenter)
                completion?(done)
            }
        })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in completion?(false) })
        alert.view.accessibilityIdentifier = "blockConfirm"
        presenter.present(alert, animated: true)
    }

    @discardableResult
    private func setBlocked(_ blocked: Bool, person: Friend, from presenter: UIViewController?) async -> Bool {
        let name = blocked ? Signposts.messagesBlock : Signposts.messagesUnblock
        let state = Signposts.signposter.beginInterval(name)
        defer { Signposts.signposter.endInterval(name, state) }
        do {
            if blocked { try await engine.block(accountID: person.id) } else { try await engine.unblock(accountID: person.id) }
            // A finished wait whose result is elsewhere (the person leaves the list).
            Haptic.success.play()
            return true
        } catch MessagesError.banned {
            onBanned(try? await engine.banRule())
            return false
        } catch {
            Haptic.failed.play()
            // The confirmation may still be leaving: wait for it, then say so from what is on top.
            for _ in 0..<40 where presenter?.presentedViewController?.isBeingDismissed == true {
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard var presenter else { return false }
            while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
            let alert = UIAlertController(
                title: blocked ? String(localized: "Couldn't block \(person.atHandle).") : String(localized: "Couldn't unblock \(person.atHandle)."),
                message: nil, preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel))
            presenter.present(alert, animated: true)
            return false
        }
    }

    /// The view controller a menu was opened from: the sender's window's top presented one.
    private static func presenter(for sender: Any?) -> UIViewController? {
        let view: UIView? = switch sender {
        case let view as UIView: view
        case let interaction as UIInteraction: interaction.view
        case let item as UIBarButtonItem: item.customView
        default: nil
        }
        let window = view?.window ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow
        var top = window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    // MARK: Passport

    /// The Blocked list, to push in the Passport's navigation.
    public func blockedPeopleViewController() -> UIViewController {
        let model = BlockedPeopleModel(engine: engine)
        model.onBanned = { [weak self] rule in self?.onBanned(rule) }
        let controller = UIHostingController(rootView: BlockedPeopleView(model: model))
        controller.view.accessibilityIdentifier = "blockedPeople"
        return controller
    }

    /// The model for `MessagesPrivacyRows` (Notifications, Read Receipts, Blocked).
    public func privacyModel() -> MessagesPrivacyModel {
        let model = MessagesPrivacyModel(
            engine: engine, notifications: { await MessagesPrivacyModel.systemNotifications() },
            ask: {
                _ = await PassportNotifications.ask()
                await PassportNotificationsAsk.shared.refresh()
            }
        )
        model.onBanned = { [weak self] rule in self?.onBanned(rule) }
        return model
    }

    // MARK: Ban

    /// Asks the server whether the account is banned (moderation §7.4): call it on a `403
    /// account_banned` and each time Messages opens. The rule, or nil when active or unknown.
    public func banRule() async -> Int? {
        try? await engine.banRule()
    }

    /// The ban notice in place of Messages: the rule, where to ask, Sign Out and Delete Account.
    /// The Passport shows its own (`PassportBannedView`); this one is for captures.
    public func bannedNotice(
        rule: Int?, supportURL: URL = PassportEnvironment.current().supportURL,
        onSignOut: @escaping () -> Void, onDeleteAccount: @escaping () -> Void
    ) -> UIViewController {
        let controller = UIHostingController(rootView: BannedNoticeView(
            rule: rule, supportURL: supportURL, onSignOut: onSignOut, onDeleteAccount: onDeleteAccount
        ))
        controller.view.accessibilityIdentifier = "bannedNotice"
        return controller
    }
}
#endif
