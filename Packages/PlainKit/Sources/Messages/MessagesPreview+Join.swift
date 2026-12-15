import Foundation
import MessagesCore

/// The preview backend's Use Another Device, chosen by launch arguments (UI tests, captures):
/// `-PlainJoinFixture ready|update|none`, `-PlainJoinAutoAllow` (the scan lands after a moment),
/// `-PlainJoinPendingRow` (another device shows a code), `-PlainJoinRefusal <case>`.
nonisolated enum PreviewJoin {
    static let arguments = ProcessInfo.processInfo.arguments

    static func value(after flag: String) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }

    static var availability: JoinAvailability {
        switch value(after: "-PlainJoinFixture") {
        case "ready": .ready
        case "update": .update
        default: .none
        }
    }

    static var autoAllow: Bool { arguments.contains("-PlainJoinAutoAllow") }
    static let autoAllowAfter: TimeInterval = 2.5
    static var pendingRow: Bool { arguments.contains("-PlainJoinPendingRow") }

    static var refusal: JoinRefusal? {
        switch value(after: "-PlainJoinRefusal") {
        case "otherAccount": .otherAccount
        case "expired": .expired
        case "used": .used
        case "tooManyDevices": .tooManyDevices
        case "notSetUp": .notSetUp
        case "signedOut": .signedOut
        case "offline": .offline
        case "failed": .failed
        default: nil
        }
    }

    static var sampleCode: String { DeviceJoinSample.text }

    static func finish(_ backend: PreviewBackend) {
        Task { await backend.finishPreviewJoin() }
    }
}

/// A join code with fixed bytes: the same picture in every capture and preview.
public nonisolated enum DeviceJoinSample {
    /// A join code's text starts so (protocol §6A); Plain's scanner tells it from a friend's code.
    public static let prefix = DeviceJoin.prefix
    public static let text: String = {
        func bytes(_ r: Range<Int>) -> Data { Data(r.map { UInt8($0) }) }
        return DeviceJoin.Code(
            account: ID16(bytes(0..<16))!, join: ID16(bytes(16..<32))!, secret: Bytes32(bytes(32..<64))!,
            recipient: Bytes32(bytes(64..<96))!, deviceKey: Bytes32(bytes(96..<128))!, kind: .phone
        ).text
    }()
}
