#if canImport(UIKit)
import BrowserCore
import DesignSystem
import MessagesCore
import UIKit

// The cards inside Plain Team's answers (docs/research/team-friend-design.md §2.1, §6.1, §9.2,
// §10.5): a place card ("Open ›"), the Send to the Team card and the device card
// (docs/research/team-assistant-next.md §2). Part of the bubble:
// the answer's text and its card arrive together, with no second pop (§6.3). Measured off the
// main thread by `TeamCardMetrics`; the view places its parts with the same numbers.

/// What a tap on a card asks for.
enum TeamCardAction: Hashable {
    case open(HelpPlace)
    case send
    case edit
    /// Share (true) or Not Now on a device card.
    case device(Bool)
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
        /// The open card: one row per detail, then Not Now and Share.
        var rows: [CGRect]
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
        y += gap
        let pair = buttons(quiet: TeamWording.notNow, filled: TeamWording.share, width: inner, fonts: fonts)
        let buttonsFrame = CGRect(x: pad, y: y, width: inner, height: pair.height)
        let openHeight = buttonsFrame.maxY + pad
        guard let choice = card.choice else {
            return Device(height: openHeight, rows: rows, buttons: buttonsFrame, openHeight: openHeight, capsule: .zero, glyph: .zero, label: .zero)
        }
        let folded = capsule(deviceState(choice), check: choice == .shared, width: width, fonts: fonts)
        return Device(
            height: folded.frame.height, rows: rows, buttons: buttonsFrame, openHeight: openHeight, capsule: folded.frame, glyph: folded.glyph,
            label: folded.label
        )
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
    var onAction: ((TeamCardAction) -> Void)?

    private var placeRows: [TeamPlaceRow] = []
    private lazy var reportCard = TeamReportCard()
    private lazy var deviceCard = TeamDeviceCardView()
    private var hasReport = false
    private var hasDevice = false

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
        } else if hasDevice {
            deviceCard.isHidden = true
        }
    }

    /// The card's controls, in reading order, for VoiceOver.
    var controls: [UIView] {
        placeRows.filter { !$0.isHidden } + (hasReport && !reportCard.isHidden ? reportCard.controls : [])
            + (hasDevice && !deviceCard.isHidden ? deviceCard.controls : [])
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

/// The device card (docs/research/team-assistant-next.md §2): the rows that would go, Not Now and
/// Share; after a choice, a small capsule. The bubble's text above it is the ask's fixed line.
final class TeamDeviceCardView: UIView {
    var onAction: ((TeamCardAction) -> Void)?
    /// The open card: its rows and buttons, on the card's paper.
    private let box = UIView()
    private var rowLabels: [UILabel] = []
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
        for view in [notNow, share] as [UIView] { box.addSubview(view) }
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
        accessibilityElements = open ? rowLabels.filter { !$0.isHidden } + [notNow, share] : [capsule]
    }

    var controls: [UIView] { accessibilityElements?.compactMap { $0 as? UIView } ?? [] }
}
#endif
