#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import Observation
import PerfSignposts
import TabGalleryUI
import UIKit

// The ways into Messages (docs/decisions.md, "Messages, easy to find").

extension MessagesEntry {
    /// Set at launch, before any window, though the app makes Messages after the first frame: the entry points never pop in.
    public static var isOffered = false
    /// For an entry point tapped before the service exists.
    public static var makeService: (() -> Void)?
}

/// Messages' unread count for every window: each updates once per change, off every scroll and layout path.
@MainActor
enum MessagesUnreadWatch {
    private(set) static var unread = MessagesUnread.none
    private static var isWatching = false
    private static let windows = NSHashTable<BrowserViewController>.weakObjects()

    static func add(_ browser: BrowserViewController) {
        windows.add(browser)
        if !isWatching { watch() }
        browser.applyMessagesEntry()
    }

    /// The service's (muted conversations don't raise it), or the fixtures' rows by the same rule.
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
    /// From before its service is made.
    var offersMessages: Bool {
        #if DEBUG
        if let offer = messagesUI.offerForTest { return offer }
        #endif
        return MessagesEntry.isOffered || hasMessages
    }

    var isMessagesInPane: Bool { isSidePaneShown && sidePaneUI.section == .messages }

    /// Messages opens (the Passport signed out); the bar's button while Messages is open goes back to the page. The tap reads the one state
    /// (`isMessagesOpen`), never the button's face, so the last tap of a fast run always wins.
    func messagesEntryTapped(source: String, cause: PaneCause) {
        Signposts.signposter.emitEvent(Signposts.messagesEntry, "\(source, privacy: .public)")
        if source == "bar", isMessagesOpen {
            if messagesShowsInPane { closeSidePane(animated: true, cause: cause) } else { hideMessagesSurface(animated: true, cause: cause) }
            return
        }
        if messagesModel == nil { MessagesEntry.makeService?() }
        showMessages(cause: cause)
    }

    /// Draws the entry points' faces from `isMessagesOpen`, on every change (`sideRequestDidChange`). Cheap: each view acts only on a change.
    func applyMessagesEntry() {
        if let item = barItems[.messages] { applyVerticalMessages(item) }
        updateVerticalBarStyle()
        // Under the full-screen surface Plain's own bar is out of sight, so it changes at once: animated there, UIKit keeps the
        // animation states open and the fades never end. The Duo's vertical bar stays in sight, and turns above.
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

    /// The Duo's vertical bar holds Plain's own button, so its face is drawn at once. Only the item's own properties go through the bars' gate:
    /// the bar rebuilds an item whose image changes, and the next fast tap is lost.
    private func applyVerticalMessages(_ item: UIBarButtonItem) {
        if let button = item.customView as? BarButton {
            if button.isEnabled != item.isEnabled { button.isEnabled = item.isEnabled }
            // The regular accent in a private tab too: it is on only while Messages fills the window, on Paper.
            button.applyMessagesFace(selected: rules.messagesButtonSelected, unread: MessagesUnreadWatch.unread)
        }
        // Changed in place: a new action could have the bar build the item again under a finger.
        (item.menuRepresentation as? UIAction)?.state = rules.messagesButtonSelected ? .on : .off
        // Messages overflows with its neighbours, except while it fills the window: there it is the way back. Never while someone types an
        // address. After the face: the button leaves the window and comes back, and a turn asked for while it is out has no motion.
        var priority = item.visibilityPriority
        priority = .high
        if isMessagesSurfaceOpen { priority = .init(rawValue: priority.rawValue + 1) }
        barGate.update(.priority(.messages), current: { item.visibilityPriority }, to: priority) { [weak self] in
            item.visibilityPriority = $0
            // The system's bar ranks its items as they are put in, not when a priority changes: out, then in.
            if let self, let items = toolbarItems, !items.isEmpty { setToolbarItems([], animated: false); setToolbarItems(items, animated: false) }
        }
    }
}

enum StartShortcutIDs {
    static let messages = "start.messages"
}
#endif
