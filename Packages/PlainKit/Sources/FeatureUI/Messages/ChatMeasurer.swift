#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import UIKit

/// The fonts of a conversation at one text size. Made once per measure, off the main thread.
nonisolated struct ChatFonts: @unchecked Sendable {
    let category: UIContentSizeCategory
    let body: UIFont
    let emoji: UIFont
    let name: UIFont
    let footer: UIFont
    let footerStrong: UIFont
    /// The small mark after "Sent".
    let receivedMark: UIImage
    let separator: UIFont
    let quote: UIFont
    let quoteAuthor: UIFont
    let cardAuthor: UIFont
    let cardCaption: UIFont
    let cardMeta: UIFont
    let reaction: UIFont
    let mention: UIFont
    let italicBody: UIFont
    let countdown: UIFont
    /// An answer button's emoji and word (subheadline semibold), and the one-time line over them.
    let answer: UIFont
    let answerIntro: UIFont
    /// A package strip's carrier (footnote semibold) and code (footnote, monospaced).
    let packageCarrier: UIFont
    let packageCode: UIFont
    /// The text's colors, taken on the main actor (the palette is its own), used off it.
    let ownText: UIColor
    let theirText: UIColor
    let quietText: UIColor
    let mentionText: UIColor
    /// Attributes and line metrics made once, not per row.
    let ownBodyAttrs: [NSAttributedString.Key: Any]
    let theirBodyAttrs: [NSAttributedString.Key: Any]
    let waitingBodyAttrs: [NSAttributedString.Key: Any]
    let ownEmojiAttrs: [NSAttributedString.Key: Any]
    let theirEmojiAttrs: [NSAttributedString.Key: Any]
    let footerAttrs: [NSAttributedString.Key: Any]
    let footerStrongAttrs: [NSAttributedString.Key: Any]
    let separatorAttrs: [NSAttributedString.Key: Any]
    let quoteAuthorAttrs: [NSAttributedString.Key: Any]
    let quoteAttrs: [NSAttributedString.Key: Any]
    let cardAuthorAttrs: [NSAttributedString.Key: Any]
    let cardCaptionAttrs: [NSAttributedString.Key: Any]
    let cardMetaAttrs: [NSAttributedString.Key: Any]
    let reactionAttrs: [NSAttributedString.Key: Any]
    let countdownAttrs: [NSAttributedString.Key: Any]
    let answerAttrs: [NSAttributedString.Key: Any]
    let answerIntroAttrs: [NSAttributedString.Key: Any]
    let bodyMinWidth: CGFloat
    let cardCaptionTwoLineHeight: CGFloat
    let fileDetailTwoLineHeight: CGFloat
    let countdownRing: CGFloat
    let countdownShortWidth: CGFloat
    let countdownLongWidth: CGFloat

    @MainActor
    init(category: UIContentSizeCategory) {
        ownText = MessagesDesign.ownText
        theirText = MessagesDesign.theirText
        quietText = Palette.inkSecondary
        let accent = Palette.accentOnPaper
        mentionText = accent
        self.category = category
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        body = ChatMetrics.font(.body, traits: traits)
        emoji = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 44), maximumPointSize: 72, compatibleWith: traits)
        name = ChatMetrics.font(.caption1, weight: .medium, traits: traits)
        footer = ChatMetrics.font(.caption1, traits: traits)
        footerStrong = ChatMetrics.font(.caption1, weight: .semibold, traits: traits)
        receivedMark = UIImage(glyph: .received)?.withConfiguration(UIImage.SymbolConfiguration(font: footer, scale: .small)) ?? UIImage()
        separator = ChatMetrics.font(.caption1, weight: .medium, traits: traits)
        quote = ChatMetrics.font(.footnote, traits: traits)
        quoteAuthor = ChatMetrics.font(.footnote, weight: .semibold, traits: traits)
        cardAuthor = ChatMetrics.font(.subheadline, weight: .semibold, traits: traits)
        cardCaption = ChatMetrics.font(.subheadline, traits: traits)
        cardMeta = ChatMetrics.font(.footnote, traits: traits)
        reaction = ChatMetrics.font(.footnote, weight: .medium, traits: traits)
        mention = ChatMetrics.font(.body, weight: .semibold, traits: traits)
        italicBody = body.italic
        countdown = UIFont.monospacedDigitSystemFont(ofSize: footerStrong.pointSize * 1.15, weight: .semibold)
        answer = ChatMetrics.font(.subheadline, weight: .semibold, traits: traits)
        answerIntro = ChatMetrics.font(.footnote, traits: traits)
        packageCarrier = ChatMetrics.font(.footnote, weight: .semibold, traits: traits)
        packageCode = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize, weight: .regular),
            compatibleWith: traits
        )
        ownBodyAttrs = [.font: body, .foregroundColor: ownText]
        theirBodyAttrs = [.font: body, .foregroundColor: theirText]
        waitingBodyAttrs = [.font: italicBody, .foregroundColor: quietText]
        ownEmojiAttrs = [.font: emoji, .foregroundColor: ownText]
        theirEmojiAttrs = [.font: emoji, .foregroundColor: theirText]
        footerAttrs = [.font: footer]
        footerStrongAttrs = [.font: footerStrong]
        separatorAttrs = [.font: separator]
        quoteAuthorAttrs = [.font: quoteAuthor]
        quoteAttrs = [.font: quote]
        cardAuthorAttrs = [.font: cardAuthor]
        cardCaptionAttrs = [.font: cardCaption]
        cardMetaAttrs = [.font: cardMeta]
        reactionAttrs = [.font: reaction]
        countdownAttrs = [.font: countdown]
        answerAttrs = [.font: answer]
        answerIntroAttrs = [.font: answerIntro]
        let insets = ChatMetrics.bubbleInsets
        bodyMinWidth = ceil(body.lineHeight) + insets.top + insets.bottom - insets.left - insets.right
        cardCaptionTwoLineHeight = ChatMeasurer.height(of: "A\nA", attributes: cardCaptionAttrs, width: .greatestFiniteMagnitude)
        fileDetailTwoLineHeight = max(
            ceil(cardMeta.lineHeight * 2),
            ChatMeasurer.height(of: "X\nX", attributes: cardMetaAttrs, width: .greatestFiniteMagnitude) + 1
        )
        countdownRing = ceil(countdown.lineHeight * 0.85)
        let nowWidth = ceil((CountdownWording.now as NSString).size(withAttributes: countdownAttrs).width)
        countdownShortWidth = max(ceil(("00:00" as NSString).size(withAttributes: countdownAttrs).width), nowWidth)
        countdownLongWidth = max(ceil(("0:00:00" as NSString).size(withAttributes: countdownAttrs).width), nowWidth)
    }
}

