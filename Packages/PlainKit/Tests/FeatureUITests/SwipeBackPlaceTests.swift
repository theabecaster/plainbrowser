#if os(iOS)
@testable import FeatureUI
import Testing
import UIKit

/// Where a sheet's full-width pop listens (`SwipeBack.placeContentPop`): the sheet's container in a compact
/// width, the stack's own view in a regular one and with no sheet around it. A package test has no scene, so
/// no real sheet comes up here: a plain view stands in for its container. `SwipeBackTests` and
/// `SwipeBackFoldTests` swipe in real sheets.
@MainActor @Suite struct SwipeBackPlaceTests {
    @Test func theFullWidthPopFollowsTheWidth() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 700))
        let host = UIViewController()
        let navigation = UINavigationController(rootViewController: UIViewController())
        host.addChild(navigation)
        host.view.addSubview(navigation.view)
        navigation.didMove(toParent: host)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        let sheet: UIView = host.view
        func width(_ sizeClass: UIUserInterfaceSizeClass) {
            window.traitOverrides.horizontalSizeClass = sizeClass
            window.updateTraitsIfNeeded()
        }

        SwipeBack.keep(navigation)
        let pop = try #require(navigation.interactiveContentPopGestureRecognizer)
        let keeper = try #require(pop.delegate as? SwipeBack)
        #expect(!keeper.gestureRecognizerShouldBegin(pop), "nothing to go back to on the first page")
        width(.compact)
        keeper.placeContentPop(sheet: sheet)
        #expect(pop.view === sheet, "compact: the sheet's container")

        // Unfolded: the window is wide, and the stack itself can stay compact.
        navigation.traitOverrides.horizontalSizeClass = .compact
        width(.regular)
        keeper.placeContentPop(sheet: sheet)
        #expect(pop.view === navigation.view, "regular: the stack's own view")

        width(.compact)
        keeper.placeContentPop(sheet: sheet)
        #expect(pop.view === sheet, "compact again: the container")
        keeper.placeContentPop(sheet: nil)
        #expect(pop.view === navigation.view, "no sheet: the stack's own view")
    }

    @Test func aTouchBesideTheCardCountsOnlyInTheStrip() {
        let card = CGRect(x: 8, y: 8, width: 450, height: 670)
        #expect(SwipeBack.takesTouch(at: CGPoint(x: 0, y: 300), card: card))
        #expect(SwipeBack.takesTouch(at: CGPoint(x: 465, y: 300), card: card), "the leading edge in a right-to-left language")
        #expect(SwipeBack.takesTouch(at: CGPoint(x: 20, y: 300), card: card))
        #expect(!SwipeBack.takesTouch(at: CGPoint(x: 0, y: 2), card: card), "above the card")
        #expect(!SwipeBack.takesTouch(at: CGPoint(x: 1, y: 300), card: card.offsetBy(dx: 200, dy: 0)), "far from a centered card")
    }
}
#endif
