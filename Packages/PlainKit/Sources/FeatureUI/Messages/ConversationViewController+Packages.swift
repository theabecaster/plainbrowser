#if os(iOS)
import BrowserCore
import DesignSystem
import Observation
import PerfSignposts
import UIKit

// Package tracking codes in a conversation (docs/research/tracking-codes.md §7.2, §7.3): a code's
// tap tracks it in a new tab, the strip's glyph saves it with a name, and the long-press menu has
// Track Package, Save Package… (Show Package once saved) and Copy Code.

extension ConversationViewController {
    /// Whether `key` is saved, and its name.
    func packageState(_ key: String) -> (saved: Bool, name: String?) {
        guard let packages, packages.savedKeys.contains(key) else { return (false, nil) }
        return (true, packages.package(forKey: key)?.name)
    }

    /// Follows the saved packages: every strip on screen fills or empties with them (a save here,
    /// in another chat, from a page or from another device).
    func observePackages() {
        guard let packages, !packagesObserved else { return }
        packagesObserved = true
        withObservationTracking {
            _ = packages.savedKeys
            _ = packages.packages
            _ = packages.statuses
        } onChange: { [weak self, weak packages] in
            Task { @MainActor [weak self] in
                // A model this conversation no longer shows (a profile change) is let go.
                guard let self, let packages, self.packages === packages else { return }
                self.packagesObserved = false
                self.refreshPackageStrips(animated: true)
                self.observePackages()
            }
        }
    }

    func refreshPackageStrips(animated: Bool) {
        for case let cell as ChatMessageCell in collectionView.visibleCells {
            cell.refreshPackages(animated: animated)
        }
        askPackageStatuses()
    }

    /// Strips for saved packages on its way are on screen: their live status is asked (the model
    /// holds strips to `packageStatusStripInterval` and asks only what is due).
    func askPackageStatuses() {
        guard let packages, isViewLoaded, view.window != nil else { return }
        let shown = collectionView.visibleCells.contains { cell in
            guard let cell = cell as? ChatMessageCell else { return false }
            return cell.packageStrips.contains { strip in
                guard let key = strip.code?.key, let package = packages.package(forKey: key) else { return false }
                return !package.isReceived
            }
        }
        guard shown else { return }
        Task { await packages.refreshStatuses(reason: .strip) }
    }

    /// Opens the package's carrier page in a new tab, as a link opens (never Apple's redirect). A
    /// carrier with no address that takes the code: its tracking page, the code copied.
    func trackPackage(_ code: PackageCode, from source: String) {
        Signposts.signposter.emitEvent(Signposts.packageTrack, "\(source, privacy: .public)")
        if let url = code.trackingURL {
            host?.conversation(self, openLink: url)
            return
        }
        UIPasteboard.plain.string = code.key
        host?.conversation(self, say: PackagesWording.codeCopied)
        if let page = code.carrier.trackingPage { host?.conversation(self, openLink: page) }
    }

    func copyPackageCode(_ code: PackageCode) {
        Signposts.signposter.emitEvent(Signposts.packageCopy, "chat")
        UIPasteboard.plain.string = code.key
        Haptic.success.play(in: view)
    }

    /// The strip's glyph: the naming card on it, or, saved, the package's detail.
    func savePackage(_ code: PackageCode, of message: ChatMessage, from cell: ChatMessageCell?) {
        if packageState(code.key).saved {
            Signposts.signposter.emitEvent(Signposts.packageDetail, "strip")
            host?.conversation(self, showPackage: code.key)
            return
        }
        guard let packages, presentedViewController == nil else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.packageSaveCard)
        let source: UIView
        let rect: CGRect
        if let strip = cell?.packageStrip(for: code.key) {
            source = strip
            rect = strip.glyph.frame
        } else if let cell, let focus = cell.focusFrame {
            source = cell
            rect = focus
        } else {
            source = view
            rect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        let first = message.sender.name.split(separator: " ").first.map(String.init)
        let suggestion = PackagesWording.suggestion(carrier: code.carrier, from: message.isOwn ? nil : first)
        let card = PackageNameCard(suggestion: suggestion, source: source, rect: rect) { [weak self, weak packages] name in
            guard let packages else { return }
            Task { @MainActor [weak self] in
                await packages.save(code, name: name)
                self?.refreshPackageStrips(animated: true)
            }
        }
        present(card, animated: true) {
            Signposts.signposter.endInterval(Signposts.packageSaveCard, interval)
        }
    }

    /// The long-press menu's package items: Track Package, Save Package… or Show Package, Copy
    /// Code. Two or more codes: a menu per code, named for its carrier and code.
    func packageMenuItems(for message: ChatMessage) -> [UIMenuElement] {
        guard let index = indexByMessage[message.id], rows.indices.contains(index) else { return [] }
        let codes = rows[index].packageCodes
        guard !codes.isEmpty, !message.isCovered else { return [] }
        if codes.count == 1 { return packageItems(for: codes[0], of: message, named: false) }
        return codes.map { code in
            UIMenu(
                title: "\(code.carrier.name) · \(PackageCode.shortened(code.key))", image: UIImage(systemName: "shippingbox"),
                children: packageItems(for: code, of: message, named: true)
            )
        }
    }

