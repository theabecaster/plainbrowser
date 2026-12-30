#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import Observation
import PerfSignposts
import TabGalleryUI
import UIKit

// The ways into Messages (docs/decisions.md, "Messages, easy to find"): a glyph in the pill opposite Reload,
// a shortcut on the start screen, and a red dot while anything is unread.

extension MessagesEntry {
    /// The app makes Messages after the first frame. This is set at launch, before any window, so the entry
    /// points are in place from the first frame and never pop in.
    public static var isOffered = false
    /// Makes the service now: an entry point tapped in the moment before it exists.
    public static var makeService: (() -> Void)?
}

/// Messages' unread count for every window, read through Observation: each window's entry points update once
/// per change, off every scroll and layout path.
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
    var offersMessages: Bool {
        #if DEBUG
        if let offer = messagesUI.offerForTest { return offer }
        #endif
        return MessagesEntry.isOffered || hasMessages
    }

    /// Messages is the side pane's section, on screen.
    var isMessagesInPane: Bool { isSidePaneShown && sidePaneUI.section == .messages }

    /// An entry point's tap: Messages opens (the Passport signed out), beside the page where the pane can show.
    /// The bar's button while Messages is open goes back to the page.
    ///
    /// The tap reads the one state (`isMessagesOpen`), never the button's face or a copy of the rules, and asks
    /// for the other. The button, the pane and the surface then draw themselves from the state, so the last tap
    /// of a fast run always wins and the button cannot show what is not there.
    func messagesEntryTapped(source: String, cause: PaneCause) {
        Signposts.signposter.emitEvent(Signposts.messagesEntry, "\(source, privacy: .public)")
        if source == "bar", isMessagesOpen {
            if messagesShowsInPane { closeSidePane(animated: true, cause: cause) } else { hideMessagesSurface(animated: true, cause: cause) }
            return
        }
        if messagesModel == nil { MessagesEntry.makeService?() }
        showMessages(cause: cause)
    }

    /// Draws the entry points' faces from `isMessagesOpen`: the bar's Messages button (or the Duo's vertical bar
    /// item) and the pane's segment. The views keep nothing of their own to decide by, and it is drawn again on
    /// every change (`sideRequestDidChange`). Cheap: each view acts only on a change.
    func applyMessagesEntry() {
        if let item = barItems[.messages] { applyVerticalMessages(item) }
        updateVerticalBarStyle()
        // Under the full-screen Messages surface Plain's own bar is out of sight, so its glyph and dots change
        // at once: animated there, UIKit keeps the animation states open and the fades never end. The Duo's
        // vertical bar stays in sight beside it, and turns above.
        if isMessagesSurfaceOpen, UIView.areAnimationsEnabled {
            UIView.performWithoutAnimation(applyOwnMessagesFaces)
        } else {
            applyOwnMessagesFaces()
        }
    }

    private func applyOwnMessagesFaces() {
        let unread = MessagesUnreadWatch.unread
        pill.setMessages(.hidden, unread: unread)
        buttonBar.setMessages(selected: rules.messagesButtonSelected, unread: unread)
        sidePaneUI.controller?.setMessagesUnread(unread)
    }

    /// The Duo's vertical bar: the item holds Plain's own button (`BarButton.forVerticalBar`), so its face is
    /// drawn at once, under a finger too. Only the item's own properties go through the bars' gate: the bar
    /// rebuilds an item whose image changes, and the next fast tap is lost.
    private func applyVerticalMessages(_ item: UIBarButtonItem) {
        if let button = item.customView as? BarButton {
            if button.isEnabled != item.isEnabled { button.isEnabled = item.isEnabled }
            // The regular accent in a private tab too: it is on only while Messages fills the window, on Paper, and
            // the bar's capsule is light with it.
            button.applyMessagesFace(selected: rules.messagesButtonSelected, unread: MessagesUnreadWatch.unread)
        }
        // The same action, changed in place: a new one set on the item could have the bar build it again under
        // a finger.
        (item.menuRepresentation as? UIAction)?.state = rules.messagesButtonSelected ? .on : .off
        // Messages overflows with its neighbours, except while it fills the window: there it is the way back,
        // and the keyboard shortens the vertical bar, so More goes first. Never while someone types an address.
        // After the face: the button leaves the window and comes back, and a turn it already began goes on
        // there (`OnCircle.didMoveToWindow`); one asked for while it is out has no motion.
        var priority = item.visibilityPriority
        priority = .high
        if isMessagesSurfaceOpen { priority = .init(rawValue: priority.rawValue + 1) }
        barGate.update(.priority(.messages), current: { item.visibilityPriority }, to: priority) { [weak self] in
            item.visibilityPriority = $0
            // The system's bar ranks its items as they are put in, not when a priority changes,
            // and the same items set again count as no change: out, then in.
            if let self, let items = toolbarItems, !items.isEmpty { setToolbarItems([], animated: false); setToolbarItems(items, animated: false) }
        }
    }
}

/// The start screen shortcut's identifier, for its live badge.
enum StartShortcutIDs {
    static let messages = "start.messages"
}
#endif
