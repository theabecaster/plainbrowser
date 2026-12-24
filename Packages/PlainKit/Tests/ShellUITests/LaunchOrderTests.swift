#if os(iOS)
import BrowserCore
import DesignSystem
@testable import FeatureUI
import Messages
@testable import ShellUI
import Storage
import Testing
import UIKit

/// What waits until after the launch's first frame, and that nothing is missing for it
/// (docs/decisions.md, "Launch: what the first frame doesn't need").
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct LaunchOrderTests {
    private static func makeBrowser() throws -> BrowserViewController {
        let database = try AppDatabase.inMemory()
        let session = BrowserSession(
            database: { database }, stores: AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil)), tabStates: nil
        )
        let data = LiveAddressBarData()
        return BrowserViewController(session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {})
    }

    /// The scene comes forward before the window lays the browser out: nothing there may build its
    /// view, which would then be laid out twice.
    @Test func comingForwardLeavesTheViewToTheWindow() throws {
        let browser = try Self.makeBrowser()
        browser.privateSceneWillEnterForeground()
        #expect(!browser.isViewLoaded)
    }

    /// A notice that waits as the scene comes forward still waits after it: with the browser's view
    /// not made yet, and with it in its window. (A test process has no scene, which a card needs.)
    @Test(arguments: [false, true]) func aWaitingNoticeIsKeptWhileComingForward(isLoaded: Bool) throws {
        let browser = try Self.makeBrowser()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        if isLoaded {
            window.rootViewController = browser
            window.isHidden = false
            window.layoutIfNeeded()
        }
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let push = InAppPush(
            identifier: "waits", category: NotificationChoices.category, title: "Ana Reyes", body: "Hello", sounds: true, thread: "one",
            userInfo: [NotificationChoices.conversationKey: "one"], deliveredAt: Date()
        )
        let notice = try #require(InAppNoticeRules.notice(for: push, app: .init(account: "test", previewsOff: false, conversation: "one")))
        _ = browser.inAppNoticeUI.queue.add(notice)
        try #require(browser.inAppNoticeUI.queue.shown != nil)
        let visit = browser.inAppNoticeUI.visit

        browser.privateSceneWillEnterForeground()
        #expect(browser.isViewLoaded == isLoaded)
        browser.privateSceneDidBecomeActive()
        #expect(browser.inAppNoticeUI.queue.shown?.push.identifier == "waits")
        #expect(browser.inAppNoticeUI.visit == visit, "one being made ready is let in too")
    }

    /// An opening that focuses the field shows its options whole on that very frame; the ones it
    /// doesn't show come after it, before a finger can ask for them.
    @Test func theFocusedFieldHasItsOptionsAtOnce() async throws {
        let pill = AddressPill(frame: CGRect(x: 0, y: 0, width: 340, height: 48))
        #expect(FieldOptions.Option.allCases.allSatisfy { pill.fieldOptions.madeButton($0) == nil }, "an opening on a page pays for none")
        pill.setEditing(true)
        pill.setAccessory(.options(mic: .resting, browse: true, armed: false))
        for option in [FieldOptions.Option.mic, .browse] {
            let button = try #require(pill.fieldOptions.madeButton(option))
            #expect(button.alpha == 1 && button.isUserInteractionEnabled && button.glyphSizes.allSatisfy { $0.width > 0 })
            #expect(button.accessibilityLabel?.isEmpty == false && button.accessibilityIdentifier != nil)
            #expect(button.layer.animationKeys() == nil)
        }
        #expect(pill.fieldOptions.madeButton(.copy) == nil && pill.fieldOptions.madeButton(.clear) == nil)

        pill.fieldOptions.makeTheRest()
        try await Self.until("the other options") { FieldOptions.Option.allCases.allSatisfy { pill.fieldOptions.madeButton($0) != nil } }
        #expect(pill.fieldOptions.shown == [.browse, .mic])
        for option in [FieldOptions.Option.copy, .clear] {
            let button = pill.fieldOptions.button(option)
            #expect(button.alpha == 0 && !button.isUserInteractionEnabled)
        }
    }

    /// One first asked for inside an animation stands whole at once: nothing flies in from a corner.
    @Test func anOptionMadeInsideAnAnimationIsWholeAtOnce() {
        let options = FieldOptions()
        options.fieldHeight = 56
        UIView.animate(withDuration: 1) { _ = options.clearText }
        #expect(options.clearText.layer.animationKeys() == nil)
        #expect(options.clearText.subviews.allSatisfy { $0.layer.animationKeys() == nil })
        #expect(options.clearText.fieldHeight == 56)
    }

    private static func until(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), "waited 30 s for \(what)")
    }
}
#endif
