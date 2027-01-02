#if canImport(UIKit)
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
import Foundation
@testable import ShellUI
import Testing
import UIKit
@testable import WebEngine

/// A private tab's download is listed only while the private tabs are not locked
/// (docs/state-rules.md, "Downloads").
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2)))
struct PrivateDownloadsTests {
    @Test func aLockedListHasNoPrivateRowAndClearLeavesIt() async throws {
        try await Self.withServer { server, browser, regular, hidden in
            server.release()
            let list = browser.session.pool.downloads
            let open = try await Self.download(server.url("/open-notes"), from: regular, in: browser)
            let secret = try await Self.download(server.url("/secret-notes"), from: hidden, in: browser)
            #expect(list.downloads.map(\.id) == [open.id, secret.id], "both while private is open")

            try await Self.lock(browser)
            #expect(list.downloads.map(\.id) == [open.id])
            #expect(!browser.downloadsMenuItems().isEmpty)
            list.clearList()
            #expect(list.downloads.isEmpty && browser.downloadsMenuItems().isEmpty && !browser.currentRules().downloads)

            #expect(await browser.privateLock.unlock() == .unlocked)
            #expect(list.downloads.map(\.id) == [secret.id], "Clear left what it did not show")
            #expect(!browser.downloadsMenuItems().isEmpty)
            #expect(secret.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        }
    }

    @Test func aRunningPrivateDownloadGoesOnUnseen() async throws {
        try await Self.withServer { server, browser, _, hidden in
            let list = browser.session.pool.downloads
            browser.session.pool.startDownload(server.url("/secret-film"), from: hidden)
            try await ModeFillTests.wait { list.downloads.count == 1 }
            let running = try #require(list.downloads.first)
            Self.made.append(running)
            #expect((browser.downloadsMenuItems().first as? UIAction)?.subtitle?.contains("1") == true)

            try await Self.lock(browser)
            #expect(browser.downloadsMenuItems().isEmpty && list.downloads.isEmpty)
            #expect(running.isInProgress)
            server.release()
            try await ModeFillTests.wait { !running.isInProgress }
            await ModeFillTests.settle(browser)
            #expect(running.fileURL != nil)
            #expect(browser.tabsUI.toast.message == nil, "no notice names it over a regular page")

            #expect(await browser.privateLock.unlock() == .unlocked)
            #expect(list.downloads.map(\.id) == [running.id])
        }
    }

    /// In the turn the lock closes: the system pictures the window right after.
    @Test func aNoticeUpGoesAsTheLockCloses() async throws {
        try await Self.withServer { server, browser, regular, hidden in
            server.release()
            try await Self.lock(browser)
            #expect(await browser.privateLock.unlock() == .unlocked)
            let secret = try await Self.download(server.url("/secret-notes"), from: hidden, in: browser)
            try await ModeFillTests.wait { browser.tabsUI.toast.message?.contains(secret.filename) == true }
            Self.leaveApp()
            try #require(browser.privateLock.isLocked)
            #expect(!browser.tabsUI.toast.isOnScreen)

            // A regular one's stays.
            let open = try await Self.download(server.url("/open-notes"), from: regular, in: browser)
            try await ModeFillTests.wait { browser.tabsUI.toast.message?.contains(open.filename) == true }
            #expect(await browser.privateLock.unlock() == .unlocked)
            Self.leaveApp()
            #expect(browser.tabsUI.toast.message?.contains(open.filename) == true)

            // Nor are a private one's words left where a regular one takes its place.
            #expect(await browser.privateLock.unlock() == .unlocked)
            browser.tabsUI.toast.show(Toast("secret", id: BrowserViewController.privateDownloadToast), animated: false)
            try await ModeFillTests.wait { Self.words(in: browser.tabsUI.toast) == ["secret"] }
            browser.tabsUI.toast.show(Toast("open"))
            try #require(Self.words(in: browser.tabsUI.toast) == ["secret"], "still fading")
            Self.leaveApp()
            #expect(Self.words(in: browser.tabsUI.toast) == ["open"])
        }
    }

    /// In the same turn too. The list's cells stand for the rows; the last one is Show in Files.
    @Test func anOpenSheetLosesItsPrivateRowsAsTheLockCloses() async throws {
        try await Self.withServer { server, browser, regular, hidden in
            server.release()
            try await Self.lock(browser)
            #expect(await browser.privateLock.unlock() == .unlocked)
            _ = try await Self.download(server.url("/open-notes"), from: regular, in: browser)
            _ = try await Self.download(server.url("/secret-notes"), from: hidden, in: browser)
            let root = Root(), window = try #require(browser.view.window)
            window.rootViewController = root
            root.setViewControllers([browser], animated: false)
            let sheet = browser.sheets.downloads(source: browser.session.pool.downloads) {}
            let sheetWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
            sheetWindow.rootViewController = sheet
            sheetWindow.isHidden = false
            defer {
                root.sheet = nil
                sheetWindow.isHidden = true
                sheetWindow.rootViewController = nil
            }
            root.sheet = sheet
            try await ModeFillTests.wait { Self.rows(in: sheet.view) == 3 }

            Self.leaveApp()
            try #require(browser.privateLock.isLocked)
            #expect(Self.rows(in: sheet.view) == 2)

            #expect(await browser.privateLock.unlock() == .unlocked)
            try await ModeFillTests.wait { Self.rows(in: sheet.view) == 3 }
        }
    }

    /// A file's system sheet from a private tab over a regular page, in the same turn; one from a regular tab stays.
    @Test(arguments: [true, false])
    func aFilesSheetGoesAsTheLockCloses(isPass: Bool) async throws {
        try await Self.withServer { server, browser, regular, hidden in
            server.release()
            let open = try await Self.download(server.url("/open-notes"), from: regular, in: browser)
            let secret = try await Self.download(server.url("/secret-notes"), from: hidden, in: browser)
            let root = Root(), window = try #require(browser.view.window)
            window.rootViewController = root
            root.setViewControllers([browser], animated: false)
            defer { root.sheet = nil }
            try await Self.lock(browser)
            #expect(await browser.privateLock.unlock() == .unlocked)
            for item in [open, secret] {
                root.sheet = nil
                var ends = 0
                // `Root` holds the sheet, so UIKit says it shows none.
                _ = if isPass {
                    browser.download(item, addToWallet: WalletPasses(standInCount: 1)) { ends += 1 }
                } else {
                    browser.download(item, show: .arModel(try #require(item.fileURL))) { ends += 1 }
                }
                let sheet = try #require(root.sheet)
                Self.leaveApp()
                try #require(browser.privateLock.isLocked)
                #expect(root.sheet === (item.isPrivate ? nil : sheet))
                try await ModeFillTests.wait { ends == (item.isPrivate ? 1 : 0) }
                await ModeFillTests.settle(browser)
                #expect(ends == (item.isPrivate ? 1 : 0), "its tab and its file are seen to once")
                #expect(await browser.privateLock.unlock() == .unlocked)
            }
        }
    }

    /// The locked screen covers it there. Leave Private closes it.
    @Test(arguments: [true, false])
    func aFilesSheetOverAPrivatePageStaysThroughTheLock(isPass: Bool) async throws {
        try await Self.withServer { server, browser, _, hidden in
            server.release()
            let secret = try await Self.download(server.url("/secret-notes"), from: hidden, in: browser)
            browser.show(hidden)
            await ModeFillTests.rest(browser)
            try #require(browser.showsPrivateContent)
            let root = Root(), window = try #require(browser.view.window)
            window.rootViewController = root
            root.setViewControllers([browser], animated: false)
            defer { root.sheet = nil }
            try await ModeFillTests.wait {
                root.view.layoutIfNeeded()
                return browser.view.window != nil
            }
            var ends = 0
            _ = if isPass {
                browser.download(secret, addToWallet: WalletPasses(standInCount: 1)) { ends += 1 }
            } else {
                browser.download(secret, show: .arModel(try #require(secret.fileURL))) { ends += 1 }
            }
            let sheet = try #require(root.sheet)
            Self.leaveApp()
            try #require(browser.privateLock.isLocked)
            #expect(browser.isPrivateLocked && window.alpha == 0, "covered in the lock's own turn")
            await ModeFillTests.settle(browser)
            #expect(root.sheet === sheet && ends == 0)
            // The locked screen may be asking by itself: a second ask is refused then.
            _ = await browser.privateLock.unlock()
            try await ModeFillTests.wait { !browser.privateLock.isLocked }
            await ModeFillTests.settle(browser)
            #expect(root.sheet === sheet && ends == 0, "as it was after the unlock")

            Self.leaveApp()
            try #require(browser.privateLock.isLocked)
            browser.leavePrivateFromLock()
            #expect(root.sheet == nil)
            try await ModeFillTests.wait { ends > 0 }
            await ModeFillTests.settle(browser)
            #expect(ends == 1 && !browser.showsPrivateContent)
        }
    }

    /// The locked screen does not cover a system sheet's keyboard, put away for the moment or not.
    @Test(arguments: [true, false])
    func aFilesSheetWithItsKeyboardUpGoesAsTheLockCloses(isPutAwayFirst: Bool) async throws {
        try await Self.withServer { server, browser, _, hidden in
            server.release()
            let secret = try await Self.download(server.url("/secret-notes"), from: hidden, in: browser)
            browser.show(hidden)
            await ModeFillTests.rest(browser)
            let root = Root(), window = try #require(browser.view.window)
            window.rootViewController = root
            root.setViewControllers([browser], animated: false)
            defer { root.sheet = nil }
            try await ModeFillTests.wait {
                root.view.layoutIfNeeded()
                return browser.view.window != nil
            }
            var ends = 0
            _ = browser.download(secret, show: .arModel(try #require(secret.fileURL))) { ends += 1 }
            try #require(root.sheet != nil)
            NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
            defer { NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil) }
            if isPutAwayFirst {
                browser.privateSceneWillResignActive()
                NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
            }
            Self.leaveApp()
            try #require(browser.privateLock.isLocked && browser.showsPrivateContent)
            #expect(root.sheet == nil)
            try await ModeFillTests.wait { ends == 1 }
            browser.privateSceneDidBecomeActive()
        }
    }

    /// Not when the sheet that was up has closed either, unlocked by then.
    @Test func aFileThatEndsWhileLockedIsNotNamedLater() async throws {
        try await Self.withServer { server, browser, _, hidden in
            let list = browser.session.pool.downloads
            browser.session.pool.startDownload(server.url("/secret-film"), from: hidden)
            try await ModeFillTests.wait { list.downloads.count == 1 }
            let running = try #require(list.downloads.first)
            Self.made.append(running)
            try await Self.lock(browser)
            let root = Root(), window = try #require(browser.view.window)
            window.rootViewController = root
            root.setViewControllers([browser], animated: false)
            root.sheet = UIViewController()
            defer { root.sheet = nil }
            try #require(browser.presentedViewController != nil)
            server.release()
            try await ModeFillTests.wait { !running.isInProgress }
            await ModeFillTests.settle(browser)
            #expect(await browser.privateLock.unlock() == .unlocked)
            root.sheet = nil
            browser.showPendingToast()
            #expect(browser.tabsUI.toast.message == nil)
            #expect(list.downloads.map(\.id) == [running.id])

            // The unlock came while the file was moved.
            running.isSavedByLock = true
            browser.downloadDidEnd(running)
            #expect(browser.tabsUI.toast.message == nil)
        }
    }

    // MARK: Helpers

    /// Their files go at the end, listed or not.
    private static var made: [Download] = []

    private static func rows(in view: UIView) -> Int {
        guard let list = view as? UICollectionView else { return view.subviews.reduce(0) { $0 + rows(in: $1) } }
        return list.visibleCells.count { !$0.isHidden && $0.alpha > 0 }
    }

    private static func words(in view: UIView) -> [String] {
        ((view as? UILabel).flatMap { $0.isHidden ? nil : $0.text }.map { [$0] } ?? [])
            + view.subviews.filter { !$0.isHidden && !($0 is UIButton) }.flatMap { words(in: $0) }
    }

    /// The regular page shows, and the private tabs lock behind it.
    private static func lock(_ browser: BrowserViewController) async throws {
        let regular = try #require(browser.session.tabs.mostRecent(private: false))
        browser.show(browser.session.tabs.tab(regular))
        try await ModeFillTests.wait { browser.privateLock.isLocked }
        await ModeFillTests.rest(browser)
    }

    private static func leaveApp() {
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
    }

    private static func download(_ url: URL, from tab: Tab, in browser: BrowserViewController) async throws -> Download {
        let list = browser.session.pool.downloads
        let before = Set(list.downloads.map(\.id))
        browser.session.pool.startDownload(url, from: tab)
        try await ModeFillTests.wait { list.downloads.contains { !before.contains($0.id) && !$0.isInProgress } }
        let item = try #require(list.downloads.first { !before.contains($0.id) })
        made.append(item)
        try #require(item.fileURL != nil && item.isPrivate == tab.isPrivate)
        return item
    }

    private static func withServer(
        _ body: (HeldPageServer, BrowserViewController, _ regular: Tab, _ hidden: Tab) async throws -> Void
    ) async throws {
        let server = try await HeldPageServer()
        defer { server.stop() }
        try await ModeFillTests.withHost(locks: true) { browser, regular, hidden in
            browser.privateLock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock"])
            defer {
                for item in Self.made { if let file = item.fileURL { try? FileManager.default.removeItem(at: file) } }
                Self.made = []
            }
            try await body(server, browser, regular, hidden)
        }
    }

    /// It says a sheet is up: the test host has no window scene to finish a real presentation in.
    private final class Root: UINavigationController {
        var sheet: UIViewController?
        override var presentedViewController: UIViewController? { sheet }
        override func present(_ sheet: UIViewController, animated: Bool, completion: (() -> Void)? = nil) { self.sheet = sheet }
        override func dismiss(animated: Bool, completion: (() -> Void)? = nil) {
            sheet = nil
            completion?()
        }
    }
}
#endif
