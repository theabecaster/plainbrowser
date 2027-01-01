#if canImport(UIKit)
@testable import DesignSystem
@testable import FeatureUI
import Foundation
import Testing
import UIKit

/// "Sent", then a small mark right after it once the message is on the other person's phone.
@MainActor
@Suite(.serialized) struct SentMarkTests {
    private let date = Date(timeIntervalSince1970: 1_796_472_000)

    private func message(_ delivery: ChatDelivery, edited: Bool = false) -> ChatMessage {
        var message = ChatMessage(
            id: MessagesFixtureModel.id(900), sender: ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe"), isOwn: true,
            text: "Home safe", date: date, delivery: delivery
        )
        message.isEdited = edited
        return message
    }

    private func row(_ message: ChatMessage, fonts: ChatFonts, width: CGFloat = 390, isGroup: Bool = false) throws -> ChatRowLayout {
        try #require(ChatMeasurer.measure(
            ChatTimeline(messages: [message], isGroup: isGroup, now: date).rows, width: width, isGroup: isGroup, fonts: fonts
        ).last)
    }

    private func shown(_ cell: ChatMessageCell) throws -> (words: UILabel, mark: UIImageView?) {
        let words = try #require(cell.furnitureViews.compactMap { $0 as? UILabel }.first { $0.text?.contains(MessagesWording.sent) == true })
        return (words, cell.markForTest)
    }

    /// From the first "Sent": the word keeps its place, and the row its height, as the mark comes.
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge], [CGFloat(320), 390])
    func theMarkComesIntoRoomThatIsThere(size: UIContentSizeCategory, width: CGFloat) throws {
        let fonts = ChatFonts(category: size)
        for edited in [false, true] {
            let sent = try row(message(.sent, edited: edited), fonts: fonts, width: width)
            let received = try row(message(.delivered, edited: edited), fonts: fonts, width: width)
            #expect(sent.footerText == received.footerText && received.footerText?.hasSuffix("Sent") == true)
            #expect(sent.footer == received.footer && sent.height == received.height && sent.footerMark == received.footerMark)
            #expect(!sent.footerReceived && received.footerReceived)
            let words = try #require(received.footer), mark = try #require(received.footerMark)
            // On the last line, beside its end, inside the bubble's edge.
            #expect(mark.minX > words.maxX && mark.minX - words.maxX <= ChatRowLayout.footerGlyphGap && mark.maxX <= width - ChatMetrics.margin)
            #expect(mark.midY > words.maxY - fonts.footer.lineHeight && mark.midY < words.maxY && mark.maxY <= received.height + 1)
        }
    }

    @Test func theLongestFooterWrapsAndKeepsTheMarkBesideItsLastWord() throws {
        let fonts = ChatFonts(category: .accessibilityExtraExtraExtraLarge)
        let received = try row(message(.delivered, edited: true), fonts: fonts, width: 240)
        let words = try #require(received.footer), mark = try #require(received.footerMark)
        #expect(words.height > fonts.footer.lineHeight * 1.5, "two lines")
        #expect(mark.minY > words.minY + fonts.footer.lineHeight * 0.9, "the mark is on the last one")
    }

    /// The label draws in the plain font, which is the wider one at the largest sizes: no word is ever cut.
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityLarge, .accessibilityExtraExtraExtraLarge], [CGFloat(240), 320, 375, 390, 402, 440])
    func theWordsAreNeverCut(size: UIContentSizeCategory, width: CGFloat) throws {
        let fonts = ChatFonts(category: size)
        let received = try row(message(.delivered, edited: true), fonts: fonts, width: width)
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: width, height: received.height))
        cell.configure(received, fonts: fonts, pictures: ChatPictures())
        let words = try shown(cell).words
        let needed = words.sizeThatFits(CGSize(width: words.bounds.width, height: .greatestFiniteMagnitude))
        #expect(needed.height <= words.bounds.height + 0.5 && needed.width <= words.bounds.width + 0.5, "\(needed) in \(words.bounds.size)")
    }

    /// Drawn, at every text size: the mark stands on the word's baseline and is no taller than its capital.
    @Test(arguments: [
        UIContentSizeCategory.extraSmall, .small, .medium, .large, .extraLarge, .extraExtraLarge, .extraExtraExtraLarge, .accessibilityMedium,
        .accessibilityLarge, .accessibilityExtraLarge, .accessibilityExtraExtraLarge, .accessibilityExtraExtraExtraLarge,
    ])
    func theMarkIsLevelWithTheWord(size: UIContentSizeCategory) throws {
        let fonts = ChatFonts(category: size), scale = CGFloat(3)
        let received = try row(message(.delivered), fonts: fonts)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: received.height + 20))
        window.overrideUserInterfaceStyle = .light
        window.isHidden = false
        defer { window.isHidden = true }
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: received.height))
        window.addSubview(cell)
        cell.configure(received, fonts: fonts, pictures: ChatPictures())
        window.layoutIfNeeded()
        let words = try #require(received.footer), mark = try #require(received.footerMark)
        let area = CGRect(x: words.minX, y: words.minY, width: mark.maxX - words.minX + 2, height: received.height - words.minY)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: area.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: area.size))
            context.cgContext.translateBy(x: -area.minX, y: -area.minY)
            cell.layer.render(in: context.cgContext)
        }
        let split = Int((words.maxX + 1 - area.minX) * scale)
        let word = try #require(ink(image, columns: 0..<split)), glyph = try #require(ink(image, columns: split..<Int(area.width * scale)))
        // Round letters reach a little under the baseline, seen in whole pixels only when large.
        #expect(abs(glyph.bottom - word.bottom) <= (size.isAccessibilityCategory ? 2 : 1), "\(size.rawValue): the word ends at \(word.bottom), the mark at \(glyph.bottom) px")
        #expect(glyph.top >= word.top - 1 && Double(glyph.bottom - glyph.top) >= Double(word.bottom - word.top) * 0.75, "\(word) \(glyph)")
    }

    /// The first and the last row with ink in these columns.
    private func ink(_ image: UIImage, columns: Range<Int>) -> (top: Int, bottom: Int)? {
        guard let source = image.cgImage else { return nil }
        let width = source.width, height = source.height
        var pixels = [UInt8](repeating: 255, count: width * height)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let rows = (0..<height).filter { y in columns.contains { $0 < width && pixels[y * width + $0] < 160 } }
        guard let first = rows.first, let last = rows.last else { return nil }
        return (first, last)
    }

    @Test func onlySentHasTheMark() throws {
        let fonts = ChatFonts(category: .large)
        for delivery in [ChatDelivery.read, .failed, .sending, .waitingForAccept] {
            let row = try row(message(delivery), fonts: fonts)
            #expect(row.footerMark == nil && !row.footerReceived, "\(delivery)")
        }
        #expect(try row(message(.read), fonts: fonts).footerText == "Read")
        #expect(try row(message(.delivered), fonts: fonts, isGroup: true).footerReceived)
    }

    /// Never only "Sent" for a message that is there; a cover too, however it came.
    @Test func voiceOverSaysDelivered() throws {
        let fonts = ChatFonts(category: .large)
        #expect(try row(message(.delivered, edited: true), fonts: fonts).footerSpoken == "Edited · Delivered")
        var hidden = message(.delivered)
        hidden.isCovered = true
        let received = try row(message(.delivered), fonts: fonts)
        for layout in [received, received.coveredInPlace(), try row(hidden, fonts: fonts)] {
            let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: layout.height))
            cell.configure(layout, fonts: fonts, pictures: ChatPictures())
            let label = try #require(cell.accessibilityLabel)
            #expect(label.contains("Delivered") && !label.contains("Sent"), "\(label)")
        }
        let sent = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        sent.configure(try row(message(.sent), fonts: fonts), fonts: fonts, pictures: ChatPictures())
        #expect(sent.accessibilityLabel?.contains("Sent") == true && sent.accessibilityLabel?.contains("Delivered") == false)
    }

    /// A cell UIKit keeps off screen must hear of the mark: its row is as tall and says the same word.
    @Test func aKeptCellHearsOfTheMark() throws {
        let fonts = ChatFonts(category: .large)
        let sent = try row(message(.sent), fonts: fonts), received = try row(message(.delivered), fonts: fonts)
        let plan = ChatRowsPlan.make(old: [sent], new: [received], basis: 0)
        #expect(plan.changedInPlace == [0] && !plan.lineArrives && !plan.settles)
    }

    @Test(arguments: [false, true]) func theMarkComesAloneAndOnce(reduceMotion: Bool) throws {
        Motion.debugReducesMotion = reduceMotion
        defer { Motion.debugReducesMotion = false }
        let fonts = ChatFonts(category: .large)
        let sent = try row(message(.sent), fonts: fonts), received = try row(message(.delivered), fonts: fonts)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        window.isHidden = false
        defer { window.isHidden = true }
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: sent.height))
        window.addSubview(cell)
        cell.configure(sent, fonts: fonts, pictures: ChatPictures())
        let before = try shown(cell)
        let place = before.words.frame
        #expect(before.mark == nil)
        cell.configure(received, fonts: fonts, pictures: ChatPictures())
        let after = try shown(cell), mark = try #require(after.mark)
        #expect(after.words.frame == place && (after.words.layer.animationKeys() ?? []).isEmpty, "the word stands")
        #expect((mark.layer.animation(forKey: ChatMessageCell.markComes) != nil) == reduceMotion)
        #expect(cell.marksDrawnForTest == (reduceMotion ? 0 : 1))
        mark.layer.removeAnimation(forKey: ChatMessageCell.markComes)
        // Filled in again (any change of the history does it), by fonts made anew: nothing starts over.
        let image = mark.image
        cell.configure(received, fonts: ChatFonts(category: .large), pictures: ChatPictures())
        #expect(mark.image === image && mark.layer.animation(forKey: ChatMessageCell.markComes) == nil)
        cell.configure(try row(message(.read), fonts: fonts), fonts: fonts, pictures: ChatPictures())
        #expect(cell.markForTest == nil)
        // Its receipt came while the row was away, and the same cell comes back with it: the mark simply stands.
        cell.configure(sent, fonts: fonts, pictures: ChatPictures())
        cell.prepareForReuse()
        cell.configure(received, fonts: fonts, pictures: ChatPictures())
        #expect(cell.markForTest?.layer.animation(forKey: ChatMessageCell.markComes) == nil && cell.markForTest?.alpha == 1)
        #expect(cell.marksDrawnForTest == (reduceMotion ? 0 : 1))
        // A word still on its way in after the sending bar takes the mark along.
        cell.configure(sent, fonts: fonts, pictures: ChatPictures())
        let come = CABasicAnimation(keyPath: "opacity")
        come.duration = 60
        try shown(cell).words.layer.add(come, forKey: ChatMessageCell.wordComes)
        cell.configure(received, fonts: fonts, pictures: ChatPictures())
        #expect(cell.markForTest != nil && cell.marksDrawnForTest == (reduceMotion ? 0 : 1))
    }

    @Test func rightToLeftTheMarkFollowsOnTheOtherSide() throws {
        let fonts = ChatFonts(category: .large)
        let received = try row(message(.delivered), fonts: fonts)
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: received.height))
        cell.semanticContentAttribute = .forceRightToLeft
        cell.configure(received, fonts: fonts, pictures: ChatPictures())
        let (words, mark) = try shown(cell)
        #expect(words.textAlignment == .left)
        #expect(try #require(mark).frame.maxX < words.frame.minX && words.frame.minX - (mark?.frame.maxX ?? 0) <= ChatRowLayout.footerGlyphGap + 1)
    }
}
#endif
