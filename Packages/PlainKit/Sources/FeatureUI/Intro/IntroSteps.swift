#if os(iOS)
import DesignSystem
import SwiftUI

/// The intro's steps after the splash, on paper. A step lifts away like a sheet; the next one's
/// parts arrive one after another (headline, then rows or the demo, then the button), each rising
/// into place. The dawn behind them is `DawnView`, owned by the view controller.
struct IntroStepsView: View {
    @Bindable var model: IntroModel

    var body: some View {
        ZStack {
            if let step = model.step {
                StepView(step: step, model: model)
                    // Rebuilt by a layout change on this step: its parts show at once.
                    .environment(\.introPartsShowAtOnce, model.modeChangedOnStep == step)
                    .id(step)
                    .transition(.asymmetric(insertion: .identity, removal: .introLift))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct StepView: View {
    let step: IntroModel.Step
    @Bindable var model: IntroModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The regular layouts' headline, for VoiceOver after a layout change (`IntroWideSteps`).
    @AccessibilityFocusState var headingFocused: Bool
    @Environment(\.introPartsShowAtOnce) var rebuiltByLayoutChange
    @Environment(\.dynamicTypeSize) var typeSize

    /// A regular-by-regular window (an iPad) is taller than the step needs: the step keeps to the
    /// top, capped, so the window, the headline and the button stay together.
    var capsHeight: Bool { horizontalSizeClass == .regular && verticalSizeClass == .regular }

    var body: some View {
        switch model.mode {
        case .phone: phoneBody
        case .regular: regularBody
        case let .wide(words, picture): wideBody(words: words, picture: picture)
        }
    }

    /// iPhones and the Duo's outer screen (and the layout every screen had before the wide ones).
    private var phoneBody: some View {
        VStack(spacing: 0) {
            topRow
                // On the promise step it waits for the window to open under it (white on paper otherwise).
                .entrance(step == .promise ? 4 : 0)
            Color.clear
                .frame(height: max(0, IntroLayout.reserve(step, safeHeight: model.safeHeight, typing: model.typingOnPhone)))
            content
                .frame(maxWidth: IntroStyle.contentWidth, maxHeight: .infinity)
                .padding(.horizontal, 24)
            // The Messages step's sign-in is part of its page, which scrolls with the keyboard.
            if step != .messages {
                buttons
                    .frame(maxWidth: IntroStyle.contentWidth)
                    .padding(.horizontal, 24)
                    .padding(.top, 14)
                    .padding(.bottom, 12)
            }
        }
        .frame(maxHeight: capsHeight ? IntroLayout.regularMaxHeight : .infinity)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(IntroStyle.text)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("intro.\(step.rawValue)")
        // The window closes to a band while a Messages field is open, and the page moves up with
        // it, on the keyboard's curve.
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.reveal, value: model.typingOnPhone)
        .onChange(of: model.typingOnPhone) { model.onTypingChange?() }
    }

    /// The step rings, the music's glyph and Skip, in white on the dawn window's sky. A setup
    /// page has "Setup" and its own rings in their place, and no Skip: the tour is over. An
    /// update intro has "New in Plain" in the rings' place (the rings after it with two or more
    /// slides) and Skip only between slides (docs/research/update-intro.md §4.1).
    var topRow: some View {
        HStack(spacing: 0) {
            topRowLeading
                .padding(.leading, IntroLayout.rowInset + IntroLayout.controlPadding)
            Spacer()
            // The music's one glyph (the music and the haptic music together), immediately before
            // Skip; there only where it can act (docs/state-rules.md, "Intro"). Skip keeps its
            // place with or without it.
            MusicToggle(on: .sky)
            if model.showsSkip {
                skipButton(on: .sky)
                    .padding(.trailing, IntroLayout.rowInset)
            } else if model.showsTopNotNow {
                topNotNow(on: .sky)
                    .padding(.trailing, IntroLayout.rowInset)
            } else {
                // The glyphs keep Skip's inset from the window's edge.
                Color.clear.frame(width: IntroLayout.rowInset, height: 1)
            }
        }
        .frame(height: IntroLayout.topRow)
        // Exactly the window's width (which stops at its widest on wide screens, the Duo's inner
        // screen): the controls are inset from the window's edges, not the screen's.
        .frame(maxWidth: IntroLayout.windowWidthLimit(model.mode))
        .padding(.horizontal, IntroLayout.windowInset)
        // Below the window's top edge by `rowInset` (centered on a band).
        .padding(.top, IntroLayout.rowTop(step, safeHeight: model.spreadHeight, wide: model.mode.isWide, typing: model.typingOnPhone))
    }

    /// Skip: white on the window's sky, ink on paper (the wide layout's words column). The frame
    /// is inside the label, so the whole target takes the tap (outside the button it only spaced
    /// a 35 x 20 pt target).
    func skipButton(on ground: MusicToggle.Ground) -> some View {
        Button { model.skip() } label: {
            Text("Skip")
                .font(.body.weight(.semibold))
                // Past this the word leaves the window's top on a small screen.
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .lineLimit(1)
                .foregroundStyle(ground == .sky ? Color.white : IntroStyle.text)
                .padding(.horizontal, IntroLayout.controlPadding)
                .frame(minHeight: 44)
                .contentShape(.rect.inset(by: -IntroLayout.targetOutset))
        }
        .accessibilityIdentifier("introSkip")
        // In onboarding the setup pages still come.
        .accessibilityHint(model.isUpdate ? String(localized: "Ends the introduction") : String(localized: "Skips the tour"))
    }

    /// The account page's Not Now while the form has no room for its own (`formHidesNotNow`), as Skip
    /// looks.
    func topNotNow(on ground: MusicToggle.Ground) -> some View {
        Button { model.messagesNotNow() } label: {
            Text("Not Now")
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(ground == .sky ? Color.white : IntroStyle.text)
                // "Setup"'s cap, beside it in the row: larger, both were cut on a small screen.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, IntroLayout.controlPadding)
                .frame(minHeight: 44)
                .contentShape(.rect.inset(by: -IntroLayout.targetOutset))
        }
        .accessibilityIdentifier("introTopNotNow")
        .transition(.opacity.animation(Motion.quick))
    }

    /// The tour's rings; for a setup page or an update intro, the words that say why it is here,
    /// then rings where there is more than one page.
    @ViewBuilder var topRowLeading: some View {
        let rings = model.rings(for: step)
        let label: (words: String, id: String)? = model.isSetupPage(step) ? (String(localized: "Setup"), "introSetup")
            : model.isUpdate ? (String(localized: "New in Plain"), "updateIntroNewInPlain") : nil
        HStack(spacing: 10) {
            if let label {
                Text(label.words)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    // The row is 44 pt, as Skip's: past the largest plain size the row keeps it.
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityIdentifier(label.id)
            }
            if label == nil || rings.count > 1 {
                StepRings(count: rings.count, current: rings.firstIndex(of: step) ?? 0)
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .promise: PromiseStep()
        case .inside: InsideStep(canUnfold: model.canUnfold)
        case .icon: IconStep(model: model)
        case .blocking: BlockingStep(model: model)
        case .browseForMe: BrowseForMeStep(model: model)
        case .messages: MessagesPage(model: model)
        case .defaultBrowser: DefaultBrowserStep(model: model)
        case .packages: PackagesStep(model: model)
        case .frameless: FramelessStep()
        }
    }

    @ViewBuilder var buttons: some View {
        switch step {
        case .messages:
            MessagesForm(model: model, scroll: nil)
                .entrance(4)
        case .defaultBrowser:
            DefaultBrowserButtons(model: model)
                .entrance(6)
        case .browseForMe:
            BrowseForMeButtons(model: model)
                .entrance(6)
        default:
            Button { model.next() } label: {
                IntroButtonLabel(title: model.onwardTitle)
            }
            .introPrimaryButton()
            .accessibilityIdentifier(model.onwardIdentifier)
            .entrance(step == .promise ? 3 : 6)
        }
    }
}

/// Browse for Me's buttons. One main button stays in its place through the step: Turn On Apple
/// Intelligence while it is off, then the way on (Next, Let’s Go) once it is on or getting ready,
/// only its words changing. What a tap does is decided when it lands, so a tap as the step turns
/// ready never opens Settings again. The line to the switch and Not Now fade out with Turn On;
/// their room stays, so the button does not move.
struct BrowseForMeButtons: View {
    @Bindable var model: IntroModel
    /// Apple Intelligence was off on this step: the line and Not Now keep their room after.
    @State private var keepsRoom = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let turnOn = model.browseForMe == .turnOn
        // At the accessibility sizes the room goes to the step above, which scrolls there.
        let room = turnOn || (keepsRoom && !typeSize.isAccessibilitySize)
        VStack(spacing: 4) {
            if room {
                // Where the switch is: with the button that goes there, so it is on screen at
                // every text size (the step above it may scroll).
                Text("Settings › Apple Intelligence & Siri")
                    .font(.subheadline)
                    .opacity(turnOn ? 0.72 : 0)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
                    .accessibilityHidden(!turnOn)
                    .accessibilityIdentifier(turnOn ? "introAITurnOnLine" : "")
            }
            Button { model.browseForMeMainTapped() } label: {
                IntroButtonLabel(title: turnOn ? String(localized: "Turn On Apple Intelligence") : model.onwardTitle)
                    .contentTransition(.opacity)
            }
            .introPrimaryButton()
            .accessibilityIdentifier(turnOn ? "introTurnOnAI" : model.onwardIdentifier)
            if room {
                Button("Not Now") { if model.browseForMe == .turnOn { model.next() } }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(IntroStyle.text.opacity(0.7))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .opacity(turnOn ? 1 : 0)
                    .allowsHitTesting(turnOn)
                    .accessibilityHidden(!turnOn)
                    .accessibilityIdentifier(turnOn ? "introAINotNow" : "")
            }
        }
        .animation(IntroMotion.crossfade, value: turnOn)
        .onChange(of: turnOn, initial: true) { if turnOn { keepsRoom = true } }
    }
}

/// Where the reader is in the intro: one small ring per step, like the mark's ring; the current
/// one is filled.
struct StepRings: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .strokeBorder(.white.opacity(index == current ? 1 : 0.5), lineWidth: 1.5)
                    .background { if index == current { Circle().fill(.white) } }
                    .frame(width: 9, height: 9)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current + 1) of \(count)")
    }
}

