#if os(iOS)
import UIKit

/// A change Plain makes in a field's text by itself, not the person. What counts the person's
/// activity (`PersonActivityWatcher`) skips the edits made inside `run`. Setting `text` needs none:
/// UIKit posts no change for it.
@MainActor public enum OwnTextEdit {
    public private(set) static var isRunning = false

    public static func run(_ body: () -> Void) {
        let outer = isRunning
        isRunning = true
        defer { isRunning = outer }
        body()
    }
}
#endif
