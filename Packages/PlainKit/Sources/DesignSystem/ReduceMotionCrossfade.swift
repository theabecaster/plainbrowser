#if canImport(UIKit)
import SwiftUI
import UIKit

extension View {
    /// Reduce Motion's form of a SwiftUI change that moves things (docs/ui-motion.md §4.4): when
    /// `value` changes under Reduce Motion, the hosting view crossfades from how it was to how it
    /// is over `Motion.crossfadeDuration`, and nothing slides. Pair it with no animation under
    /// Reduce Motion (`.animation(reduceMotion ? nil : Motion.reflow, value:)`), so rows take
    /// their places at once inside the fade. Without Reduce Motion it does nothing.
    public func crossfadesUnderReduceMotion(_ value: some Hashable) -> some View {
        background(ReduceMotionCrossfade(structure: value.hashValue))
    }
}

/// Adds the fade in the same update that applies the change, so the old and new pictures are the
/// two ends of one transition (Site Comments' sheet first did this, `SiteCommentsCrossfade`).
private struct ReduceMotionCrossfade: UIViewRepresentable {
    let structure: Int

    final class Coordinator {
        var structure: Int?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        defer { context.coordinator.structure = structure }
        guard let before = context.coordinator.structure, before != structure, Motion.prefersCrossfade else { return }
        // The screen's own view: the hosting view this marker sits in.
        var host: UIView = view
        while let parent = host.superview, !(parent is UIWindow) {
            host = parent
            if String(describing: type(of: host)).contains("HostingView") { break }
        }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Motion.crossfadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        host.layer.add(fade, forKey: "plain.reduceMotionCrossfade")
    }
}
#endif
