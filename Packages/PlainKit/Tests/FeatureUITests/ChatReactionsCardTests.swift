#if os(iOS)
import Foundation
import MessagesCore
import Testing
import UIKit
import DesignSystem
@testable import FeatureUI

/// The reactions' card (reaction-who): it fits its pane on every width, scrolls past its cap, and
/// stays inside the safe area; its filter by emoji (reaction-details) narrows the list and keeps
/// every row's view. With `build/reaction-details-proof/shots` present in the checkout it also
/// writes pictures of each case there (light and dark), for the design review.
@MainActor
@Suite(.serialized) struct ChatReactionsCardTests {
    static let me = ChatPerson(id: UUID(), name: "Abe", handle: "abe")
    static let people: [ChatPerson] = [
        ("Ana Reyes", "ana"), ("Leo Park", "leo"), ("Mia Chen", "mia"), ("Sam Okafor", "sam"), ("Ivy Tran", "ivy"),
        ("Noor Haddad", "noor"), ("Lucía Fernández", "lucia"), ("Tomás Okonkwo", "tomas"), ("Hana Sato", "hana"),
        ("Omar Haddad", "omar"), ("Grace Liu", "grace"), ("Pedro Alvarez", "pedro.a"), ("Zoe Martin", "zoe"),
        ("Kofi Mensah", "kofi"), ("Ben Ortiz", "ben"), ("Priya Raman", "priya"), ("Alexandria Montgomery", "alexandria"),
        ("Ines Duarte", "ines"), ("Max Weber", "maxw"), ("Ana Ruiz", "ana.r"),
    ].map { ChatPerson(id: UUID(), name: $0.0, handle: $0.1) }

    static func p(_ i: Int) -> ChatPerson { people[i] }

    /// Thirty people over six emoji, and the user's own 👍 (31 rows): the card at its busiest.
    static let thirty: [ChatReaction] = {
        let crowd = people + ["Rosa", "Yuki", "Elena", "Kwame", "Liam", "Sofia", "Diego", "Aiko", "Nina", "Femi"]
            .enumerated().map { ChatPerson(id: UUID(), name: "\($0.element) \(["Ruiz", "Ito", "Petrova", "Asante", "Byrne"][$0.offset % 5])", handle: $0.element.lowercased()) }
        let emoji = ["❤️", "👍", "😂", "🔥", "😮", "🙏"]
        let sizes = [9, 7, 5, 4, 3, 2]
        var start = 0
        return zip(emoji, sizes).enumerated().map { index, pair in
            defer { start += pair.1 }
            let mine = index == 1
            return ChatReaction(emoji: pair.0, count: pair.1 + (mine ? 1 : 0), isMine: mine, people: Array(crowd[start..<(start + pair.1)]))
        }
    }()

    static let cases: [(name: String, countdown: Bool, reactions: [ChatReaction])] = [
        ("one", false, [ChatReaction(emoji: "❤️", count: 1, isMine: false, people: [p(0)])]),
        ("five", false, [
            ChatReaction(emoji: "👍", count: 3, isMine: true, people: [p(1), p(0)]),
            ChatReaction(emoji: "😂", count: 1, isMine: false, people: [p(3)]),
            ChatReaction(emoji: "❤️", count: 1, isMine: false, people: [p(2)]),
        ]),
        ("twenty", false, [
            ChatReaction(emoji: "❤️", count: 9, isMine: true, people: Array(people[0..<8])),
            ChatReaction(emoji: "🔥", count: 6, isMine: false, people: Array(people[8..<14])),
            ChatReaction(emoji: "😂", count: 5, isMine: false, people: Array(people[14..<19])),
        ]),
        ("thirty", false, Self.thirty),
        ("countdown", true, [
            ChatReaction(emoji: "👍", count: 3, isMine: true, people: [p(0), p(1)]),
            ChatReaction(emoji: "⏳", count: 1, isMine: false, people: [p(2)]),
            ChatReaction(emoji: "👎", count: 1, isMine: false, people: [p(3)]),
            ChatReaction(emoji: "🔥", count: 1, isMine: false, people: [p(4)]),
        ]),
    ]

