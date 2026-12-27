#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import UIKit
import WebKit

/// The navigation and UI delegate of one tab's web view. It routes each WebKit callback to the
/// small piece that decides it: `NavigationRules` (pure policy), the pool (tiers, popups, crash
/// recovery, permissions), `ServerTrustExceptions`, `DownloadCoordinator` and the shell's
/// presenters. Split this way after DuckDuckGo's navigation handlers (an idea, no code taken;
/// see docs/decisions.md).
final class TabWebViewHandler: NSObject, WKNavigationDelegate, WKUIDelegate {
    private weak var tab: Tab?
    private weak var pool: WebViewPool?
    private let signposter = NavigationSignposter()
    /// The tab's, kept: a download WebKit hands over after the tab went is still private.
    private let isPrivate: Bool
    /// The private session the tab belongs to (`DownloadCoordinator.privateSession`).
    private let privateSession: Int

    init(tab: Tab, pool: WebViewPool) {
        self.tab = tab
        self.pool = pool
        isPrivate = tab.isPrivate
        privateSession = pool.downloads.privateSession
    }

    // MARK: - Navigation policy

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        guard let tab, let pool, let url = action.request.url else {
            decisionHandler(.allow, preferences)
            return
        }
        if action.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        // No target frame: a new window. `createWebViewWith` makes the child tab, whose own
        // handler decides its navigation; this tab's mode and rules must not change.
        guard let targetFrame = action.targetFrame else {
            pool.noteTappedNavigation(tab, action)
            if NavigationRules.schemeKind(of: url) == .external {
                // `target=_blank` to another app: WebKit only gets here from a user gesture, and
                // a real tap makes it tapped (`AppLinkRules.isTapped`).
                decisionHandler(.cancel, preferences)
                pool.openExternally(url, from: tab, isLinkActivation: true, isMainFrame: true)
            } else {
                decisionHandler(.allow, preferences)
            }
            return
        }
        let isMainFrame = targetFrame.isMainFrame
        // The page's iframes, so a script can reach the ones already loaded (`Slot.subframes`).
        if !isMainFrame { pool.slot(for: tab)?.noteSubframe(targetFrame) }
        switch NavigationRules.schemeKind(of: url) {
        case .external:
            decisionHandler(.cancel, preferences)
            // The page itself may ask; an iframe only from a real tap (`externalAction`).
            pool.openExternally(
                url, from: tab, isLinkActivation: action.navigationType == .linkActivated, isMainFrame: isMainFrame
            )
            return
        case .inPage:
            // A main-frame `blob:` or `about:` document is a navigation too (`navigationCount`).
            if isMainFrame { tab.navigationCount &+= 1 }
            decisionHandler(.allow, preferences)
            return
        case .web:
            break
        }
        guard isMainFrame else {
            decisionHandler(.allow, preferences)
            return
        }
        // Plain's own load that ends a stopped one: it is stopped as it starts, so nothing of the
        // tab's is decided by it but the rules, which go back to the page on screen.
        if let slot = pool.slot(for: tab), slot.stop.isWayOut(action) {
            preferences.preferredHTTPSNavigationPolicy = .keepAsRequested
            pool.applyContentRules(slot, mainFrameURL: url, isPrivate: tab.isPrivate)
            decisionHandler(.allow, preferences)
            return
        }
        pool.slot(for: tab)?.stop.loadDecided(url)
        // A form's result waiting for the user (a restore answered Don't Send, a page whose process
        // ended) never sends a form on its own: WebKit loads the history item when the page's
        // process comes up (measured 2026-12-10: after a Don't Send, 40 times in 40). Only a load
        // the user asked for goes (`WebViewPool.performUserLoad`), and its redirects with it.
        if let slot = pool.slot(for: tab), slot.holdsForm,
           action.request.httpMethod == "POST" || action.navigationType == .formResubmitted {
            if slot.userFormLoads > 0 {
                slot.endFormHold()
            } else {
                tab.heldFormResends &+= 1
                decisionHandler(.cancel, preferences)
                // Past the deadline a held load may be the user's own: it settles nothing.
                if !slot.settleExpired { settled(slot, pool) }
                return
            }
        }

