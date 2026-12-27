#if os(iOS)
import BrowserCore
import CoreMotion
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import Metal
import Synchronization
import os

/// The Passport card's measures (docs/research/messages-share-profile.md §6.1): an ID-1 card,
/// the intro's paper card treatment. Everything on it is sized from its width, since the card is
/// a fixed object: its text does not follow Dynamic Type (the Passport adds rows that do).
nonisolated enum PassportCardMetrics {
    static let radius: CGFloat = 20
    static func size(width: CGFloat) -> CGSize {
        CGSize(width: width, height: (width / FixedChoices.passportCardAspect).rounded())
    }

    /// min(container − 2 × 24, 400).
    static func width(in container: CGFloat) -> CGFloat {
        // Asked from layout (main thread) only.
        MainActor.assumeIsolated { max(160, min(container - 2 * Spacing.xl, FixedChoices.passportCardMaxWidth)) }
    }
}

/// What the front shows. A blank card (the offer) has no handle; the handle step shows what is
/// being typed; the print fills the rest in.
struct PassportCardFace: Hashable {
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
/// The card's pictures draw it without its shadow, and the shadow alone (`PassportCardPictures`).
struct PassportCardGround: View {
    var color = Color(uiColor: Palette.surface)
    var shadowed = true

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PassportCardMetrics.radius, style: .continuous)
        let shadow = Color(uiColor: Palette.floatingShadow).opacity(shadowed ? 0.10 : 0)
        shape
            .fill(color.shadow(.drop(color: shadow, radius: 14, y: 6)))
            .overlay { shape.strokeBorder(Color(uiColor: BrandArt.ink).opacity(0.08), lineWidth: 1) }
    }
}

/// The mark on the card: the splash's own drawing of it (`PassportCardPictures.markImage`), made
/// once per icon, size and display scale. One source for the live card, its pictures and its turn,
/// so the mark never changes as the card comes to rest.
struct PassportMark: View {
    var icon: AppIconChoice
    var size: CGSize
    @Environment(\.displayScale) private var scale

    @MainActor private static var images: [String: CGImage] = [:]

