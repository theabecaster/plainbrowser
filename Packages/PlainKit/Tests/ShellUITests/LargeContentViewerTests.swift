#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The large content viewer on the chrome's glyphs (docs/decisions.md, "Large Content Viewer"):
/// every glyph that keeps its size at the accessibility text sizes says it shows in the viewer,
/// with its name and symbol, under a view that has the viewer's interaction. The viewer itself and
/// the menus beside it are the UI test's (`LargeContentViewerTests` in PlainUITests).
@MainActor
struct LargeContentViewerTests {
    /// The control shows in the viewer, named `title`, with a symbol, and the interaction that
    /// finds it is on it or on one of its ancestors.
    private func expectViewer(_ view: UIView?, _ title: String, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let view else {
            Issue.record("no control for \(title)", sourceLocation: sourceLocation)
            return
        }
        #expect(view.showsLargeContentViewer, "\(title) shows in the viewer", sourceLocation: sourceLocation)
        #expect(view.largeContentTitle == title, sourceLocation: sourceLocation)
        #expect(view.largeContentImage != nil, "\(title) has its symbol", sourceLocation: sourceLocation)
        #expect(view.scalesLargeContentImage, sourceLocation: sourceLocation)
        var ancestor: UIView? = view
        var found = false
        while let current = ancestor, !found {
            found = current.interactions.contains { $0 is UILargeContentViewerInteraction }
            ancestor = current.superview
        }
        #expect(found, "\(title): a viewer interaction on it or above it", sourceLocation: sourceLocation)
    }

    private func find(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for subview in view.subviews {
            if let found = find(identifier, in: subview) { return found }
        }
        return nil
    }

    @Test func everyBarButtonShowsInTheViewer() {
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 300, height: 50))
        for kind in PageButton.allCases {
            expectViewer(bar.button(kind), kind.title)
        }
    }

    /// A button with a hold menu has no viewer interaction on it or above it, so the menu opens at
    /// an ordinary hold; without the menu it has its own viewer again (`BarButton.menu`).
    @Test func aBarButtonWithAMenuHasNoViewer() {
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 300, height: 50))
        let back = bar.button(.back)
        back.menu = UIMenu(children: [UIAction(title: "Page A") { _ in }])
        #expect(!back.showsLargeContentViewer)
        var ancestor: UIView? = back
        while let current = ancestor {
            #expect(!current.interactions.contains { $0 is UILargeContentViewerInteraction }, "no viewer on \(type(of: current))")
            ancestor = current.superview
        }
        expectViewer(bar.button(.messages), PageButton.messages.title)
        back.menu = nil
        expectViewer(back, PageButton.back.title)
        #expect(back.interactions.filter { $0 is UILargeContentViewerInteraction }.count == 1)
    }

    @Test func theSidebarToggleShowsWhatItDoes() {
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 300, height: 50))
        bar.setSidebarToggle(.leading, sidebarShown: false)
        expectViewer(bar.button(.tabs), "Show Sidebar")
        bar.setSidebarToggle(.leading, sidebarShown: true)
        expectViewer(bar.button(.tabs), "Hide Sidebar")
        bar.setSidebarToggle(nil, sidebarShown: false)
        expectViewer(bar.button(.tabs), "Tabs")
    }

    @Test func theViewerShowsTheGlyphsCurrentFace() throws {
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 300, height: 50))
        let messages = try #require(bar.button(.messages))
        bar.setMessages(selected: true, unread: .none)
        #expect(messages.largeContentImage == UIImage(glyph: .messagesShown), "the filled bubbles while Messages shows")
        bar.setMessages(selected: false, unread: .none)
        #expect(messages.largeContentImage == messages.configuration?.image, "the outline bubbles again")
        let pill = pill()
        pill.setReload(.stop)
        let stop = try #require(find("pill.stop", in: pill) as? UIButton)
        #expect(stop.largeContentImage == stop.configuration?.image)
    }

    private func pill() -> AddressPill {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: 360, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: URL(string: "https://www.apple.com/iphone"))
        pill.layoutIfNeeded()
        return pill
    }

    @Test func thePillsGlyphsShowInTheViewer() throws {
        let pill = pill()
        pill.setReload(.reload)
        expectViewer(find("pill.reload", in: pill), "Reload")
        pill.setReload(.stop)
        expectViewer(find("pill.stop", in: pill), "Stop")
        pill.setPageAppearance(.shown(.dark), isOwn: true, menu: nil, animated: false)
        expectViewer(find("pill.pageAppearance", in: pill), "Page Appearance")
        pill.setMessages(.shown, unread: .none)
        expectViewer(pill.messagesButton, "Messages")
        pill.setComments(true)
        expectViewer(pill.commentsButton, "Site Comments")
        pill.setListen(.playing, menu: nil)
        expectViewer(pill.listenButton, "Playing")
        #expect(pill.listenButton?.largeContentImage == UIImage(glyph: .listenPlaying), "the disc while it speaks")
        pill.setListen(.paused, menu: nil)
        expectViewer(pill.listenButton, "Paused")
        #expect(pill.listenButton?.largeContentImage == UIImage(glyph: .listen), "the bare headphones paused")
    }

    @Test func theFieldsGlyphsShowInTheViewer() {
        let pill = pill()
        pill.setEditing(true)
        pill.setAccessory(.copy)
        expectViewer(find("field.copy", in: pill), "Copy Link")
        pill.setAccessory(.options(mic: .resting, browse: true, armed: false))
        pill.layoutIfNeeded()
        expectViewer(find("field.mic", in: pill), "Dictate")
        expectViewer(find("field.browse", in: pill), "Browse for Me")
        pill.setAccessory(.options(mic: .listening, browse: true, armed: false))
        pill.layoutIfNeeded()
        expectViewer(find("field.mic", in: pill), "Stop Dictation")
    }

    @Test func theSidePanesButtonsShowInTheViewer() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 800))
        let pane = SidePaneController(sections: { SidePaneSection.shown(messages: false) })
        window.rootViewController = pane
        window.isHidden = false
        pane.view.layoutIfNeeded()
        expectViewer(find("sidePane.close", in: pane.view), "Hide Side Pane")
        expectViewer(find("sidePane.expand", in: pane.view), "Full Width")
    }
}
#endif
