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
        sheets.packageStatusSource = MessagesEntry.packageStatusSource
        sheets.packagesChanged = { [weak self] model in self?.packagesDidChange(model) }
    }

    /// The window's profile (or its database) changed: Messages' strips follow its packages.
    func packagesDidChange(_ model: PackagesModel?) {
        if let model, model.statusSource == nil { model.statusSource = MessagesEntry.packageStatusSource }
        messagesUI.surface?.packages = model
        sidePaneUI.controller?.messages?.packages = model
    }

    /// iOS woke Plain in the background: the window's packages read what the app's refresh wrote.
    public func packagesRefreshedInBackground() {
        sheets.packages()?.refresh()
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

    /// The page menu's Save Package, when the page holds a code (strong forms, §7.4), never in a
    /// private tab. Saved: Package Saved in the accent, which opens its detail. Two or more
    /// codes: a menu of them.
    func savePackageMenuItem(for tab: Tab, url: URL) -> UIMenuElement? {
        guard !tab.isPrivate, !tab.pagePackageCodes.isEmpty, let model = sheets.packages() else { return nil }
        let codes = tab.pagePackageCodes
        let title = tab.title
        func item(_ code: PackageCode, named: Bool) -> UIAction {
            let saved = model.savedKeys.contains(code.key)
            let label = named ? "\(code.carrier.name) · \(PackageCode.shortened(code.key))"
                : saved ? PackagesWording.packageSavedTitle : PackagesWording.savePackageEllipsisTitle
            let action = UIAction(title: label, image: UIImage(systemName: saved ? "shippingbox.fill" : "shippingbox")) { [weak self] _ in
                guard let self else { return }
                if saved {
                    self.showPackage(key: code.key, from: "page")
                } else {
                    self.savePagePackage(code, url: url, title: title)
                }
            }
            if saved { action.state = .on }
            action.accessibilityIdentifier = "menu.savePackage"
            return action
        }
        if codes.count == 1 { return item(codes[0], named: false) }
        let menu = UIMenu(
            title: PackagesWording.savePackageEllipsisTitle, image: UIImage(systemName: "shippingbox"),
            children: codes.prefix(FixedChoices.packagePagePieces).map { item($0, named: true) }
        )
        return menu
    }

    /// The naming card on More, the suggestion "UPS package"; the page is kept as its source.
    private func savePagePackage(_ code: PackageCode, url: URL, title: String?) {
        guard let model = sheets.packages() else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.packageSaveCard)
        let card = PackageNameCard(suggestion: PackagesWording.suggestion(carrier: code.carrier, from: nil), sourceItem: moreSource) { name in
            Task { await model.save(code, name: name, sourceURL: url, sourceTitle: title) }
        }
        // After the page sheet has gone: one sheet at a time.
        let show = { [weak self] () -> Void in
            self?.present(card, animated: true) { Signposts.signposter.endInterval(Signposts.packageSaveCard, interval) }
        }
        if presentedViewController != nil { closeSheet(then: show) } else { show() }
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
            },
            signIn: { [weak self] in
                // Messages opens on its sign-in when signed out.
                self?.closeSheet { _ = self?.showMessages(cause: .user) }
            }
        )
        let sheet = sheets.packagesSheet(opening: key, actions: actions, onDone: { [weak self] in self?.closeSheet() })
        present(sheet, signpost: Signposts.packagesShow)
        // Live status for what is due (docs/messages-api.md §16b), off the main thread.
        if let model = sheets.packages() {
            Task { await model.refreshStatuses(reason: .opened) }
        }
    }
}
#endif
