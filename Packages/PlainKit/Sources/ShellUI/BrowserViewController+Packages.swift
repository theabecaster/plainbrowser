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
        #if DEBUG
        // UI tests: a local stand-in for the carriers' sites (`PackagePagesTestSite`).
        let arguments = ProcessInfo.processInfo.arguments
        if TestIsolation.isActive, let index = arguments.firstIndex(of: "-PlainPackagePagesTestSite"), index + 1 < arguments.count {
            PackagePagesTestSite.origin = arguments[index + 1]
        }
        #endif
    }

    /// The window's profile (or its database) changed: Messages' strips follow its packages.
    func packagesDidChange(_ model: PackagesModel?) {
        messagesUI.surface?.packages = model
        sidePaneUI.controller?.messages?.packages = model
        // The pill's package glyph reads the new profile's saved packages.
        applyPagePackage()
    }

    /// More's places row: Packages, always (packages-polish, owner 2026-12-19: empty, it shows
    /// where packages come from and adds one by hand). Dimmed only while the database opens.
    func packagesMenuItem() -> UIAction {
        let model = sheets.packages()
        // Read again for the next time More opens: iCloud may bring packages while it is away.
        model?.refresh()
        let item = UIAction(title: PackagesWording.packages, image: UIImage(systemName: "shippingbox")) { [weak self] _ in
            self?.showPackages(opening: nil)
        }
        if model == nil { item.attributes = .disabled }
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

    /// The page menu's Save Package, when the page holds a code (strong forms, §7.4) or is a
    /// carrier's tracking page with one in its address (the pill's package glyph's, first), never
    /// in a private tab. Saved: Package Saved in the accent, which opens its detail. Two or more
    /// codes: a menu of them.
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
                // Decided at the tap, not when More opened: the page may have moved on (a
                // redirect, the site's own navigation), and the code may have been saved since.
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

    /// The naming card on More, the suggestion "UPS package"; the page is kept as its source.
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

    /// A carrier's page as a chat's link opens: the carrier's app when it claims the address,
    /// else a new tab in the window's mode (private stays private), with room made for it over
    /// Messages. `ticket` holds the tap's intent across the sheet's close.
    private func openPackagePage(_ url: URL, ticket: IntentGate.Ticket) {
        Task { await openLink(url, from: .packages, cause: .late(ticket, door: "packages.track")) }
    }

    /// The Packages sheet, at a package's detail when `opening` names one, or at Add Package
    /// with a page's code filled in (`adding`: the pill's package glyph).
    func showPackages(opening key: String?, adding seed: PackageAddSeed? = nil) {
        let actions = PackagesActions(
            track: { [weak self] package in
                guard let self else { return }
                // The carrier's own page, from Plain's own table (owner, 2026-12-18). A code saved
                // by hand with no carrier: a search for it with the person's engine, which names
                // its carrier (packages-polish).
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
                // The tap's intent, held across the sheet's close.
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