/// Where a card's parts sit, in the card's own coordinates. The picture's place comes from the card's
/// data, so the card is the same before and after it lands.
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

    static let captionLines = 2

    static func authorText(_ card: PostCard) -> String {
        card.authorName ?? card.handle.map { "@\($0)" } ?? cardKind(card)
    }

    /// "Instagram reel", "Reddit", or the address's host: never a bare "Link" while there is a host.
    static func cardKind(_ card: PostCard) -> String {
        card.platform == nil && card.site == nil && card.hostName == nil ? MessagesWording.webPost : card.fallbackTitle
    }

    /// A post's words are its caption; a page's or a song's are its title, with the description only when
    /// there is no title.
    static func captionText(_ card: PostCard) -> String? {
        let text = switch card.site?.key {
        case .instagram, .tiktok, .x, .threads, .facebook: card.caption ?? card.title
        default: card.title ?? card.caption
        }
        // Words that only repeat the first line add height and nothing else ("Ars Technica").
        guard let text, text.caseInsensitiveCompare(authorText(card)) != .orderedSame else { return nil }
        return text
    }

    /// The site's name at the header's end, when the first line does not already say it.
    static func siteText(_ card: PostCard) -> String {
        guard let name = card.site?.name, name != authorText(card) else { return "" }
        return name
    }

    static func addressText(_ url: URL) -> String {
        var host = url.host() ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let path = url.path()
        return path == "/" ? host : host + path
    }

    init() {}

    init(card: PostCard, width: CGFloat, fonts: ChatFonts) {
        var width = width
        // A tall picture narrows its card (never under 200 pt) so the picture keeps its shape.
        if let aspect = card.imageAspect, !card.isProfile, !card.isFallback || card.imageData != nil {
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
        let platformName = Self.siteText(card)
        // The platform's name yields to the author's at large sizes, as the mark still says it, and on a
        // fallback card whose first line already names it.
        let namesItself = card.isFallback && Self.authorText(card) == Self.cardKind(card)
        let platformWidth = platformName.isEmpty || namesItself || fonts.category.isAccessibilityCategory
            ? 0 : ceil((platformName as NSString).size(withAttributes: fonts.cardMetaAttrs).width)
        platform = CGRect(x: width - Self.padding - platformWidth, y: y, width: platformWidth, height: headerHeight)
        let authorX = mark.maxX + 6
        author = CGRect(x: authorX, y: y, width: max(0, platform.minX - (platformWidth > 0 ? Self.gap : 0) - authorX), height: headerHeight)
        y += headerHeight
        let hasPicture = card.imageAspect != nil && (!card.isFallback || card.imageData != nil)
        if hasPicture, card.isProfile {
            // A profile's picture: a small square, its words beside it.
            y += Self.gap
            let side = CGFloat(FixedChoices.messagesCardProfilePictureSide)
            image = CGRect(x: Self.padding, y: y, width: side, height: side)
            if let text = Self.captionText(card) {
                let textWidth = inner - side - Self.gap
                let limit = textWidth >= fonts.cardCaption.pointSize * 2
                    ? fonts.cardCaptionTwoLineHeight
                    : ChatMeasurer.height(of: "A\nA", attributes: fonts.cardCaptionAttrs, width: textWidth)
                let height = min(side, limit, ChatMeasurer.height(of: text, attributes: fonts.cardCaptionAttrs, width: textWidth))
                caption = CGRect(x: Self.padding + side + Self.gap, y: y + ((side - height) / 2).rounded(), width: textWidth, height: height)
            }
            y += side
        } else if let aspect = card.imageAspect, hasPicture {
            let clamped = min(max(aspect, Self.aspects.lowerBound), Self.aspects.upperBound)
            y += Self.gap
            let height = (inner / clamped).rounded()
            image = CGRect(x: Self.padding, y: y, width: inner, height: height)
            y += height
        }
        if caption == nil, let text = Self.captionText(card) {
            y += Self.gap
            // Two lines as the text system lays them out: the font's leading counts, or only one line fits.
            let limit = inner >= fonts.cardCaption.pointSize * 2
                ? fonts.cardCaptionTwoLineHeight
                : ChatMeasurer.height(of: "A\nA", attributes: fonts.cardCaptionAttrs, width: inner)
            let height = min(limit, ChatMeasurer.height(of: text, attributes: fonts.cardCaptionAttrs, width: inner))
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

/// Where a message's photos, videos or file sit, in the block's own coordinates. Measured from the
/// message, so the block is the same before and after the pictures land.
nonisolated struct ChatMediaLayout: Hashable, Sendable {
    enum Style: Hashable, Sendable {
        case single
        /// Two or more, as a pile of cards (Messages since iOS 17): one card shows, the rest peek.
        case stack
        /// The pile opened: every item as a tile.
        case grid
        case file
    }

    var style: Style
    var size: CGSize = .zero
    /// `single`: the picture. `stack`: the top card's place (every card shares it). `grid`: one
    /// tile per item, in order.
    var tiles: [CGRect] = []
    /// The grid's Stack control (top trailing), and a file's parts.
    var collapse: CGRect?
    var fileIcon: CGRect = .zero
    var fileName: CGRect = .zero
    var fileDetail: CGRect = .zero
    var nameText: String = ""
    var detailText: String = ""

    static let filePadding: CGFloat = ChatMetrics.m

    init(message: ChatMessage, maxWidth: CGFloat, expanded: Bool, fonts: ChatFonts) {
        if let file = message.file {
            style = .file
            let width = min(maxWidth, CGFloat(FixedChoices.messagesFileMaxWidth))
            let pad = Self.filePadding
            let icon = CGFloat(FixedChoices.messagesFileIcon)
            let textWidth = width - pad * 3 - icon
            nameText = file.name
            detailText = MessagesWording.fileDetail(name: file.name, mimeType: file.mimeType, bytes: file.byteSize)
            let nameHeight = min(ceil(fonts.cardAuthor.lineHeight * 2), ChatMeasurer.height(of: file.name, attributes: fonts.cardAuthorAttrs, width: textWidth))
            // The line as it shows: at the largest text sizes it can need two lines, so the size and its unit
            // never truncate.
            let shownDetail = file.state == .unavailable ? MessagesWording.noLongerAvailable
                : file.state == .remote ? "↓ " + detailText : detailText
            let detailWidth = ceil((shownDetail as NSString).size(withAttributes: fonts.cardMetaAttrs).width)
            let detailLines: CGFloat = detailWidth > textWidth - 2 ? 2 : 1
            // Two lines with their leading: a label shows only the lines its frame holds whole.
            let detailHeight = detailLines == 2
                ? (textWidth >= fonts.cardMeta.pointSize * 2
                    ? fonts.fileDetailTwoLineHeight
                    : max(ceil(fonts.cardMeta.lineHeight * 2), ChatMeasurer.height(of: "X\nX", attributes: fonts.cardMetaAttrs, width: textWidth) + 1))
                : ceil(fonts.cardMeta.lineHeight)
            let inner = max(icon, nameHeight + 2 + detailHeight)
            fileIcon = CGRect(x: pad, y: pad + (inner - icon) / 2, width: icon, height: icon)
            let textTop = pad + (inner - nameHeight - 2 - detailHeight) / 2
            fileName = CGRect(x: pad * 2 + icon, y: textTop, width: textWidth, height: nameHeight)
            fileDetail = CGRect(x: pad * 2 + icon, y: textTop + nameHeight + 2, width: textWidth, height: detailHeight)
            size = CGSize(width: width, height: inner + pad * 2)
            return
        }
        let items = message.media
        if items.count <= 1 {
            style = .single
            let aspects = FixedChoices.messagesMediaAspects
            let aspect = min(max(items.first?.aspect ?? 1, aspects.lowerBound), aspects.upperBound)
            var width = min(maxWidth, CGFloat(FixedChoices.messagesMediaMaxWidth))
            var height = (width / aspect).rounded()
            let maxHeight = CGFloat(FixedChoices.messagesMediaMaxHeight)
            if height > maxHeight {
                height = maxHeight
                width = max(min(width, CGFloat(FixedChoices.messagesMediaMinWidth)), (maxHeight * aspect).rounded())
            }
            size = CGSize(width: width, height: height)
            tiles = [CGRect(origin: .zero, size: size)]
        } else if !expanded {
            style = .stack
            let width = min(maxWidth, CGFloat(FixedChoices.messagesStackWidth))
            let height = (CGFloat(FixedChoices.messagesStackHeight) * width / CGFloat(FixedChoices.messagesStackWidth)).rounded()
            size = CGSize(width: width, height: height)
            // Room for the cards behind to turn and peek out on both sides.
            let card = CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: 12, dy: 10)
            tiles = Array(repeating: card, count: items.count)
        } else {
            style = .grid
            let width = min(maxWidth, CGFloat(FixedChoices.messagesMediaMaxWidth))
            let gap = CGFloat(FixedChoices.messagesGridGap)
            let columns = FixedChoices.messagesGridColumns
            let side = floor((width - gap * CGFloat(columns - 1)) / CGFloat(columns))
            var y: CGFloat = 0
            var index = 0
            // An odd count: the first spans the row, as a cover.
            if items.count % columns != 0 {
                tiles.append(CGRect(x: 0, y: 0, width: width, height: side))
                y = side + gap
                index = 1
            }
            while index < items.count {
                for column in 0..<columns where index < items.count {
                    let x = column == columns - 1 ? width - side : (side + gap) * CGFloat(column)
                    tiles.append(CGRect(x: x, y: y, width: side, height: side))
                    index += 1
                }
                y += side + gap
            }
            size = CGSize(width: width, height: y - gap)
            collapse = CGRect(x: width - 36, y: 6, width: 30, height: 30)
        }
    }
}

/// A row measured: its height and where each part sits, in row coordinates, left to right (the cell
/// mirrors them for right-to-left).
nonisolated struct ChatRowLayout: @unchecked Sendable {
    var row: ChatTimeline.Row
    /// The column's width every frame below was measured for.
    var width: CGFloat = 0
    var height: CGFloat = 0
    var line: CGRect = .zero
    var name: CGRect?
    var avatar: CGRect?
    var card: CGRect?
    var cardLayout: ChatCardLayout?
    /// Photos, videos or a file (`ChatMediaLayout`).
    var media: CGRect?
    var mediaLayout: ChatMediaLayout?
    /// Earlier versions of an edited message, shown above it after a tap on "Edited", oldest first.
    var edits: [(bubble: CGRect, text: CGRect, string: NSAttributedString)] = []
    var bubble: CGRect?
    var quote: CGRect?
    var quoteAuthor: CGRect = .zero
    var quoteText: CGRect = .zero
    var text: CGRect?
    var attributedText: NSAttributedString?
    var links: [(range: NSRange, url: URL)] = []
    /// The mentions in `attributedText` (its own units): a tap on one opens that person.
    var mentions: [(range: NSRange, mention: ChatMention)] = []
    /// Package tracking codes in the message: the first `packageChipsPerMessage` are chips where they are
    /// written, the rest underlined like links.
    var packageCodes: [PackageCode] = []
    /// The strips drawn: the chips in the text, or the one strip that is the whole message.
    var packageStrips: [(code: PackageCode, frame: CGRect)] = []
    /// The message is only a tracking code: its bubble is the strip.
    var packageOnly = false
    /// The message is only Plain Team's AI card (or its folded line), with no bubble around it.
    var teamCardOnly = false
    /// A code here waits on Apple's word (`PackageAgreements`): the row is measured again once it is
    /// known.
    var packageAgreementPending = false
    var isEmojiOnly = false
    var reactions: CGRect?
    var reactionText: String?
    var footer: CGRect?
    var footerText: String?
    var footerRetries = false
    var footerEdits = false
    /// The footer shows a send on its way after Retry: a spinner beside "Sending…".
    var footerBusy = false
    var footerWarns = false
    /// The message waits for the other person to accept: the clock leads the footer, alone on all but the
    /// last such message.
    var footerWaits = false
    /// The mark's place after "Sent", at the row's edge, kept from the first "Sent" so the word never moves for it.
    var footerMark: CGRect?
    /// The mark shows: the message is on the other person's phone.
    var footerReceived = false
    /// The sending bar: the picture's width, in the middle of the row `footer` keeps for it.
    var footerBar: CGRect?
    /// The footer is the sending bar's row, with the bar or kept empty after it.
    var footerIsSendRow = false
    /// What the footer says to VoiceOver when it differs from what it draws (a clock alone, a bar, a mark).
    var footerSpoken: String?

    /// The room the footer's clock takes before its words.
    static func footerGlyphSide(_ fonts: ChatFonts) -> CGFloat { ceil(fonts.footer.lineHeight) }
    static let footerGlyphGap = CGFloat(FixedChoices.messagesFooterGlyphGap)
    var time: String?
    /// A key change row's parts (`ChatKeyChangeCell`).
    var keyChange: ChatKeyChangeLayout?
    /// A covered message's cover: one size for every covered message (`HiddenMessages`).
    var cover: CGRect?
    /// A group's faces under the message: the strip, each face in it, and "+N" past the pile.
    var seen: CGRect?
    var seenFaces: [CGRect] = []
    /// Everybody who read it, also those who answered a countdown.
    var seenPeople: [ChatPerson] = []
    var seenMore: CGRect?
    var seenMoreText: String?
    /// Plain Team's cards inside the bubble, under its text.
    var teamCard: CGRect?
    var byline: CGRect?
    var bylineText: String?
    /// A countdown: the line inside the bubble (the ring and the time, or the settled record), and under
    /// the bubble the three capsules for a recipient who has not answered while it runs.
    var countdownLine: CGRect?
    var countdownRing: CGRect?
    var countdownTime: CGRect?
    /// The settled record ("Ended 9:20 PM · Ana in") in place of the ring and time.
    var countdownRecord: String?
    var answers: CGRect?
    var answerCapsules: [(answer: CountdownAnswer, frame: CGRect)] = []
    /// The one-time line over the capsules, on the first countdown this account can answer.
    var answerIntro: CGRect?
    var answerIntroText: String?
    /// The buttons stand in a column (too wide for a row).
    var answerColumn = false
    /// The countdown's phase when the row was measured: shown again in a later one, it is measured again.
    var countdownPhase: ChatMeasureCache.CountdownPhase = .none

    var id: ChatTimeline.RowID { row.id }

    /// The part a tap, a menu or the zoom is about: the card or the photos when there are, else the bubble.
    var focus: CGRect? { card ?? media ?? bubble ?? cover }

    /// Everything the message itself draws: what a cover closes over and opens from.
    var contentFrame: CGRect? {
        // An emoji-only message has no bubble: without its text here, Hide leaves it readable until the next
        // measure.
        let parts = [media, card, bubble, cover, isEmojiOnly ? text : nil].compactMap { $0 } + edits.map(\.bubble)
        guard let first = parts.first else { return nil }
        return parts.dropFirst().reduce(first) { $0.union($1) }
    }

    var shownMessage: ChatMessage? {
        guard case .bubble(_, let bubble) = row else { return nil }
        return bubble.message
    }

    var hasNoStatus: Bool {
        guard case .bubble(_, let bubble) = row else { return false }
        return bubble.status == nil
    }

    /// Covered before its covered layout is measured (a long chat measures off the main thread): the same
    /// place and size, and nothing of the message left to draw, decode, speak or act on.
    func coveredInPlace() -> ChatRowLayout {
        guard case .bubble(let id, var bubble) = row, cover == nil, let content = contentFrame else { return self }
        var covered = self
        bubble.message = HiddenMessages.covered(bubble.message)
        covered.row = .bubble(id, bubble)
        covered.card = nil
        covered.cardLayout = nil
        covered.media = nil
        covered.mediaLayout = nil
        covered.edits = []
        covered.bubble = nil
        covered.quote = nil
        covered.text = nil
        covered.attributedText = nil
        covered.links = []
        covered.mentions = []
        covered.packageCodes = []
        covered.packageStrips = []
        covered.packageOnly = false
        covered.teamCardOnly = false
        covered.packageAgreementPending = false
        covered.isEmojiOnly = false
        covered.reactions = nil
        covered.reactionText = nil
        covered.countdownLine = nil
        covered.countdownRing = nil
        covered.countdownTime = nil
        covered.countdownRecord = nil
        covered.answers = nil
        covered.answerCapsules = []
        covered.answerIntro = nil
        covered.answerIntroText = nil
        covered.footerBar = nil
        covered.footerIsSendRow = false
        if !covered.footerReceived { covered.footerSpoken = nil }
        covered.cover = content
        return covered
    }

    /// A reply whose quoted message was just covered: the quote reads "Hidden message" at once.
    func quoteCoveredInPlace() -> ChatRowLayout {
        guard case .bubble(let id, var bubble) = row, let quote = bubble.message.quote, !HiddenMessages.isCoveredQuote(quote) else { return self }
        var covered = self
        bubble.message.quote = HiddenMessages.coveredQuote(quote)
        covered.row = .bubble(id, bubble)
        return covered
    }

    /// The cover's size: a one-line bubble's height, a fixed multiple wide.
    static func coverSize(_ fonts: ChatFonts) -> CGSize {
        let insets = ChatMetrics.bubbleInsets
        let height = ceil(fonts.body.lineHeight) + insets.top + insets.bottom
        return CGSize(width: ceil(height * CGFloat(FixedChoices.messagesHiddenCoverAspect)), height: height)
    }
}

/// The rows a conversation measured last, so a message coming in measures only that message. A row's
/// layout depends only on its key; the cache is for one column width, text size and kind of
/// conversation, and starts over when one changes. A value: the off-main measure takes a copy and hands
/// the new one back.
nonisolated struct ChatMeasureCache: @unchecked Sendable {
    /// Where a row's countdown stands when it is measured: its layout changes with it while its message
    /// does not. Not the time itself: a tick within one phase measures nothing.
    enum CountdownPhase: UInt8, Hashable {
        case none, running, now, settled

        static func of(_ row: ChatTimeline.Row, at now: Date) -> CountdownPhase {
            guard case .bubble(_, let bubble) = row, let c = bubble.message.countdown else { return .none }
            if c.isRunning(at: now) { return .running }
            return c.isNow(at: now) ? .now : .settled
        }
    }

    struct Key: Hashable {
        let row: ChatTimeline.Row
        let isFirst: Bool
        /// A bubble right above: the space between them is a stack's, not a new speaker's.
        let afterBubble: Bool
        let expanded: Bool
        let editsShown: Bool
        let countdown: CountdownPhase
    }

    struct Entry {
        let isFirst: Bool
        let afterBubble: Bool
        let expanded: Bool
        let editsShown: Bool
        let countdown: CountdownPhase
        let layout: ChatRowLayout

        @inline(__always)
        func matches(row: ChatTimeline.Row, isFirst: Bool, afterBubble: Bool, expanded: Bool, editsShown: Bool, countdown: CountdownPhase) -> Bool {
            self.isFirst == isFirst && self.afterBubble == afterBubble
                && self.expanded == expanded && self.editsShown == editsShown && self.countdown == countdown
                && layout.row == row
        }
    }

    fileprivate(set) var width: CGFloat = 0
    fileprivate(set) var category: UIContentSizeCategory?
    fileprivate(set) var isGroup = false
    /// Keyed by `RowID`, as hashing whole messages is slow; `Entry.matches` still checks full row equality.
    /// `overflow` handles duplicate ids.
    fileprivate(set) var byID: [ChatTimeline.RowID: Entry] = [:]
    fileprivate(set) var overflow: [Key: ChatRowLayout] = [:]

    /// Forgets the layouts measured before Apple's word on a weak package code.
    mutating func dropPackageAgreementPending() {
        byID = byID.filter { !$0.value.layout.packageAgreementPending }
        overflow = overflow.filter { !$0.value.packageAgreementPending }
    }
    fileprivate(set) var misses = 0

    init() {}

    fileprivate init(width: CGFloat, category: UIContentSizeCategory, isGroup: Bool) {
        self.width = width
        self.category = category
        self.isGroup = isGroup
    }

    var count: Int { byID.count + overflow.count }
}

/// Measures rows off the main thread: TextKit's string measuring is safe on any thread, and nothing
/// here touches a view.
nonisolated enum ChatMeasurer {
    static func height(of text: String, font: UIFont, width: CGFloat) -> CGFloat {
        height(of: text, attributes: [.font: font], width: width)
    }

    static func height(of text: String, attributes: [NSAttributedString.Key: Any], width: CGFloat) -> CGFloat {
        ceil((text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes, context: nil
        ).height)
    }

    /// Room for the footer in either of its fonts: the strong one is the wider at most text sizes, the plain one
    /// at the largest, where iOS scales the two apart.
    private static func footerSize(_ text: String, fonts: ChatFonts) -> CGSize {
        let strong = (text as NSString).size(withAttributes: fonts.footerStrongAttrs), plain = (text as NSString).size(withAttributes: fonts.footerAttrs)
        return CGSize(width: max(strong.width, plain.width), height: max(strong.height, plain.height))
    }

    static func size(of text: NSAttributedString, width: CGFloat) -> CGSize {
        let rect = text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        )
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }


    /// The web addresses in `text`: the detector mentions are checked with, so the two never disagree.
    static func links(in text: String) -> [(range: NSRange, url: URL)] {
        MessageMentions.links(in: text).map { ($0.range, $0.url) }
    }

    static func bubbleWidth(in width: CGFloat) -> CGFloat {
        min(floor(width * CGFloat(FixedChoices.messagesBubbleWidthShare)), CGFloat(FixedChoices.messagesBubbleMaxWidth))
    }

    static func cardWidth(in width: CGFloat) -> CGFloat {
        min(bubbleWidth(in: width), CGFloat(FixedChoices.messagesCardMaxWidth))
    }

    /// - Parameters:
    ///   - expanded: messages whose stack shows as a grid.
    ///   - editsShown: messages whose earlier versions show.
    static func measure(
        _ rows: [ChatTimeline.Row], width: CGFloat, isGroup: Bool, fonts: ChatFonts, expanded: Set<UUID> = [], editsShown: Set<UUID> = []
    ) -> [ChatRowLayout] {
        var previousWasBubble = false
        return rows.enumerated().map { index, row in
            defer { previousWasBubble = row.isBubble }
            return measure(
                row, isFirst: index == 0, afterBubble: previousWasBubble, width: width, isGroup: isGroup, fonts: fonts,
                expanded: row.messageID.map(expanded.contains) ?? false, editsShown: row.messageID.map(editsShown.contains) ?? false
            )
        }
    }

    /// The same, measuring only the rows `cache` does not hold. `cache` then holds these rows.
    static func measure(
        _ rows: [ChatTimeline.Row], width: CGFloat, isGroup: Bool, fonts: ChatFonts, expanded: Set<UUID> = [], editsShown: Set<UUID> = [],
        cache: inout ChatMeasureCache, now: Date = Date()
    ) -> [ChatRowLayout] {
        if cache.width != width || cache.category != fonts.category || cache.isGroup != isGroup {
            cache = ChatMeasureCache(width: width, category: fonts.category, isGroup: isGroup)
        }
        let capacity = rows.count + FixedChoices.messagesSendTailLimit * 2
        var kept = [ChatTimeline.RowID: ChatMeasureCache.Entry](minimumCapacity: capacity)
        var keptOverflow = [ChatMeasureCache.Key: ChatRowLayout]()
        var misses = 0
        var previousWasBubble = false
        var layouts = [ChatRowLayout]()
        layouts.reserveCapacity(capacity)
        let hasExpanded = !expanded.isEmpty
        let hasEditsShown = !editsShown.isEmpty
        let hasPrevOverflow = !cache.overflow.isEmpty
        for (index, row) in rows.enumerated() {
            let isFirst = index == 0
            let afterBubble = previousWasBubble
            let messageID = (hasExpanded || hasEditsShown) ? row.messageID : nil
            let isExpanded = hasExpanded && (messageID.map(expanded.contains) ?? false)
            let isEditsShown = hasEditsShown && (messageID.map(editsShown.contains) ?? false)
            let id = row.id
            let phase = ChatMeasureCache.CountdownPhase.of(row, at: now)
            let layout: ChatRowLayout
            if let existing = kept[id] {
                if existing.matches(row: row, isFirst: isFirst, afterBubble: afterBubble, expanded: isExpanded, editsShown: isEditsShown, countdown: phase) {
                    layout = existing.layout
                } else {
                    let key = ChatMeasureCache.Key(
                        row: row, isFirst: isFirst, afterBubble: afterBubble, expanded: isExpanded, editsShown: isEditsShown, countdown: phase
                    )
                    if let known = keptOverflow[key] {
                        layout = known
                    } else if let prev = cache.byID[id],
                              prev.matches(row: row, isFirst: isFirst, afterBubble: afterBubble, expanded: isExpanded, editsShown: isEditsShown, countdown: phase) {
                        layout = prev.layout
                        keptOverflow[key] = layout
                    } else if hasPrevOverflow, let known = cache.overflow[key] {
                        layout = known
                        keptOverflow[key] = layout
                    } else {
                        misses += 1
                        layout = measure(
                            row, isFirst: isFirst, afterBubble: afterBubble, width: width, isGroup: isGroup, fonts: fonts,
                            expanded: isExpanded, editsShown: isEditsShown, now: now
                        )
                        keptOverflow[key] = layout
                    }
                }
            } else {
                if let prev = cache.byID[id],
                   prev.matches(row: row, isFirst: isFirst, afterBubble: afterBubble, expanded: isExpanded, editsShown: isEditsShown, countdown: phase) {
                    layout = prev.layout
                } else if hasPrevOverflow,
                          let known = cache.overflow[ChatMeasureCache.Key(
                              row: row, isFirst: isFirst, afterBubble: afterBubble, expanded: isExpanded, editsShown: isEditsShown,
                              countdown: phase
                          )] {
                    layout = known
                } else {
                    misses += 1
                    layout = measure(
                        row, isFirst: isFirst, afterBubble: afterBubble, width: width, isGroup: isGroup, fonts: fonts,
                        expanded: isExpanded, editsShown: isEditsShown, now: now
                    )
                }
                kept[id] = ChatMeasureCache.Entry(
                    isFirst: isFirst, afterBubble: afterBubble, expanded: isExpanded, editsShown: isEditsShown, countdown: phase, layout: layout
                )
            }
            layouts.append(layout)
            previousWasBubble = row.isBubble
        }
        cache.byID = kept
        cache.overflow = keptOverflow
        cache.misses = misses
        return layouts
    }

    /// Measures rows after an already-measured prefix (a send's own tail, on the main thread).
    /// `updateCache`: store them for the whole-window measure that follows; only when no off-main measure
    /// shares `cache`.
    static func measureTail(
        _ rows: ArraySlice<ChatTimeline.Row>, startsAtFirstRow: Bool, afterBubble: Bool, width: CGFloat, isGroup: Bool, fonts: ChatFonts,
        expanded: Set<UUID> = [], editsShown: Set<UUID> = [], cache: inout ChatMeasureCache, updateCache: Bool
    ) -> [ChatRowLayout] {
        let cacheMatches = cache.width == width && cache.category == fonts.category && cache.isGroup == isGroup
        let hasExpanded = !expanded.isEmpty
        let hasEditsShown = !editsShown.isEmpty
        var previousWasBubble = afterBubble
        var isFirst = startsAtFirstRow
        var layouts = [ChatRowLayout]()
        layouts.reserveCapacity(rows.count)
        let now = Date()
        for row in rows {
            let messageID = (hasExpanded || hasEditsShown) ? row.messageID : nil
            let isExpanded = hasExpanded && (messageID.map(expanded.contains) ?? false)
            let isEditsShown = hasEditsShown && (messageID.map(editsShown.contains) ?? false)
            let id = row.id
            let phase = ChatMeasureCache.CountdownPhase.of(row, at: now)
            let layout: ChatRowLayout
            if cacheMatches, let prev = cache.byID[id],
               prev.matches(row: row, isFirst: isFirst, afterBubble: previousWasBubble, expanded: isExpanded, editsShown: isEditsShown, countdown: phase) {
                layout = prev.layout
            } else if cacheMatches, !cache.overflow.isEmpty,
                      let known = cache.overflow[ChatMeasureCache.Key(
                          row: row, isFirst: isFirst, afterBubble: previousWasBubble, expanded: isExpanded, editsShown: isEditsShown,
                          countdown: phase
                      )] {
                layout = known
            } else {
                layout = measure(
                    row, isFirst: isFirst, afterBubble: previousWasBubble, width: width, isGroup: isGroup, fonts: fonts,
                    expanded: isExpanded, editsShown: isEditsShown, now: now
                )
                if cacheMatches, updateCache {
                    if let existing = cache.byID[id] {
                        let displacedKey = ChatMeasureCache.Key(
                            row: existing.layout.row, isFirst: existing.isFirst, afterBubble: existing.afterBubble,
                            expanded: existing.expanded, editsShown: existing.editsShown, countdown: existing.countdown
                        )
                        cache.overflow[displacedKey] = existing.layout
                    }
                    cache.byID[id] = ChatMeasureCache.Entry(
                        isFirst: isFirst, afterBubble: previousWasBubble, expanded: isExpanded, editsShown: isEditsShown, countdown: phase,
                        layout: layout
                    )
                }
            }
            layouts.append(layout)
            isFirst = false
            previousWasBubble = row.isBubble
        }
        return layouts
    }

    /// Depends on nothing but these (`ChatMeasureCache.Key`) and its countdown's phase: the cache relies on
    /// it.
    private static func measure(
        _ row: ChatTimeline.Row, isFirst: Bool, afterBubble: Bool, width: CGFloat, isGroup: Bool, fonts: ChatFonts,
        expanded: Bool, editsShown: Bool, now: Date = Date()
    ) -> ChatRowLayout {
        var layout = ChatRowLayout(row: row, width: width)
        layout.countdownPhase = ChatMeasureCache.CountdownPhase.of(row, at: now)
        switch row {
        case .separator(_, let text), .notice(_, let text):
            let isNotice = if case .notice = row { true } else { false }
            let attrs = isNotice ? fonts.footerAttrs : fonts.separatorAttrs
            let textWidth = width - ChatMetrics.margin * 4
            let height = Self.height(of: text, attributes: attrs, width: textWidth)
            let top: CGFloat = isFirst ? ChatMetrics.m : (isNotice ? ChatMetrics.s : ChatMetrics.l)
            layout.line = CGRect(x: ChatMetrics.margin * 2, y: top, width: textWidth, height: height)
            layout.height = top + height + (isNotice ? ChatMetrics.s : ChatMetrics.xs)
        case .bubble(_, let bubble):
            measure(
                bubble, into: &layout, width: width, isGroup: isGroup, fonts: fonts, afterBubble: afterBubble,
                expanded: expanded, editsShown: editsShown, now: now
            )
        case .keyChange(_, let message):
            let change = ChatKeyChangeLayout(message: message, width: width, isFirst: isFirst, fonts: fonts)
            layout.keyChange = change
            layout.height = change.height
        }
        return layout
    }

    private static func measure(
        _ bubble: ChatTimeline.Bubble, into layout: inout ChatRowLayout, width: CGFloat, isGroup: Bool, fonts: ChatFonts, afterBubble: Bool,
        expanded: Bool = false, editsShown: Bool = false, now: Date = Date()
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
        if message.isCovered {
            let size = ChatRowLayout.coverSize(fonts)
            layout.cover = place(CGSize(width: min(size.width, maxBubble), height: size.height), at: y)
            y += size.height
        }
        if editsShown, !message.isCovered, message.isEdited, !message.editHistory.isEmpty {
            let maxText = maxBubble - insets.left - insets.right
            let editAttrs = own ? fonts.ownBodyAttrs : fonts.theirBodyAttrs
            for version in message.editHistory {
                let string = NSAttributedString(string: version, attributes: editAttrs)
                let textSize = size(of: string, width: maxText)
                let bubbleSize = CGSize(width: textSize.width + insets.left + insets.right, height: textSize.height + insets.top + insets.bottom)
                let frame = place(bubbleSize, at: y)
                layout.edits.append((
                    frame, CGRect(x: frame.minX + insets.left, y: frame.minY + insets.top, width: textSize.width, height: textSize.height), string
                ))
                y += bubbleSize.height + ChatMetrics.xs
            }
        }
        if !message.media.isEmpty || message.file != nil {
            let mediaLayout = ChatMediaLayout(message: message, maxWidth: maxBubble, expanded: expanded, fonts: fonts)
            layout.mediaLayout = mediaLayout
            layout.media = place(mediaLayout.size, at: y)
            y += mediaLayout.size.height
        }
        if let card = message.card {
            let cardLayout = ChatCardLayout(card: card, width: min(cardWidth(in: width), maxBubble), fonts: fonts)
            layout.cardLayout = cardLayout
            layout.card = place(cardLayout.size, at: y)
            y += cardLayout.size.height
        }

        let isWaiting = message.kind == .waiting
        // Mentions drawn as the people's current names, with every span moved into the shown text by one
        // transformation.
        let shown: MentionDisplay? = isWaiting || message.mentions.isEmpty || message.kind != .message ? nil
            : MentionDisplay.make(text: message.text, ranges: message.mentionRanges) { range, _ in
                message.mentions.first { $0.range.location == range.start }?.name
            }
        let text = isWaiting ? MessagesWording.waitingForMessage : shown?.text ?? message.text
        words: if !text.isEmpty || message.quote != nil || message.team?.hasCard == true {
            if layout.card != nil || layout.media != nil { y += 3 }
            let emojiOnly = !isWaiting && message.quote == nil && message.countdown == nil && shown == nil && message.team?.hasCard != true
                && ChatMetrics.isEmojiOnly(text)
            layout.isEmojiOnly = emojiOnly
            let baseAttrs: [NSAttributedString.Key: Any] = if emojiOnly {
                own ? fonts.ownEmojiAttrs : fonts.theirEmojiAttrs
            } else if isWaiting {
                fonts.waitingBodyAttrs
            } else {
                own ? fonts.ownBodyAttrs : fonts.theirBodyAttrs
            }
            let foundLinks: [(range: NSRange, url: URL)]
            let shownMentions: [MentionDisplay.Span]
            var foundCodes: [PackageCode] = []
            if !isWaiting, !emojiOnly {
                // Nothing in an automatic answer is tappable, whatever the server's checks let through; nor in a message
                // whose Plain Team key is not the shipped one. Abe's words keep their links.
                let automatic = message.team?.byline != nil
                foundLinks = automatic ? [] : shown?.links ?? links(in: text)
                shownMentions = shown?.mentions ?? []
                // Not in a message on its way (it is recognized once it has left), nor in an automatic answer.
                if !automatic, message.kind == .message, message.delivery != .sending, message.delivery != .failed {
                    // Not inside a link or a mention's name: those keep their own tap.
                    let taken = foundLinks.map(\.range) + shownMentions.map(\.range)
                    foundCodes = packageCodes(in: text, links: taken, pending: &layout.packageAgreementPending)
                }
            } else {
                foundLinks = []
                shownMentions = []
            }
            // Only a code (whitespace aside): the strip alone is the message.
            if message.quote == nil, message.countdown == nil, message.team == nil, layout.card == nil, layout.media == nil,
               shownMentions.isEmpty, let only = PackageCodes.codeOnly(text, codes: foundCodes) {
                let height = ChatRowLayout.packageStripHeight(fonts)
                let size = CGSize(width: ChatRowLayout.packageStripWidth(only, height: height, fonts: fonts, maxWidth: maxBubble), height: height)
                let frame = place(size, at: y)
                layout.packageCodes = [only]
                layout.packageOnly = true
                layout.bubble = frame
                layout.packageStrips = [(only, frame)]
                y += size.height
                break words
            }
            var chips: [(code: PackageCode, index: Int)] = []
            let attributed: NSAttributedString
            if foundLinks.isEmpty, shownMentions.isEmpty, foundCodes.isEmpty {
                attributed = NSAttributedString(string: text, attributes: baseAttrs)
            } else {
                let mutable = NSMutableAttributedString(string: text, attributes: baseAttrs)
                layout.links = foundLinks
                for link in foundLinks {
                    mutable.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: link.range)
                }
                // A code past the chips is underlined, never colored.
                for code in foundCodes.dropFirst(FixedChoices.packageChipsPerMessage) {
                    mutable.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: code.range)
                }
                for span in shownMentions {
                    guard let mention = message.mentions.first(where: { $0.person.uuidString.lowercased() == span.account.uuidString }) else { continue }
                    // The accent only on someone else's bubble: it fails contrast on the own bubble's ink.
                    mutable.addAttribute(.font, value: fonts.mention, range: span.range)
                    if !own { mutable.addAttribute(.foregroundColor, value: fonts.mentionText, range: span.range) }
                    var tapped = mention
                    tapped.range = span.range
                    layout.mentions.append((span.range, tapped))
                }
                var codes = foundCodes
                chips = Self.packageChips(
                    in: mutable, codes: &codes, links: &layout.links, mentions: &layout.mentions, baseAttrs: baseAttrs, fonts: fonts,
                    maxWidth: maxBubble - insets.left - insets.right
                )
                layout.packageCodes = codes
                attributed = mutable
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
                    let authorWidth = ceil((quote.author as NSString).size(withAttributes: fonts.quoteAuthorAttrs).width)
                    let authorHeight = ceil(fonts.quoteAuthor.lineHeight)
                    let bodyHeight = min(ceil(fonts.quote.lineHeight * 2), height(of: quoteText, attributes: fonts.quoteAttrs, width: quoteInner))
                    let bodyWidth = min(quoteInner, ceil((quoteText as NSString).boundingRect(
                        with: CGSize(width: quoteInner, height: bodyHeight + 1), options: [.usesLineFragmentOrigin, .usesFontLeading],
                        attributes: fonts.quoteAttrs, context: nil
                    ).width))
                    let quoteWidth = min(maxText, max(authorWidth, bodyWidth) + 10)
                    contentWidth = max(contentWidth, quoteWidth)
                    layout.quoteAuthor = CGRect(x: 10, y: 0, width: quoteWidth - 10, height: authorHeight)
                    layout.quoteText = CGRect(x: 10, y: authorHeight + 1, width: quoteWidth - 10, height: bodyHeight)
                    layout.quote = CGRect(x: insets.left, y: top, width: quoteWidth, height: authorHeight + 1 + bodyHeight)
                    top += authorHeight + 1 + bodyHeight + (text.isEmpty ? 0 : 6)
                }
                // A bubble is never narrower than it is tall at one line: a pill, not a dot.
                contentWidth = max(contentWidth, fonts.bodyMinWidth)
                let countdown = message.countdown.map { Self.countdownLine($0, fonts: fonts, maxWidth: maxText, now: now) }
                if let countdown { contentWidth = max(contentWidth, countdown.size.width) }
                textSize.width = min(textSize.width, contentWidth)
                // The bubble takes the full width and grows by the cards; a folded AI card alone is as wide as its line.
                let cardWidth = message.team.flatMap { TeamCardMetrics.foldedAIWidth($0, maxWidth: maxText, fonts: fonts) } ?? maxText
                let teamCards = message.team.map { TeamCardMetrics.height($0, width: cardWidth, fonts: fonts) } ?? 0
                if teamCards > 0 { contentWidth = max(cardWidth, fonts.bodyMinWidth) }
                if teamCards > 0, text.isEmpty, message.quote == nil, countdown == nil, let mark = message.team, mark.aiCard != nil,
                   mark.places.isEmpty, mark.report == nil, mark.device == nil {
                    let frame = place(CGSize(width: cardWidth, height: teamCards), at: y)
                    layout.bubble = frame
                    layout.teamCard = frame
                    layout.teamCardOnly = true
                    y += teamCards
                    break words
                }
                let countdownHeight = countdown.map { $0.size.height + ChatRowLayout.countdownGap } ?? 0
                let bubbleSize = CGSize(
                    width: contentWidth + insets.left + insets.right, height: top + textSize.height + teamCards + countdownHeight + insets.bottom
                )
                let frame = place(bubbleSize, at: y)
                layout.bubble = frame
                if let countdown {
                    let line = CGRect(
                        x: frame.minX + insets.left, y: frame.minY + top + textSize.height + ChatRowLayout.countdownGap, width: countdown.size.width,
                        height: countdown.size.height
                    )
                    layout.countdownLine = line
                    layout.countdownRecord = countdown.record
                    if countdown.record == nil {
                        let side = countdown.ring
                        layout.countdownRing = CGRect(x: line.minX, y: line.midY - side / 2, width: side, height: side)
                        let timeX = line.minX + side + ChatRowLayout.countdownRingGap
                        layout.countdownTime = CGRect(x: timeX, y: line.minY, width: line.maxX - timeX, height: line.height)
                    }
                }
                if !text.isEmpty {
                    let textFrame = CGRect(x: frame.minX + insets.left, y: frame.minY + top, width: contentWidth, height: textSize.height)
                    layout.text = textFrame
                    if !chips.isEmpty {
                        let frames = Self.packageChipFrames(attributed, chips: chips, width: textFrame.width)
                        layout.packageStrips = zip(chips, frames).map { ($0.code, $1.offsetBy(dx: textFrame.minX, dy: textFrame.minY)) }
                    }
                }
                if teamCards > 0 {
                    layout.teamCard = CGRect(x: frame.minX + insets.left, y: frame.minY + top + textSize.height, width: cardWidth, height: teamCards)
                }
                if var quote = layout.quote {
                    quote.origin.x += frame.minX
                    quote.origin.y += frame.minY
                    layout.quote = quote
                }
                y += bubbleSize.height
            }
        }

        // A count of 0: the user's own answer's reaction, kept for the menus only (no chip).
        let chips = message.reactions.filter { $0.count > 0 }
        if !chips.isEmpty, let focus = layout.bubble ?? layout.text ?? layout.media ?? layout.card {
            let text = chips.map { $0.count > 1 ? "\($0.emoji) \($0.count)" : $0.emoji }.joined(separator: "  ")
            let size = (text as NSString).size(withAttributes: fonts.reactionAttrs)
            // Never wider than the column: the chips wrap and the pill grows taller. Someone else's in a group
            // starts past the sender's face.
            let widest = max(0, width - margin - (own ? margin : leading) - 16)
            let pill = ceil(size.width) <= widest
                ? CGSize(width: ceil(size.width) + 16, height: ceil(size.height) + 8)
                : CGSize(width: widest + 16, height: height(of: text, attributes: fonts.reactionAttrs, width: widest) + 8)
            // Toward the middle of the conversation; wider than the bubble, it grows inwards, never past the
            // bubble's outer edge.
            var x = own ? max(margin, focus.minX - 6) : min(width - margin - pill.width, focus.maxX - pill.width + 6)
            if own { x = max(margin, min(x, focus.maxX - pill.width)) } else { x = max(leading, min(width - margin - pill.width, max(x, focus.minX))) }
            // A countdown's line at the bubble's foot stays free: the chip starts at least 4 pt under its glyphs.
            var top = y - 8
            if let line = layout.countdownLine { top = max(top, line.maxY + 4) }
            layout.reactions = CGRect(x: x, y: top, width: pill.width, height: pill.height)
            layout.reactionText = text
            y = top + pill.height
        }

        if let c = message.countdown, !message.isCovered, let focus = layout.bubble {
            y = Self.answersRow(
                c, into: &layout, below: focus, y: y, own: own, isGroup: isGroup, fonts: fonts, width: width, margin: margin, sender: message.sender.name, now: now
            )
        }

        var footerParts: [String] = [], keepsMark = false
        if message.isEdited {
            // Tappable, in the accent, when there is something earlier to show.
            footerParts.append(editsShown ? MessagesWording.hideEdits : MessagesWording.edited)
            layout.footerEdits = !message.editHistory.isEmpty
        }
        switch bubble.status {
        case .failed:
            footerParts.append(MessagesWording.notSent)
            footerParts.append(MessagesWording.retry)
            layout.footerRetries = true
        case .failedAgain:
            footerParts.append(MessagesWording.couldNotSend)
            footerParts.append(MessagesWording.tryAgain)
            layout.footerRetries = true
        case .refused:
            footerParts.append(MessagesWording.notSent)
            layout.footerWarns = true
        case .retrying:
            footerParts.append(MessagesWording.sendingAgain)
            layout.footerBusy = true
        case .delivery(let delivery):
            if delivery == .sending { break }
            footerParts.append(MessagesWording.delivery(delivery))
            keepsMark = delivery == .sent || delivery == .delivered
            layout.footerReceived = delivery == .delivered
            if layout.footerReceived { layout.footerSpoken = (footerParts.dropLast() + [MessagesWording.delivered]).joined(separator: " · ") }
        case .notDelivered(let names):
            footerParts.append(MessagesWording.notDelivered(to: names))
            // The way to the row whose Accept lets it through.
            footerParts.append(MessagesWording.review)
            layout.footerWarns = true
        case .waitingForAccept(let name, let showsLine):
            let line = MessagesWording.sendsWhenAccepted(by: name)
            layout.footerWaits = true
            if showsLine { footerParts.append(line) } else { layout.footerSpoken = (footerParts + [line]).joined(separator: " · ") }
        case .waitingTurn:
            footerParts.append(MessagesWording.waitingToSend)
        case .keptRow where !footerParts.isEmpty, .receiving(loads: false) where !footerParts.isEmpty:
            break
        case .uploading, .keptRow, .receiving:
            let uploads = bubble.status == .uploading
            if uploads { layout.footerSpoken = (footerParts + [MessagesWording.sending]).joined(separator: " · ") }
            // The row "Sent" takes over, as tall: nothing moves when it does. An edited caption's word comes
            // back with it.
            footerParts = []
            layout.footerEdits = false
            layout.footerIsSendRow = true
            let row = ceil(footerSize(MessagesWording.sent, fonts: fonts).height)
            let wide = (layout.media ?? layout.bubble)?.width ?? 0
            let height = CGFloat(FixedChoices.messagesSendingBarHeight)
            let frame = place(CGSize(width: wide, height: row), at: y + 3)
            layout.footer = frame
            if uploads || bubble.status == .receiving(loads: true) { layout.footerBar = CGRect(x: frame.minX, y: frame.minY + ((row - height) / 2).rounded(), width: wide, height: height) }
            y = frame.maxY
        case nil:
            break
        }
        if !footerParts.isEmpty || layout.footerWaits {
            let text = footerParts.joined(separator: " · ")
            let size = text.isEmpty ? CGSize(width: 0, height: fonts.footerStrong.lineHeight) : footerSize(text, fonts: fonts)
            let glyph = layout.footerWaits ? ChatRowLayout.footerGlyphSide(fonts) + (text.isEmpty ? 0 : ChatRowLayout.footerGlyphGap) : 0
            let mark = keepsMark ? fonts.receivedMark.size : .zero, markRoom = keepsMark ? ceil(mark.width) + ChatRowLayout.footerGlyphGap : 0
            let room = width - leading - margin - glyph - markRoom
            // Too long for one line (large text): it wraps. An action is never cut.
            let footerHeight = size.width + 12 > room
                ? max(height(of: text, attributes: fonts.footerStrongAttrs, width: room), height(of: text, attributes: fonts.footerAttrs, width: room)) : ceil(size.height)
            let footerSize = CGSize(width: min(ceil(size.width) + 12, room) + glyph, height: footerHeight)
            var frame = place(footerSize, at: y + 3)
            if !own { frame.origin.x += insets.left }
            if keepsMark {
                // Beside the end of the last line, which is flush with the words' edge, on its baseline.
                frame.origin.x -= markRoom
                let line = fonts.footer.lineHeight
                let drawn = (height(of: text, attributes: fonts.footerAttrs, width: frame.width) / line).rounded(.down) * line
                let baseline = frame.midY + drawn / 2 + fonts.footer.descender
                layout.footerMark = CGRect(
                    origin: CGPoint(x: frame.maxX + ChatRowLayout.footerGlyphGap, y: baseline - mark.height + (fonts.receivedMark.baselineOffsetFromBottom ?? 0)),
                    size: mark
                )
            }
            layout.footer = frame
            layout.footerText = text.isEmpty ? nil : text
            y = frame.maxY
        }
        // In a strip of their own under everything else, at the trailing edge whoever wrote it. Countdown
        // answerers too: an answer is a reaction, never a face.
        let seenPeople = message.seenBy
        if !seenPeople.isEmpty {
            let strip = Self.seenStrip(seenPeople, top: y + 3, fonts: fonts, width: width, margin: margin)
            layout.seen = strip.strip
            layout.seenPeople = strip.people
            layout.seenFaces = strip.faces
            layout.seenMore = strip.more
            layout.seenMoreText = strip.moreText
            y = strip.strip.maxY
        }
        // Who wrote a run in Plain Team's chat, under its last message, where a footer sits.
        if bubble.endsRun, let byline = message.team?.byline {
            let text = switch byline {
            case .ai: TeamWording.ai
            case .automatic: TeamWording.automatic
            case .notVerified: TeamWording.notVerified
            }
            let size = (text as NSString).size(withAttributes: [.font: fonts.footer])
            var frame = place(CGSize(width: ceil(size.width) + 2, height: ceil(fonts.footer.lineHeight)), at: y + 3)
            if !own { frame.origin.x += insets.left }
            layout.byline = frame
            layout.bylineText = text
            y = frame.maxY
        }
        if bubble.showsAvatar, let focus = layout.focus ?? layout.text {
            let bottom = (layout.bubble ?? layout.text ?? layout.media ?? layout.cover ?? focus).maxY
            layout.avatar = CGRect(
                x: margin, y: bottom - ChatMetrics.smallAvatar, width: ChatMetrics.smallAvatar, height: ChatMetrics.smallAvatar
            )
        }
        layout.time = MessagesDates.time(message.date)
        layout.height = y
    }
}

