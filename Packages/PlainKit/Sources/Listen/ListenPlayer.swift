import BrowserCore
import Foundation
import os
import PerfSignposts

/// Listen to Page (docs/decisions.md, "Listen to Page"): one voice for the whole app, reading one
/// page at a time. The shell starts it with the page's text and shows its state; the voice, the
/// audio session and the lock screen are made on the first Listen and never before, so a launch
/// and every page that is never listened to pay nothing.
///
/// `ListenRules` decides; this type runs its commands and turns the voice's, the session's and
/// the lock screen's reports into its events. Every change posts `didChange` (each window's
/// chrome follows it).
@MainActor public final class ListenPlayer {
    public static let didChange = Notification.Name("PlainListenDidChange")

    /// The app's one player, made on first use (the first Listen). Making it makes nothing else.
    public static var shared: ListenPlayer {
        if let made { return made }
        let player = ListenPlayer()
        made = player
        return player
    }

    /// The player if a Listen ever started: the chrome reads it without making one.
    public static var ifMade: ListenPlayer? { made }
    private static var made: ListenPlayer?

    /// The page being read, as the chrome and the lock screen name it.
    public struct Page: Sendable, Equatable {
        public var tabID: UUID
        public var url: URL?
        public var title: String
        /// The site's name ("The Verge", else the host), the lock screen's second line.
        public var site: String?
        /// Private: the lock screen says only "Private Page", and its place is never remembered.
        public var isPrivate: Bool

        public init(tabID: UUID, url: URL?, title: String, site: String?, isPrivate: Bool) {
            self.tabID = tabID
            self.url = url
            self.title = title
            self.site = site
            self.isPrivate = isPrivate
        }
    }

    /// The text to read, from the page.
    public struct Text: Sendable, Equatable {
        public var title: String?
        public var text: String
        /// The page's language as it says it (`<html lang>`), if it does.
        public var language: String?

        public init(title: String?, text: String, language: String?) {
            self.title = title
            self.text = text
            self.language = language
        }
    }

    struct Parts {
        var speech: any ListenSpeaking
        var session: any ListenAudioSession
        var nowPlaying: any ListenNowPlaying
        /// The voice for a language (`SystemVoices.pick`).
        var pickVoice: @Sendable (String?) async -> String?
        /// A new voice after the system's media services were reset (the old synthesizer is
        /// dead); nil keeps the one there is.
        var remakeSpeech: (@MainActor () -> any ListenSpeaking)? = nil
    }

    private let makeParts: @MainActor () -> Parts
    private var parts: Parts?
    private let defaults: UserDefaults
    private static let speedKey = "ListenSpeed"

    private var rules: ListenRules
    public private(set) var page: Page?
    private var voice: String?
    /// Bumped by every Listen: a page's text that arrives after another Listen is dropped.
    private var session = 0
    private var prepare: Task<Void, Never>?
    private var startInterval: OSSignpostIntervalState?
    /// The audio session's calls, one after another in the order they were made.
    private var sessionChain: Task<Bool, Never>?
    /// Bumped by every speak and silence: a speak waiting for the session is dropped when a
    /// newer one (or a silence) came meanwhile.
    private var speakGeneration = 0
    private var observers: [any NSObjectProtocol] = []
    /// Where each page was left, newest last (regular pages only, this launch only).
    private var places: [(url: URL, index: Int, text: String)] = []

    /// The state the chrome shows.
    public var face: ListenFace {
        switch rules.phase {
        case .idle: .off
        case .preparing: rules.pendingPause == nil ? .playing : .paused
        case .playing: .playing
        case .paused: .paused
        }
    }

    public var speed: Double { rules.speed }
    public var isActive: Bool { rules.isActive }

    public convenience init() {
        self.init(makeParts: Self.systemParts, defaults: TestIsolation.defaults)
    }

    /// Where a page's sound (`PageAudio.began`) is heard and Listen's own is posted: `.default` in
    /// the app, a test's own center, so a test's page sound never pauses another test's player.
    private let notices: NotificationCenter

