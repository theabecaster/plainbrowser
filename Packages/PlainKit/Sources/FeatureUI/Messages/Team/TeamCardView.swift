#if canImport(UIKit)
import BrowserCore
import DesignSystem
import MessagesCore
import UIKit

// The cards inside Plain Team's answers (docs/research/team-friend-design.md §2.1, §6.1, §9.2,
// §10.5): a place card ("Open ›"), the Send to the Team card, the device card
// (docs/research/team-assistant-next.md §2) and the AI card (team-ai-consent). Part of the bubble:
// the answer's text and its card arrive together, with no second pop (§6.3). Measured off the
// main thread by `TeamCardMetrics`; the view places its parts with the same numbers.

/// What a tap on a card asks for.
enum TeamCardAction: Hashable {
    case open(HelpPlace)
    case send
    case edit
    /// Share (true) or Not Now on a device card.
    case device(Bool)
    /// Allow (true) or Not Now on the AI card.
    case ai(Bool)
    /// The Privacy Policy link in the AI card's words: the policy names who processes questions.
    case privacy
    /// The AI card's folded "Automatic answers" line: the card opens again to allow Plain's AI.
    case aiReopen
}

/// The cards' sizes, from the fonts and the width alone: what is on screen (a value, an
/// availability line) never changes a height, so nothing jumps when it is read.
nonisolated enum TeamCardMetrics {
    static let pad: CGFloat = 12
    /// A place row is part of its bubble, not a card in it: its glyph lines up with the bubble's
    /// words, a hairline above it, and the bubble's own text inset above and below its two lines
    /// (team-chat-ui).
    static let rowPadX: CGFloat = 0
    static let rowPadY: CGFloat = ChatMetrics.bubbleInsets.top
    static let glyphSide: CGFloat = 28
    static let gap: CGFloat = 4
    /// Between the bubble's text and its first card, and between cards.
    static let spacing: CGFloat = 8
    static let radius: CGFloat = 12

    static func titleFont(_ fonts: ChatFonts) -> UIFont {
        let base = fonts.cardAuthor
        return base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: 0) } ?? base
    }

    /// A capsule's room around its title (`TeamCapsule`'s content insets).
    static let buttonInsets = NSDirectionalEdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20)

    /// A quiet and a filled button, in the room `width` gives them (origin at the room's top
    /// leading corner; the trailing side as laid out left to right).
    struct Buttons {
        var height: CGFloat
        var filled: CGRect
        var quiet: CGRect
    }

    /// Side by side at the trailing edge, each its title's width, where both fit on one row;
    /// otherwise stacked full width, the filled one on top, each as tall as its title wrapped to
    /// that width: no title is ever cut, at any text size. At least the 44 pt tap target.
    static func buttons(quiet: String, filled: String, width: CGFloat, fonts: ChatFonts) -> Buttons {
        let across = buttonInsets.leading + buttonInsets.trailing
        let down = buttonInsets.top + buttonInsets.bottom
        func lineWidth(_ s: String, _ f: UIFont) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: f]).width) + across }
        let quietWidth = lineWidth(quiet, fonts.cardCaption)
        let filledWidth = lineWidth(filled, fonts.cardAuthor)
        if quietWidth + filledWidth + 4 <= width {
            let row = max(44, ceil(max(fonts.cardCaption.lineHeight, fonts.cardAuthor.lineHeight)) + down)
            let filledFrame = CGRect(x: width - filledWidth, y: 0, width: filledWidth, height: row)
            return Buttons(height: row, filled: filledFrame, quiet: CGRect(x: filledFrame.minX - 4 - quietWidth, y: 0, width: quietWidth, height: row))
        }
        let titleWidth = max(1, width - across)
        let filledHeight = max(44, ChatMeasurer.height(of: filled, font: fonts.cardAuthor, width: titleWidth) + down)
        let quietHeight = max(44, ChatMeasurer.height(of: quiet, font: fonts.cardCaption, width: titleWidth) + down)
        return Buttons(
            height: filledHeight + gap + quietHeight,
            filled: CGRect(x: 0, y: 0, width: width, height: filledHeight),
            quiet: CGRect(x: 0, y: filledHeight + gap, width: width, height: quietHeight)
        )
    }

    struct Place {
        var height: CGFloat
        var title: CGRect
        /// The second line: where it is with its value, or why it can't open now (§2.4).
        var detail: CGRect
        /// The trailing chevron (none while the place can't open).
        var chevron: CGRect
    }

    /// The place's second line: where it is, then its value ("Settings · Google").
    static func placeDetail(_ place: HelpPlace, value: String?) -> String {
        [place.whereLine, value].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// What the second line says: where the place is, or, when it can't open now, why (§2.4).
    /// The whole row opens it, as a list row does, with a chevron at its end (team-chat-ui).
    static func placeLine(detail: String, unavailable line: String?) -> String { line ?? detail }

    /// The chevron's room at the trailing edge: the glyph at the footnote size, and its gap.
    static func chevronRoom(_ fonts: ChatFonts) -> CGFloat { ceil(fonts.cardMeta.pointSize * 0.75) + 10 }

    /// Where a place's name, its line and the chevron go: like a list row, the glyph leading, the
    /// name over one line, the chevron trailing. Every text wraps: nothing is cut at any text size
    /// or width.
    static func place(title: String, line: String, width: CGFloat, fonts: ChatFonts) -> Place {
        let x = rowPadX + glyphSide + 10
        let chevron = chevronRoom(fonts)
        let text = max(1, width - x - rowPadX - chevron)
        let titleHeight = ChatMeasurer.height(of: title, font: titleFont(fonts), width: text)
        let lineHeight = line.isEmpty ? 0 : ChatMeasurer.height(of: line, font: fonts.cardMeta, width: text)
        let second = titleHeight + (lineHeight > 0 ? 2 : 0)
        let content = second + lineHeight
        let glyph = ceil(fonts.cardMeta.pointSize * 0.75)
        return Place(
            height: max(glyphSide, content) + rowPadY * 2,
            title: CGRect(x: x, y: 0, width: text, height: titleHeight),
            detail: CGRect(x: x, y: second, width: text, height: lineHeight),
            chevron: CGRect(x: width - rowPadX - glyph, y: 0, width: glyph, height: content)
        )
    }

    /// A place row's height: its name and the tallest its second line can be, where it is or
    /// anything that line may say instead, so it never changes size under the person. No room is
    /// kept for a value: one shows only when it fits that room (`placeShows`), so the row is
    /// always as tall as its words and never taller (team-chat-ui).
    static func placeHeight(_ place: HelpPlace, width: CGFloat, fonts: ChatFonts) -> CGFloat {
        place.possibleAvailabilities.map {
            self.place(title: place.title, line: placeLine(detail: place.whereLine ?? "", unavailable: $0.line), width: width, fonts: fonts).height
        }.max() ?? 0
    }

    /// What the second line shows: where the place is with its value when that fits the row's
    /// measured height, where it is alone when the value would need another line (a long AutoFill
    /// summary), and why it can't open when it can't. Never cut, never taller than measured.
    static func placeShows(_ place: HelpPlace, line: String?, value: String?, height: CGFloat, width: CGFloat, fonts: ChatFonts) -> String {
        if let line { return line }
        let full = placeDetail(place, value: value)
        let bare = placeDetail(place, value: nil)
        guard full != bare else { return full }
        let fits = self.place(title: place.title, line: full, width: width, fonts: fonts).height <= height + 0.5
        return fits ? full : bare
    }

    struct Report {
        var height: CGFloat
        var subject: CGRect
        var words: CGRect
        var device: CGRect
        var footer: CGRect
        var buttons: CGRect
        /// On its way or sent: the capsule under the words ("Sending…", or a check and "Sent").
        var capsule: Capsule
    }

    /// A folded card's capsule: its frame (at the room's leading edge), its check (zero width
    /// without one) and its words.
    struct Capsule {
        var frame: CGRect
        var glyph: CGRect
        var label: CGRect
    }

    /// The capsule's room around its words.
    static let capsuleInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)

    /// A capsule only as wide as its words, a check before them when `check`, at `origin` (the
    /// device card's after a choice, the report card's on its way and sent: one look for a card
    /// that is done).
    static func capsule(_ text: String, check: Bool, width: CGFloat, origin: CGPoint = .zero, fonts: ChatFonts) -> Capsule {
        let insets = capsuleInsets
        let glyphSide = check ? ceil(fonts.cardMeta.lineHeight) + 4 : 0
        let glyphRoom = glyphSide > 0 ? glyphSide + 6 : 0
        let room = max(1, width - insets.leading - insets.trailing - glyphRoom)
        let textWidth = min(room, ceil((text as NSString).size(withAttributes: [.font: fonts.cardMeta]).width))
        let textHeight = ChatMeasurer.height(of: text, font: fonts.cardMeta, width: textWidth)
        let height = max(28, max(textHeight, glyphSide) + insets.top + insets.bottom)
        return Capsule(
            frame: CGRect(x: origin.x, y: origin.y, width: insets.leading + glyphRoom + textWidth + insets.trailing, height: height),
            glyph: CGRect(x: insets.leading, y: (height - glyphSide) / 2, width: glyphSide, height: glyphSide),
            label: CGRect(x: insets.leading + glyphRoom, y: (height - textHeight) / 2, width: textWidth, height: textHeight)
        )
    }

    /// What a report card's capsule says on its way and once sent.
    static func reportState(_ state: TeamEntry.ReportState) -> String { state == .sent ? TeamWording.sent : TeamWording.sending }

    /// The report card: all of it, as it will be sent (§9.2: nothing goes that the card did not
    /// show), the device line, then Edit and Send to the Team. No title: the bubble above and the
    /// button say what it is (team-chat-ui). On its way or sent, the card folds to the message
    /// and a capsule ("Sending…", then a check and "Sent"), as the device card folds after a
    /// choice: the person reviewed the rest before sending. `failed`: the last send did not go;
    /// the footer says so ("Couldn't send") and the button is Try Again. The footer shows only
    /// then: the card promises nothing about who answers (owner, 2026-12-17).
    static func report(
        _ draft: TeamReportDraft, line: String, width: CGFloat, fonts: ChatFonts, state: TeamEntry.ReportState = .ready, failed: Bool = false
    ) -> Report {
        let inner = width - pad * 2
        var y = pad
        func block(_ height: CGFloat) -> CGRect {
            defer { y += height + gap }
            return CGRect(x: pad, y: y, width: inner, height: height)
        }
        // The message once: a subject made from its words is not shown over them (`showsSubject`).
        let subject = draft.showsSubject ? block(ChatMeasurer.height(of: draft.subject, font: fonts.cardAuthor, width: inner))
            : CGRect(x: pad, y: y, width: inner, height: 0)
        let words = block(ChatMeasurer.height(of: "“\(draft.words)”", font: fonts.cardCaption, width: inner))
        if state != .ready {
            y += gap
            let capsule = capsule(reportState(state), check: state == .sent, width: inner, origin: CGPoint(x: pad, y: y), fonts: fonts)
            let empty = CGRect(x: pad, y: words.maxY, width: inner, height: 0)
            return Report(height: capsule.frame.maxY + pad, subject: subject, words: words, device: empty, footer: empty, buttons: empty, capsule: capsule)
        }
        let device = block(ChatMeasurer.height(of: line, font: fonts.cardMeta, width: inner))
        let footer = failed ? block(ChatMeasurer.height(of: MessagesWording.couldNotSend, font: fonts.cardMeta, width: inner))
            : CGRect(x: pad, y: device.maxY, width: inner, height: 0)
        y += gap
        let buttons = CGRect(
            x: pad, y: y, width: inner,
            height: buttons(quiet: TeamWording.edit, filled: failed ? MessagesWording.tryAgain : TeamWording.sendToTeam, width: inner, fonts: fonts).height
        )
        y = buttons.maxY + pad
        return Report(height: y, subject: subject, words: words, device: device, footer: footer, buttons: buttons, capsule: Capsule(frame: .zero, glyph: .zero, label: .zero))
    }

    struct Device {
        var height: CGFloat
        /// The open card: one row per detail, the note on where they go, then Not Now and Share.
        var rows: [CGRect]
        var note: CGRect
        var buttons: CGRect
        /// The open card's own height, kept while it fades out after a choice.
        var openHeight: CGFloat
        /// After a choice: the capsule, its check (zero for Not shared) and its words.
        var capsule: CGRect
        var glyph: CGRect
        var label: CGRect
    }

    /// What a folded device card says.
    static func deviceState(_ choice: TeamDeviceCard.Choice) -> String { choice == .shared ? TeamWording.shared : TeamWording.notShared }

    /// The device card: open, every row it would send in full (each wraps, nothing is cut), then
    /// the buttons; after a choice, a capsule only as wide as its words (a check and "Shared", or
    /// "Not shared").
    static func device(_ card: TeamDeviceCard, width: CGFloat, fonts: ChatFonts) -> Device {
        let inner = width - pad * 2
        var y = pad
        var rows: [CGRect] = []
        for row in card.details.rows {
            let height = ChatMeasurer.height(of: row, font: fonts.cardCaption, width: inner)
            rows.append(CGRect(x: pad, y: y, width: inner, height: height))
            y += height + gap
        }
        let noteHeight = ChatMeasurer.height(of: TeamWording.deviceNote(lang: card.details.lang), font: fonts.cardMeta, width: inner)
        let note = CGRect(x: pad, y: y, width: inner, height: noteHeight)
        y += noteHeight + gap * 2
        let pair = buttons(quiet: TeamWording.notNow, filled: TeamWording.share, width: inner, fonts: fonts)
        let buttonsFrame = CGRect(x: pad, y: y, width: inner, height: pair.height)
        let openHeight = buttonsFrame.maxY + pad
        guard let choice = card.choice else {
            return Device(height: openHeight, rows: rows, note: note, buttons: buttonsFrame, openHeight: openHeight, capsule: .zero, glyph: .zero, label: .zero)
        }
        let folded = capsule(deviceState(choice), check: choice == .shared, width: width, fonts: fonts)
        return Device(
            height: folded.frame.height, rows: rows, note: note, buttons: buttonsFrame, openHeight: openHeight, capsule: folded.frame, glyph: folded.glyph,
            label: folded.label
        )
    }

    struct AICard {
        var height: CGFloat
        /// The open card: its title, its words, the Privacy Policy link and the buttons.
        var title: CGRect
        var body: CGRect
        var policy: CGRect
        var buttons: CGRect
        /// The open card's own height, kept while it fades out after a choice.
        var openHeight: CGFloat
        /// After a choice: the one quiet line.
        var line: CGRect
    }

    /// The AI card (team-ai-consent): open, a one-line title, the words, a small Privacy Policy
    /// link under them, then Not Now and Allow; after a choice, one quiet line ("Answers from
    /// Plain's AI", "Automatic answers") with no card around it. Every text wraps at any size.
    static func aiCard(_ card: TeamAICard, width: CGFloat, fonts: ChatFonts) -> AICard {
        let inner = width - pad * 2
        let words = TeamWording.aiCard(lang: card.lang)
        let title = CGRect(x: pad, y: pad, width: inner, height: ChatMeasurer.height(of: words.title, font: fonts.cardAuthor, width: inner))
        let body = CGRect(x: pad, y: title.maxY + gap, width: inner, height: ChatMeasurer.height(of: words.body, font: fonts.cardCaption, width: inner))
        let policy = CGRect(x: pad, y: body.maxY + gap, width: inner, height: ChatMeasurer.height(of: words.link, font: fonts.cardMeta, width: inner))
        let pair = buttons(quiet: words.notNow, filled: words.allow, width: inner, fonts: fonts)
        let buttonsFrame = CGRect(x: pad, y: policy.maxY + gap * 3, width: inner, height: pair.height)
        let openHeight = buttonsFrame.maxY + pad
        guard let answer = card.answer else {
            return AICard(height: openHeight, title: title, body: body, policy: policy, buttons: buttonsFrame, openHeight: openHeight, line: .zero)
        }
        let text = answer == .yes ? words.on : words.off
        let lineHeight = ChatMeasurer.height(of: text, font: fonts.cardMeta, width: width)
        let line = CGRect(x: 0, y: 0, width: width, height: lineHeight)
        return AICard(height: lineHeight, title: title, body: body, policy: policy, buttons: buttonsFrame, openHeight: openHeight, line: line)
    }

    /// The width a bubble that holds only a folded AI card needs: its line's, so the quiet line is
    /// a small bubble, not a full-width one. Nil for any other content (cards take the full width).
    static func foldedAIWidth(_ mark: ChatTeamMark, maxWidth: CGFloat, fonts: ChatFonts) -> CGFloat? {
        guard let card = mark.aiCard, let answer = card.answer, mark.places.isEmpty, mark.report == nil, mark.device == nil else { return nil }
        let words = TeamWording.aiCard(lang: card.lang)
        let text = answer == .yes ? words.on : words.off
        return min(maxWidth, ceil((text as NSString).size(withAttributes: [.font: fonts.cardMeta]).width))
    }

    /// The cards' total height under the text, spacing above included; 0 with no card.
    static func height(_ mark: ChatTeamMark, width: CGFloat, fonts: ChatFonts) -> CGFloat {
        guard mark.hasCard else { return 0 }
        var h: CGFloat = 0
        for place in mark.places { h += spacing + placeHeight(place, width: width, fonts: fonts) }
        if let draft = mark.report {
            h += spacing + report(
                draft, line: mark.reportLine ?? "", width: width, fonts: fonts, state: mark.reportState ?? .ready, failed: mark.reportFailed
            ).height
        }
        if let card = mark.device { h += spacing + device(card, width: width, fonts: fonts).height }
        // The AI card is the bubble's only content: no room above it but the bubble's own inset
        // (open, its paper starts at the top; folded, its line is the bubble's line).
        if let card = mark.aiCard { h += (h > 0 ? spacing : 0) + aiCard(card, width: width, fonts: fonts).height }
        return h
    }
}

