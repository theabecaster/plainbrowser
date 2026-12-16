import FeatureUI
import Foundation
import Messages
import PlainShared
import UIKit

/// The chosen app icon, for the countdown card (owner, 2026-12-15: the card's colors match "the
/// users chosen icon style"): written to the App Group at launch and after every change, off the
/// main thread. When the word there changed, every live card draws once more, through the
/// effects runner (no push, no timer, nothing added to the card's state).
@MainActor
enum CountdownCardIconSync {
    private static var observer: (any NSObjectProtocol)?

    static func start(runner: CountdownEffectsRunner?) {
        write(runner: runner)
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: AppIcons.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { write(runner: runner) }
        }
    }

    private static func write(runner: CountdownEffectsRunner?) {
        let icon = CountdownCardIcon(storedValue: AppIcons.current.rawValue)
        Task.detached(priority: .utility) {
            guard CountdownCardIconFile.write(icon) else { return }
            await runner?.redrawLiveCards()
        }
    }
}
