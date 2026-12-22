#if os(iOS)
import DesignSystem
import SwiftUI

// The intro's default-browser page (docs/decisions.md, "The intro ends in setup"). Only iOS can make Plain the
// default, in its Settings, so the page names the two taps there, waits for the person to come back
// and says what the system answered. Nothing on it moves between states: both headlines share one
// place, and what is over keeps its room.

/// The phone's page, under the window; the wide layouts arrange the same parts (`IntroWideSteps`).
struct DefaultBrowserStep: View {
    @Bindable var model: IntroModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState private var headingFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Outside what may scroll: it stands on the window's sill, over the page's top.
            DefaultBrowserMark(model: model)
            ViewThatFits(in: .vertical) {
                // At the accessibility sizes the words need the room.
                if !typeSize.isAccessibilitySize { page(example: true) }
                page(example: false)
                // Where the line under the headline would be cut through by the buttons, it takes
                // the largest size that shows it whole; the headline keeps its own.
                if typeSize.isAccessibilitySize {
                    page(example: false, lineLimit: .accessibility1)
                    page(example: false, lineLimit: .xxxLarge)
                }
                ScrollView {
                    words(example: false)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
            }
        }
    }

    private func page(example: Bool, lineLimit: DynamicTypeSize = .accessibility5) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            words(example: example, lineLimit: lineLimit)
            Spacer(minLength: 8)
            Spacer(minLength: 0)
        }
    }

    private func words(example: Bool, lineLimit: DynamicTypeSize = .accessibility5) -> some View {
        VStack(spacing: 0) {
            DefaultBrowserHeadline(model: model, focused: $headingFocused)
                .entrance(2)
            if example {
                // Shown, not told: a link from another app opening in Plain, already blocked.
                LinkHandoffDemo()
                    .padding(.top, 18)
                    .entrance(3)
            }
            DefaultBrowserLine()
                .dynamicTypeSize(...lineLimit)
        }
    }
}

/// What being the default does, in every state.
struct DefaultBrowserLine: View {
    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text("Links from every app open here, with blocking on.")
            // Where it takes two lines, it breaks at the comma.
            Text("Links from every app open here,\nwith blocking on.")
        }
            .font(.subheadline)
            .opacity(0.72)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 12)
            .entrance(4)
    }
}

/// The mark resting on the window's sill, like the promise step's, in the picked icon's colors; with
/// a check once Plain is the default, as iOS marks the app that was chosen.
struct DefaultBrowserMark: View {
    var model: IntroModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let done = model.defaultPage == .done
        StemMark(icon: model.icon)
            .frame(width: IntroLayout.markSize, height: IntroLayout.markSize)
            .overlay {
                if done {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, IntroStyle.action)
                        .font(.system(size: 26, weight: .semibold))
                        .offset(x: 33, y: 24)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? IntroMotion.crossfade : IntroMotion.enter, value: done)
            .accessibilityHidden(true)
            .padding(.top, -(IntroLayout.markSize / 2 + IntroLayout.markLift))
            .entrance(1)
    }
}

/// "Make Plain your default", and "Plain is your default" once the system said so. Both are laid out
/// all the time, on the same last line, so the page keeps its height and only the first line's words
/// change; VoiceOver has one heading, which takes its focus as it changes.
struct DefaultBrowserHeadline: View {
    var model: IntroModel
    /// The page's one heading focus: a second on the same words would fight it.
    var focused: AccessibilityFocusState<Bool>.Binding