/// Where a place card's live parts come from: the shell's routes, read when the card shows.
@MainActor
protocol TeamCardPlaces: AnyObject {
    func availability(of place: HelpPlace) -> HelpPlaceAvailability
    func value(of place: HelpPlace) -> String?
}

final class TeamCardView: UIView {
    /// A control's reach past this view's edge counts (the folded line's 44 pt target; Codex r1).
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        return subviews.contains {
            !$0.isHidden && $0.isUserInteractionEnabled && $0.alpha > 0.01 && $0.point(inside: convert(point, to: $0), with: event)
        }
    }

    var onAction: ((TeamCardAction) -> Void)?

    private var placeRows: [TeamPlaceRow] = []
    private lazy var reportCard = TeamReportCard()
    private lazy var deviceCard = TeamDeviceCardView()
    private lazy var aiCardView = TeamAICardView()
    private var hasReport = false
    private var hasDevice = false
    private var hasAICard = false

    func configure(_ mark: ChatTeamMark, width: CGFloat, fonts: ChatFonts, places: (any TeamCardPlaces)?) {
        var y: CGFloat = 0
        while placeRows.count < mark.places.count {
            let row = TeamPlaceRow()
            row.addAction(UIAction { [weak self, weak row] _ in
                guard let place = row?.place else { return }
                self?.onAction?(.open(place))
            }, for: .touchUpInside)
            addSubview(row)
            placeRows.append(row)
        }
        for (index, row) in placeRows.enumerated() {
            guard index < mark.places.count else {
                row.isHidden = true
                continue
            }
            let place = mark.places[index]
            y += TeamCardMetrics.spacing
            let height = TeamCardMetrics.placeHeight(place, width: width, fonts: fonts)
            row.frame = CGRect(x: 0, y: y, width: width, height: height)
            row.isHidden = false
            row.show(place, availability: places?.availability(of: place) ?? .available, value: places?.value(of: place), fonts: fonts)
            y += height
        }
        if let draft = mark.report {
            if !hasReport {
                hasReport = true
                reportCard.onAction = { [weak self] in self?.onAction?($0) }
                addSubview(reportCard)
            }
            let metrics = TeamCardMetrics.report(
                draft, line: mark.reportLine ?? "", width: width, fonts: fonts, state: mark.reportState ?? .ready, failed: mark.reportFailed
            )
            y += TeamCardMetrics.spacing
            reportCard.frame = CGRect(x: 0, y: y, width: width, height: metrics.height)
            reportCard.isHidden = false
            reportCard.show(
                draft, line: mark.reportLine ?? "", state: mark.reportState ?? .ready, failed: mark.reportFailed, metrics: metrics, fonts: fonts
            )
            y += metrics.height
        } else if hasReport {
            reportCard.isHidden = true
        }
        if let card = mark.device {
            if !hasDevice {
                hasDevice = true
                deviceCard.onAction = { [weak self] in self?.onAction?($0) }
                addSubview(deviceCard)
            }
            let metrics = TeamCardMetrics.device(card, width: width, fonts: fonts)
            y += TeamCardMetrics.spacing
            deviceCard.frame = CGRect(x: 0, y: y, width: width, height: metrics.height)
            deviceCard.isHidden = false
            deviceCard.show(card, metrics: metrics, fonts: fonts)
            y += metrics.height
        } else if hasDevice {
            deviceCard.isHidden = true
        }
        if let card = mark.aiCard {
            if !hasAICard {
                hasAICard = true
                aiCardView.onAction = { [weak self] in self?.onAction?($0) }
                addSubview(aiCardView)
            }
            let metrics = TeamCardMetrics.aiCard(card, width: width, fonts: fonts)
            if y > 0 { y += TeamCardMetrics.spacing }
            aiCardView.frame = CGRect(x: 0, y: y, width: width, height: metrics.height)
            aiCardView.isHidden = false
            aiCardView.show(card, metrics: metrics, fonts: fonts)
        } else if hasAICard {
            aiCardView.isHidden = true
        }
    }

    /// The card's controls, in reading order, for VoiceOver.
    var controls: [UIView] {
        placeRows.filter { !$0.isHidden } + (hasReport && !reportCard.isHidden ? reportCard.controls : [])
            + (hasDevice && !deviceCard.isHidden ? deviceCard.controls : [])
            + (hasAICard && !aiCardView.isHidden ? aiCardView.controls : [])
    }
}

