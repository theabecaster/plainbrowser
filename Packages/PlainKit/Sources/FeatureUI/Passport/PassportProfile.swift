#if os(iOS)
import AVFoundation
import BrowserCore
import DesignSystem
import ImageIO
import Messages
import PerfSignposts
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Profile

/// The name and photo friends see (docs/messages-protocol.md §9, `profile`). Both optional; the
/// handle is who you are without them. The photo goes to friends end-to-end encrypted, and every
/// phone of the account shows it (docs/decisions.md, "Messages: profile photos").
struct ProfileEditView: View {
    /// The row's and the screen's name: what can be set here (review M26: "Name" while no photo
    /// could be set).
    static var title: String { FixedChoices.profilePhotoToFriends ? String(localized: "Name and Photo") : String(localized: "Name") }

    #if DEBUG
    /// `-PlainPassport profile-crop`: a photo the screen opens in the crop circle.
    @MainActor static var debugCrop: CGImage?
    #endif

    @Bindable var coordinator: PassportCoordinator
    @State private var name = ""
    @State private var photo: Data?
    @State private var picked: PhotosPickerItem?
    @State private var choosesPhoto = false
    @State private var takesPhoto = false
    /// The photo in the crop circle, once decoded.
    @State private var cropping: CropSource?
    /// The cropped photo while the crop is still leaving: it lands on the avatar once the crop
    /// has gone, so its crossfade is seen (under the leaving crop it was over before it showed).
    @State private var landing: Data?
    @State private var isCropLeaving = false
    @State private var isLoaded = false
    @State private var photoLoad: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private var profile: MessagesProfile { coordinator.service.profile }
    private var hasChanges: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines) != profile.name || photo != profile.photoJPEG
    }
    private var offersPhoto: Bool { FixedChoices.profilePhotoToFriends }

    var body: some View {
        List {
            Section {
                VStack(spacing: Spacing.m) {
                    if offersPhoto {
                        // The picture itself opens the menu too, as in Contacts.
                        Menu { photoMenu } label: { avatar }
                            .accessibilityLabel(photo == nil ? "Add Photo" : "Change Photo")
                            .accessibilityIdentifier("profilePhotoAvatar")
                        Menu { photoMenu } label: {
                            Text(photo == nil ? "Add Photo" : "Change Photo").font(.body.weight(.medium)).foregroundStyle(Style.accent)
                        }
                        .accessibilityIdentifier("profilePhotoMenu")
                    } else {
                        avatar
                        if photo != nil {
                            // A photo set before photos went to friends can still be removed.
                            Button("Remove Photo", action: removePhoto)
                                .font(.body.weight(.medium))
                                .foregroundStyle(Style.accent)
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("profileRemovePhoto")
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            Section {
                TextField("Name", text: $name)
                    .textContentType(.name)
                    // Return is Save when there is something to save; otherwise it closes the keyboard.
                    .submitLabel(.done)
                    .onSubmit { if hasChanges { save() } }
                    .onChange(of: name) { _, typed in
                        if typed.count > FixedChoices.profileNameMax { name = String(typed.prefix(FixedChoices.profileNameMax)) }
                    }
                    .accessibilityIdentifier("profileName")
            } footer: {
                if let line = coordinator.home.profileFailure?.line {
                    Text(line).foregroundStyle(Style.inkSecondary)
                } else if offersPhoto {
                    Text("Friends see your name and photo.").foregroundStyle(Style.inkSecondary)
                }
            }
            .paperRows()
        }
        .tint(Style.ink)
        .paperSheet()
        .sheetTitle(Self.title) {
            Button { dismiss() } label: { Label("Back", systemImage: "chevron.backward").labelStyle(.iconOnly) }
                .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
        } trailing: {
            Button("Save", action: save)
            .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
            .disabled(!hasChanges || coordinator.home.isSavingProfile)
            .accessibilityIdentifier("profileSave")
        }
        // The system's picker: it runs out of process and asks for no permission (Plain never
        // carries the Photos usage string: WebKit would turn its page scripts off).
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
        .fullScreenCover(item: $cropping, onDismiss: land) { source in
            PhotoCropView(image: source.image) { crop in
                isCropLeaving = true
                cropping = nil
                finish(source.image, crop: crop)
            } onCancel: {
                cropping = nil
            }
        }
        .onAppear {
            guard !isLoaded else { return }
            isLoaded = true
            name = profile.name
            photo = profile.photoJPEG
            #if DEBUG
            if let image = Self.debugCrop {
                Self.debugCrop = nil
                cropping = CropSource(image: image)
            }
            #endif
        }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            prepare(.library(item))
        }
    }

    private var avatar: some View {
        PassportAvatar(photo: photo, name: name.isEmpty ? (coordinator.home.handle ?? "") : name, size: 96)
    }

    @ViewBuilder private var photoMenu: some View {
        Button {
            Signposts.signposter.emitEvent(Signposts.passportPhotoMenu, "choose")
            choosesPhoto = true
        } label: {
            Label(String(localized: "Choose Photo"), glyph: .photo)
        }
        .accessibilityIdentifier("profileChoosePhoto")
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            Button {
                Signposts.signposter.emitEvent(Signposts.passportPhotoMenu, "take")
                takePhoto()
            } label: {
                Label(String(localized: "Take Photo"), glyph: .camera)
            }
            .accessibilityIdentifier("profileTakePhoto")
        }
        if photo != nil {
            Button(role: .destructive) {
                Signposts.signposter.emitEvent(Signposts.passportPhotoMenu, "remove")
                removePhoto()
            } label: {
                Label(String(localized: "Remove Photo"), glyph: .delete)
            }
            .accessibilityIdentifier("profileRemovePhoto")
        }
    }

    /// iOS asks at this tap the first time; after a no, one line with Settings (the tap is the
    /// user's own, docs/ui-reference.md "Switched-off features").
    private func takePhoto() {
        switch PassportCamera.access {
        case .allowed, .notDetermined: takesPhoto = true
        case .restricted: coordinator.show(PassportToast(message: String(localized: "Camera is restricted")))
        case .denied, .servicesOff: coordinator.show(PassportToast(message: String(localized: "Camera is off for Plain"), opensSettings: true))
        }
    }

    private func removePhoto() {
        // A photo still loading must not come back after this.
        photoLoad?.cancel()
        photo = nil
    }

    /// Decodes the picked or taken photo off the main thread, then shows it in the crop circle.
    private func prepare(_ source: PhotoSource) {
        photoLoad?.cancel()
        // Only the newest pick's photo is shown: an older load that finishes late is dropped.
        photoLoad = Task {
            let interval = Signposts.signposter.beginInterval(Signposts.passportPhotoLoad)
            defer { Signposts.signposter.endInterval(Signposts.passportPhotoLoad, interval) }
            // The picker or the camera is still going away: the crop circle is presented after it.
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
                coordinator.show(PassportToast(message: String(localized: "Can't open this photo")))
                return
            }
            try? await Task.sleep(until: settled)
            guard !Task.isCancelled else { return }
            cropping = CropSource(image: image)
        }
    }

    /// The circle's square, made into the stored photo off the main thread.
    private func finish(_ image: CGImage, crop: CGRect) {
        photoLoad?.cancel()
        photoLoad = Task {
            let interval = Signposts.signposter.beginInterval(Signposts.passportPhotoCrop)
            defer { Signposts.signposter.endInterval(Signposts.passportPhotoCrop, interval) }
            let square = await Task.detached(priority: .userInitiated) { PassportPhoto.square(image, crop: crop) }.value
            guard !Task.isCancelled, let square else { return }
            if cropping == nil, landing == nil, !isCropLeaving { photo = square } else { landing = square }
        }
    }

    /// The crop has gone: the photo it made lands now.
    private func land() {
        isCropLeaving = false
        guard let landing else { return }
        self.landing = nil
        photo = landing
    }

    private func save() {
        guard !coordinator.home.isSavingProfile else { return }
        Task {
            if await coordinator.home.saveProfile(name: name, photoJPEG: photo) { dismiss() }
        }
    }
}

