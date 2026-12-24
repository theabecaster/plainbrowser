import Foundation

/// How the countdown card's files in the App Group are written: the records (`countdowns.json`)
/// and the card thumbnails (`countdowns/photos/`). They hold a countdown's words, its sender's
/// name and a small copy of their picture, which the privacy policy keeps "on your phone" only
/// until the countdown is over (lead, 2026-12-16):
/// - never in a backup: each file is excluded after its write (the attribute goes with the file,
///   and an atomic write makes a new one), and the thumbnails' folder too;
/// - no copy left behind by a write cut short: the write goes through a temp file of our own,
///   exactly named, and Plain removes such leftovers older than 2 minutes at its next run.
public enum CountdownCardFiles {
    /// `.<name>.plain-tmp-<UUID>` in the destination's folder.
    static let tempMarker = ".plain-tmp-"

    /// The temp file name for `destination`.
    static func tempName(for destination: URL) -> String {
        "." + destination.lastPathComponent + tempMarker + UUID().uuidString
    }

    /// Whether `name` is one of ours (a leftover of a write cut short): the temp copy of the
    /// records file or of a thumbnail (`<safe id>.jpg`), nothing else.
    public static func isTempName(_ name: String) -> Bool {
        guard name.hasPrefix("."), let range = name.range(of: tempMarker, options: .backwards) else { return false }
        let uuid = name[range.upperBound...]
        guard uuid.count == 36, UUID(uuidString: String(uuid)) != nil,
              range.lowerBound > name.index(after: name.startIndex) else { return false }
        let base = String(name[name.index(after: name.startIndex)..<range.lowerBound])
        if base == "countdowns.json" { return true }
        guard base.hasSuffix(".jpg") else { return false }
        return CountdownCardPhotos.isSafeName(String(base.dropLast(4)))
    }

    /// Writes `data` to `url` in one step for readers (a temp file in the same folder, then
    /// `rename`), protected until first unlock, and excluded from backups.
    public static func writeAtomically(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = folder.appending(path: tempName(for: url))
        // Excluded before it has the content and before it takes the name: no backup ever holds
        // either (codex 2a-final). The attribute stays with the file through `rename`.
        guard FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw POSIXError(.EIO)
        }
        excludeFromBackup(temp)
        do {
            #if os(iOS)
            try data.write(to: temp, options: [.completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: temp)
            #endif
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        excludeFromBackup(url)
    }

    /// Never in an iCloud or computer backup.
    public static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }
}
