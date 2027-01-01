#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import PerfSignposts
import UIKit
import WebEngine

// Saved packages: one model per window profile, owned by `FeatureSheets`.

extension BrowserViewController {
    func wirePackages() {
        sheets.packagesChanged = { [weak self] model in self?.packagesDidChange(model) }
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if TestIsolation.isActive, let index = arguments.firstIndex(of: "-PlainPackagePagesTestSite"), index + 1 < arguments.count {
            PackagePagesTestSite.origin = arguments[index + 1]
        }
        #endif
    }

    /// The window's profile (or its database) changed.
    func packagesDidChange(_ model: PackagesModel?) {
        messagesUI.surface?.packages = model
        sidePaneUI.controller?.messages?.packages = model
        applyPagePackage()
    }

    /// Always there; dimmed only while the database opens.
    func packagesMenuItem() -> UIAction {
        let model = sheets.packages()
        // For the next time More opens: iCloud may bring packages meanwhile.
        model?.refresh()
        let item = UIAction(title: PackagesWording.packages, image: UIImage(systemName: "shippingbox")) { [weak self] _ in
            self?.showPackages(opening: nil)
        }
        if model == nil { item.attributes = .disabled }
        item.accessibilityIdentifier = "menu.packages"
        return item
    }

    func showPackage(key: String, from source: String) {
        Signposts.signposter.emitEvent(Signposts.packageDetail, "\(source, privacy: .public)")
        if presentedViewController != nil {
            closeSheet { [weak self] in self?.showPackages(opening: key) }
        } else {
            showPackages(opening: key)
        }
    }

    /// Only when the page holds a code or is a carrier's tracking page with one in its address, never in a private
    /// tab. Two or more codes: a menu of them.
    func savePackageMenuItem(for tab: Tab, url: URL) -> UIMenuElement? {
        guard !tab.isPrivate else { return nil }
        var codes = tab.pagePackageCodesURL == url ? tab.pagePackageCodes : []
        if let addressed = pagePackageOnScreen, tab.url == url {
            codes.removeAll { $0.key == addressed.key }
            codes.insert(addressed, at: 0)
        }
        guard !codes.isEmpty, let model = sheets.packages() else { return nil }
        let title = tab.title
        func item(_ code: PackageCode, named: Bool) -> UIAction {
            let saved = model.savedKeys.contains(code.key)
            let label = named ? "\(code.carrier.name) · \(PackageCode.shortened(code.key))"
                : saved ? PackagesWording.packageSavedTitle : PackagesWording.savePackageEllipsisTitle
            let action = UIAction(title: label, image: UIImage(systemName: saved ? "shippingbox.fill" : "shippingbox")) { [weak self] _ in
                // Decided at the tap: the page may have moved on, and the code may have been saved since.
                guard let self, self.currentTab === tab, tab.url == url, model.isLoaded else { return }
                if model.savedKeys.contains(code.key) {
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

    private func savePagePackage(_ code: PackageCode, url: URL, title: String?) {
        guard let model = sheets.packages() else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.packageSaveCard)
        let suggestion = PackagesWording.suggestion(carrier: code.carrier, from: nil)
        let save: (String) -> Void = { name in
            Task { await model.save(code, name: name, sourceURL: url, sourceTitle: title) }
        }
        let card = traitCollection.horizontalSizeClass == .compact
            ? PackageNameCard(suggestion: suggestion, dockedIn: nil, onSave: save)
            : PackageNameCard(suggestion: suggestion, currentSource: { [weak self] in self?.moreSource }, onSave: save)
        // After the page sheet has gone: one sheet at a time.
        let show = { [weak self] () -> Void in
            self?.present(card, animated: true) { Signposts.signposter.endInterval(Signposts.packageSaveCard, interval) }
        }
        if presentedViewController != nil { closeSheet(then: show) } else { show() }
    }

    /// The carrier's app when it claims the address, else a new tab. `ticket` holds the tap's intent across the
    /// sheet's close.
    private func openPackagePage(_ url: URL, ticket: IntentGate.Ticket) {
        Task { await openLink(url, from: .packages, cause: .late(ticket, door: "packages.track")) }
    }

    /// At a package's detail when `opening` names one, or at Add Package with a page's code filled in (`adding`).
    func showPackages(opening key: String?, adding seed: PackageAddSeed? = nil) {
        let actions = PackagesActions(
            track: { [weak self] package in
                guard let self else { return }
                // A code saved by hand with no carrier: a search for it with the person's engine.
                let search = package.carrier == .other ? self.data.searchEngine.resultsURL(for: package.key) : nil
                guard let url = search ?? package.carrier.trackingURL(for: package.key) ?? package.carrier.trackingPage else { return }
                if search == nil, package.carrier.trackingURL(for: package.key) == nil { UIPasteboard.plain.string = package.key }
                let ticket = self.sidePaneUI.ticket()
                self.closeSheet { [weak self] in self?.openPackagePage(url, ticket: ticket) }
            },
            mentions: { [weak self] key in await self?.messagesModel?.packageMentions(key: key) ?? [] },
            chatTitle: { [weak self] id in self?.messagesModel?.summary(id)?.title },
            openMention: { [weak self] mention in
                guard let self else { return }
                let ticket = self.sidePaneUI.ticket()
                self.closeSheet { [weak self] in
                    _ = self?.showMessages(
                        opening: mention.conversationID, revealing: mention.messageID, cause: .late(ticket, door: "packages.mention")
                    )
                }
            }
        )
        let sheet = sheets.packagesSheet(opening: key, adding: seed, actions: actions, onDone: { [weak self] in self?.closeSheet() })
        present(sheet, signpost: Signposts.packagesShow)
    }
}
#endif
