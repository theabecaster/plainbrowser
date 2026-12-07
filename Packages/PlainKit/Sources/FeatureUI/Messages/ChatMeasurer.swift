#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The fonts of a conversation at one text size. Made once per measure, off the main thread.
nonisolated struct ChatFonts: @unchecked Sendable {
    let category: UIContentSizeCategory
    let body: UIFont
    let emoji: UIFont
    let name: UIFont
    let footer: UIFont
    let footerStrong: UIFont
    let separator: UIFont
    let quote: UIFont
    let quoteAuthor: UIFont
    let cardAuthor: UIFont
    let cardCaption: UIFont
    let cardMeta: UIFont
    let reaction: UIFont
    /// The text's colors, taken on the main actor (the palette is its own), used off it.
    let ownText: UIColor
    let theirText: UIColor
    let quietText: UIColor

    @MainActor
    init(category: UIContentSizeCategory) {
        ownText = MessagesDesign.ownText
        theirText = MessagesDesign.theirText
        quietText = Palette.inkSecondary
        self.category = category
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        body = ChatMetrics.font(.body, traits: traits)
        emoji = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 44), maximumPointSize: 72, compatibleWith: traits)
        name = ChatMetrics.font(.caption1, weight: .medium, traits: traits)
        footer = ChatMetrics.font(.caption1, traits: traits)
        footerStrong = ChatMetrics.font(.caption1, weight: .semibold, traits: traits)
        separator = ChatMetrics.font(.caption1, weight: .medium, traits: traits)
        quote = ChatMetrics.font(.footnote, traits: traits)
        quoteAuthor = ChatMetrics.font(.footnote, weight: .semibold, traits: traits)
        cardAuthor = ChatMetrics.font(.subheadline, weight: .semibold, traits: traits)
        cardCaption = ChatMetrics.font(.subheadline, traits: traits)
        cardMeta = ChatMetrics.font(.footnote, traits: traits)
        reaction = ChatMetrics.font(.footnote, weight: .medium, traits: traits)
    }
}

/// Where a card's parts sit, in the card's own coordinates. The picture's place comes from the
/// card's data, never from the picture: the card is the same before and after it lands.
nonisolated struct ChatCardLayout: Hashable, Sendable {
    var size: CGSize = .zero
    var mark: CGRect = .zero
    var author: CGRect = .zero
    var platform: CGRect = .zero
    var image: CGRect?
    var caption: CGRect?
    var address: CGRect?

    static let padding: CGFloat = ChatMetrics.m
    static let gap: CGFloat = ChatMetrics.s
    /// The picture's shapes a card allows: from a tall video (9:16) to a wide link picture.
    static let aspects: ClosedRange<Double> = 0.5625...1.91

    static func authorText(_ card: PostCard) -> String {
        card.authorName ?? card.handle.map { "@\($0)" } ?? cardKind(card)
    }

    /// "Instagram post", or "Link" for an address of no known platform.
    static func cardKind(_ card: PostCard) -> String {
        card.platform == nil ? MessagesWording.webPost : card.fallbackTitle
    }

    static func captionText(_ card: PostCard) -> String? { card.caption ?? card.title }

    static func addressText(_ url: URL) -> String {
        var host = url.host() ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let path = url.path()
        return path == "/" ? host : host + path
    }

    init(card: PostCard, width: CGFloat, fonts: ChatFonts) {
        var width = width
        // A tall picture narrows its card (never under 200 pt) so the picture keeps its shape.
        if let aspect = card.imageAspect, !card.isFallback || card.imageData != nil {
            let clamped = min(max(aspect, Self.aspects.lowerBound), Self.aspects.upperBound)
            let limit = CGFloat(FixedChoices.messagesCardPictureMaxHeight)
            if (width - Self.padding * 2) / clamped > limit {
                width = min(width, max(200, (limit * clamped).rounded() + Self.padding * 2))
            }
        }
        let inner = width - Self.padding * 2
        var y = Self.padding
        let headerHeight = ceil(max(fonts.cardAuthor.lineHeight, fonts.cardMeta.lineHeight))
        let markSide = ceil(fonts.cardMeta.lineHeight)
        mark = CGRect(x: Self.padding, y: y + (headerHeight - markSide) / 2, width: markSide, height: markSide)
        let platformName = card.platform?.displayName ?? ""
        // The platform's name yields to the author's at large sizes: the mark still says it.
        // And on the fallback card, where the first line already names it ("Instagram post").
        let platformWidth = platformName.isEmpty || card.isFallback || fonts.category.isAccessibilityCategory
            ? 0 : ceil((platformName as NSString).size(withAttributes: [.font: fonts.cardMeta]).width)
        platform = CGRect(x: width - Self.padding - platformWidth, y: y, width: platformWidth, height: headerHeight)
        let authorX = mark.maxX + 6
        author = CGRect(x: authorX, y: y, width: max(0, platform.minX - (platformWidth > 0 ? Self.gap : 0) - authorX), height: headerHeight)
        y += headerHeight
        if let aspect = card.imageAspect, !card.isFallback || card.imageData != nil {
            let clamped = min(max(aspect, Self.aspects.lowerBound), Self.aspects.upperBound)
            y += Self.gap
            let height = (inner / clamped).rounded()
            image = CGRect(x: Self.padding, y: y, width: inner, height: height)
            y += height
        }
        if let text = Self.captionText(card) {
            y += Self.gap
            let limit = ceil(fonts.cardCaption.lineHeight * 3)
            let height = min(limit, ChatMeasurer.height(of: text, font: fonts.cardCaption, width: inner))
            caption = CGRect(x: Self.padding, y: y, width: inner, height: height)
            y += height
        }
        if card.isFallback {
            y += Self.xs
            let height = ceil(fonts.cardMeta.lineHeight)
            address = CGRect(x: Self.padding, y: y, width: inner, height: height)
            y += height
        }
        size = CGSize(width: width, height: y + Self.padding)
    }

    private static let xs: CGFloat = ChatMetrics.xs
}

