import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// And the made-up model the interface is built and captured on.
@MainActor
@Suite struct MessagesUITests {
    private static let ana = ChatPerson(id: MessagesFixtureModel.id(1), name: "Ana", handle: "ana")
    private static let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static let noon = Date(timeIntervalSince1970: 1_796_472_000)

    private static func message(_ number: Int, own: Bool, at offset: TimeInterval, delivery: ChatDelivery? = nil, kind: ChatMessage.Kind = .message)
        -> ChatMessage {
        ChatMessage(
            id: MessagesFixtureModel.id(500 + number), kind: kind, sender: own ? me : ana, isOwn: own, text: "m\(number)",
            date: noon.addingTimeInterval(offset), delivery: own ? (delivery ?? .read) : nil
        )
    }

    private static func bubbles(_ timeline: ChatTimeline) -> [ChatTimeline.Bubble] {
        timeline.rows.compactMap { if case .bubble(_, let bubble) = $0 { bubble } else { nil } }
    }

    @Test func aRunIsOnePersonCloseInTime() {
        let messages = [
            Self.message(1, own: false, at: 0), Self.message(2, own: false, at: 30),
            Self.message(3, own: false, at: 30 + FixedChoices.messagesGroupingSeconds + 1), Self.message(4, own: true, at: 200),
        ]
        let bubbles = Self.bubbles(ChatTimeline(messages: messages, isGroup: true, now: Self.noon, calendar: Self.calendar))
        #expect(bubbles.map(\.startsRun) == [true, false, true, true])
        #expect(bubbles.map(\.endsRun) == [false, true, true, true])
        // In a group the name leads a run and the avatar ends it; never on the user's own.
        #expect(bubbles.map(\.showsName) == [true, false, true, false])
        #expect(bubbles.map(\.showsAvatar) == [false, true, true, false])
    }

    @Test func aDirectConversationShowsNoNamesOrAvatars() {
        let bubbles = Self.bubbles(ChatTimeline(
            messages: [Self.message(1, own: false, at: 0)], isGroup: false, now: Self.noon, calendar: Self.calendar
        ))
        #expect(bubbles.allSatisfy { !$0.showsName && !$0.showsAvatar })
    }

    @Test func aDayAndALongSilenceGetASeparator() {
        let messages = [
            Self.message(1, own: false, at: -2 * 86400), Self.message(2, own: false, at: -2 * 86400 + 60),
            Self.message(3, own: true, at: 0), Self.message(4, own: false, at: FixedChoices.messagesTimeBreakSeconds),
        ]
        let timeline = ChatTimeline(messages: messages, isGroup: false, now: Self.noon.addingTimeInterval(7200), calendar: Self.calendar)
        let separators = timeline.rows.compactMap { if case .separator(let id, _) = $0 { id.message } else { nil } }
        #expect(separators == [messages[0].id, messages[2].id, messages[3].id])
        // A separator breaks a run even for the same person.
        #expect(Self.bubbles(timeline).map(\.startsRun) == [true, false, true, true])
    }

