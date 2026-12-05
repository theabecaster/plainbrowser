#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI

// The intro's layouts for windows regular both ways (`IntroLayout.Mode`): the Duo's inner screen
// and iPads. The phone's layout (`StepView.phoneBody`) is untouched; these arrange the same parts
// (the same type, sheets, demos, buttons and entrances) for the room. See docs/decisions.md,
// "Intro on wide screens".

extension StepView {
    /// One column (the inner screen upright, iPads upright, the accessibility text sizes): the
    /// phone's window and mark, then the step and its buttons as one group in the middle of the
    /// room under them, instead of the content hanging from the window and the button pinned to
    /// the bottom with empty paper between.
    var regularBody: some View {
        VStack(spacing: 0) {
            topRow
                .entrance(step == .promise ? 4 : 0)
                .accessibilitySortPriority(4)
            Color.clear
                .frame(height: max(0, IntroLayout.reserve(step, safeHeight: model.safeHeight)))
            mark
            ViewThatFits(in: .vertical) {
                VStack(spacing: 0) {
                    Spacer(minLength: 16)
                    stack(buttonsInside: true)
                    Spacer(minLength: 16)
                }
                VStack(spacing: 0) {
                    ScrollView {
                        stack(buttonsInside: false)
                            .padding(.vertical, 16)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                    actions
                }
            }
            .padding(.horizontal, 24)
        }
        .frame(maxHeight: capsHeight ? IntroLayout.regularMaxHeight : .infinity)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(IntroStyle.text)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("intro.\(step.rawValue)")
        .onAppear(perform: refocusAfterLayoutChange)
    }

    /// The one-column group: the words, the picture, its notes and (when it all fits) the buttons.
    private func stack(buttonsInside: Bool) -> some View {
        VStack(spacing: 0) {
            heading
            IntroStepPicture(step: step, model: model)
                .padding(.top, step == .promise ? 0 : 22)
                .accessibilitySortPriority(2)
            notes
            if buttonsInside { actions.padding(.top, 14) }
        }
        .frame(maxWidth: IntroStyle.contentWidth)
        .frame(maxWidth: .infinity)
    }

    /// Two columns (the inner screen in landscape, iPads in landscape): the words lead, with the
    /// buttons at the foot of their column; the dawn window and the step's picture are beside
    /// them (`IntroRules.columns`, on the Duo's crease). Placed from the view's coordinates, left
    /// to right whatever the language (the view controller swaps the spans for right to left).
    func wideBody(words: ClosedRange<CGFloat>, picture: ClosedRange<CGFloat>) -> some View {
        WideColumns(
            words: words.lowerBound - model.safeMinX, wordsWidth: words.upperBound - words.lowerBound,
            picture: picture.lowerBound - model.safeMinX, pictureWidth: picture.upperBound - picture.lowerBound
        ) {
            wordsColumn
        } pictureView: {
            pictureColumn
        }
        .foregroundStyle(IntroStyle.text)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("intro.\(step.rawValue)")
        .onAppear(perform: refocusAfterLayoutChange)
    }

    /// Rebuilt by a fold, an unfold or a rotation on this step: VoiceOver's element is gone, so
    /// its focus goes to the step's headline once the new arrangement is on screen.
    private func refocusAfterLayoutChange() {
        guard rebuiltByLayoutChange, UIAccessibility.isVoiceOverRunning else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            headingFocused = true
        }
    }

