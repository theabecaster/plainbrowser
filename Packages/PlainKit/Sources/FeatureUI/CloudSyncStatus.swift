import Foundation

/// Whether iCloud sync runs now; the app sets it. While it does, the confirmations of history
/// deletes say other devices clear too (docs/decisions.md, "iCloud sync").
@MainActor
public enum CloudSyncStatus {
    public static var isOn = false

    static let clearsOtherDevices = String(localized: "History is also cleared on your other devices using iCloud.")
}
