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
    /// the host its room rather than leave "l…ost". 116 pt: the room 150 pt had beside Reload,
    /// which gives its room first on a pill that narrow (the name does not fit beside it).
    @Test func aNarrowPillKeepsTheHostWhole() throws {
        let narrow = pill(width: 116, url: URL(string: "http://localhost:8080/long"))
        let glyph = try #require(narrow.messagesButton)
        #expect(glyph.alpha == 0, "it yields at 116 pt")
        #expect(narrow.restingHostFits)
        let wide = pill(width: 320, url: URL(string: "http://localhost:8080/long"))
        #expect(wide.messagesButton?.alpha == 1)
    }

    // MARK: Site Comments beside it (owner, 2026-12-07, build 2612070846)

    /// Windows kept for the suite's run, so the pill is in one and its changes take the animated
    /// path (the model values the assertions read are set at once on that path too).
    private static var windows: [UIWindow] = []
    /// "wikipedia.org" in the pill's font.
    private static var siteWidth: CGFloat {
        ceil(("wikipedia.org" as NSString).size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: .body)]).width)
    }

    private func commentsPill(width: CGFloat, unread: Bool, url: URL? = URL(string: "https://www.apple.com/iphone")) -> AddressPill {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 200))
        Self.windows.append(window)
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: url)
        pill.setReload(.reload)
        pill.setComments(true)
        pill.setMessages(unread ? .shown : .hidden, unread: unread ? MessagesUnread(2) : .none)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    @Test func siteCommentsSitsAtTheEndWithNothingUnread() throws {
        let pill = commentsPill(width: 320, unread: false)
        let comments = try #require(pill.commentsButton)
        #expect(comments.alpha == 1 && comments.isUserInteractionEnabled)
        #expect(comments.accessibilityLabel == "Site Comments")
        #expect(comments.bounds.width >= 44 && comments.bounds.height >= 44, "a full tap target")
        #expect(abs(comments.frame.minX - Spacing.xxs) < 0.5, "the capsule's leading end, Reload's opposite")
        #expect(pill.messagesButton == nil, "nothing unread: no Messages glyph is even made")
        #expect(pill.restingHostFrame.minX >= comments.frame.maxX - 0.5, "the host clears it")
    }

    /// Messages takes the end and Site Comments sits beside it toward the host; once read,
    /// Messages leaves and Site Comments goes back to the end.
    @Test func unreadMessagesTakeTheEndAndLeaveOnceRead() throws {
        let pill = commentsPill(width: 360, unread: true)
        let messages = try #require(pill.messagesButton)
        let comments = try #require(pill.commentsButton)
        #expect(messages.alpha == 1 && comments.alpha == 1)
        #expect(abs(messages.frame.minX - Spacing.xxs) < 0.5)
        #expect(abs(comments.frame.minX - messages.frame.maxX) < 0.5, "side by side, Messages first")
        #expect(pill.restingHostFrame.minX >= comments.frame.maxX - 0.5)
        pill.setMessages(.hidden, unread: .none)
        pill.layoutIfNeeded()
        #expect(messages.alpha == 0 && !messages.isUserInteractionEnabled)
        #expect(abs(comments.frame.minX - Spacing.xxs) < 0.5, "back at the end")
    }

    /// Room for one glyph only: Site Comments keeps it (a bubble turning into another bubble in
    /// the same spot read as the site's news); the unread shows on More's dot.
    @Test func aPillWithRoomForOneKeepsSiteComments() throws {
        // Room for the site and one glyph, Reload gone first: 16 pt at the end, 2 + 44 at the start.
        let pill = commentsPill(width: Self.siteWidth + 16 + 46 + 20, unread: true, url: URL(string: "https://en.wikipedia.org/wiki/News"))
        #expect(pill.reloadYields, "Reload gives its room first")
        let messages = try #require(pill.messagesButton)
        let comments = try #require(pill.commentsButton)
        #expect(comments.alpha == 1 && comments.isUserInteractionEnabled)
        #expect(messages.alpha == 0 && !messages.isUserInteractionEnabled, "Messages gives way")
        #expect(abs(comments.frame.minX - Spacing.xxs) < 0.5, "at the end, where it always is")
        #expect(pill.restingHostFrame.minX >= comments.frame.maxX - 0.5, "the host clears the one glyph")
        #expect(pill.restingHostFrame.width >= 80, "room for the host's shortest form (the site alone)")
    }

    /// The top bar's pill beside a side pane: Page Appearance never yields there, so its room
    /// counts when Messages and Site Comments measure theirs.
    @Test func pageAppearanceCountsWhereItNeverYields() throws {
        // Room for the site and two glyphs, not three, Reload gone first.
        let pill = commentsPill(width: Self.siteWidth + 16 + 90 + 20, unread: true, url: URL(string: "https://en.wikipedia.org/wiki/News"))
        pill.setPageAppearance(.shown(.dark), isOwn: false, menu: nil, animated: false)
        pill.layoutIfNeeded()
        let comments = try #require(pill.commentsButton)
        #expect(pill.messagesButton?.alpha == 0, "room for Site Comments and Page Appearance only")
        #expect(comments.alpha == 1)
        #expect(pill.restingHostFrame.width >= 80, "room for the host's shortest form (the site alone)")
    }

    @Test func editingTakesSiteCommentsAway() throws {
        let pill = commentsPill(width: 320, unread: false)
        let comments = try #require(pill.commentsButton)
        pill.setEditing(true)
        #expect(comments.alpha == 0 && !comments.isUserInteractionEnabled)
        pill.setEditing(false)
        #expect(comments.alpha == 1)
    }

    @Test func theCollapseFadesSiteCommentsWithoutMovingTheHost() throws {
        let pill = commentsPill(width: 320, unread: true)
        let comments = try #require(pill.commentsButton)
        let host = pill.restingHostFrame
        pill.setCollapse(0.4)
        #expect(comments.alpha == 0)
        pill.layoutIfNeeded()
        #expect(pill.restingHostFrame == host, "alpha only: the host stays put")
        pill.setCollapse(0)
        #expect(comments.alpha == 1 && comments.isUserInteractionEnabled)
    }

    @Test func aShortHostStaysCentredAsMessagesComesAndGoes() throws {
        let pill = commentsPill(width: 360, unread: false, url: URL(string: "https://bbc.com/"))
        let before = pill.restingHostFrame.midX
        pill.setMessages(.shown, unread: MessagesUnread(1))
        pill.layoutIfNeeded()
        #expect(abs(pill.restingHostFrame.midX - before) < 0.5, "the address never jumps")
    }
}
#endif
