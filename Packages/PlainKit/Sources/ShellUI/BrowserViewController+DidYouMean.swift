#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

/// An address the person typed or pasted, kept until its load ends: only such a load is corrected, never a
/// link, a redirect or a page's own request.
struct TypedAddress: Equatable {
    var text: String
    var url: URL
}

struct DidYouMeanPage: Equatable {
    var typed: TypedAddress
    /// Best first.
    var suggestions: [URL]
}

final class AddressCorrectionState {
    var typed: [UUID: TypedAddress] = [:]
    var checks: [UUID: Task<Void, Never>] = [:]
    var pages: [UUID: DidYouMeanPage] = [:]
    /// The tab whose page failed while the device was offline: back online, it loads again.
    var offline: (tab: UUID, typed: TypedAddress?)?
    /// The failed load that could go again, while the person was flying the lost page: it waits for their tap.
    var ready: BrowserViewController.LostPageID?
    /// The candidates that have an address. Tests answer in its place.
    var lookUp: @Sendable ([String]) async -> Set<String> = {
        await HostLookup.resolving($0, timeout: FixedChoices.correctionLookupTimeout)
    }
    /// Made on first use: most sessions never show it.
    private(set) var madeView: DidYouMeanView?

    var view: DidYouMeanView {
        if let madeView { return madeView }
        let made = DidYouMeanView()
        madeView = made
        return made
    }

    func forget(_ tab: UUID) {
        typed[tab] = nil
        checks.removeValue(forKey: tab)?.cancel()
        pages[tab] = nil
    }
}

/// A typed or pasted address whose site can't be found (docs/decisions.md, "An address that can't be found:
/// correct, suggest or search").
extension BrowserViewController {
    // MARK: Typed loads

    /// `typed` is nil for a link. Whatever the tab kept from an earlier typed load goes.
    func noteAddressLoad(_ url: URL, typed text: String?, in tab: Tab) {
        engineUI.corrections.forget(tab.id)
        if let text { engineUI.corrections.typed[tab.id] = TypedAddress(text: text, url: url) }
    }

    func followTypedAddress(of tab: Tab, from old: TabSnapshot?, to new: TabSnapshot) {
        let corrections = engineUI.corrections
        if new.isFailed, old?.isFailed != true || old?.loadFailures != new.loadFailures {
            loadDidFail(in: tab)
        } else if new.isLoading, old?.isLoading != true {
            corrections.checks.removeValue(forKey: tab.id)?.cancel()
            corrections.pages[tab.id] = nil
            if corrections.offline?.tab == tab.id { corrections.offline = nil }
        } else if old?.isLoading == true, !new.isLoading, !new.isFailed {
            corrections.typed[tab.id] = nil
        }
    }

    /// Called once per failure, before the page state updates.
    private func loadDidFail(in tab: Tab) {
        let corrections = engineUI.corrections
        corrections.checks.removeValue(forKey: tab.id)?.cancel()
        // A redirect or a page's own navigation that replaced the typed address is another address.
        guard let typed = corrections.typed.removeValue(forKey: tab.id), let error = tab.loadError,
              let tried = error.url, Self.sameAddress(tried, typed.url)
        else { return }
        // Offline: the offline page, as for any page; back online it loads again.
        let access = session.pool.systemAccess
        guard access.isOnline, error.failure != .offline else {
            if [.offline, .notFound].contains(error.failure) { corrections.offline = (tab.id, typed) }
            return
        }
        guard error.failure == .notFound, let host = HostCorrection.normalizedHost(typed.url) else { return }
        let isPublic = HostCorrection.isPublicName(typed.url)
        guard isPublic else { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.addressCorrection)
        // History stays out of a private tab.
        let isPrivate = tab.isPrivate, profile = tab.profileID, data = self.data
        let failure = tab.loadFailures, lookUp = corrections.lookUp
        corrections.checks[tab.id] = Task { [weak self, weak tab] in
            let known = isPrivate ? [] : await data.knownHosts(profile: profile)
            var outcome = HostCorrection.Outcome.showError
            // Gone while History was read: no name can be found, and `apply` says so.
            if access.isOnline {
                outcome = await Task.detached(priority: .userInitiated) {
                    let candidates = HostCorrection.candidates(for: host, known: known)
                    let resolving = await lookUp(candidates.map(\.host))
                    return HostCorrection.outcome(for: candidates, resolving: resolving, isPublicName: isPublic)
                }.value
            }
            guard !Task.isCancelled, let self, let tab, self.engineUI.corrections.checks[tab.id] != nil else {
                signposter.endInterval(Signposts.addressCorrection, interval, "cancelled")
                return
            }
            self.engineUI.corrections.checks[tab.id] = nil
            signposter.endInterval(Signposts.addressCorrection, interval, "\(outcome.signpostName, privacy: .public)")
            self.apply(outcome, typed: typed, failure: failure, in: tab)
        }
    }