    var body: some View {
        let key = "\(icon.rawValue) \(size.width) \(size.height) \(scale)"
        let image = Self.images[key] ?? {
            let made = PassportCardPictures.markImage(icon: icon, size: size, scale: scale)
            Self.images[key] = made
            return made
        }()
        Group {
            if let image { Image(decorative: image, scale: scale).interpolation(.none) } else { Color.clear }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

/// Which part of a face a picture holds (`PassportCardPictures`): the whole face without its
/// shadow and sheen, or its ink alone (what lies over the sheen).
enum PassportCardPicture {
    case card, ink
}

/// The front: the mark, `@handle`, "Member since December 2026", "No. 004213", the stamp, and a
/// sheen that follows the phone's tilt.
struct PassportCardFront: View {
    var face: PassportCardFace
    var width: CGFloat
    /// −1 to 1 on each axis; zero is no sheen movement (Reduce Motion, the simulator).
    var tilt: CGSize = .zero
    var showsSheen = true
    var picture: PassportCardPicture?
    /// The app icon whose colors the card wears; nil: the one in use.
    var icon: AppIconChoice?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        #if DEBUG
        let _ = PassportFlipProbe.count()
        #endif
        let size = PassportCardMetrics.size(width: width)
        let unit = width / 354
        ZStack(alignment: .topLeading) {
            PassportCardGround(color: palette.ground(dark: colorScheme == .dark), shadowed: picture == nil)
                .opacity(picture == .ink ? 0 : 1)
                // Over the paper and under the ink; an overlay, so its size never moves the card's
                // own layout.
                .overlay {
                    if showsSheen, picture == nil {
                        lightLayer(size)
                            .frame(width: size.width, height: size.height)
                            .clipShape(.rect(cornerRadius: PassportCardMetrics.radius, style: .continuous))
                            .allowsHitTesting(false)
                    }
                }
            PassportMark(icon: palette.mark(dark: colorScheme == .dark), size: CGSize(width: 34 * unit * MarkGeometry.aspect, height: 34 * unit))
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
        .foregroundStyle(stampStyle)
        .rotationEffect(.degrees(-12))
        // Over the light, never washed by it: full ink (AA on the card's ground).
        .opacity(face.stamp)
        // It comes down onto the card: larger and lighter, then pressed in.
        .scaleEffect(1 + 0.5 * (1 - face.stamp))
        .accessibilityHidden(true)
    }

    private var palette: PassportCardLight.Tint { PassportCardLight.palette(icon ?? PassportCardLight.currentIcon) }

    /// The stamp's ink: the icon's own color, at AA on the card's ground.
    private var stampStyle: Color {
        Color(hex: colorScheme == .dark ? palette.stampNight : palette.stampDay)
    }

    /// Where the band and the glint lie for the tilt, as the sheen always has.
    private func moving<V: View>(_ view: V, _ size: CGSize, width share: CGFloat) -> some View {
        view
            .frame(width: size.width * share, height: size.height * 4)
            .fixedSize()
            .rotationEffect(.degrees(24))
            .offset(x: size.width * (0.05 + 0.55 * tilt.width), y: size.height * 0.25 * tilt.height)
    }

    /// The narrow soft white glint that moves with the phone: what moves is mostly light.
    private func glint(_ size: CGSize) -> some View {
        let dark = colorScheme == .dark
        return moving(PassportCardLight.glintGradient(dark: dark), size, width: CGFloat(PassportCardLight.glintWidth))
            .blendMode(dark ? .plusLighter : .normal)
    }

    /// The card's light (the lead's choice, 2026-12-16, "satin"): one hue of the icon, light to
    /// deep, wide and soft, sliding with the tilt, and the white glint in front of it.
    private func lightLayer(_ size: CGSize) -> some View {
        let dark = colorScheme == .dark
        return ZStack {
            moving(PassportCardLight.bandGradient(palette, dark: dark), size, width: CGFloat(PassportCardLight.bandWidth))
                .blendMode(dark ? .plusLighter : .multiply)
            glint(size)
        }
    }
}

/// The card's light, by app icon (owner, 2026-12-16: "the shine looks like a rainbow"; the lead
/// chose "satin"): only the chosen icon's own colors, one hue from light to deep, never warm beside
/// green; what moves is mostly light, a narrow soft white glint, and color only tints it. Colors
/// from the countdown card's icons (`CountdownCardTheme`), so the card and the countdown match. On
/// the dark card the ground follows the icon too.
enum PassportCardLight {
    /// The app icon in use (Debug proof captures may name another: `-PlainCardIcon night`).
    @MainActor static var currentIcon: AppIconChoice {
        #if DEBUG
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-PlainCardIcon"), i + 1 < ProcessInfo.processInfo.arguments.count,
           let icon = AppIconChoice.allCases.first(where: { $0.rawValue.lowercased() == ProcessInfo.processInfo.arguments[i + 1] }) {
            return icon
        }
        #endif
        return AppIcons.current
    }

    /// The hue band's and the glint's widths, as shares of the card's width.
    static let bandWidth = 1.1
    static let glintWidth = 0.16

    struct Tint: Sendable {
        var icon: AppIconChoice
        var light: UInt32
        var deep: UInt32
        /// The stamp's ink on the light card and on the dark one (AA on each).
        var stampDay: UInt32
        var stampNight: UInt32
        /// The dark card's ground (nil: Plain's own, Deep Lagoon).
        var groundNight: UInt32?
        /// How strong the tint is (Paper's is very low).
        var strength: Double

        @MainActor func ground(dark: Bool) -> Color {
            if dark, let groundNight { return Color(hex: groundNight) }
            return Color(uiColor: DesignSystem.Palette.surface)
        }

        /// The mark: the icon's own, but its light form on the dark card (Paper's ink ring would
        /// vanish there).
        func mark(dark: Bool) -> AppIconChoice {
            dark && icon == .paper ? .dawn : icon
        }
    }

    static func palette(_ icon: AppIconChoice) -> Tint {
        switch icon {
        case .dawn: Tint(icon: icon, light: 0x8DB6FF, deep: 0x2973FF, stampDay: 0x2366F0, stampNight: 0x8DB6FF, groundNight: nil, strength: 1)
        case .night: Tint(icon: icon, light: 0x7A6BE8, deep: 0x3A3FB8, stampDay: 0x5B3BFF, stampNight: 0xB9B0FF, groundNight: 0x1E1B4B, strength: 1)
        // Toward its peach and copper end, so it reads as coral, not rose; a deep copper ground at night.
        case .coral: Tint(icon: icon, light: 0xFF9E80, deep: 0xE8794A, stampDay: 0xB4442A, stampNight: 0xFFB59A, groundNight: 0x3B1D17, strength: 1)
        case .paper: Tint(icon: icon, light: 0xF7EAD8, deep: 0x1E3050, stampDay: 0x1E3050, stampNight: 0xF7EAD8, groundNight: nil, strength: 0.4)
        }
    }

    /// The hue band across its width: clear, the light, the deep, clear.
    static func bandGradient(_ p: Tint, dark: Bool) -> LinearGradient {
        let light = Color(hex: p.light), deep = Color(hex: p.deep)
        return LinearGradient(colors: [light.opacity(0), light.opacity(0.32 * p.strength), deep.opacity(0.22 * p.strength), deep.opacity(0)],
                              startPoint: .leading, endPoint: .trailing)
    }

    /// The glint across its width: soft on both sides; a quarter lower on the dark card.
    static func glintGradient(dark: Bool) -> LinearGradient {
        let peak = dark ? 0.12 : 0.75
        return LinearGradient(colors: [.white.opacity(0), .white.opacity(peak * 0.45), .white.opacity(peak), .white.opacity(peak * 0.45), .white.opacity(0)],
                              startPoint: .leading, endPoint: .trailing)
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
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
    /// For the card's picture: the code already drawn, shown at once, and no mark (drawn in after).
    var picture: UIImage?? = nil

    @State private var image: UIImage?
    @Environment(\.displayScale) private var displayScale

    private struct Key: Equatable {
        var string: String?
        var pixels: Int
    }

    var body: some View {
        #if DEBUG
        let _ = PassportFlipProbe.count()
        #endif
        let size = PassportCardMetrics.size(width: width)
        let side = size.height - 2 * Spacing.l
        ZStack(alignment: .topLeading) {
            PassportCardGround(color: Color(uiColor: BrandArt.paperField), shadowed: picture == nil)
            PassportMark(icon: .dawn, size: CGSize(width: 24 * MarkGeometry.aspect, height: 24))
                .padding(Spacing.m)
                .accessibilityHidden(true)
            Group {
                if let picture {
                    if let picture { Image(uiImage: picture).interpolation(.none) }
                } else if let image {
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
            guard picture == nil else { return }
            // A replaced code is gone at once, never crossfaded out: only the new one fades in.
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { image = nil }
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
/// while a front is on screen and motion is wanted: not under Reduce Motion or Low Power Mode, not
/// in the background. Samples arrive on their own queue, never the main thread: the card's renderer
/// takes them there (`sink`), and only the live card, while it is the one shown, gets them as an
/// observed value (`publishes`).
@MainActor
@Observable
final class PassportTilt {
    private(set) var value = CGSize.zero
    @ObservationIgnored private let manager = CMMotionManager()
    @ObservationIgnored private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "PlainPassportTilt"
        q.qualityOfService = .userInteractive
        q.maxConcurrentOperationCount = 1
        return q
    }()
    @ObservationIgnored private var users = 0
    @ObservationIgnored private var running = false
    @ObservationIgnored let feed = PassportTiltFeed()
    /// Set once in `init`, removed in `deinit` (which runs off the main actor).
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    #if DEBUG
    @ObservationIgnored private var replay: Task<Void, Never>?
    #endif

    init() {
        feed.onPublish = { [weak self] value in self?.value = value }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification,
            .NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification,
            UIAccessibility.reduceMotionStatusDidChangeNotification,
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reconsider() }
            }
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The live card wants the samples as a value (it is the card shown).
    var publishes: Bool {
        get { feed.publishes }
        set {
            feed.publishes = newValue
            if newValue { value = feed.latest }
        }
    }

    func start() {
        users += 1
        reconsider()
    }

    func stop() {
        users = max(0, users - 1)
        reconsider()
    }

    /// Whether motion is wanted now: someone shows a front, and the phone may spend on it.
    static var allowed: Bool {
        let process = ProcessInfo.processInfo
        #if DEBUG
        // Crash-safety runs: Low Power Mode or a hot phone, which a simulator cannot set.
        if PassportCardDebug.arguments.contains("-PlainLowPower") || PassportCardDebug.arguments.contains("-PlainThermalSerious") {
            return false
        }
        #endif
        return !UIAccessibility.isReduceMotionEnabled && !process.isLowPowerModeEnabled
            && process.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
            && UIApplication.shared.applicationState != .background
    }

    /// The motion queue's handler. Made here, outside the main actor: a closure written in this
    /// main-actor class would be the main actor's, and Swift checks that when CoreMotion calls it on
    /// the motion queue, ending the app on the first sample (b91, 2026-12-16). It holds only the feed.
    nonisolated static func motionHandler(feed: PassportTiltFeed) -> CMDeviceMotionHandler {
        { motion, _ in
            guard let attitude = motion?.attitude else { return }
            deliver(roll: attitude.roll, pitch: attitude.pitch, to: feed)
        }
    }

    /// A sample as the sheen takes it: roll and pitch over 0.6 radian, pitch about a phone held at 0.6.
    nonisolated static func deliver(roll: Double, pitch: Double, to feed: PassportTiltFeed) {
        let x = max(-1, min(1, roll / 0.6))
        let y = max(-1, min(1, (pitch - 0.6) / 0.6))
        feed.receive(CGSize(width: x, height: y), at: CACurrentMediaTime())
    }

    private func reconsider() {
        let wanted = users > 0 && Self.allowed
        guard wanted != running else { return }
        running = wanted
        #if DEBUG
        if let fixed = PassportCardDebug.fixedTilt {
            if wanted { feed.receive(fixed, at: CACurrentMediaTime()) }
            return
        }
        if PassportTiltReplay.isEnabled {
            if wanted {
                let feed = feed
                replay = PassportTiltReplay.start { value in feed.receive(value, at: CACurrentMediaTime()) }
            } else {
                replay?.cancel()
                replay = nil
            }
            return
        }
        #endif
        if wanted, manager.isDeviceMotionAvailable {
            manager.deviceMotionUpdateInterval = 1 / 30
            manager.startDeviceMotionUpdates(to: queue, withHandler: Self.motionHandler(feed: feed))
        } else {
            manager.stopDeviceMotionUpdates()
            // The live card's sheen rests at its middle; the drawn one keeps its last place (it is
            // stopped under the back, and starts again before the front comes up).
            feed.resetLive()
        }
    }
}

/// Where tilt samples go, from the motion queue: the renderer's sink at once, the live card's value
/// through the main queue only while it is shown.
nonisolated final class PassportTiltFeed: @unchecked Sendable {
    private struct State {
        var latest = CGSize.zero
        var publishes = true
        var sink: (@Sendable (SIMD2<Float>, Double) -> Void)?
    }

    private let state = Mutex(State())
    /// Main thread: sets the observed value. Set once, as the tilt is made, before any sample.
    nonisolated(unsafe) var onPublish: (@MainActor (CGSize) -> Void)?

    var latest: CGSize { state.withLock { $0.latest } }

    var publishes: Bool {
        get { state.withLock { $0.publishes } }
        set { state.withLock { $0.publishes = newValue } }
    }

    var sink: (@Sendable (SIMD2<Float>, Double) -> Void)? {
        get { state.withLock { $0.sink } }
        set { state.withLock { $0.sink = newValue } }
    }

    /// Motion stopped: both cards keep the light where it was (the live card and the drawn one
    /// agree, so switching between them never moves it).
    func resetLive() {}

    func receive(_ value: CGSize, at time: Double) {
        #if DEBUG
        // The phone check's and the flip probe's proof that the sensor delivers.
        HardwareProbe.motionSamples.add(1, ordering: .relaxed)
        #endif
        let (sink, publishes) = state.withLock { s -> ((@Sendable (SIMD2<Float>, Double) -> Void)?, Bool) in
            s.latest = value
            return (s.sink, s.publishes)
        }
        sink?(SIMD2(Float(value.width), Float(value.height)), time)
        guard publishes else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onPublish?(value) }
        }
    }
}

/// A pan that begins only when it moves sideways, so the list under the card still scrolls.
private struct SidewaysPan: UIGestureRecognizerRepresentable {
    var onChange: (_ translation: CGFloat) -> Void
    var onEnd: (_ translation: CGFloat, _ velocity: CGFloat) -> Void
    /// A finger came down on the card (before any tap or drag is recognized).
    var onTouch: () -> Void = {}

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTouch: () -> Void = {}

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            onTouch()
            return true
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        let c = Coordinator()
        c.onTouch = onTouch
        return c
    }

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

/// The card with both faces (share-profile §6.1): a tap or a sideways drag turns it about its
/// vertical axis. Reduce Motion crossfades and the drag does nothing.
///
/// Drawn by the card's renderer (docs/decisions.md, "Passport: the card turns as paper") from
/// pictures made once ahead (`PassportCardPictures`), at rest and in the turn alike: the sheen's
/// motion, a tap and a drag never run a view body. The live SwiftUI faces under it are what
/// VoiceOver reads, and what shows, the same pixels, until the pictures for this card are ready,
/// after anything they show changes (until the new ones are), under Reduce Motion and without
/// Metal; a turn begun on the live faces ends on them (`fallbackTurning`).
struct PassportCard: View {
    var face: PassportCardFace
    /// The back's code, read in this view's body only: a new code (it is issued as the back comes
    /// up, and renewed) re-evaluates the card, never the whole Passport list around it.
    var codeOf: () -> PassportCode?
    private var code: PassportCode? { codeOf() }
    var environment: PassportEnvironment
    var width: CGFloat
    @Binding var showsBack: Bool
    var tilt: PassportTilt?
    /// Whether the code will be issued anew as the back comes up (asked as a turn starts).
    var codeRenews: () -> Bool = { false }
    /// How long the code has left before the home model renews it (nil when unknown).
    var codeLife: () -> Duration? = { nil }
    /// A finger came down: a code to be issued anew is issued now (`PassportHomeModel.prepareCodeForShow`).
    var prepareCode: () -> Void = {}

    @State private var turn = PassportCardTurn()
    /// The live faces' turn (the fallback): 0 is the front, 180 the back.
    @State private var angle: Double = 0
    @State private var dragStart: Double?
    @State private var latch = ThresholdLatch(threshold: 90, hysteresis: 6)
    @State private var fallbackTurning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The Start Fresh alert is up: the card's colors go grey, as the buttons' (`passportQuiet`).
    @Environment(\.passportQuiet) private var quiet
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.self) private var environmentValues

    private var key: PassportCardArtKey {
        PassportCardArtKey(
            face: face, icon: PassportCardLight.currentIcon, colorScheme: colorScheme,
            contrast: contrast, typeSize: typeSize, width: width, scale: displayScale, showsSheen: true
        )
    }

    /// The renderer draws the card: its pictures are this card's, and no live turn is under way.
    private var drawn: Bool {
        Self.usesRenderer(reduceMotion: reduceMotion, liveTurning: fallbackTurning, artKey: turn.artKey, key: key.id)
    }

    /// Whether the renderer draws the card: never under Reduce Motion (the live faces crossfade),
    /// never in the middle of a live turn (no change of method mid-turn), and only with pictures of
    /// exactly what the card shows now (never an old code or handle).
    static func usesRenderer(reduceMotion: Bool, liveTurning: Bool, artKey: Int?, key: Int) -> Bool {
        !reduceMotion && !liveTurning && artKey == key
    }

    var body: some View {
        let size = PassportCardMetrics.size(width: width)
        let drawn = drawn
        let margins = PassportCardPictureLayout.margins(width: size.width, height: size.height)
        ZStack {
            PassportCardFront(face: face, width: width, tilt: tilt?.value ?? .zero)
                .opacity(drawn ? 0 : reduceMotion ? (showsBack ? 0 : 1) : (angle < 90 ? 1 : 0))
                .rotation3DEffect(.degrees(reduceMotion ? 0 : angle), axis: (0, 1, 0), perspective: 0.45)
                .accessibilityHidden(showsBack)
            PassportCardBack(code: code, environment: environment, width: width)
                .opacity(drawn ? 0 : reduceMotion ? (showsBack ? 1 : 0) : (angle >= 90 ? 1 : 0))
                .rotation3DEffect(.degrees(reduceMotion ? 0 : angle - 180), axis: (0, 1, 0), perspective: 0.45)
                .accessibilityHidden(!showsBack)
        }
        .frame(width: size.width, height: size.height)
        // The card takes touches whoever draws it: under the renderer both live faces are clear,
        // and SwiftUI does not hit-test clear views.
        .contentShape(.rect(cornerRadius: PassportCardMetrics.radius, style: .continuous))
        // The alert's glass lets the card's sheen under it tint its buttons (17-ax3, se-ax3).
        .saturation(quiet ? 0 : 1)
        .animation(Motion.crossfadeAnimation, value: quiet)
        .overlay {
            if let renderer = turn.renderer {
                PaperCardSurface(renderer: renderer, visible: drawn, quiet: quiet) { [turn] in turn.presentFailed() }
                    .frame(width: size.width + 2 * margins.width, height: size.height + 2 * margins.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onTapGesture { flip() }
        // The renderer's display link starts at touch-down, so a tap's or a drag's first frame is
        // on the next refresh, not after the link wakes from rest.
        .gesture(SidewaysPan(onChange: dragged, onEnd: released, onTouch: { [turn, prepareCode] in
            turn.warm()
            prepareCode()
        }))
        .onChange(of: showsBack) { _, back in
            // Our own landing set it: nothing more to do.
            if turn.landing { return }
            if drawn { turn.turn(toBack: back) } else { settle(to: back, flicked: false) }
        }
        .onChange(of: drawn) { _, drawn in
            tilt?.publishes = !drawn
            // The renderer takes over at the face the binding says (a live turn, Reduce Motion
            // switched off): never an older face.
            if drawn { turn.fallbackLanded(showsBack: showsBack) }
            if !drawn {
                // The live card shows the face the binding says, at once.
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { angle = showsBack ? 180 : 0 }
                turn.liveTookOver()
            }
        }
        // The code is the renderer's own picture, apart from the card's (`showCode`).
        .onChange(of: "\(code?.webString(environment) ?? "")|\(width)|\(displayScale)", initial: true) { _, _ in
            // A new code, or the same one at a new size: drawn again.
            turn.showCode(code?.webString(environment), width: width, scale: displayScale)
        }
        .onAppear {
            angle = showsBack ? 180 : 0
            turn.attach(showsBack: $showsBack, width: width, tilt: tilt)
            turn.codeRenews = codeRenews
            turn.codeLife = codeLife
            tilt?.publishes = !drawn
        }
        .onDisappear { turn.detach() }
        .task(id: reduceMotion ? nil : PassportCardTask(key: key, generation: turn.generation)) {
            guard !reduceMotion else {
                PassportCardTurn.live("Reduce Motion")
                return
            }
            turn.attach(showsBack: $showsBack, width: width, tilt: tilt)
            await turn.prepare(key: key, environment: environmentValues, passport: environment, code: code?.webString(environment),
                               scale: displayScale)
        }
        .onChange(of: fallbackTurning) { _, turning in
            if !turning { turn.fallbackLanded(showsBack: showsBack) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(showsBack ? String(localized: "Your code") : label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: showsBack ? Text("Show Front") : Text("Show Code")) { flip() }
        .accessibilityIdentifier("passportCard")
        .accessibilityValue(showsBack ? Text("Code", comment: "The side of the Passport card that shows: its QR code") : Text("Front", comment: "The side of the Passport card that shows: its front"))
    }

    private var label: String {
        [String(localized: "Passport"), face.handle.map { "@" + $0 }, face.memberSince, face.number].compactMap(\.self).joined(separator: ", ")
    }

    private func flip() {
        if drawn {
            turn.tap()
        } else {
            PassportFlipProbe.shared.begin(.tap)
            showsBack.toggle()
        }
    }

    // MARK: The live faces' turn (the fallback)

    private func settle(to back: Bool, flicked: Bool) {
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.passportFlip)
        let animation: Animation = reduceMotion
            ? .easeInOut(duration: Motion.crossfadeDuration) : .spring(Motion.sidePaneSettle(flicked: flicked))
        PassportFlipProbe.shared.moved()
        fallbackTurning = !reduceMotion
        withAnimation(animation) { angle = back ? 180 : 0 } completion: {
            Signposts.signposter.endInterval(Signposts.passportFlip, interval)
            PassportFlipProbe.shared.end()
            fallbackTurning = false
        }
        latch.reset()
    }

    /// The angle tracks the finger 1:1: a card's width is half a turn.
    private func dragged(_ translation: CGFloat) {
        // Reduce Motion: the tap only.
        guard !reduceMotion else { return }
        if drawn, dragStart == nil {
            turn.dragged(translation)
            return
        }
        if dragStart == nil { PassportFlipProbe.shared.begin(.drag) }
        let start = dragStart ?? angle
        dragStart = start
        fallbackTurning = true
        let turned = Double(abs(translation) / width) * 180
        angle = max(0, min(180, start < 90 ? turned : 180 - turned))
        // Crossing the quarter turn is felt; coming back over it, lighter.
        let travelled = start < 90 ? angle : 180 - angle
        latch.update(CGFloat(travelled))?.play()
        PassportFlipProbe.shared.moved()
    }

    /// Past the quarter turn, or a flick toward the other face, commits; else it returns.
    private func released(_ translation: CGFloat, _ velocity: CGFloat) {
        guard let start = dragStart else {
            if drawn || turn.isDragging { turn.released(translation, velocity) }
            return
        }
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

/// The renderer's side of the card: its pictures, its turn under the finger and on the spring,
/// and the one SwiftUI update a turn makes, as it lands (the face VoiceOver reads).
@MainActor
@Observable
final class PassportCardTurn {
    /// The key of the pictures the renderer has, nil while it has none.
    private(set) var artKey: Int?
    /// Bumped when the pictures were given back (a memory warning): they are made again a little
    /// later, and the card goes back to the renderer as it went the first time.
    private(set) var generation = 0
    @ObservationIgnored private var remakeAfter: CFTimeInterval?
    /// How long after a memory warning the pictures are made again.
    static let remakeDelay: Double = 5
    /// Exists once the kit is built (nil without Metal).
    private(set) var renderer: PaperCardRenderer?
    /// Setting the binding from a landing: `onChange` must not turn the card again.
    @ObservationIgnored private(set) var landing = false
    @ObservationIgnored private var showsBack: Binding<Bool>?
    @ObservationIgnored private var width: CGFloat = 354
    @ObservationIgnored private weak var tilt: PassportTilt?
    /// The face at rest: 0 or 180.
    @ObservationIgnored private(set) var rest: Double = 0
    @ObservationIgnored private var turning = false
    @ObservationIgnored private var heading: Double?
    @ObservationIgnored private var origin: Double = 0
    @ObservationIgnored private var dragStart: Double?
    @ObservationIgnored private var dragAngle: Double = 0
    @ObservationIgnored private var latch = ThresholdLatch(threshold: 90, hysteresis: 6)
    @ObservationIgnored private var interval: OSSignpostIntervalState?
    /// Pictures made while a live turn was under way: shown once it lands.
    @ObservationIgnored private var pending: PaperCardArt?
    @ObservationIgnored private var opened: CFTimeInterval?
    @ObservationIgnored private var attached = false
    @ObservationIgnored private var lifecycle: [NSObjectProtocol] = []
    @ObservationIgnored private var releaseOnLanding = false
    /// This turn started the phone's motion (it left the back).
    @ObservationIgnored private var tiltHeld = false

    var isDragging: Bool { dragStart != nil }

    nonisolated static let log = Logger(subsystem: Signposts.subsystem, category: "passportCard")

    /// The card stays live (today's view) for `reason`: logged, an event in the trace, and the
    /// probe's lines.
    static func live(_ reason: String) {
        log.notice("card live: \(reason, privacy: .public)")
        Signposts.signposter.emitEvent(Signposts.passportCardLive)
        if PassportFlipProbe.isEnabled { PassportFlipProbe.shared.cardState = "live(\(reason.replacingOccurrences(of: " ", with: "_")))" }
    }

    /// The longest a turn waits for the back's code before it shows the back without it.
    static let codeWait = 0.4

    /// How long after the Passport opens the pictures are started: its opening is left alone.
    static let pictureDelay: Duration = .milliseconds(600)

    func attach(showsBack: Binding<Bool>, width: CGFloat, tilt: PassportTilt?) {
        self.showsBack = showsBack
        self.width = width
        self.tilt = tilt
        if !turning { rest = showsBack.wrappedValue ? 180 : 0 }
        attached = true
        if opened == nil { opened = CACurrentMediaTime() }
        PassportCardArtCache.shared.onMemoryWarning = { [weak self] in self?.release() }
        if lifecycle.isEmpty {
            let center = NotificationCenter.default
            lifecycle = [
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.renderer?.suspend() }
                },
                center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        // Back after its life ran out (a phone left on the back): never shown again.
                        if self.codeRenews() { self.renderer?.setCode(nil) }
                        self.renderer?.resume()
                    }
                },
            ]
        }
        connectTilt()
    }

    /// The Passport closed: the layer, its drawables and the thread go. The pictures stay in the
    /// cache for the next opening (`PassportCardArtCache`).
    func detach() {
        attached = false
        liveTookOver()
        if tiltHeld {
            tilt?.stop()
            tiltHeld = false
        }
        renderer?.setArt(nil)
        artKey = nil
        PassportCardArtCache.shared.onMemoryWarning = nil
        renderer?.stop()
        renderer = nil
        tilt?.feed.sink = nil
        lifecycle.forEach(NotificationCenter.default.removeObserver)
        lifecycle = []
        opened = nil
    }

    /// The renderer could not show its first frame: the live card, and the pictures again later.
    func presentFailed() {
        Self.live("no first frame")
        release()
    }

    /// Gives the pictures back (a memory warning, the Passport closing): the live card shows.
    func release() {
        // Mid-turn the pictures go as it lands: the live card never comes up mid-turn.
        guard !turning else {
            releaseOnLanding = true
            return
        }
        releaseOnLanding = false
        if artKey != nil { Self.live("pictures given back (memory warning)") }
        renderer?.setArt(nil)
        PassportCardArtCache.shared.empty()
        artKey = nil
        if attached {
            remakeAfter = CACurrentMediaTime() + Self.remakeDelay
            generation += 1
        }
    }

    private func connectTilt() {
        guard let renderer, let tilt else { return }
        tilt.feed.sink = { [weak renderer] value, time in renderer?.tilt(value, at: time) }
        // Where the phone is now: the samples before the renderer was there are its starting point.
        let latest = tilt.feed.latest, now = CACurrentMediaTime()
        renderer.tilt(SIMD2(Float(latest.width), Float(latest.height)), at: now - 1)
        renderer.tilt(SIMD2(Float(latest.width), Float(latest.height)), at: now)
    }

    /// Makes this card's pictures, unless the renderer already has them, and hands them over.
    func prepare(key: PassportCardArtKey, environment: EnvironmentValues, passport: PassportEnvironment,
                 code: String?, scale: CGFloat) async {
        if artKey == key.id { return }
        if let after = remakeAfter {
            let wait = after - CACurrentMediaTime()
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        }
        if let opened {
            let wait = Self.pictureDelay - .seconds(CACurrentMediaTime() - opened)
            if wait > .zero { try? await Task.sleep(for: wait) }
        }
        guard !Task.isCancelled, attached else { return }
        guard let kit = await PaperCardKit.load() else {
            Self.live("no Metal kit: \(PaperCardKit.lastError ?? "no device")")
            return
        }
        guard !Task.isCancelled, attached else { return }
        if renderer == nil {
            let r = PaperCardRenderer(kit: kit)
            #if DEBUG
            r.timeScale = SpringDriver.debugTimeScale
            #endif
            r.onLanded = { [weak self] angle in self?.landed(at: angle) }
            r.onFirstFrame = { time in PassportFlipProbe.shared.rendererFirstFrame(at: time) }
            r.start()
            renderer = r
            connectTilt()
            // The code on hand now (the latest the card was told, not the one when this began),
            // shown at once: the live back already shows it.
            showCode(codeString, width: width, scale: scale, force: true)
            // Made while the app is not in the foreground: no GPU work until it is.
            if UIApplication.shared.applicationState != .active { r.suspend() }
        }
        // Kept from an earlier opening, if they show exactly this card.
        let kept = PassportCardArtCache.shared.art.flatMap { $0.key == key.id ? $0 : nil }
        let made: PaperCardArt?
        if let kept {
            made = kept
        } else {
            made = await PassportCardPictures.make(key: key, environment: environment, passport: passport, kit: kit)
        }
        guard let art = made else {
            if !Task.isCancelled { Self.live("no pictures: \(PassportCardPictures.lastFailure)") }
            return
        }
        guard !Task.isCancelled, attached, let renderer else { return }
        if PassportFlipProbe.isEnabled { PassportFlipProbe.shared.cardState = "drawn" }
        #if DEBUG
        // Proof captures: the live card alone, for the difference image beside the drawn one.
        if PassportCardDebug.live {
            Self.live("forced (-PlainCardLive)")
            return
        }
        #endif
        PassportCardArtCache.shared.store(art)
        if turning {
            // A turn on the old pictures: the new ones come in as it lands.
            pending = art
            return
        }
        install(art, renderer: renderer)
    }

    private func install(_ art: PaperCardArt, renderer: PaperCardRenderer) {
        rest = (showsBack?.wrappedValue ?? false) ? 180 : 0
        renderer.setArt(art)
        renderer.update { $0.drive = .rest(self.rest); $0.shown = (self.rest, 0) }
        artKey = art.key
        #if DEBUG
        PassportCardDebug.holdAngles(renderer)
        #endif
    }

    /// The live card took over (new pictures needed, a memory warning, Reduce Motion): a turn the
    /// renderer was making ends where the binding says, and nothing waits on its landing.
    func liveTookOver() {
        guard turning else { return }
        turning = false
        heading = nil
        dragStart = nil
        if let interval { Signposts.signposter.endInterval(Signposts.passportFlip, interval) }
        interval = nil
        latch.reset()
        PassportFlipProbe.shared.end()
        rest = (showsBack?.wrappedValue ?? false) ? 180 : 0
        renderer?.update { $0.drive = .rest(self.rest); $0.shown = (self.rest, 0); $0.codeAwaited = nil }
        if tiltHeld {
            tilt?.stop()
            tiltHeld = false
        }
        if let pending, let renderer {
            self.pending = nil
            install(pending, renderer: renderer)
        }
    }

    /// A live turn landed: pictures made meanwhile come in now.
    func fallbackLanded(showsBack: Bool) {
        rest = showsBack ? 180 : 0
        renderer?.update { $0.drive = .rest(self.rest); $0.shown = (self.rest, 0) }
    }

    // MARK: The code

    @ObservationIgnored private var codeString: String?
    /// The code and the size it was drawn for: a new width or scale draws it again.
    @ObservationIgnored private var codeKey: String?
    @ObservationIgnored private var codeExpiry: Task<Void, Never>?
    /// Whether the code will be issued anew as the back comes up.
    @ObservationIgnored var codeRenews: () -> Bool = { false }
    /// How long the code on hand has left (nil: unknown or none).
    @ObservationIgnored var codeLife: () -> Duration? = { nil }

    /// The code on hand has run out (not merely awaiting a show).
    private func codeExpired() -> Bool { codeLife().map { $0 <= .zero } ?? false }
    /// When a turn waiting for the code reaches the back's edge (for the probe).
    @ObservationIgnored private var awaitEdge: Double?
    @ObservationIgnored private var codeTask: Task<Void, Never>?

    /// The back's code changed (it is issued as the back comes up, renewed while it shows): the old
    /// one goes at once, never shown again; the new one is drawn off the main thread and comes in
    /// whole if the back is not up yet, else fading in as the live back's image does.
    func showCode(_ string: String?, width: CGFloat, scale: CGFloat, force: Bool = false) {
        let key = string.map { "\($0) \(width) \(scale)" }
        guard force || key != codeKey else { return }
        codeString = string
        codeKey = key
        codeTask?.cancel()
        guard let renderer else { return }
        renderer.setCode(nil)
        guard let string else { return }
        let kit = renderer.kit
        #if DEBUG
        let delay = PassportCardDebug.value("-PlainCardCodeDelay")?.first ?? 0
        #else
        let delay = 0.0
        #endif
        codeTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            let made = await Task.detached(priority: .userInitiated) { () -> CodeTexture? in
                PassportCardPictures.codeTexture(string, width: width, scale: scale, kit: kit).map { CodeTexture(texture: $0.texture, rect: $0.rect) }
            }.value
            guard !Task.isCancelled, let self, self.codeString == string, let made, let renderer = self.renderer,
                  !self.codeExpired() else { return }
            let backShows = !PaperCardMotion.frontIsUp(renderer.read { $0.shown.angle })
            if let edge = self.awaitEdge {
                PassportFlipProbe.shared.extra += String(format: " codeHeldMs=%.1f", max(0, CACurrentMediaTime() - edge) * 1000)
                self.awaitEdge = nil
            }
            renderer.setCode(made.texture, rect: made.rect, fadeFrom: backShows && !force ? CACurrentMediaTime() : nil)
            // Gone the moment its life runs out, wherever the card is (a drag held over it, the
            // back left up): the home model issues the next one as the back next shows.
            self.codeExpiry?.cancel()
            // Only a code with a number expires (a handle-only code, with no keys yet, never
            // changes: clearing it would leave the back blank).
            if string.contains("n="), let left = self.codeLife() {
                self.codeExpiry = Task { [weak self] in
                    try? await Task.sleep(for: left)
                    guard !Task.isCancelled, let self, self.codeString == string else { return }
                    self.renderer?.setCode(nil)
                }
            }
        }
    }

    // MARK: Turns

    func tap() {
        guard let renderer else { return }
        let shown = renderer.read { $0.shown }
        let from = turning ? shown.angle : rest
        let target = PaperCardMotion.tapTarget(angle: from, heading: turning ? heading : nil)
        PassportFlipProbe.shared.begin(.tap)
        spring(from: from, velocity: turning ? shown.velocity : 0, to: target, flicked: false)
    }

    /// The binding changed from outside (VoiceOver's action goes through `tap`): turn to that face.
    func turn(toBack back: Bool) {
        guard let renderer else { return }
        let shown = renderer.read { $0.shown }
        let from = turning ? shown.angle : rest
        guard PaperCardMotion.frontIsUp(heading ?? from) == back else { return }
        spring(from: from, velocity: turning ? shown.velocity : 0, to: PaperCardMotion.tapTarget(angle: from, heading: turning ? heading : nil), flicked: false)
    }

    /// A turn's first frame, drawn here and shown with this run loop's transaction: on the next
    /// refresh, as a SwiftUI change made here would be, not a display link tick later.
    private func firstFrameNow() {
        guard let renderer, !renderer.layer.isHidden else { return }
        CATransaction.begin()
        let shown = renderer.turnFirstFrame(ahead: 1.0 / 60)
        CATransaction.commit()
        if shown { PassportFlipProbe.shared.moved() }
        #if DEBUG
        if PaperCardRenderer.debugWaitingFirstFrame { PassportFlipProbe.shared.extra += PaperCardRenderer.debugWaits }
        #endif
    }

    /// A finger is down: the display link runs, ready for the turn.
    func warm() {
        renderer?.update { _ in }
    }

    func dragged(_ translation: CGFloat) {
        guard let renderer else { return }
        let t = Double(translation)
        if dragStart == nil {
            PassportFlipProbe.shared.begin(.drag)
            let start: Double
            if turning {
                // Caught in the middle: from the angle on screen.
                start = renderer.read { $0.shown.angle }
            } else {
                start = PaperCardMotion.dragStart(atRest: rest, translation: t)
                origin = start
                begin()
            }
            dragStart = start
            renderer.noteTurnStart()
            // A code whose life has run out is never shown again, even under the finger.
            if codeRenews() { renderer.setCode(nil) }
        }
        let angle = PaperCardMotion.dragged(from: dragStart ?? 0, translation: t, width: Double(width))
        let first = dragAngle != angle && renderer.read({ $0.drive }) == .rest(rest)
        dragAngle = angle
        renderer.update { $0.drive = .drag(angle); $0.shown = (angle, 0) }
        if first { firstFrameNow() }
        // Crossing the quarter turn is felt; coming back over it, lighter.
        latch.update(CGFloat(PaperCardMotion.travelled(angle, from: origin)))?.play()
    }

    func released(_ translation: CGFloat, _ velocity: CGFloat) {
        guard let start = dragStart else { return }
        dragStart = nil
        let target = PaperCardMotion.releaseTarget(angle: dragAngle, start: start, translation: Double(translation), velocity: Double(velocity))
        spring(from: dragAngle, velocity: PaperCardMotion.angularVelocity(Double(velocity), width: Double(width)), to: target,
               flicked: PaperCardMotion.isFlick(translation: Double(translation), velocity: Double(velocity)))
    }

    private func begin() {
        guard !turning else { return }
        turning = true
        // Leaving the back: the phone's motion runs again before the front comes up, so its sheen
        // is where the hand holds it, not where it was when the back went up.
        #if DEBUG
        // Crash-safety runs: a memory warning in the middle of a turn.
        if PassportCardDebug.arguments.contains("-PlainCardMemoryWarningInTurn") {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            }
        }
        #endif
        if rest == 180, let tilt, !tiltHeld {
            tilt.start()
            tiltHeld = true
        }
        interval = Signposts.signposter.beginAnimationInterval(Signposts.passportFlip)
        latch.reset()
    }

    private func spring(from: Double, velocity: Double, to target: Double, flicked: Bool) {
        guard let renderer else { return }
        if !turning {
            origin = from
            begin()
            renderer.noteTurnStart()
        }
        heading = target
        // The face it heads for is the card's face from now, as the live card's binding has
        // always changed at the tap or the release: VoiceOver's value, the code's visibility.
        let back = !PaperCardMotion.frontIsUp(target)
        if let showsBack, showsBack.wrappedValue != back {
            landing = true
            showsBack.wrappedValue = back
            landing = false
        }
        // Toward the back with its code to be issued anew: the one the renderer has is never shown
        // again, and the turn waits for the new one, briefly.
        if back, codeRenews() { renderer.setCode(nil) }
        if back, !renderer.hasCode {
            let now = CACurrentMediaTime()
            renderer.update { $0.codeAwaited = now + PassportCardTurn.codeWait }
            // When the turn would reach the back's side: the hold is from there to the code.
            let s = PaperCardSpring(from: from, target: target, velocity: velocity, flicked: flicked, start: 0)
            awaitEdge = now + (stride(from: 0.0, through: 1, by: 0.004).first { abs(s.value(at: $0) - from) >= abs(88 - from.truncatingRemainder(dividingBy: 180)) } ?? 0)
        }
        let spring = PaperCardSpring(from: from, target: target, velocity: velocity, flicked: flicked,
                                     start: CACurrentMediaTime(), timeScale: renderer.timeScale)
        // Every new spring (a tap, a release, one caught mid-turn) is marked undrawn with it.
        renderer.update { $0.drive = .spring(spring); $0.springUndrawn = true }
        firstFrameNow()
    }

    /// The renderer drew the landed frame at `angle`.
    private func landed(at angle: Double) {
        guard turning, dragStart == nil, heading == angle else { return }
        turning = false
        heading = nil
        let back = !PaperCardMotion.frontIsUp(angle)
        rest = back ? 180 : 0
        renderer?.update { $0.drive = .rest(self.rest); $0.shown = (self.rest, 0) }
        if let interval { Signposts.signposter.endInterval(Signposts.passportFlip, interval) }
        interval = nil
        latch.reset()
        PassportFlipProbe.shared.end()
        if tiltHeld {
            tilt?.stop()
            tiltHeld = false
        }
        if releaseOnLanding {
            pending = nil
            release()
        }
        if let pending, let renderer {
            self.pending = nil
            install(pending, renderer: renderer)
        }
        // The binding already says this face (`spring`); a turn caught and dragged back to where
        // it began says so here.
        if let showsBack, showsBack.wrappedValue != back {
            landing = true
            showsBack.wrappedValue = back
            landing = false
        }
    }
}

#if DEBUG
/// Proof captures (Debug builds): `-PlainCardLive` keeps the live card on screen; `-PlainCardAngles
/// 30,60,90` holds the drawn card at each angle (degrees from the front, the tap's way) in turn, a
/// second apart, from 5 s after its pictures are in (time for a capture to turn the card once, so
/// the back has its code); `-PlainTiltFixed 0.4,-0.3` holds the phone's tilt.
enum PassportCardDebug {
    static let arguments = ProcessInfo.processInfo.arguments
    static let live = arguments.contains("-PlainCardLive")

    static func value(_ name: String) -> [Double]? {
        guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
        return arguments[i + 1].split(separator: ",").compactMap { Double($0) }
    }

    static var fixedTilt: CGSize? {
        value("-PlainTiltFixed").flatMap { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }
    }

    @MainActor
    static func holdAngles(_ renderer: PaperCardRenderer) {
        guard let angles = value("-PlainCardAngles") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            for angle in angles {
                renderer.update { $0.drive = .rest(angle); $0.shown = (angle, 0) }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
#endif

/// What the card's pictures are made for: the key, and a new round after they were given back.
struct PassportCardTask: Hashable {
    var key: PassportCardArtKey
    var generation: Int
}

/// A code's texture, from the queue that drew it to the main thread.
nonisolated struct CodeTexture: @unchecked Sendable {
    let texture: MTLTexture
    let rect: CGRect
}

/// Hosts the card renderer's layer, laid on whole pixels, the card at its centre. Becoming visible
/// presents the renderer's first frame with SwiftUI's own transaction, the one that hides the live
/// card, so the swap is one frame.
struct PaperCardSurface: UIViewRepresentable {
    let renderer: PaperCardRenderer
    var visible: Bool
    var quiet: Bool
    /// The first frame could not be shown: the live card must come back.
    var onFailed: () -> Void = {}

    func makeUIView(context: Context) -> PaperCardSurfaceView {
        let view = PaperCardSurfaceView(renderer: renderer)
        view.onFailed = onFailed
        return view
    }

    func updateUIView(_ view: PaperCardSurfaceView, context: Context) {
        if renderer.read(\.quiet) != quiet {
            let now = CACurrentMediaTime()
            renderer.update { $0.quiet = quiet; $0.quietSince = now; $0.dirty = true }
        }
        view.wantsVisible = visible
    }
}

final class PaperCardSurfaceView: UIView {
    let renderer: PaperCardRenderer
    var onFailed: () -> Void = {}
    var wantsVisible = false {
        didSet { if wantsVisible != oldValue { apply() } }
    }

    init(renderer: PaperCardRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.addSublayer(renderer.layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? traitCollection.displayScale
        // On whole pixels: the pictures land 1:1, as sharp as the live card.
        let origin = convert(CGPoint.zero, to: nil)
        let dx = (origin.x * scale).rounded() / scale - origin.x
        let dy = (origin.y * scale).rounded() / scale - origin.y
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.layer.contentsScale = scale
        renderer.layer.frame = bounds.offsetBy(dx: dx, dy: dy)
        renderer.layer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        CATransaction.commit()
        if wantsVisible, renderer.layer.isHidden { apply() }
    }

    private func apply() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if wantsVisible {
            // Sized first (`layoutSubviews`, which tries again): a layer with no drawable size has
            // no drawable to give.
            let size = renderer.layer.drawableSize
            if renderer.layer.isHidden, size.width >= 1, size.height >= 1 {
                if renderer.presentFirstFrame() {
                    renderer.layer.isHidden = false
                } else {
                    // No first frame (no drawable, the link not gone in time): the live card comes
                    // back on the next update, logged, and the pictures are made again later.
                    let failed = onFailed
                    DispatchQueue.main.async { failed() }
                }
            }
        } else {
            renderer.layer.isHidden = true
            // Nothing drawn for a hidden layer.
            renderer.setLinked(false)
        }
        CATransaction.commit()
    }
}

/// A person's picture: their photo, else their first letter on the lifted tile. The photo is
/// `photo` when given, else the one Messages holds for `accountID` (`ProfilePhotos`), so any row
/// that knows the account shows it. Decoded off the main thread (`AvatarImages`). Plain Team's is
/// the app icon in use, clipped as an icon (`PlainTeamPicture`), as in Messages.
struct PassportAvatar: View {
    var photo: Data?
    var name: String
    var size: CGFloat = 44
    /// The person's account id: their wash, the same one Messages gives them, and their photo.
    /// Without it (the user's own profile) the neutral letter fill.
    var accountID: String?

    @State private var decoded: (key: String, image: UIImage)?
    @State private var teamIcon: (icon: AppIconChoice, image: UIImage)?

    var body: some View {
        let team = PlainTeamPicture.shared
        if team.isTeam(account: accountID) {
            teamAvatar(team.icon, team: team)
        } else {
            personAvatar
        }
    }

    /// Plain Team's: the chosen icon, a new one fading over the one before.
    private func teamAvatar(_ icon: AppIconChoice, team: PlainTeamPicture) -> some View {
        let image = team.cached(icon) ?? teamIcon.flatMap { $0.icon == icon ? $0.image : nil }
        return ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    .id(icon)
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size * FixedChoices.plainTeamAvatarCornerShare, style: .continuous))
        .animation(Motion.crossfadeAnimation, value: image == nil ? nil : icon)
        .task(id: icon) {
            guard let image = await team.image(icon), !Task.isCancelled else { return }
            teamIcon = (icon, image)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var personAvatar: some View {
        let file = photo == nil ? ProfilePhotos.shared.file(for: accountID) : nil
        let key = photo.map(AvatarImages.key(for:)) ?? file?.id
        let pixels = AvatarImages.pixels(for: size)
        // A new photo shows once decoded; the one before stays until then.
        let shown: (key: String, image: UIImage)? = key.flatMap { key in
            if let cached = AvatarImages.shared.cached(key, pixels: pixels) { return (key, cached.image) }
            return decoded.map { ($0.key, $0.image) }
        }
        let ready = shown?.image
        ZStack {
            if let shown {
                // One view per photo, so a new photo crossfades over the one before where it
                // stands (a photo replacing a photo swapped in one frame: review, 2026-12-07).
                Image(uiImage: shown.image).resizable().scaledToFill()
                    .id(shown.key)
                    .transition(.opacity)
            } else {
                ZStack {
                    Color(uiColor: MessagesDesign.avatarTint(forAccount: accountID) ?? Palette.iconLetterFill)
                    Text(String(name.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")).prefix(1)).uppercased())
                        .font(Font(MessagesDesign.avatarInitialFont(side: size)))
                        .foregroundStyle(Style.ink)
                }
                .transition(.opacity)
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
        .animation(Motion.crossfadeAnimation, value: shown?.key)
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