/// A card's ground: paper on the bubble's card color, with a hairline (`Palette.paperHairline`).
private func styleCard(_ view: UIView) {
    view.backgroundColor = Palette.background
    view.layer.cornerRadius = TeamCardMetrics.radius
    view.layer.cornerCurve = .continuous
    view.layer.borderWidth = 0.5
    view.layer.borderColor = Palette.paperHairline.cgColor
}

/// One place, as a list row in its bubble: a hairline above, its glyph, its name as the app shows
/// it, where it is with its value (or why it can't open now, §2.4), and the row's chevron. No
/// border of its own, so it reads as part of the bubble. The whole row opens it.
final class TeamPlaceRow: UIControl {
    private(set) var place: HelpPlace?
    private let hairline = UIView()
    private let glyph = UIImageView()
    private let title = UILabel()
    private let detail = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: Glyph.disclosure.rawValue))

    override init(frame: CGRect) {
        super.init(frame: frame)
        hairline.backgroundColor = Palette.paperHairline
        glyph.tintColor = Palette.accentOnPaper
        glyph.contentMode = .center
        title.textColor = Palette.ink
        detail.textColor = Palette.inkSecondary
        chevron.tintColor = Palette.inkSecondary
        chevron.contentMode = .center
        chevron.preferredSymbolConfiguration = GlyphSize.disclosure.configuration
        for label in [title, detail] {
            label.numberOfLines = 0
            label.lineBreakMode = .byTruncatingTail
        }
        for view in [hairline, glyph, title, detail, chevron] as [UIView] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        isAccessibilityElement = true
        accessibilityIdentifier = "team.place"
        // The row's sides follow the reading direction: laid out again when it changes.
        registerForTraitChanges([UITraitLayoutDirection.self]) { (row: TeamPlaceRow, _) in row.setNeedsLayout() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ place: HelpPlace, availability: HelpPlaceAvailability, value: String?, fonts: ChatFonts) {
        self.place = place
        let m = TeamCardMetrics.self
        let line = availability.line
        glyph.image = UIImage(systemName: place.glyph)
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: m.titleFont(fonts))
        // A place that can't open now: its glyph and name quiet, its line says why.
        glyph.tintColor = line == nil ? Palette.accentOnPaper : Palette.inkSecondary
        title.font = m.titleFont(fonts)
        title.text = place.title
        title.textColor = line == nil ? Palette.ink : Palette.inkSecondary
        detail.font = fonts.cardMeta
        // Where it is, with its value when that fits the row (never a dangling dot), or why it
        // can't open now.
        detail.text = m.placeShows(place, line: line, value: value, height: bounds.height, width: bounds.width, fonts: fonts)
        chevron.isHidden = line != nil
        isEnabled = line == nil
        let frames = m.place(title: place.title, line: detail.text ?? "", width: bounds.width, fonts: fonts)
        hairline.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0.5)
        // The row is measured for its tallest case (`placeHeight`): this one sits centered in it.
        let content = max(frames.title.maxY, frames.detail.maxY)
        let top = max(m.rowPadY, (bounds.height - content) / 2)
        glyph.frame = CGRect(x: m.rowPadX, y: (bounds.height - m.glyphSide) / 2, width: m.glyphSide, height: m.glyphSide)
        // A value longer than its measured room (a rare AutoFill summary) ends in "…" inside the
        // row instead of running into the card below.
        let bottom = bounds.height - m.rowPadY
        func fit(_ frame: CGRect) -> CGRect {
            var frame = frame.offsetBy(dx: 0, dy: top)
            frame.size.height = max(0, min(frame.height, bottom - frame.minY))
            return frame
        }
        title.frame = fit(frames.title)
        detail.frame = fit(frames.detail)
        chevron.frame = CGRect(x: frames.chevron.minX, y: 0, width: frames.chevron.width, height: bounds.height)
        // Right to left: the row mirrors, glyph on the right, the chevron on the left (the
        // symbol itself points the way the line reads).
        if effectiveUserInterfaceLayoutDirection == .rightToLeft {
            for view in [glyph, title, detail, chevron] as [UIView] { view.frame.origin.x = bounds.width - view.frame.maxX }
        }
        // What the row shows: its name and its second line (where it is, or why it can't open).
        accessibilityLabel = [place.title, detail.text ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
        accessibilityTraits = line == nil ? .button : [.button, .notEnabled]
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue, !UIAccessibility.isReduceMotionEnabled else {
                alpha = isHighlighted ? 0.7 : 1
                return
            }
            UIView.animate(Motion.quick) { self.transform = self.isHighlighted ? CGAffineTransform(scaleX: Motion.pressScale, y: Motion.pressScale) : .identity }
        }
    }
}

