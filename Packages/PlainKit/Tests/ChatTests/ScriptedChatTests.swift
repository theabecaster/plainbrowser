// ScriptedChat exists in Debug builds only (review finding 12).
#if DEBUG
import BrowserCore
@testable import Chat
import Foundation
import Testing

private let fixedNow = Date(timeIntervalSince1970: 1_795_910_400)

private func scripted() -> (ScriptedChat, FakeSleeper) {
    let sleeper = FakeSleeper()
    return (ScriptedChat(latency: .zero, liveDelay: .seconds(1), sleeper: sleeper, now: fixedNow), sleeper)
}

/// Runs `body` while advancing every wait the stand-in starts.
private func answering<T: Sendable>(_ sleeper: FakeSleeper, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let task = Task { try await body() }
    let pump = Task {
        while !Task.isCancelled {
            sleeper.advance()
            await Task.yield()
        }
    }
    defer { pump.cancel() }
    return try await task.value
}

private let allSites = [ScriptedChat.Site.example, ScriptedChat.Site.long, ScriptedChat.Site.quiet, ScriptedChat.Site.blocked]
private let allThreads = [
    ScriptedChat.Thread.site, ScriptedChat.Thread.pageA, ScriptedChat.Thread.pageB, ScriptedChat.Thread.locked,
    ScriptedChat.Thread.long,
]

@Suite(.timeLimit(.minutes(1))) struct ScriptedChatTests {
    @Test func hashesFollowTheContractVector() {
        #expect(ScriptedChat.urlHash(site: "example.com", pathKey: "/a")
            == "f7de61da927c03ffdf32302aa05056f2b23461a90e54ba8c45e967e6e1700727")
    }

    @Test func exampleSiteHasEveryKindOfThread() async throws {
        let (chat, sleeper) = scripted()
        let room = try await answering(sleeper) { try await chat.siteRoom(site: ScriptedChat.Site.example) }
        #expect(room.state == .open)
        #expect(room.siteThread?.id == ScriptedChat.Thread.site)
        #expect(room.siteThread?.kind == .site)
        #expect(room.threads.map(\.id) == [ScriptedChat.Thread.pageA, ScriptedChat.Thread.locked])
        let hashB = ScriptedChat.urlHash(site: ScriptedChat.Site.example, pathKey: ScriptedChat.PageKey.pageB)
        #expect(room.threadID(forURLHash: hashB) == ScriptedChat.Thread.pageB)
        #expect(!room.threads.contains { $0.id == ScriptedChat.Thread.pageB })

        let page = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.site) }
        #expect(page.messages.map(\.seq) == Array(1...7))
        #expect(page.messages.contains { $0.isDeleted && $0.body == nil && $0.author == nil })
        #expect(page.messages.contains { $0.isHidden && $0.body != nil })
        #expect(page.messages.contains { $0.author == nil && !$0.isDeleted })
        #expect(page.messages.contains { $0.replyTo == 1 })
        #expect(!page.hasMore)

        let locked = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.locked) }
        #expect(locked.thread.state == .locked)
    }

    @Test func otherSites() async throws {
        let (chat, sleeper) = scripted()
        let quiet = try await answering(sleeper) { try await chat.siteRoom(site: ScriptedChat.Site.quiet) }
        #expect(quiet == ChatSiteRoom(site: ScriptedChat.Site.quiet, state: .open))
        let blocked = try await answering(sleeper) { try await chat.siteRoom(site: ScriptedChat.Site.blocked) }
        #expect(blocked.state == .blocked)
        await #expect(throws: ChatError.unavailable) {
            try await answering(sleeper) { try await chat.siteRoom(site: ScriptedChat.Site.broken) }
        }
        await #expect(throws: ChatError.removed) {
            try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.removed) }
        }
        await #expect(throws: ChatError.notFound) {
            try await answering(sleeper) { try await chat.thread(id: "unknown001") }
        }
    }

    @Test func longThreadPagesBack() async throws {
        let (chat, sleeper) = scripted()
        let newest = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.long) }
        #expect(newest.messages.map(\.seq) == Array(71...120))
        #expect(newest.hasMore)
        let older = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.long, before: 71) }
        #expect(older.messages.map(\.seq) == Array(21...70))
        let oldest = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.long, before: 21) }
        #expect(oldest.messages.map(\.seq) == Array(1...20))
        #expect(!oldest.hasMore)
    }

    @Test func liveFollowsTheContract() async throws {
        let (chat, sleeper) = scripted()
        let subscription = chat.subscribe(thread: ScriptedChat.Thread.site)
        let recorder = LiveRecorder()
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events == [.connected, .here(count: 2)] }
        subscription.caughtUp(through: 7)
        await sleeper.waitForPending(equal: [.seconds(1)])
        sleeper.advance()
        await eventually { recorder.events.count == 4 }
        guard case .message(let live) = recorder.events[2] else {
            Issue.record("no live message")
            return
        }
        #expect(live.seq == 8)
        #expect(live.body == ScriptedChat.liveMessageBody)
        #expect(recorder.events[3] == .here(count: 3))
        #expect(!recorder.events.contains(.resync))
        await subscription.cancel()
        await reading.value
        #expect(sleeper.pending.isEmpty)
    }

    /// Review finding 11: a locked thread takes no new message.
    @Test func lockedThreadGetsNoLiveMessage() async throws {
        let (chat, sleeper) = scripted()
        let subscription = chat.subscribe(thread: ScriptedChat.Thread.locked)
        let recorder = LiveRecorder()
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events == [.connected, .here(count: 2)] }
        await sleeper.waitForPending(equal: [.seconds(3_600)])
        #expect(recorder.messageSeqs.isEmpty)
        await subscription.cancel()
        await reading.value
    }

    @Test func removedAndUnknownThreadsFail() async {
        let (chat, _) = scripted()
        let removed = LiveRecorder()
        await removed.consume(chat.subscribe(thread: ScriptedChat.Thread.removed).events).value
        #expect(removed.error == .removed)
        let unknown = LiveRecorder()
        await unknown.consume(chat.subscribe(thread: "unknown001").events).value
        #expect(unknown.error == .notFound)
    }

    @Test func privateTabsAreRefused() async {
        let (chat, _) = scripted()
        await #expect(throws: ChatError.ineligible) { try await chat.siteRoom(site: ScriptedChat.Site.example, isPrivate: true) }
        let recorder = LiveRecorder()
        await recorder.consume(chat.subscribe(thread: ScriptedChat.Thread.site, isPrivate: true).events).value
        #expect(recorder.error == .ineligible)
    }
}

