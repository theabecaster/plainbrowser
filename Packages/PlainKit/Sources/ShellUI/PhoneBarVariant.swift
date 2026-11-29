import Foundation

/// Prototypes of a calmer phone bar, for the owner to pick from (docs/research/phone-bar.md).
/// Debug builds only, from the `-PlainBarVariant A|B|C` launch argument; every other build, and a
/// Debug launch without the argument, is `.current` and changes nothing.
///
/// Each variant acts only on the phone's own bottom bar (`ButtonBar` under or beside the pill). The
/// Duo's system vertical bar and the wide screens' top bar keep every button.
enum PhoneBarVariant: String {
    /// Today's bar: the pill, then Back, Forward, Tabs, New Tab and More under it.
    case current
    /// One row: Back (Forward joins it when there is somewhere forward), the pill, then Tabs and
    /// More. New Tab folds into the tabs menu and the page sheet.
    case oneRow = "A"
    /// One row, Safari 26's Compact shape: Back (and Forward), the pill, More. Tabs and New Tab
    /// fold into the page sheet, the swipe up and More's long press.
    case compact = "B"
    /// Two rows as today, but three buttons under the pill: Back, Tabs, More. Forward and New Tab
    /// fold into the page sheet and the tabs menu.
    case threeButtons = "C"

    static let active: PhoneBarVariant = {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainBarVariant"), index + 1 < arguments.count else { return .current }
        return PhoneBarVariant(rawValue: arguments[index + 1].uppercased()) ?? .current
        #else
        return .current
        #endif
    }()

    /// The pill and the buttons in one bottom row in portrait too, as in compact height.
    var isOneRow: Bool { self == .oneRow || self == .compact }

    /// Buttons the phone bar leaves out (they give up their slot: the bar packs what shows).
    func hides(_ kind: PageButton) -> Bool {
        switch (self, kind) {
        case (.current, _): false
        case (_, .newTab): true
        case (.compact, .tabs): true
        case (.threeButtons, .forward): true
        default: false
        }
    }

    /// The bar packs the buttons that show instead of keeping a hidden one's slot.
    var packs: Bool { self != .current }

    /// The page sheet gains New Tab among the tabs' places (the bar no longer has "+").
    var sheetHasNewTab: Bool { self != .current }

    /// The page sheet gains Tabs (the switcher) among the tabs' places (the bar has no Tabs).
    var sheetHasTabs: Bool { self == .compact }

    /// More's long press opens the tabs menu (the bar has no Tabs button to hold).
    var moreHoldsTabsMenu: Bool { self == .compact }
}
