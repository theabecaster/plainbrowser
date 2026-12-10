#if os(iOS)
import BrowserCore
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
