#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import SwiftUI

/// The few style values the FeatureUI screens share. Colors come from `DesignSystem`.
enum Style {
    /// Lagoon Blue, the one accent color: actions and checkmarks, a step deeper on paper so it
    /// reads as text.
    static let accent = Color(uiColor: Palette.accentOnPaper)
    /// Text on paper, and its supporting step.
    static let ink = Color(uiColor: Palette.ink)
    static let inkSecondary = Color(uiColor: Palette.inkSecondary)
    /// A swipe's Delete: the system's red, which the sheets' accent tint would otherwise turn
    /// Lagoon blue, making a destructive action look like the main one.
    static let destructive = Color(uiColor: .systemRed)
    /// A card of rows, and the hairline between them.
    static let card = Color(uiColor: Palette.paperCard)
    static let hairline = Color(uiColor: Palette.paperHairline)
}

/// Copy Link from a row's menu: the link on the pasteboard and the success haptic, as the page
/// menu's Copy Link does (it leaves nothing else on screen).
@MainActor
func copyLink(_ url: URL) {
    Signposts.signposter.emitEvent(Signposts.copyLink, "sheet")
    // Without its tracking parameters (`LinkTracking`): a copy goes to other people.
    let clean = LinkTracking.cleaned(url, for: .sharing)
    if clean != url { Signposts.signposter.emitEvent(Signposts.linkTrackingRemoved, "copy") }
    UIPasteboard.plain.url = clean
    Haptic.success.play()
}

extension View {
    /// A sheet's list on Plain's paper: the textured ground behind it and ink text. Supporting
    /// text (footers, values, a row's address) asks for `.secondary`, which here is the ink's
    /// secondary step; the ink replaces the system's own footer gray, so each footer says so.
    /// Native in every other way. For a `ScrollView`; a `List` takes `paperList()`.
    func paperSheet() -> some View {
        modifier(PaperSheetModifier())
    }

    /// `paperSheet()` for a `List`, with the one top margin and the one gap between cards every
    /// paper list has: the system's own left some 35 to 44 pt of nothing over the first card and
    /// between short ones. Give the rows `paperRows()`.
    func paperList() -> some View {
        paperSheet().paperListSpacing()
    }

    /// The spacing alone, for a `List` whose sheet has its paper around more than the list.
    func paperListSpacing() -> some View {
        contentMargins(.top, Spacing.l, for: .scrollContent)
            .listSectionSpacing(Spacing.xl)
    }

    /// Rows on a lifted paper card with ink hairlines. Put it on the rows, a `ForEach` or a
    /// `Section`: one flat color per row, no texture or shadow, so lists scroll at full rate.
    func paperRows() -> some View {
        modifier(PaperRowsModifier())
    }

    /// A sheet's first screen: its title, Done and an optional leading control in a header pinned
    /// above the list. Not the navigation bar: at a compact height (the Duo's outer screen) the
    /// system hides a sheet's bar as the list scrolls, and the title and Done went with it;
    /// asking for a visible bar (`toolbarVisibility(.visible)`) did not keep it (lead's call,
    /// 2026-11-27). `navigationTitle` stays for VoiceOver and the pushed screens. Without
    /// `onDone` Done dismisses the sheet.
    func sheetTitle(_ title: String, onDone: (() -> Void)?, @ViewBuilder leading: () -> some View) -> some View {
        modifier(SheetHeaderModifier(title: title, leading: leading(), trailing: SheetDone(onDone: onDone)))
    }

    /// The same, with the title drawn only while `shows`: a screen whose own header names it
    /// (Info) keeps the bar empty until that name scrolls away. The title stays the screen's
    /// name for navigation and VoiceOver.
    func sheetTitle(_ title: String, shows: Bool, onDone: (() -> Void)?, @ViewBuilder leading: () -> some View) -> some View {
        modifier(SheetHeaderModifier(title: title, titleShows: shows, leading: leading(), trailing: SheetDone(onDone: onDone)))
    }

