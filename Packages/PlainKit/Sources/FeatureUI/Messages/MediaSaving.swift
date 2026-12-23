#if os(iOS)
import BrowserCore
import Foundation
import Photos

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
}
#endif
