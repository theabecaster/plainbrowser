import Foundation

/// How the device proves its owner, as the private lock's button names it.
/// `none`: no Face ID, Touch ID or Optic ID enrolled (or locked out); the passcode alone unlocks.
public enum PrivateLockBiometry: String, Sendable, CaseIterable {
    case faceID, touchID, opticID, none
}

/// Locked private browsing (docs/research/private-lock.md, docs/decisions.md, "Private tabs lock
/// when you leave"): Safari's behavior since iOS 17, on by default, with no setting.
public enum PrivateLockRules {
    /// Safari's title for the locked private tabs.
    public static let lockedTitle = String(localized: "Private Browsing is Locked")

    /// The unlock button: Safari's "Unlock", named after what will ask, so the user knows what
    /// comes next. With nothing enrolled the passcode asks and the button is just "Unlock".
    public static func unlockTitle(_ biometry: PrivateLockBiometry) -> String {
        switch biometry {
        case .faceID: String(localized: "Unlock with Face ID")
        case .touchID: String(localized: "Unlock with Touch ID")
        case .opticID: String(localized: "Unlock with Optic ID")
        case .none: String(localized: "Unlock")
        }
    }

    /// The button's glyph: the system's own symbol for each.
    public static func unlockSymbol(_ biometry: PrivateLockBiometry) -> String {
        switch biometry {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .none: "lock.fill"
        }
    }

    /// The locked screen's line under its title: how many private tabs the unlock shows, so the
    /// screen says what it keeps (sentence case, as messages are).
    public static func hiddenTabs(_ count: Int) -> String {
        String(localized: "\(count) tabs hidden")
    }

    /// What Touch ID's and the passcode's sheet say under the app's name (Face ID shows the
    /// Info.plist's `NSFaceIDUsageDescription` once, then nothing).
    public static let unlockReason = String(localized: "Unlock your private tabs.")

    /// Whether leaving locks the private tabs now: only with a private page to hide (Safari leaves
    /// a private window that never loaded a page unlocked) and a passcode that can open it again.
    public static func locks(hasPrivatePages: Bool, canAuthenticate: Bool) -> Bool {
        FixedChoices.privateTabsLock && hasPrivatePages && canAuthenticate
    }
}
