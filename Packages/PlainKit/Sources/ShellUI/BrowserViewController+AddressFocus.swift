#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

/// What the focused address bar offers before typing, and what its text means
/// (docs/decisions.md, "Address focus and the page sheet").
final class AddressFocusState {
    /// Favorites and recent pages, read ahead of the next focus, so the field's first frame has them.
    var content = FocusContent.empty
    /// Until `content` has been read once, an empty one says nothing about what the profile keeps.
    var contentLoaded = false
    var loadTask: Task<Void, Never>?
    let copiedLink = CopiedLinkWatcher()
    /// What the text means while the field opened on the page's address. Nil for a field that opened without it:
    /// a new tab, the start screen, a results page's query.
    var intent: AddressFieldIntent?
    var openedAddress: String?
    /// The page sheet's Edit puts the caret at the end instead.
    var selectsAllOnOpen = true
    /// The text as it opened, waiting to be selected until the sheet is at rest: a selection drawn mid-motion
    /// shows its handles riding along. A keystroke already replaces all of it.
    var pendingSelection: String?
    var browseArmed = false
    let dictation = FieldDictation()
    /// Dictation became available while the field moved: its microphone shows once it is at rest.
    var microphoneWaits = false
    /// Bumped by every visit noted in memory, so a read that started before it never replaces it.
    var visitGeneration = 0
    /// A tab is folded once and again only when its address or title changes.
    var openTabs = OpenTabSearch.Index()
    var isFoldingOpenTabs = false
    var foldsOpenTabsAgain = false
    /// The open tabs the rows showed for the typed text (nil before typing).
    var shownTabMatches: [OpenTabSearch.Candidate]?
    var completion: InlineCompletionController?
    #if DEBUG
    /// For unit tests.
    var debugBeginAddressEditingCount = 0
    #endif
}

// MARK: - The focused field's content

