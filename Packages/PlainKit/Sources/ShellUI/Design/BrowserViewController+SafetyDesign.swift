#if canImport(UIKit) && DEBUG
import FeatureUI
import Messages
import SwiftUI
import UIKit

/// Messages' safety screens on the preview engine, for captures (Debug only), until msg-ui's menus
/// open them for real. `-PlainDesign safety:<screen>`:
///
/// - `report`: the report sheet for Ana's last message, with a category picked.
/// - `reportEmpty`: a person with nothing to report (Block only).
/// - `blocked`: the Blocked list, two people.
/// - `blockedEmpty`: the Blocked list, empty.
/// - `privacy`: the Passport's privacy rows (Notifications, Read Receipts, Blocked).
/// - `notifications`: the Passport's Notifications screen, as iOS has it on this simulator.
/// - `banned`: the ban notice for rule 3.
/// - `block`: the Block confirmation.
enum SafetyDesign {
    static var engine: MessagesService?
}

extension BrowserViewController {
    func showSafetyDesign(_ screen: String) {
        let engine = SafetyDesign.engine ?? MessagesService.preview()
        SafetyDesign.engine = engine
        let safety = MessagesSafety(engine: engine)
        Task { [weak self] in
            for _ in 0..<100 where engine.conversations.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
            guard let self, let ana = engine.conversations.first(where: { $0.title == "Ana" }), let peer = ana.peer else { return }
            switch screen {
            case "report":
                let thread = engine.thread(for: ana.id)
                for _ in 0..<100 where !thread.isLoaded { try? await Task.sleep(for: .milliseconds(20)) }
                guard let last = thread.messages.last(where: { !$0.sender.isMe }) else { return }
                self.present(safety.reportSheet(for: .message(last)), animated: true)
            case "reportEmpty":
                self.present(safety.reportSheet(for: .person(Friend(id: "design-zed", handle: "zed"))), animated: true)
            case "blocked", "blockedEmpty":
                if screen == "blocked" {
                    try? await engine.block(accountID: peer.id)
                    if let ben = engine.conversations.compactMap(\.peer).first(where: { $0.handle == "ben" }) {
                        try? await engine.block(accountID: ben.id)
                    }
                }
                self.presentSafetySheet(UINavigationController(rootViewController: safety.blockedPeopleViewController()))
            case "privacy":
                let model = safety.privacyModel()
                let rows = NavigationStack {
                    List { MessagesPrivacyRows(model: model) }.navigationTitle("Passport")
                }
                self.presentSafetySheet(UIHostingController(rootView: rows))
            case "notifications":
                guard let entry = MessagesSafety.passportEntries(messages: engine).first(where: { $0.id == "messages.notifications" }) else { return }
                self.present(entry.makeViewController(), animated: true)
            case "banned":
                let notice = safety.bannedNotice(rule: 3, onSignOut: {}, onDeleteAccount: {})
                notice.modalPresentationStyle = .fullScreen
                self.present(notice, animated: true)
            case "block":
                safety.confirmBlock(peer, from: self)
            default:
                break
            }
        }
    }

    private func presentSafetySheet(_ controller: UIViewController) {
        controller.modalPresentationStyle = .formSheet
        present(controller, animated: true)
    }
}
#endif
