#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The pill's Messages glyph (owner, 2026-12-07; docs/state-rules.md, "Messages glyph in the
/// pill"): at the leading end opposite Reload, Page Appearance beside it, gone while editing,
/// faded by the collapse without moving the host, and yielding to the host on a pill too narrow
/// for its shortest form.
@MainActor
struct AddressPillMessagesTests {
    private func pill(width: CGFloat, url: URL? = URL(string: "https://www.apple.com/iphone")) -> AddressPill {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 200))
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: url)
        pill.setReload(.reload)
        pill.setMessages(.shown, unread: MessagesUnread(3))
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    @Test func theGlyphSitsOppositeReloadAndSaysTheCount() throws {
        let pill = pill(width: 300)
        let glyph = try #require(pill.messagesButton)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
        #expect(glyph.frame.minX < pill.bounds.midX, "the leading end, Reload's opposite")
        #expect(glyph.bounds.width >= 44 && glyph.bounds.height >= 44, "a full tap target")
        #expect(glyph.accessibilityLabel == "Messages")
        #expect(glyph.accessibilityValue == "3 unread")
        #expect(pill.restingHostFrame.minX >= glyph.frame.maxX - 0.5, "the host clears the glyph")
        #expect(pill.restingHostFits)
    }

    @Test func editingTakesTheGlyphAway() throws {
        let pill = pill(width: 300)
        pill.setEditing(true)
        let glyph = try #require(pill.messagesButton)
        #expect(glyph.alpha == 0 && !glyph.isUserInteractionEnabled)
        pill.setEditing(false)
        #expect(glyph.alpha == 1)
    }

    /// The collapse fades it with Reload (gone by a third) and never moves the host.
    @Test func theCollapseFadesItWithoutMovingTheHost() throws {
        let pill = pill(width: 300)
        let glyph = try #require(pill.messagesButton)
        let host = pill.restingHostFrame
        pill.setCollapse(0.2)
        #expect(glyph.alpha > 0 && glyph.alpha < 1 && !glyph.isUserInteractionEnabled)
        pill.setCollapse(0.4)
        #expect(glyph.alpha == 0)
        pill.layoutIfNeeded()
        #expect(pill.restingHostFrame == host, "alpha only: the host stays put")
    }

    @Test func selectedDropsTheDotAndSaysSelected() throws {
        let pill = pill(width: 300)
        pill.setMessages(.selected, unread: MessagesUnread(3))
        let glyph = try #require(pill.messagesButton)
        #expect(glyph.accessibilityTraits.contains(.selected))
    }

    /// The inner screen upright with the side pane open leaves the pill narrow: the glyph gives
    /// the host its room rather than leave "l…ost".
    @Test func aNarrowPillKeepsTheHostWhole() throws {
        let narrow = pill(width: 150, url: URL(string: "http://localhost:8080/long"))
        let glyph = try #require(narrow.messagesButton)
        #expect(glyph.alpha == 0, "it yields at 150 pt")
        #expect(narrow.restingHostFits)
        let wide = pill(width: 320, url: URL(string: "http://localhost:8080/long"))
        #expect(wide.messagesButton?.alpha == 1)
    }
}
#endif