/// A group's seen strip, in row coordinates.
nonisolated struct ChatSeenStrip: Hashable {
    var strip: CGRect
    var faces: [CGRect]
    var people: [ChatPerson]
    var more: CGRect?
    var moreText: String?
}

nonisolated extension ChatMeasurer {
    /// The faces of `people` in a strip at the column's trailing edge from `top`: up to four, then "+N".
    static func seenStrip(_ people: [ChatPerson], top: CGFloat, fonts: ChatFonts, width: CGFloat, margin: CGFloat) -> ChatSeenStrip {
        let side = max(CGFloat(FixedChoices.messagesSeenFaceSide), ceil(fonts.footerStrong.lineHeight))
        let step = side - (side * CGFloat(FixedChoices.messagesSeenFaceOverlap)).rounded()
        let shown = min(people.count, FixedChoices.messagesSeenFaces)
        let extra = people.count - shown
        let moreText = extra > 0 ? MessagesWording.seenMore(extra) : nil
        let moreSize = moreText.map { ($0 as NSString).size(withAttributes: fonts.footerStrongAttrs) } ?? .zero
        let moreGap: CGFloat = moreText == nil ? 0 : 4
        let pile = side + CGFloat(shown - 1) * step
        let stripHeight = max(side, ceil(fonts.footerStrong.lineHeight))
        let stripWidth = pile + moreGap + ceil(moreSize.width)
        let strip = CGRect(x: width - margin - stripWidth, y: top, width: stripWidth, height: stripHeight)
        let faces = (0..<shown).map { index in
            CGRect(x: strip.minX + CGFloat(index) * step, y: strip.minY + (stripHeight - side) / 2, width: side, height: side)
        }
        let more = moreText.map { _ in
            CGRect(
                x: strip.minX + pile + moreGap, y: strip.minY + (stripHeight - ceil(moreSize.height)) / 2, width: ceil(moreSize.width),
                height: ceil(moreSize.height)
            )
        }
        return ChatSeenStrip(strip: strip, faces: faces, people: people, more: more, moreText: moreText)
    }
}