    var body: some View {
        let done = model.defaultPage == .done
        ZStack(alignment: .bottom) {
            DisplayText("Make Plain\nyour *default*")
                .opacity(done ? 0 : 1)
            DisplayText("Plain is\nyour *default*")
                .opacity(done ? 1 : 0)
        }
        .animation(IntroMotion.crossfade, value: done)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(done ? "Plain is your default" : "Make Plain your default")
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("introDefaultHeadline")
        .accessibilityFocused(focused)
        .onChange(of: done) {
            guard done, UIAccessibility.isVoiceOverRunning else { return }
            // The focus says the words; already there, it would say nothing.
            if focused.wrappedValue {
                AccessibilityNotification.Announcement(String(localized: "Plain is your default")).post()
                return
            }
            // After VoiceOver has put its own focus back on the return to Plain.
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                focused.wrappedValue = true
            }
        }
    }
}

/// The page's buttons, as Browse for Me's: one main button in its place in every state, only its
/// words changing, its meaning decided as the tap lands. The route to the choice in Settings and Not
/// Now fade out when the asking is over; their room stays.
struct DefaultBrowserButtons: View {
    /// Its own key: the heading above already says "browser", so a language may leave it out here
    /// to keep the button on one line.
    private static let buttonTitle = String(localized: "intro.setDefault", defaultValue: "Set as Default Browser", comment: "Intro button under the heading Make Plain your default (browser): opens Settings. One line")

    @Bindable var model: IntroModel

    var body: some View {
        let asks = model.defaultPage == .asking || model.defaultPage == .away
        VStack(spacing: 4) {
            DefaultBrowserRoute(icon: model.iconPreviews[model.icon])
                .padding(.bottom, 8)
                .opacity(asks ? 1 : 0)
                .accessibilityHidden(!asks)
                // The largest sizes on a short screen: two lines here leave the page's words room.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            Button { model.defaultMainTapped() } label: {
                ZStack {
                    // Large text wraps the longer words: their height stays when Next replaces them.
                    IntroButtonLabel(title: Self.buttonTitle).hidden()
                    IntroButtonLabel(title: asks ? Self.buttonTitle : model.onwardTitle)
                        .contentTransition(.opacity)
                }
                // The words stay whole on the smallest screen: capped as the route is, then smaller.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .minimumScaleFactor(0.6)
            }
            .introPrimaryButton()
            .accessibilityIdentifier(asks ? "introSetDefault" : model.onwardIdentifier)
            Button("Not Now") { model.defaultNotNow() }
                .font(.body.weight(.semibold))
                .foregroundStyle(IntroStyle.text.opacity(0.7))
                .frame(maxWidth: .infinity, minHeight: 44)
                .opacity(asks ? 1 : 0)
                .allowsHitTesting(asks)
                .accessibilityHidden(!asks)
                .accessibilityIdentifier(asks ? "introNotNow" : "")
        }
        .animation(IntroMotion.crossfade, value: asks)
        .task { await model.loadRouteIcon() }
    }
}

/// The two taps in Settings, with the button that goes there: iOS opens a list of kinds of apps, and
/// most people don't find the browser's row in it by themselves.
private struct DefaultBrowserRoute: View {
    /// The Home Screen icon, as Settings shows it; nil until it is decoded (its room is kept).
    let icon: UIImage?
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 22

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) { place; row; plain }
            VStack(spacing: 4) {
                place
                HStack(spacing: 7) { row; plain }
            }
            VStack(spacing: 4) { place; row; plain }
        }
        .font(.subheadline.weight(.semibold))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In Settings, choose Browser App, then Plain.")
        .accessibilityIdentifier("introDefaultRoute")
    }

    private var place: some View {
        Text("In Settings:").fontWeight(.regular).lineLimit(1)
    }

    private var row: some View {
        Text("Browser App \(Text(verbatim: "›").foregroundStyle(IntroStyle.text.opacity(0.5)))")
            .lineLimit(1)
    }

    private var plain: some View {
        HStack(spacing: 7) {
            ZStack {
                if let icon { Image(uiImage: icon).resizable().interpolation(.high) }
            }
            .frame(width: side, height: side)
            .clipShape(.rect(cornerRadius: side * 0.225, style: .continuous))
            Text("Plain").lineLimit(1)
        }
    }
}
#endif
