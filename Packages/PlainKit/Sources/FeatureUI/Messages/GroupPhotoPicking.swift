#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import PhotosUI
import SwiftUI
import UIKit

// Any member changes a group's photo (docs/decisions.md, "Messages: group photos").

/// The picked photo shows at once, dimmed with a spinner while it is sent; it stays only if the
/// group got it.
struct GroupPhotoControl: View {
    let model: any MessagesUIModel
    let summary: ChatSummary
    /// A current member of a group that still takes changes.
    let canEdit: Bool

    /// Small enough that the gallery's first row shows at Info's first height.
    static let side: CGFloat = 72
    static let compactSide: CGFloat = 52
    var compact = false
    private var side: CGFloat { compact ? Self.compactSide : Self.side }

    @State private var picked: PhotosPickerItem?
    @State private var choosesPhoto = false
    @State private var takesPhoto = false
    @State private var cropping: CropSource?
    /// Kept past this view: Info closed and opened again still waits.
    private var changes: GroupPhotoChanges { GroupPhotoChanges.shared }
    private var sending: UIImage? { changes.underway[summary.id] ?? nil }
    /// One change at a time (a photo, or its removal): the menu waits.
    private var busy: Bool { changes.underway[summary.id] != nil }
    /// Kept past this view; a trouble before sending (the picture could not be read) is this view's
    /// own.
    private var failed: ChatFailure? {
        if let localFailure { return localFailure }
        if case .failed(let why)? = changes.ended[summary.id] { return why }
        return nil
    }
    private var pending: Bool { changes.ended[summary.id] == .pending && localFailure == nil }
    @State private var localFailure: ChatFailure?
    @State private var cameraNote: String?
    @State private var work: Task<Void, Never>?

    private var hasPhoto: Bool { ProfilePhotos.shared.file(forGroup: summary.id.uuidString) != nil }

    var body: some View {
        if canEdit {
            VStack(spacing: Spacing.s) {
                Menu { menu } label: { picture.overlay(alignment: .bottomTrailing) { badge } }
                    .accessibilityLabel(hasPhoto ? MessagesWording.changeGroupPhoto : MessagesWording.addGroupPhoto)
                    .accessibilityIdentifier("chat.info.photoMenu")
                    .disabled(busy)
                if let line = failed.map(MessagesWording.groupPhotoFailed) ?? (pending ? MessagesWording.groupPhotoPending : cameraNote) {
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .multilineTextAlignment(.center)
                        .transition(.opacity)
                        .accessibilityIdentifier("chat.info.photoFailed")
                }
            }
            .animation(.linear(duration: Motion.crossfadeDuration), value: failed)
            .animation(.linear(duration: Motion.crossfadeDuration), value: pending)
            .animation(.linear(duration: Motion.crossfadeDuration), value: cameraNote)
            // The system's picker: out of process, no permission asked.
            .photosPicker(isPresented: $choosesPhoto, selection: $picked, matching: .images, photoLibrary: .shared())
            .fullScreenCover(isPresented: $takesPhoto) {
                CameraPicker { image in
                    takesPhoto = false
                    prepare(.camera(image))
                } onCancel: {
                    takesPhoto = false
                }
                .ignoresSafeArea()
            }
            .fullScreenCover(item: $cropping) { source in
                PhotoCropView(image: source.image) { crop in
                    cropping = nil
                    finish(source.image, crop: crop)
                } onCancel: {
                    cropping = nil
                }
            }
            .onChange(of: picked) { _, item in
                guard let item else { return }
                picked = nil
                prepare(.library(item))
            }
            .onAppear {
                #if DEBUG
                // Opens with a made-up photo in the crop circle, as a capture can't drive the simulator's picker.
                if GroupPhotoDebug.mode?.hasSuffix("crop") == true || GroupPhotoDebug.mode == "crop-fails" || GroupPhotoDebug.mode == "crop-pending", !GroupPhotoDebug.opened, let image = FixturePhotos.landscape() {
                    GroupPhotoDebug.opened = true
                    cropping = CropSource(image: image)
                }
                #endif
            }
            .onDisappear { work?.cancel() }
        } else {
            ChatAvatar(summary: summary)
                .frame(width: side, height: side)
                .accessibilityHidden(true)
        }
    }

    private var picture: some View {
        ChatAvatar(summary: summary)
            .frame(width: side, height: side)
            .overlay {
                if busy {
                    // The picked photo, or the one that goes, dimmed while the change is on its way.
                    ZStack {
                        if let sending { Image(uiImage: sending).resizable().scaledToFill() }
                        Color.black.opacity(FixedChoices.messagesGroupPhotoSendingDim)
                        ProgressView().tint(.white)
                    }
                    .clipShape(Circle())
                    .transition(.opacity)
                }
            }
            .animation(.linear(duration: Motion.crossfadeDuration), value: busy)
            .contentShape(Circle())
    }

