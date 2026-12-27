import Foundation

/// Why an in-app notice shows or does not, one line per decision, for UI tests
/// (`-PlainNoticeLog`, an isolated run of a debug build). Never the words of a message. In a release
/// build `say` is empty and what it would have said is not in the app.
public nonisolated enum InAppNoticeLog {
    #if DEBUG
    public static let isOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainNoticeLog")
    @MainActor public private(set) static var lines: [String] = []
    @MainActor public static var changed: (() -> Void)?

    @MainActor public static func say(_ line: @autoclosure () -> String) {
        guard isOn else { return }
        // `Date`, not the system's uptime: that one needs a reason in the privacy manifest of every
        // target this is linked into.
        lines.append(String(format: "%.2f ", Date().timeIntervalSince1970) + line())
        changed?()
    }
    #else
    @inlinable @inline(__always) @MainActor public static func say(_ line: @autoclosure () -> String) {}
    #endif
}
