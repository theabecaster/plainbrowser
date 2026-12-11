#if canImport(UIKit)
import SwiftUI
import UIKit

extension View {
    /// Reduce Motion's form of a SwiftUI change that moves things (docs/ui-motion.md §4.4): when
    /// `value` changes under Reduce Motion, the list it sits in (else the screen) crossfades from how it was to how it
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
        // What fades: the list this marker sits in, when it is in one (a row's marker, so rows
        // arriving and leaving fade with it), else the screen's own hosting view.
        var host: UIView = view
        var hosting: UIView?
        var walker: UIView = view
        while let parent = walker.superview, !(parent is UIWindow) {
            walker = parent
            if parent is UICollectionView || parent is UITableView { hosting = parent; break }
            if hosting == nil, String(describing: type(of: parent)).contains("HostingView") { hosting = parent }
        }
        if let hosting { host = hosting }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Motion.crossfadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        host.layer.add(fade, forKey: "plain.reduceMotionCrossfade")
    }
}
#endif
