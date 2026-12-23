#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Photos
import UIKit

/// Save in the viewer: a photo or video added to Photos with add-only access
/// (`NSPhotoLibraryAddUsageDescription`). Plain never asks to read the library: the browser
/// may not carry `NSPhotoLibraryUsageDescription` (WebKit's `hasProhibitedUsageStrings`).
nonisolated enum MediaSaving {
    /// - Parameter allowed: asked again after Photos' answer, just before the save: a message
    ///   covered meanwhile (Hide, the visit's end) is not saved.
    /// - Parameter now: where the file is by then, if it moved.
    static func save(
        _ file: URL, video: Bool, allowed: @MainActor @Sendable () async -> Bool = { true }, now: @MainActor @Sendable () -> URL? = { nil }
    ) async -> Bool {
        // An isolated test run never adds to the owner's photo library.
        if TestIsolation.isActive { return await allowed() }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited, await allowed() else { return false }
        let file = await now() ?? file
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: file, options: nil)
            }
            return true
        } catch {
            return false
        }
    }

    /// Save's outcome. Off or restricted for Plain, it says so as the page's Save Image does, with
    /// the way to Settings.
    @MainActor static func toast(saved: Bool) -> Toast {
        if saved { return Toast(MessagesWording.saved) }
        let access: SystemAccess = switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .denied: .denied
        case .restricted: .restricted
        default: .allowed
        }
        guard let notice = SystemAccessRules.photosNotice(access) else { return Toast(Toast.line(MessagesWording.couldNotSave)) }
        guard notice.opensSettings else { return Toast(notice.message) }
        return Toast(notice.message, button: Toast.Button(FixedChoices.switchedOffToastButton)) {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        }
    }
}
#endif
