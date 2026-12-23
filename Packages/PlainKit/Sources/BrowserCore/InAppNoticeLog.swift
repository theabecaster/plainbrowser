import Foundation

/// Why an in-app notice shows or does not, one line per decision, for UI tests
/// (`-PlainNoticeLog`, an isolated run of a debug build). Never the words of a message.
public nonisolated enum InAppNoticeLog {
    #if DEBUG
    public static let isOn = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainNoticeLog")
    @MainActor public private(set) static var lines: [String] = []
    @MainActor public static var changed: (() -> Void)?
    #endif

    @MainActor public static func say(_ line: @autoclosure () -> String) {
        #if DEBUG
        guard isOn else { return }
        lines.append(String(format: "%.2f ", ProcessInfo.processInfo.systemUptime) + line())
        changed?()
        #endif
    }
}
