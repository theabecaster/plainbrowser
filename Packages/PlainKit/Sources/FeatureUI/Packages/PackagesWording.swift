import BrowserCore
import Foundation

/// Every word Packages shows (docs/research/tracking-codes.md §7.7). New words need the owner's
/// approval: the list with Spanish is in the lane's proof folder (build/tracking-codes-proof/strings.md).
nonisolated public enum PackagesWording {
    public static let packages = String(localized: "Packages")
    static let savePackage = String(localized: "Save Package")
    static let savePackageEllipsis = String(localized: "Save Package…")
    static let showPackage = String(localized: "Show Package")
    static let saved = String(localized: "Saved")
    static let name = String(localized: "Name")
    static let save = String(localized: "Save")
    static let trackPackage = String(localized: "Track Package")
    static func trackPackage(_ carrier: String) -> String { String(localized: "Track \(carrier) Package") }
    static let copyCode = String(localized: "Copy Code")
    static let codeCopied = String(localized: "Code copied")
    static func more(_ count: Int) -> String { String(localized: "+\(count) more") }
    static let track = String(localized: "Track")
    static let mentionedIn = String(localized: "Mentioned In")
    static func savedFrom(_ host: String) -> String { String(localized: "Saved from \(host)") }
    static let received = String(localized: "Received")
    static let notReceived = String(localized: "Not Received")
    static let deletePackage = String(localized: "Delete Package")
    static func deleteQuestion(_ name: String) -> String { String(localized: "Delete “\(name)”?") }
    static let delete = String(localized: "Delete")
    static let empty = String(localized: "Packages you save show here.")
    static let search = String(localized: "Search Packages")
    static let packageSaved = String(localized: "Package Saved")
    /// The page menu's chip (ShellUI): Save Package… and, once saved, Package Saved.
    public static var savePackageEllipsisTitle: String { savePackageEllipsis }
    public static var packageSavedTitle: String { packageSaved }
    static let done = String(localized: "Done")

    static let liveStatus = String(localized: "Live Status")
    static let signInForStatus = String(localized: "Sign In for Live Status")

    // Live status, as VoiceOver says it (the screen shows symbols and the track).
    static let statusWaiting = String(localized: "Waiting for the carrier")
    static let statusInTransit = String(localized: "On its way")
    static let statusOutForDelivery = String(localized: "Out for delivery")
    static let statusDelivered = String(localized: "Delivered")
    static let statusProblem = String(localized: "Delivery problem")
    static let statusUnknown = String(localized: "Not found yet")

    /// The name a save suggests (§7.3): the sender and carrier ("From Ana · UPS"); the user's own
    /// message or a page: "UPS package".
    public static func suggestion(carrier: PackageCarrier, from sender: String?) -> String {
        if let sender, !sender.isEmpty {
            String(localized: "From \(sender) · \(carrier.name)")
        } else {
            String(localized: "\(carrier.name) package")
        }
    }

    /// VoiceOver on the strip's glyph: "Save package, UPS" or "Saved, Shoes".
    static func saveLabel(carrier: PackageCarrier) -> String { String(localized: "Save package, \(carrier.name)") }
    static func savedLabel(name: String) -> String { String(localized: "Saved, \(name)") }
}