    /// A conversation's stand-in: the paper, one bubble and its reactions' pill near the bottom.
    static func stage(
        width: CGFloat, height: CGFloat, own: Bool, reactions: [ChatReaction], style: UIUserInterfaceStyle = .light
    ) -> (UIView, CGRect, CGRect) {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        view.overrideUserInterfaceStyle = style
        view.backgroundColor = Palette.background
        let bubble = UILabel()
        bubble.text = "  Saturday 9am at the trailhead?  "
        bubble.font = .preferredFont(forTextStyle: .body)
        bubble.textColor = own ? MessagesDesign.ownText : Palette.ink
        bubble.backgroundColor = own ? MessagesDesign.ownBubble : MessagesDesign.theirBubble
        bubble.layer.cornerRadius = 18
        bubble.clipsToBounds = true
        let size = bubble.sizeThatFits(CGSize(width: width - 80, height: 200))
        let bubbleFrame = CGRect(x: own ? width - 16 - size.width : 16, y: height - 140, width: size.width, height: size.height + 18)
        bubble.frame = bubbleFrame
        view.addSubview(bubble)
        let pill = UILabel()
        pill.text = reactions.map { $0.count > 1 ? "\($0.emoji) \($0.count)" : $0.emoji }.joined(separator: "  ")
        pill.font = .preferredFont(forTextStyle: .footnote)
        pill.textAlignment = .center
        pill.backgroundColor = Palette.paperCard
        pill.layer.borderWidth = 0.5
        pill.layer.borderColor = Palette.paperHairline.cgColor
        let pillSize = pill.sizeThatFits(CGSize(width: 300, height: 40))
        let pillFrame = CGRect(
            x: own ? max(16, bubbleFrame.minX - 6) : min(width - 16 - pillSize.width - 16, bubbleFrame.maxX - pillSize.width - 10),
            y: bubbleFrame.maxY - 8, width: pillSize.width + 16, height: pillSize.height + 8
        )
        pill.frame = pillFrame
        pill.layer.cornerRadius = pillFrame.height / 2
        pill.clipsToBounds = true
        view.addSubview(pill)
        return (view, pillFrame, bubbleFrame)
    }

    static var shotsFolder: URL? {
        // Tests/FeatureUITests/<file> -> the checkout's root.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appending(path: "build/reaction-details-proof/shots")
        return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }

