import Foundation

// The hardware keyboard's shortcuts (docs/research/gestures.md, "Keyboard"). Safari's keys, so a
// Safari user's hands already know them. Each one acts only where its control would: it asks the
// same `ControlRules` predicate as its button or menu item (docs/state-rules.md, principle 3), so
// a key never does what the screen does not offer. Pure, so the table and its rules test on macOS.

/// The modifier keys of a shortcut, without UIKit (the shell maps them to `UIKeyModifierFlags`).
public struct KeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let command = KeyModifiers(rawValue: 1 << 0)
    public static let shift = KeyModifiers(rawValue: 1 << 1)
    public static let control = KeyModifiers(rawValue: 1 << 2)
    public static let option = KeyModifiers(rawValue: 1 << 3)
}

/// One keyboard shortcut and what it does.
public enum KeyShortcut: Sendable, Hashable {
    case newTab, newPrivateTab, closeTab, reopenClosedTab
    /// Close Other Tabs: Safari's ⌥⌘W.
    case closeOtherTabs
    /// ⌘Z after a close: the system's undo, which a web view holding the keys would otherwise
    /// answer with its own (empty) undo.
    case undoCloseTab
    /// ⇧⌘Z after an undone Split Tabs or Separate Tabs: the system's redo, for the same reason.
    /// Not listed: the system's Edit menu names it.
    case redoTabChange
    case openLocation, reload, stop
    /// Reload Without Cache: Safari's ⌥⌘R (Chrome's ⇧⌘R is Reader here, as in Safari).
    case reloadFromOrigin
    case back, forward
    case find, findNext, findPrevious
    case addFavorite, readLater
    case nextTab, previousTab
    /// ⌘1 to ⌘8 pick that tab of the list; ⌘9 the last one, as in Safari.
    case selectTab(Int)
    case showAllTabs
    case reader
    case zoomIn, zoomOut, actualSize
    case history
    /// Escape: closes the search field (the field's own key, not listed in the ⌘ overlay).
    case dismiss

    /// Every shortcut, in the order the ⌘ overlay lists them: tabs, the page, then the window.
    public static let all: [KeyShortcut] = [
        .newTab, .newPrivateTab, .closeTab, .closeOtherTabs, .reopenClosedTab, .undoCloseTab, .redoTabChange,
        .nextTab, .previousTab, .showAllTabs,
        .openLocation, .reload, .reloadFromOrigin, .stop, .back, .forward,
        .find, .findNext, .findPrevious,
        .addFavorite, .readLater, .reader,
        .zoomIn, .zoomOut, .actualSize,
        .history,
    ] + (1...9).map { KeyShortcut.selectTab($0) } + [KeyShortcut.dismiss]

    /// The keys: one or more, since Safari takes ⌃Tab and ⌘⇧] alike for the next tab.
    public var keys: [(input: String, modifiers: KeyModifiers)] {
        switch self {
        case .newTab: [("t", .command)]
        case .newPrivateTab: [("n", [.command, .shift])]
        case .closeTab: [("w", .command)]
        case .closeOtherTabs: [("w", [.command, .option])]
        case .reopenClosedTab: [("t", [.command, .shift])]
        case .undoCloseTab: [("z", .command)]
        case .redoTabChange: [("z", [.command, .shift])]
        case .openLocation: [("l", .command)]
        case .reload: [("r", .command)]
        case .reloadFromOrigin: [("r", [.command, .option])]
        case .stop: [(".", .command)]
        case .back: [("[", .command)]
        case .forward: [("]", .command)]
        case .find: [("f", .command)]
        case .findNext: [("g", .command)]
        case .findPrevious: [("g", [.command, .shift])]
        case .addFavorite: [("d", .command)]
        case .readLater: [("d", [.command, .shift])]
        case .nextTab: [("\t", .control), ("]", [.command, .shift])]
        case .previousTab: [("\t", [.control, .shift]), ("[", [.command, .shift])]
        case .selectTab(let number): [("\(number)", .command)]
        case .showAllTabs: [("\\", [.command, .shift])]
        case .reader: [("r", [.command, .shift])]
        case .zoomIn: [("+", .command), ("=", .command)]
        case .zoomOut: [("-", .command)]
        case .actualSize: [("0", .command)]
        case .history: [("y", .command)]
        case .dismiss: [(KeyShortcut.escapeInput, [])]
        }
    }

    /// UIKit's `UIKeyCommand.inputEscape`, spelled here so BrowserCore needs no UIKit.
    public static let escapeInput = "UIKeyInputEscape"

