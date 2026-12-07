#if os(iOS)
import BrowserCore
import CoreMotion
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI

/// The Passport card's measures (docs/research/messages-share-profile.md §6.1): an ID-1 card,
/// the intro's paper card treatment. Everything on it is sized from its width, since the card is
/// a fixed object: its text does not follow Dynamic Type (the Passport adds rows that do).
enum PassportCardMetrics {
    static let radius: CGFloat = 20
    static func size(width: CGFloat) -> CGSize {
        CGSize(width: width, height: (width / FixedChoices.passportCardAspect).rounded())
    }

    /// min(container − 2 × 24, 400).
    static func width(in container: CGFloat) -> CGFloat {
        max(160, min(container - 2 * Spacing.xl, FixedChoices.passportCardMaxWidth))
    }
}

/// What the front shows. A blank card (the offer) has no handle; the handle step shows what is
/// being typed; the print fills the rest in.
struct PassportCardFace: Equatable {
    var handle: String?
    var memberSince: String?
    var number: String?
    /// 0 to 1: how much of the stamp has landed.
    var stamp: Double = 0
    /// The handle's caret blinks: the card is being written.
    var isWriting = false

    init(handle: String? = nil, memberSince: String? = nil, number: String? = nil, stamp: Double = 0, isWriting: Bool = false) {
        self.handle = handle
        self.memberSince = memberSince
        self.number = number
        self.stamp = stamp
        self.isWriting = isWriting
    }

    init(_ account: MessagesAccount) {
        handle = account.handle
        memberSince = PassportCardText.memberSince(account.createdAt)
        number = PassportCardText.number(account.memberNumber)
        stamp = 1
    }
}

/// The paper card: white by day, a lifted night blue by night, a hairline of ink and a soft shadow.
private struct CardGround: View {
    var color = Color(uiColor: Palette.surface)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PassportCardMetrics.radius, style: .continuous)
        shape
            .fill(color.shadow(.drop(color: Color(uiColor: Palette.floatingShadow).opacity(0.10), radius: 14, y: 6)))
            .overlay { shape.strokeBorder(Color(uiColor: BrandArt.ink).opacity(0.08), lineWidth: 1) }
    }
}

/// The front: the mark, `@handle`, "Member since December 2026", "No. 004213", the stamp, and a
/// sheen that follows the phone's tilt.
struct PassportCardFront: View {
    var face: PassportCardFace
    var width: CGFloat
    /// −1 to 1 on each axis; zero is no sheen movement (Reduce Motion, the simulator).
    var tilt: CGSize = .zero
    var showsSheen = true

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let size = PassportCardMetrics.size(width: width)
        let unit = width / 354
        ZStack(alignment: .topLeading) {
            CardGround()
                // Over the paper and under the ink; an overlay, so its size never moves the card's
                // own layout.
                .overlay {
                    if showsSheen {
                        sheen(size)
                            .frame(width: size.width, height: size.height)
                            .clipShape(.rect(cornerRadius: PassportCardMetrics.radius, style: .continuous))
                            .allowsHitTesting(false)
                    }
                }
            StemMark(shadowed: false, icon: AppIcons.current)
                .frame(width: 34 * unit * MarkGeometry.aspect, height: 34 * unit)
                .padding(18 * unit)
                .accessibilityHidden(true)
            stamp(unit)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 14 * unit)
                .padding(.trailing, 16 * unit)
            VStack(alignment: .leading, spacing: 3 * unit) {
                handleLine(unit)
                HStack(alignment: .firstTextBaseline) {
                    Text(face.memberSince ?? " ")
                    Spacer(minLength: 8)
                    Text(face.number ?? " ").monospacedDigit()
                }
                .font(.system(size: 12 * unit, weight: .regular))
                .foregroundStyle(Style.inkSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 20 * unit)
            .padding(.bottom, 16 * unit)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(.rect(cornerRadius: PassportCardMetrics.radius, style: .continuous))
    }

    private func handleLine(_ unit: CGFloat) -> some View {
        HStack(spacing: 0) {
            Text("@")
                .foregroundStyle(face.handle?.isEmpty == false ? Style.ink : Style.ink.opacity(0.28))
            Text(face.handle ?? "")
                .foregroundStyle(Style.ink)
            if face.isWriting { Caret(height: 24 * unit) }
            if face.handle == nil, !face.isWriting {
                // A blank card: the line a handle will be written on.
                Capsule().fill(Style.ink.opacity(0.12)).frame(width: 96 * unit, height: 2 * unit).padding(.leading, 6 * unit).offset(y: 6 * unit)
            }
        }
        .font(.system(size: 28 * unit, weight: .semibold, design: .serif))
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }

