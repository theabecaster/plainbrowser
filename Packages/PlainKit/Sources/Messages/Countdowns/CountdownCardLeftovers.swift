import Foundation
import PlainShared

/// Sweeps the countdown card files' leftover temp copies. Not in PlainShared: it reads file dates
/// (a required-reason API), and the widget, which links PlainShared, has no reason to (privacy
/// manifest).
public enum CountdownCardLeftovers {
    /// Removes temp files (`isTempName` only) older than `age` seconds in `folder` and its
    /// subfolders down to `depth` levels. Off the main thread.
    public static func remove(in folder: URL, depth: Int = 0, olderThan age: TimeInterval, now: Date = Date()) {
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
                guard CountdownCardFiles.isTempName(item.lastPathComponent),
                      let modified = values?.contentModificationDate, now.timeIntervalSince(modified) > age
                else { continue }
                try? fm.removeItem(at: item)
            }
        }
        sweep(folder, depth: depth)
    }

    /// The App Group's records folder (the container) and the thumbnails'.
    public static func remove(olderThan age: TimeInterval = 120, now: Date = Date()) {
        guard let records = CountdownActivityRecords.fileURL else { return }
        remove(in: records.deletingLastPathComponent(), olderThan: age, now: now)
        if let photos = CountdownCardPhotos.directory(forRecordsFile: records) {
            remove(in: photos, depth: 1, olderThan: age, now: now)
        }
    }
}
