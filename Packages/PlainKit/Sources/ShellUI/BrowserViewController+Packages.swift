#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import PerfSignposts
import UIKit
import WebEngine

// Saved packages (docs/research/tracking-codes.md): one model per window profile, owned by
// `FeatureSheets`, handed to Messages' conversations (strips and the naming card).

extension BrowserViewController {
    func wirePackages() {
        sheets.packagesChanged = { [weak self] model in self?.packagesDidChange(model) }
    }

    /// The window's profile (or its database) changed: Messages' strips follow its packages.
    func packagesDidChange(_ model: PackagesModel?) {
        messagesUI.surface?.packages = model
        sidePaneUI.controller?.messages?.packages = model
    }

    /// More's places row: Packages, once something is saved (tracking-codes §7.5).
    func packagesMenuItem() -> UIAction? {
        guard let model = sheets.packages(), model.hasPackages else { return nil }
        let item = UIAction(title: PackagesWording.packages, image: UIImage(systemName: "shippingbox")) { [weak self] _ in
            self?.showPackages(opening: nil)
        }
        item.accessibilityIdentifier = "menu.packages"
        return item
    }

    /// A saved package's detail, by key (from a strip, a menu or the page sheet).
    func showPackage(key: String, from source: String) {
        Signposts.signposter.emitEvent(Signposts.packageDetail, "\(source, privacy: .public)")
        // From a chat in the side pane or the Messages sheet: the Packages sheet goes over it.
        if presentedViewController != nil {
            closeSheet { [weak self] in self?.showPackages(opening: key) }
        } else {
            showPackages(opening: key)
        }
    }

    /// A carrier's page in a new tab, as a chat's link opens.
    private func openPackagePage(_ url: URL) {
        let tab = session.tabs.newTab(url: url)
        tab.load(url)
        show(tab)
    }

    /// The Packages sheet, at a package's detail when `opening` names one.
    func showPackages(opening key: String?) {
        let actions = PackagesActions(
            track: { [weak self] package in
                // The carrier's own page, from Plain's own table (owner, 2026-12-18).
                guard let url = package.carrier.trackingURL(for: package.key) ?? package.carrier.trackingPage else { return }
                if package.carrier.trackingURL(for: package.key) == nil { UIPasteboard.plain.string = package.key }
                self?.closeSheet { self?.openPackagePage(url) }
            },
            mentions: { [weak self] key in await self?.messagesModel?.packageMentions(key: key) ?? [] },
            chatTitle: { [weak self] id in self?.messagesModel?.summary(id)?.title },
            openMention: { [weak self] mention in
                self?.closeSheet {
                    _ = self?.showMessages(opening: mention.conversationID, revealing: mention.messageID, cause: .user)
                }
            }
        )
        let sheet = sheets.packagesSheet(opening: key, actions: actions, onDone: { [weak self] in self?.closeSheet() })
        present(sheet, signpost: Signposts.packagesShow)
    }
}
#endif