/// Review finding 11: the stand-in says only what the real server can say. Its answers are
/// written back as the contract's JSON and read through the production decoder and live
/// connection, which must give the same values.
@Suite(.timeLimit(.minutes(1))) struct ScriptedConformanceTests {
    @Test func everyIDIsAContractID() {
        for id in allThreads + [ScriptedChat.Thread.removed] {
            #expect(ChatWire.isThreadID(id), "\(id)")
        }
    }

    @Test func roomsReadBackThroughTheRealDecoder() async throws {
        let (chat, sleeper) = scripted()
        for site in allSites + ["never.example"] {
            let room = try await answering(sleeper) { try await chat.siteRoom(site: site) }
            #expect(try ChatWire.siteRoom(from: WireEncoder.room(room), requestedSite: site) == room, "\(site)")
        }
    }

    @Test func pagesReadBackThroughTheRealDecoder() async throws {
        let (chat, sleeper) = scripted()
        for id in allThreads {
            for before in [nil, 2, 50, 71] as [Int?] {
                for limit in [1, 20, 50] {
                    let page = try await answering(sleeper) { try await chat.thread(id: id, before: before, limit: limit, isPrivate: false) }
                    #expect(page.messages.allSatisfy(ChatWire.isValid))
                    let decoded = try ChatWire.threadPage(from: WireEncoder.page(page), before: before, limit: limit)
                    #expect(decoded == page, "\(id) before \(String(describing: before)) limit \(limit)")
                }
            }
        }
    }

    @Test(arguments: [ScriptedChat.Thread.site, ScriptedChat.Thread.locked, ScriptedChat.Thread.long])
    func liveEventsReadBackThroughTheRealConnection(id: String) async throws {
        // What the stand-in sends, with the screen caught up on the newest page.
        let (chat, sleeper) = scripted()
        let page = try await answering(sleeper) { try await chat.thread(id: id) }
        let subscription = chat.subscribe(thread: id)
        let scriptedEvents = LiveRecorder()
        let reading = scriptedEvents.consume(subscription.events)
        await eventually { scriptedEvents.events.count == 2 }
        subscription.caughtUp(through: page.messages.last?.seq ?? 0)
        await eventually { sleeper.pending.count == 1 }
        sleeper.advance(.seconds(1))
        await sleeper.waitForPending(equal: [.seconds(3_600)])
        await subscription.cancel()
        await reading.value

        // The same frames through the production connection.
        let frames = scriptedEvents.events.compactMap(WireEncoder.frame)
        let socket = FakeSocket()
        let real = ChatLive(connector: FakeConnector([.open(socket)]), baseURL: testBase, sleeper: FakeSleeper()).subscribe(thread: id)
        let realEvents = LiveRecorder()
        let realReading = realEvents.consume(real.events)
        await eventually { realEvents.events == [.connected] }
        real.caughtUp(through: page.messages.last?.seq ?? 0)
        for frame in frames { socket.push(frame) }
        await eventually { realEvents.events.count == scriptedEvents.events.count }
        #expect(realEvents.events == scriptedEvents.events)
        await real.cancel()
        await realReading.value
    }
}
#endif
