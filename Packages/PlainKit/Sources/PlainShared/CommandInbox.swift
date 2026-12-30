import Foundation

/// Where App Intents hand their command to the app. An intent can run before the scene has built the browser, so
/// commands wait here until the scene sets `handler`, then go to it in order. One per process: the system creates
/// the intents, so they cannot be given a reference.
@MainActor
public final class CommandInbox {
    public static let shared = CommandInbox()

    private var pending: [PlainCommand] = []

    public var handler: ((PlainCommand) -> Void)? {
        didSet { drain() }
    }

    public init() {}

    public func send(_ command: PlainCommand) {
        pending.append(command)
        drain()
    }

    private func drain() {
        guard let handler else { return }
        while !pending.isEmpty {
            handler(pending.removeFirst())
        }
    }
}
