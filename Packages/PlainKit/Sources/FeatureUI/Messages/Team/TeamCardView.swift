#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

// The cards inside Plain Team's answers (docs/research/team-friend-design.md §2.1, §6.1, §9.2,
// §10.5): a place card ("Open ›"), the Send to Abe card and the consent card. Part of the bubble:
// the answer's text and its card arrive together, with no second pop (§6.3). Measured off the
// main thread by `TeamCardMetrics`; the view places its parts with the same numbers.

/// What a tap on a card asks for.
enum TeamCardAction: Hashable {
    case open(HelpPlace)
    case send
    case edit
    case consent(Bool)
}

/// The cards' sizes, from the fonts and the width alone: what is on screen (a value, an
/// availability line) never changes a height, so nothing jumps when it is read.
nonisolated enum TeamCardMetrics {
    static let pad: CGFloat = 12
    static let rowPad: CGFloat = 10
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

    /// At the accessibility text sizes Open takes its own line under the place's name, so
    /// neither is cut.
    static func placeStacksOpen(_ fonts: ChatFonts) -> Bool { fonts.category.isAccessibilityCategory }

    struct Place {
        var height: CGFloat
        var title: CGRect
        var detail: CGRect
        var open: CGRect
    }

    /// The place's second line: where it is, then its value ("Settings · Google").
    static func placeDetail(_ place: HelpPlace, value: String?) -> String {
        [place.whereLine, value].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// What Open's corner says: Open, or why the place can't open now (§2.4).
    static func placeOpen(_ line: String?) -> String { line ?? TeamWording.open + " ›" }

    /// The places that show a value (`HelpPlaceOpening.helpPlaceValue`), and the room it gets
    /// when the card is measured (the longest of each kind: "After a Month", an AutoFill summary).
    private static func valueRoom(_ place: HelpPlace) -> String? {
        switch place {
        case .settingsAutofill: String(repeating: "m", count: 22)
        case .settingsSearchEngine, .settingsArchiveTabs, .settingsTabLayout, .settingsAppearance, .settingsPageAppearance,
             .settingsAppIcon, .pageZoom, .pageDesktopSite, .pageContentBlocking, .pageCookieBanners, .pageAppearance:
            String(repeating: "m", count: 12)
        default: nil
        }
    }

    /// Where a place's name, its line and Open go. Every text wraps: nothing is cut at any text
    /// size or width. Open keeps the trailing corner of the second line (at most `openShare` of
    /// it), or its own line at the accessibility text sizes.
    static func place(title: String, detail: String, open: String, width: CGFloat, fonts: ChatFonts) -> Place {
        let x = rowPad + glyphSide + 10
        let text = max(1, width - x - rowPad)
        let titleHeight = ChatMeasurer.height(of: title, font: titleFont(fonts), width: text)
        func measure(_ s: String, _ w: CGFloat) -> CGFloat { s.isEmpty ? 0 : ChatMeasurer.height(of: s, font: fonts.cardMeta, width: w) }
        let second = titleHeight + 2
        if placeStacksOpen(fonts) {
            let detailHeight = measure(detail, text)
            let openTop = second + detailHeight + (detailHeight > 0 ? 2 : 0)
            let openHeight = measure(open, text)
            let content = openTop + openHeight
            return Place(
                height: max(glyphSide, content) + rowPad * 2,
                title: CGRect(x: x, y: 0, width: text, height: titleHeight),
                detail: CGRect(x: x, y: second, width: text, height: detailHeight),
                open: CGRect(x: x, y: openTop, width: text, height: openHeight)
            )
        }
        let openWidth = min(ceil((open as NSString).size(withAttributes: [.font: fonts.cardMeta]).width), floor(text * openShare))
        let openHeight = measure(open, openWidth)
        let detailWidth = text - openWidth - 8
        let detailHeight = measure(detail, detailWidth)
        let content = second + max(detailHeight, openHeight)
        return Place(
            height: max(glyphSide, content) + rowPad * 2,
            title: CGRect(x: x, y: 0, width: text, height: titleHeight),
            detail: CGRect(x: x, y: second, width: detailWidth, height: detailHeight),
            open: CGRect(x: x + text - openWidth, y: second, width: openWidth, height: openHeight)
        )
    }

    /// Open's most of the second line; past it, its words wrap.
    static let openShare: CGFloat = 0.45

    /// A place card's height: the tallest it can be for this place, with any value it may show
    /// and anything its corner may say, so it never changes size or cuts words under the person.
    static func placeHeight(_ place: HelpPlace, width: CGFloat, fonts: ChatFonts) -> CGFloat {
        let detail = [place.whereLine, valueRoom(place)].compactMap { $0 }.joined(separator: " · ")
        return place.possibleAvailabilities.map {
            self.place(title: place.title, detail: detail, open: placeOpen($0.line), width: width, fonts: fonts).height
        }.max() ?? 0
    }

    struct Report {
        var height: CGFloat
        var title: CGRect
        var subject: CGRect
        var words: CGRect
        var device: CGRect
        var footer: CGRect
        var buttons: CGRect
    }

    /// `sent`: once the server took it, the card folds to its title, subject and "Sent": the
    /// person reviewed the rest before sending, and the chat says it was sent.
    static func report(_ draft: TeamReportDraft, line: String, width: CGFloat, fonts: ChatFonts, sent: Bool = false) -> Report {
        let inner = width - pad * 2
        var y = pad
        func block(_ height: CGFloat) -> CGRect {
            defer { y += height + gap }
            return CGRect(x: pad, y: y, width: inner, height: height)
        }
        let title = block(ChatMeasurer.height(of: TeamWording.reportTitle, font: titleFont(fonts), width: inner))
        // All of it, as it will be sent (§9.2: nothing goes that the card did not show).
        let subject = block(ChatMeasurer.height(of: draft.subject, font: fonts.cardAuthor, width: inner))
        if sent {
            let state = CGRect(x: pad, y: y, width: inner, height: ChatMeasurer.height(of: TeamWording.sent, font: fonts.cardAuthor, width: inner))
            let empty = CGRect(x: pad, y: subject.maxY, width: inner, height: 0)
            return Report(height: state.maxY + pad, title: title, subject: subject, words: empty, device: empty, footer: empty, buttons: state)
        }
        let words = block(ChatMeasurer.height(of: "“\(draft.words)”", font: fonts.cardCaption, width: inner))
        let device = block(ChatMeasurer.height(of: line, font: fonts.cardMeta, width: inner))
        let footer = block(ChatMeasurer.height(of: TeamWording.reportFooter, font: fonts.cardMeta, width: inner))
        y += gap
        // The buttons' room, which "Sending…" takes over while it goes: tall enough for either.
        let buttons = CGRect(
            x: pad, y: y, width: inner,
            height: max(
                buttons(quiet: TeamWording.edit, filled: TeamWording.sendToAbe, width: inner, fonts: fonts).height,
                ChatMeasurer.height(of: TeamWording.sending, font: fonts.cardAuthor, width: inner)
            )
        )
        y = buttons.maxY + pad
        return Report(height: y, title: title, subject: subject, words: words, device: device, footer: footer, buttons: buttons)
    }

    struct Consent {
        var height: CGFloat
        var title: CGRect
        var body: CGRect
        var buttons: CGRect
    }

    /// What an answered consent card says in place of its buttons.
    static func consentState(_ answer: TeamConsentCard.Answer) -> String {
        answer == .yes ? "\(TeamWording.aiAnswers): On" : "\(TeamWording.aiAnswers): Off"
    }

    static func consent(_ card: TeamConsentCard, width: CGFloat, fonts: ChatFonts) -> Consent {
        let inner = width - pad * 2
        // No title of its own: the bubble's line above it ("Answers with AI") is its title.
        let title = CGRect(x: pad, y: pad, width: inner, height: 0)
        let text = TeamWording.consentBody(provider: card.provider)
        let body = CGRect(x: pad, y: pad, width: inner, height: ChatMeasurer.height(of: text, font: fonts.cardCaption, width: inner))
        // The buttons' room, which the answer ("AI Answers: On") takes over once given.
        let buttons = CGRect(
            x: pad, y: body.maxY + gap * 2, width: inner,
            height: max(
                buttons(quiet: TeamWording.noThanks, filled: TeamWording.continueTitle, width: inner, fonts: fonts).height,
                card.answer.map { ChatMeasurer.height(of: consentState($0), font: fonts.cardMeta, width: inner) } ?? 0
            )
        )
        return Consent(height: buttons.maxY + pad, title: title, body: body, buttons: buttons)
    }

    /// The cards' total height under the text, spacing above included; 0 with no card.
    static func height(_ mark: ChatTeamMark, width: CGFloat, fonts: ChatFonts) -> CGFloat {
        guard mark.hasCard else { return 0 }
        var h: CGFloat = 0
        for place in mark.places { h += spacing + placeHeight(place, width: width, fonts: fonts) }
        if let draft = mark.report {
            h += spacing + report(draft, line: mark.reportLine ?? "", width: width, fonts: fonts, sent: mark.reportState == .sent).height
        }
        if let card = mark.consent { h += spacing + consent(card, width: width, fonts: fonts).height }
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
    private lazy var consentCard = TeamConsentCardView()
    private var hasReport = false
    private var hasConsent = false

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
            let metrics = TeamCardMetrics.report(draft, line: mark.reportLine ?? "", width: width, fonts: fonts, sent: mark.reportState == .sent)
            y += TeamCardMetrics.spacing
            reportCard.frame = CGRect(x: 0, y: y, width: width, height: metrics.height)
            reportCard.isHidden = false
            reportCard.show(draft, line: mark.reportLine ?? "", state: mark.reportState ?? .ready, metrics: metrics, fonts: fonts)
            y += metrics.height
        } else if hasReport {
            reportCard.isHidden = true
        }
        if let card = mark.consent {
            if !hasConsent {
                hasConsent = true
                consentCard.onAction = { [weak self] in self?.onAction?($0) }
                addSubview(consentCard)
            }
            let metrics = TeamCardMetrics.consent(card, width: width, fonts: fonts)
            y += TeamCardMetrics.spacing
            consentCard.frame = CGRect(x: 0, y: y, width: width, height: metrics.height)
            consentCard.isHidden = false
            consentCard.show(card, metrics: metrics, fonts: fonts)
        } else if hasConsent {
            consentCard.isHidden = true
        }
    }

    /// The card's controls, in reading order, for VoiceOver.
    var controls: [UIView] {
        placeRows.filter { !$0.isHidden } + (hasReport && !reportCard.isHidden ? reportCard.controls : [])
            + (hasConsent && !consentCard.isHidden ? consentCard.controls : [])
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

/// One place: its glyph, its name as the app shows it, where it is with its value, and Open (or
/// why it can't open now, §2.4).
final class TeamPlaceRow: UIControl {
    private(set) var place: HelpPlace?
    private let glyph = UIImageView()
    private let title = UILabel()
    private let detail = UILabel()
    private let open = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        styleCard(self)
        glyph.tintColor = Palette.ink
        glyph.contentMode = .center
        title.textColor = Palette.ink
        detail.textColor = Palette.inkSecondary
        for label in [title, detail, open] {
            label.numberOfLines = 0
            label.lineBreakMode = .byTruncatingTail
        }
        for view in [glyph, title, detail, open] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        isAccessibilityElement = true
        accessibilityIdentifier = "team.place"
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (row: TeamPlaceRow, _) in
            row.layer.borderColor = Palette.paperHairline.resolvedColor(with: row.traitCollection).cgColor
        }
        // The row's sides follow the reading direction: laid out again when it changes.
        registerForTraitChanges([UITraitLayoutDirection.self]) { (row: TeamPlaceRow, _) in row.setNeedsLayout() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ place: HelpPlace, availability: HelpPlaceAvailability, value: String?, fonts: ChatFonts) {
        self.place = place
        let m = TeamCardMetrics.self
        glyph.image = UIImage(systemName: place.glyph)
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: m.titleFont(fonts))
        title.font = m.titleFont(fonts)
        title.text = place.title
        detail.font = fonts.cardMeta
        // A place with no value to show ("") shows where it is alone, never a dangling dot.
        detail.text = m.placeDetail(place, value: value)
        open.font = fonts.cardMeta
        let line = availability.line
        open.text = m.placeOpen(line)
        open.textColor = line == nil ? Palette.accentOnPaper : Palette.inkSecondary
        isEnabled = line == nil
        let frames = m.place(title: place.title, detail: detail.text ?? "", open: open.text ?? "", width: bounds.width, fonts: fonts)
        // The row is measured for its tallest case (`placeHeight`): this one sits centered in it.
        let content = max(frames.detail.maxY, frames.open.maxY)
        let top = max(m.rowPad, (bounds.height - content) / 2)
        glyph.frame = CGRect(x: m.rowPad, y: (bounds.height - m.glyphSide) / 2, width: m.glyphSide, height: m.glyphSide)
        // A value longer than its measured room (a rare AutoFill summary) ends in "…" inside the
        // row instead of running into the card below.
        let bottom = bounds.height - m.rowPad
        func fit(_ frame: CGRect) -> CGRect {
            var frame = frame.offsetBy(dx: 0, dy: top)
            frame.size.height = max(0, min(frame.height, bottom - frame.minY))
            return frame
        }
        title.frame = fit(frames.title)
        detail.frame = fit(frames.detail)
        open.frame = fit(frames.open)
        // Right to left: the row mirrors, glyph on the right, Open on the left, its chevron
        // pointing the way the line reads (› is a mirrored character in a right-to-left line).
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        if rtl {
            for view in [glyph, title, detail, open] as [UIView] { view.frame.origin.x = bounds.width - view.frame.maxX }
            let style = NSMutableParagraphStyle()
            style.baseWritingDirection = .rightToLeft
            open.attributedText = NSAttributedString(string: open.text ?? "", attributes: [
                .paragraphStyle: style, .font: fonts.cardMeta, .foregroundColor: open.textColor ?? Palette.accentOnPaper,
            ])
        }
        open.textAlignment = TeamCardMetrics.placeStacksOpen(fonts) ? .natural : trailing(in: self)
        accessibilityLabel = [place.title, detail.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        accessibilityHint = line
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

/// Send to Abe (§9.2): exactly what goes, then the tap.
final class TeamReportCard: UIView {
    var onAction: ((TeamCardAction) -> Void)?
    private let title = UILabel()
    private let subject = UILabel()
    private let words = UILabel()
    private let device = UILabel()
    private let footer = UILabel()
    private let state = UILabel()
    private let edit = TeamCapsule(filled: false)
    private let send = TeamCapsule(filled: true)

    override init(frame: CGRect) {
        super.init(frame: frame)
        styleCard(self)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (card: TeamReportCard, _) in
            card.layer.borderColor = Palette.paperHairline.resolvedColor(with: card.traitCollection).cgColor
        }
        // Every label wraps: nothing on the card is cut at any text size.
        for label in [title, subject, words, device, footer, state] { label.numberOfLines = 0 }
        for label in [title, subject] { label.textColor = Palette.ink }
        words.textColor = Palette.ink
        for label in [device, footer, state] { label.textColor = Palette.inkSecondary }
        for view in [title, subject, words, device, footer, state, edit, send] { addSubview(view) }
        edit.addAction(UIAction { [weak self] _ in self?.onAction?(.edit) }, for: .touchUpInside)
        send.addAction(UIAction { [weak self] _ in self?.onAction?(.send) }, for: .touchUpInside)
        edit.accessibilityIdentifier = "team.report.edit"
        send.accessibilityIdentifier = "team.report.send"
        state.accessibilityIdentifier = "team.report.state"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ draft: TeamReportDraft, line: String, state value: TeamEntry.ReportState, metrics: TeamCardMetrics.Report, fonts: ChatFonts) {
        title.font = TeamCardMetrics.titleFont(fonts)
        title.text = TeamWording.reportTitle
        title.frame = metrics.title
        subject.font = fonts.cardAuthor
        subject.text = draft.subject
        subject.frame = metrics.subject
        words.font = fonts.cardCaption
        words.text = "“\(draft.words)”"
        words.frame = metrics.words
        device.font = fonts.cardMeta
        device.text = line
        device.frame = metrics.device
        footer.font = fonts.cardMeta
        footer.text = TeamWording.reportFooter
        footer.frame = metrics.footer
        let ready = value == .ready
        for label in [words, device, footer] { label.isHidden = value == .sent }
        edit.set(TeamWording.edit, font: fonts.cardCaption)
        send.set(TeamWording.sendToAbe, font: fonts.cardAuthor)
        layoutPair(quiet: edit, quietTitle: TeamWording.edit, filled: send, filledTitle: TeamWording.sendToAbe, in: metrics.buttons, fonts: fonts)
        state.font = fonts.cardAuthor
        state.frame = metrics.buttons
        state.textAlignment = value == .sent ? .natural : trailing(in: self)
        state.text = value == .sending ? TeamWording.sending : value == .sent ? TeamWording.sent : nil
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
        accessibilityElements = ready ? [title, subject, words, device, footer, edit, send]
            : value == .sent ? [title, subject, state] : [title, subject, words, device, footer, state]
    }

    var controls: [UIView] { accessibilityElements?.compactMap { $0 as? UIView } ?? [] }
}

/// The one moment the person decides about AI answers (§10.5), in the chat, not a modal.
final class TeamConsentCardView: UIView {
    var onAction: ((TeamCardAction) -> Void)?
    private let title = UILabel()
    private let body = UILabel()
    private let state = UILabel()
    private let no = TeamCapsule(filled: false)
    private let yes = TeamCapsule(filled: true)

    override init(frame: CGRect) {
        super.init(frame: frame)
        styleCard(self)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (card: TeamConsentCardView, _) in
            card.layer.borderColor = Palette.paperHairline.resolvedColor(with: card.traitCollection).cgColor
        }
        title.textColor = Palette.ink
        body.textColor = Palette.ink
        body.numberOfLines = 0
        state.numberOfLines = 0
        state.textColor = Palette.inkSecondary
        for view in [title, body, state, no, yes] { addSubview(view) }
        no.addAction(UIAction { [weak self] _ in self?.onAction?(.consent(false)) }, for: .touchUpInside)
        yes.addAction(UIAction { [weak self] _ in self?.onAction?(.consent(true)) }, for: .touchUpInside)
        no.accessibilityIdentifier = "team.consent.no"
        yes.accessibilityIdentifier = "team.consent.yes"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ card: TeamConsentCard, metrics: TeamCardMetrics.Consent, fonts: ChatFonts) {
        title.isHidden = true
        body.font = fonts.cardCaption
        body.text = TeamWording.consentBody(provider: card.provider)
        body.frame = metrics.body
        no.set(TeamWording.noThanks, font: fonts.cardCaption)
        yes.set(TeamWording.continueTitle, font: fonts.cardAuthor)
        layoutPair(quiet: no, quietTitle: TeamWording.noThanks, filled: yes, filledTitle: TeamWording.continueTitle, in: metrics.buttons, fonts: fonts)
        state.font = fonts.cardMeta
        state.frame = metrics.buttons
        state.textAlignment = trailing(in: self)
        let open = card.answer == nil
        state.text = card.answer.map(TeamCardMetrics.consentState)
        let changes = { [self] in
            no.alpha = open ? 1 : 0
            yes.alpha = open ? 1 : 0
            state.alpha = open ? 0 : 1
        }
        if window != nil, (yes.alpha == 1) != open {
            UIView.animate(withDuration: Motion.crossfadeDuration, animations: changes)
        } else {
            changes()
        }
        no.isEnabled = open
        yes.isEnabled = open
        accessibilityElements = open ? [body, no, yes] : [body, state]
    }

    var controls: [UIView] { accessibilityElements?.compactMap { $0 as? UIView } ?? [] }
}
#endif