/// Places a quiet and a filled button where `TeamCardMetrics.buttons` measured them (the same
/// numbers the card's height came from), mirrored for right-to-left.
/// The trailing edge's alignment in `view`'s direction (right, or left right to left).
private func trailing(in view: UIView) -> NSTextAlignment {
    view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .left : .right
}

private func layoutPair(quiet: UIButton, quietTitle: String, filled: UIButton, filledTitle: String, in rect: CGRect, fonts: ChatFonts) {
    let frames = TeamCardMetrics.buttons(quiet: quietTitle, filled: filledTitle, width: rect.width, fonts: fonts)
    let rtl = quiet.effectiveUserInterfaceLayoutDirection == .rightToLeft
    func place(_ frame: CGRect) -> CGRect {
        let x = rtl ? rect.width - frame.maxX : frame.minX
        return CGRect(x: rect.minX + x, y: rect.minY + frame.minY, width: frame.width, height: frame.height)
    }
    filled.frame = place(frames.filled)
    quiet.frame = place(frames.quiet)
}

/// A capsule button: the filled one acts, the plain one is quieter.
private final class TeamCapsule: UIButton {
    convenience init(filled: Bool) {
        var config: UIButton.Configuration = filled ? .filled() : .plain()
        config.cornerStyle = .capsule
        // The insets and wrapping `TeamCardMetrics.buttons` measures with: a title too long for
        // one line wraps inside its capsule, never cut.
        config.contentInsets = TeamCardMetrics.buttonInsets
        config.titleLineBreakMode = .byWordWrapping
        config.titleAlignment = .center
        config.baseBackgroundColor = Palette.accentFill
        config.baseForegroundColor = filled ? .white : Palette.accentOnPaper
        self.init(configuration: config)
    }

