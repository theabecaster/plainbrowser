import BrowserCore
import Foundation

/// One private tab as a relaunch brings it back (docs/decisions.md, "Private tabs come back,
/// locked"): its page, title and back/forward history, nothing of the site's data (the private
/// website data store stays in memory) and no thumbnail.
public struct SavedPrivateTab: Codable, Sendable, Hashable {
    public var id: UUID
    public var url: URL
    public var title: String?
    public var createdAt: Date
    public var lastActiveAt: Date
    /// `WKWebView.interactionState`: the back/forward list and scroll, opaque here.
    public var interactionState: Data?

    public init(id: UUID, url: URL, title: String?, createdAt: Date, lastActiveAt: Date, interactionState: Data?) {
        self.id = id
        self.url = url
        self.title = title
        self.createdAt = createdAt
        self.lastActiveAt = lastActiveAt
        self.interactionState = interactionState
    }
}

/// A window's private tabs, in their list's order, and its private splits (both halves with a
/// page: a split whose other half had none comes back as the tab alone).
public struct SavedPrivateWindow: Codable, Sendable, Hashable {
    public var id: UUID
    public var tabs: [SavedPrivateTab]
    /// Each split's two tabs (left, right) and its focused half. Optional: files written before
    /// splits were kept have none.
    public var splits: [TabSplit]?

    public init(id: UUID, tabs: [SavedPrivateTab], splits: [TabSplit] = []) {
        self.id = id
        self.tabs = tabs
        self.splits = splits.isEmpty ? nil : splits
    }
}

/// The private tabs a relaunch brings back: one file beside the database, written with complete
/// file protection (`NSFileProtectionComplete`): the system encrypts it with a key that exists
/// only while the device is unlocked, so it cannot be read while the device is locked, nor by a
/// backup restored elsewhere without the passcode. The database itself keeps the system's default
/// (readable after the first unlock), which the regular tabs need for background work; the
/// private tabs need none. Gone from disk the moment no private tab has a page.
///
/// All file work runs on this actor, never on the caller's (the main thread).
public actor PrivateTabsStore {
    public enum ReadResult: Sendable, Equatable {
        case windows([SavedPrivateWindow])
        /// The file exists but the device is locked (complete protection): read again once
        /// protected data is available, and never write over it before.
        case unavailable
    }

    nonisolated public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The saved windows (none without a file or with a file that does not decode).
    public func read() -> ReadResult {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return .windows([])
        } catch {
            // Complete protection while the device is locked: the file is there, its key is not.
            if FileManager.default.fileExists(atPath: fileURL.path) { return .unavailable }
            return .windows([])
        }
        return .windows((try? PropertyListDecoder().decode([SavedPrivateWindow].self, from: data)) ?? [])
    }

    /// Replaces the saved private tabs; none deletes the file. Returns false when the write
    /// failed (the device locked meanwhile): the caller writes again later.
    @discardableResult
    public func write(_ windows: [SavedPrivateWindow]) -> Bool {
        let windows = windows.filter { !$0.tabs.isEmpty }
        guard !windows.isEmpty else {
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch CocoaError.fileNoSuchFile {
            } catch {
                return false
            }
            return true
        }
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(windows)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: fileURL, options: .atomic)
            #endif
            return true
        } catch {
            return false
        }
    }
}
