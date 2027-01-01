#if canImport(UIKit)
import UIKit

/// Kept for one sheet only: a sheet dismissed another way leaves nothing behind for the next sheet's close to run.
struct SheetCloseAction {
    private weak var owner: UIViewController?
    private var action: (() -> Void)?

    mutating func set(_ action: (() -> Void)?, for owner: UIViewController) {
        self.owner = owner
        self.action = action
    }

    /// Nil for any other sheet than the one it was set for. Either way nothing is kept after.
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