// MARK: Steps

/// "The web, plainly." under the mark (the mark is the splash's, held by the view controller; the
/// step view has already left room for it).
private struct PromiseStep: View {
    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            DisplayText("The web, *plainly*.")
                .entrance(1)
            Text("Nothing in the way of the page.")
                .font(.title3)
                .opacity(0.75)
                .multilineTextAlignment(.center)
                // At the largest sizes on a small screen it shrinks, never cut short.
                .minimumScaleFactor(0.4)
                .padding(.top, 14)
                .entrance(2)
            Spacer(minLength: 20)
            Spacer(minLength: 0)
        }
    }
}

private struct InsideStep: View {
    /// Only where the window can be a foldable's (`IntroRules.showsUnfoldRow`).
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
        ScrollView {
            VStack(spacing: 10) {
                DisplayText("Built to stay\n*out of your way*")
                    .padding(.top, 14)
                    .padding(.bottom, 16)
                    .entrance(1)
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    FeatureRow(symbol: row.symbol, title: row.title, detail: row.detail)
                        .entrance(2 + index)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 8)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
    }
}

/// A sheet of paper with one feature on it: a small ring with the symbol, a title and one line.
struct FeatureRow: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 14) {
            Image(symbol: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(IntroStyle.text.opacity(0.85))
                .frame(width: 38, height: 38)
                .background(IntroStyle.text.opacity(0.05), in: .circle)
                .overlay { Circle().strokeBorder(IntroStyle.text.opacity(0.22), lineWidth: 1.5) }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).opacity(0.68)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(IntroStyle.sheet)
        .accessibilityElement(children: .combine)
    }
}

