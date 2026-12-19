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
    /// Does what Shortcuts, Siri, a widget, a control or a Spotlight result asked
    /// (docs/research/system-integration.md). Whatever was on screen (a sheet, the gallery) gives
    /// way first, as for a link from another app. Each command ends on the screen a tap in Plain
    /// would reach: a new tab with the search field, a page, or the tab switcher.
    /// `fromOutside`: the command brought Plain forward (the scene's links, intents and
    /// activities): a page it opens hides Messages in every form (`PageAsk.linkFromOutside`).
    public func perform(_ command: PlainCommand, fromOutside: Bool = false, cause: PaneCause) {
        Signposts.signposter.emitEvent(Signposts.systemCommand, "\(command.signpostName, privacy: .public)")
        // A later command supersedes a Show Tabs still waiting for the saved tabs: the gallery
        // must not pop up over what the user asked for next.
        if command != .showTabs {
            showTabsAwaitingSession = false
            showTabsTicket = nil
        }
        // A Passport link (a friend's code, an invite) opens the Passport, not a page.
        if case .open(let url, _) = command, PassportLinkCenter.shared.take(url) { return }
        // A comment's link (`plainbrowser.com/c#<host>/<id>`) opens its thread, not a page.
        if case .open(let url, _) = command, let target = SiteCommentLink.target(of: url), siteCommentsHooks.messages != nil {
            // Its thread opens over its site's page: Messages over that page goes first, gated by `cause`.
            givePageItsRoom(for: .outside, animated: false, cause: cause)
            return openSiteComments(host: target.host, comment: target.comment)
        }
        if case .open(let url, let origin) = command {
            return open(externalURL: url, source: origin == .otherApp ? .otherApp : .system, fromOutside: fromOutside, cause: cause)
        }
        // Messages links use Messages' own open path rather than the browser's page/tab dismissal.
        // In the app `SceneDelegate` routes them through `AppServices` so cold launch waits for
        // the account; handling them here too keeps direct `perform` calls consistent.
        switch command {
        case .openChat(let conversationID, let messageID, let accountTag):
            // A card's tap names its account; this direct path cannot check it, so then the list.
            return openMessagesFromNotification(conversationID: accountTag == nil ? conversationID : nil, messageID: accountTag == nil ? messageID : nil, cause: cause)
        case .openMessages:
            return openMessagesFromNotification(conversationID: nil, messageID: nil, cause: cause)
        default:
            break
        }
        let root = navigationController ?? self
        // Not animated: the app is coming forward, and the gallery checks for a sheet at once.
        if root.presentedViewController != nil { root.dismiss(animated: false) }
        switch command {
        case .focusSearch, .newTab, .newPrivateTab:
            // New Tab and Search from outside act on the browser: Messages over it goes, at once,
            // as the sheet above did (gated by `cause`).
            givePageItsRoom(for: .outside, animated: false, cause: cause)
            // The window's fallback on screen is the new tab when it is of that mode
            // (`openNewTab`, principle 1); otherwise a new one.
            openNewTab(private: command == .newPrivateTab, cause: cause)
        case .search(let query):
            givePageItsRoom(for: .outside, animated: false, cause: cause)
            if isShowingGallery { dismissGalleryFading() }
            guard let url = data.searchEngine.resultsURL(for: query) else { return }
            // A tab of the window's mode, as a link from another app (owner D11 = B): the
            // window's fallback on screen takes the results (principle 1); otherwise a new tab.
            _ = tabForArrivingContent(private: showsPrivateMode)
            load(url, kind: .typed)
        case .showTabs:
            // On a cold launch the saved tabs come in after the first frame; the switcher waits
            // for them, or for the restore to end without them (a failed read).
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

    /// Runs dev's Show Tabs steps in dev's order (`presentGallery` with its viewer guard and
    /// fallback first), then applies the gated room-making step unless a post viewer over Messages
    /// refused the switcher.
    private func performShowTabs(cause: PaneCause) {
        guard !isShowingGallery else { return }
        endAddressEditing()
        // With nothing to switch to, the gallery has no cards and stays shut: the search
        // field, where Plain starts, is what shows, once the page has its room again (the field
        // never takes the keyboard under the full-screen Messages, fix-hold-keyboard).
        // Dev's fallback is kept: no transition (a fade) opens the field too. Over Messages the
        // switcher always fades (`presentGallery`), so there it counts as a fade only where the
        // page had no picture to zoom from, as before (PaneGateTests' Show Tabs cases).
        let transition = presentGallery(source: "system")
        let fadedOverCover = tabsUI.gallery?.leavesToWhatItCovered == true
            && webContainer.snapshotView(afterScreenUpdates: false) != nil
        let noCards = transition == nil && !fadedOverCover
        if !(isShowingPostViewer && messagesUI.viewer.placement == .overMessages) {
            givePageItsRoom(for: .outside, animated: false, cause: cause)
        }
        if noCards { beginAddressEditing() }
    }

    /// The saved tabs are in: a Show Tabs that waited for them runs now.
    func sessionDidLoadForCommands() {
        guard showTabsAwaitingSession else { return }
        let ticket = showTabsTicket ?? sidePaneUI.ticket()
        showTabsAwaitingSession = false
        showTabsTicket = nil
        let root = navigationController ?? self
        if root.presentedViewController != nil { root.dismiss(animated: false) }
        performShowTabs(cause: .late(ticket, door: "system.showTabs"))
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
    /// Offers the page on screen to the user's other devices: Safari on a Mac, or the default
    /// browser on an iPad, picks it up from the Dock or the app switcher. A private tab offers
    /// nothing (`FixedChoices.handoffInPrivateTabs`), nor does the start screen, a failed load or
    /// the reader's own page. The activity is never eligible for search or Siri suggestions, so
    /// iOS keeps no record of it. An isolated test run (`TestIsolation`) offers nothing: its pages
    /// would show up on the owner's Mac and iPad.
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
