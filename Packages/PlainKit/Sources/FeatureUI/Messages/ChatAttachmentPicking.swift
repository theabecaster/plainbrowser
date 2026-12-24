#if os(iOS)
import AVFoundation
import BrowserCore
import ImageIO
import PerfSignposts
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// The composer's ways in. The + menu: the system photo picker (no photo-library
/// permission: it runs out of process and hands over copies), the camera, and Files. Photos and
/// videos pasted into the field or dropped on the composer come in here too (`take`). Every picked
/// item is copied into a folder of Plain's own first (the pickers delete theirs), then given a
/// small picture, its shape and a video's length, all off the main thread.
final class ChatAttachmentPicking: NSObject {
    /// Items ready for the tray, in the order picked.
    var onPicked: ([ChatAttachmentDraft]) -> Void = { _ in }
    /// One line saying why an item was left out ("Files up to 100 MB can be sent.").
    var onRefused: (String) -> Void = { _ in }

    /// Where picked copies wait for the send (`tmp/`, so iOS may clear it; a send copies them
    /// into the engine's own folder before it returns).
    nonisolated static var folder: URL { FileManager.default.temporaryDirectory.appending(path: "MessagesPicked", directoryHint: .isDirectory) }

    func present(_ source: ComposerAttachSource, limit: Int, from controller: UIViewController) {
        Signposts.signposter.emitEvent(Signposts.messagesAttach, "\(source.rawValue)")
        Self.sweepOldCopies()
        switch source {
        case .photos:
            guard limit > 0 else { return onRefused(MessagesWording.tooMany) }
            // No `photoLibrary`: the picker returns copies only, and Plain never asks for the library.
            var configuration = PHPickerConfiguration()
            configuration.filter = .any(of: [.images, .videos])
            configuration.selectionLimit = limit
            configuration.selection = .ordered
            configuration.preferredAssetRepresentationMode = .current
            let picker = PHPickerViewController(configuration: configuration)
            picker.delegate = self
            controller.present(picker, animated: true)
        case .camera:
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else { return }
            guard limit > 0 else { return onRefused(MessagesWording.tooMany) }
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
            picker.videoQuality = .typeHigh
            picker.delegate = self
            controller.present(picker, animated: true)
        case .files:
            #if DEBUG
            if let picks = Self.picksForTests {
                Task { [weak self] in self?.takeFiles(await picks()) }
                return
            }
            #endif
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            picker.allowsMultipleSelection = true
            picker.delegate = self
            controller.present(picker, animated: true)
        }
    }

    // MARK: Making drafts (off the main thread)