    @Test(arguments: [(402.0, 874.0), (320.0, 700.0), (744.0, 1133.0)])
    func fitsAndScrolls(size: (Double, Double)) throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        for c in Self.cases {
            let (stage, pill, bubble) = Self.stage(width: size.0, height: size.1, own: false, reactions: c.reactions)
            let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: c.countdown))
            card.show(from: pill, message: bubble, in: stage, own: false)
            stage.layoutIfNeeded()
            let frame = card.card.frame
            #expect(frame.width <= ChatReactionsCard.width)
            #expect(frame.minX >= 0 && frame.maxX <= size.0, "\(c.name) at \(size.0)")
            #expect(frame.minY >= 0 && frame.maxY <= size.1, "\(c.name) at \(size.0)")
            if c.name == "five", size.1 > 800 {
                // Room above: the card stands over the message, never on it.
                #expect(frame.maxY <= bubble.minY, "\(c.name) at \(size.0)")
            }
            if c.name == "twenty" || c.name == "thirty" {
                let scroll = try #require(Self.find("chat.reactions.list", in: card) as? UIScrollView)
                #expect(scroll.contentSize.height > frame.height)
            }
            card.dismiss(animated: false)
        }
    }

    /// The filter: none for one kind; with more, All and each emoji with its count. A pick shows
    /// only its rows and the card follows their height; going back to All shows the same row views
    /// (the pictures are never made again); a live change keeps the pick while its emoji is there.
    @Test func filterNarrowsAndKeepsRows() throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        do {
            let c = Self.cases[0]
            let (stage, pill, bubble) = Self.stage(width: 402, height: 874, own: false, reactions: c.reactions)
            let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: false))
            card.show(from: pill, message: bubble, in: stage, own: false)
            #expect(Self.find("chat.reactions.filters", in: card)?.isHidden == true, "one kind: no strip")
            card.dismiss(animated: false)
        }
        let c = Self.cases[1]
        let (stage, pill, bubble) = Self.stage(width: 402, height: 874, own: false, reactions: c.reactions)
        let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: false))
        card.show(from: pill, message: bubble, in: stage, own: false)
        stage.layoutIfNeeded()
        let strip = try #require(Self.find("chat.reactions.filters", in: card))
        #expect(!strip.isHidden)
        let tabs = Self.all("chat.reactions.filter", in: card) + Self.all("chat.reactions.filter.all", in: card)
        #expect(tabs.count == 4)
        #expect(Self.find("chat.reactions.filter.all", in: card)?.accessibilityLabel == "\(MessagesWording.reactionsAll), 5")
        #expect(Self.find("chat.reactions.filter.all", in: card)?.accessibilityTraits.contains(.selected) == true)
        let mine = try #require(Self.find("chat.reactions.mine", in: card))
        let tall = card.card.frame.height
        let opened = card.card.frame
        card.select("😂")
        stage.layoutIfNeeded()
        #expect(card.filter == "😂")
        #expect(Self.visibleRows(in: card).count == 1)
        #expect(card.card.frame.height < tall, "the card follows its rows")
        #expect(abs(card.card.frame.maxY - opened.maxY) < 1, "above the message it keeps its foot, never jumps")
        #expect(mine.superview == nil, "your row is filtered out, not gone")
        card.select(nil)
        stage.layoutIfNeeded()
        #expect(Self.visibleRows(in: card).count == 5)
        #expect(Self.find("chat.reactions.mine", in: card) === mine, "the same row view: its picture is never drawn again")
        // A live change: the pick stays while its emoji does, and goes back to All when it goes.
        card.select("❤️")
        var next = c.reactions
        next[0].people.append(Self.p(9))
        next[0].count += 1
        card.update(ChatReactors(next, me: Self.me, countdown: false))
        #expect(card.filter == "❤️")
        #expect(Self.find("chat.reactions.mine", in: card) == nil)
        next.removeAll { $0.emoji == "❤️" }
        card.update(ChatReactors(next, me: Self.me, countdown: false))
        #expect(card.filter == nil)
        #expect(Self.find("chat.reactions.mine", in: card) === mine)
        // The selection stands under the picked tab after a live change and a text size change.
        @MainActor func selectionUnderPick() throws {
            stage.layoutIfNeeded()
            let strip = try #require(Self.find("chat.reactions.filters", in: card) as? UIScrollView)
            let picked = try #require(Self.all("chat.reactions.filter.all", in: card).first)
            let pill = try #require(strip.subviews.first { !($0 is UIStackView) && $0.bounds.width > 0 })
            let tab = picked.convert(picked.bounds, to: strip)
            #expect(abs(pill.frame.midX - tab.midX) < 1 && abs(pill.frame.width - tab.width) < 1, "pill \(pill.frame) tab \(tab)")
        }
        try selectionUnderPick()
        card.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
        card.layoutIfNeeded()
        try selectionUnderPick()
        card.dismiss(animated: false)
    }

    /// A card that opened below the message (no room above) stays below when a pick shortens it.
    @Test func aPickKeepsTheSide() throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        let c = Self.cases[3]
        let (stage, _, _) = Self.stage(width: 402, height: 874, own: false, reactions: c.reactions)
        // The message near the top: the thirty do not fit above it.
        let bubble = CGRect(x: 16, y: 120, width: 220, height: 40), pill = CGRect(x: 150, y: 152, width: 120, height: 26)
        let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: false))
        card.show(from: pill, message: bubble, in: stage, own: false)
        #expect(card.card.frame.minY >= pill.maxY)
        card.select("🙏")
        #expect(card.card.frame.minY >= pill.maxY, "still below: \(card.card.frame)")
        card.dismiss(animated: false)
    }

    @Test func removingOwnCallsBackAndCloses() throws {
        let c = Self.cases[1]
        let (stage, pill, bubble) = Self.stage(width: 402, height: 874, own: false, reactions: c.reactions)
        let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: false))
        var removed: [String] = []
        card.onRemove = { removed.append($0) }
        card.show(from: pill, message: bubble, in: stage, own: false)
        let mine = try #require(Self.find("chat.reactions.mine", in: card) as? UIControl)
        mine.sendActions(for: .touchUpInside)
        #expect(removed == ["👍"])
    }

    @Test func liveChangeFollowsAndEmptyCloses() {
        let c = Self.cases[1]
        let (stage, pill, bubble) = Self.stage(width: 402, height: 874, own: false, reactions: c.reactions)
        let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: false))
        var closed = false
        card.onDismiss = { closed = true }
        card.show(from: pill, message: bubble, in: stage, own: false)
        card.update(ChatReactors([ChatReaction(emoji: "😂", count: 1, isMine: false, people: [Self.p(3)])], me: Self.me, countdown: false))
        #expect(card.reactors.rows.count == 1 && !closed)
        card.update(ChatReactors([], me: Self.me, countdown: false))
        #expect(closed)
    }

    @Test func pictures() throws {
        guard let folder = Self.shotsFolder else { return }
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        let screens: [(String, CGFloat, CGFloat)] = [("iphone17", 402, 874), ("duo-outer", 360, 780), ("duo-inner", 744, 1000)]
        for (screen, width, height) in screens {
            for style in [UIUserInterfaceStyle.light, .dark] {
                for c in Self.cases where screen == "iphone17" || c.name == "five" || c.name == "thirty" {
                    let own = c.name == "countdown"
                    let (stage, pill, bubble) = Self.stage(width: width, height: height, own: own, reactions: c.reactions, style: style)
                    let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: c.countdown))
                    card.show(from: pill, message: bubble, in: stage, own: own)
                    card.card.alpha = 1
                    card.card.transform = .identity
                    try Self.write(stage, style: style, to: folder.appending(path: "\(screen)-\(c.name)-\(style == .dark ? "dark" : "light").png"))
                }
            }
        }
        // A filter picked: the thirty narrowed to 👍 (yours first), and the countdown's Late.
        for (name, index, pick) in [("thirty-filter-thumbs", 3, "👍"), ("countdown-filter-late", 4, "⏳")] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let c = Self.cases[index]
                let (stage, pill, bubble) = Self.stage(width: 402, height: 874, own: false, reactions: c.reactions, style: style)
                let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: c.countdown))
                card.show(from: pill, message: bubble, in: stage, own: false)
                card.select(pick)
                card.card.alpha = 1
                card.card.transform = .identity
                try Self.write(stage, style: style, to: folder.appending(path: "iphone17-\(name)-\(style == .dark ? "dark" : "light").png"))
            }
        }
        // Large text: the five and the thirty on the iPhone 17 (the strip scrolls sideways).
        for index in [3] {
            let c = Self.cases[index]
            let (stage, pill, bubble) = Self.stage(width: 402, height: 874, own: false, reactions: c.reactions)
            let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: false))
            card.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
            card.show(from: pill, message: bubble, in: stage, own: false)
            card.card.alpha = 1
            card.card.transform = .identity
            try Self.write(stage, style: .light, to: folder.appending(path: "iphone17-\(c.name)-largetext-light.png"))
        }
        // Large text: the five on the iPhone 17.
        let c = Self.cases[1]
        let (stage, pill, bubble) = Self.stage(width: 402, height: 874, own: false, reactions: c.reactions)
        let card = ChatReactionsCard(ChatReactors(c.reactions, me: Self.me, countdown: false))
        card.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        card.show(from: pill, message: bubble, in: stage, own: false)
        card.card.alpha = 1
        card.card.transform = .identity
        try Self.write(stage, style: .light, to: folder.appending(path: "iphone17-five-largetext-light.png"))
    }

    static func write(_ view: UIView, style: UIUserInterfaceStyle, to url: URL) throws {
        // In a window, so the stage's colors resolve for its style.
        let window = UIWindow(frame: view.bounds)
        window.overrideUserInterfaceStyle = style
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let traits = UITraitCollection(userInterfaceStyle: style)
        let data = traits.performAsCurrentReturning {
            UIGraphicsImageRenderer(bounds: view.bounds, format: format).pngData { context in view.layer.render(in: context.cgContext) }
        }
        try data.write(to: url)
    }

    static func all(_ id: String, in view: UIView) -> [UIView] {
        (view.accessibilityIdentifier == id ? [view] : []) + view.subviews.flatMap { all(id, in: $0) }
    }

    /// The person rows in the card's list now (a filter takes the others out of it).
    static func visibleRows(in card: ChatReactionsCard) -> [UIView] {
        all("chat.reactions.row", in: card) + all("chat.reactions.mine", in: card)
    }

    static func find(_ id: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        for sub in view.subviews { if let hit = find(id, in: sub) { return hit } }
        return nil
    }
}

private extension UITraitCollection {
    func performAsCurrentReturning<T>(_ body: () -> T) -> T {
        var out: T?
        performAsCurrent { out = body() }
        return out!
    }
}
#endif
