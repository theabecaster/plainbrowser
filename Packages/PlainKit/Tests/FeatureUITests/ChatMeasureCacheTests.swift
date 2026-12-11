#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// The measure cache (chat-send-scroll lane, 2026-12-10): a conversation's change measures only the
/// rows it touched, and every row comes out exactly as a full measure makes it, whatever changed.
@MainActor
@Suite struct ChatMeasureCacheTests {
    private let fonts = ChatFonts(category: .large)
    private let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private let people = [
        ChatPerson(id: MessagesFixtureModel.id(6), name: "Ivy Tran", handle: "ivy"),
        ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam"),
    ]

    private func history(_ count: Int) -> [ChatMessage] {
        MessagesFixtureModel.longGroupHistory(count: count, me: me, people: people, end: MessagesFixtureModel.referenceNow)
    }

    private func rows(_ messages: [ChatMessage]) -> [ChatTimeline.Row] {
        ChatTimeline(messages: messages, isGroup: true, now: MessagesFixtureModel.referenceNow).rows
    }

    /// Every row's place and parts, as the cell lays them out.
    private func shape(_ layout: ChatRowLayout) -> [CGRect?] {
        [
            CGRect(x: 0, y: 0, width: 0, height: layout.height), layout.line, layout.name, layout.avatar, layout.card, layout.media,
            layout.bubble, layout.quote, layout.text, layout.reactions, layout.footer,
        ]
    }

    private func expectSame(_ cached: [ChatRowLayout], _ full: [ChatRowLayout], _ step: String) {
        #expect(cached.count == full.count, "\(step): row counts")
        for (index, (a, b)) in zip(cached, full).enumerated() where a.row != b.row || shape(a) != shape(b) {
            Issue.record("\(step): row \(index) differs from a full measure")
            return
        }
    }

    @Test func aCachedMeasureMatchesAFullOneAfterEveryKindOfChange() {
        var messages = history(240)
        var cache = ChatMeasureCache()
        var expanded = Set<UUID>()
        var width: CGFloat = 390
        /// `measured`: at most how many rows the change may measure again.
        func check(_ step: String, measured: Int? = nil) {
            let cached = ChatMeasurer.measure(rows(messages), width: width, isGroup: true, fonts: fonts, expanded: expanded, cache: &cache)
            let full = ChatMeasurer.measure(rows(messages), width: width, isGroup: true, fonts: fonts, expanded: expanded)
            expectSame(cached, full, step)
            #expect(cache.count <= full.count, "\(step): the cache holds the shown rows only")
            if let measured { #expect(cache.misses <= measured, "\(step): \(cache.misses) rows measured again") }
        }
        check("first")
        check("nothing changed", measured: 0)
        // A message comes in; the window slides: the new row, the first row (now first) and a
        // time line at most.
        messages = Array(messages.dropFirst()) + [ChatMessage(id: UUID(), sender: people[0], isOwn: false, text: "Coming?", date: MessagesFixtureModel.referenceNow)]
        check("arrival", measured: 4)
        // The user's own message, then the one above it gains a reaction and an edit.
        messages.append(ChatMessage(id: UUID(), sender: me, isOwn: true, text: "Yes, leaving now", date: MessagesFixtureModel.referenceNow.addingTimeInterval(5), delivery: .sending))
        check("send", measured: 4)
        messages[messages.count - 2].reactions = [ChatReaction(emoji: "❤️", count: 2, isMine: true)]
        messages[messages.count - 2].isEdited = true
        messages[messages.count - 1].delivery = .read
        check("reaction, edit, delivery", measured: 4)
        // An earlier page above: the old first row is no longer the first.
        let first = messages[0].date
        let earlier = history(60).enumerated().map { index, message in
            var message = message
            message.id = UUID()
            message.date = first.addingTimeInterval(Double(index - 60) * 420)
            return message
        }
        messages = earlier + messages
        check("earlier page", measured: 75)
        // A stack of photos opens as a grid.
        if let stack = messages.first(where: { $0.media.count > 1 }) { expanded.insert(stack.id) }
        check("stack opened", measured: 1)
        // A message leaves (Undo Send): the next one now follows a different row.
        messages.remove(at: messages.count / 2)
        check("unsent")
        width = 600
        check("wider column")
        #expect(cache.misses == rows(messages).count, "a new width measures every row again")
    }
}
#endif
