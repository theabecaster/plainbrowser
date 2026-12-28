#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import UIKit
import WebKit

/// Tab thumbnails (docs/plan.md, "Engine rules" 3). Taken once when a tab leaves the screen at
/// `FixedChoices.thumbnailWidth`, never per gallery cell. JPEG encoding and the file write run off
/// the main thread; reads decode off the main thread with `byPreparingForDisplay`. A small memory
/// cache holds recent ones; the rest come back from disk.
public final class ThumbnailService {
    public let directory: URL
    private let cache = NSCache<NSUUID, UIImage>()
    /// A new number on every capture and removal (from `clock`, so never one used before), so a
    /// stale capture or read is never cached or written. A closed tab's entry goes
    /// (`forget`, `remove`): no number is kept for every tab the session closed.
    private var generations: [UUID: Int] = [:]
    /// The last number handed out.
    private var clock = 0
    /// Reads in flight per tab, and the number a read gave a tab that had none: it goes when the
    /// last read ends, unless a capture or removal took its place.
    private var readers: [UUID: Int] = [:]
    private var readNumbers: [UUID: Int] = [:]
    /// File writes and deletes run one after another in the order issued, so an older write can
    /// never land after a newer one or after the removal.
    private var fileWork: Task<Void, Never>?
    /// Tabs whose thumbnail was removed: no picture until a new capture stores one, even while
    /// the file's deletion is still queued (a read meanwhile would bring the old one back).
    private var removed: Set<UUID> = []

    /// Test hook: called on the main thread after a capture's file is written, with the time the
    /// main thread waited for the snapshot and the off-main encode-and-write time.
    var onStored: ((UUID, _ snapshot: Duration, _ encodeAndWrite: Duration) -> Void)?
    /// Test hook: keep a snapshot of one flat color (a test window WebKit never draws in still
    /// measures the capture's cost).
    var keepsFlatSnapshots = false

    init(directory: URL) {
        self.directory = directory
        cache.totalCostLimit = EngineChoices.thumbnailMemoryBytes
    }

