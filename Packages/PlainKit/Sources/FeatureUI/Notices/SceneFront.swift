#if os(iOS)
import Observation
import SwiftUI
import UIKit

extension View {
    /// Keeps `front` true while this view's own window scene is `.foregroundActive` and not
    /// covered by another Plain window (`SceneCover`). Read from UIKit's scene notifications: a
    /// presented sheet in a hosting controller does not get a dependable `scenePhase`.
    func readsSceneFront(_ front: Binding<Bool>) -> some View {
        modifier(SceneFrontModifier(front: front))
    }
}

/// Tracks whether the view's own `UIWindowScene` is in front (`.foregroundActive` and uncovered),
/// so on an iPad with two windows — or under a private shield or update intro — only an uncovered
/// window in front acknowledges what it shows.
private struct SceneFrontModifier: ViewModifier {
    @Binding var front: Bool

    func body(content: Content) -> some View {
        content.background(
            Probe(front: $front)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
    }

    private struct Probe: UIViewRepresentable {
        let front: Binding<Bool>

        func makeUIView(context: Context) -> ProbeView {
            let view = ProbeView()
            view.onChange = setter
            return view
        }

        func updateUIView(_ view: ProbeView, context: Context) {
            view.onChange = setter
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: ProbeView, context: Context) -> CGSize? {
            .zero
        }

        static func dismantleUIView(_ view: ProbeView, coordinator: ()) {
            view.tearDown()
        }

        private var setter: (Bool) -> Void {
            let front = front
            return { value in
                if front.wrappedValue != value { front.wrappedValue = value }
            }
        }

        final class ProbeView: UIView {
            var onChange: ((Bool) -> Void)?
            private weak var observedScene: UIWindowScene?
            private var observedSceneID: ObjectIdentifier?
            private var isSceneActive = false
            private var coverWatch = 0
            private var observers: [any NSObjectProtocol] = []
            private var syncTask: Task<Void, Never>?

            override init(frame: CGRect) {
                super.init(frame: frame)
                backgroundColor = .clear
                isOpaque = false
                isUserInteractionEnabled = false
                isAccessibilityElement = false
                accessibilityElementsHidden = true
                isHidden = true
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) { fatalError() }

            isolated deinit {
                syncTask?.cancel()
                coverWatch &+= 1
                for observer in observers { NotificationCenter.default.removeObserver(observer) }
            }

            override func didMoveToWindow() {
                super.didMoveToWindow()
                let scene = window?.windowScene
                if scene !== observedScene {
                    clearObservers()
                    observedScene = scene
                    observedSceneID = scene.map(ObjectIdentifier.init)
                    if let scene {
                        let center = NotificationCenter.default
                        observers.append(center.addObserver(
                            forName: UIScene.didActivateNotification, object: scene, queue: .main
                        ) { [weak self] _ in
                            MainActor.assumeIsolated { self?.sceneActiveChanged(true) }
                        })
                        observers.append(center.addObserver(
                            forName: UIScene.willDeactivateNotification, object: scene, queue: .main
                        ) { [weak self] _ in
                            MainActor.assumeIsolated { self?.sceneActiveChanged(false) }
                        })
                    }
                    coverWatch &+= 1
                    watchCover(coverWatch)
                }
                isSceneActive = scene?.activationState == .foregroundActive
                // After the pass that moved it: never a state change in the middle of a view update.
                syncTask?.cancel()
                syncTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.deliver(self.effectiveFront)
                }
            }

            func tearDown() {
                syncTask?.cancel()
                syncTask = nil
                onChange = nil
                clearObservers()
                observedScene = nil
                observedSceneID = nil
                isSceneActive = false
                coverWatch &+= 1
            }

            private var effectiveFront: Bool {
                SceneCover.shared.isFront(active: isSceneActive, scene: observedSceneID)
            }

            private func sceneActiveChanged(_ active: Bool) {
                isSceneActive = active
                deliver(effectiveFront)
            }

            private func watchCover(_ watch: Int) {
                guard coverWatch == watch, let sceneID = observedSceneID else { return }
                withObservationTracking {
                    _ = SceneCover.shared.isCovered(sceneID)
                } onChange: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.coverWatch == watch else { return }
                        self.deliver(self.effectiveFront)
                        self.watchCover(watch)
                    }
                }
            }

            private func deliver(_ front: Bool) {
                syncTask?.cancel()
                syncTask = nil
                onChange?(front)
            }

            private func clearObservers() {
                for observer in observers { NotificationCenter.default.removeObserver(observer) }
                observers.removeAll()
            }
        }
    }
}
#endif
