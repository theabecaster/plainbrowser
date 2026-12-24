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
                .frame(height: max(0, IntroLayout.reserve(step, safeHeight: model.spreadHeight)))
            mark
            if step == .messages {
                // The sign-in is on the page: it all scrolls, so the open field stays above the
                // keyboard.
                MessagesScrollPage { scroll, height, room in
                    VStack(spacing: 0) {
                        Spacer(minLength: 16)
                        stack(buttonsInside: true, scroll: scroll, room: room)
                        Spacer(minLength: 16)
                    }
                    .frame(minHeight: height)
                }
                .padding(.horizontal, 24)
            } else {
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
        }
        .modifier(SpreadHeight(height: model.spreadHeight, keyboardShrinks: step == .messages))
        .padding(.top, model.spreadTop)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(IntroStyle.text)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("intro.\(step.rawValue)")
        .onAppear(perform: refocusAfterLayoutChange)
    }

    /// The one-column group: the words, the picture, its notes and (when it all fits) the buttons.
    private func stack(buttonsInside: Bool, scroll: ScrollViewProxy? = nil, room: CGFloat = 0) -> some View {
        VStack(spacing: 0) {
            heading
            // With a field open the conversation steps aside for it.
            // At the accessibility sizes the default page's example leaves, as on the phone.
            if !(step == .messages && model.messagesEngaged), !(step == .defaultBrowser && typeSize.isAccessibilitySize) {
                IntroStepPicture(step: step, model: model)
                    .padding(.top, step == .promise ? 0 : 22)
                    .accessibilitySortPriority(2)
                    .transition(.opacity)
            }
            notes
            if buttonsInside { actions(scroll: scroll, room: room).padding(.top, 14) }
        }
        .frame(maxWidth: IntroStyle.contentWidth)
        .frame(maxWidth: .infinity)
    }

    /// Two columns (the inner screen in landscape, iPads in landscape), read like a book's
    /// spread: the art leads (the dawn window, the mark and the step's picture), then the headline,
    /// its line and the buttons, at the foot of the trailing column under the thumb. The spread
    /// keeps the phone's margins and stops at `FixedChoices.introWideMaxHeight`, centered. The
    /// top row runs across it on one center line: the rings on the window's sky, the music's glyph
    /// and Skip on the paper over the words, Skip's word on the spread's trailing edge. The
    /// headline and the picture share the center line of the room under the window. Placed from
    /// the view's coordinates, left to right whatever the language (the view controller swaps the
    /// spans for right to left; `IntroRules.columns` meets them on the Duo's crease).
    func wideBody(words: ClosedRange<CGFloat>, picture: ClosedRange<CGFloat>) -> some View {
        WideColumns(
            words: words.lowerBound - model.safeMinX, wordsWidth: words.upperBound - words.lowerBound,
            picture: picture.lowerBound - model.safeMinX, pictureWidth: picture.upperBound - picture.lowerBound
        ) {
            wordsColumn
        } pictureView: {
            pictureColumn
        }
        .modifier(SpreadHeight(height: model.spreadHeight, keyboardShrinks: step == .messages))
        .padding(.top, model.spreadTop)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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

    private var wideRowTop: CGFloat {
        IntroLayout.rowTop(step, safeHeight: model.spreadHeight, wide: true)
    }

    /// The top row's trailing half: the music's glyph and Skip, ink on the paper over the words.
    /// Skip's word ends on the column's edge (its tap area reaches past it), as the window's edge
    /// ends the art on the other side.
    private var wordsRow: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            MusicToggle(on: .paper)
            if model.showsSkip {
                skipButton(on: .paper)
            } else if model.showsTopNotNow {
                topNotNow(on: .paper)
                    .padding(.trailing, -IntroLayout.controlPadding)
            }
        }
        .frame(height: IntroLayout.topRow)
        .padding(.top, wideRowTop)
        .padding(.trailing, model.wordsRowInset)
        .entrance(step == .promise ? 4 : 0)
        .accessibilitySortPriority(4)
    }

    /// The top row's leading half: the rings (or "Setup", "New in Plain"), white on the window's sky, inset
    /// from its edge as on the phone.
    private var pictureRow: some View {
        HStack(spacing: 0) {
            topRowLeading
                .padding(.leading, IntroLayout.rowInset + IntroLayout.controlPadding)
            Spacer(minLength: 0)
        }
        .frame(height: IntroLayout.topRow)
        .padding(.top, wideRowTop)
        .entrance(step == .promise ? 4 : 0)
        .accessibilitySortPriority(4)
    }

    private var wordsColumn: some View {
        VStack(spacing: 0) {
            wordsRow
            Color.clear
                .frame(height: max(0, IntroLayout.wideRoomTop(step, safeHeight: model.spreadHeight) - wideRowTop - IntroLayout.topRow))
            // The headline on the room's center line, level with the picture; the buttons at the
            // foot. Where they can't both fit, the words scroll above the buttons.
            if step == .messages {
                // The sign-in is on the page: it all scrolls, so the open field stays above the
                // keyboard.
                MessagesScrollPage { scroll, height, room in
                    CenteredAboveFoot(minHeight: height) {
                        wordsStack
                        actions(scroll: scroll, room: room)
                    }
                }
            } else {
                ViewThatFits(in: .vertical) {
                    CenteredAboveFoot {
                        wordsStack
                        actions
                    }
                    VStack(spacing: 0) {
                        ScrollView {
                            wordsStack.padding(.vertical, 16)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .scrollIndicators(.hidden)
                        actions
                    }
                }
            }
        }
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
            pictureRow
            Color.clear
                .frame(height: max(0, IntroLayout.reserve(step, safeHeight: model.spreadHeight, wide: true)))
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
    }

    /// The default-browser step's mark, standing on the window's sill (its promise-step twin is
    /// the view controller's, which moves).
    @ViewBuilder private var mark: some View {
        if step == .defaultBrowser {
            DefaultBrowserMark(model: model)
        }
    }

    /// The step's headline and the line under it.
    @ViewBuilder private var heading: some View {
        Group {
            switch step {
            case .promise:
                DisplayText("The web, *plainly*.")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
                Text("Nothing in the way of the page.")
                    .font(.title3)
                    .opacity(0.75)
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
                    .entrance(2)
            case .inside:
                DisplayText("Built to stay\n*out of your way*")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
            case .icon:
                DisplayText("Pick your *icon*")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
                Text("For your Home Screen. Change it any time in Settings.")
                    .font(.body)
                    .opacity(0.72)
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                    .entrance(2)
            case .blocking:
                DisplayText("The page, minus the *junk*")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
            case .browseForMe:
                DisplayText("Let Plain *browse* for you")
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
            case .messages:
                MessagesHeading(model: model)
                    .accessibilityFocused($headingFocused)
            case .defaultBrowser:
                DefaultBrowserHeadline(model: model, focused: $headingFocused)
                    .entrance(2)
            case .packages:
                PackagesHeading()
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
            case .frameless:
                FramelessHeading()
                    .accessibilityFocused($headingFocused)
                    .entrance(1)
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
                DefaultBrowserLine()
            case .packages:
                PackagesLine()
                    .entrance(3)
            case .frameless:
                FramelessLine()
                    .entrance(3)
            default:
                EmptyView()
            }
        }
        // The default page's line comes after its example, as on the phone.
        .accessibilitySortPriority(step == .defaultBrowser ? 1.5 : 3)
    }

    /// The buttons, no wider than `FixedChoices.introButtonMaxWidth`, last for VoiceOver.
    private var actions: some View { actions(scroll: nil, room: 0) }

    /// The same, with the Messages step's sign-in told the page it scrolls in.
    @ViewBuilder private func actions(scroll: ScrollViewProxy?, room: CGFloat) -> some View {
        Group {
            if step == .messages {
                MessagesForm(model: model, scroll: scroll, room: room).entrance(4)
            } else {
                buttons
            }
        }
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
            if model.messagesFlow?.stage == .notifications {
                // The Turn On card: what a friend's message will look like.
                NotificationPreviewBanner()
            } else {
                MessagesConversation()
                    .entrance(3)
            }
        case .defaultBrowser:
            // Shown, not told: a link from another app opening in Plain, already blocked.
            LinkHandoffDemo()
                .entrance(3)
        case .packages:
            PackagesDemo(model: model)
                .entrance(2)
        case .frameless:
            FramelessPicture()
                .entrance(2)
        }
    }
}

