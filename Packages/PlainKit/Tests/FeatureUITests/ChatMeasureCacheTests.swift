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

    @Test func cacheHandlesDuplicateRowIDsAndTailUpdates() {
        let m1 = ChatMessage(id: MessagesFixtureModel.id(801), sender: me, isOwn: true, text: "First", date: MessagesFixtureModel.referenceNow, delivery: .sending)
        let m2 = ChatMessage(id: MessagesFixtureModel.id(802), sender: people[0], isOwn: false, text: "Second", date: MessagesFixtureModel.referenceNow.addingTimeInterval(5))
        let id = ChatTimeline.RowID(message: m1.id, part: .message)
        let dupA = ChatTimeline.Row.bubble(id, ChatTimeline.Bubble(message: m1, startsRun: true, endsRun: false, showsName: false, showsAvatar: false, status: nil))
        var m1Edited = m1
        m1Edited.text = "First edited with a much longer line to change layout height"
        let dupB = ChatTimeline.Row.bubble(id, ChatTimeline.Bubble(message: m1Edited, startsRun: false, endsRun: true, showsName: false, showsAvatar: false, status: .delivery(.delivered)))
        let r2 = ChatTimeline.Row.bubble(ChatTimeline.RowID(message: m2.id, part: .message), ChatTimeline.Bubble(message: m2, startsRun: true, endsRun: true, showsName: true, showsAvatar: true, status: nil))

        var cache = ChatMeasureCache()
        let first = ChatMeasurer.measure([dupA, dupB, r2], width: 390, isGroup: true, fonts: fonts, cache: &cache)
        let ref = ChatMeasurer.measure([dupA, dupB, r2], width: 390, isGroup: true, fonts: fonts)
        expectSame(first, ref, "duplicate row IDs initial")
        #expect(cache.count <= 3)

        let second = ChatMeasurer.measure([dupA, dupB, r2], width: 390, isGroup: true, fonts: fonts, cache: &cache)
        expectSame(second, ref, "duplicate row IDs cached")
        #expect(cache.misses == 0)

        // Tail update of a duplicate RowID preserves the other duplicate in overflow (0 misses).
        var m1Again = m1Edited
        m1Again.text = "First edited twice"
        let dupB2 = ChatTimeline.Row.bubble(id, ChatTimeline.Bubble(message: m1Again, startsRun: false, endsRun: true, showsName: false, showsAvatar: false, status: .delivery(.read)))
        _ = ChatMeasurer.measureTail([dupB2][...], startsAtFirstRow: false, afterBubble: true, width: 390, isGroup: true, fonts: fonts, cache: &cache, updateCache: true)
        let afterDupTail = ChatMeasurer.measure([dupA, dupB2], width: 390, isGroup: true, fonts: fonts, cache: &cache)
        expectSame(afterDupTail, ChatMeasurer.measure([dupA, dupB2], width: 390, isGroup: true, fonts: fonts), "duplicate ID after tail update")
        #expect(cache.misses == 0)

        // Tail update replaces an existing row in-place so the next full measure hits it.
        var m2Updated = m2
        m2Updated.reactions = [ChatReaction(emoji: "🔥", count: 1, isMine: true)]
        let r2Updated = ChatTimeline.Row.bubble(ChatTimeline.RowID(message: m2.id, part: .message), ChatTimeline.Bubble(message: m2Updated, startsRun: true, endsRun: true, showsName: true, showsAvatar: true, status: nil))
        let tail = ChatMeasurer.measureTail([r2Updated][...], startsAtFirstRow: false, afterBubble: true, width: 390, isGroup: true, fonts: fonts, cache: &cache, updateCache: true)
        let fullAfterTail = ChatMeasurer.measure([dupA, dupB2, r2Updated], width: 390, isGroup: true, fonts: fonts, cache: &cache)
        expectSame(fullAfterTail, ChatMeasurer.measure([dupA, dupB2, r2Updated], width: 390, isGroup: true, fonts: fonts), "after tail update")
        #expect(tail.count == 1 && fullAfterTail.last?.height == tail[0].height)
        #expect(cache.misses == 0)
    }

    @Test func emojiOnlyFastRejectMatchesReference() {
        func reference(_ text: String) -> Bool {
            guard !text.isEmpty, text.count <= 3 else { return false }
            return text.allSatisfy { character in
                character.unicodeScalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x238C) }
            }
        }
        let samples = [
            "", "a", "hi", "hello world", "5", "123", "#", "*",
            "1️⃣", "#️⃣", "*️⃣", "1️⃣2️⃣3️⃣", "1️⃣2️⃣3️⃣4️⃣",
            "🔥", "🔥🚀", "🔥🚀🎉", "🔥🚀🎉✨", "🔥 hi", "hi 🔥",
            "❤️", "👨‍👩‍👧‍👦", "café", "日本語", "1️⃣a", "a\u{1F3FB}",
        ]
        for sample in samples {
            #expect(ChatMetrics.isEmojiOnly(sample) == reference(sample), "mismatch for \(sample.debugDescription)")
        }
    }

    @Test func rowsPlanFastPathsMatchFullSetReference() {
        func referenceFresh(old: [ChatRowLayout], new: [ChatRowLayout]) -> (count: Int, newest: UUID?, own: UUID?) {
            let kept = Set(old.lazy.map(\.id))
            let freshFrom: Int? = if let firstKept = new.firstIndex(where: { kept.contains($0.id) }) {
                firstKept + 1
            } else {
                old.isEmpty ? nil : 0
            }
            var count = 0
            var newest: UUID?
            var own: UUID?
            if let freshFrom {
                for i in freshFrom..<new.count where new[i].id.part == .message && !kept.contains(new[i].id) {
                    count += 1
                    newest = new[i].id.message
                    if case .bubble(_, let bubble) = new[i].row, bubble.message.isOwn { own = new[i].id.message }
                }
            }
            return (count, newest, own)
        }

        let base = history(40)
        let oldLayouts = ChatMeasurer.measure(rows(base), width: 390, isGroup: true, fonts: fonts)

        // 1. Append a single own message (.appended fast path).
        let sent = ChatMessage(id: UUID(), sender: me, isOwn: true, text: "On my way", date: MessagesFixtureModel.referenceNow.addingTimeInterval(5), delivery: .sending)
        let appendedLayouts = ChatMeasurer.measure(rows(base + [sent]), width: 390, isGroup: true, fonts: fonts)
        let appendPlan = ChatRowsPlan.make(old: oldLayouts, new: appendedLayouts, basis: 1)
        let appendRef = referenceFresh(old: oldLayouts, new: appendedLayouts)
        #expect(appendPlan.freshCount == appendRef.count && appendPlan.freshNewest == appendRef.newest && appendPlan.freshOwn == appendRef.own)

        // 2. Sliding window dropping oldest (triggers leading new separator at new[0]).
        let incoming = ChatMessage(id: UUID(), sender: people[0], isOwn: false, text: "Here!", date: MessagesFixtureModel.referenceNow.addingTimeInterval(10))
        let slidLayouts = ChatMeasurer.measure(rows(Array(base.dropFirst()) + [incoming]), width: 390, isGroup: true, fonts: fonts)
        let slidPlan = ChatRowsPlan.make(old: oldLayouts, new: slidLayouts, basis: 2)
        let slidRef = referenceFresh(old: oldLayouts, new: slidLayouts)
        #expect(slidPlan.freshCount == slidRef.count && slidPlan.freshNewest == slidRef.newest && slidPlan.freshOwn == slidRef.own)

        // 3. Sliding window dropping multiple rows + appending 2 rows.
        let slid2Layouts = ChatMeasurer.measure(rows(Array(base.dropFirst(2)) + [sent, incoming]), width: 390, isGroup: true, fonts: fonts)
        let slid2Plan = ChatRowsPlan.make(old: oldLayouts, new: slid2Layouts, basis: 3)
        let slid2Ref = referenceFresh(old: oldLayouts, new: slid2Layouts)
        #expect(slid2Plan.freshCount == slid2Ref.count && slid2Plan.freshNewest == slid2Ref.newest && slid2Plan.freshOwn == slid2Ref.own)

        // 4. Earlier page prepended above (nothing fresh).
        let earlierMsg = ChatMessage(id: UUID(), sender: people[1], isOwn: false, text: "Earlier", date: base[0].date.addingTimeInterval(-600))
        let prependedLayouts = ChatMeasurer.measure(rows([earlierMsg] + base), width: 390, isGroup: true, fonts: fonts)
        let prependedPlan = ChatRowsPlan.make(old: oldLayouts, new: prependedLayouts, basis: 4)
        let prependedRef = referenceFresh(old: oldLayouts, new: prependedLayouts)
        #expect(prependedPlan.freshCount == prependedRef.count && prependedPlan.freshNewest == prependedRef.newest && prependedPlan.freshOwn == prependedRef.own)
    }

    /// Someone else's countdown at zero (fix-countdown-hold-lift, 2026-12-15): the cached row was
    /// the running one, so In, Late, Can't stayed beside "Now". The cache keys a row on its
    /// countdown's phase: a tick within a phase measures nothing, zero measures the row again and
    /// its capsules go, and settle again for the record.
    @Test func aCountdownsRowIsMeasuredAgainWhenItsPhaseChangesNotOnATick() throws {
        let start = MessagesFixtureModel.referenceNow
        var message = ChatMessage(id: MessagesFixtureModel.id(951), sender: people[0], isOwn: false, text: "On in 1 min", date: start)
        message.countdown = ChatCountdown(key: "phase", phase: .running, start: start, end: start.addingTimeInterval(60), answers: [], isMine: false)
        let rows = rows([message])
        var cache = ChatMeasureCache()
        func layout(at seconds: TimeInterval) throws -> ChatRowLayout {
            let all = ChatMeasurer.measure(rows, width: 390, isGroup: true, fonts: fonts, cache: &cache, now: start.addingTimeInterval(seconds))
            return try #require(all.first { $0.row.messageID == message.id })
        }
        let running = try layout(at: 10)
        #expect(running.answerCapsules.count == 3, "running: the capsules")
        _ = try layout(at: 11)
        #expect(cache.misses == 0, "a tick measures nothing")
        let atZero = try layout(at: 61)
        #expect(cache.misses == 1, "zero measures the row again")
        #expect(atZero.answerCapsules.isEmpty, "no capsules beside Now")
        #expect(atZero.height < running.height, "the row closes up where the capsules were")
        #expect(atZero.countdownRing != nil && atZero.countdownRecord == nil, "Now keeps the ring and the time's place")
        _ = try layout(at: 62)
        #expect(cache.misses == 0, "a tick at Now measures nothing")
        let settled = try layout(at: 60 + Double(FixedChoices.messagesCountdownSettle) + 1)
        #expect(cache.misses == 1, "settle measures it again")
        #expect(settled.countdownRecord != nil, "then the record")
    }
}
#endif
