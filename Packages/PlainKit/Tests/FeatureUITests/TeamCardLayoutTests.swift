#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import Testing
import UIKit
@testable import FeatureUI

/// Plain Team's cards keep every word at every text size and width (§2.4, §9.2): a place's name
/// and line wrap inside a row measured for its tallest case, and a report shows all it sends.
@MainActor
@Suite struct TeamCardLayoutTests {
    private let sizes: [UIContentSizeCategory] = [.large, .accessibilityMedium, .accessibilityExtraExtraExtraLarge]
    private let widths: [CGFloat] = [240, 300, 360]

    @Test func everyPlaceFitsItsRowWhateverItSays() {
        for category in sizes {
            let fonts = ChatFonts(category: category)
            for width in widths {
                for place in HelpPlace.allCases {
                    let height = TeamCardMetrics.placeHeight(place, width: width, fonts: fonts)
                    for answer in place.possibleAvailabilities {
                        let detail = TeamCardMetrics.placeDetail(place, value: nil)
                        let frames = TeamCardMetrics.place(
                            title: place.title, detail: detail, open: TeamCardMetrics.placeOpen(answer.line), width: width, fonts: fonts
                        )
                        // Its words in full: each label as tall as its text wrapped to its width.
                        let title = ChatMeasurer.height(of: place.title, font: TeamCardMetrics.titleFont(fonts), width: frames.title.width)
                        #expect(frames.title.height >= title, "\(place.id) at \(category.rawValue), \(width)")
                        #expect(frames.height <= height + 0.5, "\(place.id) \(answer) at \(category.rawValue), \(width)")
                        #expect(frames.open.maxX <= width - TeamCardMetrics.rowPad + 0.5)
                        #expect(frames.detail.maxX <= frames.open.minX || TeamCardMetrics.placeStacksOpen(fonts))
                    }
                }
            }
        }
    }

    @Test func aLongNameWrapsOnANarrowCard() {
        let fonts = ChatFonts(category: .accessibilityExtraExtraExtraLarge)
        let frames = TeamCardMetrics.place(
            title: HelpPlace.settingsClearHistory.title, detail: "Settings", open: TeamCardMetrics.placeOpen(nil), width: 240, fonts: fonts
        )
        #expect(frames.title.height > ceil(TeamCardMetrics.titleFont(fonts).lineHeight) * 1.5)
    }

