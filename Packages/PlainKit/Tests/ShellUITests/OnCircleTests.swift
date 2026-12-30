#if os(iOS)
import BrowserCore
@testable import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// On the bars' Messages button (the search field's buttons: `FieldOptionsTests`).
@MainActor @Suite(.serialized) struct OnCircleTests {
    private func buttons() throws -> [BarButton] {
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 300, height: 44))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let vertical = BarButton.forVerticalBar()
        window.addSubview(bar)
        window.addSubview(vertical)
        window.layoutIfNeeded()
        return [try #require(bar.button(.messages) as? BarButton), vertical]
    }

    @Test func theFilledGlyphHasClearRoomInItsDisc() throws {
        for button in try buttons() {
            button.applyMessagesFace(selected: true, unread: .none)
            let circle = try #require(button.onCircle)
            let disc = circle.discFrame
            #expect(disc.size == CGSize(width: BarButton.messagesDisc, height: BarButton.messagesDisc))
            let shown = circle.convert(disc, to: button)
            #expect(shown.midX == button.bounds.midX && shown.midY == button.bounds.midY)
            #expect(circle.bounds.contains(disc), "inside the target")
            for glyph in circle.glyphSizes {
                #expect(glyph.width > 0 && (disc.width - glyph.width) / 2 >= 7, "\(glyph) in \(disc)")
                #expect((disc.height - glyph.height) / 2 >= 5, "\(glyph) in \(disc)")
            }
        }
    }

    /// The outline is the button's own image in every state; the circle's edge is the outline's.
    @Test func theOutlineStaysAndGivesWayAtTheCirclesEdge() throws {
        guard !Motion.prefersCrossfade else { return }
        for button in try buttons() {
            let outline = button.configuration?.image
            button.applyMessagesFace(selected: false, unread: .none)
            #expect(button.onCircle == nil, "nothing is made before a press or a turn")
            button.applyMessagesFace(selected: true, unread: .none)
            #expect(button.configuration?.image == outline)
            #expect(button.onCircle?.radii == [BarButton.messagesDisc / 2, BarButton.messagesDisc / 2])
            button.applyMessagesFace(selected: false, unread: .none)
            #expect(button.configuration?.image == outline)
            #expect(button.onCircle?.radii == [0, 0])
        }
    }

    @Test func aTurnGoesFromWhereItStoodToWhereItRests() {
        for (start, end) in [(CGFloat(1), CGFloat(0.8)), (0.85, 1), (0, 22), (22, 0)] {
            let values = OnCircle.values(from: start, to: end)
            #expect(values[0] == start && abs(values[60] - end) < 0.05)
            let down = end < start
            #expect(zip(values, values.dropFirst()).allSatisfy { down ? $0 >= $1 : $0 <= $1 }, "no way back in it")
        }
    }

    /// Every part has begun by then.
    @Test func aTurnStartsWithTheLookItLeaves() throws {
        guard !Motion.prefersCrossfade else { return }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        window.isHidden = false
        defer { window.isHidden = true }
        let circle = OnCircle()
        circle.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        circle.onScale = 0.8
        window.addSubview(circle)
        circle.layoutIfNeeded()
        circle.setOn(true, animated: false)
        circle.setOn(false, animated: true)
        let mask = try #require(circle.subviews.last?.layer.mask)
        let keys = try #require(mask.animationKeys())
        #expect(Set(keys) == ["bounds", "cornerRadius", "position"])
        for key in keys {
            let turn = try #require(mask.animation(forKey: key) as? CAKeyframeAnimation, "\(key)")
            #expect(turn.beginTime > 0 && turn.beginTime <= mask.convertTime(CACurrentMediaTime(), from: nil))
        }
        let radii = try #require((mask.animation(forKey: "cornerRadius") as? CAKeyframeAnimation)?.values as? [CGFloat])
        #expect(radii.first == circle.discFrame.width / 2)
        // By the view around it.
        let glyph = try #require(circle.subviews.last?.subviews.first?.layer.animation(forKey: "turnScale") as? CAKeyframeAnimation)
        #expect(glyph.keyPath == "transform")
        let first = try #require(glyph.values?.first as? NSValue).caTransform3DValue
        let last = try #require(glyph.values?.last as? NSValue).caTransform3DValue
        #expect(abs(first.m11 - 1) < 0.0001 && abs(last.m11 * 0.8 - 1) < 0.001)
        // The turn goes on, not anew.
        circle.removeFromSuperview()
        for key in keys { mask.removeAnimation(forKey: key) }
        window.addSubview(circle)
        for key in keys {
            let turn = try #require(mask.animation(forKey: key), "\(key)")
            #expect(turn.beginTime > 0 && turn.beginTime <= mask.convertTime(CACurrentMediaTime(), from: nil))
        }
    }

    @Test func voiceOverHearsItsNameStateAndCount() throws {
        for button in try buttons() {
            let unread = MessagesUnread(3)
            button.applyMessagesFace(selected: false, unread: unread)
            #expect(button.accessibilityLabel == PageButton.messages.title)
            #expect(button.accessibilityIdentifier == "bar.messages")
            #expect(button.accessibilityValue == unread.spoken)
            #expect(!button.accessibilityTraits.contains(.selected))
            button.applyMessagesFace(selected: true, unread: unread)
            #expect(button.accessibilityTraits.contains(.selected))
        }
    }

    /// A quick second tap takes the first one's place. Nothing without a tap, from the pointer, or
    /// after a finger that slid away.
    @Test func onlyATapIsFeltAndOnce() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let circle = OnCircle()
        circle.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        window.addSubview(circle)
        let tap = { (isFelt: Bool, on: Bool) in
            circle.pressed(at: CGPoint(x: 20, y: 20), isFelt: isFelt)
            circle.setOn(on, animated: true)
        }
        tap(true, true)
        #expect(circle.pendingHaptic == .tap)
        tap(true, false)
        #expect(circle.pendingHaptic == .selection, "the turn back, not both")
        circle.setOn(true, animated: true)
        #expect(circle.pendingHaptic == nil, "it turned by itself")
        tap(false, false)
        #expect(circle.pendingHaptic == nil, "the pointer")
        tap(true, false)
        #expect(circle.pendingHaptic == nil, "nothing turned")
        circle.setOn(true, animated: true)
        #expect(circle.pendingHaptic == .tap, "the same state again does not use the press up")
        circle.pressed(at: .zero, isFelt: true)
        circle.pressCancelled()
        circle.setOn(false, animated: true)
        #expect(circle.pendingHaptic == nil, "a finger that slid away")
        circle.pressed(at: .zero, isFelt: true)
        circle.setOn(true, animated: false)
        #expect(circle.pendingHaptic == nil, "nothing seen to turn")
    }

    @Test func theHapticIsWhereTheCirclePassesTheGlyph() {
        let reached = Motion.optionTurn.value(target: Double(OnCircle.side / 2), time: Motion.optionTurnFelt)
        #expect(abs(reached - Double(OnCircle.side / 4)) < 0.1)
        #expect(Motion.optionTurnFelt <= 0.12)
    }

    @Test func theVerticalBarsButtonIsAWholeTarget() throws {
        let vertical = try buttons()[1]
        vertical.applyMessagesFace(selected: true, unread: .none)
        vertical.layoutIfNeeded()
        #expect(vertical.bounds.size == CGSize(width: 38, height: 38), "a system button's size: the capsule keeps its own")
        let reach = (Metrics.tapTarget - 38) / 2
        #expect(vertical.point(inside: CGPoint(x: -reach + 0.5, y: 19), with: nil))
        #expect(vertical.point(inside: CGPoint(x: 19, y: 38 + reach - 0.5), with: nil))
        #expect(!vertical.point(inside: CGPoint(x: 19, y: 38 + reach + 1), with: nil), "not its neighbour's")
        #expect(vertical.onCircle?.discFrame.size == CGSize(width: Metrics.tapTarget, height: Metrics.tapTarget))
    }

    /// Messages' symbol grows as much.
    @Test func theVerticalBarsGlyphGrowsWithTheText() throws {
        let vertical = try buttons()[1]
        vertical.applyMessagesFace(selected: true, unread: .none)
        let before = try #require(vertical.onCircle?.glyphSizes.last)
        vertical.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        vertical.updateTraitsIfNeeded()
        let after = try #require(vertical.onCircle?.glyphSizes.last)
        #expect(after.width > before.width && after.width < Metrics.tapTarget - 8, "\(before) \(after)")
        #expect(vertical.configuration?.preferredSymbolConfigurationForImage == UIImage.SymbolConfiguration(pointSize: 21, weight: .medium, scale: .large))
    }
}
#endif