private struct IconStep: View {
    @Bindable var model: IntroModel
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = 92
    /// Two columns while two tiles fit; one at the largest text sizes.
    private var columns: [GridItem] { [GridItem(.adaptive(minimum: tile + 40), spacing: 20)] }

    /// The header's and the grid's own heights, to tell how much room the step has left over.
    @State private var headerHeight: CGFloat = 0
    @State private var gridHeight: CGFloat = 0
    /// The gap above the grid with no extra room.
    private static let gridGap: CGFloat = 28
    /// Under this height the step is full (the Duo's outer screen): nothing moves.
    private static let roomyHeight: CGFloat = 520

    /// On a tall screen the grid would hang under the text with the rest of the step empty: a
    /// third of the room left over goes above the grid, so it sits a little above the middle.
    private func gap(viewport: CGFloat) -> CGFloat {
        guard viewport > Self.roomyHeight, headerHeight > 0, gridHeight > 0 else { return Self.gridGap }
        let spare = viewport - headerHeight - Self.gridGap - gridHeight
        return Self.gridGap + max(0, spare) / 2
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        DisplayText("Pick your *icon*")
                            .padding(.top, 14)
                            .entrance(1)
                        Text("For your Home Screen. Change it any time in Settings.")
                            .font(.body)
                            .opacity(0.72)
                            .multilineTextAlignment(.center)
                            .padding(.top, 10)
                            .entrance(2)
                    }
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { headerHeight = $0 })
                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(Array(AppIconChoice.allCases.enumerated()), id: \.element) { index, choice in
                            IconTile(choice: choice, image: model.iconPreviews[choice], selected: model.icon == choice, size: tile) {
                                withAnimation(Motion.urlFocus) { model.pick(choice) }
                            }
                            .entrance(3 + index)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { gridHeight = $0 })
                    .frame(maxWidth: max(300, 2 * tile + 60))
                    .padding(.top, gap(viewport: proxy.size.height))
                }
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
        .task { await model.loadPreviews() }
    }
}