    @Test func theStateShowsUnderTheLastOwnMessageAndUnderEveryFailedOne() {
        let messages = [
            Self.message(1, own: true, at: 0, delivery: .failed), Self.message(2, own: true, at: 10, delivery: .read),
            Self.message(3, own: true, at: 20, delivery: .delivered), Self.message(4, own: false, at: 30),
        ]
        let bubbles = Self.bubbles(ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar))
        #expect(bubbles.map(\.status) == [.failed, nil, .delivery(.delivered), nil])
    }

    /// The chat with Plain Team: "Not sent" with no Retry, even once Retry was tapped, and its menu
    /// offers Delete alone.
    @Test func aChatThatNeverTakesItOffersDeleteAlone() {
        let messages = [Self.message(1, own: true, at: 0, delivery: .failed), Self.message(2, own: true, at: 10, delivery: .failed)]
        let refused = Self.bubbles(ChatTimeline(
            messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar, retrying: [messages[1].id], takesRetries: false
        ))
        #expect(refused.map(\.status) == [.refused, .refused])
        let ordinary = Self.bubbles(ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar))
        #expect(ordinary.map(\.status) == [.failed, .failed])
        #expect(ChatTimeline.failedActions(takesRetries: false) == [.delete])
        #expect(ChatTimeline.failedActions(takesRetries: true) == [.retry, .delete])
        #if canImport(UIKit)
        let measured = ChatMeasurer.measure(
            ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar, takesRetries: false).rows,
            width: 390, isGroup: false, fonts: ChatFonts(category: .large)
        )
        #expect(measured.compactMap(\.footerText) == [MessagesWording.notSent, MessagesWording.notSent])
        #expect(measured.allSatisfy { !$0.footerRetries })
        #endif
    }

    /// Wherever the message is, while it is not sent; "Couldn't send · Try Again" after it failed
    /// again.
    @Test func retryShowsSendingAtOnceThenFailedAgain() {
        let messages = [
            Self.message(1, own: true, at: 0, delivery: .failed), Self.message(2, own: true, at: 10, delivery: .sending),
            Self.message(3, own: true, at: 20, delivery: .failed), Self.message(4, own: true, at: 30, delivery: .delivered),
        ]
        let bubbles = Self.bubbles(ChatTimeline(
            messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar,
            retrying: [messages[0].id, messages[1].id], failedAgain: [messages[2].id]
        ))
        #expect(bubbles.map(\.status) == [.retrying, .retrying, .failedAgain, .delivery(.delivered)])
        #if canImport(UIKit)
        let measured = ChatMeasurer.measure(
            ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar, retrying: [messages[0].id], failedAgain: [messages[2].id]).rows,
            width: 390, isGroup: false, fonts: ChatFonts(category: .large)
        )
        let footers = measured.compactMap(\.footerText)
        #expect(footers.contains("Sending…"))
        #expect(footers.contains("Couldn't send · Try Again"))
        #endif
    }

    /// Never "Not sent": the clock on every held message, the words once, under the last.
    @Test func heldForAnAcceptShowsTheClockAndTheWordsOnce() {
        let messages = [
            Self.message(1, own: true, at: 0, delivery: .delivered), Self.message(2, own: true, at: 10, delivery: .waitingForAccept),
            Self.message(3, own: true, at: 20, delivery: .waitingForAccept),
        ]
        let timeline = ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar, acceptName: "Gabriela")
        #expect(Self.bubbles(timeline).map(\.status) == [
            nil, .waitingForAccept(name: "Gabriela", showsLine: false), .waitingForAccept(name: "Gabriela", showsLine: true),
        ])
        #if canImport(UIKit)
        let measured = ChatMeasurer.measure(timeline.rows, width: 390, isGroup: false, fonts: ChatFonts(category: .large))
        let rows = measured.filter { $0.id.part == .message }
        #expect(rows.map(\.footerText) == [nil, nil, "Sends when Gabriela accepts"])
        #expect(rows.map(\.footerWaits) == [false, true, true])
        // The clock alone still has its room, and VoiceOver its words.
        #expect(rows[1].footer != nil && rows[1].footerSpoken == "Sends when Gabriela accepts")
        // The clock's room is the words' line: the footer is wider than its words alone.
        let words = ("Sends when Gabriela accepts" as NSString).size(withAttributes: [.font: ChatFonts(category: .large).footerStrong]).width
        #expect((rows[2].footer?.width ?? 0) >= words + ChatRowLayout.footerGlyphSide(ChatFonts(category: .large)))
        #expect(!measured.compactMap(\.footerText).contains { $0.contains("Not sent") })
        // Accepted: they went, and nothing of the wait is left.
        let after = messages.map { message in
            var message = message
            message.delivery = .delivered
            return message
        }
        let settled = ChatMeasurer.measure(
            ChatTimeline(messages: after, isGroup: false, now: Self.noon, calendar: Self.calendar, acceptName: "Gabriela").rows,
            width: 390, isGroup: false, fonts: ChatFonts(category: .large)
        ).filter { $0.id.part == .message }
        #expect(settled.map(\.footerWaits) == [false, false, false] && settled.map(\.footerText) == [nil, nil, "Sent"])
        #expect(settled.map(\.footerReceived) == [false, false, true])
        #endif
    }

    /// A friend with no device to take them: the words once, under the last, and never "Delivered".
    @Test func heldForAFriendWhoIsAwaySaysItWaitsToSend() {
        let messages = [
            Self.message(1, own: true, at: 0, delivery: .delivered), Self.message(2, own: true, at: 10, delivery: .waitingToSend),
            Self.message(3, own: true, at: 20, delivery: .waitingToSend),
        ]
        let timeline = ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar)
        #expect(Self.bubbles(timeline).map(\.status) == [nil, nil, .waitingTurn])
        #if canImport(UIKit)
        let measured = ChatMeasurer.measure(timeline.rows, width: 390, isGroup: false, fonts: ChatFonts(category: .large))
        #expect(measured.filter { $0.id.part == .message }.map(\.footerText) == [nil, nil, "Waiting to send"])
        #endif
    }

    @MainActor @Test func aPendingRequestHoldsSendsUntilTheAccept() async throws {
        let model = MessagesFixtureModel(.pending, sendDelay: .milliseconds(5))
        let conversation = MessagesFixtureModel.Conversation.gabriela
        #expect(model.summary(conversation)?.isWaitingForAccept == true)
        // The request's message is a link's card, with its picture.
        let first = try #require(model.messages(in: conversation).first)
        #expect(first.card?.imageAspect != nil && first.delivery == .delivered)
        let id = model.send(text: "one more", card: nil, replyingTo: nil, in: conversation)
        try await Task.sleep(for: .milliseconds(60))
        #expect(model.messages(in: conversation).first { $0.id == id }?.delivery == .waitingForAccept)
        model.acceptRequest(in: conversation)
        #expect(model.summary(conversation)?.isWaitingForAccept == false)
        #expect(!model.messages(in: conversation).contains { $0.delivery == .waitingForAccept })
    }

    @Test func aNoticeIsALineAndBreaksARun() {
        let messages = [
            Self.message(1, own: false, at: 0), Self.message(2, own: false, at: 5, kind: .notice), Self.message(3, own: false, at: 10),
        ]
        let timeline = ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar)
        #expect(timeline.rows.count == 4)
        if case .notice = timeline.rows[2] {} else { Issue.record("the notice is a row of its own") }
        #expect(Self.bubbles(timeline).map(\.endsRun) == [true, true])
    }

    /// It is never the line under the user's last message.
    @Test func aKeyChangeIsARowOfItsOwn() {
        var change = Self.message(2, own: false, at: 20, kind: .keyChange)
        change.keyChange = ChatKeyChange(isPending: true)
        let messages = [Self.message(1, own: false, at: 0), change, Self.message(3, own: false, at: 40)]
        let timeline = ChatTimeline(messages: messages, isGroup: true, now: Self.noon, calendar: Self.calendar)
        guard case .keyChange(_, let row) = timeline.rows[2] else {
            Issue.record("the change is a row of its own")
            return
        }
        #expect(row.keyChange?.isPending == true)
        #expect(Self.bubbles(timeline).map(\.startsRun) == [true, true])
        #if os(iOS)
        // Measured: the waiting card is taller than its settled line, and holds both buttons.
        let fonts = ChatFonts(category: .large)
        let pending = ChatKeyChangeLayout(message: change, width: 402, isFirst: false, fonts: fonts)
        var accepted = change
        accepted.keyChange = ChatKeyChange(isPending: false)
        let settled = ChatKeyChangeLayout(message: accepted, width: 402, isFirst: false, fonts: fonts)
        #expect(pending.height > settled.height && pending.check != nil && pending.accept.width >= 44)
        #expect(pending.card.maxX <= 402 && pending.accept.maxX <= pending.card.width)
        var devices = change
        devices.keyChange = ChatKeyChange(isPending: true, isDevicesOnly: true)
        #expect(ChatKeyChangeLayout(message: devices, width: 402, isFirst: false, fonts: fonts).check == nil)
        // An unverified friend's key, taken by itself: no card and no Accept, two lines and Check
        // Code with a full touch target, inside the row.
        var quiet = change
        quiet.keyChange = ChatKeyChange(isPending: false, isQuiet: true)
        let notice = ChatKeyChangeLayout(message: quiet, width: 402, isFirst: false, fonts: fonts)
        let check = try? #require(notice.quietCheck)
        #expect(notice.isQuiet && notice.card == .zero && notice.accept == .zero)
        #expect(notice.height < pending.height && notice.quietReason.minY >= notice.line.maxY)
        #expect((check?.height ?? 0) >= 44 && (check?.maxY ?? .infinity) <= notice.height && (check?.maxX ?? .infinity) <= 402)
        // A pending row is never quiet, and a device change's notice has no code to check.
        var pendingQuiet = change
        pendingQuiet.keyChange = ChatKeyChange(isPending: true, isQuiet: true)
        #expect(!ChatKeyChangeLayout(message: pendingQuiet, width: 402, isFirst: false, fonts: fonts).isQuiet)
        var quietDevices = change
        quietDevices.keyChange = ChatKeyChange(isPending: false, isDevicesOnly: true, isQuiet: true)
        #expect(ChatKeyChangeLayout(message: quietDevices, width: 402, isFirst: false, fonts: fonts).quietCheck == nil)
        #endif
    }

    /// Leo's change waits in his DM and in Run club; Accept settles both rows, shows what he sent
    /// meanwhile and sends what waited.
    @Test func acceptSettlesEveryRowOfThePerson() {
        let model = MessagesFixtureModel(.keychange)
        let leo = MessagesFixtureModel.id(2)
        let dm = MessagesFixtureModel.Conversation.leo, group = MessagesFixtureModel.Conversation.runClub
        for id in [dm, group] {
            #expect(model.summary(id)?.keyChanged.map(\.id) == [leo])
            #expect(model.messages(in: id).filter { $0.kind == .keyChange }.map { $0.keyChange?.isPending } == [true])
        }
        #expect(model.messages(in: dm).last?.notDeliveredTo == ["Leo Park"])
        model.acceptKeyChange(of: leo, change: ChatKeyChange(isPending: true), in: dm)
        for id in [dm, group] {
            #expect(model.summary(id)?.keyChanged.isEmpty == true)
            #expect(model.messages(in: id).filter { $0.kind == .keyChange }.map { $0.keyChange?.isPending } == [false])
            #expect(model.messages(in: id).allSatisfy { $0.notDeliveredTo.isEmpty })
        }
        #expect(model.messages(in: dm).contains { $0.text == "New phone! Same me." })
    }

    @Test func rowIDsAreStableAndUnique() {
        let messages = (0..<50).map { Self.message($0, own: $0 % 2 == 0, at: TimeInterval($0) * 4000) }
        let timeline = ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar)
        #expect(Set(timeline.rows.map(\.id)).count == timeline.rows.count)
        let again = ChatTimeline(messages: messages, isGroup: false, now: Self.noon, calendar: Self.calendar)
        #expect(again.rows.map(\.id) == timeline.rows.map(\.id))
    }

    @Test func daysAreSaidAsPeopleSayThem() {
        let calendar = Self.calendar
        let now = Self.noon
        #expect(MessagesDates.day(now, now: now, calendar: calendar) == "Today")
        #expect(MessagesDates.day(now.addingTimeInterval(-86400), now: now, calendar: calendar) == "Yesterday")
        // Within a week: the weekday. Further back: the date.
        let weekday = MessagesDates.day(now.addingTimeInterval(-3 * 86400), now: now, calendar: calendar)
        #expect(!weekday.isEmpty && weekday != "Today" && weekday.rangeOfCharacter(from: .decimalDigits) == nil)
        #expect(MessagesDates.day(now.addingTimeInterval(-30 * 86400), now: now, calendar: calendar).rangeOfCharacter(from: .decimalDigits) != nil)
    }

    @Test func minuteCachedTimesMatchDateFormatterAcrossDaysAndConcurrency() async {
        MessagesDates.resetTimeCache()
        let reference = DateFormatter()
        reference.dateStyle = .none
        reference.timeStyle = .short

        // Across DST, sub-second truncation, and negative timestamps before 2001.
        let bases = [
            Date(timeIntervalSince1970: 1_768_435_200), // 2026-01-15 00:00:00 UTC (winter)
            Date(timeIntervalSince1970: 1_784_073_600), // 2026-07-15 00:00:00 UTC (summer)
            Date(timeIntervalSinceReferenceDate: -86_400.1), // pre-2001 negative timestamp
        ]
        var samples: [(Date, String)] = []
        for minute in stride(from: 0, to: 1440, by: 7) {
            for base in bases {
                let date = base.addingTimeInterval(Double(minute) * 60 + 42.9)
                samples.append((date, reference.string(from: date)))
            }
        }
        for (date, expected) in samples {
            #expect(MessagesDates.time(date) == expected)
        }
        // From a warm cache, by several tasks at once.
        let immutableSamples = samples
        let allMatched = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    immutableSamples.allSatisfy { MessagesDates.time($0.0) == $0.1 }
                }
            }
            var ok = true
            for await matched in group { ok = ok && matched }
            return ok
        }
        #expect(allMatched)
    }

    @Test func minuteCacheHandlesExplicitDSTTransitionsAndConcurrentResets() async throws {
        // New York spring-forward (2026-03-08 07:00 UTC: 01:59 EST -> 03:00 EDT) and fall-back
        // (2026-11-01 06:00 UTC: 01:59 EDT -> 01:00 EST).
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(identifier: "UTC"))
        let springStart = try #require(utc.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 6, minute: 30)))
        let fallStart = try #require(utc.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 4, minute: 30)))

        var instants: [Date] = []
        for minute in 0..<180 {
            instants.append(springStart.addingTimeInterval(Double(minute) * 60 + 0.5))
            instants.append(fallStart.addingTimeInterval(Double(minute) * 60 + 59.9))
        }
        // Forward, backward and interleaved, to exercise interval expansion.
        let ordered = instants + instants.reversed()
        for localeID in ["en_US", "de_DE"] {
            let locale = Locale(identifier: localeID)
            let reference = DateFormatter()
            reference.dateStyle = .none
            reference.timeStyle = .short
            reference.timeZone = ny
            reference.locale = locale
            var cache = MessagesDates.TimeCache(timeZone: ny, locale: locale)
            for instant in ordered {
                #expect(cache.format(instant) == reference.string(from: instant))
            }
        }

        // Cold-cache reads racing with resets and locale or time-zone notifications.
        let reference = DateFormatter()
        reference.dateStyle = .none
        reference.timeStyle = .short
        let expected: [(Date, String)] = stride(from: 0, to: 1440, by: 19).map { minute in
            let date = springStart.addingTimeInterval(Double(minute) * 60)
            return (date, reference.string(from: date))
        }
        MessagesDates.resetTimeCache()
        let ok = await withTaskGroup(of: Bool.self) { group in
            for worker in 0..<6 {
                group.addTask {
                    var matched = true
                    for round in 0..<4 {
                        if worker == 0 && round % 2 == 0 {
                            MessagesDates.resetTimeCache()
                            NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
                            NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
                        }
                        for (date, want) in expected {
                            if MessagesDates.time(date) != want { matched = false }
                        }
                    }
                    return matched
                }
            }
            var all = true
            for await matched in group { all = all && matched }
            return all
        }
        #expect(ok)
    }

    @Test func theFixtureWorldHasEveryState() {
        let model = MessagesFixtureModel(.standard)
        let conversations = model.conversations
        #expect(conversations.contains { $0.isPinned } && conversations.contains { $0.isMuted(at: MessagesFixtureModel.referenceNow) })
        #expect(conversations.contains { $0.hasFailed } && conversations.contains { $0.isWaitingToSend })
        #expect(conversations.contains { $0.isGroup } && conversations.contains { $0.draft != nil })
        #expect(model.messages(in: MessagesFixtureModel.Conversation.long).count == 1000)
        // Newest first.
        #expect(conversations.map(\.date) == conversations.map(\.date).sorted(by: >))
        #expect(MessagesFixtureModel(.empty).conversations.isEmpty)
        #expect(MessagesFixtureModel(.offline).connection == .offline)
    }

    @Test func aSendShowsAtOnceAndThenDelivers() async throws {
        let model = MessagesFixtureModel(.standard, sendDelay: .milliseconds(20))
        let conversation = MessagesFixtureModel.Conversation.leo
        let id = model.send(text: "On my way", card: nil, replyingTo: nil, in: conversation)
        let sent = try #require(model.messages(in: conversation).last)
        #expect(sent.id == id && sent.delivery == .sending && sent.isOwn)
        #expect(model.summary(conversation)?.isWaitingToSend == true)
        // The conversation with the newest message leads the list.
        #expect(model.conversations.first?.id == conversation)
        for _ in 0..<150 where model.messages(in: conversation).last?.delivery != .delivered {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.messages(in: conversation).last?.delivery == .delivered)
        #expect(model.summary(conversation)?.preview == "You: On my way")
    }

    @Test func aFailedSendStaysUntilRetry() async throws {
        let model = MessagesFixtureModel(.standard, sendDelay: .milliseconds(20))
        let conversation = MessagesFixtureModel.Conversation.leo
        let id = model.send(text: "fail", card: nil, replyingTo: nil, in: conversation)
        // Waits for the state: a loaded test Mac can take longer than 120 ms.
        for _ in 0..<150 where model.messages(in: conversation).last?.delivery != .failed {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.messages(in: conversation).last?.delivery == .failed)
        #expect(model.summary(conversation)?.hasFailed == true)
        model.retry(id, in: conversation)
        #expect(model.messages(in: conversation).last?.delivery == .sending)
        for _ in 0..<150 where model.messages(in: conversation).last?.delivery != .delivered {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.messages(in: conversation).last?.delivery == .delivered)
        model.discard(id, in: conversation)
        #expect(model.messages(in: conversation).last?.id != id)
    }

    @Test func oneReactionPerPerson() throws {
        let model = MessagesFixtureModel(.standard)
        let conversation = MessagesFixtureModel.Conversation.leo
        let message = try #require(model.messages(in: conversation).first)
        model.toggleReaction("👍", on: message.id, in: conversation)
        model.toggleReaction("❤️", on: message.id, in: conversation)
        var reactions = try #require(model.messages(in: conversation).first).reactions
        #expect(reactions == [ChatReaction(emoji: "❤️", count: 1, isMine: true)])
        // The same one again takes it back.
        model.toggleReaction("❤️", on: message.id, in: conversation)
        reactions = try #require(model.messages(in: conversation).first).reactions
        #expect(reactions.isEmpty)
    }

    @Test func aReplyQuotesTheOriginal() throws {
        let model = MessagesFixtureModel(.standard)
        let conversation = MessagesFixtureModel.Conversation.leo
        let original = try #require(model.messages(in: conversation).first)
        model.send(text: "Got it", card: nil, replyingTo: original.id, in: conversation)
        let quote = try #require(model.messages(in: conversation).last?.quote)
        #expect(quote.messageID == original.id && quote.author == original.sender.name && quote.text == original.text)
        // A card with no text is quoted by what it is.
        let card = PostCard(url: URL(string: "https://www.instagram.com/p/abc/")!, platform: .instagram)
        let cardMessage = ChatMessage(id: UUID(), sender: Self.ana, isOwn: false, text: "", card: card, date: Self.noon)
        #expect(ChatQuote(of: cardMessage).text == "Instagram post")
    }

    @Test func editUnsendDraftAndListActions() async throws {
        let model = MessagesFixtureModel(.standard)
        let conversation = MessagesFixtureModel.Conversation.leo
        let id = model.send(text: "Helo", card: nil, replyingTo: nil, in: conversation)
        #expect(await model.edit(id, text: "Hello", in: conversation))
        let edited = try #require(model.messages(in: conversation).last)
        #expect(edited.text == "Hello" && edited.isEdited)
        model.unsend(id, in: conversation)
        // As the service shows it: the place keeps one quiet line.
        let unsent = try #require(model.messages(in: conversation).last)
        #expect(unsent.id == id && unsent.kind == .notice && unsent.text == "You unsent a message.")

        model.setDraft("  ", in: conversation)
        #expect(model.draft(in: conversation).isEmpty && model.summary(conversation)?.draft == nil)
        model.setDraft("later", in: conversation)
        #expect(model.summary(conversation)?.draft == "later")

        model.markUnread(conversation)
        #expect(model.summary(conversation)?.isUnread == true)
        model.setVisible(true, conversation: conversation)
        #expect(model.summary(conversation)?.isUnread == false)
        model.setMute(.always, for: conversation)
        #expect(model.summary(conversation)?.isMuted() == true)
        model.setMute(nil, for: conversation)
        #expect(model.summary(conversation)?.isMuted() == false)
        model.setPinned(true, for: conversation)
        #expect(model.summary(conversation)?.isPinned == true)
        model.delete(conversation)
        #expect(model.summary(conversation) == nil && model.messages(in: conversation).isEmpty)
    }

    @Test func groupsStartGrowShrinkAndEnd() async throws {
        let model = MessagesFixtureModel(.standard)
        let friends = model.friends
        // One person: the conversation that already exists.
        let existing = await model.startConversation(with: [friends[0].id], name: nil)
        #expect(existing == MessagesFixtureModel.Conversation.ana)
        let group = try #require(await model.startConversation(with: [friends[0].id, friends[1].id], name: " Trip "))
        #expect(model.summary(group)?.title == "Trip" && model.summary(group)?.isGroup == true)
        #expect(model.members(of: group).count == 3 && model.members(of: group).first { $0.isMe }?.isAdmin == true)
        model.add([friends[2].id, friends[0].id], to: group)
        #expect(model.members(of: group).count == 4 && model.summary(group)?.memberCount == 4)
        model.remove(friends[2].id, from: group)
        #expect(model.members(of: group).count == 3)
        // Adding and removing leave a line in the conversation.
        #expect(model.messages(in: group).filter { $0.kind == .notice }.count == 2)
        model.leave(group)
        #expect(model.summary(group) == nil)
    }

    @Test func muteLengths() {
        let now = Self.noon
        #expect(ChatMute.hour.until(from: now).timeIntervalSince(now) == 3600)
        #expect(ChatMute.eightHours.until(from: now).timeIntervalSince(now) == 8 * 3600)
        #expect(ChatMute.week.until(from: now).timeIntervalSince(now) == 7 * 86400)
        #expect(ChatMute.always.until(from: now) == .distantFuture)
    }

    @Test func aCardForALinkComesTextFirst() async throws {
        let model = MessagesFixtureModel(.standard)
        var text: PostCard?
        let built = await model.card(for: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!) { text = $0 }
        let first = try #require(text)
        #expect(first.imageData == nil && first.imageAspect != nil && first.platform == .youtube)
        #expect(built?.imageData != nil && built?.imageAspect == first.imageAspect)
        // No card for an address Plain does not show as one.
        #expect(await model.card(for: URL(string: "https://example.com/")!) { _ in } == nil)
    }

    @Test func timelineMatchesDayBoundariesAcrossDSTOutOfOrderAndSilences() throws {
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        // Spring forward (2026-03-08, 23h day) and fall back (2026-11-01, 25h day).
        func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) throws -> Date {
            try #require(ny.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min)))
        }
        let dates = try [
            at(2026, 3, 7, 23, 50),
            at(2026, 3, 8, 0, 5), // midnight into 23h DST day
            at(2026, 3, 8, 1, 55),
            at(2026, 3, 8, 3, 5), // 10 real minutes later after 2am spring-forward
            at(2026, 3, 8, 23, 55), // long silence on same DST day
            at(2026, 3, 9, 0, 2), // next day
            at(2026, 3, 8, 12, 0), // out-of-order earlier day
            at(2026, 11, 1, 0, 30), // 25h DST day
            at(2026, 11, 1, 1, 30),
            at(2026, 11, 1, 23, 50),
            at(2026, 11, 2, 0, 5),
        ]
        let now = try at(2026, 3, 11, 12, 0)
        let messages = dates.enumerated().map { i, date in
            ChatMessage(
                id: MessagesFixtureModel.id(700 + i), kind: .message, sender: Self.ana, isOwn: false,
                text: "m\(i)", date: date, delivery: nil
            )
        }
        let timeline = ChatTimeline(messages: messages, isGroup: true, now: now, calendar: ny)

        // Independent reference matching the original two-check algorithm.
        var expectedSeparators: [(UUID, String)] = []
        var expectedStarts: [Bool] = []
        var expectedEnds: [Bool] = []
        for i in messages.indices {
            let m = messages[i]
            let prev = i > 0 ? messages[i - 1] : nil
            let next = i + 1 < messages.count ? messages[i + 1] : nil
            let sep = prev.map {
                !ny.isDate(m.date, inSameDayAs: $0.date) || m.date.timeIntervalSince($0.date) >= FixedChoices.messagesTimeBreakSeconds
            } ?? true
            if sep {
                expectedSeparators.append((m.id, MessagesDates.separator(m.date, now: now, calendar: ny)))
            }
            let nextSep = next.map {
                !ny.isDate($0.date, inSameDayAs: m.date) || $0.date.timeIntervalSince(m.date) >= FixedChoices.messagesTimeBreakSeconds
            } ?? true
            expectedStarts.append(sep || !ChatTimeline.continues(prev, m))
            expectedEnds.append(nextSep || !ChatTimeline.continues(m, next))
        }

        let actualSeparators = timeline.rows.compactMap { row -> (UUID, String)? in
            if case .separator(let id, let text) = row { return (id.message, text) }
            return nil
        }
        #expect(actualSeparators.map(\.0) == expectedSeparators.map(\.0))
        #expect(actualSeparators.map(\.1) == expectedSeparators.map(\.1))
        let bubbles = Self.bubbles(timeline)
        #expect(bubbles.map(\.startsRun) == expectedStarts)
        #expect(bubbles.map(\.endsRun) == expectedEnds)
        #expect(ChatTimeline(messages: [], isGroup: true, now: now, calendar: ny).rows.isEmpty)
    }
}