    /// The stamp: a ring pressed into the corner, a little askew, as a clerk leaves it.
    private func stamp(_ unit: CGFloat) -> some View {
        let side = 58 * unit
        return ZStack {
            Circle().strokeBorder(lineWidth: 1.5 * unit)
            Circle().strokeBorder(lineWidth: 0.75 * unit).padding(4 * unit)
            VStack(spacing: 1 * unit) {
                Text("PLAIN").font(.system(size: 8.5 * unit, weight: .bold)).tracking(1.6 * unit)
                Image(systemName: "checkmark").font(.system(size: 11 * unit, weight: .heavy))
                Text("MEMBER").font(.system(size: 6.5 * unit, weight: .semibold)).tracking(1.2 * unit)
            }
        }
        .frame(width: side, height: side)
        .foregroundStyle(Style.accent)
        .rotationEffect(.degrees(-12))
        .opacity(0.78 * face.stamp)
        // It comes down onto the card: larger and lighter, then pressed in.
        .scaleEffect(1 + 0.5 * (1 - face.stamp))
        .accessibilityHidden(true)
    }

    /// A soft band of the brand's dawn that slides across as the phone tilts.
    private func sheen(_ size: CGSize) -> some View {
        let strength = colorScheme == .dark ? 0.16 : 0.30
        return LinearGradient(
            colors: [
                .clear, Color(uiColor: BrandArt.peach).opacity(strength), Color(uiColor: BrandArt.mint).opacity(strength * 0.7),
                Color(uiColor: BrandArt.lagoon).opacity(strength * 0.5), .clear,
            ],
            startPoint: .leading, endPoint: .trailing
        )
        // Tall enough that the turned band's ends stay outside the card at every tilt.
        .frame(width: size.width * 0.9, height: size.height * 4)
        .fixedSize()
        .rotationEffect(.degrees(24))
        .offset(x: size.width * (0.05 + 0.55 * tilt.width), y: size.height * 0.25 * tilt.height)
        .blendMode(colorScheme == .dark ? .plusLighter : .multiply)
    }
}

/// The caret of a card being written.
private struct Caret: View {
    var height: CGFloat
    @State private var isOn = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(Style.accent)
            .frame(width: 2, height: height)
            .padding(.leading, 2)
            .opacity(isOn ? 1 : 0)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) { isOn = false }
            }
            .accessibilityHidden(true)
    }
}

/// The back: the code on Brand paper, light in every appearance (some scanners fail on
/// light-on-dark), and the mark. No words: the handle is on the front.
struct PassportCardBack: View {
    var code: PassportCode?
    var environment: PassportEnvironment
    var width: CGFloat

    @State private var image: UIImage?
    @Environment(\.displayScale) private var displayScale

    private struct Key: Equatable {
        var string: String?
        var pixels: Int
    }

    var body: some View {
        let size = PassportCardMetrics.size(width: width)
        let side = size.height - 2 * Spacing.l
        ZStack(alignment: .topLeading) {
            CardGround(color: Color(uiColor: BrandArt.paperField))
            StemMark(shadowed: false, icon: .dawn)
                .frame(width: 24 * MarkGeometry.aspect, height: 24)
                .padding(Spacing.m)
                .accessibilityHidden(true)
            Group {
                if let image {
                    // Whole pixels per module: drawn at its own size, never resampled.
                    Image(uiImage: image).interpolation(.none).transition(.opacity)
                        .id(image)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeInOut(duration: Motion.crossfadeDuration), value: image)
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .light)
        .task(id: Key(string: code?.webString(environment), pixels: Int((side * displayScale).rounded(.down)))) {
            guard let string = code?.webString(environment) else {
                image = nil
                return
            }
            let pixels = Int((side * displayScale).rounded(.down))
            let scale = displayScale
            // Rendered on a utility queue, never on the main thread.
            let rendered = await Task.detached(priority: .utility) { PassportQR.render(string, sidePixels: pixels) }.value
            guard !Task.isCancelled, let rendered else { return }
            image = UIImage(cgImage: rendered.image, scale: scale, orientation: .up)
        }
    }
}

/// The phone's tilt, for the front's sheen. Device attitude needs no permission. It runs only
/// while a front is on screen and motion is wanted.
@MainActor
@Observable
final class PassportTilt {
    private(set) var value = CGSize.zero
    @ObservationIgnored private let manager = CMMotionManager()
    @ObservationIgnored private var users = 0