    private var wordsColumn: some View {
        VStack(spacing: 0) {
            // Beside a band, the words center on the room under it, level with the picture.
            if IntroLayout.isBand(step) {
                Color.clear.frame(height: IntroLayout.windowTop + IntroLayout.windowHeight(step, safeHeight: model.safeHeight))
            }
            // Centered in the room above the buttons; it scrolls only where it can't fit.
            ViewThatFits(in: .vertical) {
                VStack(spacing: 0) {
                    Spacer(minLength: 16)
                    wordsStack
                    Spacer(minLength: 16)
                }
                ScrollView {
                    wordsStack.padding(.vertical, 16)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
            }
            actions
        }
        .padding(.horizontal, 24)
    }

    private var wordsStack: some View {
        VStack(spacing: 0) {
            heading
            notes
        }
        .frame(maxWidth: IntroStyle.contentWidth)
        .frame(maxWidth: .infinity)
    }

    private var pictureColumn: some View {
        VStack(spacing: 0) {
            topRow
                .entrance(step == .promise ? 4 : 0)
                .accessibilitySortPriority(4)
            Color.clear
                .frame(height: max(0, IntroLayout.reserve(step, safeHeight: model.safeHeight, wide: true)))
            mark
            switch step {
            case .promise:
                // The tall window and the mark (the view controller's) are the picture.
                Spacer(minLength: 0)
            case .blocking:
                // The mock page takes the room it is given (it clips, at least 220 pt); a window
                // too short for that scrolls.
                ViewThatFits(in: .vertical) {
                    IntroStepPicture(step: step, model: model)
                        .padding(.vertical, 20)
                        .frame(maxHeight: .infinity)
                    ScrollView {
                        IntroStepPicture(step: step, model: model)
                            .padding(.vertical, 16)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                }
                .accessibilitySortPriority(2)
            default:
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 0) {
                        Spacer(minLength: 16)
                        IntroStepPicture(step: step, model: model)
                        Spacer(minLength: 16)
                    }
                    ScrollView {
                        IntroStepPicture(step: step, model: model)
                            .padding(.vertical, 16)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                }
                .accessibilitySortPriority(2)
            }
        }
        .padding(.horizontal, 24)
    }

    /// The default-browser step's mark, standing on the window's sill (its promise-step twin is
    /// the view controller's, which moves).
    @ViewBuilder private var mark: some View {
        if step == .defaultBrowser {
            StemMark(icon: model.icon)
                .frame(width: IntroLayout.markSize, height: IntroLayout.markSize)
                .padding(.top, -(IntroLayout.markSize / 2 + IntroLayout.markLift))
                .entrance(1)
        }
    }

    /// The step's headline and the line under it.
    @ViewBuilder private var heading: some View {
        Group {
            switch step {
            case .promise:
                DisplayText(lead: "The web, ", emphasis: "plainly", trail: ".")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
                Text("Nothing in the way of the page.")
                    .font(.title3)
                    .opacity(0.75)
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
                    .entrance(2)
            case .inside:
                DisplayText(lead: "Built to stay\n", emphasis: "out of your way", trail: "")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
            case .icon:
                DisplayText(lead: "Pick your ", emphasis: "icon", trail: "")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
                Text("For your Home Screen. Change it any time in Settings.")
                    .font(.body)
                    .opacity(0.72)
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                    .entrance(2)
            case .blocking:
                DisplayText(lead: "The page, minus the ", emphasis: "junk", trail: "")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
            case .browseForMe:
                DisplayText(lead: "Let Plain ", emphasis: "browse", trail: " for you")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
            case .messages:
                MessagesHeading()
                    .accessibilityFocused($headingFocused)
            case .defaultBrowser:
                DisplayText(lead: "Make Plain your ", emphasis: "default", trail: "")
                    .accessibilityFocused($headingFocused)
                    .entrance(2)
            }
        }
        .accessibilitySortPriority(3)
    }

    /// What the step says under its picture (or under its headline, beside the picture).
    @ViewBuilder private var notes: some View {
        Group {
            switch step {
            case .browseForMe:
                BrowseForMeLines(model: model)
            case .defaultBrowser:
                Text("Links from every app open here, with blocking on.")
                    .font(.subheadline)
                    .opacity(0.72)
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
                    .entrance(4)
            default:
                EmptyView()
            }
        }
        .accessibilitySortPriority(3)
    }

    /// The buttons, no wider than `FixedChoices.introButtonMaxWidth`, last for VoiceOver.
    private var actions: some View {
        buttons
            .frame(maxWidth: CGFloat(FixedChoices.introButtonMaxWidth))
            .padding(.top, 14)
            .padding(.bottom, 12)
            .accessibilitySortPriority(1)
    }
}

/// The step's picture in the regular layouts: the feature sheets, the icon tiles or the demo.
/// The promise step's picture is the window and the mark (the view controller's).
struct IntroStepPicture: View {
    let step: IntroModel.Step
    @Bindable var model: IntroModel

