import BrowserCore
import Foundation
import Messages
import MessagesCore
import Testing
@testable import FeatureUI

/// Messages' safety rules (docs/messages-moderation.md §3, §5.1, §7.4) and the report sheet's
/// model against the preview engine.
@MainActor
@Suite struct MessagesSafetyTests {
    private static func candidates(_ senders: [String]) -> [ReportCandidate] {
        senders.enumerated().map { i, s in ReportCandidate(id: "m\(i)", senderID: s, sentAt: Date(timeIntervalSince1970: Double(i))) }
    }

    // MARK: Selection (§5.1)

    @Test func contextIsTenEachSideOfAChosenMessage() {
        let selection = ReportSelection(candidates: Self.candidates(Array(repeating: "a", count: 60)), chosen: ["m30"])
        #expect(selection.context == (20...40).filter { $0 != 30 }.map { "m\($0)" })
        #expect(selection.sent.count == 21)
        #expect(selection.reportedAccountIDs == ["a"])
    }

    @Test func contextClipsAtTheEnds() {
        let selection = ReportSelection(candidates: Self.candidates(Array(repeating: "a", count: 5)), chosen: ["m4"])
        #expect(selection.context == ["m0", "m1", "m2", "m3"])
    }

    @Test func contextIsAtMostFortyNearestFirst() {
        let selection = ReportSelection(
            candidates: Self.candidates(Array(repeating: "a", count: 200)), chosen: ["m10", "m50", "m90", "m130", "m170"]
        )
        #expect(selection.context.count == FixedChoices.messagesReportContextMax)
        // 40 of 100 qualifying: the 8 nearest of each chosen message (4 each side).
        #expect(selection.context.contains("m14") && !selection.context.contains("m15"))
        #expect(selection.sent.count == 45)
    }

