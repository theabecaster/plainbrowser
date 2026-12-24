#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
import SwiftUI
import Testing
import UIKit

/// A command from outside while something covers the browser: it closes, and the command goes when
/// it is gone, once and in order (`BrowserViewController.clearScreen`).
@MainActor
@Suite(.serialized, .ownMessages, .timeLimit(.minutes(5))) struct ClearScreenTests {
    private typealias World = SwitcherNoPaneTests.World

    private func cover(_ style: UIModalPresentationStyle) -> UIViewController {
        let cover = UIHostingController(rootView: NavigationStack { List { Text("Cover") } })
        cover.modalPresentationStyle = style
        return cover
    }

    private func covered(_ style: UIModalPresentationStyle) async throws -> World {
        let world = try await World.make()
        world.browser.present(cover(style), animated: false)
        await world.spin { world.browser.presentedViewController?.isBeingPresented == false }
        try #require(world.browser.presentedViewController != nil)
        return world
    }

    @Test(arguments: [UIModalPresentationStyle.fullScreen, .pageSheet, .overFullScreen])
    func theSwitcherOpensOnceTheCoverIsGone(style: UIModalPresentationStyle) async throws {
        let world = try await covered(style)
        defer { world.end() }
        let browser = world.browser
        if style == .fullScreen { #expect(browser.isOutOfItsWindow, "what UIKit does under a full screen") }
        browser.perform(.showTabs, fromOutside: true, cause: .user)
        await world.spin { browser.isShowingGallery }
        #expect(browser.isShowingGallery && browser.presentedViewController == nil)
        await world.landSwitcher(at: .gallery)
    }

    @Test(arguments: [UIModalPresentationStyle.fullScreen, .pageSheet])
    func whatWaitsGoesOnceAndInOrder(style: UIModalPresentationStyle) async throws {
        let world = try await covered(style)
        defer { world.end() }
        let browser = world.browser
        var done: [String] = []
        browser.clearScreen { done.append(browser.isOutOfItsWindow ? "covered" : "first") }
        browser.clearScreen { done.append("second") }
        await world.spin { done.count == 2 }
        #expect(done == ["first", "second"] && browser.presentedViewController == nil)
        browser.clearScreen { done.append("at once") }
        #expect(done == ["first", "second", "at once"], "nothing covers it: no wait")
    }

    /// New Private Tab, then a page, both while Settings is up: the page opens in the private mode
    /// the first command asked for.
    @Test func aPageAskedForAfterAPrivateTabIsPrivate() async throws {
        let world = try await covered(.pageSheet)
        defer { world.end() }
        let browser = world.browser
        let url = try #require(URL(string: "https://example.com/after"))
        browser.perform(.newPrivateTab, fromOutside: true, cause: .user)
        browser.perform(.open(url, from: .system), fromOutside: true, cause: .user)
        await world.spin { browser.currentTab?.url == url }
        #expect(browser.currentTab?.url == url && browser.currentTab?.isPrivate == true)
    }

    /// A sheet that takes the closing one's place goes too.
    @Test func aCoverThatOpensMeanwhileGoesToo() async throws {
        let world = try await covered(.pageSheet)
        defer { world.end() }
        let browser = world.browser
        var done = false
        browser.dismiss(animated: false) { browser.present(cover(.pageSheet), animated: false) }
        browser.clearScreen { done = true }
        await world.spin { done }
        #expect(done && browser.presentedViewController == nil)
    }
}
#endif