    /// The name in the ⌘ overlay: the same words as the menu item it stands for.
    public var title: String {
        switch self {
        case .newTab: String(localized: "New Tab")
        case .newPrivateTab: String(localized: "New Private Tab")
        case .closeTab: String(localized: "Close Tab")
        case .closeOtherTabs: String(localized: "Close Other Tabs")
        case .reopenClosedTab: String(localized: "Reopen Closed Tab")
        case .undoCloseTab: String(localized: "Undo Close Tab")
        case .redoTabChange: String(localized: "Redo")
        case .openLocation: String(localized: "Open Location")
        case .reload: String(localized: "Reload Page")
        case .reloadFromOrigin: String(localized: "Reload Without Cache")
        case .stop: String(localized: "Stop Loading")
        case .back: String(localized: "Back")
        case .forward: String(localized: "Forward")
        case .find: String(localized: "Find on Page")
        case .findNext: String(localized: "Find Next")
        case .findPrevious: String(localized: "Find Previous")
        case .addFavorite: String(localized: "Add to Favorites")
        case .readLater: String(localized: "Read Later")
        case .nextTab: String(localized: "Next Tab")
        case .previousTab: String(localized: "Previous Tab")
        case .selectTab(let number): number == 9 ? String(localized: "Last Tab") : String(localized: "Tab \(number)")
        case .showAllTabs: String(localized: "Show All Tabs")
        case .reader: String(localized: "Reader")
        case .zoomIn: String(localized: "Zoom In")
        case .zoomOut: String(localized: "Zoom Out")
        case .actualSize: String(localized: "Actual Size")
        case .history: String(localized: "History")
        case .dismiss: String(localized: "Close")
        }
    }

    /// The name where the key acts on what is on screen: over the tab switcher ⌘F searches its
    /// tabs, so the ⌘ overlay and the menu bar say "Search Tabs" there (docs/decisions.md, "Find
    /// an open tab"); everywhere else `title`.
    public func title(overSwitcher: Bool) -> String {
        overSwitcher && self == .find ? String(localized: "Search Tabs") : title
    }

    /// The key that names it, for `UIKeyCommand.propertyList`. Written out, not `"\(self)"`:
    /// describing an enum reflects on it, and the app's menu builds every command at launch
    /// (docs/decisions.md, "Launch: the first-frame trims").
    public var identifier: String {
        switch self {
        case .selectTab(let number): "selectTab\(number)"
        case .newTab: "newTab"
        case .newPrivateTab: "newPrivateTab"
        case .closeTab: "closeTab"
        case .closeOtherTabs: "closeOtherTabs"
        case .reopenClosedTab: "reopenClosedTab"
        case .undoCloseTab: "undoCloseTab"
        case .redoTabChange: "redoTabChange"
        case .openLocation: "openLocation"
        case .reload: "reload"
        case .stop: "stop"
        case .reloadFromOrigin: "reloadFromOrigin"
        case .back: "back"
        case .forward: "forward"
        case .find: "find"
        case .findNext: "findNext"
        case .findPrevious: "findPrevious"
        case .addFavorite: "addFavorite"
        case .readLater: "readLater"
        case .nextTab: "nextTab"
        case .previousTab: "previousTab"
        case .showAllTabs: "showAllTabs"
        case .reader: "reader"
        case .zoomIn: "zoomIn"
        case .zoomOut: "zoomOut"
        case .actualSize: "actualSize"
        case .history: "history"
        case .dismiss: "dismiss"
        }
    }

    public init?(identifier: String) {
        guard let match = Self.all.first(where: { $0.identifier == identifier }) else { return nil }
        self = match
    }

    /// Shown in the ⌘ overlay. The other keys of a shortcut (⌘⇧], ⌘=) and Escape work without a
    /// line of their own, so the overlay stays one line per action; so does ⇧⌘Z.
    public var isListed: Bool { self != .dismiss && self != .redoTabChange }
}

extension ControlRules {
    /// Whether `shortcut` acts now: the predicate of the control it stands for. A key that has
    /// nothing to do plays the "nothing there" bump in the shell, as a gesture does.
    ///
    /// - Parameter tabsInList: the tabs ⌘1 to ⌘9 pick from (the list on screen).
    public func allows(_ shortcut: KeyShortcut, tabsInList: Int = 0) -> Bool {
        // The search field takes its own keys (⌘L selects, Escape closes); the tab keys still work
        // over it, as in Safari.
        switch shortcut {
        case .newTab: return true
        case .newPrivateTab: return true
        case .closeTab: return menuCloseTab
        case .closeOtherTabs: return menuCloseOtherTabs
        case .reopenClosedTab: return menuReopenClosedTab
        // The field undoes its own typing; the shell adds whether there is something to undo or redo.
        case .undoCloseTab, .redoTabChange: return !state.isEditing && !state.isPrivate
        case .openLocation: return true
        case .reload: return !state.isEditing && reload == .reload
        case .reloadFromOrigin: return reloadFromOrigin
        case .stop: return !state.isEditing && reload == .stop
        case .back: return !state.isEditing && back.isEnabled
        case .forward: return !state.isEditing && forward.isEnabled
        case .find: return !state.isEditing && findOnPage
        case .findNext, .findPrevious: return state.isFindOpen
        case .addFavorite, .readLater: return !state.isEditing && favorite
        case .nextTab: return state.hasNext || state.isSwitchingTabs
        case .previousTab: return state.hasPrevious || state.isSwitchingTabs
        case .selectTab(let number): return number == 9 ? tabsInList > 0 : number <= tabsInList
        // Over the open field too, as in Safari: the field closes into the switcher (a New Tab
        // whose field is up has its card like any tab).
        case .showAllTabs: return menuShowAllTabs
        case .reader: return !state.isEditing && reader != .hidden
        case .zoomIn, .zoomOut, .actualSize: return !state.isEditing && zoom
        case .history: return !state.isEditing
        // Escape closes the field, or cancels Hide Distracting Items.
        case .dismiss: return state.isEditing || state.isHidingItems
        }
    }
}
