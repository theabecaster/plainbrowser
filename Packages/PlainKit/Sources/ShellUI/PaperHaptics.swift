#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The fold into private and out of it, felt (docs/ui-reference.md, "Haptics", signature motions):
/// two taps on the sheet's own moments (`PaperFold.leaves`, `PaperFold.lands`). In: a soft low one
/// as it starts to turn, a crisp one as the crease lands. Out: the crisp one first, as the crease
/// opens, then a soft one as the sheet lies flat. The two ways differ by order, not by strength.
@MainActor
final class PaperHaptics {
    let player = HapticFigurePlayer()
    /// Bumped by every figure and cancel, so an earlier one's first frame starts nothing.
    private var generation = 0

    /// The figure for `fold` as it plays: its moments, on its own curve. Nil where it goes no
    /// distance a hand could tell (turned back right away).
    static func figure(for fold: PaperFold) -> HapticFigure? {
        guard fold.distance > FixedChoices.paperHapticsMinimumWay else { return nil }
        let soft = (style: HapticFigure.Style.soft, intensity: FixedChoices.paperHapticSoft)
        let crisp = (style: HapticFigure.Style.rigid, intensity: FixedChoices.paperHapticCrisp)
        // Turned back midway it has left already: only its landing is ahead.
        let moments = [(fold.leaves, fold.toPrivate ? soft : crisp), (fold.lands, fold.toPrivate ? crisp : soft)]
        return HapticFigure(fold.toPrivate ? "privateIn" : "privateOut", taps: moments.compactMap { time, feel in
            time.map { HapticFigure.Tap(time: $0, style: feel.style, intensity: feel.intensity) }
        })
    }

    /// A press that may change the mode began, or its menu opened.
    func prepare(in view: UIView?) { player.prepare([.soft, .rigid], in: view) }

    /// Plays the figure with `fold`, from the frame it starts on; whatever was playing is over.
    func play(with fold: PaperFold, in view: UIView) {
        cancel()
        // Decided now: a key command's suppression ends before the motion's first frame.
        guard !Haptic.isSuppressed, let figure = Self.figure(for: fold) else { return }
        let own = generation
        fold.onStart { [weak self, weak view] time in
            guard let self, generation == own else { return }
            let begin = time(0)
            var figure = figure
            figure.taps = figure.taps.map { HapticFigure.Tap(time: time($0.time) - begin, style: $0.style, intensity: $0.intensity) }
            player.play(figure, in: view, from: begin)
        }
    }

    /// The motion was turned back, dropped or is over.
    func cancel() {
        generation += 1
        player.cancel()
    }
}
#endif
