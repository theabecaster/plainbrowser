import Foundation

extension FixedChoices {
    /// Consecutive boots with a deterministic parse failure (`LedgerParseError.damaged`) on
    /// Messages' `pending-deletes.json` or `forget-joined-key` before automatic recovery runs,
    /// which keeps a copy. A damaged entry never heals on its own; three launches rule out a
    /// one-off torn read.
    public static let damagedLedgerRecoveryAttempts = 3
}
