#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// Runs `action` once this screen has arrived: after the push (or the sheet's rise) that
    /// brings it in has finished, at once when nothing is moving. For what must not start
    /// mid-transition, as a keyboard rising during a push drops frames (packages-polish).
    func onArrival(perform action: @escaping @MainActor () -> Void) -> some View {
        background(ArrivalProbe(action: action).frame(width: 0, height: 0).accessibilityHidden(true))
    }
}

private struct ArrivalProbe: UIViewRepresentable {
    let action: @MainActor () -> Void

    func makeUIView(context: Context) -> ProbeView { ProbeView(action: action) }
    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        private var action: (@MainActor () -> Void)?

        init(action: @escaping @MainActor () -> Void) {
            self.action = action
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, action != nil else { return }
            // The next turn of the run loop: by then the push that adds this view has begun and
            // its coordinator is there to wait on.
            DispatchQueue.main.async { [weak self] in self?.arrive() }
        }

        private func arrive() {
            guard window != nil, let action else { return }
            var responder: UIResponder? = self
            var moving: UIViewControllerTransitionCoordinator?
            while let next = responder?.next {
                if let controller = next as? UIViewController, let coordinator = controller.transitionCoordinator {
                    moving = coordinator
                    break
                }
                responder = next
            }
            guard let moving else {
                self.action = nil
                action()
                return
            }
            moving.animate(alongsideTransition: nil) { [weak self] context in
                guard let self, !context.isCancelled, self.window != nil, let action = self.action else { return }
                self.action = nil
                action()
            }
        }
    }
}
#endif
