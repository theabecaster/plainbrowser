import Foundation

extension FixedChoices {
    /// Consecutive boots with a deterministic parse failure (`LedgerParseError.damaged`) on
    /// Messages' `pending-deletes.json` or `forget-joined-key` before automatic recovery runs.
    /// A damaged ledger entry never heals on its own, three launches rule out a one-off torn
    /// read, and waiting longer would keep the user stuck on a loading screen with Messages off.
    /// Owner chose recovery with a kept copy, 2026-12-13.
    public static let damagedLedgerRecoveryAttempts = 3
}
