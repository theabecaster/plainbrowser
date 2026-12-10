#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import Observation
import PerfSignposts
import TabGalleryUI
import UIKit

// Messages, easy to find (owner, 2026-12-07: "messages are too hidden"; docs/decisions.md,
// "Messages, easy to find"): a glyph in the pill opposite Reload, a shortcut on the start screen,
// and a red dot on the glyph, on More and on the side pane's segment while anything is unread.

extension MessagesEntry {
    /// The app makes Messages after the first frame: set at launch, before any window, so the
    /// entry points are in place from the first frame and never pop in (the app's
    /// `startMessages` gives the service a moment later).
    public static var isOffered = false
    /// Makes the service now: an entry point tapped in the moment before it exists.
    public static var makeService: (() -> Void)?
}

/// Messages' unread count for every window, read through Observation: the service's count (the
/// app icon's badge) changes only when the number does, so each window's entry points update once
/// per change, off every scroll and layout path.
@MainActor
enum MessagesUnreadWatch {
    private(set) static var unread = MessagesUnread.none
    private static var isWatching = false
    private static let windows = NSHashTable<BrowserViewController>.weakObjects()

    /// A window joins (once Messages is connected to it) and gets the count at once.
    static func add(_ browser: BrowserViewController) {
        windows.add(browser)
        if !isWatching { watch() }
        browser.applyMessagesEntry()
    }

    /// The count from the model: the service's (muted conversations don't raise it), or the
    /// fixtures' rows by the same rule.
    private static func count(_ model: any MessagesUIModel) -> Int {
        if let service = (model as? MessagesServiceModel)?.service { return service.unreadCount }
        let now = Date()
        return model.conversations.reduce(0) { $0 + ($1.isMuted(at: now) ? 0 : $1.unreadCount) }
    }

    private static func watch() {
        guard let model = MessagesEntry.model else { return }
        isWatching = true
        let value = withObservationTracking {
            MessagesUnread(count(model))
        } onChange: {
            Task { @MainActor in watch() }
        }
        guard value != unread else { return }
        unread = value
        for browser in windows.allObjects { browser.applyMessagesEntry() }
    }
}

extension BrowserViewController {
    /// Messages has its entry points in this window: the app offers it (before its service is
    /// made), or the service (or the fixtures) is here.
    var offersMessages: Bool { MessagesEntry.isOffered || hasMessages }

    /// Messages is the side pane's section, on screen.
    var isMessagesInPane: Bool { isSidePaneShown && sidePaneUI.section == .messages }

    /// An entry point's tap: Messages opens (the Passport signed out), beside the page where the
    /// pane can show. The bar's button while Messages is open goes back to the page, as Safari's
    /// sidebar button hides its sidebar.
    ///
    /// The tap is an intent and nothing more: it reads the one state (`isMessagesOpen`), never
    /// the button's face or a copy of the rules, and asks for the other. The button, the pane and
    /// the surface then draw themselves from the state, so the last tap of a fast run always
    /// wins and the button cannot show what is not there (owner, 2026-12-09).
    func messagesEntryTapped(source: String) {
        Signposts.signposter.emitEvent(Signposts.messagesEntry, "\(source, privacy: .public)")
        if source == "bar", isMessagesOpen {
            if messagesShowsInPane { closeSidePane(animated: true) } else { hideMessagesSurface(animated: true) }
            return
        }
        if messagesModel == nil { MessagesEntry.makeService?() }
        showMessages()
    }

