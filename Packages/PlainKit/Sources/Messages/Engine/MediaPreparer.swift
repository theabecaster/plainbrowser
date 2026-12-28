import AVFoundation
import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
import MessagesCore
import UniformTypeIdentifiers

/// Makes a picked photo or video into what is sent (protocol §9 `media`): a photo downscaled to
/// `FixedChoices.messagesPhotoMaxPixels` and written again as JPEG (PNG when it has transparency),
/// which drops its location and every other metadata; a video compressed to H.264 MP4 without its
/// metadata. Runs off the main thread and off the engine's actor (callers use a detached task):
/// nothing here touches the store.
enum MediaPreparer {
    struct Prepared: Sendable, Equatable {
        var file: URL
        var mimeType: String
        var width: Int
        var height: Int
        var durationMs: UInt64?
        /// The inline stand-in, ≤ 2,048 bytes of JPEG.
        var thumb: Data?
        var byteSize: Int
    }

    enum Failure: Error, Equatable {
        /// Not a picture or a video ImageIO or AVFoundation can read.
        case unreadable
        /// Over the server's size even at the smallest size tried.
        case tooLarge
    }

    /// Whether an export stopped for a reason that passes, so the same file is worth another try:
    /// iOS took the encoder away (Plain left the screen, a call), its media services restarted, or
    /// memory was short. Anything else is the file's own fault and would fail again.
    static func isInterruption(_ error: any Error) -> Bool {
        let error = error as NSError
        // operationInterrupted, sessionWasInterrupted, mediaServicesWereReset, outOfMemory
        if error.domain == AVFoundationErrorDomain, [-11847, -11818, -11819, -11801].contains(error.code) { return true }
        return error.underlyingErrors.contains(where: isInterruption)
    }

    // MARK: Photos

    static func preparePhoto(_ source: URL, into directory: URL) throws -> Prepared {
        try preparePhoto(source, into: directory, beforeCreateDestination: nil, afterCreateDestination: nil)
    }

    /// Test seam: observes right before creating the destination file (after pixels are decoded
    /// into memory) and right after finalizing it (before returning to engine cleanup).
    static func preparePhoto(
        _ source: URL, into directory: URL,
        beforeCreateDestination: (@Sendable () -> Void)?,
        afterCreateDestination: (@Sendable () -> Void)? = nil
    ) throws -> Prepared { // test seam
        guard let image = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(image) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let w = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0
        else { throw Failure.unreadable }
        let longSide = min(max(w, h), FixedChoices.messagesPhotoMaxPixels)
        // The thumbnail call applies the orientation, so the pixels are upright and the
        // orientation tag (with every other tag) is not needed.
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide, kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(image, 0, options) else { throw Failure.unreadable }
        let alpha = (properties[kCGImagePropertyHasAlpha] as? Bool) ?? false
        let isPNG = (CGImageSourceGetType(image) as String?) == UTType.png.identifier
        let png = alpha && isPNG
        let out = directory.appending(path: Self.name(png ? "png" : "jpg"))
        beforeCreateDestination?() // test seam
        guard let destination = CGImageDestinationCreateWithURL(
            out as CFURL, (png ? UTType.png : UTType.jpeg).identifier as CFString, 1, nil
        ) else { throw Failure.unreadable }
        CGImageDestinationAddImage(
            destination, pixels, png ? nil : [kCGImageDestinationLossyCompressionQuality: FixedChoices.messagesPhotoQuality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable }
        afterCreateDestination?() // test seam
        let size = Self.size(of: out)
        guard AttachmentCipher.sealedLength(plaintextLength: size) <= FixedChoices.messagesPhotoMaxBytes else {
            try? FileManager.default.removeItem(at: out)
            throw Failure.tooLarge
        }
        return Prepared(
            file: out, mimeType: png ? "image/png" : "image/jpeg", width: pixels.width, height: pixels.height, thumb: thumb(of: pixels),
            byteSize: size
        )
    }

    /// The protocol's inline stand-in: a tiny JPEG of at most 2,048 bytes, blurred by its size.
    static func thumb(of image: CGImage) -> Data? {
        for side in [FixedChoices.messagesCardThumbPixels, 24, 16] {
            let scale = Double(side) / Double(max(image.width, image.height))
            let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
            guard let context = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let small = context.makeImage() else { return nil }
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, small, [kCGImageDestinationLossyCompressionQuality: 0.5] as CFDictionary)
            if CGImageDestinationFinalize(destination), out.length <= 2048 { return out as Data }
        }
        return nil
    }

    // MARK: Videos