    private func apply(_ outcome: HostCorrection.Outcome, typed: TypedAddress, failure: Int, in tab: Tab) {
        // Still the same failed load: no newer load started or failed meanwhile.
        guard let error = tab.loadError, !tab.isLoading, tab.loadFailures == failure, error.failure == .notFound,
              let tried = error.url, Self.sameAddress(tried, typed.url)
        else { return updatePageState() }
        // The network went while Plain checked: the lookups failed for that, not for the names.
        guard session.pool.systemAccess.isOnline else {
            engineUI.corrections.offline = (tab.id, typed)
            return updatePageState()
        }
        let triedHost = HostCorrection.normalizedHost(typed.url) ?? ""
        switch outcome {
        case .go(let host):
            guard let url = HostCorrection.url(typed.url, withHost: host) else { return updatePageState() }
            engineUI.typedVisitTabs.insert(tab.id)
            tab.load(url)
            showCorrectionNote(
                String(localized: "Went to \(host) instead"), shorter: String(localized: "Went to \(host)"), in: tab
            )
        case .suggest(let hosts):
            let urls = hosts.compactMap { HostCorrection.url(typed.url, withHost: $0) }
            engineUI.corrections.pages[tab.id] = DidYouMeanPage(typed: typed, suggestions: urls)
            updatePageState()
        case .search:
            guard let url = data.searchEngine.resultsURL(for: typed.text) else { return updatePageState() }
            engineUI.typedVisitTabs.insert(tab.id)
            tab.load(url)
            showCorrectionNote(
                String(localized: "Can't find \(triedHost). Searched instead."),
                shorter: String(localized: "Searched instead"), in: tab
            )
        case .showError:
            updatePageState()
        }
    }

    /// Only for the tab on screen. `shorter` shows where the message would take more than two lines.
    private func showCorrectionNote(_ message: String, shorter: String, in tab: Tab) {
        guard tab === currentTab else { return }
        showToastWhenFree { [weak self, weak tab] in
            guard let self, let tab, tab === self.currentTab else { return }
            tabsUI.toast.show(Toast(message, shorter: shorter))
        }
    }

    // MARK: The page

    /// Also holds the error page back while the check runs. Returns false when neither applies.
    func showsAddressCorrection(for tab: Tab, error: LoadError) -> Bool {
        let corrections = engineUI.corrections
        if corrections.checks[tab.id] != nil {
            hideDidYouMean()
            return true
        }
        guard let page = corrections.pages[tab.id], let tried = error.url, Self.sameAddress(tried, page.typed.url) else {
            hideDidYouMean()
            return false
        }
        let view = corrections.view
        if view.superview !== webContainer {
            view.frame = webContainer.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            webContainer.addSubview(view)
            wireDidYouMean(view)
        }
        let content = DidYouMeanView.Content(
            tried: HostCorrection.normalizedHost(page.typed.url) ?? page.typed.text,
            suggestions: page.suggestions.map { .init(host: $0.host() ?? $0.absoluteString, url: $0) },
            query: page.typed.text
        )
        view.setPrivate(tab.isPrivate)
        view.show(content, animated: true)
        if !isShowingReader { webContainer.bringSubviewToFront(view) }
        return true
    }