    init(makeParts: @escaping @MainActor () -> Parts, defaults: UserDefaults, notices: NotificationCenter = .default) {
        self.makeParts = makeParts
        self.defaults = defaults
        self.notices = notices
        rules = ListenRules(speed: defaults.object(forKey: Self.speedKey) as? Double ?? FixedChoices.listenDefaultSpeed)
    }

    /// The system's voice, session and lock screen; in a UI test or capture
    /// (`TestIsolation`, `-PlainTestListen`), a silent voice that keeps the real timing.
    private static func systemParts() -> Parts {
        let arguments = ProcessInfo.processInfo.arguments
        if TestIsolation.mode(for: arguments) != .off || arguments.contains("-PlainTestListen") {
            return Parts(speech: ScriptedSpeech(), session: SilentListenSession(), nowPlaying: SilentNowPlaying(), pickVoice: { _ in nil })
        }
        return Parts(
            speech: SystemSpeech(), session: SystemListenSession(), nowPlaying: SystemNowPlaying(),
            pickVoice: { language in await SystemVoices.pick(language: language) },
            remakeSpeech: { SystemSpeech() }
        )
    }

    // MARK: Starting and stopping

    /// Reads `page` aloud: `read` gets its text (on the main thread; its heavy work off it), then
    /// the text is cut into sentences and the voice is picked off the main thread. A page read
    /// before in this launch goes on where it was left. Another page being read stops first.
    public func start(_ page: Page, pageLanguage: String?, read: @escaping @MainActor () async -> Text?) {
        let parts = connect()
        if rules.isActive, let old = self.page {
            remember(old)
            Signposts.signposter.emitEvent(Signposts.listenEnd, "replaced")
        }
        endStartInterval("replaced")
        session += 1
        let token = session
        self.page = page
        startInterval = Signposts.signposter.beginInterval(Signposts.listenStart)
        apply(rules.handle(.request))
        prepare?.cancel()
        let place = page.isPrivate ? nil : page.url.flatMap { url in places.last { $0.url == url } }
        prepare = Task { [weak self] in
            let text = await read()
            guard let self, session == token, !Task.isCancelled else { return }
            guard let text else {
                endStartInterval("empty")
                Signposts.signposter.emitEvent(Signposts.listenEnd, "empty")
                return apply(rules.handle(.prepareFailed))
            }
            let prepared = await Self.prepare(text, pageLanguage: pageLanguage, place: place.map { ($0.index, $0.text) }, pickVoice: parts.pickVoice)
            guard session == token, !Task.isCancelled else { return }
            voice = prepared.voice
            if prepared.script.isEmpty {
                endStartInterval("empty")
                Signposts.signposter.emitEvent(Signposts.listenEnd, "empty")
            }
            apply(rules.handle(.prepared(prepared.script, at: prepared.start)))
        }
    }

    /// The script, the place to start and the voice, worked out off the main thread.
    @concurrent private static func prepare(
        _ text: Text, pageLanguage: String?, place: (index: Int, text: String)?, pickVoice: @Sendable (String?) async -> String?
    ) async -> (script: ListenScript, start: Int, voice: String?) {
        let script = ListenScript(title: text.title, text: text.text)
        var start = 0
        if let place {
            if script.sentences.indices.contains(place.index), script.sentences[place.index].text == place.text {
                start = place.index
            } else if let found = script.sentences.firstIndex(where: { $0.text == place.text }) {
                start = found
            }
        }
        let recognized = ListenLanguage.recognizeNow(text.text)
        let language = ListenLanguage.choose(recognized: recognized, page: text.language ?? pageLanguage)
        return (script, start, await pickVoice(language))
    }

    /// Stops reading. `reason` names why, for the signpost (stopped, closed, navigated).
    public func stop(_ reason: String = "stopped") {
        guard rules.isActive else { return }
        if let page { remember(page) }
        endStartInterval("stopped")
        Signposts.signposter.emitEvent(Signposts.listenEnd, "\(reason, privacy: .public)")
        prepare?.cancel()
        prepare = nil
        apply(rules.handle(.stop))
    }