    /// `stillWanted` is asked when the work ends: false (the message went, an edit began, the
    /// conversation closed) and the copies are deleted, with nothing said.
    private func finish(
        stillWanted: @escaping () -> Bool = { true },
        _ work: @escaping @Sendable () async -> (drafts: [ChatAttachmentDraft], refused: String?)
    ) {
        let interval = Signposts.signposter.beginInterval(Signposts.messagesPick)
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { await work() }.value
            Signposts.signposter.endInterval(Signposts.messagesPick, interval)
            guard self != nil, stillWanted() else { return Self.discard(result.drafts) }
            if let refused = result.refused { self?.onRefused(refused) }
            if !result.drafts.isEmpty { self?.onPicked(result.drafts) }
        }
    }

    /// Copies that will never be sent go, off the main thread.
    nonisolated static func discard(_ drafts: [ChatAttachmentDraft]) {
        guard !drafts.isEmpty else { return }
        Task.detached(priority: .background) {
            for draft in drafts { try? FileManager.default.removeItem(at: draft.file.deletingLastPathComponent()) }
        }
    }

    /// A fresh folder for one picked item, under `folder`.
    nonisolated static func newFolder() -> URL? {
        let url = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        return (try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) == nil ? nil : url
    }

    /// Copies from earlier picks that were never sent (a day old) go.
    nonisolated static func sweepOldCopies() {
        Task.detached(priority: .background) {
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
                let url = folder.appending(path: name)
                let date = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
                if Date().timeIntervalSince(date) > 86_400 { try? fm.removeItem(at: url) }
            }
        }
    }

    /// Moves or copies `source` into a new folder of its own, keeping its name.
    nonisolated static func keep(_ source: URL, name: String? = nil, move: Bool = false) -> URL? {
        guard let folder = newFolder() else { return nil }
        let target = folder.appending(path: name ?? source.lastPathComponent)
        do {
            if move { try FileManager.default.moveItem(at: source, to: target) } else { try FileManager.default.copyItem(at: source, to: target) }
            return target
        } catch {
            return nil
        }
    }

    nonisolated static func size(of url: URL) -> Int64 {
        Int64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0)
    }

    /// A photo's draft: its shape (upright) and a small picture for the tray and the bubble.
    nonisolated static func photoDraft(_ file: URL) -> ChatAttachmentDraft? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256,
        ] as CFDictionary
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options), small.width > 0, small.height > 0 else { return nil }
        let type = (CGImageSourceGetType(source) as String?) ?? UTType.image.identifier
        return ChatAttachmentDraft(
            kind: .photo, file: file, name: file.lastPathComponent, typeIdentifier: type, thumb: jpeg(small),
            aspect: Double(small.width) / Double(small.height), byteSize: size(of: file)
        )
    }

    nonisolated static func videoDraft(_ file: URL) async -> ChatAttachmentDraft? {
        let asset = AVURLAsset(url: file)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform)
        else { return nil }
        let shown = natural.applying(transform)
        let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 256, height: 256)
        let frame = try? await generator.image(at: .zero).image
        return ChatAttachmentDraft(
            kind: .video, file: file, name: file.lastPathComponent, typeIdentifier: UTType.movie.identifier, thumb: frame.flatMap(jpeg),
            aspect: abs(shown.height) > 0 ? abs(shown.width) / abs(shown.height) : 1, durationSeconds: seconds.isFinite ? seconds : nil,
            byteSize: size(of: file)
        )
    }

    /// What a file is by its type: a picture, a video, or neither (nothing is read).
    nonisolated static func mediaKind(of file: URL) -> ChatMedia.Kind? {
        guard let type = UTType(filenameExtension: file.pathExtension) else { return nil }
        if type.conforms(to: .movie) { return .video }
        return type.conforms(to: .image) ? .photo : nil
    }

    /// A file as the photo or video it really is, by its content: nil for one Plain can't show, or
    /// that is more than one still picture (an animated GIF, a scan of many pages), or a picture
    /// whose makings would be lost (RAW, Photoshop). Those stay files.
    nonisolated static func mediaDraft(ofFile file: URL) async -> ChatAttachmentDraft? {
        switch mediaKind(of: file) {
        case .video:
            guard (try? await AVURLAsset(url: file).load(.isPlayable)) == true else { return nil }
            return await videoDraft(file)
        case .photo:
            guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) == 1, let type = (CGImageSourceGetType(source) as String?).flatMap({ UTType($0) }),
                  type.conforms(to: .image), !type.conforms(to: .rawImage), type.identifier != "com.adobe.photoshop-image"
            else { return nil }
            return photoDraft(file)
        case nil:
            return nil
        }
    }

    nonisolated static func fileDraft(_ file: URL) -> ChatAttachmentDraft {
        ChatAttachmentDraft(
            kind: .file, file: file, name: file.lastPathComponent, typeIdentifier: UTType(filenameExtension: file.pathExtension)?.identifier,
            byteSize: size(of: file)
        )
    }

    nonisolated static func jpeg(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }

    /// A file the server can never take: refused at the pick, with one line.
    nonisolated static func fits(_ bytes: Int64) -> Bool { bytes <= Int64(FixedChoices.messagesVideoMaxBytes) - 65_536 }
}