    func hideDidYouMean() {
        engineUI.corrections.madeView?.show(nil, animated: false)
    }

    private func wireDidYouMean(_ view: DidYouMeanView) {
        view.onPick = { [weak self] url in
            guard let self, let tab = currentTab else { return }
            Signposts.signposter.emitEvent(Signposts.didYouMeanAction, "pick")
            engineUI.corrections.forget(tab.id)
            engineUI.typedVisitTabs.insert(tab.id)
            tab.load(url)
        }
        view.onSearch = { [weak self] in
            guard let self, let tab = currentTab, let page = engineUI.corrections.pages[tab.id],
                  let url = data.searchEngine.resultsURL(for: page.typed.text)
            else { return }
            Signposts.signposter.emitEvent(Signposts.didYouMeanAction, "search")
            engineUI.corrections.forget(tab.id)
            engineUI.typedVisitTabs.insert(tab.id)
            tab.load(url)
        }
        view.onReload = { [weak self] in
            guard let self, let tab = currentTab, let page = engineUI.corrections.pages[tab.id] else { return }
            Signposts.signposter.emitEvent(Signposts.didYouMeanAction, "retry")
            noteAddressLoad(page.typed.url, typed: page.typed.text, in: tab)
            engineUI.retry.begin(tab.id, address: page.typed.url, failures: tab.loadFailures)
            tab.load(page.typed.url)
        }
    }

    // MARK: Back online

    /// The page that failed for want of the network loads again, once, if it is still on screen and failed.
    public func poolDidReconnect(_ pool: WebViewPool) {
        guard let tab = currentTab, engineUI.corrections.offline?.tab == tab.id, let error = tab.loadError,
              !tab.isLoading, [.offline, .notFound].contains(error.failure), !isShowingGallery
        else { return }
        // Someone is flying the lost page: it opens on their tap.
        if engineUI.madePageState?.isPlaying == true {
            engineUI.corrections.ready = .init(tab: tab.id, failures: tab.loadFailures)
            return updatePageState()
        }
        Signposts.signposter.emitEvent(Signposts.reconnectRetry)
        reloadFailedPage(tab, address: error.url ?? tab.url)
    }

    /// Every retry goes this way: an address that was typed stays typed, so it is still corrected.
    func reloadFailedPage(_ tab: Tab, address: URL?) {
        let offline = engineUI.corrections.offline
        engineUI.corrections.offline = nil
        if engineUI.corrections.ready?.tab == tab.id { engineUI.corrections.ready = nil }
        if let address, offline?.tab == tab.id, let typed = offline?.typed, Self.sameAddress(address, typed.url) {
            noteAddressLoad(address, typed: typed.text, in: tab)
        }
        if let address { tab.load(address) } else { tab.reload() }
    }

    /// So it loads again once back online.
    func noteOfflineFailure(of tab: Tab) {
        if engineUI.corrections.offline?.tab != tab.id { engineUI.corrections.offline = (tab.id, nil) }
    }

    /// WebKit reports a failed address with the host in any case and the path with or without its last slash.
    static func sameAddress(_ a: URL, _ b: URL) -> Bool {
        guard sameHost(a, b) else { return false }
        func path(_ url: URL) -> String {
            let path = url.path(percentEncoded: true)
            return path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        return path(a) == path(b) && a.query(percentEncoded: true) == b.query(percentEncoded: true)
    }

    static func sameHost(_ a: URL, _ b: URL) -> Bool {
        guard let left = a.host()?.lowercased(), let right = b.host()?.lowercased() else { return false }
        return left == right
    }
}

extension HostCorrection.Outcome {
    /// For the signpost, without the hosts.
    var signpostName: String {
        switch self {
        case .go: "go"
        case .suggest(let hosts): "suggest \(hosts.count)"
        case .search: "search"
        case .showError: "showError"
        }
    }
}
#endif