        // A local or custom-port http:// address loads as asked: the HTTPS try can't succeed
        // there and only left a blank page until it timed out (`keepsHTTPAsRequested`).
        if NavigationRules.keepsHTTPAsRequested(url) {
            preferences.preferredHTTPSNavigationPolicy = .keepAsRequested
        }
        // Desktop or mobile, decided now for this page. It becomes the tab's when the page commits;
        // a later fold switches it only through `WebViewPool+ContentMode`.
        tab.navigationCount &+= 1
        pool.noteTappedNavigation(tab, action)
        let slot = pool.slot(for: tab)
        if let slot { pool.savedStateNavigationDecided(slot, action) }
        if action.navigationType == .backForward, let slot, !slot.isRestoring, pool.isAttached(tab) {
            pool.historyNavigations &+= 1
        }
        slot?.pendingNavigationIsFormSubmission =
            action.request.httpMethod == "POST" || action.navigationType == .formResubmitted
        let mode = pool.contentMode(for: url, in: tab)
        preferences.preferredContentMode = mode == .desktop ? .desktop : .mobile
        let agent = mode == .desktop ? EngineChoices.desktopUserAgent : nil
        if webView.customUserAgent != agent { webView.customUserAgent = agent }
        if let slot {
            pool.contentModeWillNavigate(slot, mode: mode, isBackForward: action.navigationType == .backForward)
            pool.applyContentRules(slot, mainFrameURL: url, isPrivate: tab.isPrivate)
        }
        // The page appearance of the site it goes to, before its first style is resolved (a page
        // of the same site keeps it, so nothing changes under the page leaving).
        pool.applyInterfaceStyle(to: webView, site: NavigationRules.siteKey(for: url), isPrivate: tab.isPrivate)