    /// The pinned header with both sides given: a sheet whose trailing button changes with its
    /// state (Favorites while editing: Done ends the editing, not the sheet).
    func sheetTitle(_ title: String, @ViewBuilder leading: () -> some View, @ViewBuilder trailing: () -> some View) -> some View {
        modifier(SheetHeaderModifier(title: title, leading: leading(), trailing: trailing()))
    }

    /// The same, with nothing on the leading side.
    func sheetTitle(_ title: String, onDone: (() -> Void)?) -> some View {
        sheetTitle(title, onDone: onDone) { EmptyView() }
    }

    /// A screen pushed inside a sheet: the same pinned header with Back in place of Done.
    func sheetTitle(_ title: String) -> some View {
        modifier(SheetHeaderModifier(title: title, leading: SheetBack(), trailing: EmptyView()))
    }
}

extension EnvironmentValues {
    /// The sheet speaks for private tabs (Search Tabs over the private list): Night instead of
    /// Paper, drawn dark, as the private search sheet is (docs/ui-reference.md, "Private mode
    /// shows in the chrome itself"). The host sets the dark appearance, so ink and the keyboard
    /// follow.
    @Entry var sheetIsNight = false
}

/// The sheet's ground: Paper, or Night for a private sheet.
struct SheetGround: View {
    @Environment(\.sheetIsNight) private var isNight

    var body: some View {
        if isNight { Color(uiColor: Palette.night) } else { PaperBackground() }
    }
}

private struct PaperSheetModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background { SheetGround().ignoresSafeArea() }
            .foregroundStyle(Style.ink, Style.inkSecondary, Style.inkSecondary)
    }
}

private struct PaperRowsModifier: ViewModifier {
    @Environment(\.sheetIsNight) private var isNight

    func body(content: Content) -> some View {
        content
            .listRowBackground(isNight ? Color(uiColor: Palette.nightLifted) : Style.card)
            .listRowSeparatorTint(Style.hairline)
            .listSectionSeparatorTint(Style.hairline)
    }
}

private struct SheetHeaderModifier<Leading: View, Trailing: View>: ViewModifier {
    let title: String
    var titleShows = true
    let leading: Leading
    let trailing: Trailing

    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .toolbar(.hidden, for: .navigationBar)
            // The hidden bar took the swipe back with it: pushed screens keep it (`SwipeBack`).
            .keepsSwipeBack()
            .safeAreaInset(edge: .top, spacing: 0) {
                SheetHeader(title: title, titleShows: titleShows, leading: leading, trailing: trailing)
            }
    }
}

/// The pinned header: the title in New York, semibold, at the bar title's size, centered between
/// the two sides. It grows with Dynamic Type up to the point where it would crowd the buttons, as
/// the system title does. Opaque paper, so rows scroll under it out of sight.
struct SheetHeader<Leading: View, Trailing: View>: View {
    let title: String
    var titleShows = true
    let leading: Leading
    let trailing: Trailing
    /// The header's safe area insets at its sides (the system's vertical bar, a landscape notch).
    @State private var safeInsets = EdgeInsets()

    /// How far the title shrinks before it truncates: a long title at the accessibility sizes
    /// keeps its last word (most are one or two words) without turning small beside Done.
    static var titleScaleFloor: CGFloat { 0.8 }

    /// The list's card margin: 16 pt, in a compact sheet and in the Duo's regular-width inner
    /// sheet alike (measured, 2026-11-28; the largest iPhones' lists take 20).
    private let margin = Spacing.l