struct IconTile: View {
    let choice: AppIconChoice
    let image: UIImage?
    let selected: Bool
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                ZStack {
                    if let image {
                        Image(uiImage: image).resizable().interpolation(.high)
                    } else {
                        RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).fill(IntroStyle.text.opacity(0.06))
                    }
                }
                .frame(width: size, height: size)
                .clipShape(.rect(cornerRadius: size * 0.225, style: .continuous))
                .padding(5)
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.225 + 5, style: .continuous)
                        .strokeBorder(IntroStyle.lagoon, lineWidth: selected ? 2.5 : 0)
                }
                .scaleEffect(selected ? 1.04 : 1)
                HStack(spacing: 6) {
                    ZStack {
                        Circle().strokeBorder(IntroStyle.text.opacity(0.35), lineWidth: 1.5)
                        if selected {
                            Circle().fill(IntroStyle.coral)
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)).foregroundStyle(.white)
                        }
                    }
                    .frame(width: 20, height: 20)
                    Text(choice.title).font(.subheadline.weight(.semibold))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(choice.accessibilityDescription)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("introIcon.\(choice.rawValue)")
    }
}

private struct BlockingStep: View {
    @Bindable var model: IntroModel

    var body: some View {
        VStack(spacing: 0) {
            DisplayText("The page, minus the *junk*")
                .padding(.top, 10)
                .entrance(1)
            BlockingDemo(model: model)
                .padding(.top, 18)
                .entrance(2)
        }
    }
}

/// Browse for Me, shown: a question becoming a cited answer, then one line for the device's
/// state. Only where Apple Intelligence can run (`IntroSetup.browseForMe`); the line and the
/// buttons change in place when it is turned on or finishes getting ready.
private struct BrowseForMeStep: View {
    @Bindable var model: IntroModel

    var body: some View {
        // Near the window, with a little more room on a tall screen, and anchored there: when
        // the buttons change (back from Settings) nothing above them moves. Where it can't fit
        // (the largest text sizes) the step scrolls, like the inside step.
        ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                Spacer(minLength: 0).frame(maxHeight: 36)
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
        DisplayText("Let Plain *browse* for you")
            .padding(.top, 10)
            .entrance(1)
        BrowseForMeDemo(model: model)
            // It grows with the text up to the largest standard size; past it the card would push
            // its own answer off the step (VoiceOver reads its label at any size).
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(.top, 18)
            .entrance(2)
        BrowseForMeLines(model: model)
    }
}

