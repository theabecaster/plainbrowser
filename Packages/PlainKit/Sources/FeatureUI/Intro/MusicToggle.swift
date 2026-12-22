#if os(iOS)
import BrowserCore
import DesignSystem
import MediaPlayer
import Soundtrack
import SwiftUI

/// The intro music's one glyph (docs/research/intro-sound.md, "The music glyph"): a speaker that
/// turns the music and the haptic music off and on together (owner, 2026-12-05: "music and
/// haptics mute should be one button, not two separate controls"), on the screens they play on.
/// On at every launch; the choice lasts for the app's session and is never saved.
///
/// Off fades both out over `soundtrackMuteFade` (1.2 s), the haptics on the music's envelope; On
/// fades both in over `soundtrackFadeIn` (1.6 s). On a device with no Taptic Engine (an iPad) it
/// is the music's alone.
///
/// The device's volume at zero (`SystemVolume`) shows Off too, live with the volume buttons: the
/// music is not heard, and the haptic music is not felt (owner, 2026-12-17). Its tap then opens
/// the system's own volume slider beside it (Plain never sets the volume); once the volume is up
/// the glyph shows On and the slider tucks away. Off by the user's own choice, the tap turns it
/// On as always.
///
/// Where it goes: immediately before Skip (trailing where there is no Skip), and in Passport's
/// header before its close control. It shows while it can change what is heard or felt
/// (`Soundtrack.canChooseMusic`, `HapticCompanion.isAvailable`): hidden, never dimmed, while the
/// user's own audio or a page's sound has the run.
public struct MusicToggle: View {
    /// What the glyph sits on.
    public enum Ground: Sendable {
        /// The dawn window's sky: white, as Skip and the rings.
        case sky
        /// Paper (a wide layout's words column, Passport's header): ink.
        case paper
    }

    public static let identifier = "introMusicToggle"
    static let sliderIdentifier = "introVolumeSlider"
    static let onSymbol = "speaker.wave.2"
    static let offSymbol = "speaker.slash"
    /// The volume slider's length beside the glyph.
    static let sliderWidth: CGFloat = 132

    private let ground: Ground
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The system's volume slider is open beside the glyph.
    @State private var sliderShown = false

    public init(on ground: Ground = .sky) {
        self.ground = ground
    }

    /// Off when the user turned the music off or the device's volume is at zero.
    static func isOff(_ music: SoundtrackMusic, volumeSilent: Bool) -> Bool {
        music == .off || volumeSilent
    }

    static func symbol(off: Bool) -> String {
        off ? offSymbol : onSymbol
    }

    static func value(off: Bool) -> String {
        off ? String(localized: "Off") : String(localized: "On")
    }

    /// What a tap does.
    enum TapAction: Equatable {
        /// Turn the music on or off (and, on with the volume at zero, open the slider too).
        case toggle(openSlider: Bool)
        /// Open or close the volume slider.
        case slider(open: Bool)
    }

    static func tapAction(music: SoundtrackMusic, volumeSilent: Bool, sliderShown: Bool) -> TapAction {
        if music == .off { return .toggle(openSlider: volumeSilent) }
        if volumeSilent { return .slider(open: !sliderShown) }
        return .toggle(openSlider: false)
    }

    private var tint: Color { ground == .sky ? Color.white : IntroStyle.text }
    private var motion: Animation { reduceMotion ? IntroMotion.crossfade : Motion.quick }

    public var body: some View {
        let soundtrack = Soundtrack.shared, companion = HapticCompanion.shared, volume = SystemVolume.shared
        let shown = soundtrack.canChooseMusic || companion.isAvailable
        let off = Self.isOff(soundtrack.music, volumeSilent: volume.isSilent)
        // It comes and goes in a short fade, and nothing beside it moves: Skip is after it, the
        // spacer before.
        Group {
            if shown {
                Button {
                    switch Self.tapAction(music: soundtrack.music, volumeSilent: volume.isSilent, sliderShown: sliderShown) {
                    case let .toggle(openSlider):
                        withAnimation(motion) { soundtrack.toggleMusic() }
                        if openSlider { setSlider(true) }
                    case let .slider(open):
                        setSlider(open)
                    }
                } label: {
                    Image(systemName: Self.symbol(off: off))
                        // Skip's weight and size, up to the largest plain text size; past that the
                        // Large Content Viewer shows it, and the row keeps its room.
                        .font(.body.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                        .foregroundStyle(tint)
                        // Matched gaps with its neighbors, never under a 44 pt target.
                        .padding(.horizontal, IntroLayout.controlPadding)
                        .frame(minHeight: 44)
                        .contentShape(.rect.inset(by: -IntroLayout.targetOutset))
                }
                .accessibilityIdentifier(Self.identifier)
                .accessibilityLabel("Music")
                .accessibilityValue(Self.value(off: off))
                .accessibilityAddTraits(.isToggle)
                .accessibilityShowsLargeContentViewer {
                    Label("Music", systemImage: Self.symbol(off: off))
                }
                // Beside the glyph, over the row's empty middle: nothing in the row moves.
                .overlay(alignment: .leading) {
                    if sliderShown {
                        slider(volume)
                            .frame(width: Self.sliderWidth)
                            // Its trailing end at the glyph's leading edge.
                            .offset(x: -Self.sliderWidth)
                            // Grows out of the glyph.
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6, anchor: .trailing)))
                    }
                }
                .transition(.opacity)
                .animation(motion, value: off)
                .onAppear { volume.start() }
                // Up again: the glyph shows On at once; the slider stays while it is still moving,
                // then tucks away.
                .task(id: volume.level) {
                    guard sliderShown, !volume.isSilent else { return }
                    try? await Task.sleep(for: .seconds(FixedChoices.introVolumeSliderLinger))
                    guard !Task.isCancelled, !volume.isSilent else { return }
                    setSlider(false)
                }
            }
        }
        .animation(motion, value: shown)
    }

    private func setSlider(_ open: Bool) {
        withAnimation(reduceMotion ? IntroMotion.crossfade : Motion.reveal) { sliderShown = open }
    }

    @ViewBuilder
    private func slider(_ volume: SystemVolume) -> some View {
        Group {
            #if DEBUG
            if volume.isFake {
                // A simulator draws no system volume slider: a stand-in that moves the stand-in
                // level (UI tests, the matrix).
                Slider(value: Binding(get: { Double(volume.level ?? 0) }, set: { volume.set(Float($0)) }), in: 0...1)
                    .tint(tint)
            } else {
                SystemVolumeSlider(tint: tint)
            }
            #else
            SystemVolumeSlider(tint: tint)
            #endif
        }
        .frame(height: 44)
        .accessibilityIdentifier(Self.sliderIdentifier)
    }
}

/// The system's own volume control (`MPVolumeView`): the public way to let someone set the
/// device's volume. Only its slider; the route button is hidden.
private struct SystemVolumeSlider: UIViewRepresentable {
    let tint: Color

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        var hiding: any RouteButtonHiding = view
        hiding.showsRouteButton = false
        view.tintColor = UIColor(tint)
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {
        view.tintColor = UIColor(tint)
    }
}

/// `showsRouteButton` is deprecated (AirPlay lives in `AVRoutePickerView` now) but still shown by
/// default; reached through this protocol, it is set without a warning.
private protocol RouteButtonHiding {
    var showsRouteButton: Bool { get set }
}

extension MPVolumeView: RouteButtonHiding {}
#endif