    func fileURL(for id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".jpg")
    }

    /// - Parameter isCovered: the tab's own ground still lies over the page, which has painted
    ///   nothing (`PageGround`): a picture would show the paper alone.
    func capture(_ webView: WKWebView, for tab: Tab, isCovered: Bool = false) {
        guard webView.url != nil, webView.bounds.width > 0 else { return }
        // A page not laid out again for its view's new width yet (a split's pane widening as the
        // split goes off screen) would show its old, narrower layout beside a blank band: no
        // picture of the page. The card keeps the one it has.
        let laidOut = webView.scrollView.contentSize.width
        guard laidOut == 0 || laidOut >= webView.bounds.width - 1 else { return }
        // Blank, as the one flat color below, and known without a picture: the paper's grain can
        // pass for a page's content.
        if isCovered {
            remove(tab.id)
            tab.thumbnailRevision += 1
            return
        }
        let configuration = WKSnapshotConfiguration()
        // WebKit multiplies `snapshotWidth` by the screen scale; aim for a fixed pixel density.
        let scale = max(1, webView.traitCollection.displayScale)
        configuration.snapshotWidth = NSNumber(
            value: FixedChoices.thumbnailWidth * EngineChoices.thumbnailPixelsPerPoint / scale
        )
        configuration.afterScreenUpdates = false
        // The page as it shows below a top bar that floats over it (the Duo's inner screen): the
        // strip under the bar is the page's empty top at rest, a white band on every card (UX
        // audit, 2026-11-27).
        let top = min(max(0, webView.obscuredContentInsets.top), webView.bounds.height / 2)
        if top > 0 {
            configuration.rect = CGRect(x: 0, y: top, width: webView.bounds.width, height: webView.bounds.height - top)
        }
        let id = tab.id
        let isPrivate = tab.isPrivate
        let generation = bump(id)
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabSnapshot, id: signposter.makeSignpostID())
        let started = ContinuousClock.now
        // Started now, while the view is still in the window: a snapshot of a removed view falls
        // back to a slow, large software render. A frozen page may never answer.
        callWithWebKitTimeout(fallback: nil) { done in
            webView.takeSnapshot(with: configuration) { image, _ in done(image) }
        } completion: { [weak self, weak tab, weak webView] (image: UIImage?) in
            signposter.endInterval(Signposts.tabSnapshot, interval)
            let snapshotTime = ContinuousClock.now - started
            guard let self, self.generations[id] == generation else { return }
            // A Screen Time limit that began meanwhile covers the page: the picture would show it,
            // and so would the card's last one (also when the snapshot failed).
            if webView?.isBlockedByScreenTime == true {
                self.remove(id)
                tab?.thumbnailRevision += 1
                return
            }
            guard let image else { return }
            Task { [weak self, weak tab] in
                // A page that left the screen before WebKit drew it snapshots as its bare
                // background: one flat color, white or the theme's (a blank slab of a card). It is
                // no picture of the page: the card draws the tab's site instead, as for a tab never
                // shown (docs/research/tab-model-2026-11-30.md, F10). Checked off the main thread.
                let isBlank = await Self.isFlat(image)
                guard let self, self.generations[id] == generation else { return }
                if isBlank, !self.keepsFlatSnapshots {
                    self.remove(id)
                    tab?.thumbnailRevision += 1
                    return
                }
                self.store(image, for: id, generation: generation, isPrivate: isPrivate, snapshotTime: snapshotTime)
                tab?.thumbnailRevision += 1
            }
        }
    }

    private func store(_ image: UIImage, for id: UUID, generation: Int, isPrivate: Bool, snapshotTime: Duration) {
        removed.remove(id)
        cache.setObject(image, forKey: id as NSUUID, cost: Self.cost(of: image))
        // A private tab's page never reaches the disk; its thumbnail lives in memory only.
        guard !isPrivate else { return }
        let url = fileURL(for: id)
        let directory = directory
        enqueue {
            // Skip a capture a newer one or a removal already superseded.
            guard self.generations[id] == generation else { return }
            let encodeAndWrite = await Self.write(image, to: url, directory: directory)
            self.onStored?(id, snapshotTime, encodeAndWrite)
        }
    }

    /// Whether the picture is one flat color (`EngineChoices.blankThumbnailTolerance`): drawn
    /// into 32 × 32 pixels (each the average of its area, so a line of text still darkens its
    /// cells), no channel of any pixel strays from the first pixel's by more.
    @concurrent
    nonisolated static func isFlat(_ image: UIImage) async -> Bool {
        guard let cg = image.cgImage else { return false }
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        let tolerance = EngineChoices.blankThumbnailTolerance
        for index in stride(from: 0, to: pixels.count, by: 4) {
            for channel in 0..<3 where abs(Int(pixels[index + channel]) - Int(pixels[channel])) > tolerance { return false }
        }
        return true
    }

    /// The tab's thumbnail if it is decoded in memory now, else nil. Never touches the disk.
    public func cachedThumbnail(for id: UUID) -> UIImage? {
        cache.object(forKey: id as NSUUID)
    }

    /// The tab's thumbnail, ready to draw without a decode on the main thread.
    public func thumbnail(for id: UUID) async -> UIImage? {
        if removed.contains(id) { return nil }
        if let image = cache.object(forKey: id as NSUUID) { return image }
        // A number of its own, so a removal or a forget while it reads (which drops the entry)
        // always tells.
        let generation: Int
        if let known = generations[id] {
            generation = known
        } else {
            generation = bump(id)
            readNumbers[id] = generation
        }
        readers[id, default: 0] += 1
        let read = await Self.read(fileURL(for: id))
        let current = generations[id]
        let left = (readers[id] ?? 1) - 1
        readers[id] = left > 0 ? left : nil
        if left <= 0, let number = readNumbers.removeValue(forKey: id), current == number {
            generations[id] = nil
        }
        guard let image = read, current == generation else { return nil }
        cache.setObject(image, forKey: id as NSUUID, cost: Self.cost(of: image))
        return image
    }

    func remove(_ id: UUID) {
        removed.insert(id)
        let generation = bump(id)
        cache.removeObject(forKey: id as NSUUID)
        let url = fileURL(for: id)
        enqueue {
            // A file that could not be deleted is still held back (`removed`): a read would bring
            // it back.
            guard await Self.delete(url) else { return }
            // The file is gone: nothing is left to hold back, unless a capture came since (a
            // forget since leaves no number, and nothing to hold back either).
            guard self.generations[id] == generation || self.generations[id] == nil else { return }
            self.generations[id] = nil
            self.removed.remove(id)
        }
    }

    /// Drops the tab's thumbnail from memory and stops a capture in flight, but keeps its file: a
    /// closed or archived tab can come back with its card. A capture or read in flight finds no
    /// number and is dropped.
    func forget(_ id: UUID) {
        generations[id] = nil
        cache.removeObject(forKey: id as NSUUID)
    }

    /// A new number for `id`'s capture, read or removal.
    private func bump(_ id: UUID) -> Int {
        clock += 1
        generations[id] = clock
        return clock
    }

    /// Tests: the tabs it keeps a number or a removal for.
    var trackedTabs: Int { Set(generations.keys).union(removed).union(readers.keys).union(readNumbers.keys).count }

    /// Tests: returns once every file write and delete queued so far has run.
    func fileWorkSettled() async { await fileWork?.value }

    /// Deletes thumbnail files of tabs not in `keep` (no row names them any more) that were written
    /// before `cutoff`, so a tab opened meanwhile keeps its new file. Off the main thread; run once
    /// at launch.
    public func prune(keeping keep: Set<UUID>, writtenBefore cutoff: Date) async {
        let directory = directory
        enqueue { await Self.prune(directory, keeping: keep, writtenBefore: cutoff) }
        await fileWork?.value
    }

    @concurrent
    private nonisolated static func prune(_ directory: URL, keeping keep: Set<UUID>, writtenBefore cutoff: Date) async {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files where file.pathExtension == "jpg" {
            if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), keep.contains(id) { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func enqueue(_ work: @escaping () async -> Void) {
        let previous = fileWork
        fileWork = Task {
            await previous?.value
            await work()
        }
    }

    func dropMemoryCache() {
        cache.removeAllObjects()
    }

    private static func cost(of image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale) * 4
    }

    @concurrent
    private nonisolated static func write(_ image: UIImage, to url: URL, directory: URL) async -> Duration {
        let started = ContinuousClock.now
        guard let data = image.jpegData(compressionQuality: EngineChoices.thumbnailJPEGQuality) else { return .zero }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        return ContinuousClock.now - started
    }

    @concurrent
    private nonisolated static func read(_ url: URL) async -> UIImage? {
        guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
        return await image.byPreparingForDisplay()
    }

    /// Deletes `url`; true when it is gone (already missing counts).
    @concurrent
    @discardableResult
    private nonisolated static func delete(_ url: URL) async -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return !FileManager.default.fileExists(atPath: url.path)
        }
    }
}
#endif
