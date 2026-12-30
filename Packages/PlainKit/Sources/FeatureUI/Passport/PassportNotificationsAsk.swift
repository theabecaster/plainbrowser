#if os(iOS)
import BrowserCore
import Foundation
import Observation
import PerfSignposts
import UIKit

// When Messages asks for notifications: Plain's own Turn On card once, right after a sign-up
// or a sign-in, then iOS's question only on Turn On; a quiet line in a conversation once as
// the second chance; after a no, only the Passport's row. Never before sign-in, never on a
// timer.

/// Pure, so the rules are tested alone.
public nonisolated struct PassportNotificationsRules: Equatable, Sendable {
    /// iOS's answer for this device; nil until it has been read.
    public var status: PassportNotifications.State?
    public var stepAnswers: Int
    public var lineShows: Int

    public init(status: PassportNotifications.State?, stepAnswers: Int = 0, lineShows: Int = 0) {
        self.status = status
        self.stepAnswers = stepAnswers
        self.lineShows = lineShows
    }

    /// Only while iOS has never asked, and only once. A status not read yet offers nothing rather
    /// than guess.
    public var offersStep: Bool {
        status == .notAsked && stepAnswers < FixedChoices.notificationsStepOffers
    }

    /// The second chance, a line in the conversation after a send: only while iOS has never
    /// asked, and once. A no in iOS's prompt ends every offer.
    public var offersLine: Bool {
        status == .notAsked && lineShows < FixedChoices.notificationsLineOffers
    }
}

/// The app's asking: iOS's answer, read at launch and each time Plain becomes active, and
/// this device's counts. Per device, not the account's: a no on the iPhone says nothing about
/// the iPad.
@MainActor
@Observable
public final class PassportNotificationsAsk: PassportNotificationsAsking {
    public static let shared = PassportNotificationsAsk()

    public private(set) var status: PassportNotifications.State?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let read: @MainActor () async -> PassportNotifications.State
    @ObservationIgnored private let ask: @MainActor () async -> Void
    @ObservationIgnored private var activeObserver: (any NSObjectProtocol)?

    static let stepKey = "Passport.notifications.stepAnswers"
    static let lineKey = "Passport.notifications.lineShows"

    /// - Parameters:
    ///   - read: iOS's answer (`PassportNotifications.state`).
    ///   - ask: iOS's question (`PassportNotifications.ask`).
    init(
        defaults: UserDefaults = TestIsolation.defaults,
        read: @escaping @MainActor () async -> PassportNotifications.State = { await PassportNotifications.state() },
        ask: @escaping @MainActor () async -> Void = { _ = await PassportNotifications.ask() }
    ) {
        self.defaults = defaults
        self.read = read
        self.ask = ask
    }

    public var rules: PassportNotificationsRules {
        PassportNotificationsRules(
            status: status, stepAnswers: defaults.integer(forKey: Self.stepKey), lineShows: defaults.integer(forKey: Self.lineKey)
        )
    }

    public var offersStep: Bool { rules.offersStep }
    public var hasStatus: Bool { status != nil }

    /// At launch: reads iOS's answer now and each time Plain becomes active. Once.
    public func start() {
        guard activeObserver == nil else { return }
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in await PassportNotificationsAsk.shared.refresh() }
        }
        Task { await refresh() }
    }

    public func refresh() async {
        status = await read()
    }

    public func turnOn() async {
        count(Self.stepKey)
        Signposts.signposter.emitEvent(Signposts.passportNotifications, "turnOn")
        await ask()
        await refresh()
    }

    public func notNow() {
        count(Self.stepKey)
        Signposts.signposter.emitEvent(Signposts.passportNotifications, "notNow")
    }

    /// A message the person sent has left, with its conversation on screen: true when the
    /// conversation shows the line now. Counts the showing, so it comes once.
    public func takeLine() -> Bool {
        guard rules.offersLine else { return false }
        count(Self.lineKey)
        Signposts.signposter.emitEvent(Signposts.passportNotifications, "line")
        return true
    }

    public func turnOnFromLine() async {
        Signposts.signposter.emitEvent(Signposts.passportNotifications, "lineTurnOn")
        await ask()
        await refresh()
    }

    private func count(_ key: String) {
        defaults.set(defaults.integer(forKey: key) + 1, forKey: key)
    }
}

extension PassportNotifications {
    /// `-PlainSystemAccess notifications=notAsked|denied|on|quiet` (Debug): iOS's answer, with no
    /// system prompt. Nil otherwise.
    static var debugState: State? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainSystemAccess"), index + 1 < arguments.count else { return nil }
        for pair in arguments[index + 1].split(separator: ",") {
            let parts = pair.split(separator: "=")
            guard parts.count == 2, parts[0] == "notifications" else { continue }
            switch parts[1] {
            case "notAsked": return .notAsked
            case "denied": return .off
            case "quiet": return .quiet
            case "on": return .on
            default: return nil
            }
        }
        #endif
        return nil
    }
}
#endif
