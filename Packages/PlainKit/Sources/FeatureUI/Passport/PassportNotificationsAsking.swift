import Foundation


/// The step's side of the asking, for `PassportFlow`. The app's is `PassportNotificationsAsk`;
/// tests script one.
@MainActor
public protocol PassportNotificationsAsking: AnyObject {
    var offersStep: Bool { get }
    /// iOS's answer has been read at least once (else the flow reads it before deciding).
    var hasStatus: Bool { get }
    /// The flow calls it as it opens, so the card's decision is fresh.
    func refresh() async
    /// iOS's question, then its answer is read. The card counts as answered.
    func turnOn() async
    func notNow()
}

/// Never offers: tests that are not about notifications, and builds with no asking.
@MainActor
final class PassportNotificationsNever: PassportNotificationsAsking {
    var offersStep: Bool { false }
    var hasStatus: Bool { true }
    func refresh() async {}
    func turnOn() async {}
    func notNow() {}
}
