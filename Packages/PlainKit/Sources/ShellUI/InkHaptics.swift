#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import UIKit

/// Private's ink, felt (docs/ui-reference.md, "Haptics"): a soft tap, then a lighter one; out, the lighter one first. The two ways
/// differ by order, not by strength.
@MainActor
final class InkHaptics {
    let player = HapticFigurePlayer()

    /// Nil where nothing is ahead.
    static func figure(for ink: InkFillView) -> HapticFigure? {
        let foot = ink.foot.map { HapticFigure.Tap(time: $0 - ink.start, style: .soft, intensity: FixedChoices.inkHapticPour) }
        let top = ink.top.map { HapticFigure.Tap(time: $0 - ink.start, style: .light, intensity: FixedChoices.inkHapticSettle) }
        let taps = (ink.toPrivate ? [foot, top] : [top, foot]).compactMap(\.self)
        return taps.isEmpty ? nil : HapticFigure(ink.toPrivate ? "privateIn" : "privateOut", taps: taps)
    }

    func prepare(in view: UIView?) {
        player.prepare([.soft, .light], in: view)
        InkFillView.warm(now: true)
    }

    func play(with ink: InkFillView, in view: UIView) {
        cancel()
        guard !Haptic.isSuppressed, let figure = Self.figure(for: ink) else { return }
        player.play(figure, in: view, from: ink.start)
    }

    func cancel() { player.cancel() }
}
#endif