    func set(_ title: String, font: UIFont) {
        var config = configuration
        config?.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: font]))
        configuration = config
    }
}

/// A card that is done, folded to a capsule: a check and its words ("Shared", "Sent"), or its
/// words alone ("Not shared", "Sending…"). One look for the device and report cards.
final class TeamStateCapsule: UIView {
    let glyph = UIImageView(image: UIImage(systemName: Glyph.checked.rawValue))
    let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        styleCard(self)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (capsule: TeamStateCapsule, _) in
            capsule.layer.borderColor = Palette.paperHairline.resolvedColor(with: capsule.traitCollection).cgColor
        }
        glyph.tintColor = Palette.accentOnPaper
        glyph.contentMode = .center
        label.numberOfLines = 0
        label.textColor = Palette.inkSecondary
        addSubview(glyph)
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Shows `text` where `metrics` measured it, in the room's direction (`rtlWidth`: the room's
    /// width right to left, nil left to right).
    func show(_ text: String, check: Bool, metrics: TeamCardMetrics.Capsule, rtlWidth: CGFloat?, fonts: ChatFonts) {
        var frame = metrics.frame
        var glyphFrame = metrics.glyph, labelFrame = metrics.label
        if let rtlWidth {
            frame.origin.x = rtlWidth - frame.maxX
            glyphFrame.origin.x = frame.width - glyphFrame.maxX
            labelFrame.origin.x = frame.width - labelFrame.maxX
        }
        self.frame = frame
        layer.cornerRadius = min(frame.height / 2, TeamCardMetrics.radius * 2)
        glyph.frame = glyphFrame
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: fonts.cardMeta)
        glyph.isHidden = !check
        label.font = fonts.cardMeta
        label.frame = labelFrame
        label.text = text
        accessibilityLabel = text
    }
}

/// Send to the Team (§9.2): exactly what goes, then the tap; on its way and sent, a capsule.
final class TeamReportCard: UIView {
    var onAction: ((TeamCardAction) -> Void)?
    private let subject = UILabel()
    private let words = UILabel()
    private let device = UILabel()
    private let footer = UILabel()
    private let state = TeamStateCapsule()
    private let edit = TeamCapsule(filled: false)
    private let send = TeamCapsule(filled: true)

