import Foundation

/// A long history let go of: its last reference goes on a background thread, a moment later (so
/// the caller's own reference, still in use, goes first), and freeing thousands of messages or
/// rows never costs the main thread a frame (chat-send-scroll lane).
public func releaseOffMain<T: Sendable>(_ value: T) {
    Task.detached(priority: .background) {
        try? await Task.sleep(for: FixedChoices.messagesRetireDelay)
        withExtendedLifetime(value) {}
    }
}