    var body: some View {
        #if DEBUG
        let _ = SheetDragTrace.body("header")
        #endif
        // The two sides sit in the corners and the title is centered on the header, clear of both
        // (`SheetHeaderLayout`): at the accessibility sizes it first leaves the center for the
        // free room, then scales down a little, then truncates, and never meets Done or Back.
        SheetHeaderLayout(gap: Spacing.m) {
            side(leading)
            Text(title)
                .font(.system(.headline, design: .serif))
                .foregroundStyle(Style.ink)
                .lineLimit(1)
                .minimumScaleFactor(Self.titleScaleFloor)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .opacity(titleShows ? 1 : 0)
                .accessibilityAddTraits(.isHeader)
            side(trailing)
        }
        .frame(minHeight: Metrics.tapTarget)
        // Done, Back and Clear line up with the edges of the list's cards. As for the cards, the
        // safe area counts toward the margin: where the system's vertical bar takes a side (the
        // Duo's outer screen) Done meets the cards' edge beside it instead of 16 pt further in.
        .padding(.leading, max(0, margin - safeInsets.leading))
        .padding(.trailing, max(0, margin - safeInsets.trailing))
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: {
            #if DEBUG
            SheetDragTrace.body("headerInsets")
            #endif
            safeInsets = $0
        }
        .padding(.top, 12)
        .padding(.bottom, 6)
        .background { SheetGround().ignoresSafeArea(edges: [.top, .horizontal]) }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Style.hairline).frame(height: 0.5)
        }
    }

    /// A side's buttons keep one line at their full width and stop growing where the title does;
    /// the title truncates first. At the accessibility sizes Done wrapped a letter or two per
    /// line ("D / on / e") beside "Archived Tabs".
    private func side(_ content: some View) -> some View {
        // In a ZStack, so an empty side is still one (zero-width) part of the layout.
        ZStack { content }
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .fixedSize()
    }
}

/// The header's three parts: leading in the leading corner, trailing in the trailing corner, the
/// title centered on the header (not on the space between the sides) and never closer than `gap`
/// to a side. A title too wide for that leaves the center for the free room beside it; one wider
/// than all the room between the sides gets that room, and shrinks, then truncates, in it.
struct SheetHeaderLayout: Layout {
    let gap: CGFloat

    /// The title's center and the width it gets, for its own full width `ideal`.
    static func titlePlace(ideal: CGFloat, in width: CGFloat, leading: CGFloat, trailing: CGFloat, gap: CGFloat) -> (center: CGFloat, room: CGFloat) {
        // An empty side has no control to keep clear of.
        let start = leading > 0 ? leading + gap : 0
        let end = width - (trailing > 0 ? trailing + gap : 0)
        let room = max(0, end - start)
        let half = min(ideal, room) / 2
        return (min(max(width / 2, start + half), max(start, end) - half), room)
    }

    private func titlePlace(in width: CGFloat, _ subviews: Subviews) -> (center: CGFloat, room: CGFloat) {
        Self.titlePlace(
            ideal: subviews[1].sizeThatFits(.unspecified).width, in: width,
            leading: subviews[0].sizeThatFits(.unspecified).width,
            trailing: subviews[2].sizeThatFits(.unspecified).width, gap: gap
        )
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let width = proposal.width ?? (subviews.map { $0.sizeThatFits(.unspecified).width }.reduce(0, +) + 2 * gap)
        let title = subviews[1].sizeThatFits(ProposedViewSize(width: titlePlace(in: width, subviews).room, height: nil))
        let height = max(title.height, subviews[0].sizeThatFits(.unspecified).height, subviews[2].sizeThatFits(.unspecified).height)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let title = titlePlace(in: bounds.width, subviews)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(
            at: CGPoint(x: bounds.minX + title.center, y: bounds.midY), anchor: .center,
            proposal: ProposedViewSize(width: title.room, height: nil)
        )
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

extension EnvironmentValues {
    /// The list is as narrow as a side pane (`FixedChoices.timedRowOneLineWidth`): its rows' times
    /// go under the titles (`TimedRowLabel`). The list says it once, so no row measures itself.
    @Entry var listIsNarrow = false
}

/// A list row's text: the title, the address under it and when, at the trailing end. From the
/// first accessibility text size the time goes under the address and the title may take two
/// lines: beside a large time the title was cut to a word ("The Verg…", clarity audit 14). In a
/// narrow list (the side pane) the time follows the address, and the title has the whole width.
struct TimedRowLabel: View {
    let title: String
    let detail: String
    let time: String
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.listIsNarrow) private var isNarrow

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary).lineLimit(2)
                if !detail.isEmpty { detailText }
                timeText
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if isNarrow {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary).lineLimit(1)
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    if !detail.isEmpty { detailText }
                    timeText.lineLimit(1).fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary).lineLimit(1)
                    if !detail.isEmpty { detailText }
                }
                Spacer(minLength: 0)
                timeText
            }
        }
    }

    private var detailText: some View {
        Text(detail)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var timeText: some View {
        Text(time)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }
}

