import AVFAudio
import BrowserCore
import Foundation
import os
import PerfSignposts

/// Plain's audio session while it reads aloud: playback (heard with the ringer off and the screen
/// locked, `UIBackgroundModes` audio), spoken audio (the system treats it as a podcast: other
/// spoken audio stops, navigation prompts duck it), not mixed (the user's music pauses, as for
/// any podcast, and is told it may play again at the end). Made on the first Listen. Every call
/// to the session runs here, off the main thread, one at a time.
final class SystemListenSession: ListenAudioSession, @unchecked Sendable {
    private let queue = DispatchQueue(label: "Plain.Listen.session", qos: .userInitiated)
    private let handler = OSAllocatedUnfairLock<(@MainActor @Sendable (ListenAudioEvent) -> Void)?>(initialState: nil)
    private var observers: [any NSObjectProtocol] = []

    init() {
        #if os(iOS)
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ event: @escaping @Sendable (Notification) -> ListenAudioEvent?) {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                guard let event = event(notification) else { return }
                self?.send(event)
            })
        }
        // iOS 27's lifecycle: the system took the session (a call, Siri, an alarm) ...
        observe(AVAudioSession.didBecomeInactiveNotification) { notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            return context?.source == .system ? .interruptionBegan : nil
        }
        // ... and says whether playing again is right.
        observe(AVAudioSession.resumptionRecommendationNotification) { notification in
            let context = notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            return .interruptionEnded(shouldResume: context?.recommendation == .shouldResume)
        }
        observe(AVAudioSession.routeChangeNotification) { notification in
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            // Headphones pulled: a podcast pauses rather than going on out of the speaker.
            return raw.flatMap(AVAudioSession.RouteChangeReason.init) == .oldDeviceUnavailable ? .routeLost : nil
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { _ in .reset }
        #endif
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func setEventHandler(_ handler: @escaping @MainActor @Sendable (ListenAudioEvent) -> Void) {
        self.handler.withLock { $0 = handler }
    }

    private func send(_ event: ListenAudioEvent) {
        DispatchQueue.main.async { [handler] in
            MainActor.assumeIsolated { handler.withLock { $0 }?(event) }
        }
    }

    /// Bumped by `revoke`; read on the session's queue right before each change, so a revoke that
    /// lands while a call waits there wins.
    private let claim = OSAllocatedUnfairLock(initialState: 0)

    func ticket() -> Int { claim.withLock { $0 } }

    func revoke() { claim.withLock { $0 += 1 } }

    func activate(_ ticket: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [claim] in
                guard claim.withLock({ $0 }) == ticket else { return continuation.resume(returning: false) }
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                do {
                    if session.category != .playback || session.mode != .spokenAudio || !session.categoryOptions.isEmpty {
                        try session.setCategory(.playback, mode: .spokenAudio, options: [])
                    }
                    try session.setActive(true)
                    continuation.resume(returning: true)
                } catch {
                    Logger(subsystem: Signposts.subsystem, category: "listen").error("session: \(error.localizedDescription, privacy: .public)")
                    continuation.resume(returning: false)
                }
                #else
                continuation.resume(returning: true)
                #endif
            }
        }
    }

    func deactivate(_ ticket: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [claim] in
                guard claim.withLock({ $0 }) == ticket else { return continuation.resume() }
                #if os(iOS)
                // The user's music may play again.
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                #endif
                continuation.resume()
            }
        }
    }
}
