import BrowserCore
import Foundation

/// The app icon colorways (Brand/tools/gen_icon.py, `COLORWAYS`). Dawn is the app icon; the others
/// are alternate icons, compiled from `Brand/AppIcon-<Name>.icon` and named in project.yml
/// (`ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES`).
public nonisolated enum AppIconChoice: String, CaseIterable, Sendable, Identifiable {
    case dawn = "Dawn"
    case night = "Night"
    case coral = "Coral"
    case paper = "Paper"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dawn: String(localized: "Dawn", comment: "An app icon's name")
        case .night: String(localized: "Night", comment: "An app icon's name")
        case .coral: String(localized: "Coral", comment: "An app icon's name")
        case .paper: String(localized: "Paper", comment: "An app icon's name")
        }
    }

    /// The name `UIApplication.setAlternateIconName` takes; nil is the app icon itself.
    public var alternateIconName: String? {
        self == .dawn ? nil : "AppIcon-\(rawValue)"
    }

    public init(alternateIconName: String?) {
        self = Self.allCases.first { $0.alternateIconName == alternateIconName } ?? .dawn
    }

    /// The rendered preview (Brand/tools/icon_previews.sh), 180 px.
    public var previewURL: URL? {
        Bundle.module.url(forResource: rawValue, withExtension: "png", subdirectory: "AppIcons")
    }

    public var accessibilityDescription: String {
        switch self {
        case .dawn: String(localized: "Dawn: paper ring on a blue lagoon, the default")
        case .night: String(localized: "Night: paper ring on deep blue, with a moonrise")
        case .coral: String(localized: "Coral: paper ring on coral, with a blue fold")
        case .paper: String(localized: "Paper: ink ring on cream paper")
        }
    }
}

/// Whether this app can change its icon, so the intro's icon step and Settings > App Icon show.
/// Decided from the system's capability, never the device model. An iPhone app on a Mac says yes
/// to `supportsAlternateIcons`, but macOS has no alternate icons.
public nonisolated enum AppIconSupport {
    /// The Debug override, `-PlainAlternateIcons off` (or `on`), for isolated runs only.
    public static let overrideArgument = "-PlainAlternateIcons"

    public static func isSupported(systemSupports: Bool, isiOSAppOnMac: Bool, arguments: [String]) -> Bool {
        #if DEBUG
        if TestIsolation.mode(for: arguments) != .off, let index = arguments.firstIndex(of: overrideArgument),
           index + 1 < arguments.count {
            switch arguments[index + 1] {
            case "off": return false
            case "on": return true
            default: break
            }
        }
        #endif
        return systemSupports && !isiOSAppOnMac
    }
}

#if os(iOS)
import PerfSignposts
import UIKit

/// Reads and changes the Home Screen icon. The system shows its own alert after a change; Plain
/// adds nothing on top. An isolated test run (`TestIsolation`) keeps the choice in memory and
/// never changes the Home Screen icon.
@MainActor
public enum AppIcons {
    public static var current: AppIconChoice {
        if TestIsolation.isActive, !changesRealIcon { return isolatedChoice }
        return AppIconChoice(alternateIconName: UIApplication.shared.alternateIconName)
    }

    public static var isSupported: Bool {
        AppIconSupport.isSupported(
            systemSupports: UIApplication.shared.supportsAlternateIcons,
            isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac,
            arguments: ProcessInfo.processInfo.arguments
        )
    }

    private static var isolatedChoice = AppIconChoice.dawn

    /// Posted on the main thread after the icon changed.
    public static let didChange = Notification.Name("PlainAppIconDidChange")

    @discardableResult
    public static func set(_ choice: AppIconChoice) async -> Bool {
        guard choice != current else { return true }
        guard isSupported else { return false }
        if TestIsolation.isActive {
            isolatedChoice = choice
            guard changesRealIcon else {
                NotificationCenter.default.post(name: didChange, object: nil)
                return true
            }
        }
        let interval = Signposts.signposter.beginInterval(Signposts.appIconChange)
        defer { Signposts.signposter.endInterval(Signposts.appIconChange, interval) }
        do {
            try await UIApplication.shared.setAlternateIconName(choice.alternateIconName)
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first { $0.activationState == .foregroundInactive }
            LaunchSplash.prepare(for: choice, layout: scene.map { SplashLayout(size: $0.effectiveGeometry.coordinateSpace.bounds.size, scale: $0.traitCollection.displayScale) })
            NotificationCenter.default.post(name: didChange, object: nil)
            return true
        } catch {
            return false
        }
    }

    /// Debug, simulator only: `-PlainRealAppIcon` lets an isolated run change the real Home Screen
    /// icon, for captures of what iOS draws. Never on a device.
    public static let realIconArgument = "-PlainRealAppIcon"

    private static let changesRealIcon: Bool = {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(realIconArgument)
        #else
        false
        #endif
    }()

    /// The preview image. The bundle lookup, the read and the decode all run off the main thread.
    public static func preview(_ choice: AppIconChoice) async -> UIImage? {
        await load(choice)
    }

    @concurrent private static func load(_ choice: AppIconChoice) async -> UIImage? {
        guard let url = choice.previewURL, let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let image = UIImage(data: data) else { return nil }
        return await image.byPreparingForDisplay()
    }
}
#endif