extension BrowserViewController {
    /// The rows before typing, nearest first. From memory only.
    func focusItems() -> [SheetItem] {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.focusContent)
        defer { signposter.endInterval(Signposts.focusContent, interval) }
        let tab = currentTab
        let isPrivate = tab?.isPrivate == true
        let page = tab.flatMap { session.tabs.isEmpty($0.id) ? nil : pageAddress }
        var items: [SheetItem] = []
        if let offer = focusUI.copiedLink.offer(excluding: page) {
            items.append(.copiedLink(offer.url))
        }
        if let ask = defaultAskItem { items.append(ask) }
        // Unread Reading List pages were saved on purpose, so private tabs show them too.
        var taken = Set([page].compactMap { $0 }.map(AddressBarSuggestions.addressKey))
        for saved in focusUI.content.unread.prefix(FixedChoices.focusReadingList) {
            guard taken.insert(AddressBarSuggestions.addressKey(saved.url)).inserted else { continue }
            items.append(.suggestion(.page(url: saved.url, title: saved.title, isFavorite: false, isSaved: true)))
        }
        guard !isPrivate else {
            if items.isEmpty, focusUI.content.favorites.isEmpty {
                items.append(.hint(String(localized: "Private tab: Plain keeps no history of the pages you visit here."), isPrivate: true))
            }
            return items
        }
        // A closed tab comes back with its own history, so its page is not listed again as recent.
        let closed: [SheetItem] = session.tabs.store.recentlyClosed.suffix(FixedChoices.focusClosedTabs).reversed()
            .compactMap { batch in
                guard let first = batch.tabs.first else { return nil }
                return .closed(batch: batch.id, url: first.entry.url, title: first.entry.title, count: batch.tabs.count)
            }
        for case .closed(_, let url?, _, _) in closed { taken.insert(AddressBarSuggestions.addressKey(url)) }
        let recent = focusUI.content.recent
            .filter { !taken.contains(AddressBarSuggestions.addressKey($0.url)) }
            .prefix(FixedChoices.focusRecentPages)
        items += recent.map { SheetItem.recent(url: $0.url, title: $0.title) }
        items += closed
        let keepsNothing = recent.isEmpty && closed.isEmpty && focusUI.content.favorites.isEmpty
            && focusUI.content.unread.isEmpty
        if keepsNothing, focusUI.copiedLink.offer(excluding: page) == nil {
            items.append(.hint(String(localized: "Pages you visit and your favorites show up here.")))
        }
        return items
    }

    /// Off the main thread, for the next focus; an open field takes them in as they land.
    func refreshFocusContent() {
        focusUI.loadTask?.cancel()
        let generation = focusUI.visitGeneration
        focusUI.loadTask = Task { [weak self, data] in
            let signposter = Signposts.signposter
            let interval = signposter.beginInterval(Signposts.focusContentLoad)
            // `focusContent` first writes the history still buffered.
            let content = await data.focusContent()
            signposter.endInterval(Signposts.focusContentLoad, interval)
            guard let self, !Task.isCancelled else { return }
            // A visit noted meanwhile may be missing from this read: read again.
            guard generation == self.focusUI.visitGeneration else { return self.refreshFocusContent() }
            let firstLoad = !self.focusUI.contentLoaded
            self.focusUI.contentLoaded = true
            let offered = !firstLoad && self.focusUI.content.keepsNothing
            if content != self.focusUI.content {
                self.focusUI.content = content
                self.sheet.setFavorites(content.favorites)
                self.refreshFocusRowsIfShown()
            }
            if firstLoad || offered != content.keepsNothing { self.importOfferChanged() }
        }
    }

    /// Never a typed query's suggestions: that would replay its completion.
    func refreshFocusRowsIfShown() {
        guard isEditingAddress else { return }
        let text = pill.textField.text ?? ""
        let untouched = text.isEmpty || text == pageAddress?.absoluteString
        guard untouched || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // A page that redirected behind an untouched field leaves `text != pageAddress` while favorites still
            // show: no search for the old address.
            if sheet.showsFavorites { sheet.applyHeaderNow() }
            return
        }
        queryChanged()
    }

    /// The page leads the recent pages at once, before the history writer saves it. Regular tabs only.
    func noteVisit(url: URL, title: String?) {
        guard LiveAddressBarData.isRecordable(url) else { return }
        let key = AddressBarSuggestions.addressKey(url)
        var content = focusUI.content
        guard !content.favorites.contains(where: { AddressBarSuggestions.addressKey($0.url) == key }) else { return }
        let known = content.recent.first { AddressBarSuggestions.addressKey($0.url) == key }
        content.recent.removeAll { AddressBarSuggestions.addressKey($0.url) == key }
        let name = title.flatMap { $0.isEmpty ? nil : $0 } ?? known?.title
        content.recent.insert(FavoritePage(url: url, title: name), at: 0)
        content.recent = Array(content.recent.prefix(FixedChoices.focusRecentPages + 1))
        let keptNothing = focusUI.content.keepsNothing
        focusUI.content = content
        focusUI.visitGeneration += 1
        if keptNothing { importOfferChanged() }
    }

    /// The pasteboard may hold a new link: check it (no paste alert) and update an open field.
    func refreshCopiedLink() {
        focusUI.copiedLink.onChange = { [weak self] in
            self?.refreshFocusRowsIfShown()
        }
        focusUI.copiedLink.refresh()
    }

    // MARK: Picks

    /// A pick from the focused field's own rows. Returns false for picks that open an address.
    func handleFocusPick(_ pick: SearchPick) -> Bool {
        let signposter = Signposts.signposter
        switch pick {
        case .copiedLink(let known):
            // The Paste button answers later: the field it was for must still be open.
            guard isEditingAddress else { return true }
            signposter.emitEvent(Signposts.focusAction, "copied")
            var url = known ?? UIPasteboard.plain.url
            if url == nil, let text = UIPasteboard.plain.string, case .url(let address)? = AddressBarInput(text) {
                url = address
            }
            guard let url else {
                Haptic.nothingThere.play()
                return true
            }
            focusUI.copiedLink.markUsed()
            let clean = LinkTracking.cleanedNoting(url, for: .navigation, at: "open")
            dismissPostViewer()
            load(clean, kind: .typed, typed: clean.absoluteString)
            givePageItsRoom(for: .requestedTab, cause: .user)
        case .reopen(let batch):
            signposter.emitEvent(Signposts.focusAction, "closed")
            endAddressEditing()
            _ = galleryReopen(batch: batch)
        case .openTab(let id):
            switchToOpenTab(id)
        case .defaultBrowser:
            openDefaultAskRow()
        case .page, .search:
            return false
        }
        return true
    }

    /// `address`: the one the field shows, even if the page moved on behind the sheet.
    func copyPageAddress(_ address: URL? = nil) {
        guard let address = address ?? pageAddress else { return Haptic.nothingThere.play() }
        Signposts.signposter.emitEvent(Signposts.copyLink)
        // Without its tracking parameters: a copy goes to other people.
        let url = LinkTracking.cleanedNoting(address, for: .sharing, at: "copy")
        UIPasteboard.plain.url = url
        focusUI.copiedLink.noteCopied(url)
        Haptic.success.play()
    }

    // MARK: The page's address in the field

    func setFieldIntent(_ next: AddressFieldIntent) {
        guard next != focusUI.intent else { return }
        let decided = focusUI.intent == .pageAddress
        focusUI.intent = next
        if decided {
            let kind = next == .newQuery ? "replace" : "edit"
            Signposts.signposter.emitEvent(Signposts.focusAction, "\(kind, privacy: .public)")
        }
        updateFieldAccessory()
    }

    func copyFieldAddress() {
        copyPageAddress(focusUI.openedAddress.flatMap(URL.init(string:)))
    }

    func beginEditingPageAddress() {
        guard let url = pageAddress, !isEditingAddress else { return }
        bringPageForwardForItsBar()
        Signposts.signposter.emitEvent(Signposts.editAddress)
        focusUI.intent = .pageAddress
        focusUI.openedAddress = url.absoluteString
        focusUI.selectsAllOnOpen = false
        launchUI.isFreshSearch = false
        pill.textField.text = url.absoluteString
        updateFieldAccessory()
        applyEditingLayout(true, animated: true)
        if !pill.beginEditing() { applyEditingLayout(false, animated: false) }
    }
}