/// Done, in the header's trailing corner: the sheet's one confirming action, in semibold.
struct SheetDone: View {
    var onDone: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button("Done") {
            if let onDone { onDone() } else { dismiss() }
        }
        .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
    }
}

/// Back, on a pushed screen.
struct SheetBack: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button { dismiss() } label: {
            Label("Back", systemImage: "chevron.backward").labelStyle(.iconOnly)
        }
        .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
        .accessibilityIdentifier("BackButton")
    }
}

/// A control in a sheet's header (Done, Back, History's Clear, Favorites' Edit): the
/// accent on the header's paper, no glass, as the search sheet's Cancel. Liquid Glass is for the
/// floating controls over a page (docs/ui-reference.md); a glass capsule on the opaque header read
/// as a pasted-on chip. The target is at least 44 pt; a press dims the label, as UIKit's plain
/// buttons do. The header's sides stop it growing where the title does (`SheetHeader.side`); a
/// long press shows it in the Large Content Viewer, as the system bar's buttons do past that size.
struct SheetHeaderButtonStyle: ButtonStyle {
    var font: Font = .body
    /// Where a label narrower than the target sits in it: toward the header's edge, so a symbol
    /// lines up with the cards' edge as text does (Back's chevron sat 14 pt in).
    var alignment: Alignment = .center
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font)
            .foregroundStyle(isEnabled ? Style.accent : Style.inkSecondary)
            .accessibilityShowsLargeContentViewer()
            .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget, alignment: alignment)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.35 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// A rare destructive action on an account screen (the Passport's Delete Account): red text in
/// the body's regular weight, no fill, border or card, last on the screen and set apart from the
/// rows (docs/ui-reference.md, "Quiet destructive actions"). The target is the words plus a
/// margin, at least 44 pt, never the screen's width, so a tap beside it does nothing; a press
/// dims the words, as UIKit's plain buttons do. Disabled, the red fades.
struct QuietDestructiveButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body)
            .foregroundStyle(Style.destructive)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Spacing.l)
            .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.35 : (isEnabled ? 1 : 0.45))
            // The press, as the sheet header's and a comment's actions dim (docs/ui-motion.md).
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

/// A list's search field as its first row, under the pinned header: it scrolls away with the
/// rows, as in Safari's history (docs/decisions.md, "Search field"). Put it first in the `List`.
struct SheetSearchRow: View {
    let prompt: String
    @Binding var text: String
    /// The field's focus, for a sheet that opens with the keyboard up (Search Tabs).
    var focus: FocusState<Bool>.Binding?
    /// The field's identifier (UI tests).
    var identifier: String?
    @Environment(\.sheetIsNight) private var isNight

