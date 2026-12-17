#if canImport(UIKit)
import UIKit

/// A feature sheet's close action, kept for that sheet only (Codex review, ci-green-3): a sheet
/// dismissed another way (a notification's sheet put in its place) leaves nothing behind for the
/// next sheet's close to run.
struct SheetCloseAction {
    private weak var owner: UIViewController?
    private var action: (() -> Void)?

    mutating func set(_ action: (() -> Void)?, for owner: UIViewController) {
        self.owner = owner
        self.action = action
    }

    /// The action, once, when `sheet` is the one it was set for; nil for any other. Either way
    /// nothing is kept after.
    mutating func take(for sheet: UIViewController?) -> (() -> Void)? {
        defer {
            owner = nil
            action = nil
        }
        guard let sheet, sheet === owner else { return nil }
        return action
    }
}
#endif