// MARK: Countdowns

nonisolated extension ChatRowLayout {
    /// Between the words and the countdown's line, and between the ring and the time.
    static let countdownGap: CGFloat = 6
    static let countdownRingGap: CGFloat = 6
    /// The answer buttons: at least 38 pt tall with a 44 pt target (`ChatMessageCell`).
    static let capsuleHeight: CGFloat = 38
    static let capsuleGap: CGFloat = 8
    static let capsuleInset: CGFloat = 14
    static let capsuleEmojiGap: CGFloat = 5
}

nonisolated extension ChatMeasurer {
    /// The time's font: the footer's size in monospaced digits, so the line never jumps as it counts.
    static func countdownFont(_ fonts: ChatFonts) -> UIFont {
        fonts.countdown
    }

    /// The ring and the widest time it will show, so ticking never re-lays the bubble; or, settled, the
    /// record.
    static func countdownLine(_ c: ChatCountdown, fonts: ChatFonts, maxWidth: CGFloat, now: Date = Date()) -> (size: CGSize, ring: CGFloat, record: String?) {
        let font = fonts.countdown
        let ring = fonts.countdownRing
        if c.isRunning(at: now) || c.isNow(at: now) {
            let w = c.end.timeIntervalSince(c.start) >= 3600 ? fonts.countdownLongWidth : fonts.countdownShortWidth
            return (CGSize(width: min(maxWidth, ring + ChatRowLayout.countdownRingGap + w), height: ceil(font.lineHeight)), ring, nil)
        }
        let record = CountdownWording.record(c)
        let size = (record as NSString).boundingRect(
            with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: fonts.footerAttrs, context: nil
        )
        return (CGSize(width: min(maxWidth, ceil(size.width)), height: ceil(size.height)), ring, record)
    }

    /// The three capsules under the bubble, for a recipient who has not answered while it runs. Returns the
    /// new `y`.
    static func answersRow(
        _ c: ChatCountdown, into layout: inout ChatRowLayout, below bubble: CGRect, y: CGFloat, own: Bool, isGroup: Bool = true, fonts: ChatFonts,
        width: CGFloat, margin: CGFloat, sender: String = "", now: Date = Date()
    ) -> CGFloat {
        var top = y + ChatRowLayout.capsuleGap
        guard !c.isMine, c.myAnswer == nil, c.isRunning(at: now) else { return y }
        // Measured from where the row starts: past a group's avatar there is less.
        let room = own ? bubble.maxX - margin : width - margin - bubble.minX
        let originLeading = own ? nil : bubble.minX
        if c.intro {
            let text = CountdownWording.intro(sender: sender)
            let natural = ceil((text as NSString).size(withAttributes: fonts.answerIntroAttrs).width)
            let w = min(natural, room)
            let h = natural > room ? height(of: text, attributes: fonts.answerIntroAttrs, width: room) : ceil(fonts.answerIntro.lineHeight)
            layout.answerIntro = CGRect(x: originLeading ?? bubble.maxX - w, y: top, width: w, height: h)
            layout.answerIntroText = text
            top += h + ChatRowLayout.capsuleGap
        }
        var x: CGFloat = 0
        var frames: [(CountdownAnswer, CGRect)] = []
        let height = max(ChatRowLayout.capsuleHeight, ceil(fonts.answer.lineHeight) + 18)
        for answer in CountdownAnswer.allCases {
            let w = capsuleWidth(answer, fonts: fonts)
            frames.append((answer, CGRect(x: x, y: top, width: w, height: height)))
            x += w + ChatRowLayout.capsuleGap
        }
        let total = x - ChatRowLayout.capsuleGap
        var rows = 1
        if total > room {
            rows = frames.count
            let column = min(frames.map(\.1.width).max() ?? 0, room)
            frames = frames.enumerated().map { i, f in
                (f.0, CGRect(x: 0, y: top + CGFloat(i) * (height + ChatRowLayout.capsuleGap), width: column, height: height))
            }
            layout.answerColumn = true
        }
        let rowWidth = rows == 1 ? total : (frames.map(\.1.width).max() ?? 0)
        let originX = own ? bubble.maxX - rowWidth : bubble.minX
        layout.answerCapsules = frames.map { ($0.0, $0.1.offsetBy(dx: originX + (rows == 1 ? 0 : (own ? rowWidth - $0.1.width : 0)), dy: 0)) }
        let maxY = layout.answerCapsules.map(\.frame.maxY).max() ?? top
        let firstY = layout.answerIntro?.minY ?? top
        layout.answers = CGRect(x: originX, y: firstY, width: rowWidth, height: maxY - firstY)
        return maxY
    }

    /// Drawn with the same numbers by `ChatMessageCell`.
    static func capsuleWidth(_ answer: CountdownAnswer, fonts: ChatFonts) -> CGFloat {
        let emoji = ceil((CountdownWording.emoji(answer) as NSString).size(withAttributes: fonts.answerAttrs).width)
        let word = ceil((CountdownWording.capsule(answer) as NSString).size(withAttributes: fonts.answerAttrs).width)
        return emoji + ChatRowLayout.capsuleEmojiGap + word + 2 * ChatRowLayout.capsuleInset
    }
}

nonisolated extension UIFont {
    var italic: UIFont {
        fontDescriptor.withSymbolicTraits(.traitItalic).map { UIFont(descriptor: $0, size: 0) } ?? self
    }
}
#endif
