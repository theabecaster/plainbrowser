#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
import Testing
import UIKit

/// A command from outside while something covers the browser: it closes, and the command goes when
/// it is gone, once and in order (`BrowserViewController.clearScreen`). The package test host never
/// ends a real dismissal, so a root says what is up; real sheets and full screens are in
/// `CommandOverCoverTests`.
@MainActor
@Suite(.serialized, .ownMessages, .timeLimit(.minutes(2))) struct ClearScreenTests {
    private typealias World = SwitcherNoPaneTests.World

    /// `refusals`: how many times the sheet does not close when asked (it is still opening).
    private func covered(refusals: Int) async throws -> (World, CoveredRoot) {
        let world = try await World.make()
        let root = CoveredRoot()
        world.window.rootViewController = nil
        root.setNavigationBarHidden(true, animated: false)
        root.viewControllers = [world.browser]
        world.window.rootViewController = root
        world.window.layoutIfNeeded()
        world.layout()
        await world.spin { !world.browser.isOutOfItsWindow }
        root.sheet = UIViewController()
        root.refusals = refusals
        return (world, root)
    }

    @Test(arguments: [0, 1, 4]) func theSwitcherOpensOnceTheCoverIsGone(refusals: Int) async throws {
        let (world, root) = try await covered(refusals: refusals)
        defer { world.end() }
        world.browser.perform(.showTabs, fromOutside: true, cause: .user)
        if refusals > 0 { #expect(!world.browser.isShowingGallery, "it waits for the sheet") }
        await world.spin { world.browser.isShowingGallery }
        #expect(world.browser.isShowingGallery && root.sheet == nil)
        await world.landSwitcher(at: .gallery)
    }

    @Test func whatWaitsGoesOnceAndInOrder() async throws {
        let (world, _) = try await covered(refusals: 3)
        defer { world.end() }
        let browser = world.browser
        var done: [String] = []
        browser.clearScreen { done.append("first") }
        browser.clearScreen { done.append("second") }
        browser.inOrder { done.append("third") }
        #expect(done.isEmpty)
        await world.spin { done.count == 3 }
        #expect(done == ["first", "second", "third"])
        browser.inOrder { done.append("at once") }
        #expect(done.last == "at once", "nothing covers it: no wait")
    }

    /// New Private Tab, then a page, both while a sheet is up: the page opens in the private mode the
    /// first command asked for, never in the regular one before it.
    @Test func aPageAskedForAfterAPrivateTabIsPrivate() async throws {
        let (world, _) = try await covered(refusals: 3)
        defer { world.end() }
        let browser = world.browser
        let url = try #require(URL(string: "https://example.com/after"))
        browser.perform(.newPrivateTab, fromOutside: true, cause: .user)
        browser.perform(.open(url, from: .system), fromOutside: true, cause: .user)
        #expect(browser.currentTab?.url != url)
        await world.spin { browser.currentTab?.url == url }
        #expect(browser.currentTab?.url == url && browser.currentTab?.isPrivate == true)
    }

    /// Under a full screen the browser's view is out of its window: what waits goes as it is back.
    @Test func itWaitsForTheWindowToo() async throws {
        let (world, root) = try await covered(refusals: 0)
        defer { world.end() }
        let browser = world.browser
        world.window.rootViewController = UIViewController()
        #expect(browser.isOutOfItsWindow)
        var done = 0
        browser.clearScreen { done += 1 }
        // Two of its own beats: none runs it.
        var beats = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { beats = 1 }
        await world.spin { beats == 1 }
        #expect(done == 0 && root.sheet == nil)
        world.window.rootViewController = root
        world.window.layoutIfNeeded()
        await world.spin { done > 0 }
        #expect(done == 1)
    }
}

private final class CoveredRoot: UINavigationController {
    var sheet: UIViewController?
    var refusals = 0
    override var presentedViewController: UIViewController? { sheet }
    override func dismiss(animated: Bool, completion: (() -> Void)? = nil) {
        guard refusals == 0 else { return refusals -= 1 }
        sheet = nil
        completion?()
    }
}
#endif
