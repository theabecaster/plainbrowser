import Foundation
import PlainShared

/// The sweep of the countdown card files' leftover temp copies (`CountdownCardFiles`). Here, not
/// in PlainShared: it reads file dates (a required-reason API), and the widget, which links
/// PlainShared, has no reason to (privacy manifest).
public enum CountdownCardLeftovers {
    /// Removes our temp files older than `age` in `folder` and in its subfolders down to `depth`
    /// levels (1: the thumbnails' account folders). Only names `isTempName` accepts: nothing else
    /// is touched. Off the main thread.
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

    /// The App Group's countdown files: the records' folder (the container) and the thumbnails'.
    /// Plain sweeps both at launch and at each countdown pass.
    public static func remove(olderThan age: TimeInterval = 3_600, now: Date = Date()) {
        guard let records = CountdownActivityRecords.fileURL else { return }
        remove(in: records.deletingLastPathComponent(), olderThan: age, now: now)
        if let photos = CountdownCardPhotos.directory(forRecordsFile: records) {
            remove(in: photos, depth: 1, olderThan: age, now: now)
        }
    }
}