    /// Stops only if `tabID`'s page is the one being read.
    public func stop(tab tabID: UUID, _ reason: String) {
        guard page?.tabID == tabID else { return }
        stop(reason)
    }

    // MARK: Controls (Plain's own, and the lock screen's)

    public func toggle(from source: String) { control(.toggle, "toggle", source) }
    public func skipForward(from source: String) { control(.skipForward, "forward", source) }
    public func skipBack(from source: String) { control(.skipBack, "back", source) }

    public func setSpeed(_ speed: Double, from source: String) {
        guard FixedChoices.listenSpeeds.contains(speed) else { return }
        defaults.set(speed, forKey: Self.speedKey)
        control(.setSpeed(speed), "speed", source)
    }

    private func control(_ event: ListenRules.Event, _ name: String, _ source: String) {
        Signposts.signposter.emitEvent(Signposts.listenControl, "\(name, privacy: .public) \(source, privacy: .public)")
        let wasActive = rules.isActive
        let ended = page
        apply(rules.handle(event))
        // Forward past the last paragraph ends it: next time from the top.
        if wasActive, !rules.isActive {
            forgetPlace(of: ended)
            finished("finished")
        }
    }

    // MARK: Running the rules' commands

    private func connect() -> Parts {
        if let parts { return parts }
        let parts = makeParts()
        self.parts = parts
        connectSpeech(parts.speech)
        parts.session.setEventHandler { [weak self] event in self?.audioEvent(event) }
        parts.nowPlaying.onCommand = { [weak self] command in self?.remote(command) }
        observers.append(notices.addObserver(forName: PageAudio.began, object: nil, queue: .main) { [weak self] note in
            // Listen's own post (it took the session) is not a page's sound.
            guard note.object == nil else { return }
            MainActor.assumeIsolated {
                // Even after Listen ended: a deactivation still queued must not reach the page's sound.
                self?.parts?.session.revoke()
                self?.audioEvent(nil)
            }
        })
        return parts
    }

    private func connectSpeech(_ speech: any ListenSpeaking) {
        speech.onEvent = { [weak self] event in self?.speechEvent(event) }
    }

    private func apply(_ commands: [ListenRules.Command]) {
        guard let parts else { return }
        for command in commands {
            switch command {
            case .activateSession:
                let previous = sessionChain
                let session = parts.session
                // The claim is taken now: a page's sound that comes before the call runs voids it.
                let ticket = session.ticket()
                sessionChain = Task {
                    _ = await previous?.value
                    return await session.activate(ticket)
                }
                // A soundtrack running (Passport's sign-up) goes silent.
                PageAudio.isSpeaking = true
                notices.post(name: PageAudio.began, object: self)
            case .deactivateSession:
                let previous = sessionChain
                let session = parts.session
                let ticket = session.ticket()
                sessionChain = Task {
                    _ = await previous?.value
                    await session.deactivate(ticket)
                    return false
                }
            case let .speak(from, speed):
                speakGeneration += 1
                let generation = speakGeneration
                let ready = sessionChain
                Task { [weak self] in
                    let active = await ready?.value ?? true
                    guard let self, generation == speakGeneration, let script = rules.script else { return }
                    guard active else {
                        endStartInterval("failed")
                        finished("failed")
                        return apply(rules.handle(.failed))
                    }
                    parts.speech.speak(script, from: from, rate: Self.rate(for: speed), voice: voice)
                }
            case .silence:
                speakGeneration += 1
                parts.speech.silence()
            case .publish:
                publish()
            case .clearNowPlaying:
                parts.nowPlaying.clear()
            case .releaseSession:
                parts.session.revoke()
                parts.nowPlaying.release()
            }
        }
    }

    static func rate(for speed: Double) -> Float {
        FixedChoices.listenRates[speed] ?? FixedChoices.listenRates[FixedChoices.listenDefaultSpeed] ?? 0.5
    }

    private func speechEvent(_ event: ListenSpeechEvent) {
        switch event {
        case let .began(index):
            if rules.phase == .playing { endStartInterval("spoken") }
            apply(rules.handle(.began(index)))
        case .reachedEnd:
            guard rules.phase == .playing else { return }
            forgetPlace(of: page)
            finished("finished")
            apply(rules.handle(.reachedEnd))
        case .failed:
            finished("failed")
            apply(rules.handle(.failed))
        }
    }