extension ChatFile {
    /// This file as the viewer's photo or video, read off the main thread; nil when Plain can't
    /// show it (`mediaDraft`).
    nonisolated func shown(in message: UUID) async -> ChatMedia? {
        guard let file else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let draft = await ChatAttachmentPicking.mediaDraft(ofFile: file) else { return nil }
            return ChatMedia(
                id: "\(message.uuidString)/0", index: 0, kind: draft.kind == .video ? .video : .photo, aspect: draft.aspect ?? 1,
                thumb: draft.thumb, file: file, durationSeconds: draft.durationSeconds
            )
        }.value
    }
}

// MARK: Photos

extension ChatAttachmentPicking: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { return }
        let providers = ItemProviders(list: results.map(\.itemProvider))
        finish { await Self.mediaDrafts(from: providers.list) }
    }
}

// MARK: Paste and drop

/// Item providers are safe to use from any thread; Swift does not know it.
nonisolated struct ItemProviders: @unchecked Sendable { let list: [NSItemProvider] }

extension ChatAttachmentPicking {
    /// A photo or a video: what the photo picker hands over, and so what Paste and a drop attach.
    /// Anything else on the pasteboard is left to the text system.
    nonisolated static func isMedia(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) || provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
    }

    /// Photos and videos pasted or dropped on the composer (`source`: "paste" or "drop") go the
    /// picker's way: copied, given their small picture off the main thread, then handed to
    /// `onPicked`. No more than `limit` are read; the rest are refused with the picker's line.
    /// `stillWanted` is asked once they are ready: the paste was for the message being written
    /// then, so a message sent or an edit begun meanwhile drops them quietly.
    func take(_ providers: [NSItemProvider], limit: Int, source: String, stillWanted: @escaping () -> Bool = { true }) {
        let media = providers.filter(Self.isMedia)
        guard !media.isEmpty else { return }
        Signposts.signposter.emitEvent(Signposts.messagesAttach, "\(source)")
        Self.sweepOldCopies()
        guard limit > 0 else { return onRefused(MessagesWording.tooMany) }
        let taken = ItemProviders(list: Array(media.prefix(limit)))
        let cut = media.count > limit
        finish(stillWanted: stillWanted) {
            let made = await Self.mediaDrafts(from: taken.list)
            return (made.drafts, made.refused ?? (cut ? MessagesWording.tooMany : nil))
        }
    }

    /// Each provider's photo or video as a draft, in order. One that can't be read is left out,
    /// with the line that says so.
    nonisolated static func mediaDrafts(from providers: [NSItemProvider]) async -> (drafts: [ChatAttachmentDraft], refused: String?) {
        var drafts: [ChatAttachmentDraft] = []
        var refused: String?
        for provider in providers {
            let video = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
            let type = video ? UTType.movie.identifier : UTType.image.identifier
            var kept: URL? = await withCheckedContinuation { continuation in
                // The provider's file lives only inside the handler: copied there.
                _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                    continuation.resume(returning: url.flatMap { Self.keep($0) })
                }
            }
            if kept == nil, !video { kept = await imageData(from: provider) }
            guard let kept else {
                refused = MessagesWording.couldNotRead
                continue
            }
            let draft = video ? await Self.videoDraft(kept) : Self.photoDraft(kept)
            if let draft {
                drafts.append(draft)
            } else {
                refused = MessagesWording.couldNotRead
                try? FileManager.default.removeItem(at: kept.deletingLastPathComponent())
            }
        }
        return (drafts, refused)
    }

    /// A pasted picture that comes as data only (no file): written once, under its own type's name.
    private nonisolated static func imageData(from provider: NSItemProvider) async -> URL? {
        guard let identifier = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) else { return nil }
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in continuation.resume(returning: data) }
        }
        guard let data, !data.isEmpty, let folder = newFolder() else { return nil }
        let file = folder.appending(path: "Image").appendingPathExtension(UTType(identifier)?.preferredFilenameExtension ?? "jpg")
        guard (try? data.write(to: file)) != nil else {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
        return file
    }

    /// The words of what was pasted beside photos (a line of text, a link), for the field.
    nonisolated static func words(from providers: [NSItemProvider]) async -> String {
        var parts: [String] = []
        for provider in providers {
            var text: String?
            // The plain text's own bytes first: the pasteboard hands them over at once.
            if let plain = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .plainText) == true }) {
                text = await withCheckedContinuation { continuation in
                    _ = provider.loadDataRepresentation(forTypeIdentifier: plain) { data, _ in
                        let wide = UTType(plain)?.conforms(to: .utf16PlainText) == true || UTType(plain)?.conforms(to: .utf16ExternalPlainText) == true
                        continuation.resume(returning: data.flatMap { String(data: $0, encoding: wide ? .utf16 : .utf8) })
                    }
                }
            }
            if text == nil, provider.canLoadObject(ofClass: String.self) {
                text = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: String.self) { text, _ in continuation.resume(returning: text) }
                }
            }
            if text == nil, provider.canLoadObject(ofClass: URL.self) {
                text = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url?.absoluteString) }
                }
            }
            if let text, !text.isEmpty { parts.append(text) }
        }
        return parts.joined(separator: "\n")
    }
}

