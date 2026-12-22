import Foundation
import ImageIO
import MessagesCore
import UniformTypeIdentifiers

/// Fetches and opens a notification's photo in the extension (owner, 2026-12-07), within its
/// 24 MB and its 30 seconds: the sealed object streams to a file with its sealed size as the
/// limit, is checked whole (length, SHA-256) and opened chunk by chunk to a file, and ImageIO
/// makes a downscaled JPEG of it without decoding the whole picture. Anything that fails or takes
/// longer than `NotificationChoices.pictureTimeout` leaves the row as text. Nothing is kept: the
/// sealed and opened files go at once, and iOS moves the picture into its own store.
public enum NotificationPictureLoad {
    /// The downscaled picture's file, or nil.
    public typealias Load = @Sendable (NotificationPicture) async -> URL?

    /// Where the extension's picture files live while it works.
    public static let folder = FileManager.default.temporaryDirectory.appending(path: "plain-pictures")

    public static func live(api: URL, secrets: any SecretStore, folder: URL = Self.folder) -> Load {
        live(api: api, token: { try? secrets.read(.session) }, folder: folder)
    }

    static func live(api: URL, token: @escaping @Sendable () -> Data?, folder: URL = Self.folder) -> Load {
        let transport = URLSessionTransport()
        let client = QueueRowFetch.clientHeader()
        return { picture in
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let raw = token() else { return nil }
            return await load(picture, api: api, token: raw, client: client, transport: transport, folder: folder)
        }
    }

    /// Removes the folder's files older than the extension's whole run (30 s, with margin), so a
    /// push still being worked on in the same process keeps its own.
    static func sweep(_ folder: URL, olderThan age: TimeInterval = 120, now: Date = Date()) {
        sweep(folder, olderThan: age, now: now, modificationDate: { url in
            try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        })
    }

    static func sweep(
        _ folder: URL,
        olderThan age: TimeInterval = 120,
        now: Date = Date(),
        modificationDate: (URL) -> Date?
    ) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let url = folder.appending(path: name)
            guard let written = modificationDate(url) else { continue }
            if now.timeIntervalSince(written) > age { try? fm.removeItem(at: url) }
        }
    }

    /// `sleep` is the deadline's clock, injected by a test.
    static func load(
        _ picture: NotificationPicture, api: URL, token: Data, client: String, transport: any MessagesTransport, folder: URL,
        timeout: TimeInterval = NotificationChoices.pictureTimeout,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) async -> URL? {
        // A race that never waits for the loser: a download that ignores its cancel still lets
        // the row go out on time.
        let once = Once()
        return await withCheckedContinuation { (done: CheckedContinuation<URL?, Never>) in
            let work = Task {
                let url = await fetch(picture, api: api, token: token, client: client, transport: transport, folder: folder)
                if once.claim() {
                    done.resume(returning: url)
                } else if let url {
                    // Made after the time ran out: not shown, so not kept.
                    try? FileManager.default.removeItem(at: url)
                }
            }
            Task {
                await sleep(timeout)
                guard once.claim() else { return }
                work.cancel()
                done.resume(returning: nil)
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.withLock {
                defer { claimed = true }
                return !claimed
            }
        }
    }

    private static func fetch(
        _ picture: NotificationPicture, api: URL, token: Data, client: String, transport: any MessagesTransport, folder: URL
    ) async -> URL? {
        let stem = folder.appending(path: "plain-picture-" + UUID().uuidString)
        let sealed = stem.appendingPathExtension("sealed"), opened = stem.appendingPathExtension("opened")
        defer {
            try? FileManager.default.removeItem(at: sealed)
            try? FileManager.default.removeItem(at: opened)
        }
        var ask = URLRequest(url: api.appending(path: "v1/attachments/\(picture.id.uuidString)"))
        ask.timeoutInterval = NotificationChoices.pictureTimeout
        ask.cachePolicy = .reloadIgnoringLocalCacheData
        ask.setValue("Bearer " + Base64URL.encode(token), forHTTPHeaderField: "Authorization")
        ask.setValue(client, forHTTPHeaderField: "Plain-Client")
        guard let (data, response) = try? await transport.data(for: ask, limit: 16 << 10), response.statusCode == 200,
              let answer = try? Wire.decode(Wire.AttachmentDownloadResponse.self, from: data),
              let url = URL(string: answer.url), url.scheme == "https", !Task.isCancelled
        else { return nil }
        var get = URLRequest(url: url)
        get.timeoutInterval = NotificationChoices.pictureTimeout
        // Low Data Mode: the row stays text, as Messages keeps a phone's data for what was asked.
        get.allowsConstrainedNetworkAccess = false
        guard let got = try? await transport.download(get, limit: Int(picture.size), to: sealed, progress: { _ in }), got.statusCode == 200,
              !Task.isCancelled
        else { return nil }
        do {
            try AttachmentCipher.openFile(from: sealed, to: opened, key: picture.key, expectedSize: Int(picture.size), expectedSHA256: picture.sha256)
        } catch {
            return nil
        }
        try? FileManager.default.removeItem(at: sealed)
        guard !Task.isCancelled else { return nil }
        return downscaled(opened, to: stem.appendingPathExtension("jpg"))
    }

    /// A JPEG of at most `NotificationChoices.picturePixels` on its long side, made by ImageIO's
    /// thumbnail path (a JPEG decodes at a reduced scale): never the whole picture in memory.
    static func downscaled(_ source: URL, to destination: URL) -> URL? {
        // Only a picture a phone sends, of a size Plain sends (a modified client could seal a
        // tiny file that decodes huge): checked from the header, before any decoding.
        guard let image = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(image) > 0, let type = CGImageSourceGetType(image) as String?,
              [UTType.jpeg, .png, .heic].contains(where: { $0.identifier == type }),
              let header = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = (header[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (header[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, max(width, height) <= NotificationChoices.pictureSourceMaxPixels,
              let small = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: NotificationChoices.picturePixels, kCGImageSourceShouldCacheImmediately: false,
              ] as CFDictionary),
              let out = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(out, small, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(out) else {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
        return destination
    }
}