    /// `inEditMenu`: from "+N more" (an edit menu, no lifted message to wait for).
    private func packageItems(for code: PackageCode, of message: ChatMessage, named: Bool, inEditMenu: Bool = false) -> [UIMenuElement] {
        let track = UIAction(
            title: named ? PackagesWording.trackPackage(code.carrier.name) : PackagesWording.trackPackage, image: UIImage(systemName: "shippingbox")
        ) { [weak self] _ in
            self?.menuLeftConversation = true
            self?.trackPackage(code, from: "menu")
        }
        track.accessibilityIdentifier = "chat.menu.trackPackage"
        var items: [UIMenuElement] = [track]
        if packageState(code.key).saved {
            let show = UIAction(title: PackagesWording.showPackage, image: UIImage(systemName: "shippingbox.fill")) { [weak self] _ in
                guard let self else { return }
                self.menuLeftConversation = true
                Signposts.signposter.emitEvent(Signposts.packageDetail, "menu")
                self.host?.conversation(self, showPackage: code.key)
            }
            show.accessibilityIdentifier = "chat.menu.showPackage"
            items.append(show)
        } else if packages != nil {
            let save = UIAction(title: PackagesWording.savePackageEllipsis, image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                guard let self else { return }
                let id = message.id
                if inEditMenu {
                    let cell = self.indexByMessage[id].flatMap { self.collectionView.cellForItem(at: IndexPath(item: $0, section: 0)) as? ChatMessageCell }
                    self.savePackage(code, of: message, from: cell)
                    return
                }
                self.menuLeftConversation = true
                // The card hangs on the strip, which shows again once the message has landed.
                self.afterMenuLanded = { [weak self] in
                    guard let self, let index = self.indexByMessage[id],
                          let cell = self.collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell,
                          let shown = cell.message
                    else { return }
                    self.savePackage(code, of: shown, from: cell)
                }
            }
            save.accessibilityIdentifier = "chat.menu.savePackage"
            items.append(save)
        }
        let copy = UIAction(title: PackagesWording.copyCode, image: UIImage(glyph: .copy)) { [weak self] _ in
            self?.copyPackageCode(code)
        }
        copy.accessibilityIdentifier = "chat.menu.copyCode"
        items.append(copy)
        return items
    }

    /// "+1 more": the codes past the strips, in a menu on the line.
    func showMenuForMore(of message: ChatMessage, cell: ChatMessageCell) {
        guard let frame = cell.packageMoreFrame else { return }
        Signposts.signposter.emitEvent(Signposts.packageMoreMenu)
        let point = cell.convert(CGPoint(x: frame.midX, y: frame.midY), to: collectionView)
        failedMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: "package:\(message.id.uuidString)" as NSString, sourcePoint: point))
    }

    func packageMoreMenu(_ identifier: String) -> UIMenu? {
        guard let message = packageMoreMessage(identifier), let index = indexByMessage[message.id] else { return nil }
        let codes = rows[index].packageCodes.dropFirst(FixedChoices.packageStripsPerMessage)
        guard !codes.isEmpty else { return nil }
        return UIMenu(children: codes.map { code in
            UIMenu(
                title: "\(code.carrier.name) · \(PackageCode.shortened(code.key))", image: UIImage(systemName: "shippingbox"),
                children: packageItems(for: code, of: message, named: true, inEditMenu: true)
            )
        })
    }

    func packageMoreRect(_ identifier: String) -> CGRect? {
        guard let message = packageMoreMessage(identifier), let index = indexByMessage[message.id],
              let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell, let frame = cell.packageMoreFrame
        else { return nil }
        return cell.convert(frame, to: collectionView)
    }

    private func packageMoreMessage(_ identifier: String) -> ChatMessage? {
        guard identifier.hasPrefix("package:"), let id = UUID(uuidString: String(identifier.dropFirst("package:".count))) else { return nil }
        return shownMessages().first { $0.id == id }
    }

    /// Rows measured before Apple's word on a weak code (`packageAgreementPending`): asked once,
    /// off the main thread; the history is measured again only when an answer is new.
    func askPackageAgreements() {
        guard !packageAgreementsInFlight else { return }
        var texts: [String] = []
        for row in rows where row.packageAgreementPending {
            if let text = row.attributedText?.string { texts.append(text) }
        }
        guard !texts.isEmpty else { return }
        packageAgreementsInFlight = true
        let asked = texts
        Task { [weak self] in
            let changed = await Self.checkAgreements(asked)
            guard let self else { return }
            self.packageAgreementsInFlight = false
            if changed { self.remeasureAfterPackageAgreements() }
        }
    }

    @concurrent
    nonisolated private static func checkAgreements(_ texts: [String]) async -> Bool {
        await PackageAgreements.shared.check(texts)
    }
}
#endif