/// The Browse for Me step's lines under its demo: the device's state and, once summaries run, the
/// pinch hint. Shared by every layout of the step; its lines sit in the step's own stack.
struct BrowseForMeLines: View {
    @Bindable var model: IntroModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ready = model.browseForMe == .ready
        // Both lines keep their room in every state, the longest status line's included: the
        // step's height never changes as it turns ready, so nothing above it moves (and the
        // step keeps the same one of its two layouts).
        ZStack {
            // Every status line, unseen: the tallest one's room, at any width and text size.
            Group {
                availableLine
                gettingReadyLine
                readyLine
            }
            .hidden()
            .accessibilityHidden(true)
            status
        }
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 360, minHeight: 22)
        .padding(.top, 12)
        .entrance(3)
        // Where summaries run now: the gesture that gets one from any article. The status line's
        // type and quiet ink, one step after it; it fades in when the model gets ready.
        HStack(spacing: 6) {
            Image(systemName: "hand.pinch")
                .accessibilityHidden(true)
            Text("Pinch in on a page to summarize it.")
        }
        .font(.subheadline)
        .opacity(ready ? 0.72 : 0)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 360)
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
        .accessibilityHidden(!ready)
        .accessibilityIdentifier(ready ? "introPinchHint" : "")
        .entrance(4)
        .onChange(of: ready, initial: true) { if ready { IntroTaught.markPinch() } }
    }

    @ViewBuilder private var status: some View {
        switch model.browseForMe {
        case .gettingReady:
            gettingReadyLine
                .accessibilityIdentifier("introAIGettingReady")
        case .ready where model.aiBecameReady:
            readyLine
                .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
                .accessibilityIdentifier("introAIReady")
        case .ready, .turnOn, nil:
            // Off, the same line: the button below says what to do, and the route sits with it.
            availableLine
                .accessibilityIdentifier("introAIAvailableLine")
        }
    }

    private var availableLine: some View {
        Text("Written on this device, with every source cited.")
            .opacity(0.72)
    }

    private var gettingReadyLine: some View {
        HStack(spacing: 8) {
            // A still mark: the line itself is what changes, once the model is ready.
            Image(systemName: "arrow.down.circle")
                .accessibilityHidden(true)
            Text("Apple Intelligence is getting ready…")
        }
        .opacity(0.72)
        .accessibilityElement(children: .combine)
    }

    private var readyLine: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color(uiColor: Palette.accentOnPaper))
                .accessibilityHidden(true)
            Text("Apple Intelligence is ready.")
        }
        .fontWeight(.semibold)
        .accessibilityElement(children: .combine)
    }
}

// MARK: Shared pieces

/// The intro's display line, set in New York (the serif the Reader reads in), with the one word
/// that matters underlined by a coral stroke cut like the mark's fold. One catalog key per line,
/// the underlined words between asterisks ("The web, *plainly*."), so a translation puts them
/// where its own sentence wants them.
struct DisplayText: View {
    private let lead: String
    private let emphasis: String
    private let trail: String
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 36

    /// A line from the catalog, its underlined part between the first pair of asterisks.
    init(_ line: LocalizedStringResource) {
        let parts = Self.parts(of: String(localized: line))
        lead = parts.lead
        emphasis = parts.emphasis
        trail = parts.trail
    }

    /// A line underlined whole, given in its final words (the app's name, a localized title).
    init(emphasis: String) {
        lead = ""
        self.emphasis = emphasis
        trail = ""
    }

    /// Splits a line at its first `*…*` pair: the words before, between and after. A line
    /// without a pair is all lead, with nothing underlined.
    static func parts(of line: String) -> (lead: String, emphasis: String, trail: String) {
        guard let open = line.firstIndex(of: "*"),
              let close = line[line.index(after: open)...].firstIndex(of: "*")
        else { return (line, "", "") }
        return (
            String(line[..<open]),
            String(line[line.index(after: open)..<close]),
            String(line[line.index(after: close)...])
        )
    }

    var body: some View {
        Text("\(lead)\(Text(emphasis).customAttribute(FoldEmphasis()))\(trail)")
            .font(.system(size: size, weight: .semibold, design: .serif))
            .tracking(-0.3)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.7)
            .fixedSize(horizontal: false, vertical: true)
            .textRenderer(FoldUnderline(color: IntroStyle.coral))
            .accessibilityAddTraits(.isHeader)
    }
}

/// Marks the emphasized word of a display line.
struct FoldEmphasis: TextAttribute {}

/// Draws a coral stroke under each emphasized run, below the baseline and behind the letters, with
/// its trailing end cut at the fold's 45 degrees.
struct FoldUnderline: TextRenderer {
    let color: Color

