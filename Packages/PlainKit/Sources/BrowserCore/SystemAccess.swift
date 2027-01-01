import Foundation

// Features the user, a parent (Screen Time) or iOS itself can switch off for Plain, and what Plain
// says when one is off (docs/ui-reference.md "Switched-off features"). The system is read in
// WebEngine (`SystemAccessMonitor`).

/// Something Plain needs from iOS that can be switched off.
public nonisolated enum SystemFeature: String, Sendable, CaseIterable, Codable {
    /// Websites' camera (WebKit's media capture).
    case camera
    /// Websites' microphone, and Dictate's.
    case microphone
    /// Dictate in the address field.
    case speech
    /// Websites' location (WebKit asks Core Location, while in use).
    case location
    /// Adding images to Photos (Save Image).
    case photos
    /// Cellular data for Plain.
    case cellular
}

/// What iOS lets Plain do with a feature right now.
public nonisolated enum SystemAccess: String, Sendable, Equatable, Codable {
    /// Never asked: iOS asks the first time a site (or Save Image) needs it.
    case notDetermined
    case allowed
    /// The user turned it off for Plain (Settings > Plain).
    case denied
    /// Screen Time or a device profile doesn't allow it; Plain's settings can't turn it on.
    case restricted
    /// Location Services are off for the whole phone (location only).
    case servicesOff

    /// Plain can't use the feature, and asking won't change that.
    public var isBlocked: Bool {
        switch self {
        case .denied, .restricted, .servicesOff: true
        case .notDetermined, .allowed: false
        }
    }
}

/// The one quiet line Plain shows when something the user wanted is blocked by a switched-off
/// feature: a toast, or the error page (cellular data).
public nonisolated struct SystemAccessNotice: Sendable, Equatable {
    public var message: String
    /// "Settings" opens Plain's page in the Settings app. False where that page can't change it
    /// (Screen Time, Location Services).
    public var opensSettings: Bool

    public init(message: String, opensSettings: Bool) {
        self.message = message
        self.opensSettings = opensSettings
    }
}

/// How Site Settings shows a permission a site has asked for.
public nonisolated enum SitePermissionValue: Sendable, Equatable {
    /// The user allowed this site, and iOS lets Plain use the feature (or will ask).
    case allowed
    /// The user said Don't Allow for this site.
    case notAllowed
    /// Off for Plain in Settings: no site can use it until it is turned back on there.
    case offInSettings
    /// Screen Time or a profile doesn't allow it on this phone.
    case notAllowedOnPhone
    /// Off for the whole phone. Plain's page in Settings has no switch for them, and iOS gives no
    /// address for the page that has it.
    case locationServicesOff

    /// The row's value. Not Allowed is this site's answer, where Off in Settings is all of Plain's.
    /// Kept short: "Not Allowed on This Site" wraps to two lines on the SE and the Duo's outer
    /// screen.
    public var label: String {
        switch self {
        case .allowed: String(localized: "sitePermission.allowed", defaultValue: "Allowed", comment: "A site permission's value: this site may use it")
        case .notAllowed: String(localized: "Not Allowed Here")
        case .offInSettings: String(localized: "Off in Settings")
        case .notAllowedOnPhone: String(localized: "Restricted", comment: "A site permission's value: Screen Time doesn't allow it")
        case .locationServicesOff: String(localized: "Location Services are off")
        }
    }
}

