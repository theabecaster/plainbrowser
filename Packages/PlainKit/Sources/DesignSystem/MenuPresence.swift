import Foundation

/// Whether one of Plain's menus is open. UIKit has no public way to ask, so each menu reports its
/// opening and its end. Things that pop up on their own wait while one is open.
@MainActor
public enum MenuPresence {
    /// The menus open now, by a token the menu's owner picks (its configuration).
    private static var open: Set<ObjectIdentifier> = []
    private static var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    public static var isOpen: Bool { !open.isEmpty }

    public static func opened(_ token: AnyObject) {
        open.insert(ObjectIdentifier(token))
    }

    /// A token never opened (an interaction that ended before its menu showed) changes nothing.
    public static func ended(_ token: AnyObject) {
        guard open.remove(ObjectIdentifier(token)) != nil, open.isEmpty else { return }
        let ready = waiters.values
        waiters = [:]
        for waiter in ready { waiter.resume() }
    }

    /// Returns once no menu is open, or when the waiting task is cancelled.
    public static func untilClosed() async {
        guard isOpen, !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor in waiters.removeValue(forKey: id)?.resume() }
        }
    }
}