    var displayPadding: EdgeInsets { EdgeInsets(top: 0, leading: 2, bottom: 10, trailing: 10) }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line where run[FoldEmphasis.self] != nil {
                let bounds = run.typographicBounds
                let thickness = max(3, bounds.ascent * 0.13)
                let top = bounds.origin.y + bounds.descent * 0.32
                let left = bounds.origin.x - 1
                let right = bounds.origin.x + bounds.width + 1
                var stroke = Path()
                stroke.move(to: CGPoint(x: left, y: top))
                stroke.addLine(to: CGPoint(x: right + thickness, y: top))
                stroke.addLine(to: CGPoint(x: right, y: top + thickness))
                stroke.addLine(to: CGPoint(x: left, y: top + thickness))
                stroke.closeSubpath()
                context.fill(stroke, with: .color(color))
            }
        }
        for line in layout { context.draw(line) }
    }
}

/// The main button's label: full width.
struct IntroButtonLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 36)
    }
}

extension View {
    /// The intro's one main button: Lagoon Blue Liquid Glass, the app's one action color.
    func introPrimaryButton() -> some View {
        buttonStyle(.glassProminent)
            .tint(IntroStyle.action)
            .controlSize(.large)
    }
}

/// The static Stem mark, for SwiftUI, with its paper shadow so the ring holds its edge on paper.
/// It wears `icon`'s colors: the Home Screen icon's.
struct StemMark: UIViewRepresentable {
    var shadowed = true
    var icon: AppIconChoice
    func makeUIView(context: Context) -> StemMarkView {
        StemMarkView(shadowed: shadowed, theme: SplashTheme.theme(for: icon))
    }
    func updateUIView(_ view: StemMarkView, context: Context) { view.apply(SplashTheme.theme(for: icon)) }
}

enum IntroStyle {
    static let text = Color(uiColor: BrandArt.text)
    static let lagoon = Color(uiColor: BrandArt.lagoon)
    /// Lagoon a step deeper for the main button's fill, so its white label holds 4.5:1.
    static let action = Color(red: 0x23 / 255, green: 0x66 / 255, blue: 0xF0 / 255)
    static let mint = Color(uiColor: BrandArt.mint)
    static let coral = Color(uiColor: BrandArt.coral)
    /// A sheet of paper on the paper: white by day, a lifted night blue by night, with a hairline
    /// edge and a soft shadow.
    static var sheet: some View {
        let shape = RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
        return shape
            .fill(Color(uiColor: IntroPaper.sheet).shadow(.drop(color: Color(uiColor: Palette.floatingShadow).opacity(0.08), radius: 10, y: 4)))
            .overlay { shape.strokeBorder(text.opacity(0.07), lineWidth: 1) }
    }
    /// The column the steps keep to on wide screens (the Duo's inner screen).
    static let contentWidth: CGFloat = 440
    static let cardRadius: CGFloat = 16
}

// MARK: Motion

/// A part of a step arriving: it rises a little into place, after the parts before it.
private struct Entrance: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The step's parts were rebuilt by a layout change (`IntroModel.modeChangedOnStep`): in place.
    @Environment(\.introPartsShowAtOnce) private var atOnce

    func body(content: Content) -> some View {
        content
            .opacity(shown || atOnce ? 1 : 0)
            .offset(y: shown || atOnce || reduceMotion ? 0 : IntroMotion.rise)
            .onAppear {
                guard !atOnce else { return }
                let animation = reduceMotion
                    ? IntroMotion.crossfade
                    : IntroMotion.enter.delay(IntroMotion.enterDelay + Double(index) * IntroMotion.stagger)
                withAnimation(animation) { shown = true }
            }
    }
}

extension View {
    func entrance(_ index: Int) -> some View { modifier(Entrance(index: index)) }
}

extension EnvironmentValues {
    /// The step's parts show at once instead of arriving one after another (`Entrance`).
    @Entry var introPartsShowAtOnce = false
}

/// A step leaving: it lifts off like a sheet of paper, rising a little as it fades. Under Reduce
/// Motion, a plain fade.
private struct Lift: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(active ? 0 : 1)
            .offset(y: active && !reduceMotion ? -IntroMotion.lift : 0)
            .scaleEffect(active && !reduceMotion ? 0.985 : 1)
    }
}

extension AnyTransition {
    static var introLift: AnyTransition {
        .modifier(active: Lift(active: true), identity: Lift(active: false))
    }
}
#endif
