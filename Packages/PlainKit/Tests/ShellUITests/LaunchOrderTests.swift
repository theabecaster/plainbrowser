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

    /// The browser's first layout makes nothing of the lesson of the push: it waits for a window in front.
    @Test func theFirstLayoutMakesNothingOfTheFramelessTip() throws {
        FramelessTip.loadedRecord = nil
        let browser = try Self.makeBrowser()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = browser
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.awaitFramelessTip()
        #expect(FramelessTip.loadedRecord == nil, "its record is not read either")
        #expect(browser.framelessUI.tip.watch == nil && browser.tabsUI.toast.isFree)
        #expect(browser.duo.top.toastUnderBar == nil && browser.pill.layer.animationKeys()?.isEmpty != false)
        _ = FramelessTip.mayShow
        #expect(FramelessTip.loadedRecord != nil, "asked for here it is read: the check above means something")
    }

    /// Becoming active before the first frame lays nothing out again; that happens right after the
    /// frame, and at once on every later return.
    @Test func becomingActiveAtAStartWaitsForTheFirstFrame() async throws {
        let browser = try Self.makeBrowser()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = browser
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try #require(!browser.isPastFirstFrame)
        // A lane only a whole layout puts right (`StaleLayoutTests`).
        let lane = try #require(browser.duo.layout?.chromeLane)
        browser.duo.laneLeading.constant = lane.lowerBound + 80
        browser.sceneDidBecomeActive()
        #expect(browser.duo.laneLeading.constant == lane.lowerBound + 80, "nothing was laid out again")
        try await Self.until("the first frame") { browser.isPastFirstFrame }
        #expect(browser.duo.laneLeading.constant == lane.lowerBound, "it ran right after the frame")
        browser.duo.laneLeading.constant = lane.lowerBound + 80
        browser.sceneDidBecomeActive()
        #expect(browser.duo.laneLeading.constant == lane.lowerBound, "a return does it at once")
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

    /// One first shown inside an animation stands at its place at once: only its ink arrives,
    /// nothing flies in from a corner.
    @Test func anOptionFirstShownInAnAnimationArrivesInItsPlace() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let options = FieldOptions()
        options.frame = CGRect(x: 20, y: 100, width: 340, height: 56)
        options.fieldHeight = 56
        window.addSubview(options)
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        UIView.animate(withDuration: 1) { options.show([.clear, .mic], animated: true) }
        let shown: [FieldOptions.Option] = [.clear, .mic]
        for (place, option) in shown.enumerated() {
            let button = try #require(options.madeButton(option))
            #expect(button.center == CGPoint(x: 340 - (CGFloat(place) + 0.5) * Metrics.tapTarget, y: 28))
            #expect(Self.moving(button) == [], "\(option)")
            #expect(button.layer.animationKeys()?.contains("opacity") == true, "\(option): its ink arrives")
        }
    }

    /// What moves or changes size in `view`, itself included.
    private static func moving(_ view: UIView) -> [String] {
        let own = (view.layer.animationKeys() ?? []).filter { $0.hasPrefix("position") || $0.hasPrefix("bounds") }
        return own.map { "\(type(of: view)) \($0)" } + view.subviews.flatMap(moving)
    }

    private static func until(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), "waited 30 s for \(what)")
    }
}
#endif
