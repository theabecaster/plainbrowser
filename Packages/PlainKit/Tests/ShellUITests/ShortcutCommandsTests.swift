#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
import Testing
import UIKit

/// The ⌘ overlay's names (the browser's key commands): ⌘F reads Find on Page over a page and
/// Search Tabs over the tab switcher, one listed line each.
@MainActor
@Suite struct ShortcutCommandsTests {
    private func listedFind(_ commands: [UIKeyCommand]) -> [UIKeyCommand] {
        commands.filter { $0.propertyList as? String == KeyShortcut.find.identifier && !$0.attributes.contains(.hidden) }
    }

    @Test func commandFIsFindOnPageOnAPageAndSearchTabsOverTheSwitcher() {
        let page = listedFind(ShortcutCommands.browsing)
        let switcher = listedFind(ShortcutCommands.overSwitcher)
        #expect(page.map(\.discoverabilityTitle) == ["Find on Page"])
        #expect(page.map(\.title) == ["Find on Page"])
        #expect(switcher.map(\.discoverabilityTitle) == ["Search Tabs"])
        #expect(switcher.map(\.title) == ["Search Tabs"])
        // The same keys either way: only the names differ.
        #expect(ShortcutCommands.overSwitcher.count == ShortcutCommands.browsing.count)
    }
}
#endif
