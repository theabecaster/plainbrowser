import Foundation

// Wallet passes a page sends (docs/decisions.md, "Wallet passes from pages").
extension FixedChoices {
    /// The largest pass or bundle Plain reads into memory for the Add to Wallet sheet; a real pass
    /// is tens to hundreds of KB. A bigger file is saved as a normal download, so a hostile server
    /// can't make Plain hold a huge file in memory.
    public static let walletMaxBytes = 50 * 1_024 * 1_024
    /// Passes read from one `.pkpasses` bundle at most: Wallet's own limit for a bundle, as
    /// developers report it (Apple Developer Forums 712743). A bundle with more is saved as a download.
    public static let walletMaxPassesPerBundle = 10
}