    private var badge: some View {
        let size = (side * 0.36).rounded()
        return Image(systemName: "camera.fill")
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Style.accent, in: Circle())
            .overlay(Circle().stroke(Style.card, lineWidth: 2))
            .opacity(busy ? 0 : 1)
            .animation(.linear(duration: Motion.crossfadeDuration), value: busy)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var menu: some View {
        Button {
            Signposts.signposter.emitEvent(Signposts.messagesGroupPhotoMenu, "choose")
            choosesPhoto = true
        } label: {
            Label(MessagesWording.choosePhoto, glyph: .photo)
        }
        .accessibilityIdentifier("chat.info.choosePhoto")
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            Button {
                Signposts.signposter.emitEvent(Signposts.messagesGroupPhotoMenu, "take")
                takePhoto()
            } label: {
                Label(MessagesWording.takePhoto, glyph: .camera)
            }
            .accessibilityIdentifier("chat.info.takePhoto")
        }
        if hasPhoto {
            Button(role: .destructive) {
                Signposts.signposter.emitEvent(Signposts.messagesGroupPhotoMenu, "remove")
                send(nil, preview: nil)
            } label: {
                Label(MessagesWording.removePhoto, glyph: .delete)
            }
            .accessibilityIdentifier("chat.info.removePhoto")
        }
    }

    /// iOS asks at this tap the first time; after a no, one line says where it is off.
    private func takePhoto() {
        cameraNote = nil
        switch PassportCamera.access {
        case .allowed, .notDetermined: takesPhoto = true
        case .restricted: cameraNote = MessagesWording.cameraRestricted
        case .denied, .servicesOff: cameraNote = MessagesWording.cameraOff
        }
    }

    private enum Source {
        case library(PhotosPickerItem)
        case camera(UIImage)
    }

    private func prepare(_ source: Source) {
        work?.cancel()
        localFailure = nil
        changes.ended[summary.id] = nil
        cameraNote = nil
        work = Task {
            let interval = Signposts.signposter.beginInterval(Signposts.messagesGroupPhotoLoad)
            defer { Signposts.signposter.endInterval(Signposts.messagesGroupPhotoLoad, interval) }
            // The picker or the camera is still going away: the crop circle comes after it.
            let settled = ContinuousClock.now + .seconds(FixedChoices.profilePhotoCoverSettle)
            let image: CGImage?
            switch source {
            case .library(let item):
                guard let data = try? await item.loadTransferable(type: Data.self), !Task.isCancelled else { return }
                image = await Task.detached(priority: .userInitiated) { PassportPhoto.prepare(data) }.value
            case .camera(let taken):
                image = await Task.detached(priority: .userInitiated) { PassportPhoto.prepare(taken) }.value
            }
            guard !Task.isCancelled else { return }
            guard let image else {
                localFailure = .other
                return
            }
            try? await Task.sleep(until: settled)
            guard !Task.isCancelled else { return }
            cropping = CropSource(image: image)
        }
    }

    private func finish(_ image: CGImage, crop: CGRect) {
        work?.cancel()
        work = Task {
            let interval = Signposts.signposter.beginInterval(Signposts.messagesGroupPhotoCrop)
            let made = await Task.detached(priority: .userInitiated) { () -> (jpeg: Data, preview: Preview)? in
                guard let jpeg = PassportPhoto.square(image, crop: crop) else { return nil }
                let decoded = UIImage(data: jpeg)
                return (jpeg, Preview(image: decoded?.preparingForDisplay() ?? decoded))
            }.value
            Signposts.signposter.endInterval(Signposts.messagesGroupPhotoCrop, interval)
            guard !Task.isCancelled, let made else { return }
            send(made.jpeg, preview: made.preview.image)
        }
    }

    private func send(_ jpeg: Data?, preview: UIImage?) {
        localFailure = nil
        changes.ended[summary.id] = nil
        cameraNote = nil
        guard !busy else { return }
        // A photo still being made ready gives way to this change.
        work?.cancel()
        cropping = nil
        let model = model, conversation = summary.id, changes = changes
        changes.underway[conversation] = .some(preview)
        // Not the view's own task: the change goes on if the sheet closes meanwhile.
        Task { @MainActor in
            let interval = Signposts.signposter.beginInterval(Signposts.messagesGroupPhotoSet)
            let result = await model.setPhoto(jpeg, for: conversation)
            Signposts.signposter.endInterval(Signposts.messagesGroupPhotoSet, interval)
            changes.underway[conversation] = nil
            switch result {
            case .changed: changes.ended[conversation] = nil
            case .pending, .failed: changes.ended[conversation] = result
            }
        }
    }
}

private struct Preview: @unchecked Sendable { let image: UIImage? }

/// The group photo changes on their way, by group, with the picture each shows meanwhile (none for
/// a removal). Not a view's own state: Info opened again must not start a second change over one.
@MainActor @Observable
final class GroupPhotoChanges {
    static let shared = GroupPhotoChanges()
    var underway: [UUID: UIImage?] = [:]
    /// How the last change to each group's photo ended, when it did not simply land.
    var ended: [UUID: GroupPhotoResult] = [:]
}

#if DEBUG
/// `-PlainMessagesGroupPhoto <mode>` (Debug builds, with `-PlainMessagesDesign`), for captures and
/// UI tests: `preset` gives the list's first group a made-up photo; `crop` opens Info's crop circle
/// on one; `crop-fails` the same, and the send fails as with no network; `crop-pending` the same,
/// and the change is still on its way; `preset-crop` both.
enum GroupPhotoDebug {
    static var mode: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainMessagesGroupPhoto"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    @MainActor static var opened = false
}
#endif
#endif
