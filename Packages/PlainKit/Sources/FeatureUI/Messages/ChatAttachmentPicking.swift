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
/// item has its place in the tray at once (`onPlaces`); it is copied into a folder of Plain's own
/// (the pickers delete theirs), then given a small picture, its shape and a video's length, all off
/// the main thread, and fills its place (`onRead`).
final class ChatAttachmentPicking: NSObject {
    /// A place for each item, in the order picked, before any of it is read.
    var onPlaces: ([ChatAttachmentDraft]) -> Void = { _ in }
    /// How far an item has come from the library (iCloud), 0 to 1.
    var onProgress: (UUID, Double) -> Void = { _, _ in }
    /// An item is here, with its picture ready to draw: it fills the place of the same id.
    var onRead: (ChatAttachmentDraft, UIImage?) -> Void = { _, _ in }
    /// An item can't be sent: its place goes.
    var onLeftOut: (UUID) -> Void = { _ in }
    /// The picker is off the screen, or there was none.
    var onClosed: () -> Void = {}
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

    /// One picked item: what is known of it before it is read, and how to read it.
    private struct Pick {
        var kind: ChatAttachmentDraft.Kind
        var name = ""
        var read: @Sendable (PickLoad) async throws(PickRefusal) -> ChatAttachmentDraft
    }

    /// The items on their way in, by their place. One whose place went is not here: what it
    /// brings is deleted, with nothing said.
    private var loads: [UUID: PickLoad] = [:]

    isolated deinit {
        for load in loads.values { load.cancel() }
    }

    /// Every item's place first, then each item as it arrives: a photo never waits for the video
    /// picked before it.
    private func begin(_ picks: [Pick], refused: String? = nil) {
        let places = picks.map { pick in
            let id = UUID()
            return ChatAttachmentDraft(
                id: id, kind: pick.kind, file: Self.folder.appending(path: id.uuidString).appending(path: "reading"), name: pick.name,
                isReading: true
            )
        }
        for place in places { loads[place.id] = PickLoad() }
        onPlaces(places)
        var said = refused != nil
        if let refused { onRefused(refused) }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesPick)
        var left = places.count
        for (place, pick) in zip(places, picks) {
            let id = place.id
            // The tray had no room for it.
            guard let load = loads[id] else {
                left -= 1
                continue
            }
            load.onProgress = { [weak self] done in
                Task { @MainActor in
                    guard let self, self.loads[id] != nil else { return }
                    self.onProgress(id, done)
                }
            }
            let read = pick.read
            let work = Task.detached(priority: .userInitiated) { () -> (Result<ChatAttachmentDraft, PickRefusal>, UIImage?) in
                do throws(PickRefusal) {
                    var draft = try await read(load)
                    draft.id = id
                    return (.success(draft), draft.thumb.flatMap { ChatPictures.decodeSmall($0, maxPixels: FixedChoices.messagesTrayPixels) })
                } catch {
                    return (.failure(error), nil)
                }
            }
            load.onCancel = { work.cancel() }
            Task { [weak self] in
                let (result, picture) = await work.value
                left -= 1
                if left == 0 { Signposts.signposter.endInterval(Signposts.messagesPick, interval) }
                guard let self, self.loads.removeValue(forKey: id) != nil else {
                    if case .success(let draft) = result { Self.discard([draft]) }
                    return
                }
                switch result {
                case .success(let draft):
                    self.onRead(draft, picture)
                case .failure(let refusal):
                    self.onLeftOut(id)
                    // One line for the whole pick, not one for each item.
                    if !said { self.onRefused(refusal.line) }
                    said = true
                }
            }
        }
        if left == 0 { Signposts.signposter.endInterval(Signposts.messagesPick, interval) }
    }

    /// Its place went (its ×, a message that is over): the download stops.
    func cancel(_ id: UUID) {
        loads.removeValue(forKey: id)?.cancel()
    }

    /// Says the picker is gone once it has slid away: a field focused under it stays without its keyboard.
    private func closed(_ picker: UIViewController) {
        guard let coordinator = picker.transitionCoordinator else { return onClosed() }
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.onClosed() }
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

    /// Before this run's first pick: the sweep comes ahead of the pick it runs for.
    nonisolated private static let firstPick = Date()

    /// A day old, and from a run that is over: what this run picked may still wait in a tray, in
    /// any chat or window, however long ago it was.
    nonisolated static func isLeftOver(_ date: Date, now: Date = Date(), firstPick: Date) -> Bool {
        date < firstPick && now.timeIntervalSince(date) > 86_400
    }

    /// Copies from earlier picks that were never sent go.
    nonisolated static func sweepOldCopies() {
        let firstPick = firstPick
        Task.detached(priority: .background) {
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
                let url = folder.appending(path: name)
                let date = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
                if isLeftOver(date, firstPick: firstPick) { try? fm.removeItem(at: url) }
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
            try? FileManager.default.removeItem(at: folder)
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
            kCGImageSourceThumbnailMaxPixelSize: FixedChoices.messagesTrayPixels,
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
        generator.maximumSize = CGSize(width: FixedChoices.messagesTrayPixels, height: FixedChoices.messagesTrayPixels)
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

    /// A video no size could make fit is refused where it is picked, not after minutes of work.
    nonisolated static func sendable(_ draft: ChatAttachmentDraft) throws(PickRefusal) -> ChatAttachmentDraft {
        guard draft.kind == .video, !VideoFit.canSend(seconds: draft.durationSeconds, bytes: draft.byteSize) else { return draft }
        discard([draft])
        throw PickRefusal(line: MessagesWording.fileTooLarge)
    }

    /// A file the server can never take: refused at the pick, with one line.
    nonisolated static func fits(_ bytes: Int64) -> Bool { bytes <= Int64(FixedChoices.messagesVideoMaxBytes) - FixedChoices.messagesSealingRoom }
}

/// Why an item was left out, in the words shown.
nonisolated struct PickRefusal: Error, Equatable { var line: String }

/// One item on its way in from the library: how far it has come, and its cancel. Used from the
/// loader's threads and the main one.
nonisolated final class PickLoad: @unchecked Sendable {
    private let lock = NSLock()
    private var progress: Progress?
    private var watch: NSKeyValueObservation?
    private var told = 0.0
    private var cancelled = false
    /// Set before the load starts.
    var onProgress: (@Sendable (Double) -> Void)?
    /// Stops what reads it. Set on the main thread, where `cancel` is called too.
    var onCancel: (@Sendable () -> Void)?

    /// Its place went: each step of the reading asks before it starts.
    var isCancelled: Bool { lock.withLock { cancelled } }

    /// Follows the system's own progress, told in steps of a hundredth at least.
    func follow(_ progress: Progress) {
        let watch = progress.observe(\.fractionCompleted) { [weak self] progress, _ in self?.moved(to: progress.fractionCompleted) }
        let late = lock.withLock {
            guard !cancelled else { return true }
            self.progress = progress
            self.watch = watch
            return false
        }
        guard late else { return }
        watch.invalidate()
        progress.cancel()
    }

    private func moved(to done: Double) {
        let tell = lock.withLock {
            guard !cancelled, done - told >= 0.01 else { return false }
            told = done
            return true
        }
        if tell { onProgress?(done) }
    }

    func cancel() {
        let (running, watch) = lock.withLock {
            cancelled = true
            defer { (self.progress, self.watch) = (nil, nil) }
            return (self.progress, self.watch)
        }
        // Outside the lock: a progress that moves right now holds its own and wants this one.
        watch?.invalidate()
        running?.cancel()
        onCancel?()
    }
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
        begin(results.map { Self.pick($0.itemProvider) })
        closed(picker)
    }
}

