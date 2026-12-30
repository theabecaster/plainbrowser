#if os(iOS)
import BrowserCore
import DesignSystem
import MediaPlayer
import Soundtrack
import SwiftUI

/// The intro music's one glyph: a speaker that turns the music and the haptic music off and on
/// together. On at every launch; the choice lasts for the app's session and is never saved.
///
/// The device's volume at zero (`SystemVolume`) shows Off too. A tap then opens the system's own
/// volume slider beside it (Plain never sets the volume).
///
/// Its face is `IntroSound.button`: Off too while another app plays audio, when a tap plays the
/// music over it, and hidden, never dimmed, while a tap could change nothing (a call, a page's
/// sound, a failed engine).
public struct MusicToggle: View {
    public enum Ground: Sendable {
        /// The dawn window's sky: white.
        case sky
        /// Paper: ink.
        case paper
    }

    public static let identifier = "introMusicToggle"
    static let sliderIdentifier = "introVolumeSlider"
    static let onSymbol = "speaker.wave.2"
    static let offSymbol = "speaker.slash"
    static let sliderWidth: CGFloat = 132

    private let ground: Ground
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sliderShown = false

    public init(on ground: Ground = .sky) {
        self.ground = ground
    }

    static func symbol(off: Bool) -> String {
        off ? offSymbol : onSymbol
    }

    static func value(off: Bool) -> String {
        off ? String(localized: "Off") : String(localized: "On")
    }

    enum TapAction: Equatable {
        /// Turn the music on or off (and, on with the volume at zero, open the slider too).
        case toggle(openSlider: Bool)
        /// Open or close the volume slider.
        case slider(open: Bool)
    }

    static func tapAction(button: IntroSound.Button, volumeSilent: Bool, sliderShown: Bool) -> TapAction {
        if button == .off { return .toggle(openSlider: volumeSilent) }
        if button == .volumeOff { return .slider(open: !sliderShown) }
        return .toggle(openSlider: false)
    }

    private var tint: Color { ground == .sky ? Color.white : IntroStyle.text }
    private var motion: Animation { reduceMotion ? IntroMotion.crossfade : Motion.quick }

    public var body: some View {
        let soundtrack = Soundtrack.shared, volume = SystemVolume.shared
        let button = soundtrack.sound.button
        let shown = button != .hidden, off = button != .on
        Group {
            if shown {
                Button {
                    switch Self.tapAction(button: button, volumeSilent: volume.isSilent, sliderShown: sliderShown) {
                    case let .toggle(openSlider):
                        withAnimation(motion) { soundtrack.toggleMusic() }
                        if openSlider { setSlider(true) }
                    case let .slider(open):
                        setSlider(open)
                    }
                } label: {
                    Image(systemName: Self.symbol(off: off))
                        // Past the largest plain text size the Large Content Viewer shows it, and the row keeps its room.
                        .font(.body.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                        .foregroundStyle(tint)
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
                            .offset(x: -Self.sliderWidth)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6, anchor: .trailing)))
                    }
                }
                .transition(.opacity)
                .animation(motion, value: off)
                // The slider stays while the volume is still moving, then tucks away.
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
                // A simulator draws no system volume slider: a stand-in moves the stand-in level.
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
/// device's volume.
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

/// `showsRouteButton` is deprecated but still shown by default; through this protocol it is set
/// without a warning.
private protocol RouteButtonHiding {
    var showsRouteButton: Bool { get set }
}

extension MPVolumeView: RouteButtonHiding {}
#endif
