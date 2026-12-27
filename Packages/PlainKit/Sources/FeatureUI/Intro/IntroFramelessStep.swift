#if os(iOS)
import DesignSystem
import SwiftUI

// The update intro for hiding the controls (docs/research/frameless-plan.md). Informational: the
// headline, a small page that does it (`FramelessDemo`), and one line. Done is the way out.

/// The phone's step: near the window, scrolling where it can't fit, like Packages'.
struct FramelessStep: View {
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
        FramelessHeading()
            .padding(.top, 10)
            .entrance(1)
        FramelessDemo()
            .layoutPriority(1)
            .padding(.top, 24)
            .padding(.bottom, 14)
            .entrance(2)
        FramelessLine()
            .entrance(3)
    }
}

struct FramelessHeading: View {
    var body: some View {
        DisplayText("Just the *page*")
    }
}

struct FramelessLine: View {
    var body: some View {
        Text("Push the address bar off the screen, or tap Hide Controls in More: the clock and every control go away. Tap the bottom edge to bring them back.")
            .font(.subheadline)
            .opacity(0.72)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 360)
            .padding(.top, 14)
    }
}
#endif