    /// The card as drawn: every label and button of a place, a report and a consent card, at
    /// the largest sizes and narrowest widths, is as tall as its words need at its width.
    @Test func everyDrawnControlFitsItsWords() {
        for category in sizes {
            let fonts = ChatFonts(category: category)
            for width in widths {
                var cards: [TeamCardView] = []
                for state in [TeamEntry.ReportState.ready, .sending, .sent] {
                    let card = TeamCardView()
                    card.configure(ChatTeamMark(
                        byline: .automatic, places: [.settingsClearHistory, .pagePermissions],
                        report: TeamReportDraft(subject: "Back leaves a blank page", words: "After two taps on Back the page is blank."),
                        reportState: state, reportLine: "Plain 1.0 (7) · iOS 27.2 · iPhone", isLocal: true
                    ), width: width, fonts: fonts, places: nil)
                    cards.append(card)
                }
                for answer in [nil, TeamConsentCard.Answer.yes, .no] {
                    for processor in [nil, Self.longProcessor] as [String?] {
                        let card = TeamCardView()
                        card.configure(
                            ChatTeamMark(byline: .automatic, consent: TeamConsentCard(provider: "openai", question: "q", answer: answer, processor: processor),
                                         isLocal: true),
                            width: width, fonts: fonts, places: nil
                        )
                        cards.append(card)
                    }
                }
                let details = TeamDeviceDetails(version: "1.3", build: 2612101200, ios: "27.2", model: "iPad Pro 12.9-inch (6th generation)",
                                                 device: "tablet", lang: "es")
                for choice in [nil, TeamDeviceCard.Choice.shared, .declined] {
                    let card = TeamCardView()
                    card.configure(
                        ChatTeamMark(byline: .automatic, device: TeamDeviceCard(questionID: "q", question: "q", reason: .screen, details: details, choice: choice),
                                     isLocal: true),
                        width: width, fonts: fonts, places: nil
                    )
                    cards.append(card)
                }
                for view in cards.flatMap(Self.leaves) where !view.isHidden && view.alpha > 0 && view.bounds.width > 0 {
                    let needed = view.sizeThatFits(CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude))
                    let where_ = "\(type(of: view)) '\(Self.text(view))' at \(category.rawValue), \(width)"
                    #expect(needed.height <= view.bounds.height + 1, "\(where_): \(needed.height) tall in \(view.bounds.height)")
                    // A one-line label is never cut across.
                    if let label = view as? UILabel, label.numberOfLines == 1 {
                        #expect(label.intrinsicContentSize.width <= view.bounds.width + 1, "\(where_): cut across")
                    }
                }
            }
        }
    }

    /// The consent card's small Privacy Policy link sits under the card's words, on its own words,
    /// at every size and width; VoiceOver reaches it right after the words; a tap asks for the policy.
    @Test func theConsentCardLinksThePrivacyPolicy() throws {
        for category in sizes {
            let fonts = ChatFonts(category: category)
            for width in widths {
                let where_ = "\(category.rawValue), \(width)"
                let card = Self.sized(ChatTeamMark(byline: .automatic, consent: TeamConsentCard(provider: "p", question: "q"), isLocal: true),
                                      width: width, fonts: fonts)
                let link = try #require(card.controls.compactMap { $0 as? TeamTextLink }.first, "\(where_)")
                let body = try #require(card.controls.first as? UILabel)
                #expect(card.controls.firstIndex { $0 === link } == 1, "after the words, before the buttons: \(where_)")
                #expect(link.accessibilityTraits.contains(.link) && link.accessibilityLabel == TeamWording.consentLink)
                let words = body.convert(body.bounds, to: card)
                let frame = link.convert(link.bounds, to: card)
                #expect(frame.width > 0 && frame.minY >= words.maxY, "under the words: \(frame) after \(words) at \(where_)")
                #expect(card.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "inside the card: \(frame) at \(where_)")
                let yes = try #require(card.controls.last)
                #expect(frame.maxY <= yes.convert(yes.bounds, to: card).minY, "above the buttons: \(where_)")
                var asked: TeamCardAction?
                card.onAction = { asked = $0 }
                link.sendActions(for: .touchUpInside)
                #expect(asked == .privacy)
            }
        }
    }

    /// A card view as a message cell places it: as wide as the text, as tall as
    /// `TeamCardMetrics.height` says (ChatMeasurer's `teamCard` frame). A bare `TeamCardView()` is
    /// zero by zero: `configure` places the parts and never sizes the view, so nothing is "inside"
    /// it. Every card it holds ends inside that height.
    static func sized(_ mark: ChatTeamMark, width: CGFloat, fonts: ChatFonts) -> TeamCardView {
        let card = TeamCardView(frame: CGRect(x: 0, y: 0, width: width, height: TeamCardMetrics.height(mark, width: width, fonts: fonts)))
        card.configure(mark, width: width, fonts: fonts, places: nil)
        for part in card.subviews where !part.isHidden {
            #expect(part.frame.maxY <= card.bounds.maxY + 0.5, "a card ends below the measured height: \(part.frame) in \(card.bounds)")
        }
        return card
    }

    /// A made-up company as long as the server allows (64 characters): the line wraps, never cuts.
    static let longProcessor = "Example Processing Company of the Northern Hemisphere Holding Co"

    /// "Processed by <company>." (owner, 2026-12-10): one small grey line right under the Privacy
    /// Policy link, in the link's type, above the buttons, at every size and width; VoiceOver reads
    /// it after the link. A card with no company has no line and no room for one.
    @Test func theConsentCardNamesTheProcessorUnderTheLink() throws {
        #expect(Self.longProcessor.count == 64)
        for category in sizes {
            let fonts = ChatFonts(category: category)
            for width in widths {
                let where_ = "\(category.rawValue), \(width)"
                for answer in [nil, TeamConsentCard.Answer.yes] {
                    let card = Self.sized(ChatTeamMark(byline: .automatic, consent: TeamConsentCard(provider: "p", question: "q", answer: answer,
                                                                                                    processor: Self.longProcessor), isLocal: true),
                                          width: width, fonts: fonts)
                    let link = try #require(card.controls.compactMap { $0 as? TeamTextLink }.first, "\(where_)")
                    let line = try #require(card.controls.compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "team.consent.processor" },
                                            "the line: \(where_)")
                    #expect(line.text == "Processed by \(Self.longProcessor).")
                    #expect(line.font == fonts.cardMeta && line.textColor == Palette.inkSecondary, "the link's type, grey: \(where_)")
                    #expect(card.controls.firstIndex { $0 === line } == 2, "right after the link: \(where_)")
                    if answer == nil {
                        let sure = try #require(card.controls.first { $0.accessibilityIdentifier == "team.consent.yes" } as? UIControl)
                        #expect(sure.isEnabled, "Sure with the line: \(where_)")
                    }
                    let linkFrame = link.convert(link.bounds, to: card)
                    let lineFrame = line.convert(line.bounds, to: card)
                    #expect(lineFrame.minY >= linkFrame.maxY - 1 && lineFrame.minY <= linkFrame.maxY + TeamCardMetrics.gap, "under the link: \(where_)")
                    #expect(card.bounds.insetBy(dx: -0.5, dy: -0.5).contains(lineFrame), "inside the card: \(where_)")
                    let last = try #require(card.controls.last)
                    #expect(lineFrame.maxY <= last.convert(last.bounds, to: card).minY, "above the buttons: \(where_)")
                    let needed = line.sizeThatFits(CGSize(width: line.bounds.width, height: .greatestFiniteMagnitude))
                    #expect(needed.height <= line.bounds.height + 1, "never cut: \(where_)")
                }
                let plain = TeamCardMetrics.consent(TeamConsentCard(provider: "p", question: "q"), width: width, fonts: fonts)
                let named = TeamCardMetrics.consent(TeamConsentCard(provider: "p", question: "q", processor: "Example Co."), width: width, fonts: fonts)
                #expect(plain.processor.height == 0 && plain.buttons.minY < named.buttons.minY, "no company, no line: \(where_)")
                let card = TeamCardView()
                card.configure(ChatTeamMark(byline: .automatic, consent: TeamConsentCard(provider: "p", question: "q"), isLocal: true),
                               width: width, fonts: fonts, places: nil)
                #expect(!card.controls.contains { $0.accessibilityIdentifier == "team.consent.processor" }, "\(where_)")
                // A card that names no processor (an older build's) takes no Sure; No Thanks stays.
                let sure = try #require(card.controls.first { $0.accessibilityIdentifier == "team.consent.yes" } as? UIControl)
                let noThanks = try #require(card.controls.first { $0.accessibilityIdentifier == "team.consent.no" } as? UIControl)
                #expect(!sure.isEnabled && noThanks.isEnabled, "\(where_)")
            }
        }
    }

    /// The device card shows every row it would send in full, then Not Now and Share; after a
    /// choice it folds to a capsule only as wide as its words, a check only for Shared.
    @Test func theDeviceCardShowsEveryRowAndFoldsToACapsule() {
        let details = TeamDeviceDetails(version: "1.3", build: 2612101200, ios: "27.2", model: "iPhone 17 Pro Max", device: "phone-large", lang: "en")
        for category in sizes {
            let fonts = ChatFonts(category: category)
            for width in widths {
                let where_ = "\(category.rawValue), \(width)"
                let open = TeamCardMetrics.device(TeamDeviceCard(questionID: "q", question: "q", reason: .version, details: details), width: width, fonts: fonts)
                #expect(open.rows.count == details.rows.count, "\(where_)")
                for (row, frame) in zip(details.rows, open.rows) {
                    #expect(frame.height + 0.5 >= ChatMeasurer.height(of: row, font: fonts.cardCaption, width: frame.width), "\(row) at \(where_)")
                    #expect(frame.maxX <= width - TeamCardMetrics.pad + 0.5)
                }
                #expect(open.buttons.minY >= (open.rows.last?.maxY ?? 0) && open.height >= open.buttons.maxY, "\(where_)")
                #expect(open.height == open.openHeight)
                for choice in [TeamDeviceCard.Choice.shared, .declined] {
                    let card = TeamDeviceCard(questionID: "q", question: "q", reason: .version, details: details, choice: choice)
                    let folded = TeamCardMetrics.device(card, width: width, fonts: fonts)
                    let words = TeamCardMetrics.deviceState(choice)
                    #expect(folded.height < open.height, "\(choice) at \(where_)")
                    #expect(folded.openHeight == open.height)
                    #expect(folded.capsule.width <= width + 0.5 && folded.capsule.minX == 0)
                    #expect(folded.label.height + 0.5 >= ChatMeasurer.height(of: words, font: fonts.cardMeta, width: folded.label.width))
                    #expect(folded.label.maxX <= folded.capsule.width + 0.5 && folded.label.maxY <= folded.capsule.height + 0.5)
                    #expect((folded.glyph.width > 0) == (choice == .shared))
                }
            }
        }
        // In the chat, the card is part of the bubble, under the ask's words.
        let team = ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")
        var message = ChatMessage(id: UUID(), sender: team, isOwn: false, text: TeamWording.deviceAsk(.version, lang: "en"), date: Date())
        message.team = ChatTeamMark(byline: .automatic, device: TeamDeviceCard(questionID: "q", question: "q", reason: .version, details: details),
                                    isLocal: true)
        let fonts = ChatFonts(category: .large)
        let rows = ChatMeasurer.measure(ChatTimeline(messages: [message], isGroup: false, now: Date()).rows, width: 390, isGroup: false, fonts: fonts)
        let card = rows.compactMap(\.teamCard).first
        #expect(card != nil && (card?.height ?? 0) >= TeamCardMetrics.device(message.team!.device!, width: card?.width ?? 0, fonts: fonts).height)
    }

    /// A Plain Team answer of a single emoji with a place keeps its card (never the large emoji
    /// alone, which has no card).
    @Test func anEmojiAnswerKeepsItsCard() throws {
        let team = ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")
        var message = ChatMessage(id: UUID(), sender: team, isOwn: false, text: "👍", date: Date())
        message.team = ChatTeamMark(byline: .automatic, places: [.settingsSearchEngine], isLocal: true)
        let timeline = ChatTimeline(messages: [message], isGroup: false, now: Date())
        let rows = ChatMeasurer.measure(timeline.rows, width: 390, isGroup: false, fonts: ChatFonts(category: .large))
        let row = try #require(rows.first { $0.teamCard != nil || $0.isEmojiOnly })
        #expect(row.teamCard != nil)
        #expect(!row.isEmojiOnly)
    }

    /// An automatic answer is plain text: an address in it is never a link, whatever the server's
    /// checks let through. Abe's own words keep their links.
    @Test func anAutomaticAnswerHasNoLinks() {
        let team = ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")
        for byline in [ChatTeamMark.Byline.automatic, .ai, nil] {
            var message = ChatMessage(id: UUID(), sender: team, isOwn: false,
                                      text: "See https://example.com for more.", date: Date())
            message.team = ChatTeamMark(byline: byline, places: [], isLocal: false)
            let timeline = ChatTimeline(messages: [message], isGroup: false, now: Date())
            let rows = ChatMeasurer.measure(timeline.rows, width: 390, isGroup: false, fonts: ChatFonts(category: .large))
            let links = rows.flatMap(\.links)
            #expect(links.isEmpty == (byline != nil), "\(String(describing: byline))")
        }
    }

    /// Right to left, a place's row mirrors: its glyph on the right of its name, Open on the left.
    @Test func aPlaceRowMirrorsRightToLeft() {
        let fonts = ChatFonts(category: .large)
        for rtl in [false, true] {
            // In a window, as on screen: the reading direction reaches the row through the hierarchy.
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
            window.traitOverrides.layoutDirection = rtl ? .rightToLeft : .leftToRight
            let card = TeamCardView()
            window.addSubview(card)
            card.configure(
                ChatTeamMark(byline: .automatic, places: [.settingsSearchEngine], isLocal: true), width: 360, fonts: fonts, places: nil
            )
            window.layoutIfNeeded()
            card.layoutIfNeeded()
            Self.all(card).forEach { $0.layoutIfNeeded() }
            guard let row = Self.all(card).compactMap({ $0 as? TeamPlaceRow }).first,
                  let glyph = row.subviews.compactMap({ $0 as? UIImageView }).first,
                  let title = row.subviews.compactMap({ $0 as? UILabel }).first(where: { $0.text == HelpPlace.settingsSearchEngine.title }),
                  let open = row.subviews.compactMap({ $0 as? UILabel }).first(where: { $0.text == TeamCardMetrics.placeOpen(nil) })
            else {
                Issue.record("no place row")
                continue
            }
            #expect((glyph.frame.midX > title.frame.midX) == rtl, "glyph side, rtl \(rtl)")
            #expect((open.frame.midX < title.frame.midX) == rtl, "Open side, rtl \(rtl)")
            #expect(row.bounds.contains(glyph.frame) && row.bounds.contains(open.frame))
        }
    }

    private static func all(_ view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + all($0) }
    }

    private static func leaves(_ view: UIView) -> [UIView] {
        view.subviews.flatMap { sub -> [UIView] in
            if sub is UILabel || sub is UIButton { return [sub] }
            return leaves(sub)
        }
    }

    private static func text(_ view: UIView) -> String {
        (view as? UILabel)?.text ?? (view as? UIButton)?.configuration?.attributedTitle.map { String($0.characters) } ?? ""
    }

    @Test func aReportShowsAllItSends() {
        let fonts = ChatFonts(category: .accessibilityExtraExtraExtraLarge)
        let words = String(repeating: "The page goes blank after I tap Back twice. ", count: 20)
        let draft = TeamReportDraft(subject: "Back leaves a blank page on every site I tried today", words: words)
        let report = TeamCardMetrics.report(draft, line: "Plain 1.0 · iOS 27.2 · iPhone", width: 300, fonts: fonts)
        let inner = 300 - TeamCardMetrics.pad * 2
        #expect(report.subject.height >= ChatMeasurer.height(of: draft.subject, font: fonts.cardAuthor, width: inner))
        #expect(report.words.height >= ChatMeasurer.height(of: "“\(words)”", font: fonts.cardCaption, width: inner))
    }
}
#endif
