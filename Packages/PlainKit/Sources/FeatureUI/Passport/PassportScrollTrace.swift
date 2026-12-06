#if os(iOS) && DEBUG
import Observation
import SwiftUI

// TEMPORARY diagnostic (ui-polish lane): the sign-in sheet's scroll events, read by a UI test.
@MainActor @Observable final class PassportScrollTrace {
    static let shared = PassportScrollTrace()
    var lines: [String] = []
    private let start = Date()
    func log(_ line: String) {
        let t = String(format: "%.2f", Date().timeIntervalSince(start))
        lines.append("\(t) \(line)")
        if lines.count > 80 { lines.removeFirst(lines.count - 80) }
    }
}

struct PassportScrollTraceView: View {
    var body: some View {
        Color.clear.frame(width: 2, height: 2)
            .accessibilityElement()
            .accessibilityLabel(PassportScrollTrace.shared.lines.joined(separator: " | "))
            .accessibilityIdentifier("passportScrollTrace")
    }
}
#endif