// MARK: - Copied link

/// Offers a copied web address without reading the pasteboard: `detectPatterns` says whether there is one
/// and shows no paste alert. Another app's link is read only on the tap.
@MainActor
final class CopiedLinkWatcher {
    struct Offer: Equatable {
        var changeCount: Int
        /// Known only when Plain copied it.
        var url: URL?
    }

    var onChange: () -> Void = {}
    private var offerNow: Offer?
    private var checkedCount = Int.min
    private var firstSeen = Date.distantPast
    private var usedCount = Int.min
    private var plainCopy: Offer?

    func offer(excluding page: URL?) -> Offer? {
        if Self.fixtureForeignLink { return Offer(changeCount: -1, url: nil) }
        guard let offer = offerNow, offer.changeCount != usedCount,
              Date.now.timeIntervalSince(firstSeen) < FixedChoices.copiedLinkFreshness
        else { return nil }
        if let url = offer.url, let page, AddressBarSuggestions.addressKey(url) == AddressBarSuggestions.addressKey(page) {
            return nil
        }
        return offer
    }

    /// Cheap: a change count, then the pattern check off the main thread.
    func refresh() {
        let board = UIPasteboard.plain
        let count = board.changeCount
        guard count != checkedCount else { return }
        // An isolated run's private pasteboard outlives the run: an earlier test's copy is not
        // this run's.
        if checkedCount == .min, TestIsolation.isActive { usedCount = count }
        checkedCount = count
        firstSeen = .now
        offerNow = nil
        if let plainCopy, plainCopy.changeCount == count {
            offerNow = plainCopy
            onChange()
            return
        }
        guard board.hasURLs || board.hasStrings else { return onChange() }
        // The answer comes on a background queue: the closure must not assume the main actor.
        board.detectPatterns(for: [\UIPasteboard.DetectedValues.probableWebURL]) { @Sendable [weak self] result in
            let found = (try? result.get())?.contains(\UIPasteboard.DetectedValues.probableWebURL) == true
            Task { @MainActor in
                guard let self, self.checkedCount == count else { return }
                self.offerNow = found ? Offer(changeCount: count, url: nil) : nil
                self.onChange()
            }
        }
    }

    func noteCopied(_ url: URL) {
        plainCopy = Offer(changeCount: UIPasteboard.plain.changeCount, url: url)
        refresh()
    }

    /// Not offered again until something new is copied.
    func markUsed() {
        usedCount = offerNow?.changeCount ?? checkedCount
    }

    /// `-PlainFixtureForeignLink` (Debug builds in the simulator): another app's link is always on offer. The
    /// Paste button is inert: the general pasteboard stays out of reach.
    static let fixtureForeignLink: Bool = {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains("-PlainFixtureForeignLink")
        #else
        false
        #endif
    }()
}
#endif
