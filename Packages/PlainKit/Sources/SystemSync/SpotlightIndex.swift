import BrowserCore
import Foundation
#if canImport(CoreSpotlight)
import CoreSpotlight
#endif

/// Plain puts nothing in Spotlight (`FixedChoices.spotlightGetsNoPages`). This only empties what
/// older builds put there (favorites), and what iOS kept of Plain's activities.
public protocol SpotlightClearing: Sendable {
    func deleteAll() async throws
}

/// An isolated test run's Spotlight: does nothing, so a test on a real phone never clears its
/// Spotlight.
public struct IsolatedSpotlightIndex: SpotlightClearing {
    public init() {}
    public func deleteAll() async throws {}
}

#if canImport(CoreSpotlight)
/// Core Spotlight's default index, on device only. An isolated test run (`TestIsolation`) never
/// touches it: the app gives such a run `IsolatedSpotlightIndex`, and the guard here is the second
/// line.
public struct CoreSpotlightIndex: SpotlightClearing {
    public init() {}

    /// The index could not be reached: nothing was cleared, so the one-time clear tries again.
    public struct Unavailable: Error {}

    public func deleteAll() async throws {
        guard !TestIsolation.isActive else { return }
        guard CSSearchableIndex.isIndexingAvailable() else { throw Unavailable() }
        try await CSSearchableIndex.default().deleteAllSearchableItems()
        #if os(iOS)
        // A safety net: Handoff activities are never eligible for search.
        await NSUserActivity.deleteAllSavedUserActivities()
        #endif
    }
}
#endif

/// Empties Spotlight once per installed build, because older builds indexed each favorite's name
/// and address. Done when the marker file next to the shared favorites file names this build and no
/// older build's record (`spotlight.json`) is there. An older build installed in between indexes
/// again; the next update, or its record alone, brings the clear back. A failed clear, or a record
/// that could not be deleted, writes no marker, so the next launch tries again. Without a folder
/// (no App Group) it runs on every launch: one cheap call that finds nothing.
struct OldSpotlightCleanup: Sendable {
    let index: any SpotlightClearing
    let folder: URL?
    let build: String

    static let markerName = "spotlight-cleared"
    static let oldRecordName = "spotlight.json"

    var isNeeded: Bool {
        guard let folder else { return true }
        let marker = try? String(contentsOf: folder.appending(path: Self.markerName), encoding: .utf8)
        return marker != build
            || FileManager.default.fileExists(atPath: folder.appending(path: Self.oldRecordName).path(percentEncoded: false))
    }

    @discardableResult
    func runIfNeeded() async throws -> Bool {
        guard isNeeded else { return false }
        try await index.deleteAll()
        guard let folder else { return true }
        do {
            try FileManager.default.removeItem(at: folder.appending(path: Self.oldRecordName))
        } catch CocoaError.fileNoSuchFile {
            // No older build wrote one: nothing to delete.
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(build.utf8).write(to: folder.appending(path: Self.markerName), options: .atomic)
        return true
    }
}
