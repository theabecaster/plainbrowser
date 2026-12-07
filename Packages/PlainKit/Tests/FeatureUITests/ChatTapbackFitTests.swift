#if os(iOS)
import DesignSystem
@testable import FeatureUI
import Testing
import UIKit

/// The tapback's row shows whole inside its container: on the Duo's side pane the heart was cut
/// at the pane's edge (design review, 2026-12-07).
@MainActor
struct ChatTapbackFitTests {
    private let emojis = ["❤️", "👍", "👎", "😂", "‼️", "❓"]

    private func shown(containerWidth: CGFloat, own: Bool) -> (card: CGRect, container: CGRect) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: containerWidth, height: 600))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        let bubble = UIView(frame: CGRect(x: own ? containerWidth - 160 : 16, y: 300, width: 140, height: 40))
        container.addSubview(bubble)
        let tapback = ChatTapbackView(emojis: emojis, selected: nil)
        tapback.show(over: bubble, in: container, own: own)
        tapback.layoutIfNeeded()
        let card = tapback.card.convert(tapback.card.bounds, to: container)
        return (card, container.bounds)
    }

    @Test(arguments: [CGFloat(260), 290, 320, 402])
    func theRowFitsTheContainer(width: CGFloat) {
        for own in [true, false] {
            let (card, container) = shown(containerWidth: width, own: own)
            #expect(card.minX >= container.minX - 0.5 && card.maxX <= container.maxX + 0.5, "\(width) own \(own): \(card)")
        }
    }

    /// A side pane as narrow as the Duo's keeps every reaction a full 44 pt target.
    @Test func aSidePaneKeepsFullTapTargets() {
        let (card, _) = shown(containerWidth: 290, own: false)
        #expect(card.width >= 6 * Metrics.tapTarget, "\(card.width)")
    }

    @Test func aPhoneKeepsFullTapTargets() {
        let (card, _) = shown(containerWidth: 402, own: true)
        #expect(card.width >= 6 * Metrics.tapTarget, "44 pt each on a phone")
    }
}
#endif