    var body: some View {
        HStack(spacing: 6) {
            // A private sheet's field carries the private mark in Horizon, as the private
            // address field does.
            Group {
                if isNight {
                    Image(systemName: "hand.raised.fill").foregroundStyle(Color(uiColor: Palette.horizon))
                } else {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                }
            }
            .accessibilityHidden(true)
            field
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityAddTraits(.isSearchField)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Label("Clear", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        // A step darker than the cards, as the system's search field is: it reads as a field.
        .background(Style.ink.opacity(0.07), in: Capsule())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    }

    @ViewBuilder private var field: some View {
        let field = TextField(prompt, text: $text).accessibilityIdentifier(identifier ?? "")
        if let focus { field.focused(focus) } else { field }
    }
}

/// A row's title and its current value ("Search Engine", "Google"): `LabeledContent` with the value
/// in the ink's secondary step, since the sheet's ink would otherwise flatten it to the title's.
struct ValueLabel: View {
    let title: String
    /// Nil: the row has none now.
    let value: String?
    /// What VoiceOver reads for a value that is short on screen ("2": "2 friend requests").
    let spokenValue: String?
    /// The row's leading symbol (an SF Symbol name), or none.
    let glyph: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: String, value: String?, spokenValue: String? = nil, glyph: String? = nil) {
        self.title = title
        self.value = value
        self.spokenValue = spokenValue
        self.glyph = glyph
    }

    var body: some View {
        if let glyph { GlyphRow(glyph: glyph) { words } } else { words }
    }

    private var words: some View {
        LabeledContent {
            if let value {
                // At the largest sizes a word can be wider than the row: it breaks at a syllable,
                // with a hyphen, as the name beside it does ("rastreado / res" had none).
                Text(typeSize.isAccessibilitySize ? Hyphenation.softened(value) : value)
                    .monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel(spokenValue ?? value)
            }
        } label: {
            Text(title).foregroundStyle(Style.ink)
        }
    }
}

/// Where a long word may break, in the app's language.
enum Hyphenation {
    /// `text` with a soft hyphen at each syllable of its long words: it shows, as a hyphen, only
    /// where a line breaks there. Words with anything but letters (an address, a handle, a number)
    /// stay as they are.
    static func softened(_ text: String, locale: Locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")) -> String {
        guard CFStringIsHyphenationAvailableForLocale(locale as CFLocale) else { return text }
        return text.split(separator: " ", omittingEmptySubsequences: false).map { word in
            guard word.count >= shortestWord, word.allSatisfy(\.isLetter) else { return String(word) }
            let string = String(word) as CFString
            let softened = NSMutableString(string: String(word))
            let whole = CFRange(location: 0, length: CFStringGetLength(string))
            var end = whole.length
            // Last syllable first, so a hyphen put in never moves the places still to come.
            while true {
                let place = CFStringGetHyphenationLocationBeforeIndex(string, end, whole, 0, locale as CFLocale, nil)
                guard place != kCFNotFound, place > 0, place < end else { break }
                softened.insert("\u{00AD}", at: place)
                end = place
            }
            return softened as String
        }.joined(separator: " ")
    }

    /// Shorter words fit a line at every text size ("Sistema", "Original").
    private static let shortestWord = 10
}

/// A row's leading symbol in its own column, and beside it whatever the row says. A value the
/// system moves under the name (large text, a long language) so starts where the name does: with
/// the symbol inside the name's own label, the value went back under the symbol.
struct GlyphRow<Content: View>: View {
    let glyph: String
    @ViewBuilder let content: Content
    /// One column for every row's symbol, so the names start in one line; it grows with the text.
    @ScaledMetric(relativeTo: .body) private var glyphColumn: CGFloat = 28

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            Image(systemName: glyph)
                .foregroundStyle(Style.accent)
                .frame(width: glyphColumn)
                .accessibilityHidden(true)
            content
                // The row's hairline starts under the name, as under a Label's.
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
    }
}

/// A row that picks one of a few values from a menu: `ValueLabel`'s row with the value in the
/// accent. The whole row opens the menu, from the card's edge to its other edge. Not a menu-style
/// `Picker`: with the symbol inside its label a wrapped value went back under the symbol, with the
/// symbol beside it a tap there did nothing, and the system's own button set the wrapped value in
/// from the name.
struct ChoiceRow<Choice: Hashable>: View {
    let name: String
    let glyph: String
    let choices: [Choice]
    let title: KeyPath<Choice, String>
    @Binding var selection: Choice

    init(_ name: String, glyph: String, choices: [Choice], title: KeyPath<Choice, String>, selection: Binding<Choice>) {
        self.name = name
        self.glyph = glyph
        self.choices = choices
        self.title = title
        _selection = selection
    }

