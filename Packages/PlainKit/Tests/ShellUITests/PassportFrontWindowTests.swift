#if canImport(UIKit)
import MessagesCore
@testable import ShellUI
import Testing
import UIKit

/// Never the window that installed the Passport.
@MainActor
@Suite struct PassportFrontWindowTests {
    final class Window: UIViewController {
        var opened: [CommentMentionTarget] = []
    }

    private static let target = CommentMentionTarget(host: "nytimes.com", comment: UUID(), page: nil)

    @Test func theOpenGoesToTheFrontWindowAtTheTap() {
        let installer = Window(), other = Window()
        var front: UIViewController? = UINavigationController(rootViewController: installer)
        let open = BrowserViewController.frontOpener(Window.self, presenter: { front }) { $0.opened.append($1) }
        open(Self.target)
        #expect(installer.opened == [Self.target])
        front = UINavigationController(rootViewController: other)
        open(Self.target)
        #expect(other.opened == [Self.target])
        #expect(installer.opened.count == 1)
    }

    /// A restore that ended without the saved tabs (a failed read) leaves the window ready; one
    /// still running does not.
    @Test func aFailedRestoreStillLetsTheRouteOpen() {
        #expect(BrowserViewController.isReadyForCommentMention(canOpenMessages: true, restoreDone: true))
        #expect(!BrowserViewController.isReadyForCommentMention(canOpenMessages: true, restoreDone: false))
        #expect(!BrowserViewController.isReadyForCommentMention(canOpenMessages: false, restoreDone: true))
    }

    @Test func noFrontWindowOpensNothing() {
        let installer = Window()
        var front: UIViewController? = installer
        let open = BrowserViewController.frontOpener(Window.self, presenter: { front }) { $0.opened.append($1) }
        // The installing window closed, and none is in front.
        front = nil
        open(Self.target)
        #expect(installer.opened.isEmpty)
        // A bare controller is its own window.
        front = installer
        open(Self.target)
        #expect(installer.opened == [Self.target])
    }
}
#endif