private enum PhotoSource {
    case library(PhotosPickerItem)
    case camera(UIImage)
}

/// A decoded photo on its way to the crop circle.
struct CropSource: Identifiable {
    let id = UUID()
    let image: CGImage
}

// MARK: - The photo

/// The profile photo as stored and sent: a square cut from the circle, `FixedChoices.profilePhotoSide`
/// pixels, JPEG within `MessagesProfile.photoMaxBytes` (the size friends take). Everything
/// here runs off the main thread.
nonisolated enum PassportPhoto {
    /// A picked photo, upright and at most `profilePhotoSourceMax` pixels on its long side: enough
    /// to zoom in the circle, small enough to stay light.
    static func prepare(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: FixedChoices.profilePhotoSourceMax,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// A photo from the camera: drawn upright at most `profilePhotoSourceMax` pixels long.
    static func prepare(_ image: UIImage) -> CGImage? {
        let long = max(image.size.width, image.size.height) * image.scale
        guard long > 0 else { return nil }
        let factor = min(1, CGFloat(FixedChoices.profilePhotoSourceMax) / long)
        let size = CGSize(width: (image.size.width * image.scale * factor).rounded(), height: (image.size.height * image.scale * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }.cgImage
    }

    /// The square `crop` (in the image's pixels) at the stored size, JPEG; the quality steps down
    /// until it fits the limit (a busy photo at 0.8 can pass it).
    static func square(_ image: CGImage, crop: CGRect) -> Data? {
        let side = FixedChoices.profilePhotoSide
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rect = crop.integral.intersection(bounds)
        guard !rect.isEmpty, let cropped = image.cropping(to: rect),
              let context = CGContext(
                  data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let scaled = context.makeImage() else { return nil }
        for quality in [FixedChoices.profilePhotoQuality, 0.6, 0.45] {
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(destination), out.length <= MessagesProfile.photoMaxBytes { return out as Data }
        }
        return nil
    }

    /// The square at the image's center (the crop circle's start).
    static func centerSquare(of image: CGImage) -> CGRect {
        let short = min(image.width, image.height)
        return CGRect(x: (image.width - short) / 2, y: (image.height - short) / 2, width: short, height: short)
    }
}

// MARK: - Crop

/// Move and scale the photo inside the circle, as iOS crops a contact's photo: drag to move,
/// pinch to zoom. The circle is always covered. Choose keeps what is in it.
struct PhotoCropView: View {
    let image: CGImage
    var onChoose: (CGRect) -> Void
    var onCancel: () -> Void

    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag: CGSize = .zero

    var body: some View {
        GeometryReader { geometry in
            let frame = geometry.size
            let diameter = Self.diameter(in: frame)
            let shownScale = Self.clamp(scale * pinch)
            let size = Self.shownSize(image, diameter: diameter, scale: shownScale)
            let moved = Self.clamp(offset + drag, size: size, diameter: diameter)
            ZStack {
                Color.black
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    .offset(moved)
                // Outside the circle dims, so the circle is what is kept.
                Rectangle()
                    .fill(Color.black.opacity(0.6))
                    .mask {
                        Rectangle().overlay { Circle().frame(width: diameter, height: diameter).blendMode(.destinationOut) }
                            .compositingGroup()
                    }
                    .allowsHitTesting(false)
                Circle()
                    .strokeBorder(Color.white.opacity(0.7), lineWidth: 1)
                    .frame(width: diameter, height: diameter)
                    .allowsHitTesting(false)
            }
            .frame(width: frame.width, height: frame.height)
            .contentShape(Rectangle())
            .gesture(
                SimultaneousGesture(
                    MagnifyGesture()
                        .updating($pinch) { value, state, _ in state = value.magnification }
                        .onEnded { value in
                            scale = Self.clamp(scale * value.magnification)
                            offset = Self.clamp(offset, size: Self.shownSize(image, diameter: diameter, scale: scale), diameter: diameter)
                        },
                    DragGesture(minimumDistance: 0)
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { value in
                            offset = Self.clamp(offset + value.translation, size: Self.shownSize(image, diameter: diameter, scale: scale), diameter: diameter)
                        }
                )
            )
            .overlay(alignment: .top) {
                Text("Move and Scale")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.top, Spacing.xl)
                    .accessibilityAddTraits(.isHeader)
            }
            .overlay(alignment: .bottom) {
                HStack {
                    Button("Cancel", action: onCancel)
                        .accessibilityIdentifier("photoCropCancel")
                    Spacer()
                    Button("Choose") {
                        let size = Self.shownSize(image, diameter: diameter, scale: scale)
                        onChoose(Self.crop(image, size: size, offset: Self.clamp(offset, size: size, diameter: diameter), diameter: diameter))
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("photoCropChoose")
                }
                .font(.body)
                .foregroundStyle(.white)
                .padding(.horizontal, Spacing.xl)
                .frame(minHeight: Metrics.tapTarget)
                .padding(.bottom, Spacing.l)
            }
            .accessibilityElement(children: .contain)
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .accessibilityIdentifier("photoCrop")
    }

    /// The circle: the frame's short side less a margin, never wider than a card.
    static func diameter(in frame: CGSize) -> CGFloat {
        max(1, min(min(frame.width, frame.height) - 2 * Spacing.l, FixedChoices.passportCardMaxWidth))
    }

    static func clamp(_ scale: CGFloat) -> CGFloat { min(max(scale, 1), FixedChoices.profilePhotoMaxZoom) }

    /// The image's size on screen: its short side fills the circle at scale 1.
    static func shownSize(_ image: CGImage, diameter: CGFloat, scale: CGFloat) -> CGSize {
        let base = diameter / CGFloat(max(1, min(image.width, image.height)))
        return CGSize(width: CGFloat(image.width) * base * scale, height: CGFloat(image.height) * base * scale)
    }

    /// An offset that keeps the circle covered.
    static func clamp(_ offset: CGSize, size: CGSize, diameter: CGFloat) -> CGSize {
        let x = max(0, (size.width - diameter) / 2), y = max(0, (size.height - diameter) / 2)
        return CGSize(width: min(max(offset.width, -x), x), height: min(max(offset.height, -y), y))
    }

    /// The circle's square in the image's pixels.
    static func crop(_ image: CGImage, size: CGSize, offset: CGSize, diameter: CGFloat) -> CGRect {
        let perPixel = size.width / CGFloat(max(1, image.width))
        let left = (size.width - diameter) / 2 - offset.width
        let top = (size.height - diameter) / 2 - offset.height
        return CGRect(x: left / perPixel, y: top / perPixel, width: diameter / perPixel, height: diameter / perPixel)
    }
}

private func + (a: CGSize, b: CGSize) -> CGSize { CGSize(width: a.width + b.width, height: a.height + b.height) }

// MARK: - Camera

/// The system camera for Take Photo, the front camera first (a profile photo is most often of
/// oneself). Its own permission prompt shows at the first use.
struct CameraPicker: UIViewControllerRepresentable {
    var onPicked: (UIImage) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        if UIImagePickerController.isCameraDeviceAvailable(.front) { picker.cameraDevice = .front }
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onPicked(image) } else { parent.onCancel() }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onCancel() }
    }
}
#endif