    override init(frame: CGRect) {
        super.init(frame: frame)
        styleCard(self)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (card: TeamReportCard, _) in
            card.layer.borderColor = Palette.paperHairline.resolvedColor(with: card.traitCollection).cgColor
        }
        registerForTraitChanges([UITraitLayoutDirection.self]) { (card: TeamReportCard, _) in card.setNeedsLayout() }
        // Every label wraps: nothing on the card is cut at any text size.
        for label in [subject, words, device, footer] { label.numberOfLines = 0 }
        subject.textColor = Palette.ink
        words.textColor = Palette.ink
        for label in [device, footer] { label.textColor = Palette.inkSecondary }
        for view in [subject, words, device, footer, state, edit, send] as [UIView] { addSubview(view) }
        edit.addAction(UIAction { [weak self] _ in self?.onAction?(.edit) }, for: .touchUpInside)
        send.addAction(UIAction { [weak self] _ in self?.onAction?(.send) }, for: .touchUpInside)
        #if DEBUG
        if DebugTouchLog.isOn {
            for (name, event) in [("down", UIControl.Event.touchDown), ("up", .touchUpInside), ("up-outside", .touchUpOutside), ("cancel", .touchCancel)] {
                send.addAction(UIAction { _ in DebugTouchLog.note("report send \(name)") }, for: event)
            }
        }
        #endif
        edit.accessibilityIdentifier = "team.report.edit"
        send.accessibilityIdentifier = "team.report.send"
        state.accessibilityIdentifier = "team.report.state"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(
        _ draft: TeamReportDraft, line: String, state value: TeamEntry.ReportState, failed: Bool = false, metrics: TeamCardMetrics.Report,
        fonts: ChatFonts
    ) {
        #if DEBUG
        DebugTouchLog.note("report card show state=\(value.rawValue) failed=\(failed)")
        #endif
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        subject.font = fonts.cardAuthor
        subject.text = draft.subject
        subject.frame = metrics.subject
        subject.isHidden = !draft.showsSubject
        words.font = fonts.cardCaption
        words.text = "“\(draft.words)”"
        words.frame = metrics.words
        device.font = fonts.cardMeta
        device.text = line
        device.frame = metrics.device
        footer.font = fonts.cardMeta
        let ready = value == .ready
        // The last send did not go: said where the footer is, in the failed red, and the button
        // tries again (the chat's own words for a send that did not go).
        let failedHere = ready && failed
        footer.text = failedHere ? MessagesWording.couldNotSend : nil
        footer.textColor = MessagesDesign.failed
        footer.frame = metrics.footer
        device.isHidden = !ready
        footer.isHidden = !failedHere
        let sendTitle = failedHere ? MessagesWording.tryAgain : TeamWording.sendToTeam
        edit.set(TeamWording.edit, font: fonts.cardCaption)
        send.set(sendTitle, font: fonts.cardAuthor)
        if ready {
            layoutPair(quiet: edit, quietTitle: TeamWording.edit, filled: send, filledTitle: sendTitle, in: metrics.buttons, fonts: fonts)
        } else {
            // On its way, then sent: the card's own capsule, as the device card's after a choice.
            // Its own shape at once, inside any move of the chat around it: it fades in where it
            // stands, never grows from a corner.
            UIView.performWithoutAnimation {
                state.show(TeamCardMetrics.reportState(value), check: value == .sent, metrics: metrics.capsule, rtlWidth: rtl ? bounds.width : nil, fonts: fonts)
            }
        }
        // A state change in the same place (ui-motion §4.2): a crossfade, nothing moves.
        let changes = { [self] in
            edit.alpha = ready ? 1 : 0
            send.alpha = ready ? 1 : 0
            state.alpha = ready ? 0 : 1
        }
        if window != nil, (send.alpha == 1) != ready {
            UIView.animate(withDuration: Motion.crossfadeDuration, animations: changes)
        } else {
            changes()
        }
        edit.isEnabled = ready
        send.isEnabled = ready
        let shownSubject: [UIView] = draft.showsSubject ? [subject] : []
        let shownFooter: [UIView] = failedHere ? [footer] : []
        accessibilityElements = ready ? shownSubject + [words, device] + shownFooter + [edit, send] : shownSubject + [words, state]
    }

    var controls: [UIView] { accessibilityElements?.compactMap { $0 as? UIView } ?? [] }
}

