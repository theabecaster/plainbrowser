import Foundation

// Wallet passes a page sends (docs/decisions.md, "Wallet passes from pages"). In a file of its own
// so the lanes that edit FixedChoices.swift never meet here.
extension FixedChoices {
    /// The largest pass or bundle Plain reads into memory for the Add to Wallet sheet. A real pass
    /// is tens to hundreds of KB (its images are the bulk); Apple's reported bundle ceiling is far
    /// above any real one. A bigger file is saved as a normal download instead, so a hostile
    /// server can't make Plain hold a huge file in memory.
    public static let walletMaxBytes = 50 * 1_024 * 1_024
    /// Passes read from one `.pkpasses` bundle at most: Wallet's own limit for a bundle, as
    /// developers report it (Apple Developer Forums 712743). A bundle with more is saved as a download.
    public static let walletMaxPassesPerBundle = 10
}