    @Test func chosenIsOneToTen() {
        var selection = ReportSelection(candidates: Self.candidates(Array(repeating: "a", count: 20)), chosen: ["m0"])
        #expect(selection.toggle("m0") == .notReportable) // the last one stays
        for i in 1..<10 { #expect(selection.toggle("m\(i)") == nil) }
        #expect(selection.toggle("m10") == .tooManyMessages)
        #expect(selection.chosen.count == 10)
        #expect(selection.toggle("m3") == nil)
        #expect(selection.chosen.count == 9)
        #expect(selection.toggle("missing") == .notReportable)
    }

    @Test func atMostFivePeopleSortedAndUnique() {
        var selection = ReportSelection(candidates: Self.candidates(["f", "e", "d", "c", "b", "a", "e"]), chosen: ["m0"])
        for i in 1..<5 { #expect(selection.toggle("m\(i)") == nil) }
        #expect(selection.toggle("m5") == .tooManyPeople)
        #expect(selection.toggle("m6") == nil) // "e" again: still five
        #expect(selection.reportedAccountIDs == ["b", "c", "d", "e", "f"])
        #expect(selection.chosen == ["m0", "m1", "m2", "m3", "m4", "m6"]) // the order sent: oldest first
    }

    @Test func editsCountAsItems() {
        // An edited message is its envelope plus one item per edit (protocol §12).
        let edited = (0..<12).map { i in
            ReportCandidate(id: "m\(i)", senderID: "a", sentAt: Date(timeIntervalSince1970: Double(i)), items: 1 + (i < 6 ? 4 : 0))
        }
        var selection = ReportSelection(candidates: edited, chosen: ["m0"]) // 5 items
        #expect(selection.toggle("m1") == nil) // 10 items
        #expect(selection.toggle("m6") == .tooManyMessages)
        let many = (0..<30).map { i in ReportCandidate(id: "c\(i)", senderID: "a", sentAt: Date(timeIntervalSince1970: Double(i)), items: 3) }
        let wide = ReportSelection(candidates: many, chosen: ["c15"])
        // 20 qualify at 3 items each; 13 fit in 40 items.
        #expect(wide.context.count == 13)
    }

    // MARK: Note (§5.1)

    @Test func noteNormalForm() {
        #expect(ReportNote.normalize("  spam\n\nlink\u{202E}x\u{0007}\u{FEFF} ") == "spam  linkx")
        #expect(ReportNote.normalize("\u{3000}hi\u{00A0}") == "hi")
        #expect(ReportNote.normalize("") == "")
        let long = String(repeating: "é", count: 400)
        #expect(ReportNote.normalize(long).unicodeScalars.count == 280)
        let wide = String(repeating: "😀", count: 300) // 4 bytes each
        let cut = ReportNote.normalize(wide)
        #expect(cut.utf8.count <= 1120 && cut.unicodeScalars.count == 280)
        let cjk = String(repeating: "字", count: 400) // 3 bytes each: 280 scalars fit in the bytes
        #expect(ReportNote.normalize(cjk).utf8.count == 840)
        #expect(ReportNote.normalize("a\u{2028}b") == "a\u{2028}b") // not escaped: kept as typed
        let spaced = String(repeating: "a", count: 279) + " b"
        #expect(ReportNote.normalize(spaced) == String(repeating: "a", count: 279))
    }

    @Test func noteEscapesMatchTheServer() {
        // server/internal/devices/reports.go Escaped: C0, DEL and C1, the bidi controls, U+FEFF.
        for v: UInt32 in [0, 0x1F, 0x7F, 0x9F, 0x061C, 0x200E, 0x200F, 0x202A, 0x202E, 0x2066, 0x2069, 0xFEFF] {
            #expect(ReportNote.escaped(Unicode.Scalar(v)!))
        }
        for v: UInt32 in [0x20, 0x7E, 0xA0, 0x200D, 0x2070] { #expect(!ReportNote.escaped(Unicode.Scalar(v)!)) }
    }

    // MARK: Words

    @Test func limitWords() {
        #expect(MessagesLimit.when(0) == "in a minute")
        #expect(MessagesLimit.when(61) == "in 2 minutes")
        #expect(MessagesLimit.when(3600) == "in an hour")
        #expect(MessagesLimit.when(3601) == "in 2 hours")
        #expect(MessagesLimit.reports.message(retryAfter: 9) == "You can send more reports tomorrow. You can still block.")
        #expect(MessagesLimit.lookups.message(retryAfter: 600) == "Too many searches. Try again in 10 minutes.")
    }

    @Test func ruleTitles() {
        // 1 to 9 for everyone; 10 and 11 are Site Comments' own (named on Notices, 2026-12-09).
        #expect((1...11).allSatisfy { MessagesRule.title($0) != nil })
        #expect(MessagesRule.title(0) == nil && MessagesRule.title(12) == nil)
        #expect(ReportCategory.allCases.map(\.rawValue) == [1, 2, 3, 4, 5])
    }

    // MARK: The report sheet's model

    private func ana(_ engine: FakeEngine) async throws -> ConversationSummary {
        for _ in 0..<100 where engine.conversations.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        return try #require(engine.conversations.first { $0.title == "Ana" })
    }

    @Test func reportsTheLongPressedMessageWithContext() async throws {
        let engine = FakeEngine()
        let dm = try await ana(engine)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        #expect(model.phase == .ready)
        let chosen = try #require(model.selection.chosen.first)
        let message = try #require(model.candidates.first { $0.id == chosen })
        #expect(!message.sender.isMe && message.id == model.candidates.last?.id)
        #expect(model.candidates.allSatisfy { !$0.sender.isMe && $0.reportText != nil })
        #expect(!model.canSend) // no category yet
        model.category = .spam
        model.note = "  keeps sending links\n"
        model.alsoBlock = true
        await model.send()
        #expect(model.phase == .done(queued: false))
        let sent = try #require(engine.reports.first)
        #expect(sent.category == 4 && sent.note == "keeps sending links")
        #expect(sent.chosen == [chosen] && sent.context == model.selection.context)
        #expect(sent.reported == [message.sender.accountID])
        #expect(engine.blockedIDs == [message.sender.accountID] && model.blocked)
    }

    // MARK: Reactions and group members (App Review 1.2, ugc-report-block)

    /// The group "Saturday hike": Eli's "Count me in", with Dario's ❤️ on it.
    private func hike(_ engine: FakeEngine) async throws -> (group: String, message: MessageItem, dario: Friend) {
        _ = try await ana(engine) // the conversations are in
        let group = try #require(engine.conversations.first { $0.title == "Saturday hike" })
        // A report's load waits for the group's first window; the thread lives while the model holds it.
        let loader = ReportModel(target: .conversation(id: group.id), engine: engine)
        await loader.load()
        let thread = engine.thread(for: group.id)
        defer { withExtendedLifetime(loader) {} }
        let message = try #require(thread.messages.first { $0.text == "Count me in" })
        let map = try #require(thread.messages.first { $0.text == "Who has the map?" })
        let dario = Friend(id: map.sender.accountID, handle: map.sender.handle ?? "", name: map.sender.name, conversationID: group.id)
        return (group.id, message, dario)
    }

    @Test func aReactionIsReportedAsItsEmoji() async throws {
        let engine = FakeEngine()
        let (group, message, dario) = try await hike(engine)
        let target = ReportTarget.reaction(
            conversationID: group, messageID: message.id, authorID: message.sender.accountID, reactor: dario, emoji: "❤️"
        )
        let model = ReportModel(target: target, engine: engine)
        await model.load()
        #expect(model.phase == .ready)
        let id = ReportedReactionID.make(messageID: message.id, authorID: message.sender.accountID, reactorID: dario.id, emoji: "❤️")
        #expect(model.selection.chosen == [id])
        let reaction = try #require(model.candidates.first { $0.id == id })
        #expect(reaction.reportFullText == "❤️" && reaction.sender.accountID == dario.id)
        #expect(model.person?.id == dario.id)
        model.category = .harassment
        model.alsoBlock = true
        await model.send()
        #expect(model.phase == .done(queued: false))
        let sent = try #require(engine.reports.first)
        #expect(sent.chosen == [id] && sent.reported == [dario.id])
        #expect(engine.blockedIDs == [dario.id])
    }

    /// A reaction this device keeps no envelope for, or changed since the card showed it: nothing
    /// to send, Block is the way.
    @Test func aReactionWithoutItsEnvelopeOffersBlock() async throws {
        let engine = FakeEngine()
        let (group, message, dario) = try await hike(engine)
        let nobody = Friend(id: "00000000-0000-7000-8000-00000000ffff", handle: "nobody", conversationID: group)
        let author = message.sender.accountID
        for (who, emoji) in [(nobody, "👍"), (dario, "👍")] {
            let model = ReportModel(
                target: .reaction(conversationID: group, messageID: message.id, authorID: author, reactor: who, emoji: emoji), engine: engine
            )
            await model.load()
            #expect(model.phase == .empty && model.person?.id == who.id)
        }
    }

    /// A group member's row: their latest message in the group starts chosen.
    @Test func aGroupMemberIsReportedFromTheGroup() async throws {
        let engine = FakeEngine()
        let (_, _, dario) = try await hike(engine)
        let model = ReportModel(target: .person(dario), engine: engine)
        await model.load()
        #expect(model.phase == .ready)
        let chosen = try #require(model.candidates.first { model.selection.isChosen($0.id) })
        #expect(chosen.text == "Who has the map?" && model.person?.id == dario.id)
    }

    @Test func reactionIDsRoundTrip() {
        let parts = ReportedReactionID.parse(ReportedReactionID.make(messageID: "AB-1", authorID: "EF-3", reactorID: "CD-2", emoji: "👩🏽‍🚀"))
        #expect(parts == ReportedReactionID.Parts(messageID: "ab-1", authorID: "ef-3", reactorID: "cd-2", emoji: "👩🏽‍🚀"))
        #expect(ReportedReactionID.parse("018f2f6e-0000-7000-8000-000000000001") == nil)
        #expect(ReportedReactionID.parse("reaction:a::c:x") == nil)
    }

    @Test func hiddenMessagesAreNeverChoicesNorContext() async throws {
        let engine = FakeEngine()
        let dm = try await ana(engine)
        let first = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await first.load()
        let hidden = try #require(first.candidates.last?.id)
        engine.service.setHidden(true, messageID: hidden, conversationID: dm.id)
        let thread = engine.thread(for: dm.id)
        for _ in 0..<200 where thread.messages.first(where: { $0.id == hidden })?.isHidden != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        // The sheet that was open lets it go; one opened now never lists it.
        #expect(first.hiddenNow.contains(hidden.lowercased()))
        first.dropHidden()
        #expect(!first.candidates.contains { $0.id == hidden } && !first.selection.context.contains(hidden))
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        #expect(!model.candidates.contains { $0.id == hidden })
        #expect(!model.selection.chosen.contains(hidden) && !model.selection.context.contains(hidden))
    }

    @Test func overTheLimitOffersBlock() async throws {
        let engine = FakeEngine()
        engine.failure = MessagesError.rateLimited(retryAfter: 3600)
        let dm = try await ana(engine)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        model.category = .harassment
        await model.send()
        #expect(model.phase == .limited)
        #expect(model.person?.handle == "ana")
        #expect(await model.block())
        #expect(engine.blockedIDs.count == 1)
    }

    /// Over the limit with "Also block" on: the report did not go, the block still does.
    @Test func overTheLimitStillBlocksWhenAsked() async throws {
        let engine = FakeEngine()
        engine.failure = MessagesError.rateLimited(retryAfter: 3600)
        let dm = try await ana(engine)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        model.category = .harassment
        model.alsoBlock = true
        await model.send()
        #expect(model.phase == .limited)
        #expect(engine.reports.isEmpty)
        #expect(engine.blockedIDs.count == 1 && model.blocked)
    }

    /// Over the limit, and the block asked with it fails: both are kept, and Block tries again.
    @Test func overTheLimitWithAFailedBlockKeepsBoth() async throws {
        let engine = FakeEngine()
        engine.failure = MessagesError.rateLimited(retryAfter: 3600)
        engine.blockFailure = MessagesError.offline
        let dm = try await ana(engine)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        model.category = .harassment
        model.alsoBlock = true
        await model.send()
        #expect(model.phase == .limited && model.blockFailed && !model.blocked)
        engine.blockFailure = nil
        #expect(await model.block())
        #expect(model.blocked && !model.blockFailed)
    }

    #if os(iOS)
    // MARK: Notifications (review M30)

    /// Before iOS has asked, the row says "Not set up", never "On", and Turn On asks.
    @Test func notificationsNotAskedSayNotSetUpAndAsk() async throws {
        var state = MessagesPrivacyModel.Notifications.notAsked
        var asked = 0
        let model = MessagesPrivacyModel(engine: FakeEngine(), notifications: { state }, ask: {
            asked += 1
            state = .on
        })
        await model.load()
        #expect(model.notificationsValue == "Not set up")
        await model.turnOnNotifications()
        #expect(asked == 1 && model.notifications == .on && model.notificationsValue == "On")
        // Asked once: Turn On does nothing more (the row opens Settings instead).
        await model.turnOnNotifications()
        #expect(asked == 1)
        #expect(PassportNotifications.rowValue(.notAsked) == "Not set up")
        #expect(PassportNotifications.rowValue(.on) == nil)
    }

    /// Read Receipts and Notifications show their values while the blocked list is still on its
    /// way (their rows were blank on the Duo while it was out, 2026-12-06).
    @Test func privacyValuesNeverWaitForTheBlockedList() async throws {
        let engine = FakeEngine()
        engine.holdsBlocked = true
        let model = MessagesPrivacyModel(engine: engine, notifications: { .notAsked })
        let loading = Task { await model.load() }
        for _ in 0..<100 where !(model.readReceiptsLoaded && model.notificationsLoaded) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.readReceiptsLoaded && model.notificationsLoaded, "the rows' values are in")
        #expect(!model.isLoaded, "the blocked list is still on its way")
        #expect(model.notificationsValue == "Not set up")
        loading.cancel()
        await loading.value
    }
    #endif

    @Test func aFailedSendCanBeSentAgain() async throws {
        let engine = FakeEngine()
        engine.failure = MessagesError.offline
        let dm = try await ana(engine)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        model.category = .spam
        await model.send()
        #expect(model.phase == .failed && model.canSend)
        engine.failure = nil
        await model.send()
        #expect(model.phase == .done(queued: false) && engine.reports.count == 1)
    }

    @Test func aFailedBlockKeepsTheReport() async throws {
        let engine = FakeEngine()
        engine.blockFailure = MessagesError.offline
        let dm = try await ana(engine)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        model.category = .threats
        model.alsoBlock = true
        await model.send()
        #expect(model.phase == .done(queued: false) && model.blockFailed && !model.blocked)
        engine.blockFailure = nil
        #expect(await model.block())
        #expect(engine.reports.count == 1 && !model.blockFailed)
    }

    @Test func aBanCallsTheNotice() async throws {
        let engine = FakeEngine()
        engine.failure = MessagesError.banned
        engine.rule = 6
        let dm = try await ana(engine)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        var noticed: Int?
        model.onBanned = { noticed = $0 }
        await model.load()
        model.category = .spam
        await model.send()
        #expect(noticed == 6)
    }

    /// The message menu's Report… shows only on a message the sheet can send (docs/state-rules.md,
    /// "Report… (message menu)"): never one that would open on "No messages to report."
    @Test func messageMenuOffersReportOnlyForAReportableMessage() {
        let engine = FakeEngine()
        let now = Date(timeIntervalSince1970: 100 * 24 * 3600)
        let ana = MessageItem.Sender(accountID: "a1", handle: "ana", isMe: false)
        let me = MessageItem.Sender(accountID: "me", handle: "me", isMe: true)
        func offers(_ sender: MessageItem.Sender, _ content: MessageItem.Content, daysAgo: Double = 1) -> Bool {
            let item = MessageItem(id: "m", conversationID: "c", sender: sender, sentAt: now.addingTimeInterval(-daysAgo * 24 * 3600), content: content)
            return engine.canReport(item, now: now)
        }
        #expect(offers(ana, .text("hi")))
        #expect(offers(ana, .text("hi"), daysAgo: 29.9))
        #expect(!offers(ana, .text("hi"), daysAgo: 30), "its evidence is kept 30 days")
        #expect(!offers(ana, .text("hi"), daysAgo: 45))
        #expect(!offers(me, .text("hi")), "never one's own")
        #expect(!offers(ana, .unsent))
        #expect(!offers(ana, .unreadable))
        #expect(!offers(ana, .unsupported))
    }

    /// A hidden message offers no Report…, even while its cover is lifted for a look: the sheet
    /// leaves it out (unhide it first to report it).
    @Test func aHiddenMessageOffersNoReport() async throws {
        let engine = FakeEngine()
        let dm = try await ana(engine)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        let item = try #require(model.candidates.last)
        #expect(engine.canReport(item))
        engine.service.setHidden(true, messageID: item.id, conversationID: dm.id)
        #expect(!engine.canReport(item), "a Hide set on this device counts at once")
    }

    /// report-gaps: a stranger from People Nearby, with no conversation, is reported by what their
    /// row showed (username and name), with no message; the report names them alone.
    @Test func aStrangerNearbyIsReportedByTheirProfile() async throws {
        let engine = FakeEngine()
        _ = try await ana(engine)
        let zed = Friend(id: "00000000-0000-7000-8000-00000000abcd", handle: "zed", name: "Zed Fake")
        let model = ReportModel(target: .nearby(zed), engine: engine)
        await model.load()
        #expect(model.phase == .ready)
        #expect(model.profile == ReportedProfile(handle: "zed", name: "Zed Fake"))
        #expect(model.selection.chosen.isEmpty && model.person?.id == zed.id)
        #expect(!model.canSend, "a reason first")
        model.category = .spam
        #expect(model.canSend)
        model.alsoBlock = true
        await model.send()
        #expect(model.phase == .done(queued: false))
        let sent = try #require(engine.reports.first)
        #expect(sent.profile == ReportedProfile(handle: "zed", name: "Zed Fake"))
        #expect(sent.reported == [zed.id] && sent.chosen.isEmpty && sent.conversation.isEmpty)
        #expect(engine.blockedIDs == [zed.id])
    }

    /// A person nearby with a conversation: their profile goes, and their latest message there
    /// starts chosen with it.
    @Test func aPersonNearbyWithAConversationSendsBoth() async throws {
        let engine = FakeEngine()
        let dm = try await ana(engine)
        let thread = engine.thread(for: dm.id)
        while !thread.isLoaded {
            await withCheckedContinuation { (loaded: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = thread.isLoaded } onChange: { loaded.resume() }
            }
        }
        let last = try #require(thread.messages.last { !$0.sender.isMe && $0.text != nil })
        let anaFriend = Friend(id: last.sender.accountID, handle: last.sender.handle ?? "ana", name: "Ana", conversationID: dm.id)
        let model = ReportModel(target: .nearby(anaFriend), engine: engine)
        await model.load()
        #expect(model.phase == .ready && model.profile != nil)
        #expect(model.selection.chosen == [last.id])
        // The profile is evidence enough: the message may be left out, and back in.
        model.toggle(last.id)
        #expect(model.selection.chosen.isEmpty && model.phase == .ready)
        model.toggle(last.id)
        #expect(model.selection.chosen == [last.id])
        model.category = .harassment
        await model.send()
        let sent = try #require(engine.reports.first)
        #expect(sent.profile?.handle == anaFriend.handle.lowercased() && sent.chosen == [last.id] && sent.reported == [anaFriend.id])
    }

    /// report-gaps: a group's new name or photo by someone else is a report's choice, as its line
    /// reads, but only when this device keeps its envelope; one's own line never is.
    @Test func aGroupLineIsReportableOnlyWithItsEnvelope() {
        let dario = MessageItem.Sender(accountID: "d", handle: "dario", name: "Dario", isMe: false)
        let me = MessageItem.Sender(accountID: "m", handle: "me", name: "Me", isMe: true)
        let now = Date()
        let rename = MessageItem(id: "R", conversationID: "g", sender: dario, sentAt: now, content: .notice(.renamed("Rude name")))
        let photo = MessageItem(id: "P", conversationID: "g", sender: dario, sentAt: now, content: .notice(.photoChanged(removed: false)))
        let older = MessageItem(id: "O", conversationID: "g", sender: dario, sentAt: now, content: .notice(.renamed("Before")))
        let mine = MessageItem(id: "M", conversationID: "g", sender: me, sentAt: now, content: .notice(.renamed("Mine")))
        let added = MessageItem(id: "A", conversationID: "g", sender: dario, sentAt: now, content: .notice(.added([me])))
        let list = ReportModel.reportable([rename, photo, older, mine, added], hidden: [], groupLines: ["R", "P", "M", "A"], now: now)
        #expect(list.map(\.id) == ["R", "P"])
        #expect(rename.reportFullText == "Dario named the group “Rude name”.")
        #expect(photo.reportFullText == "Dario changed the group photo.")
    }

    /// Plain Team's chat, with its hello (`welcome`) or without.
    private func plainTeam(_ engine: FakeEngine, hello: Bool) async -> String {
        let id = "0193f5a2-7c1e-7000-8000-00000000c0de", account = "04690d1f-e400-47e4-a59d-0fbe29efcd14"
        if hello {
            await engine.service.debugPreviewPlainTeamChat(
                conversationID: id, accountID: account, accountKey: "k", welcome: "Hey, this is Plain Team.", date: Date() - 60, asMessage: true
            )
        } else {
            await engine.service.debugPreviewPlainTeamChatStartedAgain(conversationID: id, accountID: account, accountKey: "k")
        }
        while !engine.conversations.contains(where: { $0.id == id }) {
            await withCheckedContinuation { (listed: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = engine.service.conversations } onChange: { listed.resume() }
            }
        }
        return id
    }

    /// team-report: a Plain Team chat with no hello said "No messages to report." with its answers
    /// on screen. The sheet lists them, the newest chosen, and sends what it lists and no more.
    @Test func plainTeamsAnswersAreReportedWithNoMessageInTheChat() async throws {
        let engine = FakeEngine()
        let chat = await plainTeam(engine, hello: false)
        let old = ReportedAnswer(id: "old", text: "Too old.", ai: true, shownAt: Date() - 31 * 24 * 3600, evidence: nil)
        let first = ReportedAnswer(id: "first", text: "Open More.", ai: true, shownAt: Date() - 20, evidence: Data([1]))
        let last = ReportedAnswer(id: "last", text: "Open Favorites.", ai: false, shownAt: Date() - 10, evidence: nil)
        engine.teamShown[chat] = [old, first, last]
        let model = ReportModel(target: .conversation(id: chat), engine: engine)
        await model.load()
        #expect(model.phase == .ready)
        #expect(model.candidates.map(\.id) == ["first", "last"] && model.candidates.map(\.reportFullText) == ["Open More.", "Open Favorites."])
        #expect(model.selection.chosen == ["last"] && model.person?.handle == "plain.team")
        // What the preview lists is what goes.
        #expect(model.sent.map(\.id) == ["first", "last"])
        model.category = .harassment
        await model.send()
        let sent = try #require(engine.reports.first)
        #expect(sent.chosen == ["last"] && sent.context == ["first"] && sent.answers == [first, last])
        #expect(sent.reported == ["04690d1f-e400-47e4-a59d-0fbe29efcd14"])
    }

    /// With the hello: it and the answers are one list, by time; Report… on an answer chooses it.
    @Test func plainTeamsHelloAndAnswersAreOneList() async throws {
        let engine = FakeEngine()
        let chat = await plainTeam(engine, hello: true)
        let answer = ReportedAnswer(id: "answer", text: "Open More.", ai: true, shownAt: Date() - 20, evidence: nil)
        engine.teamShown[chat] = [answer]
        let team = try #require(engine.conversations.first { $0.id == chat }?.peer)
        let item = answer.item(in: chat, from: team)
        #expect(engine.canReport(item), "its menu offers Report…")
        let model = ReportModel(target: .message(item), engine: engine)
        await model.load()
        #expect(model.candidates.map(\.reportFullText) == ["Hey, this is Plain Team.", "Open More."])
        #expect(model.selection.chosen == ["answer"])
    }

    /// Any other chat has none, whatever its messages.
    @Test func answersAreOnlyPlainTeams() async throws {
        let engine = FakeEngine()
        let dm = try await ana(engine)
        #expect(await engine.service.teamAnswers(in: dm.id).isEmpty)
        let model = ReportModel(target: .conversation(id: dm.id), engine: engine)
        await model.load()
        model.category = .spam
        await model.send()
        #expect(engine.reports.first?.answers.isEmpty == true)
    }

    @Test func aPersonWithNothingToReportIsEmpty() async throws {
        let engine = FakeEngine()
        _ = try await ana(engine)
        let model = ReportModel(target: .person(Friend(id: "nobody", handle: "zed")), engine: engine)
        await model.load()
        #expect(model.phase == .empty)
        #expect(model.person?.handle == "zed")
    }

    @Test func unblockLeavesAtOnceAndComesBackOnFailure() async throws {
        let engine = FakeEngine()
        try await engine.block(accountID: "x1")
        engine.extraBlocked = [Friend(id: "x1", handle: "zoe", isBlocked: true)]
        let model = BlockedPeopleModel(engine: engine)
        await model.load()
        #expect(model.people.map(\.handle) == ["zoe"])
        engine.failure = MessagesError.offline
        await model.unblock(model.people[0])
        #expect(model.people.map(\.handle) == ["zoe"] && model.failedUnblock == "x1")
        engine.failure = nil
        await model.unblock(model.people[0])
        #expect(model.people.isEmpty && model.failedUnblock == nil)
    }
}

/// The preview engine, with reports recorded and failures on demand.
@MainActor
private final class FakeEngine: MessagesSafetyEngine {
    struct Sent {
        let category: Int; let note: String; let reported: [String]; let chosen: [String]; let context: [String]
        var conversation = ""
        var profile: ReportedProfile?
        var answers: [ReportedAnswer] = []
    }

    let service = MessagesService.preview()
    var failure: MessagesError?
    var blockFailure: MessagesError?
    var rule: Int?
    var reports: [Sent] = []
    var blockedIDs: [String] = []
    var extraBlocked: [Friend] = []
    /// What Plain Team's chat shows from its help log, by conversation.
    var teamShown: [String: [ReportedAnswer]] = [:]
    func teamAnswers(in conversationID: String) async -> [ReportedAnswer] { teamShown[conversationID] ?? [] }

    var conversations: [ConversationSummary] { service.conversations }
    func thread(for conversationID: String) -> MessagesThread { service.thread(for: conversationID) }
    func block(accountID: String) async throws {
        if let blockFailure { throw blockFailure }
        blockedIDs.append(accountID)
    }
    func unblock(accountID: String) async throws {
        if let failure { throw failure }
        blockedIDs.removeAll { $0 == accountID }
        extraBlocked.removeAll { $0.id == accountID }
    }
    /// The blocked list is slow to come (the server): it waits until the caller is cancelled.
    var holdsBlocked = false
    func blockedPeople() async throws -> [Friend] {
        if holdsBlocked { try await Task.sleep(for: .seconds(60)) }
        return extraBlocked
    }
    func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64?, profile: ReportedProfile?, answers: [ReportedAnswer]
    ) async throws -> Bool {
        if let failure { throw failure }
        reports.append(Sent(
            category: category, note: note, reported: reportedAccountIDs, chosen: chosenMessageIDs, context: contextMessageIDs,
            conversation: conversationID, profile: profile, answers: answers
        ))
        return true
    }
    func readReceipts() async -> Bool { true }
    func setReadReceipts(_ on: Bool) async throws {}
    func banRule() async throws -> Int? { rule }
    func mediaHiddenAhead(in conversationID: String) -> Bool? { service.mediaHiddenAhead(in: conversationID) }
    func hiddenAheadIDs(in conversationID: String) -> Set<String> { service.hiddenAheadIDs(in: conversationID) }
    func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) async -> Date? {
        await service.reportableReaction(reaction, conversationID: conversationID)
    }
    func reportableNoticeIDs(in conversationID: String) async -> Set<String> {
        await service.reportableNoticeIDs(in: conversationID)
    }
}
