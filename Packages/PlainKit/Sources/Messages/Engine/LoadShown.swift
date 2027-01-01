import BrowserCore
import Foundation
import MessagesCore

/// How much of one item on its way here was last told, and when.
struct LoadShown: Sendable {
    let message: String
    let index: Int
    private var fraction = -1.0
    private var at: ContinuousClock.Instant?

    init(message: String, index: Int) {
        self.message = message
        self.index = index
    }

    /// Only forward: ticks can come out of order, and a try may start its bytes again.
    mutating func tells(_ fraction: Double, at now: ContinuousClock.Instant) -> Bool {
        guard fraction > self.fraction else { return false }
        guard fraction - self.fraction >= FixedChoices.messagesLoadStep || at.map({ now - $0 >= FixedChoices.messagesLoadReportEvery }) ?? true else { return false }
        (self.fraction, at) = (fraction, now)
        return true
    }
}

/// A large video of an open chat, waiting for a try of its own (`AccountSession.openChatWaits`).
struct OpenChatWait: Equatable, Sendable {
    let conversation: ID16
    let serverID: String
}