/// The AI card (team-ai-consent, 2026-12-20; App Review 5.1.2(i)): the one moment the person
/// decides whether Plain's AI answers, under their first question, inline in the chat. Open: a
/// one-line title, the words, a small Privacy Policy link (the policy names the company), Not Now
/// and Allow. After a choice the card folds in place to one quiet line in the secondary ink, with
/// no button look. After Not Now a tap on "Automatic answers" opens the card again in place;
/// after Allow, "Answers from Plain's AI" is plain text: a yes is for good (owner, 2026-12-20).
final class TeamAICardView: UIView {
    /// A control's reach past this view's edge counts (the folded line's 44 pt target; Codex r1).
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        return subviews.contains {
            !$0.isHidden && $0.isUserInteractionEnabled && $0.alpha > 0.01 && $0.point(inside: convert(point, to: $0), with: event)
        }
    }

    var onAction: ((TeamCardAction) -> Void)?
    /// The open card, on the card's paper.
    private let box = UIView()
    private let title = UILabel()
    private let body = UILabel()
    /// Draws the link's words; `policy` over it takes the taps.
    private let policyWords = UILabel()
    private let policy = TeamTextLink()
    private let notNow = TeamCapsule(filled: false)
    private let allow = TeamCapsule(filled: true)
    /// The folded card: one quiet line ("Automatic answers" opens the card again).
    private let line = TeamQuietLine()
    private var fonts: ChatFonts?
    private var linkTitle = ""
    /// The card last shown here and its answer: only a choice made on this card folds it with
    /// motion, and only a card new on screen moves VoiceOver to it.
    private var shown: (id: UUID?, answer: TeamAICard.Answer?)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        styleCard(box)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (card: TeamAICardView, _) in
            card.box.layer.borderColor = Palette.paperHairline.resolvedColor(with: card.traitCollection).cgColor
        }
        registerForTraitChanges([UITraitLayoutDirection.self]) { (card: TeamAICardView, _) in card.setNeedsLayout() }
        title.textColor = Palette.ink
        title.accessibilityTraits = .header
        body.textColor = Palette.ink
        for label in [title, body, policyWords] { label.numberOfLines = 0 }
        policyWords.isAccessibilityElement = false
        for view in [title, body, policyWords, policy, notNow, allow] as [UIView] { box.addSubview(view) }
        addSubview(box)
        addSubview(line)
        notNow.addAction(UIAction { [weak self] _ in self?.onAction?(.ai(false)) }, for: .touchUpInside)
        allow.addAction(UIAction { [weak self] _ in self?.onAction?(.ai(true)) }, for: .touchUpInside)
        policy.addAction(UIAction { [weak self] _ in self?.onAction?(.privacy) }, for: .touchUpInside)
        line.addAction(UIAction { [weak self] _ in self?.onAction?(.aiReopen) }, for: .touchUpInside)
        // A press dims the link's words, as a button's title dims.
        policy.onHighlight = { [weak self] pressed in
            guard let self, let fonts = self.fonts else { return }
            self.policyWords.attributedText = Self.link(self.linkTitle, fonts: fonts, in: self, pressed: pressed)
        }
        title.accessibilityIdentifier = "team.ai.title"
        body.accessibilityIdentifier = "team.ai.body"
        policy.accessibilityIdentifier = "team.ai.privacy"
        notNow.accessibilityIdentifier = "team.ai.notNow"
        allow.accessibilityIdentifier = "team.ai.allow"
        line.accessibilityIdentifier = "team.ai.state"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The link's words: small, in the accent, underlined. The alignment is set, not natural, so
    /// the link's rects (`TeamTextLink.rects`) are found where the label draws them.
    static func link(_ words: String, fonts: ChatFonts, in view: UIView, pressed: Bool = false) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
        return NSAttributedString(string: words, attributes: [
            .font: fonts.cardMeta, .paragraphStyle: style, .underlineStyle: NSUnderlineStyle.single.rawValue,
            .foregroundColor: Palette.accentOnPaper.withAlphaComponent(pressed ? 0.5 : 1),
        ])
    }

    func show(_ card: TeamAICard, metrics: TeamCardMetrics.AICard, fonts: ChatFonts) {
        self.fonts = fonts
        let words = TeamWording.aiCard(lang: card.lang)
        title.font = fonts.cardAuthor
        title.text = words.title
        title.frame = metrics.title
        body.font = fonts.cardCaption
        body.text = words.body
        body.frame = metrics.body
        linkTitle = words.link
        let link = Self.link(words.link, fonts: fonts, in: self)
        policyWords.attributedText = link
        policyWords.frame = metrics.policy
        policy.place(TeamTextLink.rects(of: NSRange(location: 0, length: link.length), in: link, width: metrics.policy.width),
                     over: policyWords, title: words.link)
        notNow.set(words.notNow, font: fonts.cardCaption)
        allow.set(words.allow, font: fonts.cardAuthor)
        layoutPair(quiet: notNow, quietTitle: words.notNow, filled: allow, filledTitle: words.allow, in: metrics.buttons, fonts: fonts)
        box.frame = CGRect(x: 0, y: 0, width: bounds.width, height: metrics.openHeight)
        let open = card.answer == nil
        // After Not Now the line opens the card again (VoiceOver: a button, its hint the card's
        // question); after Allow it is text.
        let reopens = card.answer == .no
        line.show(card.answer == .yes ? words.on : words.off, hint: reopens ? words.title : nil, frame: metrics.line, fonts: fonts)
        // A choice folds the card in place (docs/ui-motion.md, "a card folding to a line"): the
        // card fades first (`stepFadeOut`), then the line fades in where the card began, while the
        // chat closes the room on `Motion.content`. Opened again, the reverse. Reduce Motion: the
        // chat crossfades it all. A view reused for another card never moves.
        let changed = shown.map { $0.id == card.id && $0.answer != card.answer } ?? false
        let isNew = shown.map { $0.id != card.id } ?? true
        shown = (card.id, card.answer)
        if window != nil, changed, !Motion.prefersCrossfade {
            let (out, into): (UIView, UIView) = open ? (line, box) : (box, line)
            UIView.animate(withDuration: Motion.stepFadeOut, delay: 0, options: [.beginFromCurrentState]) { out.alpha = 0 }
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: Motion.stepFadeOut, options: [.beginFromCurrentState]) { into.alpha = 1 }
        } else {
            box.alpha = open ? 1 : 0
            line.alpha = open ? 0 : 1
        }
        box.isUserInteractionEnabled = open
        line.isUserInteractionEnabled = reopens
        notNow.isEnabled = open
        allow.isEnabled = open
        accessibilityElements = open ? [title, body, policy, notNow, allow] : [line]
        // VoiceOver goes to the card when it first shows open, and to its line after this card's
        // choice, so the next step is the thing it reads.
        if UIAccessibility.isVoiceOverRunning, (open && (isNew || changed)) || (!open && changed) {
            let target: UIView = open ? title : line
            DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.helpPlaceSettle) { [weak self, weak target] in
                guard let self, let target, self.window != nil, !self.isHidden else { return }
                UIAccessibility.post(notification: .layoutChanged, argument: target)
            }
        }
    }

    var controls: [UIView] { accessibilityElements?.compactMap { $0 as? UIView } ?? [] }
}

/// The AI card's folded line. "Automatic answers" is the way back to the card: it takes the
/// link's colour (as Privacy Policy), a 44 pt target, and VoiceOver reads it as a button (design
/// lead, 2026-12-20). "Answers from Plain's AI" has nothing to tap: quiet secondary text.
final class TeamQuietLine: UIControl {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.numberOfLines = 0
        label.textColor = Palette.inkSecondary
        label.isUserInteractionEnabled = false
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, hint: String?, frame: CGRect, fonts: ChatFonts) {
        self.frame = frame
        label.font = fonts.cardMeta
        label.text = text
        label.textColor = hint == nil ? Palette.inkSecondary : Palette.accentOnPaper
        label.textAlignment = .natural
        label.frame = bounds
        accessibilityLabel = text
        accessibilityHint = hint
        accessibilityTraits = hint == nil ? .staticText : .button
    }

    /// At least a 44 pt target around the line.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let dy = max(ChatMetrics.bubbleInsets.top + 4, (44 - bounds.height) / 2)
        let dx = max(ChatMetrics.bubbleInsets.left, (44 - bounds.width) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { label.alpha = isHighlighted ? 0.5 : 1 } }
    }
}

