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
    public func perform(_ command: PlainCommand, cause: PaneCause) {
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
            // Its thread opens over its site's page: Messages over that page goes first (gated via
            // `LateWork` when deferred; F3).
            switch cause {
            case .user:
                givePageItsRoom(for: .outside, animated: false, cause: .user)
                openSiteComments(host: target.host, comment: target.comment)
            case .late(let ticket, let door):
                sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: {
                    self.openSiteComments(host: target.host, comment: target.comment)
                }, pane: {
                    self.givePageItsRoom(for: .outside, animated: false, cause: .late(ticket, door: door))
                })
            }
            return
        }
        if case .open(let url, let origin) = command {
            return open(externalURL: url, source: origin == .otherApp ? .otherApp : .system, cause: cause)
        }
        let performContent = {
            switch command {
            case .focusSearch, .newTab, .newPrivateTab:
                // The window's fallback on screen is the new tab when it is of that mode
                // (`openNewTab`, principle 1); otherwise a new one.
                self.openNewTab(private: command == .newPrivateTab)
            case .search(let query):
                if self.isShowingGallery { self.dismissGalleryFading() }
                guard let url = self.data.searchEngine.resultsURL(for: query) else { return }
                // A tab of the window's mode, as a link from another app (owner D11 = B): the
                // window's fallback on screen takes the results (principle 1); otherwise a new tab.
                _ = self.tabForArrivingContent(private: self.showsPrivateMode)
                self.load(url, kind: .typed)
            case .showTabs:
                // On a cold launch the saved tabs come in after the first frame; the switcher waits
                // for them, or for the restore to end without them (a failed read).
                guard self.session.tabs.isRestoreDone else {
                    self.showTabsAwaitingSession = true
                    self.showTabsTicket = cause.ticket ?? self.sidePaneUI.ticket()
                    return
                }
                guard !self.isShowingGallery else { return }
                self.endAddressEditing()
                // With nothing to switch to, the gallery has no cards and stays shut: the search
                // field, where Plain starts, is what shows.
                if self.presentGallery(source: "system", allowsOverMessagesSurface: !cause.isUser) == nil, !self.isShowingGallery {
                    self.beginAddressEditing()
                }
            case .open:
                break
            }
        }
        let root = navigationController ?? self
        // Not animated: the app is coming forward, and the gallery checks for a sheet at once.
        if root.presentedViewController != nil { root.dismiss(animated: false) }
        // New Tab, Search, Show Tabs from outside act on the browser: Messages over it goes, at
        // once, as the sheet above did (the search field or the switcher comes up next). Deferred
        // commands gate only the pane effect through `LateWork` while still opening content (F3).
        switch cause {
        case .user:
            givePageItsRoom(for: .outside, animated: false, cause: .user)
            performContent()
        case .late(let ticket, let door):
            if command == .showTabs, !session.tabs.isRestoreDone {
                // Keep the original command's ticket intact until the saved tabs arrive so a newer
                // pane choice while restoring drops only the pane effect then.
                showTabsAwaitingSession = true
                showTabsTicket = ticket
                return
            }
            sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: performContent, pane: {
                self.givePageItsRoom(for: .outside, animated: false, cause: .late(ticket, door: door))
            })
        }
    }

    /// The saved tabs are in: a Show Tabs that waited for them runs now.
    func sessionDidLoadForCommands() {
        guard showTabsAwaitingSession else { return }
        let ticket = showTabsTicket ?? sidePaneUI.ticket()
        showTabsAwaitingSession = false
        showTabsTicket = nil
        let root = navigationController ?? self
        if root.presentedViewController != nil { root.dismiss(animated: false) }
        sidePaneUI.finish(LateWork(ticket: ticket), door: "system.showTabs", content: {
            guard !self.isShowingGallery else { return }
            self.endAddressEditing()
            if self.presentGallery(source: "system", allowsOverMessagesSurface: true) == nil, !self.isShowingGallery {
                self.beginAddressEditing()
            }
        }, pane: {
            self.givePageItsRoom(for: .outside, animated: false, cause: .late(ticket, door: "system.showTabs"))
        })
    }
}

extension PlainCommand {
    var signpostName: String {
        switch self {
        case .focusSearch: "focusSearch"
        case .search: "search"
        case .open: "open"
        case .newTab: "newTab"
        case .newPrivateTab: "newPrivateTab"
        case .showTabs: "showTabs"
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