/// The inside step's sheets, one per feature (the phone's rows).
private struct IntroFeatureRows: View {
    let canUnfold: Bool

    private var rows: [(symbol: String, title: String, detail: String)] {
        [
            ("shield.lefthalf.filled", String(localized: "Blocking Everywhere"), String(localized: "Ads, trackers and cookie banners stay off every site.")),
            ("archivebox.fill", String(localized: "Tabs Tidy Themselves"), String(localized: "Tabs you leave for a week move to a searchable archive.")),
            (Glyph.privateMark.rawValue, String(localized: "Private Tabs"), String(localized: "No history, and their site data goes when you close them.")),
            ("shippingbox.fill", String(localized: "Packages, Tracked"), String(localized: "Tracking numbers in chats open the carrier's page.")),
        ] + (canUnfold ? [("rectangle.split.2x1.fill", String(localized: "Made for iPhone Duo"), String(localized: "Unfold for two pages side by side."))] : [])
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

/// The wide layout's words column: the words centered in the room, the buttons at its foot.
/// The words rise only as far as they must to keep `IntroLayout.wideButtonGap` over the buttons.
/// Its ideal height is the two stacked, so a `ViewThatFits` falls back to scrolling where they
/// don't fit.
private struct CenteredAboveFoot: Layout {
    static let gap = IntroLayout.wideButtonGap
    /// In a scroll view (which proposes no height): at least this tall, so the foot sits at the
    /// bottom of the room while it fits.
    var minHeight: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        // An unspecified or infinite proposal (a probe) gets the parts' own size, never infinity.
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let proposedHeight = proposal.height.flatMap { $0.isFinite ? $0 : nil }
        let width = ProposedViewSize(width: proposedWidth, height: nil)
        let words = subviews[0].sizeThatFits(width), foot = subviews[1].sizeThatFits(width)
        let needed = words.height + Self.gap + foot.height
        return CGSize(width: proposedWidth ?? max(words.width, foot.width), height: max(needed, minHeight ?? proposedHeight ?? 0))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let width = ProposedViewSize(width: bounds.width, height: nil)
        let words = subviews[0].sizeThatFits(width), foot = subviews[1].sizeThatFits(width)
        let footTop = bounds.maxY - foot.height
        subviews[1].place(at: CGPoint(x: bounds.midX, y: footTop), anchor: .top,
                          proposal: ProposedViewSize(width: bounds.width, height: foot.height))
        let centered = bounds.midY - words.height / 2
        let top = max(bounds.minY, min(centered, footTop - Self.gap - words.height))
        subviews[0].place(at: CGPoint(x: bounds.midX, y: top), anchor: .top,
                          proposal: ProposedViewSize(width: bounds.width, height: words.height))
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
/// The Messages step's page in the regular layouts: a scroll view that hands its content the
/// proxy (to keep the open field above the keyboard), its own height (to fill it while it fits)
/// and its visible height over the keyboard (`PassportSignInForm.room`).
private struct MessagesScrollPage<Content: View>: View {
    @ViewBuilder var content: (ScrollViewProxy, CGFloat, CGFloat) -> Content
    @State private var room: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            ScrollViewReader { scroll in
                ScrollView {
                    // The room over the keyboard, where the scroll view says it.
                    content(scroll, room > 0 ? min(room, proxy.size.height) : proxy.size.height, room)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .visibleRoom($room)
            }
        }
    }
}

/// The spread's height. On the Messages step the keyboard may take some of it (the room under it
/// shrinks and the page scrolls); every other step keeps its height whatever happens.
private struct SpreadHeight: ViewModifier {
    let height: CGFloat
    let keyboardShrinks: Bool

    func body(content: Content) -> some View {
        if keyboardShrinks {
            content.frame(maxHeight: height)
        } else {
            content.frame(height: height)
        }
    }
}
#endif
