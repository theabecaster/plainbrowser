import Foundation

/// Whether iCloud sync runs now (the app sets it as sync starts and stops). Read by the
/// confirmations of history deletes, which then say other devices clear too, as Safari's do
/// (docs/decisions.md, "iCloud sync"). There is no sync UI otherwise.
@MainActor
public enum CloudSyncStatus {
    public static var isOn = false

    /// The line a history clear's confirmation adds while sync runs.
    static let clearsOtherDevices = String(localized: "History is also cleared on your other devices using iCloud.")
}
