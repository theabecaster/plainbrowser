#if os(iOS)
import DesignSystem
import os
import PerfSignposts
import SwiftUI

// The Packages update intro's one slide (docs/research/packages-update-intro.md §2; owner,
// 2026-12-18). Informational: the headline, a small chat made of the real pieces (a friend's
// message, then their next message that is only a tracking code, drawn as the package strip
// alone, whose glyph fills in as it is saved: packages-polish, owner 2026-12-19), the saved
// package as Packages lists it, and one line. No buttons of its own: the update's Done is the way
// out.

/// The words the slide shows (EN here; Spanish in the instance doc's table).
enum PackagesIntroWording {
    static let line = String(localized: "Tap a tracking number to open the carrier's page, or save it with a name.")
    static let message = String(localized: "Your shoes shipped!")
    static let name = String(localized: "Shoes")
    static let example = String(localized: "Example: a tracking number in a chat, saved with a name.")
    /// A real UPS test code (its check digit is right): carriers' own examples use it.
    static let code = "1Z999AA10123456784"
    static let carrier = "UPS"
}

/// The phone's step: the headline, the demo and its line, near the window, scrolling where it
/// can't fit (the largest text sizes, the Duo's outer screen at large sizes), like Browse for Me.
struct PackagesStep: View {
    @Bindable var model: IntroModel

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                Spacer(minLength: 0).frame(maxHeight: 28)
                parts
                Spacer(minLength: 0)
            }
            ScrollView {
                VStack(spacing: 0) { parts }
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder private var parts: some View {
        PackagesHeading()
            .padding(.top, 10)
            .entrance(1)
        PackagesDemo(model: model)
            .padding(.top, 18)
            .entrance(2)
        PackagesLine()
            .entrance(3)
    }
}

/// "Packages, tracked", the coral stroke under the word that matters.
struct PackagesHeading: View {
    var body: some View {
        DisplayText(lead: String(localized: "Packages, "), emphasis: String(localized: "tracked"), trail: "")
    }
}

/// The one line under the demo.
struct PackagesLine: View {
    var body: some View {
        Text(PackagesIntroWording.line)
            .font(.subheadline)
            .opacity(0.72)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 360)
            .padding(.top, 14)
    }
}

/// The demo: a friend's message, then their message that is only a code, which a chat draws as
/// the strip alone (`ChatPackageStripView`'s look, drawn in SwiftUI), and once its glyph fills in,
/// the saved package as the Packages place lists it, named, with the way to its carrier's page. It plays once by itself; a fold rebuilds it at
/// its end (`IntroModel.packagesDemoPlayed`). Under Reduce Motion it shows its end at once.
struct PackagesDemo: View {
    @Bindable var model: IntroModel
    @State private var saved = false
    @State private var showsCard = false
    @State private var run: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            bubble
            strip
                .padding(.top, 4)
            card
                .padding(.top, 16)
                .opacity(showsCard ? 1 : 0)
                .offset(y: showsCard || reduceMotion ? 0 : IntroMotion.rise / 2)
        }
        .frame(maxWidth: min(width, IntroStyle.contentWidth))
        // It grows with the text up to the largest standard size, as the other demos do.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PackagesIntroWording.example)
        .accessibilityIdentifier("introPackagesDemo")
        .onAppear(perform: start)
        .onDisappear { run?.cancel() }
    }

    /// A friend's message; the code follows as a message of its own.
    private var bubble: some View {
        Text(PackagesIntroWording.message)
            .font(.body)
            .foregroundStyle(IntroStyle.text)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background {
                let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                shape.fill(Color(uiColor: IntroPaper.sheet))
                    .overlay { shape.strokeBorder(IntroStyle.text.opacity(0.12), lineWidth: 1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The message that is only a code: the strip alone, no bubble around it (the carrier, the
    /// code truncated in the middle, the package glyph at its trailing end, in ink until saved,
    /// then filled in the accent), as wide as its words, like a chat's.
    private var strip: some View {
        HStack(spacing: 6) {
            Text(PackagesIntroWording.carrier)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color(uiColor: Palette.ink))
            Text(PackagesIntroWording.code)
                .font(.footnote.monospaced())
                .foregroundStyle(Color(uiColor: Palette.inkSecondary))
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: saved ? "shippingbox.fill" : "shippingbox")
                .font(.footnote.weight(.semibold))
                .imageScale(.large)
                .foregroundStyle(saved ? Color(uiColor: Palette.accentOnPaper) : Color(uiColor: Palette.ink))
                .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace.downUp))
                .frame(width: 32)
        }
        .padding(.leading, 12)
        .frame(minHeight: 32)
        .background {
            Capsule().fill(Color(uiColor: Palette.paperCard))
                .overlay { Capsule().strokeBorder(Color(uiColor: Palette.paperHairline), lineWidth: 0.5) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The saved package as Packages lists it: its name, the carrier and code, and the way to
    /// the carrier's own page.
    private var card: some View {
        HStack(spacing: 12) {
            Image(systemName: "shippingbox.fill")
                .imageScale(.large)
                .foregroundStyle(Color(uiColor: Palette.accentOnPaper))
            VStack(alignment: .leading, spacing: 2) {
                Text(PackagesIntroWording.name).font(.headline)
                Text("\(PackagesIntroWording.carrier) · \(PackagesIntroWording.code)")
                    .font(.footnote.monospaced())
                    .foregroundStyle(IntroStyle.text.opacity(0.6))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Image(systemName: "arrow.up.forward.app")
                .foregroundStyle(IntroStyle.text.opacity(0.6))
        }
        .padding(14)
        .background(IntroStyle.sheet)
    }

    private func start() {
        guard !model.packagesDemoPlayed, !reduceMotion else {
            // Played before this rebuild, or Reduce Motion: the end, still.
            model.packagesDemoPlayed = true
            saved = true
            showsCard = true
            return
        }
        run?.cancel()
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.introPackagesDemo)
        run = Task {
            defer { Signposts.signposter.endInterval(Signposts.introPackagesDemo, interval) }
            guard await pause(1.0) else { return }
            withAnimation(.snappy(duration: 0.3)) { saved = true }
            model.packagesDemoPlayed = true
            guard await pause(0.45) else { return }
            withAnimation(IntroMotion.enter) { showsCard = true }
        }
    }

    private func pause(_ seconds: Double) async -> Bool {
        try? await Task.sleep(for: .seconds(seconds))
        return !Task.isCancelled
    }
}
#endif