    /// Compressed at 720p when that fits the server's 100 MiB, else once at the size and bitrate
    /// the length leaves room for (`VideoFit`). Too large only when a finished file is, or when no
    /// bitrate that still looks right would fit; every other failure keeps its own error.
    /// - Parameter progress: how far the export is, 0 to 1, a few times a second.
    static func prepareVideo(
        _ source: URL, into directory: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Prepared {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source)
        let natural: CGSize, transform: CGAffineTransform
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
            (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        } catch {
            try Task.checkCancellation()
            if isInterruption(error) { throw error }
            throw Failure.unreadable
        }
        let thumbImage = await firstFrame(asset)
        let out = directory.appending(path: Self.name("mp4"))
        // The file is the caller's only once everything went well.
        var isMade = false
        defer { if !isMade { try? FileManager.default.removeItem(at: out) } }
        do {
            try await compress(asset, sourceBytes: size(of: source), to: out, progress: progress)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        let result = AVURLAsset(url: out)
        let seconds = (try? await result.load(.duration)).map(CMTimeGetSeconds) ?? 0
        var w = 0, h = 0
        if let made = try? await result.loadTracks(withMediaType: .video).first,
           let (size, t) = try? await made.load(.naturalSize, .preferredTransform) {
            let shown = size.applying(t)
            w = Int(abs(shown.width).rounded())
            h = Int(abs(shown.height).rounded())
        }
        if w == 0 || h == 0 {
            let shown = natural.applying(transform)
            w = Int(abs(shown.width).rounded())
            h = Int(abs(shown.height).rounded())
        }
        try Task.checkCancellation()
        isMade = true
        return Prepared(
            file: out, mimeType: "video/mp4", width: max(1, w), height: max(1, h),
            durationMs: UInt64(max(0, seconds.isFinite ? seconds : 0) * 1000), thumb: thumbImage.flatMap(thumb(of:)), byteSize: size(of: out)
        )
    }

    private static func fits(_ file: URL) -> Bool {
        AttachmentCipher.sealedLength(plaintextLength: size(of: file)) <= FixedChoices.messagesVideoMaxBytes
    }

    private static func compress(_ asset: AVURLAsset, sourceBytes: Int, to out: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let seconds = CMTimeGetSeconds(try await asset.load(.duration))
        // The system's 720p, whenever its own estimate says it fits: most videos.
        if let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1280x720) {
            let estimate = (try? await session.estimatedOutputFileLengthInBytes) ?? 0
            // 0 is "unknown": then only a video so short that no 720p of it could be too large.
            let isSmall = if estimate > 0 {
                Double(estimate) <= Double(FixedChoices.messagesVideoMaxBytes) * FixedChoices.messagesVideoFill
            } else {
                VideoFit.plan(seconds: seconds)?.bitrate == FixedChoices.messagesVideoSteps[0].most
            }
            if isSmall {
                try await export(session, to: out, progress: progress)
                if fits(out) { return }
                try? FileManager.default.removeItem(at: out)
            }
        }
        if #available(macOS 26.0, *), var fit = VideoFit.plan(seconds: seconds) {
            // An encoder that ran over gets what it missed by, once.
            for _ in 0..<2 {
                try await VideoShrinker.shrink(asset, to: out, fit: fit, progress: progress)
                if fits(out) { return }
                let over = Double(FixedChoices.messagesVideoMaxBytes) * FixedChoices.messagesVideoFill / Double(max(1, size(of: out)))
                fit.bitrate = Int(Double(fit.bitrate) * min(over, 0.9))
                try? FileManager.default.removeItem(at: out)
            }
        } else if sourceBytes <= FixedChoices.messagesVideoMaxBytes - Int(FixedChoices.messagesSealingRoom),
                  let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) {
            // Hours in a small file: it goes as it is, without its metadata.
            try await export(session, to: out, progress: progress)
            if fits(out) { return }
        }
        throw Failure.tooLarge
    }

    private static func export(_ session: AVAssetExportSession, to out: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        session.shouldOptimizeForNetworkUse = true
        // Location and the camera's tags stay on the phone.
        session.metadataItemFilter = .forSharing()
        let states = session.states(updateInterval: 0.1)
        let watch = Task {
            for await state in states {
                if case .exporting(let done) = state { progress(done.fractionCompleted) }
            }
        }
        defer { watch.cancel() }
        try await session.export(to: out, as: .mp4)
    }

    private static func firstFrame(_ asset: AVAsset) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 256, height: 256)
        return try? await generator.image(at: .zero).image
    }

    // MARK: Files

    /// A file's MIME type from its name, as the protocol writes it (lowercase `type/subtype`).
    static func mimeType(forName name: String, given: String?) -> String {
        if let given, FileRef.isMIMETypeString(given.lowercased()) { return given.lowercased() }
        let ext = (name as NSString).pathExtension
        if let type = UTType(filenameExtension: ext)?.preferredMIMEType?.lowercased(), FileRef.isMIMETypeString(type) { return type }
        return "application/octet-stream"
    }

    /// A name a recipient can show and save as it is (protocol §9 `file`).
    static func fileName(_ raw: String) -> String {
        var name = MessageText.sanitized(raw).map { "/\\:\n".contains($0) ? "-" : $0 }.reduce(into: "") { $0.append($1) }
        name = name.trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.unicodeScalars.count > MessagesRules.maxFileNameScalars {
            // The extension is kept: it is how the other phone knows what opens it. One that leaves
            // no room for a name before it is none: the whole name is cut.
            let ext = (name as NSString).pathExtension
            let room = MessagesRules.maxFileNameScalars - ext.unicodeScalars.count - 1
            let end = ext.isEmpty || room < 1 ? "" : "." + ext
            let keep = end.isEmpty ? MessagesRules.maxFileNameScalars : room
            name = String(String.UnicodeScalarView(name.unicodeScalars.prefix(keep))) + end
        }
        return name.isEmpty ? "File" : name
    }

    // MARK: Helpers

    /// 32 random hex characters and the extension (storage S12.2).
    static func name(_ ext: String) -> String {
        Hex.encode(Crypto.random32().prefix(16)) + (ext.isEmpty ? "" : "." + ext)
    }

    static func size(of url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }
}
