import Foundation

/// How the countdown card's files in the App Group are written: the records (`countdowns.json`)
/// and the card thumbnails (`countdowns/photos/`). They hold a countdown's words, its sender's
/// name and a small copy of their picture, which the privacy policy keeps "on your phone" only
/// until the countdown is over (lead, 2026-12-16):
/// - never in a backup: each file is excluded after its write (the attribute goes with the file,
///   and an atomic write makes a new one), and the thumbnails' folder too;
/// - no copy left behind by a write cut short: the write goes through a temp file of our own,
///   exactly named, and Plain removes such leftovers older than an hour.
public enum CountdownCardFiles {
    /// `.<name>.plain-tmp-<UUID>` in the destination's folder.
    static let tempMarker = ".plain-tmp-"

    /// The temp file name for `destination`.
    static func tempName(for destination: URL) -> String {
        "." + destination.lastPathComponent + tempMarker + UUID().uuidString
    }

    /// Whether `name` is one of ours (a leftover of a write cut short).
    public static func isTempName(_ name: String) -> Bool {
        guard name.hasPrefix("."), let range = name.range(of: tempMarker, options: .backwards) else { return false }
        let uuid = name[range.upperBound...]
        return range.lowerBound > name.index(after: name.startIndex) && UUID(uuidString: String(uuid)) != nil
            && uuid.count == 36
    }

    /// Writes `data` to `url` in one step for readers (a temp file in the same folder, then
    /// `rename`), protected until first unlock, and excluded from backups.
    public static func writeAtomically(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = folder.appending(path: tempName(for: url))
        #if os(iOS)
        try data.write(to: temp, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: temp, options: [.withoutOverwriting])
        #endif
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

    /// Removes our temp files older than `age` in `folder` and in its subfolders down to `depth`
    /// levels (1: the thumbnails' account folders). Only names `isTempName` accepts: nothing else
    /// is touched. Off the main thread.
    public static func removeLeftovers(in folder: URL, depth: Int = 0, olderThan age: TimeInterval, now: Date = Date()) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        func sweep(_ dir: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
            for item in items {
                let values = try? item.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    if depth > 0 { sweep(item, depth: depth - 1) }
                    continue
                }
                guard isTempName(item.lastPathComponent),
                      let modified = values?.contentModificationDate, now.timeIntervalSince(modified) > age
                else { continue }
                try? fm.removeItem(at: item)
            }
        }
        sweep(folder, depth: depth)
    }
}

public extension CountdownCardFiles {
    /// The App Group's countdown files: the records' folder (the container) and the thumbnails'.
    /// Plain sweeps both at launch and at each countdown pass.
    static func removeLeftovers(olderThan age: TimeInterval = 3_600, now: Date = Date()) {
        guard let records = CountdownActivityRecords.fileURL else { return }
        removeLeftovers(in: records.deletingLastPathComponent(), olderThan: age, now: now)
        if let photos = CountdownCardPhotos.directory(forRecordsFile: records) {
            removeLeftovers(in: photos, depth: 1, olderThan: age, now: now)
        }
    }
}
