#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import PerfSignposts
import PlainShared
import UIKit
import WebEngine

// MARK: - Commands from the system

extension BrowserViewController {
    /// Does what Shortcuts, Siri, a widget, a control or a Spotlight action asked. Whatever was on
    /// screen (a sheet, the gallery) gives way first.
    /// `fromOutside`: the command brought Plain forward: a page it opens hides Messages in every form
    /// (`PageAsk.linkFromOutside`).
    public func perform(_ command: PlainCommand, fromOutside: Bool = false, cause: PaneCause) {
        inOrder { [weak self] in self?.performNow(command, fromOutside: fromOutside, cause: cause) }
    }

    private func performNow(_ command: PlainCommand, fromOutside: Bool, cause: PaneCause) {
        Signposts.signposter.emitEvent(Signposts.systemCommand, "\(command.signpostName, privacy: .public)")
        // A later command supersedes a Show Tabs still waiting for the saved tabs.
        if command != .showTabs {
            showTabsAwaitingSession = false
            showTabsTicket = nil
        }
        // A Passport link (a friend's code, an invite) opens the Passport, not a page.
        if case .open(let url, _) = command, PassportLinkCenter.shared.take(url) { return }
        // A comment's link (`plainbrowser.com/c#<host>/<id>`) opens its thread, not a page.
        if case .open(let url, _) = command, let target = SiteCommentLink.target(of: url), siteCommentsHooks.messages != nil {
            givePageItsRoom(for: .outside, animated: false, cause: cause)
            return openSiteComments(host: target.host, comment: target.comment)
        }
        if case .open(let url, let origin) = command {
            return open(externalURL: url, source: origin == .otherApp ? .otherApp : .system, fromOutside: fromOutside, cause: cause)
        }
        // `SceneDelegate` routes Messages links through `AppServices`, so a cold launch waits for the
        // account; handling them here too keeps direct `perform` calls consistent.
        switch command {
        case .openChat(let conversationID, let messageID, let accountTag):
            // A card's tap names its account; this direct path cannot check it, so then the list.
            return openMessagesFromNotification(conversationID: accountTag == nil ? conversationID : nil, messageID: accountTag == nil ? messageID : nil, cause: cause)
        case .openMessages:
            return openMessagesFromNotification(conversationID: nil, messageID: nil, cause: cause)
        default:
            break
        }
        whenClear { [weak self] in self?.performOnClearScreen(command, cause: cause) }
    }

    /// Something covers the whole window (a camera, a scanner): UIKit keeps the browser's view out of
    /// its window meanwhile, and nothing can open in it.
    public var isOutOfItsWindow: Bool { viewIfLoaded?.window == nil }

    /// Closes what covers the browser and then runs `act`: at once when nothing does. A sheet may
    /// still count as presented for a while after its dismissal, and the field and the switcher
    /// never open under one, so `act` waits for it.
    public func clearScreen(then act: @escaping () -> Void) {
        waitingForClearScreen.append(act)
        closeSheetAtOnce()
        runWaitingForClearScreen()
    }

    /// A sheet, menu or alert is over the browser, or on its way out.
    var isUnderPresentation: Bool { (navigationController ?? self).presentedViewController != nil }

    private func whenClear(_ act: @escaping () -> Void) {
        if isUnderPresentation || !waitingForClearScreen.isEmpty { clearScreen(then: act) } else { act() }
    }

    /// Runs `act` now, or after the commands that still wait for a sheet to close: a page asked for
    /// after New Private Tab opens in that window's private mode, never before it.
    public func inOrder(_ act: @escaping () -> Void) {
        if waitingForClearScreen.isEmpty { act() } else { clearScreen(then: act) }
    }

    /// A sheet `closeSheetAtOnce` closed is gone. One that opened meanwhile goes too, for a command.
    func sheetIsGone() {
        guard !waitingForClearScreen.isEmpty else { return }
        closeSheetAtOnce()
        runWaitingForClearScreen()
    }

    private func runWaitingForClearScreen() {
        guard !waitingForClearScreen.isEmpty else { return }
        // Still closing: `finishClosing` asks until it is gone, and calls `sheetIsGone`.
        guard (navigationController ?? self).presentedViewController == nil else { return }
        guard !isOutOfItsWindow else {
            // The full screen is gone, and the view comes back with the next layout.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.runWaitingForClearScreen() }
            return
        }
        let waiting = waitingForClearScreen
        waitingForClearScreen = []
        for act in waiting { act() }
    }

