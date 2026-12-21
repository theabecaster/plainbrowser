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
    static let copyCode = String(localized: "Copy Tracking Number")
    static let codeCopied = String(localized: "Tracking number copied")
    static let track = String(localized: "Track")
    static let mentionedIn = String(localized: "Mentioned In")
    static func savedOn(_ day: String) -> String { String(localized: "Saved \(day)") }
    static func savedOn(_ day: String, from host: String) -> String { String(localized: "Saved \(day) from \(host)") }
    static let received = String(localized: "Received")
    static let notReceived = String(localized: "Not Received")
    static let deletePackage = String(localized: "Delete Package")
    static func deleteQuestion(_ name: String) -> String { String(localized: "Delete “\(name)”?") }
    static let delete = String(localized: "Delete")
    static let empty = String(localized: "Tracking numbers you save from chats and pages show here.")
    /// Add Package (packages-polish): the empty list's button, the list's "+" (VoiceOver) and the
    /// screen's title.
    static let addPackage = String(localized: "Add Package")
    static let trackingCode = String(localized: "Tracking Number")
    /// Under the number while Plain knows no carrier for it: Track searches the number.
    static let carrierUnknown = String(localized: "Carrier unknown")
    static let notACode = String(localized: "Not a tracking number")
    /// Under a code that is saved already; a tap opens it.
    static func savedAs(_ name: String) -> String { String(localized: "Saved as “\(name)”") }
    static let search = String(localized: "Search Packages")
    static let packageSaved = String(localized: "Package Saved")
    /// The page menu's chip (ShellUI): Save Package… and, once saved, Package Saved.
    public static var savePackageEllipsisTitle: String { savePackageEllipsis }
    public static var packageSavedTitle: String { packageSaved }
    static let done = String(localized: "Done")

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
