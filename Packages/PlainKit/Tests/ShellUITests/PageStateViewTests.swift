#if canImport(UIKit)
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

@MainActor
@Suite struct PageStateViewTests {
    private func colour(_ view: UIView) -> UIColor? {
        view.backgroundColor?.resolvedColor(with: view.traitCollection)
    }

    /// The page state is one view for every tab: a private tab's stands on Coal with private's
    /// button, and the next regular tab's is as before.
    @Test func aPrivateTabsErrorPageIsBlackPaper() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let state = PageStateView(frame: window.bounds)
        window.addSubview(state)
        window.isHidden = false
        state.show(.init(message: "Message", button: "Button", action: {}))
        state.setPrivate(true)
        // UIKit applies an override on its next update pass.
        state.updateTraitsIfNeeded()
        #expect(state.traitCollection[PrivateLook.self])
        #expect(state.traitCollection.userInterfaceStyle == .dark)
        #expect(colour(state) == Paper.resolved(for: state.traitCollection, private: true))
        #expect(Palette.onAccent.resolvedColor(with: state.traitCollection) != Palette.accent.resolvedColor(with: state.traitCollection))
        let coal = colour(state)
        state.setPrivate(false)
        state.updateTraitsIfNeeded()
        #expect(!state.traitCollection[PrivateLook.self])
        #expect(colour(state) == Paper.resolved(for: state.traitCollection))
        #expect(colour(state) != coal)
    }
}
#endif
