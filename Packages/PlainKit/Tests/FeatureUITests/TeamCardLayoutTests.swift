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
                        let line = TeamCardMetrics.placeLine(detail: detail, unavailable: answer.line)
                        let frames = TeamCardMetrics.place(title: place.title, line: line, width: width, fonts: fonts)
                        // Its words in full: each label as tall as its text wrapped to its width.
                        let title = ChatMeasurer.height(of: place.title, font: TeamCardMetrics.titleFont(fonts), width: frames.title.width)
                        // A place whose name says it all (Messages, the switcher) has no second line.
                        let second = line.isEmpty ? 0 : ChatMeasurer.height(of: line, font: fonts.cardMeta, width: frames.detail.width)
                        #expect(frames.title.height >= title, "\(place.id) at \(category.rawValue), \(width)")
                        #expect(frames.detail.height >= second, "\(place.id) \(answer) at \(category.rawValue), \(width)")
                        #expect(frames.height <= height + 0.5, "\(place.id) \(answer) at \(category.rawValue), \(width)")
                        // The chevron keeps the trailing edge, clear of the words.
                        #expect(frames.chevron.maxX <= width - TeamCardMetrics.rowPadX + 0.5)
                        #expect(frames.title.maxX <= frames.chevron.minX && frames.detail.maxX <= frames.chevron.minX)
                    }
                }
            }
        }
    }

    /// A place's row keeps no room it never uses: one that can only say where it is, in one line,
    /// is its name and that line tall (the old card kept room for a wrapped Open corner).
    @Test func aPlaceRowHasNoDeadSpace() {
        let fonts = ChatFonts(category: .large)
        // Downloads: "Downloads" over "More", or "Not available here." in its place; each fits one
        // line at 300 pt, so the row is one title line, 2 pt, one line, and its padding: nothing
        // kept for a corner that wraps (the old card was a line taller).
        let height = TeamCardMetrics.placeHeight(.downloads, width: 300, fonts: fonts)
        let expected = ceil(TeamCardMetrics.titleFont(fonts).lineHeight) + 2 + ceil(fonts.cardMeta.lineHeight) + TeamCardMetrics.rowPadY * 2
        #expect(abs(height - expected) <= 2, "\(height) vs \(expected)")
        // Its second line says why it can't open, in words, when it can't.
        #expect(TeamCardMetrics.placeLine(detail: "More", unavailable: "Not available here.") == "Not available here.")
        #expect(TeamCardMetrics.placeLine(detail: "More", unavailable: nil) == "More")
        // AutoFill keeps no room for its value: the row is its name and "Settings", and a value
        // shows only when it fits that line; a long one leaves "Settings" alone, never cut.
        let autofill = TeamCardMetrics.placeHeight(.settingsAutofill, width: 300, fonts: fonts)
        #expect(abs(autofill - expected) <= 2, "\(autofill) vs \(expected)")
        let short = TeamCardMetrics.placeShows(.settingsAutofill, line: nil, value: "On", height: autofill, width: 300, fonts: fonts)
        #expect(short == TeamCardMetrics.placeDetail(.settingsAutofill, value: "On"))
        let long = String(repeating: "Passwords and cards ", count: 4)
        let shown = TeamCardMetrics.placeShows(.settingsAutofill, line: nil, value: long, height: autofill, width: 300, fonts: fonts)
        #expect(shown == TeamCardMetrics.placeDetail(.settingsAutofill, value: nil))
        #expect(TeamCardMetrics.placeShows(.settingsAutofill, line: "Not available here.", value: "On", height: autofill, width: 300, fonts: fonts) == "Not available here.")
    }

    /// A disabled place row says what it shows: its name and why it can't open, in its label.
    @Test func aDisabledPlaceRowSaysWhy() {
        let row = TeamPlaceRow(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
        row.show(.downloads, availability: .notHere, value: nil, fonts: ChatFonts(category: .large))
        #expect(row.accessibilityLabel?.contains("Not available here.") == true)
        #expect(!row.isEnabled)
    }

    @Test func aLongNameWrapsOnANarrowCard() {
        let fonts = ChatFonts(category: .accessibilityExtraExtraExtraLarge)
        let frames = TeamCardMetrics.place(title: HelpPlace.settingsClearHistory.title, line: "Settings", width: 240, fonts: fonts)
        #expect(frames.title.height > ceil(TeamCardMetrics.titleFont(fonts).lineHeight) * 1.5)
    }

    /// On its way and sent, the report card folds to its words and a capsule ("Sending…", then a
    /// check and "Sent"), shorter than the open card, the capsule inside it.
    @Test func aReportOnItsWayFoldsToACapsule() {
        let fonts = ChatFonts(category: .large)
        let draft = TeamReportDraft(subject: "Back leaves a blank page", words: "After two taps on Back the page is blank.")
        let ready = TeamCardMetrics.report(draft, line: "Plain 1.0 (7) · iOS 27.2 · iPhone", width: 300, fonts: fonts)
        for state in [TeamEntry.ReportState.sending, .sent] {
            let folded = TeamCardMetrics.report(draft, line: "Plain 1.0 (7) · iOS 27.2 · iPhone", width: 300, fonts: fonts, state: state)
            #expect(folded.height < ready.height, "\(state)")
            #expect(folded.capsule.frame.minY >= folded.words.maxY && folded.capsule.frame.maxY <= folded.height - TeamCardMetrics.pad + 0.5)
            #expect((folded.capsule.glyph.width > 0) == (state == .sent))
            #expect(TeamCardMetrics.reportState(state) == (state == .sent ? "Sent" : "Sending…"))
            #expect(folded.buttons.height == 0)
        }
    }

    /// The report card promises nothing about replies (owner, 2026-12-17): ready, it has no footer
    /// line and its buttons follow the device line; only a failed send says so in the footer.
    @Test func theReportFooterShowsOnlyAFailedSend() {
        let fonts = ChatFonts(category: .large)
        let draft = TeamReportDraft(subject: "Back leaves a blank page", words: "After two taps on Back the page is blank.")
        let ready = TeamCardMetrics.report(draft, line: "Plain 1.0 (7) · iOS 27.2 · iPhone", width: 300, fonts: fonts)
        let failed = TeamCardMetrics.report(draft, line: "Plain 1.0 (7) · iOS 27.2 · iPhone", width: 300, fonts: fonts, failed: true)
        #expect(ready.footer.height == 0)
        #expect(failed.footer.height > 0)
        #expect(ready.buttons.minY < failed.buttons.minY)
        #expect(ready.buttons.minY - ready.device.maxY == failed.buttons.minY - failed.footer.maxY)
        #expect(TeamWording.sendToTeam == "Send to the Team")
    }

    /// The card as drawn: every label and button of a place, a report and a device card, at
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

    /// Right to left, a place's row mirrors: its glyph on the right of its name, the chevron on the left.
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
                  let open = row.subviews.compactMap({ $0 as? UIImageView }).last
            else {
                Issue.record("no place row")
                continue
            }
            #expect((glyph.frame.midX > title.frame.midX) == rtl, "glyph side, rtl \(rtl)")
            #expect((open.frame.midX < title.frame.midX) == rtl, "chevron side, rtl \(rtl)")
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