    var body: some View {
        Menu {
            Picker(name, selection: $selection) {
                ForEach(choices, id: \.self) { Text($0[keyPath: title]).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            GlyphRow(glyph: glyph) {
                LabeledContent {
                    HStack(spacing: Spacing.xs) {
                        Text(selection[keyPath: title])
                        Image(systemName: "chevron.up.chevron.down").imageScale(.small).accessibilityHidden(true)
                    }
                    .foregroundStyle(Style.accent)
                } label: {
                    Text(name).foregroundStyle(Style.ink)
                }
            }
            // A menu centers its label's lines.
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            // The menu's button is only as large as its label, and the list keeps its margins
            // around that: a touch in them (20 pt at the ends, 16 over and under the words) went to
            // the cell and did nothing. The label takes the margins in; the row's layout does not
            // see it. What reaches past the card is the cell's to cut.
            .padding(.horizontal, Self.reachAcross)
            .padding(.vertical, Self.reachDown)
            .contentShape(Rectangle())
        }
        .padding(.horizontal, -Self.reachAcross)
        .padding(.vertical, -Self.reachDown)
    }

    /// At least the list's margins around a row's content.
    private static var reachAcross: CGFloat { Spacing.xl }
    private static var reachDown: CGFloat { Spacing.l }
}

/// A Settings row's name with its leading symbol: the row glyph of docs/ui-motion.md §2.2 (body
/// size, regular, in the accent), as the Passport's rows draw theirs. The symbol only marks the
/// row; VoiceOver reads the name.
struct SettingsLabel: View {
    let title: String
    let glyph: String

    init(_ title: String, glyph: String) {
        self.title = title
        self.glyph = glyph
    }

    // Not a `Label`: inside a row with a value, at the accessibility sizes, a Label's name
    // wrapped back under its symbol (design round, 2026-12-09). The name keeps its own column.
    var body: some View {
        GlyphRow(glyph: glyph) { Text(title).foregroundStyle(Style.ink) }
    }
}

/// A sheet's empty state on paper (docs/state-rules.md §6, Sheets): the symbol and one sentence
/// in the ink's secondary step, body text, as the start screen's sentence. The system's
/// `ContentUnavailableView` sets the sentence as a bold black title, which nothing else in Plain
/// uses. An optional footer is one more quiet line under it.
struct PaperEmptyState: View {
    let message: String
    let systemImage: String
    var footer: String?
    /// The sentence with a symbol in it (the More button, as the bar draws it), shown in place of
    /// `message`, which VoiceOver then reads.
    var symbolMessage: Text?
    /// The one main button an empty state may have (ui-reference, "Empty and first-run
    /// states"): Packages' Add Package.
    var action: PaperEmptyAction?

    var body: some View {
        VStack(spacing: Spacing.l) {
            VStack(spacing: Spacing.s) {
                Image(systemName: systemImage)
                    .font(.title)
                    .foregroundStyle(Style.inkSecondary)
                    .accessibilityHidden(true)
                    .padding(.bottom, Spacing.xs)
                (symbolMessage ?? Text(message))
                    .font(.body)
                    .foregroundStyle(Style.inkSecondary)
                    .accessibilityLabel(message)
                if let footer {
                    Text(footer)
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("sheetEmptyState")
            // Its own element after the sentence.
            if let action {
                Button(action.title, systemImage: action.systemImage, action: action.perform)
                    .font(.body.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .tint(Style.accent)
                    .accessibilityIdentifier(action.identifier)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// An empty state's main button.
struct PaperEmptyAction {
    let title: String
    let systemImage: String
    let identifier: String
    let perform: () -> Void
}

/// The empty states that point at the page sheet show its button, More, as the bar draws it:
/// a first-time user knows the button by its picture, and nothing on screen is called "the page
/// menu".
extension Wording {
    private static var more: Image { Image(systemName: "ellipsis") }
    static var favoritesEmptySymbol: Text { Text("Tap \(more) on a page, then Favorite.") }
    static var readingListEmptySymbol: Text { Text("Tap \(more) on a page, then Read Later.") }
}

/// A read that failed, in place of the list: one sentence and Try Again (docs/state-rules.md §6,
/// Sheets). Never the empty state.
struct ReadFailedView: View {
    let message: String
    let systemImage: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(message, systemImage: systemImage)
        } actions: {
            Button("Try Again") { Task { await retry() } }
                .accessibilityIdentifier("sheetTryAgain")
        }
    }
}

#endif
