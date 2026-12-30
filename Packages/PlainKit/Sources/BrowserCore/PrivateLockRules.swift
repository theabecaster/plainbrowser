import Foundation

/// How the device proves its owner. `none`: no Face ID, Touch ID or Optic ID enrolled (or locked
/// out); the passcode alone unlocks.
public enum PrivateLockBiometry: String, Sendable, CaseIterable {
    case faceID, touchID, opticID, none
}

/// Locked private browsing (docs/decisions.md, "Private tabs lock when you leave"): always on, with
/// no setting.
public enum PrivateLockRules {
    public static let lockedTitle = String(localized: "Private Browsing is Locked")

    /// The unlock button, named after what will ask. With nothing enrolled the passcode asks and
    /// the button is just "Unlock".
    public static func unlockTitle(_ biometry: PrivateLockBiometry) -> String {
        switch biometry {
        case .faceID: String(localized: "Unlock with Face ID")
        case .touchID: String(localized: "Unlock with Touch ID")
        case .opticID: String(localized: "Unlock with Optic ID")
        case .none: String(localized: "Unlock")
        }
    }

    public static func unlockSymbol(_ biometry: PrivateLockBiometry) -> String {
        switch biometry {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .none: "lock.fill"
        }
    }

    /// The locked screen's line under its title: how many private tabs the unlock shows.
    public static func hiddenTabs(_ count: Int) -> String {
        String(localized: "\(count) tabs hidden")
    }

    /// What Touch ID's and the passcode's sheet say under the app's name (Face ID shows the
    /// Info.plist's `NSFaceIDUsageDescription`).
    public static let unlockReason = String(localized: "Unlock your private tabs.")

    /// Whether leaving locks the private tabs now: only with a private page to hide and a passcode
    /// that can open it again.
    public static func locks(hasPrivatePages: Bool, canAuthenticate: Bool) -> Bool {
        FixedChoices.privateTabsLock && hasPrivatePages && canAuthenticate
    }
}