// MARK: Paste and drop

/// Item providers are safe to use from any thread; Swift does not know it.
nonisolated struct ItemProviders: @unchecked Sendable { let list: [NSItemProvider] }
private nonisolated struct OneProvider: @unchecked Sendable { let provider: NSItemProvider }

extension ChatAttachmentPicking {
    /// A photo or a video: what the photo picker hands over, and so what Paste and a drop attach.
    /// Anything else on the pasteboard is left to the text system.
    nonisolated static func isMedia(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) || provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
    }

    /// Photos and videos pasted or dropped on the composer (`source`: "paste" or "drop") go the
    /// picker's way: a place each, then read. No more than `limit` are taken; the rest are refused
    /// with the picker's line.
    func take(_ providers: [NSItemProvider], limit: Int, source: String) {
        let media = providers.filter(Self.isMedia)
        guard !media.isEmpty else { return }
        Signposts.signposter.emitEvent(Signposts.messagesAttach, "\(source)")
        Self.sweepOldCopies()
        guard limit > 0 else { return onRefused(MessagesWording.tooMany) }
        begin(media.prefix(limit).map(Self.pick), refused: media.count > limit ? MessagesWording.tooMany : nil)
        onClosed()
    }

    nonisolated private static func isVideo(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
    }

    private static func pick(_ provider: NSItemProvider) -> Pick {
        let one = OneProvider(provider: provider)
        return Pick(kind: isVideo(provider) ? .video : .photo) { (load) async throws(PickRefusal) in try await mediaDraft(from: one.provider, load: load) }
    }

    /// A provider's photo or video as a draft.
    nonisolated static func mediaDraft(from provider: NSItemProvider, load: PickLoad = PickLoad()) async throws(PickRefusal) -> ChatAttachmentDraft {
        let video = isVideo(provider)
        var kept: URL? = await withCheckedContinuation { continuation in
            // The provider's file lives only inside the handler: copied there.
            load.follow(provider.loadFileRepresentation(forTypeIdentifier: (video ? UTType.movie : .image).identifier) { url, _ in
                continuation.resume(returning: load.isCancelled ? nil : url.flatMap { Self.keep($0) })
            })
        }
        if kept == nil, !video, !load.isCancelled { kept = await imageData(from: provider, load: load) }
        guard let kept else { throw PickRefusal(line: MessagesWording.couldNotRead) }
        guard !load.isCancelled, let draft = video ? await videoDraft(kept) : await PhotoReading.shared.draft(kept) else {
            try? FileManager.default.removeItem(at: kept.deletingLastPathComponent())
            throw PickRefusal(line: MessagesWording.couldNotRead)
        }
        return try sendable(draft)
    }

    /// Photos are decoded one at a time: ten large ones at once would take the memory of ten.
    private actor PhotoReading {
        static let shared = PhotoReading()
        func draft(_ file: URL) -> ChatAttachmentDraft? { ChatAttachmentPicking.photoDraft(file) }
    }

    /// A pasted picture that comes as data only (no file): written once, under its own type's name.
    private nonisolated static func imageData(from provider: NSItemProvider, load: PickLoad) async -> URL? {
        guard let identifier = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) else { return nil }
        let data: Data? = await withCheckedContinuation { continuation in
            load.follow(provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in continuation.resume(returning: data) })
        }
        guard !load.isCancelled, let data, !data.isEmpty, let folder = newFolder() else { return nil }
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
            // The camera's own file goes with the camera: moved now, which copies nothing.
            let kept = Self.keep(movie, move: true)
            begin([Pick(kind: .video) { (_) async throws(PickRefusal) in
                guard let kept else { throw PickRefusal(line: MessagesWording.couldNotRead) }
                guard let draft = await Self.videoDraft(kept) else {
                    try? FileManager.default.removeItem(at: kept.deletingLastPathComponent())
                    throw PickRefusal(line: MessagesWording.couldNotRead)
                }
                return try Self.sendable(draft)
            }])
        } else if let image = info[.originalImage] as? UIImage {
            begin([Pick(kind: .photo) { (_) async throws(PickRefusal) in
                // Written once as JPEG here (the engine makes the sent size from it).
                guard let data = image.jpegData(compressionQuality: 0.92), let folder = Self.newFolder() else {
                    throw PickRefusal(line: MessagesWording.couldNotRead)
                }
                let file = folder.appending(path: "Photo.jpg")
                guard (try? data.write(to: file)) != nil, let draft = Self.photoDraft(file) else {
                    try? FileManager.default.removeItem(at: folder)
                    throw PickRefusal(line: MessagesWording.couldNotRead)
                }
                return draft
            }])
        }
        closed(picker)
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }
}