public nonisolated enum SystemAccessRules {
    public static var locationServicesOffNotice: SystemAccessNotice {
        SystemAccessNotice(message: String(localized: "Location Services are off. Turn them on in Settings."), opensSettings: false)
    }

    /// The line for a request that needs `features`, or nil when none of them is blocked. Names
    /// only the blocked ones.
    public static func notice(
        for features: [SystemFeature], access: (SystemFeature) -> SystemAccess
    ) -> SystemAccessNotice? {
        var seen = Set<SystemFeature>()
        let blocked = features.filter { seen.insert($0).inserted && access($0).isBlocked }
        guard !blocked.isEmpty else { return nil }
        // Screen Time wins: Plain's page in Settings can't change it, so no button.
        if blocked.contains(where: { access($0) == .restricted }) {
            let restricted = blocked.filter { access($0) == .restricted }
            return SystemAccessNotice(message: restrictedLine(restricted), opensSettings: false)
        }
        if blocked == [.location], access(.location) == .servicesOff {
            return locationServicesOffNotice
        }
        return SystemAccessNotice(message: offLine(blocked), opensSettings: true)
    }

    public static func photosNotice(_ access: SystemAccess) -> SystemAccessNotice? {
        switch access {
        case .denied: SystemAccessNotice(message: String(localized: "Saving to Photos is off for Plain"), opensSettings: true)
        case .restricted: SystemAccessNotice(message: String(localized: "Saving to Photos is restricted"), opensSettings: false)
        case .notDetermined, .allowed, .servicesOff: nil
        }
    }

    /// A site permission's row in Site Settings: the site's remembered answer under what iOS
    /// allows. A site that asked while the feature was off for Plain has no answer (WebKit refused
    /// it) but still gets its row, with what has it off. Nil when the site never asked.
    public static func siteValue(remembered: Bool?, askedWhileOff: Bool = false, system: SystemAccess) -> SitePermissionValue? {
        guard let remembered else {
            guard askedWhileOff else { return nil }
            switch system {
            case .restricted: return .notAllowedOnPhone
            case .denied: return .offInSettings
            case .servicesOff: return .locationServicesOff
            case .notDetermined, .allowed: return nil
            }
        }
        switch system {
        case .restricted: return .notAllowedOnPhone
        case .denied: return .offInSettings
        case .servicesOff: return .locationServicesOff
        case .notDetermined, .allowed: return remembered ? .allowed : .notAllowed
        }
    }

    // One whole sentence per feature, and per pair a site asks for together, so each language can
    // word and agree it (docs/localization.md). "Mic", to fit one line on the narrowest toast (the
    // Duo's outer screen).

    /// "Camera is off for Plain", "Camera and mic are off for Plain".
    static func offLine(_ features: [SystemFeature]) -> String {
        if Set(features) == [.camera, .microphone] {
            // In the order the site asked.
            return features.first == .microphone ? String(localized: "Mic and camera are off for Plain") : String(localized: "Camera and mic are off for Plain")
        }
        if features.count > 1 {
            return String(localized: "\(names(features)) are off for Plain", comment: "A list of phone features, like Camera and location")
        }
        switch features.first ?? .camera {
        case .camera: return String(localized: "Camera is off for Plain")
        case .microphone: return String(localized: "Microphone is off for Plain")
        case .speech: return String(localized: "Speech recognition is off for Plain")
        case .location: return String(localized: "Location is off for Plain")
        case .photos: return String(localized: "Photos is off for Plain")
        case .cellular: return String(localized: "Cellular data is off for Plain")
        }
    }

    /// "Camera is restricted", "Camera and mic are restricted" (Screen Time's word).
    static func restrictedLine(_ features: [SystemFeature]) -> String {
        if Set(features) == [.camera, .microphone] {
            return features.first == .microphone ? String(localized: "Mic and camera are restricted") : String(localized: "Camera and mic are restricted")
        }
        if features.count > 1 {
            return String(localized: "\(names(features)) are restricted", comment: "A list of phone features, like Camera and location")
        }
        switch features.first ?? .camera {
        case .camera: return String(localized: "Camera is restricted")
        case .microphone: return String(localized: "Microphone is restricted")
        case .speech: return String(localized: "Speech recognition is restricted")
        case .location: return String(localized: "Location is restricted")
        case .photos: return String(localized: "Photos is restricted")
        case .cellular: return String(localized: "Cellular data is restricted")
        }
    }

    /// "Camera and location": a list for any other mix.
    static func names(_ features: [SystemFeature]) -> String {
        let words = features.enumerated().map { index, feature in
            let word = features.count > 1 && feature == .microphone ? String(localized: "Mic", comment: "The microphone, short, in a list of phone features") : name(feature)
            return index == 0 ? word : word.lowercased()
        }
        return ListFormatter.localizedString(byJoining: words)
    }

    static func name(_ feature: SystemFeature) -> String {
        switch feature {
        case .camera: String(localized: "Camera")
        case .microphone: String(localized: "Microphone")
        case .speech: String(localized: "Speech recognition")
        case .location: String(localized: "Location")
        case .photos: String(localized: "Photos")
        case .cellular: String(localized: "Cellular data")
        }
    }
}