    private func performOnClearScreen(_ command: PlainCommand, cause: PaneCause) {
        switch command {
        case .focusSearch, .newTab, .newPrivateTab:
            givePageItsRoom(for: .outside, animated: false, cause: cause)
            openNewTab(private: command == .newPrivateTab, cause: cause)
        case .search(let query):
            givePageItsRoom(for: .outside, animated: false, cause: cause)
            if isShowingGallery { dismissGalleryFading() }
            guard let url = data.searchEngine.resultsURL(for: query) else { return }
            // A tab of the window's mode, as a link from another app.
            _ = tabForArrivingContent(private: showsPrivateMode)
            load(url, kind: .typed)
        case .showTabs:
            // The switcher waits for the saved tabs, or for the restore to end without them.
            guard session.tabs.isRestoreDone else {
                showTabsAwaitingSession = true
                showTabsTicket = cause.ticket ?? sidePaneUI.ticket()
                return
            }
            performShowTabs(cause: cause)
        case .open, .openChat, .openMessages:
            break
        }
    }

    /// Makes the page room after the switcher's own guards, unless a post viewer over Messages refused
    /// the switcher.
    private func performShowTabs(cause: PaneCause) {
        guard !isShowingGallery else { return }
        endAddressEditing()
        // With nothing to switch to, the gallery stays shut and the search field shows, once the
        // page has its room again (the field never takes the keyboard under full-screen Messages).
        // No transition (a fade) opens the field too. Over Messages the switcher always fades, so
        // there it counts as a fade only where the page had no picture to zoom from.
        let transition = presentGallery(source: "system")
        let fadedOverCover = tabsUI.gallery?.leavesToWhatItCovered == true
            && webContainer.snapshotView(afterScreenUpdates: false) != nil
        let noCards = transition == nil && !fadedOverCover
        if !(isShowingPostViewer && messagesUI.viewer.placement == .overMessages) {
            givePageItsRoom(for: .outside, animated: false, cause: cause)
        }
        if noCards { beginAddressEditing() }
    }

    func sessionDidLoadForCommands() {
        guard showTabsAwaitingSession else { return }
        let ticket = showTabsTicket ?? sidePaneUI.ticket()
        showTabsAwaitingSession = false
        showTabsTicket = nil
        whenClear { [weak self] in self?.performShowTabs(cause: .late(ticket, door: "system.showTabs")) }
    }
}

extension PlainCommand {
    public var signpostName: String {
        switch self {
        case .focusSearch: "focusSearch"
        case .search: "search"
        case .open: "open"
        case .newTab: "newTab"
        case .newPrivateTab: "newPrivateTab"
        case .showTabs: "showTabs"
        case .openChat: "openChat"
        case .openMessages: "openMessages"
        }
    }
}

// MARK: - Handoff

extension BrowserViewController {
    /// Offers the page on screen to the user's other devices (Handoff). A private tab offers nothing,
    /// nor does the start screen, a failed load or the reader's own page. The activity is never
    /// eligible for search or Siri suggestions, so iOS keeps no record of it. An isolated test run
    /// offers nothing: its pages would show up on the person's other devices.
    func updateHandoff(page: URL?, title: String, isPrivate: Bool) {
        let shared: URL? = {
            guard !TestIsolation.isActive, !isPrivate || FixedChoices.handoffInPrivateTabs, let page,
                  let scheme = page.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            return page
        }()
        guard let shared else {
            userActivity?.invalidate()
            userActivity = nil
            return
        }
        if let activity = userActivity, activity.webpageURL == shared, activity.title == title { return }
        let activity = userActivity ?? Self.makeHandoffActivity()
        activity.webpageURL = shared
        activity.title = title.isEmpty ? nil : title
        userActivity = activity
        activity.becomeCurrent()
    }

    private static func makeHandoffActivity() -> NSUserActivity {
        let activity = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.isEligibleForPrediction = false
        activity.isEligibleForPublicIndexing = false
        return activity
    }
}
#endif