// MARK: Camera

extension ChatAttachmentPicking: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        if let movie = info[.mediaURL] as? URL {
            let kept = Self.keep(movie)
            finish {
                guard let kept, let draft = await Self.videoDraft(kept) else { return ([], MessagesWording.couldNotRead) }
                return ([draft], nil)
            }
        } else if let image = info[.originalImage] as? UIImage {
            finish {
                // Written once as JPEG here (the engine makes the sent size from it).
                guard let folder = Self.newFolder(), let data = image.jpegData(compressionQuality: 0.92) else { return ([], MessagesWording.couldNotRead) }
                let file = folder.appending(path: "Photo.jpg")
                guard (try? data.write(to: file)) != nil, let draft = Self.photoDraft(file) else { return ([], MessagesWording.couldNotRead) }
                return ([draft], nil)
            }
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }
}

// MARK: Files

extension ChatAttachmentPicking: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        takeFiles(urls)
    }

    func takeFiles(_ urls: [URL]) {
        finish { await Self.drafts(ofFiles: urls) }
    }

    /// Picked files as drafts, in order: a photo or a video as what it is (the photo picker's way),
    /// the rest as files. A video is made smaller before it goes, so only its source's own limit
    /// holds here; everything else must fit as it is.
    nonisolated static func drafts(ofFiles urls: [URL]) async -> (drafts: [ChatAttachmentDraft], refused: String?) {
        var drafts: [ChatAttachmentDraft] = []
        var refused: String?
        for url in urls {
            let bytes = size(of: url)
            guard fits(bytes) || (mediaKind(of: url) == .video && bytes <= FixedChoices.messagesVideoSourceMaxBytes) else {
                refused = MessagesWording.fileTooLarge
                continue
            }
            // A copy the picker made for Plain: moved, not copied again.
            guard let kept = keep(url, move: true) ?? keep(url) else {
                refused = MessagesWording.couldNotRead
                continue
            }
            if let media = await mediaDraft(ofFile: kept) {
                drafts.append(media)
            } else if fits(bytes) {
                drafts.append(fileDraft(kept))
            } else {
                refused = MessagesWording.fileTooLarge
                try? FileManager.default.removeItem(at: kept.deletingLastPathComponent())
            }
        }
        return (drafts, refused)
    }

    #if DEBUG
    /// `-PlainPickFiles`: Files hands over a video (`upright`: an upright one; `all`: a photo and a PDF too) at once, in place of the
    /// system's picker, which runs out of process where a test can't pick.
    private static var picksForTests: (() async -> [URL])? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "-PlainPickFiles") else { return nil }
        let what = at + 1 < arguments.count ? arguments[at + 1] : ""
        return {
            await Task.detached {
                // Copies: a pick is moved into Plain's folder.
                [await FixtureMedia.video(upright: what == "upright"), FixtureMedia.photo(seed: 3, aspect: 1.5, name: "picked"), FixtureMedia.document(named: "Picked.pdf")]
                    .prefix(what == "all" ? 3 : 1).compactMap { $0.flatMap { ChatAttachmentPicking.keep($0) } }
            }.value
        }
    }
    #endif
}
#endif