/// Why Dictate could not listen although Plain may use the microphone and speech recognition.
public nonisolated enum DictationFailure: Sendable, Equatable {
    /// Dictation is off for the whole phone: the recogniser starts and gives up at once. The
    /// keyboard's own microphone turns it on; the switch in Settings alone does not.
    case dictationOff
    /// Anything else: the language's files are missing, a call holds the microphone, the
    /// recogniser failed.
    case unavailable

    /// The domain of the recogniser's own errors.
    public static let speechDomain = "kLSRErrorDomain"

    /// From the error a recognition task ended with (`SFSpeechRecognitionTask.error`):
    /// `kLSRErrorDomain` 201 is "Siri or Dictation is disabled"; `kAFAssistantErrorDomain` 1110 is
    /// "Failed to recognize any speech", which is silence, not a failure (nil).
    public init?(domain: String, code: Int) {
        switch (domain, code) {
        case (Self.speechDomain, 201): self = .dictationOff
        case ("kAFAssistantErrorDomain", 1110): return nil
        default: self = .unavailable
        }
    }

    /// No button: Plain's page in Settings can't turn Dictation on.
    public func notice(keyboardIsUp: Bool) -> SystemAccessNotice {
        switch self {
        case .dictationOff:
            SystemAccessNotice(
                message: keyboardIsUp
                    ? String(localized: "Dictation is off. Tap the mic on the keyboard to turn it on.") : String(localized: "Dictation is off. Turn it on in Settings."),
                opensSettings: false
            )
        case .unavailable: SystemAccessNotice(message: String(localized: "Dictation isn't available right now"), opensSettings: false)
        }
    }
}

/// Which explanations a site has had, so each shows once per site until what iOS allows changes. In
/// memory only, so Plain keeps no record of which sites asked.
public nonisolated struct SystemAccessNoticeMemory: Sendable {
    private var shown: Set<String> = []

    public init() {}

    /// True the first time `site` is told about `notice` for these features in their current state.
    public mutating func shouldShow(
        _ features: [SystemFeature], site: String, access: (SystemFeature) -> SystemAccess
    ) -> Bool {
        let blocked = features.filter { access($0).isBlocked }
        guard !blocked.isEmpty else { return false }
        let keys = blocked.map { "\($0.rawValue) \(access($0).rawValue) \(site)" }
        guard keys.contains(where: { !shown.contains($0) }) else { return false }
        shown.formUnion(keys)
        return true
    }

    /// What iOS allows for `features` changed: their sites may be told again.
    public mutating func forget(_ features: Set<SystemFeature>) {
        let prefixes = features.map { $0.rawValue + " " }
        shown = shown.filter { key in !prefixes.contains { key.hasPrefix($0) } }
    }
}

/// Why the network is unreachable for Plain when it is Plain's own switch, not the connection.
public nonisolated enum NetworkBlock: Sendable, Equatable {
    /// Cellular data is off for Plain, and there is no Wi-Fi.
    case cellularOffForPlain
    /// Wireless data is off for Plain (the WLAN switch some regions have).
    case wifiOffForPlain

    public var notice: SystemAccessNotice {
        switch self {
        case .cellularOffForPlain: SystemAccessNotice(message: String(localized: "Cellular data is off for Plain."), opensSettings: true)
        case .wifiOffForPlain: SystemAccessNotice(message: String(localized: "Wi-Fi is off for Plain."), opensSettings: true)
        }
    }

    /// From what the path monitor and Core Telephony report when a load failed for want of the
    /// network. `cellularRestricted` is Core Telephony's answer for Plain (`CTCellularData`), which
    /// also covers a phone with cellular that is simply out of Wi-Fi.
    public static func from(
        cellularDenied: Bool, wifiDenied: Bool, cellularRestricted: Bool, hasWiFi: Bool
    ) -> NetworkBlock? {
        if wifiDenied { return .wifiOffForPlain }
        if cellularDenied || (cellularRestricted && !hasWiFi) { return .cellularOffForPlain }
        return nil
    }
}