    func start() {
        users += 1
        guard users == 1, manager.isDeviceMotionAvailable, !UIAccessibility.isReduceMotionEnabled else { return }
        manager.deviceMotionUpdateInterval = 1 / 30
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let attitude = motion?.attitude else { return }
            let roll = max(-1, min(1, attitude.roll / 0.6))
            let pitch = max(-1, min(1, (attitude.pitch - 0.6) / 0.6))
            MainActor.assumeIsolated { self?.value = CGSize(width: roll, height: pitch) }
        }
    }

    func stop() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        manager.stopDeviceMotionUpdates()
        value = .zero
    }
}

/// A pan that begins only when it moves sideways, so the list under the card still scrolls.
private struct SidewaysPan: UIGestureRecognizerRepresentable {
    var onChange: (_ translation: CGFloat) -> Void
    var onEnd: (_ translation: CGFloat, _ velocity: CGFloat) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let translation = pan.translation(in: pan.view).x
        switch pan.state {
        case .changed: onChange(translation)
        case .ended: onEnd(translation, pan.velocity(in: pan.view).x)
        case .cancelled, .failed: onEnd(0, 0)
        default: break
        }
    }
}

/// The card with both faces (share-profile §6.1): a tap or a sideways drag flips it about its
/// vertical axis. Reduce Motion crossfades and the drag does nothing.
struct PassportCard: View {
    var face: PassportCardFace
    var code: PassportCode?
    var environment: PassportEnvironment
    var width: CGFloat
    @Binding var showsBack: Bool
    var tilt: PassportTilt?

    /// 0 is the front, 180 the back.
    @State private var angle: Double = 0
    @State private var dragStart: Double?
    @State private var latch = ThresholdLatch(threshold: 90, hysteresis: 6)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let size = PassportCardMetrics.size(width: width)
        ZStack {
            PassportCardFront(face: face, width: width, tilt: tilt?.value ?? .zero)
                // The sheen fades out over the first quarter turn and stays off on the back.
                .opacity(reduceMotion ? (showsBack ? 0 : 1) : (angle < 90 ? 1 : 0))
                .rotation3DEffect(.degrees(reduceMotion ? 0 : angle), axis: (0, 1, 0), perspective: 0.45)
                .accessibilityHidden(showsBack)
            PassportCardBack(code: code, environment: environment, width: width)
                .opacity(reduceMotion ? (showsBack ? 1 : 0) : (angle >= 90 ? 1 : 0))
                .rotation3DEffect(.degrees(reduceMotion ? 0 : angle - 180), axis: (0, 1, 0), perspective: 0.45)
                .accessibilityHidden(!showsBack)
        }
        .frame(width: size.width, height: size.height)
        .onTapGesture { flip() }
        .gesture(SidewaysPan(onChange: dragged, onEnd: released))
        .onChange(of: showsBack) { _, back in settle(to: back, flicked: false) }
        .onAppear { angle = showsBack ? 180 : 0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(showsBack ? "Your code" : label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: showsBack ? "Show Front" : "Show Code") { flip() }
        .accessibilityIdentifier("passportCard")
        .accessibilityValue(showsBack ? "Code" : "Front")
    }

    private var label: String {
        ["Passport", face.handle.map { "@" + $0 }, face.memberSince, face.number].compactMap(\.self).joined(separator: ", ")
    }

    private func flip() {
        showsBack.toggle()
    }

    private func settle(to back: Bool, flicked: Bool) {
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.passportFlip)
        let animation: Animation = reduceMotion
            ? .easeInOut(duration: Motion.crossfadeDuration) : .spring(Motion.sidePaneSettle(flicked: flicked))
        withAnimation(animation) { angle = back ? 180 : 0 } completion: {
            Signposts.signposter.endInterval(Signposts.passportFlip, interval)
        }
        latch.reset()
    }

    /// The angle tracks the finger 1:1: a card's width is half a turn.
    private func dragged(_ translation: CGFloat) {
        // Reduce Motion: the tap only.
        guard !reduceMotion else { return }
        let start = dragStart ?? angle
        dragStart = start
        let turned = Double(abs(translation) / width) * 180
        angle = max(0, min(180, start < 90 ? turned : 180 - turned))
        // Crossing the quarter turn is felt; coming back over it, lighter.
        let travelled = start < 90 ? angle : 180 - angle
        latch.update(CGFloat(travelled))?.play()
    }

    /// Past the quarter turn, or a flick toward the other face, commits; else it returns.
    private func released(_ translation: CGFloat, _ velocity: CGFloat) {
        guard let start = dragStart else { return }
        dragStart = nil
        let wasBack = start >= 90
        let travelled = wasBack ? 180 - angle : angle
        let flicked = abs(velocity) > 600 && abs(translation) > 12
        let commits = travelled > 90 || flicked
        let back = commits ? !wasBack : wasBack
        if back == showsBack {
            settle(to: back, flicked: flicked)
        } else {
            showsBack = back
        }
    }
}