/// A link inside a card's words (the AI card's Privacy Policy). It draws nothing: the label under
/// it draws the words, and it takes the taps on them, one rect per line they take, a little larger
/// to be easy to hit. VoiceOver reads it as a link after the words.
final class TeamTextLink: UIControl {
    /// Called as a press starts and ends: the label shows the words pressed.
    var onHighlight: ((Bool) -> Void)?
    /// The words' rects, one per line, in this control's space.
    private var rects: [CGRect] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .link
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Where the characters of `range` sit when `text` wraps at `width`, one rect per line, as a
    /// label lays it out (TextKit, no line padding: the chat finds its links' taps the same way).
    static func rects(of range: NSRange, in text: NSAttributedString, width: CGFloat) -> [CGRect] {
        guard range.location != NSNotFound, range.length > 0, width > 0 else { return [] }
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var out: [CGRect] = []
        manager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                        in: container) { rect, _ in out.append(rect) }
        return out
    }

    /// Sits over `rects` (in `label`'s space; the label is a sibling).
    func place(_ rects: [CGRect], over label: UILabel, title: String) {
        let union = rects.reduce(CGRect.null) { $0.union($1) }
        isHidden = union.isNull
        guard !union.isNull else { return }
        frame = union.offsetBy(dx: label.frame.minX, dy: label.frame.minY)
        self.rects = rects.map { $0.offsetBy(dx: -union.minX, dy: -union.minY) }
        accessibilityLabel = title
    }

    /// Only on the words (two lines' rects can leave a corner that is someone else's words).
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        rects.contains { $0.insetBy(dx: -4, dy: -12).contains(point) }
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { onHighlight?(isHighlighted) } }
    }
}

/// The device card (docs/research/team-assistant-next.md §2): the rows that would go, Not Now and
/// Share; after a choice, a small capsule. The bubble's text above it is the ask's fixed line.
final class TeamDeviceCardView: UIView {
    var onAction: ((TeamCardAction) -> Void)?
    /// The open card: its rows and buttons, on the card's paper.
    private let box = UIView()
    private var rowLabels: [UILabel] = []
    /// Where the details go (A8): quiet text under them.
    private let note = UILabel()
    private let notNow = TeamCapsule(filled: false)
    private let share = TeamCapsule(filled: true)
    /// The folded card: a check and "Shared", or "Not shared".
    private let capsule = TeamStateCapsule()
    /// The card last shown here and its choice: only a choice made on this card folds it with
    /// motion (a reused view showing another card never does).
    private var shown: (question: String, choice: TeamDeviceCard.Choice?)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        styleCard(box)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (card: TeamDeviceCardView, _) in
            card.box.layer.borderColor = Palette.paperHairline.resolvedColor(with: card.traitCollection).cgColor
        }
        registerForTraitChanges([UITraitLayoutDirection.self]) { (card: TeamDeviceCardView, _) in card.setNeedsLayout() }
        note.numberOfLines = 0
        note.textColor = Palette.inkSecondary
        note.accessibilityIdentifier = "team.device.note"
        for view in [note, notNow, share] as [UIView] { box.addSubview(view) }
        addSubview(box)
        addSubview(capsule)
        notNow.addAction(UIAction { [weak self] _ in self?.onAction?(.device(false)) }, for: .touchUpInside)
        share.addAction(UIAction { [weak self] _ in self?.onAction?(.device(true)) }, for: .touchUpInside)
        notNow.accessibilityIdentifier = "team.device.notNow"
        share.accessibilityIdentifier = "team.device.share"
        capsule.accessibilityIdentifier = "team.device.state"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ card: TeamDeviceCard, metrics: TeamCardMetrics.Device, fonts: ChatFonts) {
        let rows = card.details.rows
        while rowLabels.count < rows.count {
            let label = UILabel()
            label.numberOfLines = 0
            label.textColor = Palette.ink
            label.accessibilityIdentifier = "team.device.row"
            box.addSubview(label)
            rowLabels.append(label)
        }
        for (index, label) in rowLabels.enumerated() {
            label.isHidden = index >= rows.count
            guard index < rows.count else { continue }
            label.font = fonts.cardCaption
            label.text = rows[index]
            label.frame = metrics.rows[index]
            label.textAlignment = .natural
        }
        note.font = fonts.cardMeta
        note.text = TeamWording.deviceNote(lang: card.details.lang)
        note.frame = metrics.note
        note.textAlignment = .natural
        notNow.set(TeamWording.notNow, font: fonts.cardCaption)
        share.set(TeamWording.share, font: fonts.cardAuthor)
        // The open card keeps its own size, also while it fades out after a choice.
        box.frame = CGRect(x: 0, y: 0, width: bounds.width, height: metrics.openHeight)
        layoutPair(quiet: notNow, quietTitle: TeamWording.notNow, filled: share, filledTitle: TeamWording.share, in: metrics.buttons, fonts: fonts)
        // The capsule at the leading edge (the right one, right to left).
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        capsule.show(
            card.choice.map(TeamCardMetrics.deviceState) ?? "", check: card.choice == .shared,
            metrics: TeamCardMetrics.Capsule(frame: metrics.capsule, glyph: metrics.glyph, label: metrics.label),
            rtlWidth: rtl ? bounds.width : nil, fonts: fonts
        )
        let open = card.choice == nil
        // A choice folds the card in place (docs/ui-motion.md, "a card folding to a line"): the rows and buttons fade
        // first (`stepFadeOut`), then the capsule fades in where the card began, while the chat
        // closes the room on `Motion.content`. Reduce Motion: the chat crossfades it all.
        let changed = shown.map { $0.question == card.questionID && $0.choice != card.choice } ?? false
        shown = (card.questionID, card.choice)
        if window != nil, changed, !open, !Motion.prefersCrossfade {
            UIView.animate(withDuration: Motion.stepFadeOut, delay: 0, options: [.beginFromCurrentState]) { self.box.alpha = 0 }
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: Motion.stepFadeOut, options: [.beginFromCurrentState]) { self.capsule.alpha = 1 }
        } else {
            box.alpha = open ? 1 : 0
            capsule.alpha = open ? 0 : 1
        }
        notNow.isEnabled = open
        share.isEnabled = open
        accessibilityElements = open ? rowLabels.filter { !$0.isHidden } + [note, notNow, share] : [capsule]
    }

    var controls: [UIView] { accessibilityElements?.compactMap { $0 as? UIView } ?? [] }
}
#endif
