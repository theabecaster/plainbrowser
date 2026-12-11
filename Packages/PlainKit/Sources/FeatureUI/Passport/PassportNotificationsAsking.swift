import Foundation

// The flow's seam for notification asking, on every platform the package builds for (the
// app's `PassportNotificationsAsk` is iOS only; `PassportFlow` is not).

/// The step's side of the asking, for `PassportFlow`. The app's is `PassportNotificationsAsk`;
/// tests script one.
@MainActor
public protocol PassportNotificationsAsking: AnyObject {
    /// The Turn On card should follow the sign-up or sign-in that just finished.
    var offersStep: Bool { get }
    /// iOS's answer has been read at least once (else the flow reads it before deciding).
    var hasStatus: Bool { get }
    /// Reads iOS's answer again (the flow calls it as it opens, so the card's decision is fresh).
    func refresh() async
    /// Turn On on the card: iOS's question, then its answer is read. The card counts as answered.
    func turnOn() async
    /// Not Now on the card: counted as an answer, never asked again on a timer.
    func notNow()
}

/// A step that never offers: tests that are not about notifications, and builds with no asking.
@MainActor
final class PassportNotificationsNever: PassportNotificationsAsking {
    var offersStep: Bool { false }
    var hasStatus: Bool { true }
    func refresh() async {}
    func turnOn() async {}
    func notNow() {}
}