// MARK: Files

extension ChatAttachmentPicking: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        takeFiles(urls, from: controller)
    }

    func takeFiles(_ urls: [URL], from picker: UIViewController? = nil) {
        guard !urls.isEmpty else { return }
        begin(urls.map { url in
            // Its type's name says what it is until its content does.
            let kind: ChatAttachmentDraft.Kind = switch Self.mediaKind(of: url) {
            case .video: .video
            case .photo: .photo
            case nil: .file
            }
            return Pick(kind: kind, name: url.lastPathComponent) { (_) async throws(PickRefusal) in try await Self.draft(ofFile: url) }
        })
        if let picker { closed(picker) } else { onClosed() }
    }

    /// A picked file as a draft: a photo or a video as what it is (the photo picker's way), the
    /// rest as files. A video is made smaller before it goes, so only its source's own limit holds
    /// here; everything else must fit as it is.
    nonisolated static func draft(ofFile url: URL) async throws(PickRefusal) -> ChatAttachmentDraft {
        let bytes = size(of: url)
        guard fits(bytes) || (mediaKind(of: url) == .video && bytes <= FixedChoices.messagesVideoSourceMaxBytes) else {
            throw PickRefusal(line: MessagesWording.fileTooLarge)
        }
        // A copy the picker made for Plain: moved, not copied again.
        guard let kept = keep(url, move: true) ?? keep(url) else { throw PickRefusal(line: MessagesWording.couldNotRead) }
        if let media = await mediaDraft(ofFile: kept) { return try sendable(media) }
        guard fits(bytes) else {
            try? FileManager.default.removeItem(at: kept.deletingLastPathComponent())
            throw PickRefusal(line: MessagesWording.fileTooLarge)
        }
        return fileDraft(kept)
    }

    #if DEBUG
    /// `-PlainPickFiles`: Files hands over a video (`upright`: an upright one; `photo`: a photo; `all`: a photo and a PDF too; `mixed`: five, both videos among them) at once, in place of the
    /// system's picker, which runs out of process where a test can't pick.
    private static var picksForTests: (() async -> [URL])? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "-PlainPickFiles") else { return nil }
        let what = at + 1 < arguments.count ? arguments[at + 1] : ""
        return {
            await Task.detached {
                // Copies: a pick is moved into Plain's folder.
                let photo = FixtureMedia.photo(seed: 3, aspect: 1.5, name: "picked"), document = FixtureMedia.document(named: "Picked.pdf")
                let picks: [URL?] = switch what {
                case "photo": [photo]
                case "all": [await FixtureMedia.video(), photo, document]
                case "mixed": [
                    await FixtureMedia.video(upright: true), photo, await FixtureMedia.video(),
                    FixtureMedia.photo(seed: 1, aspect: 0.75, name: "picked-upright"), document,
                ]
                default: [await FixtureMedia.video(upright: what == "upright")]
                }
                return picks.compactMap { $0.flatMap { ChatAttachmentPicking.keep($0) } }
            }.value
        }
    }
    #endif
}
#endif
