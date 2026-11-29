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
        let recorder = LiveRecorder()
        var reading: Task<Void, Never>?
        try await chat.withSubscription(thread: ScriptedChat.Thread.site) { subscription in
            reading = recorder.consume(subscription.events)
            await until { recorder.events == [.connected, .here(count: 2)] }
            subscription.caughtUp(through: 7)
            await sleeper.waitForPending([.seconds(1)])
            sleeper.advance()
            await until { recorder.events.count == 4 && sleeper.pending == [.seconds(3_600)] }
        }
        await reading?.value
        guard case .message(let live) = recorder.events[2] else {
            Issue.record("no live message")
            return
        }
        #expect(live.seq == 8)
        #expect(live.body == ScriptedChat.liveMessageBody)
        #expect(recorder.events[3] == .here(count: 3))
        #expect(!recorder.events.contains(.resync))
        #expect(sleeper.pending.isEmpty)
    }

    /// Review round 2: one scripted server behind reads and live connections.
    @Test func aLiveMessageIsInTheNextReadAndNotSentAgain() async throws {
        let (chat, sleeper) = scripted()
        let id = ScriptedChat.Thread.site
        try await chat.withSubscription(thread: id) { subscription in
            var seen = 0
            for try await event in subscription.events {
                if event == .here(count: 2) {
                    await sleeper.waitForPending([.seconds(1)])
                    sleeper.advance()
                }
                if case .message = event { seen += 1 }
                if event == .here(count: 3) { break }
            }
            #expect(seen == 1)
        }
        let reloaded = try await answering(sleeper) { try await chat.thread(id: id) }
        #expect(reloaded.messages.last?.seq == 8)
        #expect(reloaded.messages.last?.body == ScriptedChat.liveMessageBody)
        let room = try await answering(sleeper) { try await chat.siteRoom(site: ScriptedChat.Site.example) }
        #expect(room.siteThread?.messageCount == 8)

        // Reconnecting: .connected, the people here, and no repeat of message 8.
        let recorder = LiveRecorder()
        var reading: Task<Void, Never>?
        try await chat.withSubscription(thread: id) { subscription in
            reading = recorder.consume(subscription.events)
            await until { recorder.events.count == 2 && sleeper.pending == [.seconds(3_600)] }
        }
        await reading?.value
        #expect(recorder.events == [.connected, .here(count: 2)])
    }

    @Test func lockedThreadGetsNoLiveMessage() async throws {
        let (chat, sleeper) = scripted()
        let recorder = LiveRecorder()
        var reading: Task<Void, Never>?
        try await chat.withSubscription(thread: ScriptedChat.Thread.locked) { subscription in
            reading = recorder.consume(subscription.events)
            await until { recorder.events == [.connected, .here(count: 2)] && sleeper.pending == [.seconds(3_600)] }
        }
        await reading?.value
        #expect(recorder.messageSeqs.isEmpty)
    }

    @Test func removedAndUnknownThreadsFail() async throws {
        let (chat, _) = scripted()
        let removed = LiveRecorder()
        try await chat.withSubscription(thread: ScriptedChat.Thread.removed) { await removed.read($0.events) }
        #expect(removed.outcome == .failed(.removed))
        let unknown = LiveRecorder()
        try await chat.withSubscription(thread: "unknown001") { await unknown.read($0.events) }
        #expect(unknown.outcome == .failed(.notFound))
    }

    @Test func privateTabsAndOddSitesAreRefused() async throws {
        let (chat, _) = scripted()
        await #expect(throws: ChatError.ineligible) { try await chat.siteRoom(site: ScriptedChat.Site.example, isPrivate: true) }
        await #expect(throws: ChatError.ineligible) { try await chat.siteRoom(site: "github.com/owner/repo") }
        let recorder = LiveRecorder()
        try await chat.withSubscription(thread: ScriptedChat.Thread.site, isPrivate: true) { await recorder.read($0.events) }
        #expect(recorder.outcome == .failed(.ineligible))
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
                    let decoded = try ChatWire.threadPage(from: WireEncoder.page(page), id: id, before: before, limit: limit)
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
        let scriptedEvents = LiveRecorder()
        var reading: Task<Void, Never>?
        try await chat.withSubscription(thread: id) { subscription in
            reading = scriptedEvents.consume(subscription.events)
            await until { scriptedEvents.events.count == 2 && sleeper.pending.count == 1 }
            subscription.caughtUp(through: page.messages.last?.seq ?? 0)
            sleeper.advance(.seconds(1))
            await sleeper.waitForPending([.seconds(3_600)])
            await until { scriptedEvents.events.count == (id == ScriptedChat.Thread.locked ? 2 : 4) }
        }
        await reading?.value

        // The same frames through the production connection.
        let frames = scriptedEvents.events.compactMap(WireEncoder.frame)
        let socket = FakeSocket()
        let real = ChatLive(connector: FakeConnector([.open(socket)]), baseURL: testBase, sleeper: FakeSleeper())
        let realEvents = try await watch(real, thread: id) { subscription, recorder in
            await until { recorder.events == [.connected] }
            subscription.caughtUp(through: page.messages.last?.seq ?? 0)
            for frame in frames { socket.push(frame) }
            await until { recorder.events.count == scriptedEvents.events.count }
        }
        #expect(realEvents.events == scriptedEvents.events)
    }
}
#endif