/// A row measured: its height and where each part sits, in the row's coordinates as a
/// left-to-right layout places them (the cell mirrors them for right-to-left).
nonisolated struct ChatRowLayout: @unchecked Sendable {
    var row: ChatTimeline.Row
    var height: CGFloat = 0
    /// The centered line of a separator or a notice.
    var line: CGRect = .zero
    var name: CGRect?
    var avatar: CGRect?
    var card: CGRect?
    var cardLayout: ChatCardLayout?
    var bubble: CGRect?
    var quote: CGRect?
    var quoteAuthor: CGRect = .zero
    var quoteText: CGRect = .zero
    var text: CGRect?
    var attributedText: NSAttributedString?
    var links: [(range: NSRange, url: URL)] = []
    var isEmojiOnly = false
    var reactions: CGRect?
    var reactionText: String?
    var footer: CGRect?
    var footerText: String?
    var footerRetries = false
    /// The footer shows a send on its way after Retry: a spinner beside "Sending…".
    var footerBusy = false
    /// The footer says something went wrong, with no action ("Not delivered to Ana").
    var footerWarns = false
    /// The time at the row's trailing edge, pulled into view with the timestamps.
    var time: String?
    /// A key change row's parts (`ChatKeyChangeCell`).
    var keyChange: ChatKeyChangeLayout?

    var id: ChatTimeline.RowID { row.id }

    /// The part a tap, a menu or the zoom is about: the card when there is one, else the bubble.
    var focus: CGRect? { card ?? bubble }
}

