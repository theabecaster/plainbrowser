#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import UIKit

/// Private's ink, felt (docs/ui-reference.md, "Haptics", signature motions): two taps on the surface's
/// own moments (`InkFillView.foot`, `InkFillView.top`). In: a soft one as it starts to rise, a lighter
/// one as it settles at the top. Out: the lighter one first, then the soft one as the last of it runs
/// out. The two ways differ by order, not by strength.
@MainActor
final class InkHaptics {
    let player = HapticFigurePlayer()

    /// The figure for `ink` as it plays. Nil where nothing is ahead.
    static func figure(for ink: InkFillView) -> HapticFigure? {
        let foot = ink.foot.map { HapticFigure.Tap(time: $0 - ink.start, style: .soft, intensity: FixedChoices.inkHapticPour) }
        let top = ink.top.map { HapticFigure.Tap(time: $0 - ink.start, style: .light, intensity: FixedChoices.inkHapticSettle) }
        let taps = (ink.toPrivate ? [foot, top] : [top, foot]).compactMap(\.self)
        return taps.isEmpty ? nil : HapticFigure(ink.toPrivate ? "privateIn" : "privateOut", taps: taps)
    }

    /// A press that may change the mode began, or its menu opened: the generators and the ink's own part.
    func prepare(in view: UIView?) {
        player.prepare([.soft, .light], in: view)
        InkFillView.warm(now: true)
    }

    /// Plays the figure with `ink`, on the ink's own clock; whatever was playing is over.
    func play(with ink: InkFillView, in view: UIView) {
        cancel()
        guard !Haptic.isSuppressed, let figure = Self.figure(for: ink) else { return }
        player.play(figure, in: view, from: ink.start)
    }

    /// The motion was turned back, dropped or is over.
    func cancel() { player.cancel() }
}
#endif
