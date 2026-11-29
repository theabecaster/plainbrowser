import BrowserCore
import Chat
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct ScriptedChatTests {
    private let now = Date(timeIntervalSince1970: 1_795_910_400)

    private func chat() -> (ScriptedChat, FakeSleeper) {
        let sleeper = FakeSleeper()
        return (ScriptedChat(latency: .zero, liveDelay: .seconds(1), sleeper: sleeper, now: now), sleeper)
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

    @Test func hashesFollowTheContractVector() {
        #expect(ScriptedChat.urlHash(site: "example.com", pathKey: "/a")
            == "f7de61da927c03ffdf32302aa05056f2b23461a90e54ba8c45e967e6e1700727")
    }

    @Test func exampleSiteHasEveryKindOfThread() async throws {
        let (chat, sleeper) = chat()
        let room = try await answering(sleeper) { try await chat.siteRoom(site: ScriptedChat.Site.example) }
        #expect(room.state == .open)
        #expect(room.siteThread?.id == ScriptedChat.Thread.site)
        #expect(room.siteThread?.kind == .site)
        #expect(room.threads.map(\.id) == [ScriptedChat.Thread.pageA, ScriptedChat.Thread.locked])
        // The unlisted page is reachable by its page's hash only.
        let hashB = ScriptedChat.urlHash(site: ScriptedChat.Site.example, pathKey: ScriptedChat.PageKey.pageB)
        #expect(room.threadID(forURLHash: hashB) == ScriptedChat.Thread.pageB)
        #expect(!room.threads.contains { $0.id == ScriptedChat.Thread.pageB })
        let hashA = ScriptedChat.urlHash(site: ScriptedChat.Site.example, pathKey: ScriptedChat.PageKey.pageA)
        #expect(room.threadID(forURLHash: hashA) == ScriptedChat.Thread.pageA)

        let page = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.site) }
        #expect(page.messages.map(\.seq) == Array(1...7))
        #expect(page.messages.contains { $0.isDeleted && $0.body == nil })
        #expect(page.messages.contains { $0.isHidden && $0.body != nil })
        #expect(page.messages.contains { $0.author == nil && !$0.isDeleted })
        #expect(page.messages.contains { $0.replyTo == 1 })
        #expect(!page.hasMore)

        let locked = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.locked) }
        #expect(locked.thread.state == .locked)
    }

    @Test func otherSites() async throws {
        let (chat, sleeper) = chat()
        let quiet = try await answering(sleeper) { try await chat.siteRoom(site: ScriptedChat.Site.quiet) }
        #expect(quiet == ChatSiteRoom(site: ScriptedChat.Site.quiet, state: .open))
        let unknown = try await answering(sleeper) { try await chat.siteRoom(site: "never.example") }
        #expect(!unknown.hasThreads)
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
        let (chat, sleeper) = chat()
        let newest = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.long) }
        #expect(newest.messages.map(\.seq) == Array(71...120))
        #expect(newest.hasMore)
        let older = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.long, before: 71) }
        #expect(older.messages.map(\.seq) == Array(21...70))
        #expect(older.hasMore)
        let oldest = try await answering(sleeper) { try await chat.thread(id: ScriptedChat.Thread.long, before: 21) }
        #expect(oldest.messages.map(\.seq) == Array(1...20))
        #expect(!oldest.hasMore)
    }

    @Test func liveSendsCatchUpThenOneMessage() async throws {
        let (chat, sleeper) = chat()
        let recorder = LiveRecorder()
        let task = recorder.consume(chat.liveEvents(thread: ScriptedChat.Thread.site, after: 5))
        await eventually { recorder.events.count == 3 }
        #expect(recorder.events.first == .here(count: 2))
        #expect(recorder.messageSeqs == [6, 7])
        #expect(await sleeper.waitForPending(1) == [.seconds(1)])
        sleeper.advance()
        await eventually { recorder.messageSeqs == [6, 7, 8] }
        try #require(recorder.events.count >= 4)
        guard case .message(let live) = recorder.events[3] else {
            Issue.record("no live message")
            return
        }
        #expect(live.body == ScriptedChat.liveMessageBody)
        await eventually { recorder.events.count == 5 }
        #expect(!recorder.ended)
        task.cancel()
        await task.value
        await eventually { sleeper.pending.isEmpty }
    }

    @Test func privateTabsAreRefused() async {
        let (chat, _) = chat()
        await #expect(throws: ChatError.ineligible) { try await chat.siteRoom(site: ScriptedChat.Site.example, isPrivate: true) }
        let recorder = LiveRecorder()
        await recorder.consume(chat.liveEvents(thread: ScriptedChat.Thread.site, after: 0, isPrivate: true)).value
        #expect(recorder.error == .ineligible)
    }
}