    /// Draws the entry points' faces from the state: the bar's Messages button (selected while
    /// Messages is open, its red dot while something is unread: the phone or top bar's button, or
    /// the Duo's vertical bar item) and the pane's segment. The views keep nothing of their own
    /// to decide by: what they show is what this last drew from `isMessagesOpen`, and it is
    /// drawn again on every change of it (`sideRequestDidChange`). Cheap: each view acts only on
    /// a change.
    func applyMessagesEntry() {
        // Under the full-screen Messages surface the bar is out of sight: its glyph and dots
        // change at once. Animated there, the fades never ended (a conversation read on a phone:
        // UIKit kept their animation states open, and a UI test waited 60 s a step for them).
        if isMessagesSurfaceOpen, UIView.areAnimationsEnabled {
            return UIView.performWithoutAnimation(applyMessagesEntry)
        }
        let unread = MessagesUnreadWatch.unread
        pill.setMessages(.hidden, unread: unread)
        let selected = rules.messagesButtonSelected
        buttonBar.setMessages(selected: selected, unread: unread)
        if let item = barItems[.messages] {
            // The system bar's item keeps one image: selected is the system's own look
            // (`isSelected`). Changing the item's image makes the bar rebuild its button, and the
            // next tap, if it comes fast, is lost (measured 2026-12-09 on the Duo closed: with the
            // image swapped, every second tap of a fast run did nothing; `isSelected` and the
            // badge cost no tap). A symbol transition (`setSymbolImage`) loses it too.
            if item.isSelected != selected { item.isSelected = selected }
            let dot = unread.showsDot && !selected
            if (item.badge != nil) != dot { item.badge = dot ? .indicator() : nil }
            if item.accessibilityValue != unread.spoken { item.accessibilityValue = unread.spoken }
        }
        sidePaneUI.controller?.setMessagesUnread(unread)
    }
}

extension BrowserViewController {
    /// A link or a card in a thread opened in the page beside the pane (owner, 2026-12-07: "if
    /// I'm full screen chat I don't even realize it went"). With the pane wider than Narrow, or
    /// with the whole width, it steps down to Narrow, so the page that
    /// opened is plainly there; the user's resize is the undo. Either way the page arrives: it
    /// slides out from under the pane and comes up from a dim, once (Reduce Motion: the fade
    /// alone). Narrowing, the pane's step and the page's arrival are one move on one spring
    /// (`Motion.surfaceArrive`; design review, 2026-12-07: as two steps it read as two).
    func messagesMakeWayForPage() {
        guard isMessagesInPane else { return }
        if duo.isResizing, sidePaneUI.takesOver {
            // Mid-resize the divider cannot move: the state gives the page its room now, and the
            // resize's own layout draws it, as for a page arriving from outside
            // (`showPageBesideSidePane(arriving:)`; second round 6).
            sidePaneUI.takesOver = false
            saveSidePaneState()
            return
        }
        let signposter = Signposts.signposter
        if FixedChoices.messagesLinkNarrowsPane, sidePaneDividerMayAct, let divider = duo.layout?.sidePaneDivider,
           case let toWhole = sidePaneUI.takesOver || sidePaneUI.divider?.isSettlingToTakeOver == true,
           divider.rests.count > 1 || toWhole {
            let shown = divider.rest(for: sidePaneUI.restWidth).width
            // Full Width still on its way counts as the whole width: the page must not end covered.
            if toWhole || shown > .narrow {
                signposter.emitEvent(Signposts.messagesLinkBeside, "narrowed")
                sidePaneUI.divider?.move(
                    to: .rest(divider.rests.count > 1 ? .narrow : divider.rests[0].width), spring: Motion.surfaceArriveSpring
                )
                pageArrivesFromPane()
                return
            }
        }
        signposter.emitEvent(Signposts.messagesLinkBeside, "arrival")
        pageArrivesFromPane()
    }

    /// The page comes out from under the pane and up from a dim, on `Motion.surfaceArrive`.
    private func pageArrivesFromPane() {
        let page = webContainer
        guard page.window != nil, !isShowingGallery else { return }
        // Toward the pane: the page comes out from under it.
        let fromPane = (view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1) * CGFloat(FixedChoices.messagesPageArrivalTravel)
        page.alpha = CGFloat(FixedChoices.messagesPageArrivalDim)
        if !Motion.prefersCrossfade { page.transform = CGAffineTransform(translationX: fromPane, y: 0) }
        UIView.animate(Motion.surfaceArrive) {
            page.alpha = 1
            page.transform = .identity
        }
    }
}

/// The start screen shortcut's identifier, for its live badge.
enum StartShortcutIDs {
    static let messages = "start.messages"
}
#endif