/// Measures rows off the main thread (`messages.md` §8). TextKit's string measuring is safe on
/// any thread; nothing here touches a view.
nonisolated enum ChatMeasurer {
    static func height(of text: String, font: UIFont, width: CGFloat) -> CGFloat {
        ceil((text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font], context: nil
        ).height)
    }

    static func size(of text: NSAttributedString, width: CGFloat) -> CGSize {
        let rect = text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        )
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }

    nonisolated(unsafe) private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The links in `text` (web addresses only).
    static func links(in text: String) -> [(range: NSRange, url: URL)] {
        // Nothing that could be an address: no detector run (most messages).
        guard text.contains("."), let linkDetector else { return [] }
        return linkDetector.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).compactMap { match in
            guard let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
            return (match.range, url)
        }
    }

    static func bubbleWidth(in width: CGFloat) -> CGFloat {
        min(floor(width * CGFloat(FixedChoices.messagesBubbleWidthShare)), CGFloat(FixedChoices.messagesBubbleMaxWidth))
    }

    static func cardWidth(in width: CGFloat) -> CGFloat {
        min(bubbleWidth(in: width), CGFloat(FixedChoices.messagesCardMaxWidth))
    }

    static func measure(_ rows: [ChatTimeline.Row], width: CGFloat, isGroup: Bool, fonts: ChatFonts) -> [ChatRowLayout] {
        var previousWasBubble = false
        return rows.enumerated().map { index, row in
            var layout = ChatRowLayout(row: row)
            switch row {
            case .separator(_, let text), .notice(_, let text):
                let isNotice = if case .notice = row { true } else { false }
                let font = isNotice ? fonts.footer : fonts.separator
                let textWidth = width - ChatMetrics.margin * 4
                let height = Self.height(of: text, font: font, width: textWidth)
                let top: CGFloat = index == 0 ? ChatMetrics.m : (isNotice ? ChatMetrics.s : ChatMetrics.l)
                layout.line = CGRect(x: ChatMetrics.margin * 2, y: top, width: textWidth, height: height)
                layout.height = top + height + (isNotice ? ChatMetrics.s : ChatMetrics.xs)
                previousWasBubble = false
            case .bubble(_, let bubble):
                measure(bubble, into: &layout, width: width, isGroup: isGroup, fonts: fonts, afterBubble: previousWasBubble)
                previousWasBubble = true
            case .keyChange(_, let message):
                let change = ChatKeyChangeLayout(message: message, width: width, isFirst: index == 0, fonts: fonts)
                layout.keyChange = change
                layout.height = change.height
                previousWasBubble = false
            }
            return layout
        }
    }

    private static func measure(
        _ bubble: ChatTimeline.Bubble, into layout: inout ChatRowLayout, width: CGFloat, isGroup: Bool, fonts: ChatFonts, afterBubble: Bool
    ) {
        let message = bubble.message
        let own = message.isOwn
        let margin = ChatMetrics.margin
        let leading = margin + (isGroup && !own ? ChatMetrics.smallAvatar + ChatMetrics.avatarGap : 0)
        let maxBubble = min(bubbleWidth(in: width), width - leading - margin)
        let insets = ChatMetrics.bubbleInsets
        var y: CGFloat = afterBubble ? (bubble.startsRun ? ChatMetrics.turnSpacing : ChatMetrics.runSpacing) : ChatMetrics.xs
        /// Places a part of `size` on the message's side.
        func place(_ size: CGSize, at y: CGFloat) -> CGRect {
            CGRect(x: own ? width - margin - size.width : leading, y: y, width: size.width, height: size.height)
        }

        if bubble.showsName {
            let height = ceil(fonts.name.lineHeight)
            layout.name = CGRect(x: leading + insets.left, y: y, width: maxBubble - insets.left, height: height)
            y += height + 2
        }
        if let card = message.card {
            let cardLayout = ChatCardLayout(card: card, width: min(cardWidth(in: width), maxBubble), fonts: fonts)
            layout.cardLayout = cardLayout
            layout.card = place(cardLayout.size, at: y)
            y += cardLayout.size.height
        }

        let isWaiting = message.kind == .waiting
        let text = isWaiting ? MessagesWording.waitingForMessage : message.text
        if !text.isEmpty || message.quote != nil {
            if layout.card != nil { y += 3 }
            let emojiOnly = !isWaiting && message.quote == nil && ChatMetrics.isEmojiOnly(text)
            layout.isEmojiOnly = emojiOnly
            let textColor = own ? fonts.ownText : fonts.theirText
            let attributed = NSMutableAttributedString(string: text, attributes: [
                .font: emojiOnly ? fonts.emoji : (isWaiting ? fonts.body.italic : fonts.body),
                .foregroundColor: isWaiting ? fonts.quietText : textColor,
            ])
            if !isWaiting, !emojiOnly {
                layout.links = links(in: text)
                for link in layout.links {
                    attributed.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: link.range)
                }
            }
            if !text.isEmpty { layout.attributedText = attributed }
            let maxText = maxBubble - insets.left - insets.right
            // A reply that is only a card: the bubble holds the quote alone.
            var textSize = text.isEmpty ? .zero : size(of: attributed, width: maxText)
            if emojiOnly {
                layout.text = place(textSize, at: y)
                y += textSize.height
            } else {
                var contentWidth = textSize.width
                var top = insets.top
                if let quote = message.quote {
                    // The quote: a rule, the author, one or two lines of what was said.
                    let quoteText = quote.text ?? MessagesWording.originalGone
                    let quoteInner = maxText - 10
                    let authorWidth = ceil((quote.author as NSString).size(withAttributes: [.font: fonts.quoteAuthor]).width)
                    let authorHeight = ceil(fonts.quoteAuthor.lineHeight)
                    let bodyHeight = min(ceil(fonts.quote.lineHeight * 2), height(of: quoteText, font: fonts.quote, width: quoteInner))
                    let bodyWidth = min(quoteInner, ceil((quoteText as NSString).boundingRect(
                        with: CGSize(width: quoteInner, height: bodyHeight + 1), options: [.usesLineFragmentOrigin, .usesFontLeading],
                        attributes: [.font: fonts.quote], context: nil
                    ).width))
                    let quoteWidth = min(maxText, max(authorWidth, bodyWidth) + 10)
                    contentWidth = max(contentWidth, quoteWidth)
                    layout.quoteAuthor = CGRect(x: 10, y: 0, width: quoteWidth - 10, height: authorHeight)
                    layout.quoteText = CGRect(x: 10, y: authorHeight + 1, width: quoteWidth - 10, height: bodyHeight)
                    layout.quote = CGRect(x: insets.left, y: top, width: quoteWidth, height: authorHeight + 1 + bodyHeight)
                    top += authorHeight + 1 + bodyHeight + (text.isEmpty ? 0 : 6)
                }
                // A bubble is never narrower than it is tall at one line: a pill, not a dot.
                let minWidth = ceil(fonts.body.lineHeight) + insets.top + insets.bottom - insets.left - insets.right
                contentWidth = max(contentWidth, minWidth)
                textSize.width = min(textSize.width, contentWidth)
                let bubbleSize = CGSize(width: contentWidth + insets.left + insets.right, height: top + textSize.height + insets.bottom)
                let frame = place(bubbleSize, at: y)
                layout.bubble = frame
                if !text.isEmpty {
                    layout.text = CGRect(x: frame.minX + insets.left, y: frame.minY + top, width: contentWidth, height: textSize.height)
                }
                if var quote = layout.quote {
                    quote.origin.x += frame.minX
                    quote.origin.y += frame.minY
                    layout.quote = quote
                }
                y += bubbleSize.height
            }
        }

        if !message.reactions.isEmpty, let focus = layout.bubble ?? layout.text ?? layout.card {
            let text = message.reactions.map { $0.count > 1 ? "\($0.emoji) \($0.count)" : $0.emoji }.joined(separator: "  ")
            let size = (text as NSString).size(withAttributes: [.font: fonts.reaction])
            let pill = CGSize(width: ceil(size.width) + 16, height: ceil(size.height) + 8)
            // On the bubble's lower edge, toward the middle of the conversation.
            let x = own ? max(margin, focus.minX - 6) : min(width - margin - pill.width, focus.maxX - pill.width + 6)
            layout.reactions = CGRect(x: x, y: y - 8, width: pill.width, height: pill.height)
            layout.reactionText = text
            y = y - 8 + pill.height
        }

        var footerParts: [String] = []
        if message.isEdited { footerParts.append(MessagesWording.edited) }
        switch bubble.status {
        case .failed:
            footerParts.append(MessagesWording.notSent)
            footerParts.append(MessagesWording.retry)
            layout.footerRetries = true
        case .failedAgain:
            footerParts.append(MessagesWording.couldNotSend)
            footerParts.append(MessagesWording.tryAgain)
            layout.footerRetries = true
        case .retrying:
            footerParts.append(MessagesWording.sendingAgain)
            layout.footerBusy = true
        case .delivery(let delivery):
            // A message on its way says nothing: the bubble is there. It says so only when it waits.
            if delivery == .sending { break }
            footerParts.append(MessagesWording.delivery(delivery))
        case .notDelivered(let names):
            footerParts.append(MessagesWording.notDelivered(to: names))
            // The way to the row whose Accept lets it through, wherever it is (review N6).
            footerParts.append(MessagesWording.review)
            layout.footerWarns = true
        case nil:
            break
        }
        if !footerParts.isEmpty {
            let text = footerParts.joined(separator: " · ")
            let size = (text as NSString).size(withAttributes: [.font: fonts.footerStrong])
            let room = width - leading - margin
            // Too long for one line (large text): it wraps. An action is never cut.
            let footerHeight = size.width + 12 > room ? height(of: text, font: fonts.footerStrong, width: room) : ceil(size.height)
            let footerSize = CGSize(width: min(ceil(size.width) + 12, room), height: footerHeight)
            var frame = place(footerSize, at: y + 3)
            if !own { frame.origin.x += insets.left }
            layout.footer = frame
            layout.footerText = text
            y = frame.maxY
        }
        if bubble.showsAvatar, let focus = layout.focus ?? layout.text {
            let bottom = (layout.bubble ?? layout.text ?? focus).maxY
            layout.avatar = CGRect(
                x: margin, y: bottom - ChatMetrics.smallAvatar, width: ChatMetrics.smallAvatar, height: ChatMetrics.smallAvatar
            )
        }
        layout.time = MessagesDates.time(message.date)
        layout.height = y
    }
}

nonisolated extension UIFont {
    var italic: UIFont {
        fontDescriptor.withSymbolicTraits(.traitItalic).map { UIFont(descriptor: $0, size: 0) } ?? self
    }
}
#endif
