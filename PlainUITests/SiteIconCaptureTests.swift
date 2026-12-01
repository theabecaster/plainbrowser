import XCTest

/// Captures of real sites' icons in the tab lists (the strip on the bar, the sidebar, a split's
/// entry, the switcher's cards), for the design review of "Site icons in their own shape"
/// (docs/decisions.md). Needs the network; `PLAIN_CAPTURE=1` only. `PLAIN_ICON_PRIVATE=1` opens the
/// sites in private tabs; the appearance is the simulator's (`simctl ui <sim> appearance dark`).
@MainActor
final class SiteIconCaptureTests: XCTestCase {
    /// Transparent marks (dark, light, colored), full squares and tiny icons.
    private static let sites = [
        "https://www.apple.com", "https://github.com", "https://www.wikipedia.org", "https://x.com",
        "https://www.nytimes.com", "https://www.google.com", "https://news.ycombinator.com",
        "https://vercel.com", "https://www.notion.com", "https://stripe.com", "https://duckduckgo.com",
        "https://medium.com",
    ]

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        let open = ProcessInfo.processInfo.environment["PLAIN_ICON_PRIVATE"] == "1" ? "-PlainOpenPrivate" : "-PlainOpen"
        app.launchArguments += ["-PlainIntroSeen", "YES", open, Self.sites.joined(separator: ",")] + extra
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        app.launch()
        // The sites open one after another; their icons come as each finishes.
        Thread.sleep(forTimeInterval: 40)
        return app
    }

    func testCaptureSiteIcons() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        var app = launch(["-PlainTabLayout", "above"])
        shot("i1-strip")
        // The switcher's cards.
        app.typeKey("\\", modifierFlags: [.command, .shift])
        Thread.sleep(forTimeInterval: 2)
        shot("i2-switcher")
        app.terminate()
        app = launch(["-PlainTabLayout", "left", "-PlainSidebar", "expanded"])
        shot("i3-sidebar")
        app.terminate()
        app = launch(["-PlainTabLayout", "above", "-PlainSplit"])
        shot("i4-split")
        app.terminate()
    }

    private func shot(_ name: String) {
        let screens = XCUIScreen.screens
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
