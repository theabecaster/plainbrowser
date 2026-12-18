#if os(iOS)
import BrowserCore
import Foundation
import Messages
import UIKit

/// Avatar pictures, decoded off the main thread once per photo and size, and kept while memory
/// allows: a list that scrolls back, or a sheet over it, shows a photo already decoded. The main
/// thread only reads the cache and hands a ready bitmap to a view.
@MainActor
final class AvatarImages {
    static let shared = AvatarImages()

    private let cache = NSCache<NSString, UIImage>()
    private var loads: [String: Task<UIImage?, Never>] = [:]

    init() {
        cache.countLimit = FixedChoices.messagesAvatarCacheCount
    }

    /// The decoded size for an avatar `side` points wide: rows (up to 48 pt) at 3x, a header at
    /// the photo's own size, so two sizes cover every place.
    static func pixels(for side: CGFloat) -> Int {
        side > 0 && side <= 48 ? 144 : FixedChoices.profilePhotoSide
    }

    /// A key for photo bytes not yet in a file (a pick not saved yet).
    nonisolated static func key(for data: Data) -> String {
        var hasher = Hasher()
        data.withUnsafeBytes { hasher.combine(bytes: $0) }
        return "d\(data.count).\(hasher.finalize())"
    }

    /// The two decoded sizes (`pixels(for:)`): a row's, and the photo's own.
    static let sizes = [144, FixedChoices.profilePhotoSide]

    /// The photo decoded for `pixels`, else for the other size: a photo already on screen
    /// somewhere shows at once in a new view (a cell made again, a header laid out after its
    /// first show), never its initial and a fade (owner, TestFlight 2026-12-18).
    func cached(_ key: String, pixels: Int) -> UIImage? {
        if let exact = cache.object(forKey: "\(key)@\(pixels)" as NSString) { return exact }
        for other in Self.sizes where other != pixels {
            if let near = cache.object(forKey: "\(key)@\(other)" as NSString) { return near }
        }
        return nil
    }

    /// Whether the photo is decoded for `pixels` itself (not only for the other size).
    func isExact(_ key: String, pixels: Int) -> Bool {
        cache.object(forKey: "\(key)@\(pixels)" as NSString) != nil
    }

    func image(file: ProfilePhotoFile, pixels: Int) async -> UIImage? {
        let url = file.url
        return await image(key: file.id, pixels: pixels) { ChatPictures.decode(.file(url), maxPixels: pixels) }
    }

    func image(data: Data, key: String, pixels: Int) async -> UIImage? {
        await image(key: key, pixels: pixels) { ChatPictures.decode(.data(data), maxPixels: pixels) }
    }

    private func image(key: String, pixels: Int, decode: @escaping @Sendable () -> UIImage?) async -> UIImage? {
        let full = "\(key)@\(pixels)"
        if let hit = cache.object(forKey: full as NSString) { return hit }
        if let running = loads[full] { return await running.value }
        let task = Task.detached(priority: .userInitiated) { decode() }
        loads[full] = task
        let image = await task.value
        loads[full] = nil
        if let image { cache.setObject(image, forKey: full as NSString) }
        return image
    }
}
#endif