/// The found card's small front (share-profile §6.5): the mark and the handle with its seal. The
/// seal's place is kept from the first frame, so nothing moves when the verdict comes.
struct PassportMiniCard: View {
    var handle: String
    var isVerified: Bool
    var width: CGFloat

    var body: some View {
        let size = PassportCardMetrics.size(width: width)
        let unit = width / 320
        ZStack(alignment: .topLeading) {
            CardGround()
            StemMark(shadowed: false, icon: AppIcons.current)
                .frame(width: 30 * unit * MarkGeometry.aspect, height: 30 * unit)
                .padding(16 * unit)
            HStack(spacing: 6 * unit) {
                Text("@" + handle)
                    .font(.system(size: 26 * unit, weight: .semibold, design: .serif))
                    .foregroundStyle(Style.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                PassportSeal(size: 20 * unit).opacity(isVerified ? 1 : 0)
            }
            .padding(.horizontal, 18 * unit)
            .padding(.bottom, 16 * unit)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .animation(Motion.quick, value: isVerified)
        }
        .frame(width: size.width, height: size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isVerified ? "@\(handle), verified" : "@\(handle)")
    }
}

/// The seal beside a verified person's name.
struct PassportSeal: View {
    var size: CGFloat

    var body: some View {
        Image(systemName: "checkmark.seal.fill")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(Style.accent)
            .accessibilityLabel("Verified")
    }
}

/// A person's picture: their photo, else their first letter on the lifted tile. The photo is
/// `photo` when given, else the one Messages holds for `accountID` (`ProfilePhotos`), so any row
/// that knows the account shows it. Decoded off the main thread (`AvatarImages`).
struct PassportAvatar: View {
    var photo: Data?
    var name: String
    var size: CGFloat = 44
    /// The person's account id: their wash, the same one Messages gives them, and their photo.
    /// Without it (the user's own profile) the neutral letter fill.
    var accountID: String?

    @State private var decoded: (key: String, image: UIImage)?

    var body: some View {
        let file = photo == nil ? ProfilePhotos.shared.file(for: accountID) : nil
        let key = photo.map(AvatarImages.key(for:)) ?? file?.id
        let pixels = AvatarImages.pixels(for: size)
        // A new photo shows once decoded; the one before stays until then.
        let ready: UIImage? = key.flatMap { key in AvatarImages.shared.cached(key, pixels: pixels) ?? decoded?.image }
        Group {
            if let ready {
                Image(uiImage: ready).resizable().scaledToFill()
            } else {
                ZStack {
                    Color(uiColor: MessagesDesign.avatarTint(forAccount: accountID) ?? Palette.iconLetterFill)
                    Text(String(name.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")).prefix(1)).uppercased())
                        .font(Font(MessagesDesign.avatarInitialFont(side: size)))
                        .foregroundStyle(Style.ink)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        // The neutral fill is faint on paper: its edge draws the circle. A wash needs none.
        .overlay {
            if ready == nil, MessagesDesign.avatarTint(forAccount: accountID) == nil {
                Circle().strokeBorder(Color(uiColor: Palette.iconTileEdge), lineWidth: 1)
            }
        }
        .animation(.easeOut(duration: Motion.crossfadeDuration), value: ready != nil)
        .task(id: key) {
            guard let key, decoded?.key != key else { return }
            let image: UIImage? = if let photo {
                await AvatarImages.shared.image(data: photo, key: key, pixels: pixels)
            } else if let file {
                await AvatarImages.shared.image(file: file, pixels: pixels)
            } else {
                nil
            }
            if let image, !Task.isCancelled { decoded = (key, image) }
        }
        .accessibilityHidden(true)
    }
}
#endif