        if let slot {
            // Whether it goes to a post Post View shows; decided when its answer comes.
            pool.notePostViewAction(action, url: url, in: slot, webView: webView)
            // A navigation the user tapped for lets the page ask about an app again after a Cancel.
            if slot.appLinks.promptGate.isCancelled,
               pool.isTapped(
                   tab, isLinkActivation: action.navigationType == .linkActivated || action.navigationType == .formSubmitted,
                   assistive: false
               ) {
                slot.appLinks.promptGate.userNavigated()
            }
            // A redirect hop of a load Plain started from outside is offered to apps first
            // (docs/research/app-links.md, 4.2). Every other navigation has no window: one nil check.
            if slot.appLinks.window != nil,
               pool.offerRedirectHop(action, url: url, in: slot, tab: tab, decide: { decisionHandler($0, preferences) }) {
                return
            }
        }
        // `.allow` also lets WebKit hand a tapped cross-site link to an app that claims it.
        decisionHandler(.allow, preferences)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        // An answer that came before the stop of the load that ends a stopped one: never shown.
        if response.isForMainFrame, let tab, pool?.slot(for: tab)?.stop.wayOutURL != nil {
            return decisionHandler(.cancel)
        }
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let filename = WalletPassRules.filename(fromContentDisposition: disposition)
        let isWalletPass = WalletPassRules.isPass(mimeType: response.response.mimeType, filename: filename, url: response.response.url)
        let isSystemFile = SystemFileRules.kind(mimeType: response.response.mimeType, filename: filename, url: response.response.url) != nil
        let decision = NavigationRules.responseDecision(
            isMainFrame: response.isForMainFrame, canShowMIMEType: response.canShowMIMEType,
            contentDisposition: disposition, isWalletPass: isWalletPass, isSystemFile: isSystemFile
        )
        if response.isForMainFrame, let tab, let pool, let slot = pool.slot(for: tab) {
            // A post of a platform with an official embed: Post View in place of the page. Only
            // now, after WebKit offered the link to an app (docs/research/post-viewing.md).
            let post = pool.postViewAnswer(final: response.response.url, in: slot)
            if decision == .allow, response.canShowMIMEType, let post {
                restorePageStyle(webView)
                restorePageRules()
                decisionHandler(.cancel)
                pool.showPostView(post, in: tab)
                return
            }
        }
        if response.isForMainFrame, decision == .allow, let tab, let slot = pool?.slot(for: tab) {
            slot.pendingNavigationIsPDF = NavigationRules.isPDF(mimeType: response.response.mimeType)
        }
        if response.isForMainFrame, decision == .allow, let tab { pool?.onPageArriving?(tab, false) }
        switch decision {
        case .allow: decisionHandler(.allow)
        case .download:
            restorePageStyle(webView)
            if response.isForMainFrame { restorePageRules() }
            decisionHandler(.download)
        case .cancel:
            restorePageStyle(webView)
            if response.isForMainFrame { restorePageRules() }
            decisionHandler(.cancel)
        }
    }

    /// A main-frame navigation that became a download or was refused: the content rules were set
    /// for its destination when it started, so the page still on screen gets its own back (a
    /// file on a site with blocking off, opened from a site with it on, must not leave this page
    /// unblocked). Its response is the newest main-frame one: no later navigation has set rules.
    private func restorePageRules() {
        guard let tab, let pool, let slot = pool.slot(for: tab), let page = slot.committed?.url else { return }
        pool.reapplyContentRules(for: tab, mainFrameURL: page)
    }

    /// A main-frame navigation that won't commit (stopped, failed, a download): the page still on
    /// screen gets its own site's scheme back (the decision gave the web view the destination's).
    private func restorePageStyle(_ webView: WKWebView) {
        guard let tab, let pool else { return }
        pool.applyInterfaceStyle(to: webView, site: NavigationRules.siteKey(for: webView.url ?? tab.url), isPrivate: tab.isPrivate)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        pool?.downloads.adopt(download, from: tab, isPrivate: isPrivate, privateSession: privateSession, in: pool)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        pool?.downloads.adopt(download, from: tab, isPrivate: isPrivate, privateSession: privateSession, in: pool)
    }

    func fieldFocusChanged(_ focused: Bool) {
        if let tab { pool?.onFieldFocus?(tab, focused) }
    }

    // MARK: - Navigation progress

    /// The warm web view's own empty page, not the tab's (`Slot.warmUpNavigation`): its callbacks
    /// change nothing of the tab's; `ended` for its last one.
    private func isWarmUp(_ navigation: WKNavigation!, ended: Bool = false) -> Bool {
        guard let tab, let slot = pool?.slot(for: tab) else { return false }
        return slot.isWarmUp(navigation, ended: ended)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if isWarmUp(navigation) { return }
        signposter.webView(webView, didStartProvisionalNavigation: navigation)
        tab?.set(\.loadError, nil)
        // Not the tab's page until it commits: its state is not saved meanwhile (`currentState`).
        if let tab, let pool, let slot = pool.slot(for: tab) {
            slot.ground?.loadBegan()
            pool.navigationBecameProvisional(slot, navigation)
            pool.loadStarted(slot, navigation)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if isWarmUp(navigation) { return }
        signposter.webView(webView, didCommit: navigation)
        if let tab { pool?.onPageArriving?(tab, true) }
        if let tab, let pool, let slot = pool.slot(for: tab) {
            // A page of the tab's is in: the warm-up page is gone, whether or not WebKit says so,
            // and the address the URL observer held back while it was (`about:blank`) is the tab's.
            if slot.warmUpNavigation != nil {
                slot.warmUpNavigation = nil
                if !tab.showsPostFrame, let url = webView.url { tab.set(\.url, url) }
            }
            slot.ground?.pageCommitted(isBlank: webView.url?.scheme == "about")
            pool.navigationLeftProvisional(slot, navigation)
            pool.savedStateNavigationCommitted(slot)
            slot.postView.pending = nil
            tab.isFormResult = slot.pendingNavigationIsFormSubmission
            // Read once: a later document no main-frame web navigation decided (a `blob:` or
            // `about:` one) is no form's result.
            slot.pendingNavigationIsFormSubmission = false
            slot.endFormHold()
            settled(slot, pool)
            tab.set(\.isAwaitingResubmit, false)
            tab.set(\.isPDF, slot.pendingNavigationIsPDF)
            pool.appLinkNavigationEnded(navigation, in: slot, committed: true)
            slot.appLinks.toldOpenFailed = false
            pool.popupsPageDidCommit(slot)
            pool.contentModeDidCommit(slot)
            slot.pendingNavigationIsPDF = false
            // The old document's frames, and their media, are gone; the new one reports its own
            // dark pages state.
            slot.documentIsGone()
            slot.forgetSubframes()
            slot.beginTrackerDocument(rules: pool.contentRules)
            slot.receiveDarkPagesState(.inactive)
            pool.translationPageDidCommit(slot)
            pool.autoFillPageDidCommit(slot, isFormResult: tab.isFormResult)
            pool.applyRememberedZoom(to: webView, in: tab)
            pool.loadRememberedPermissions(for: tab, url: webView.url)
        }
        updateSecurity(of: webView)
        endRestore()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if isWarmUp(navigation, ended: true) { return }
        signposter.webView(webView, didFinish: navigation)
        updateSecurity(of: webView)
        endRestore()
        if let tab, let pool, let slot = pool.slot(for: tab) {
            slot.ground?.loadEnded(isPDF: tab.isPDF)
            pool.scheduleSave(slot)
            pool.contentModeDidFinish(slot, navigation: navigation)
        }
        // The site's icon, once per site (`FaviconService`): a dictionary lookup otherwise.
        if let tab, let pool { pool.favicons.pageDidFinish(webView, tab: tab) }
        TestIsolation.note("pageLoaded")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if isWarmUp(navigation, ended: true) { return }
        signposter.webView(webView, didFail: navigation, withError: error)
        endRestore()
        if let tab, let pool, let slot = pool.slot(for: tab) {
            if !webView.isLoading { slot.ground?.loadEnded(isPDF: tab.isPDF) }
            pool.appLinkNavigationEnded(navigation, in: slot, committed: false)
            pool.contentModeDidFail(slot, navigation: navigation)
        }
        report(error as NSError)
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error
    ) {
        if isWarmUp(navigation, ended: true) { return }
        signposter.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
        endRestore()
        restorePageStyle(webView)
        let error = error as NSError
        if let tab, let pool, let slot = pool.slot(for: tab) {
            // A form sent that never committed (failed, or a download) marks no later document. The
            // late end of the load before it says nothing about the form.
            if !slot.hasNewerNavigation(than: navigation) {
                slot.pendingNavigationIsFormSubmission = false
            }
            if !webView.isLoading { slot.ground?.loadEnded(isPDF: tab.isPDF) }
            pool.navigationLeftProvisional(slot, navigation)
            pool.appLinkNavigationEnded(navigation, in: slot, committed: false)
            pool.contentModeDidFail(slot, navigation: navigation)
        }
        if NavigationRules.isCertificateError(error), let tab, let pool {
            tab.set(\.loadError, LoadError(error))
            tab.loadFailures += 1
            pool.handleCertificateError(error, in: tab)
            return
        }
        if NavigationRules.isSilentError(error) {
            // Stopped (or turned into a download) before it committed: the tab is back on what it
            // showed, which for a fresh tab is nothing (docs/state-rules.md §7, Stop). The URL
            // observer ignores nil, so the address is set here. Post View, which took the
            // place of the page, keeps the post's address.
            if tab?.showsPostFrame != true { tab?.set(\.url, webView.url) }
        }
        report(error)
    }

    private func report(_ error: NSError) {
        guard !NavigationRules.isSilentError(error) else { return }
        tab?.set(\.loadError, LoadError(error))
        tab?.loadFailures += 1
    }

    /// The held page's load was decided (held, or a page committed): the user's commands that
    /// waited for it run, after this callback. A failure can't be told apart from a user load's.
    private func settled(_ slot: WebViewPool.Slot, _ pool: WebViewPool) {
        guard slot.settlesHeldPage else { return }
        Task { @MainActor [weak pool, weak slot] in
            if let pool, let slot { pool.heldPageSettled(slot) }
        }
    }

    private func endRestore() {
        guard let tab, let slot = pool?.slot(for: tab) else { return }
        slot.endRestoreInterval()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let tab else { return }
        signposter.webViewWebContentProcessDidTerminate(webView)
        pool?.onPageLost?(tab)
        if let pool, let slot = pool.slot(for: tab), pool.stoppedFirstPageDied(slot) { return }
        // WebKit may report no end for a navigation its process died under.
        if let slot = pool?.slot(for: tab) { pool?.navigationLeftProvisional(slot, nil) }
        pool?.webContentProcessDidTerminate(tab)
    }

    func updateSecurity(of webView: WKWebView) {
        guard let tab, let pool else { return }
        let state: SecurityState
        switch webView.url?.scheme?.lowercased() {
        case "https":
            if let host = webView.url?.host(), pool.trustExceptions.contains(host: host) {
                state = .certificateBypassed
            } else if webView.serverTrust == nil {
                // Nothing committed yet (a restored page's address arrives before its load): no
                // verdict, rather than a "Not Secure" that flashes in the bar until the commit.
                state = .none
            } else {
                state = webView.hasOnlySecureContent ? .secure : .notSecure
            }
        case "http":
            state = .notSecure
        default:
            state = .none
        }
        tab.set(\.security, state)
    }

    // MARK: - Authentication

    func webView(
        _ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            if let trust = space.serverTrust, pool?.trustExceptions.matches(trust, forHost: space.host) == true {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM:
            guard let tab, let host = pool?.host else {
                completionHandler(.rejectProtectionSpace, nil)
                return
            }
            let request = AuthenticationRequest(
                host: space.host, port: space.port, realm: space.realm,
                isPasswordSentInClear: space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic
                    && !space.receivesCredentialSecurely,
                previousFailureCount: challenge.previousFailureCount,
                proposedUser: challenge.proposedCredential?.user
            )
            Task {
                if let credential = await Signposts.prompt("auth", { await host.tab(tab, credentialFor: request) }) {
                    completionHandler(.useCredential, credential)
                } else {
                    // Continue without credentials, so the server's 401 page shows.
                    completionHandler(.rejectProtectionSpace, nil)
                }
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    // MARK: - Popups

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let tab, let pool else { return nil }
        return pool.openChild(
            configuration: configuration, from: tab, byLinkTap: navigationAction.navigationType == .linkActivated
        )
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let tab else { return }
        pool?.childRequestsClose(tab)
    }

    // MARK: - Link context menu

    func webView(
        _ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo
    ) async -> UIContextMenuConfiguration? {
        guard let tab, let pool else { return nil }
        return await pool.contextMenuConfiguration(for: elementInfo.linkURL, in: tab)
    }

    func webView(_ webView: WKWebView, contextMenuWillPresentForElement elementInfo: WKContextMenuElementInfo) {
        guard let tab, let pool else { return }
        pool.host?.tab(tab, linkMenuShown: true)
    }

    func webView(_ webView: WKWebView, contextMenuDidEndForElement elementInfo: WKContextMenuElementInfo) {
        guard let tab, let pool else { return }
        pool.host?.tab(tab, linkMenuShown: false)
    }

    func webView(
        _ webView: WKWebView, contextMenuForElement elementInfo: WKContextMenuElementInfo,
        willCommitWithAnimator animator: any UIContextMenuInteractionCommitAnimating
    ) {
        guard let tab, let pool else { return }
        pool.commitPreview(of: elementInfo.linkURL, in: tab, animator: animator)
    }

    // MARK: - JavaScript dialogs

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        guard let tab, let pool, pool.mayShowDialog(for: tab), let host = pool.host else { return }
        let site = Self.site(of: frame.securityOrigin)
        await Signposts.prompt("alert") { await host.tab(tab, alert: message, from: site) }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        guard let tab, let pool, pool.mayShowDialog(for: tab), let host = pool.host else { return false }
        let site = Self.site(of: frame.securityOrigin)
        return await Signposts.prompt("confirm") { await host.tab(tab, confirm: message, from: site) }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
        initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        guard let tab, let pool, pool.mayShowDialog(for: tab), let host = pool.host else { return nil }
        let site = Self.site(of: frame.securityOrigin)
        return await Signposts.prompt("prompt") {
            await host.tab(tab, prompt: prompt, defaultText: defaultText, from: site)
        }
    }

    // MARK: - Permissions

    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        let permissions: [SitePermission] = switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        case .cameraAndMicrophone: [.camera, .microphone]
        @unknown default: [.camera, .microphone]
        }
        return await decide(permissions, origin: origin)
    }

    func webView(
        _ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        Task { decisionHandler(await decide([.location], origin: origin)) }
    }

    func webView(
        _ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        Task { decisionHandler(await decide([.motion], origin: origin)) }
    }

    private func decide(_ permissions: [SitePermission], origin: WKSecurityOrigin) async -> WKPermissionDecision {
        guard let tab, let pool else { return .deny }
        return await pool.decide(permissions, site: Self.site(of: origin), for: tab) ? .grant : .deny
    }

    /// `https://example.com`, with the port only when it is not the scheme's default.
    static func site(of origin: WKSecurityOrigin) -> String {
        origin.port == 0 ? "\(origin.protocol)://\(origin.host)" : "\(origin.protocol)://\(origin.host):\(origin.port)"
    }
}

extension LoadError {
    init(_ error: NSError) {
        let inner = error.userInfo[NSUnderlyingErrorKey] as? NSError
        let underlying = inner.map { (domain: $0.domain, code: $0.code) }
        // CFNetwork's POSIX error, on the error or the one under it: a refused connection is 61.
        let streamKey = "_kCFStreamErrorCodeKey"
        let streamCode = (error.userInfo[streamKey] as? Int) ?? (inner?.userInfo[streamKey] as? Int)
        self.init(
            url: error.userInfo[NSURLErrorFailingURLErrorKey] as? URL, code: error.code, domain: error.domain,
            message: error.localizedDescription,
            failure: LoadFailure(domain: error.domain, code: error.code, underlying: underlying, streamCode: streamCode)
        )
    }
}
#endif
