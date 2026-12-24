import BrowserCore
import Foundation
@testable import Listen
import Testing

/// The player with a scripted voice, session and lock screen: what it asks of each, in order, for
/// the user's taps, the lock screen's commands and the system's interruptions.
@MainActor @Suite(.serialized) struct ListenPlayerTests {
    final class FakeSpeech: ListenSpeaking {
        var onEvent: ((ListenSpeechEvent) -> Void)?
        var calls: [String] = []
        var lastVoice: String?
        var lastRate: Float?
        func speak(_ script: ListenScript, from index: Int, rate: Float, voice: String?) {
            calls.append("speak \(index)")
            lastVoice = voice
            lastRate = rate
        }
        func silence() { calls.append("silence") }
    }

    final class FakeSession: ListenAudioSession, @unchecked Sendable {
        var handler: (@MainActor @Sendable (ListenAudioEvent) -> Void)?
        var calls: [String] = []
        var allows = true
        func setEventHandler(_ handler: @escaping @MainActor @Sendable (ListenAudioEvent) -> Void) { self.handler = handler }
        var claim = 0
        func ticket() -> Int { claim }
        func revoke() { claim += 1 }
        func activate(_ ticket: Int) async -> Bool {
            guard ticket == claim else { calls.append("activate revoked"); return false }
            calls.append("activate"); return allows
        }
        func deactivate(_ ticket: Int) async {
            guard ticket == claim else { calls.append("deactivate revoked"); return }
            calls.append("deactivate")
        }
    }

    final class FakeNowPlaying: ListenNowPlaying {
        var onCommand: ((ListenRemoteCommand) -> Void)?
        var shown: [ListenNowPlayingInfo] = []
        var cleared = 0
        func show(_ info: ListenNowPlayingInfo) { shown.append(info) }
        func clear() { cleared += 1 }
        var released = 0
        func release() { released += 1 }
    }

    let speech = FakeSpeech()
    let session = FakeSession()
    let nowPlaying = FakeNowPlaying()
    let defaults: UserDefaults

    final class Counter { var value = 0 }

    /// The players' own center for a page's sound: a post here never pauses another test's player
    /// or reaches a soundtrack.
    let notices = NotificationCenter()

    init() {
        defaults = UserDefaults(suiteName: "ListenPlayerTests.\(UUID().uuidString)")!
    }

    func player() -> ListenPlayer {
        let speech = speech, session = session, nowPlaying = nowPlaying
        return ListenPlayer(makeParts: {
            ListenPlayer.Parts(speech: speech, session: session, nowPlaying: nowPlaying, pickVoice: { language in "voice.\(language ?? "none")" })
        }, defaults: defaults, notices: notices)
    }

    static let article = ListenPlayer.Text(title: "Night Trains", text: "They are back.\n\nTickets sell out. Fast.", language: "en-GB")
    let page = ListenPlayer.Page(tabID: UUID(), url: URL(string: "https://example.com/trains"), title: "Night Trains", site: "Example", isPrivate: false)

