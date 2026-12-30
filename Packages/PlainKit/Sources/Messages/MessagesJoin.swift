import Foundation


/// Why setting up is not moving.
public enum SetupProblem: Hashable, Sendable {
    case offline
    case unreachable
}

/// Whether a scan can bring this phone the account key (`GET /v1/account/joins/status`).
public enum JoinAvailability: Hashable, Sendable {
    /// Another device of the account is signed in and can scan.
    case ready
    /// Another device is signed in, on a build that cannot scan yet.
    case update
    /// No device can scan: the button is not offered.
    case none
}

/// The new device's code screen.
public enum JoinCodeState: Hashable, Sendable {
    case idle
    case starting
    /// `generation` grows with each new code, so the screen crossfades only when the code changes.
    case code(text: String, generation: Int, didFail: Bool)
    /// The answer came: opening it and setting Messages up.
    case bringing
    case offline
    case unreachable
    case tooManyCodes(retryAfter: TimeInterval)
}

/// A code another device of the account shows now (the old device's row).
public struct PendingJoin: Hashable, Sendable, Identifiable {
    public let id: String
    public let isPad: Bool
    public let expiresAt: Date

    public init(id: String, isPad: Bool, expiresAt: Date) {
        self.id = id
        self.isPad = isPad
        self.expiresAt = expiresAt
    }
}

public struct JoinRequest: Hashable, Sendable {
    public let joinID: String
    public let isPad: Bool
    public let text: String

    public init(joinID: String, isPad: Bool, text: String) {
        self.joinID = joinID
        self.isPad = isPad
        self.text = text
    }
}

public enum JoinRefusal: Error, Hashable, Sendable {
    case otherAccount
    case expired
    case used
    case tooManyDevices
    case notSetUp
    case signedOut
    case offline
    case failed
}

public enum JoinOutcome: Hashable, Sendable {
    /// The new device enrolled.
    case done
    /// It did not finish: it failed, and shows a new code.
    case notFinished
    /// The new device closed its code before the key reached it.
    case stopped
    /// No word before the wait ran out (`messagesJoinAllowWait`): the new device may have the key and finish by
    /// itself.
    case unconfirmed
}
