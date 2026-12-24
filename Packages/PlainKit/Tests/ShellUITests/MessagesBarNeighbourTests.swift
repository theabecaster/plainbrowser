#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// While the address field is open, the bar's Messages button is one more bar button (owner,
/// 2026-12-22): at every point of the open and close it has its neighbours' alpha, place in the
/// row and layer, and nothing else in the window offers Messages.
@MainActor
@Suite(.serialized, .ownMessages)
struct MessagesBarNeighbourTests {
    @Test(arguments: [
        CGSize(width: 375, height: 667), CGSize(width: 402, height: 874), CGSize(width: 440, height: 956),
    ])
    func messagesMovesAsItsNeighbours(size: CGSize) async throws {
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = MessagesFixtureModel(.standard)
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        defer {
            browser.sheetUI.driver.stop()
            browser.pill.textField.resignFirstResponder()
            window.isHidden = true
            window.rootViewController = nil
        }
        _ = await browser.session.tabs.restoreSession()
        browser.updateButtons()
        browser.view.layoutIfNeeded()
        browser.beginAddressEditing()
        browser.sheetUI.driver.stop()
        browser.view.layoutIfNeeded()

        let messages = browser.buttonBar.button(.messages)
        let neighbour = browser.buttonBar.button(.more)
        #expect(messages.isUserInteractionEnabled, "the bar offers Messages")
        for step in 0...10 {
            browser.applyFocusProgress(CGFloat(step) / 10)
            #expect(Self.alpha(messages) == Self.alpha(neighbour), "alpha at \(step)")
            #expect(Self.frame(messages).midY == Self.frame(neighbour).midY, "height at \(step)")
            #expect(messages.superview === neighbour.superview, "one layer at \(step)")
            #expect(Self.otherMessages(in: window, besides: messages).isEmpty, "a second Messages at \(step)")
        }
        #expect(Self.alpha(messages) == 0, "gone behind the open sheet")
    }

    private static func alpha(_ view: UIView) -> CGFloat {
        sequence(first: view, next: \.superview).reduce(1) { $0 * ($1.isHidden ? 0 : $1.alpha) }
    }

    private static func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: nil) }

    /// Shown views anywhere else in the window that VoiceOver would call Messages.
    private static func otherMessages(in root: UIView, besides bar: UIView) -> [UIView] {
        guard root !== bar, !root.isHidden, root.alpha > 0.01 else { return [] }
        let own = (root is UIControl && root.accessibilityLabel == PageButton.messages.title) ? [root] : []
        return own + root.subviews.flatMap { otherMessages(in: $0, besides: bar) }
    }
}
#endif
