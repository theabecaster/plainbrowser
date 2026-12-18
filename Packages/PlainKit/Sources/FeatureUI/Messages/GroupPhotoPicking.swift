#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import PhotosUI
import SwiftUI
import UIKit

// A group's photo in its Info: the picture where a person's would be, and the same way to set it
// as the profile's own (the system's picker or the camera, the crop circle, the stored square:
// `PassportPhoto`, `PhotoCropView`). Any member changes it (docs/decisions.md, "Messages: group
// photos").

/// The group's picture as a button with its menu (Choose Photo, Take Photo, Remove Photo), and
/// the words under it. The picked photo shows at once, dimmed with a spinner while it is sent;
/// it stays only if the group got it.
struct GroupPhotoControl: View {
    let model: any MessagesUIModel
    let summary: ChatSummary
    /// A current member of a group that still takes changes.
    let canEdit: Bool

    /// Info's picture: one step under the Passport's 84, so the gallery's first row shows at
    /// Info's first height (lead, chat-gallery captures-1).
    static let side: CGFloat = 72
    /// Beside the name, in a short container (Info's compact header).
    static let compactSide: CGFloat = 52
    /// A short container: the picture is smaller and its menu is the picture alone (its
    /// "Change Photo" line would take the height the gallery needs).
    var compact = false
    private var side: CGFloat { compact ? Self.compactSide : Self.side }

    @State private var picked: PhotosPickerItem?
    @State private var choosesPhoto = false
    @State private var takesPhoto = false
    @State private var cropping: CropSource?
    /// The changes on their way, kept past this view: Info closed and opened again still waits.
    private var changes: GroupPhotoChanges { GroupPhotoChanges.shared }
    /// The photo on its way to the group.
    private var sending: UIImage? { changes.underway[summary.id] ?? nil }
    /// A change (a photo, or its removal) is on its way: one at a time, the menu waits.
    private var busy: Bool { changes.underway[summary.id] != nil }
    /// How the last change ended, kept with the changes on their way: Info closed and opened
    /// again still says it. A change that could not be sent, or one still on its way; a
    /// local trouble before sending (the picture could not be read) is this view's own.
    private var failed: ChatFailure? {
        if let localFailure { return localFailure }
        if case .failed(let why)? = changes.ended[summary.id] { return why }
        return nil
    }
    private var pending: Bool { changes.ended[summary.id] == .pending && localFailure == nil }
    @State private var localFailure: ChatFailure?
    /// The camera is off for Plain, or restricted.
    @State private var cameraNote: String?
    @State private var work: Task<Void, Never>?

    private var hasPhoto: Bool { ProfilePhotos.shared.file(forGroup: summary.id.uuidString) != nil }

    var body: some View {
        if canEdit {
            VStack(spacing: Spacing.s) {
                // One control: the picture with a camera badge, in place of a second line of words
                // ("Change Photo") between the picture and the name (chat-details-design §4).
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
            // The system's picker: out of process, no permission asked (as the profile's).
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
                // `-PlainMessagesGroupPhoto crop`: Info opens with a made-up photo in the crop
                // circle (the simulator's picker can't be driven by a capture); Choose sends it.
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
                    // The picked photo (or, for a removal, the one that goes), dimmed while the
                    // change is on its way; the group's own picture takes its place under it
                    // once the group has it.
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

    /// The camera on the picture's corner, in the accent with a card ring (as the members' faces): the picture changes.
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

    /// Decodes the picked or taken photo off the main thread, then shows it in the crop circle.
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

    /// The circle's square, made into the stored photo off the main thread, then sent.
    private func finish(_ image: CGImage, crop: CGRect) {
        work?.cancel()
        work = Task {
            let interval = Signposts.signposter.beginInterval(Signposts.messagesGroupPhotoCrop)
            // The preview is decoded there too, never on the main thread.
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

/// A decoded picture, handed from the thread that decoded it to the main one.
private struct Preview: @unchecked Sendable { let image: UIImage? }

/// The group photo changes on their way, by group, with the picture each shows meanwhile (none
/// for a removal). Not a view's own state: a change goes on when Info closes, and Info opened
/// again must not start a second one over it.
@MainActor @Observable
final class GroupPhotoChanges {
    static let shared = GroupPhotoChanges()
    var underway: [UUID: UIImage?] = [:]
    /// How the last change to each group's photo ended, when it did not simply land.
    var ended: [UUID: GroupPhotoResult] = [:]
}

#if DEBUG
/// `-PlainMessagesGroupPhoto <mode>` (Debug builds, with `-PlainMessagesDesign`), for captures and
/// UI tests: `preset` gives the list's first group a made-up photo; `crop` opens Info's crop
/// circle on a made-up photo; `crop-fails` the same, and the send fails as with no network; `crop-pending` the same,
/// and the change is still on its way;
/// `preset-crop` both.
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