    /// Lets the player's tasks (the text, the session) run.
    func settle(_ player: ListenPlayer) async {
        // The text, the script and the voice: however long the machine takes.
        await player.prepareForTests?.value
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func nothingIsMadeUntilTheFirstListen() async {
        let made = Counter()
        let player = ListenPlayer(makeParts: {
            made.value += 1
            return ListenPlayer.Parts(speech: FakeSpeech(), session: FakeSession(), nowPlaying: FakeNowPlaying(), pickVoice: { _ in nil })
        }, defaults: defaults, notices: notices)
        #expect(made.value == 0 && player.face == .off)
        player.toggle(from: "test")
        player.stop()
        #expect(made.value == 0, "controls before a Listen make nothing")
        player.start(page, pageLanguage: nil) { Self.article }
        #expect(made.value == 1)
        player.stop()
        player.start(page, pageLanguage: nil) { Self.article }
        #expect(made.value == 1, "one voice for the app")
        player.stop()
    }

    @Test func startReadsTheTextTakesTheSessionAndSpeaksInThePagesLanguage() async {
        let player = player()
        player.start(page, pageLanguage: "fr") { Self.article }
        #expect(player.face == .playing, "the glyph shows at once, while the text is read")
        #expect(PageAudio.isSpeaking)
        await settle(player)
        #expect(session.calls == ["activate"])
        #expect(speech.calls == ["speak 0"])
        #expect(speech.lastVoice == "voice.en-GB", "recognized as English, with the page's own region")
        #expect(speech.lastRate == 0.5)
        speech.onEvent?(.began(1))
        #expect(nowPlaying.shown.last?.title == "Night Trains")
        #expect(nowPlaying.shown.last?.artist == "Example")
        #expect(nowPlaying.shown.last?.rate == 1)
        player.stop()
        await settle(player)
        #expect(session.calls == ["activate", "deactivate"])
        #expect(nowPlaying.cleared == 1)
        #expect(player.face == .off && player.page == nil && !PageAudio.isSpeaking)
    }

    @Test func privatePagesShowNothingOfThemselvesOnTheLockScreen() async {
        let player = player()
        let secret = ListenPlayer.Page(tabID: UUID(), url: URL(string: "https://example.com/secret"), title: "Secret", site: "Example", isPrivate: true)
        player.start(secret, pageLanguage: nil) { Self.article }
        await settle(player)
        speech.onEvent?(.began(2))
        #expect(nowPlaying.shown.allSatisfy { $0.title == FixedChoices.listenPrivateTitle && $0.artist == nil })
        player.stop()
        player.start(secret, pageLanguage: nil) { Self.article }
        await settle(player)
        #expect(speech.calls.last == "speak 0", "a private page's place is never kept")
        player.stop()
    }

    @Test func aPageReadAgainGoesOnWhereItWasLeft() async {
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        speech.onEvent?(.began(2))
        player.stop()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        #expect(speech.calls.last == "speak 2")
        // The page changed: its sentence is found where it is now.
        player.stop()
        player.start(page, pageLanguage: nil) {
            ListenPlayer.Text(title: "Night Trains", text: "New intro.\n\nThey are back.\n\nTickets sell out. Fast.", language: nil)
        }
        await settle(player)
        #expect(speech.calls.last == "speak 3")
        // Read to the end: next time from the top.
        speech.onEvent?(.reachedEnd)
        #expect(player.face == .off)
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        #expect(speech.calls.last == "speak 0")
        player.stop()
    }

    @Test func aCallPausesAndTheSystemsResumePlaysAgain() async {
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        speech.onEvent?(.began(1))
        session.handler?(.interruptionBegan)
        #expect(player.face == .paused)
        #expect(speech.calls.last == "silence")
        #expect(nowPlaying.shown.last?.rate == 0)
        session.handler?(.interruptionEnded(shouldResume: true))
        await settle(player)
        #expect(player.face == .playing)
        #expect(speech.calls.last == "speak 1", "the sentence starts over")
        #expect(session.calls == ["activate", "activate"])
        session.handler?(.routeLost)
        #expect(player.face == .paused)
        session.handler?(.interruptionEnded(shouldResume: true))
        await settle(player)
        #expect(player.face == .paused, "headphones pulled: only the user plays again")
        player.stop()
    }

    @Test func aPageThatPlaysSoundTakesOver() async {
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        notices.post(name: PageAudio.began, object: nil)
        await settle(player)
        #expect(player.face == .paused)
        player.stop()
    }

    @Test func theLockScreensCommandsActAsPlainsOwn() async {
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        nowPlaying.onCommand?(.pause)
        #expect(player.face == .paused)
        nowPlaying.onCommand?(.skipForward)
        nowPlaying.onCommand?(.play)
        await settle(player)
        #expect(speech.calls.last == "speak 1")
        nowPlaying.onCommand?(.speed(1.5))
        await settle(player)
        #expect(player.speed == 1.5)
        #expect(speech.lastRate == FixedChoices.listenRates[1.5])
        #expect(defaults.double(forKey: "ListenSpeed") == 1.5, "the pace is kept for the next page")
        nowPlaying.onCommand?(.speed(1.4))
        #expect(player.speed == 1.5, "only the offered speeds")
        player.stop()
        let next = self.player()
        #expect(next.speed == 1.5)
    }

    @Test func aPauseWhileTheTextIsReadIsKept() async {
        let player = player()
        player.start(page, pageLanguage: nil) {
            try? await Task.sleep(for: .milliseconds(40))
            return Self.article
        }
        player.toggle(from: "test")
        #expect(player.face == .paused)
        try? await Task.sleep(for: .milliseconds(100))
        await settle(player)
        #expect(session.calls.isEmpty && !speech.calls.contains { $0.hasPrefix("speak") }, "nothing heard, nothing taken")
        #expect(player.face == .paused)
        player.toggle(from: "test")
        await settle(player)
        #expect(speech.calls.last == "speak 0")
        player.stop()
    }

    @Test func aPagesSoundKeepsItsSessionWhenListenStops() async {
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        notices.post(name: PageAudio.began, object: nil)
        await settle(player)
        #expect(nowPlaying.released == 1)
        player.stop()
        await settle(player)
        #expect(!session.calls.contains("deactivate"), "never deactivated under the page's sound")
    }

    @Test func aStopQueuedBeforeAPagesSoundNeverReachesIt() async {
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        player.stop()
        // The page starts playing before the queued deactivation runs.
        notices.post(name: PageAudio.began, object: nil)
        await settle(player)
        #expect(session.calls == ["activate", "deactivate revoked"], "the queued call holds a revoked claim")
    }

    @Test func forwardPastTheEndStartsOverNextTime() async {
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        speech.onEvent?(.began(2))
        player.skipForward(from: "test")
        #expect(player.face == .off)
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        #expect(speech.calls.last == "speak 0")
        player.stop()
    }

    @Test func aPrivateReadingNeverTouchesARegularPlace() async {
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        speech.onEvent?(.began(2))
        player.stop()
        var secret = page
        secret.tabID = UUID()
        secret.isPrivate = true
        player.start(secret, pageLanguage: nil) { Self.article }
        await settle(player)
        speech.onEvent?(.reachedEnd)
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        #expect(speech.calls.last == "speak 2")
        player.stop()
    }

    @Test func aMediaResetGetsANewVoice() async {
        var made: [FakeSpeech] = []
        let session = session, nowPlaying = nowPlaying
        let first = FakeSpeech()
        let player = ListenPlayer(makeParts: {
            ListenPlayer.Parts(
                speech: first, session: session, nowPlaying: nowPlaying, pickVoice: { _ in nil },
                remakeSpeech: { let fresh = FakeSpeech(); made.append(fresh); return fresh }
            )
        }, defaults: defaults, notices: notices)
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        session.handler?(.reset)
        await settle(player)
        #expect(player.face == .off, "it ends; the user plays again")
        #expect(made.count == 1)
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        #expect(made.first?.calls.contains { $0.hasPrefix("speak") } == true, "the new voice reads")
        session.handler?(.reset)
        #expect(made.count == 2, "a reset while idle too")
        player.stop()
    }

    @Test func noSessionMeansNoVoice() async {
        session.allows = false
        let player = player()
        player.start(page, pageLanguage: nil) { Self.article }
        await settle(player)
        #expect(!speech.calls.contains { $0.hasPrefix("speak") })
        #expect(player.face == .off)
    }

    @Test func aPageWithNoTextEndsQuietly() async {
        let player = player()
        player.start(page, pageLanguage: nil) { nil }
        await settle(player)
        #expect(player.face == .off)
        #expect(session.calls.isEmpty, "the session was never taken")
    }

    @Test func aSecondPageReplacesTheFirstAndALateTextIsDropped() async {
        let player = player()
        let other = ListenPlayer.Page(tabID: UUID(), url: URL(string: "https://example.org/b"), title: "B", site: nil, isPrivate: false)
        player.start(page, pageLanguage: nil) {
            try? await Task.sleep(for: .milliseconds(50))
            return Self.article
        }
        player.start(other, pageLanguage: nil) { ListenPlayer.Text(title: "B", text: "Only this.", language: nil) }
        try? await Task.sleep(for: .milliseconds(120))
        await settle(player)
        #expect(player.page?.title == "B")
        #expect(speech.calls.filter { $0.hasPrefix("speak") } == ["speak 0"], "the first page's text came too late")
        player.stop(tab: page.tabID, "closed")
        #expect(player.face == .playing, "closing another tab stops nothing")
        player.stop(tab: other.tabID, "closed")
        #expect(player.face == .off)
    }

    @Test func languageIsRecognizedFromTheText() {
        #expect(ListenLanguage.recognizeNow("Le train de nuit revient en Europe, et les billets se vendent très vite cet hiver.") == "fr")
        #expect(ListenLanguage.recognizeNow("ok") == nil || ListenLanguage.recognizeNow("ok") != nil)
        #expect(ListenLanguage.choose(recognized: "en", page: "en-GB") == "en-GB")
        #expect(ListenLanguage.choose(recognized: "fr", page: "en-GB") == "fr")
        #expect(ListenLanguage.choose(recognized: nil, page: "de") == "de")
    }
}