    /// The session's reports; nil is a page that began to play sound.
    private func audioEvent(_ event: ListenAudioEvent?) {
        let ruleEvent: ListenRules.Event
        let name: String
        switch event {
        case .interruptionBegan: (ruleEvent, name) = (.interruptionBegan, "interrupted")
        case let .interruptionEnded(shouldResume): (ruleEvent, name) = (.interruptionEnded(shouldResume: shouldResume), "resumed")
        case .routeLost: (ruleEvent, name) = (.routeLost, "routeLost")
        case .reset: (ruleEvent, name) = (.failed, "reset")
        case nil: (ruleEvent, name) = (.pageAudioBegan, "pageAudio")
        }
        if event == .reset { remakeSpeech() }
        guard rules.isActive else { return }
        Signposts.signposter.emitEvent(Signposts.listenAudio, "\(name, privacy: .public)")
        apply(rules.handle(ruleEvent))
        if !rules.isActive { finished("failed") }
    }

    /// The media services restarted: every audio object made before is dead. The next sentence
    /// goes to a new synthesizer; what was reading ends, and plays again only when the user asks.
    private func remakeSpeech() {
        guard var parts, let make = parts.remakeSpeech else { return }
        parts.speech.onEvent = nil
        parts.speech = make()
        connectSpeech(parts.speech)
        self.parts = parts
    }

    private func remote(_ command: ListenRemoteCommand) {
        switch command {
        case .play: control(.play, "play", "remote")
        case .pause: control(.pause, "pause", "remote")
        case .toggle: toggle(from: "remote")
        case .skipForward: skipForward(from: "remote")
        case .skipBack: skipBack(from: "remote")
        case let .speed(value): setSpeed(value, from: "remote")
        }
    }

    /// Ended by itself (the last sentence, a failure): the signpost, and nothing kept of the page
    /// on screen.
    private func finished(_ reason: String) {
        Signposts.signposter.emitEvent(Signposts.listenEnd, "\(reason, privacy: .public)")
    }

    private func endStartInterval(_ outcome: String) {
        guard let state = startInterval else { return }
        startInterval = nil
        Signposts.signposter.endInterval(Signposts.listenStart, state, "\(outcome, privacy: .public)")
    }

    private func publish() {
        PageAudio.isSpeaking = rules.isActive
        if !rules.isActive { page = nil }
        if let page, let script = rules.script, rules.holdsSession {
            if !page.isPrivate { remember(page) }
            let times = script.estimatedTimes(at: rules.index)
            parts?.nowPlaying.show(ListenNowPlayingInfo(
                title: page.isPrivate ? FixedChoices.listenPrivateTitle : page.title,
                artist: page.isPrivate ? nil : page.site,
                elapsed: times.elapsed, duration: times.duration,
                rate: rules.phase == .playing ? rules.speed : 0, speed: rules.speed
            ))
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// A page read to its end starts from the top next time. A private page never had a place,
    /// and must not take a regular one at the same address with it.
    private func forgetPlace(of page: Page?) {
        guard let page, !page.isPrivate, let url = page.url else { return }
        places.removeAll { $0.url == url }
    }

    /// Keeps where `page` is (regular pages, the newest `FixedChoices.listenRememberedPages`).
    private func remember(_ page: Page) {
        guard !page.isPrivate, let url = page.url, let script = rules.script,
              script.sentences.indices.contains(rules.index) else { return }
        places.removeAll { $0.url == url }
        places.append((url, rules.index, script.sentences[rules.index].text))
        if places.count > FixedChoices.listenRememberedPages { places.removeFirst(places.count - FixedChoices.listenRememberedPages) }
    }

    // MARK: Tests

    var phaseForTests: ListenRules.Phase { rules.phase }
    var indexForTests: Int { rules.index }
    /// The page's text being read and prepared, for tests to wait on.
    var prepareForTests: Task<Void, Never>? { prepare }
}