    var body: some View {
        switch step {
        case .promise:
            EmptyView()
        case .inside:
            IntroFeatureRows(canUnfold: model.canUnfold)
        case .icon:
            IntroIconGrid(model: model)
        case .blocking:
            BlockingDemo(model: model)
                .entrance(2)
        case .browseForMe:
            BrowseForMeDemo(model: model)
                // As on the phone: it grows with the text up to the largest standard size.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .entrance(2)
        case .messages:
            MessagesConversation()
                .entrance(3)
        case .defaultBrowser:
            // Shown, not told: a link from another app opening in Plain, already blocked.
            LinkHandoffDemo()
                .entrance(3)
        }
    }
}

/// The inside step's sheets, one per feature (the phone's rows).
private struct IntroFeatureRows: View {
    let canUnfold: Bool

    private var rows: [(symbol: String, title: String, detail: String)] {
        [
            ("shield.lefthalf.filled", "Blocking Everywhere", "Ads, trackers and cookie banners stay off every site."),
            ("archivebox.fill", "Tabs Tidy Themselves", "Tabs you leave for a week move to a searchable archive."),
            ("eye.slash.fill", "Private Tabs", "No history, and their site data goes when you close them."),
        ] + (canUnfold ? [("rectangle.split.2x1.fill", "Made for iPhone Duo", "Unfold for two pages side by side.")] : [])
    }

    var body: some View {
        VStack(spacing: 10) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                FeatureRow(symbol: row.symbol, title: row.title, detail: row.detail)
                    .entrance(2 + index)
            }
        }
        .frame(maxWidth: IntroStyle.contentWidth)
    }
}

/// The icon step's tiles (the phone's grid).
private struct IntroIconGrid: View {
    @Bindable var model: IntroModel
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = 92
    private var columns: [GridItem] { [GridItem(.adaptive(minimum: tile + 40), spacing: 20)] }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 22) {
            ForEach(Array(AppIconChoice.allCases.enumerated()), id: \.element) { index, choice in
                IconTile(choice: choice, image: model.iconPreviews[choice], selected: model.icon == choice, size: tile) {
                    withAnimation(Motion.urlFocus) { model.pick(choice) }
                }
                .entrance(3 + index)
            }
        }
        .frame(maxWidth: max(300, 2 * tile + 60))
        .task { await model.loadPreviews() }
    }
}

/// Places the two columns at their spans (in the safe area's coordinates), left to right.
private struct WideColumns<Words: View, Picture: View>: View {
    let words: CGFloat
    let wordsWidth: CGFloat
    let picture: CGFloat
    let pictureWidth: CGFloat
    let wordsContent: Words
    let pictureContent: Picture
    @Environment(\.layoutDirection) private var direction

    init(
        words: CGFloat, wordsWidth: CGFloat, picture: CGFloat, pictureWidth: CGFloat,
        @ViewBuilder wordsView: () -> Words, @ViewBuilder pictureView: () -> Picture
    ) {
        self.words = words
        self.wordsWidth = wordsWidth
        self.picture = picture
        self.pictureWidth = pictureWidth
        self.wordsContent = wordsView()
        self.pictureContent = pictureView()
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            wordsContent
                .environment(\.layoutDirection, direction)
                .frame(width: max(0, wordsWidth))
                .frame(maxHeight: .infinity)
                .offset(x: words)
            pictureContent
                .environment(\.layoutDirection, direction)
                .frame(width: max(0, pictureWidth))
                .frame(maxHeight: .infinity)
                .offset(x: picture)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
    }
}
#endif
