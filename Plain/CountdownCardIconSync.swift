import FeatureUI
import Foundation
import Messages
import PlainShared
import UIKit

/// The chosen app icon, for the countdown card (owner, 2026-12-15: the card's colors match "the
/// users chosen icon style"): written to the App Group at launch and after every change, off the
/// main thread. When the word there changed, every card Plain started draws once more, through
/// the effects runner; a card the server started takes the new colors at its next push (no push,
/// no timer, nothing added to the card's state, no stamp moved).
@MainActor
enum CountdownCardIconSync {
    private static var observer: (any NSObjectProtocol)?

    static func start(runner: CountdownEffectsRunner?) {
        writes?.finish()
        writes = nil
        write(runner: runner)
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: AppIcons.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { write(runner: runner) }
        }
    }

    /// One writer, in the order the changes came: a later icon never loses to an earlier write.
    private static var writes: AsyncStream<CountdownCardIcon>.Continuation?

    private static func write(runner: CountdownEffectsRunner?) {
        if writes == nil {
            let (stream, continuation) = AsyncStream<CountdownCardIcon>.makeStream()
            writes = continuation
            Task.detached(priority: .utility) {
                for await icon in stream {
                    guard CountdownCardIconFile.write(icon) else { continue }
                    await runner?.redrawLiveCards()
                }
            }
        }
        writes?.yield(CountdownCardIcon(storedValue: AppIcons.current.rawValue))
    }
}
