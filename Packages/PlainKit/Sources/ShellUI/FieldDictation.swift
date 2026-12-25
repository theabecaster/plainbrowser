#if canImport(UIKit)
import AVFoundation
import BrowserCore
import os
import PerfSignposts
import Speech
import UIKit
import WebEngine

/// Dictation into the search field from its microphone (Arc Search's field has one). Speech is
/// recognised on the phone only (`requiresOnDeviceRecognition`): nothing spoken leaves it. Where
/// the phone can't do that in the user's language, there is no microphone in the field, and the
/// keyboard's own dictation key remains.
///
/// The system asks for the microphone and for speech recognition the first time, on the tap. Its
/// question can close the field; an Allow opens it again and listens. A tap that can't listen says why
/// (`onNotice`), except right after a Don't Allow in the system's own question.
@MainActor
final class FieldDictation {
    /// The phone can recognise speech on the device. Asked off the main thread, and again while the
    /// answer is no (`askAgain`): a cold start or a language still downloading says no at first.
    private(set) var isAvailable = false
    private(set) var isListening = false
    /// `isListening` changed.
    var onChange: () -> Void = {}
    /// `isAvailable` turned true. It never turns back.
    var onAvailable: () -> Void = {}
    /// Whether the phone can recognise speech on the device. Never called on the main thread.
    var isSupported: @Sendable () -> Bool = { SFSpeechRecognizer()?.supportsOnDeviceRecognition == true }
    private(set) var isAskingSupport = false
    private var saidNo = false
    /// Nothing heard for `FixedChoices.dictationNudge`: the microphone says once that it listens.
    /// Haptics are let through the open microphone while this runs.
    var onNudge: () -> Void = {}
    /// Dictation ended by itself (silence, a call, the recogniser), and the microphone is free.
    var onEnded: () -> Void = {}
    /// Whether the on-screen keyboard, with its own microphone, is up.
    var keyboardIsUp: () -> Bool = { false }
    /// What was heard so far, replacing what was heard before.
    var onText: (String) -> Void = { _ in }
    /// The tap could not listen: why, in one line.
    var onNotice: (SystemAccessNotice) -> Void = { _ in }
    /// The user just allowed it in the system's question, which can close the field: open it again.
    var onAllowed: () -> Void = {}
    /// What iOS allows, and its question.
    var permissions = Permissions.system

    /// The one audio pipeline: its serial queue orders every start after the stop before it.
    private let audio = Audio()
    private var generation = 0
    /// The system's question is up: the field closing under it doesn't end the run.
    private var isAsking = false
    private var hasHeard = false
    private var transcript = DictationTranscript()
    private var lastResult = ContinuousClock.now
    /// The recogniser of this run now listening, counted from 0: one that ends by itself is
    /// followed by the next, on the same microphone.
    private var part = 0
    private var partStart = ContinuousClock.now
    private var shortParts = 0
    private var nudged = false
    private var quiet: Task<Void, Never>?
    /// The clocks, shorter in tests.
    var nudgeAfter = FixedChoices.dictationNudge
    var quietEnd = FixedChoices.dictationQuietEnd
    /// A recogniser that lasted less than this was a short one (longer in tests).
    var shortRun = FixedChoices.dictationShortRun
    nonisolated private static let logger = Logger(subsystem: Signposts.subsystem, category: "dictation")

    #if DEBUG
    /// UI tests, captures and unit tests: no audio. It "hears" a fixed phrase, or fails with an
    /// error code of the Speech framework's.
    struct Script {
        var failureCode: Int?
        enum Step {
            case heard(String, endsUtterance: Bool = false)
            /// The recogniser ends by itself: with a final result, or an error of its own.
            case ended(NSError? = nil)
            /// The microphone goes: a call, or headphones taken out.
            case lost
        }
        /// What it hears, in order; a recogniser that ended leaves the rest to the next one.
        var steps = [Step.heard("plain browser")]
        /// The next step to play; every run starts from the first.
        var next = 0
        /// It hears the phrase and keeps listening, until something stops it.
        var keepsListening = false
        /// How long the recogniser takes to let go once stopped (nil: it never says so).
        var release: Duration? = .zero
        /// iOS says no at launch and as the field closes, and yes in the middle of the next opening
        /// (`answerInMotion`).
        var comesLate = false
        fileprivate var noes = 0

        init(failureCode: Int? = nil) { self.failureCode = failureCode }

        /// `-PlainTestDictation`, and with it `-PlainTestDictationFails <code>`,
        /// `-PlainTestDictationKeepsListening`, `-PlainTestDictationSilent` (it hears nothing) or
        /// `-PlainTestDictationLate` (`comesLate`).
        init?(_ arguments: [String]) {
            guard arguments.contains("-PlainTestDictation") else { return nil }
            let isSilent = arguments.contains("-PlainTestDictationSilent")
            if isSilent { steps = [] }
            comesLate = arguments.contains("-PlainTestDictationLate")
            keepsListening = isSilent || arguments.contains("-PlainTestDictationKeepsListening")
            if let index = arguments.firstIndex(of: "-PlainTestDictationFails"), arguments.indices.contains(index + 1) {
                failureCode = Int(arguments[index + 1])
            }
        }
    }
    var script = Script(ProcessInfo.processInfo.arguments)
    #endif

    /// Finds out whether dictation can run here, away from the main thread and from any tap.
    @discardableResult
    func prepare() -> Task<Void, Never>? {
        #if DEBUG
        if let script {
            if script.comesLate, !isAvailable {
                self.script?.noes += 1
                answer(false)
            } else {
                isAvailable = true
            }
            return nil
        }
        #endif
        guard !isAvailable, !isAskingSupport else { return nil }
        isAskingSupport = true
        return Task.detached(priority: .utility) { [weak self, isSupported] in
            let supported = isSupported()
            await self?.answer(supported)
        }
    }

    /// Asks again where the last answer was no, so a yes is there before the field opens next.
    @discardableResult
    func askAgain() -> Task<Void, Never>? {
        saidNo ? prepare() : nil
    }

    func answer(_ supported: Bool) {
        isAskingSupport = false
        saidNo = !supported
        guard supported, !isAvailable else { return }
        isAvailable = true
        onAvailable()
    }

    #if DEBUG
    /// The late yes, given while the field moves; true when this call gave it.
    func answerInMotion() -> Bool {
        guard let script, script.comesLate, script.noes >= 2, !isAvailable else { return false }
        answer(true)
        return true
    }
    #endif

    func toggle() {
        isListening ? stop() : start()
    }

    func start() {
        guard isAvailable, !isListening else { return }
        generation += 1
        let run = generation
        isListening = true
        hasHeard = false
        transcript = DictationTranscript()
        part = 0
        shortParts = 0
        nudged = false
        #if DEBUG
        script?.next = 0
        #endif
        onChange()
        Task { [weak self] in
            guard let self, await self.mayListen(run), self.generation == run, self.isListening else { return }
            self.listen(run)
        }
    }

    /// Whether iOS lets Plain listen, asking where it never did. A switch already off is said; a
    /// Don't Allow just given is not (docs/ui-reference.md, "Switched-off features").
    private func mayListen(_ run: Int) async -> Bool {
        let features: [SystemFeature] = [.speech, .microphone]
        var access: [SystemFeature: SystemAccess] = [:]
        for feature in features { access[feature] = await permissions.status(feature) }
        guard generation == run, isListening else { return false }
        if let notice = SystemAccessRules.notice(for: [.microphone, .speech], access: { access[$0] ?? .notDetermined }) {
            fail(run, notice)
            return false
        }
        let unasked = features.filter { access[$0] == .notDetermined }
        guard !unasked.isEmpty else { return true }
        isAsking = true
        defer { isAsking = false }
        for feature in unasked {
            guard await permissions.ask(feature) else {
                finish(run)
                return false
            }
        }
        isAsking = false
        onAllowed()
        return true
    }

    private func listen(_ run: Int) {
        partStart = .now
        lastResult = .now
        // Silence from the start ends it too.
        armQuietEnd(run)
        #if DEBUG
        if script != nil { return playScript(run, part) }
        #endif
        // Submitted from the main actor, in order with any stop: the queue runs them as asked.
        audio.start(part, onResult: resultHandler(run), completion: { [weak self] started in
            Task { @MainActor in
                guard let self, !started else { return }
                self.fail(run, DictationFailure.unavailable)
            }
        }, onLost: { [weak self] in
            // A call, an alarm or a route that went took the microphone: never back by itself.
            Task { @MainActor in self?.finish(run, byItself: true) }
        })
    }

    private func resultHandler(_ run: Int) -> Audio.ResultHandler {
        { [weak self] part, text, span, endsUtterance, isFinal, error in
            Task { @MainActor in
                guard let self, self.generation == run, self.isListening, self.part == part else { return }
                if let text { self.heard(text, span: span, endsUtterance: endsUtterance, run: run) }
                if error != nil || isFinal { self.recogniserEnded(run, error: error) }
            }
        }
    }

    #if DEBUG
    private func playScript(_ run: Int, _ part: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, let script, generation == run, isListening, self.part == part else { return }
            if let code = script.failureCode {
                return recogniserEnded(run, error: NSError(domain: DictationFailure.speechDomain, code: code))
            }
            while let next = self.script?.next, script.steps.indices.contains(next) {
                self.script?.next += 1
                switch script.steps[next] {
                case .heard(let text, let endsUtterance): heard(text, endsUtterance: endsUtterance, run: run)
                case .ended(let error): return recogniserEnded(run, error: error)
                case .lost: return finish(run, byItself: true)
                }
            }
            if !script.keepsListening { stop() }
        }
    }
    #endif

    /// The recogniser ended by itself, as it may after a pause or a long time. The next one goes on
    /// with the same microphone and the words stay, unless Dictation is off or it cannot run.
    private func recogniserEnded(_ run: Int, error: NSError?) {
        if let error { Self.logger.error("dictation: recogniser \(self.part) ended: \(error.domain, privacy: .public) \(error.code, privacy: .public)") }
        else { Self.logger.notice("dictation: recogniser \(self.part) ended with a final result") }
        transcript.recogniserEnded()
        let failure = error.flatMap { DictationFailure(domain: $0.domain, code: $0.code) }
        shortParts = ContinuousClock.now - partStart < shortRun ? shortParts + 1 : 0
        guard failure != .dictationOff, shortParts < 2 else {
            guard !hasHeard, let failure else { return finish(run, byItself: true) }
            return fail(run, failure)
        }
        part += 1
        partStart = .now
        #if DEBUG
        if script != nil { return playScript(run, part) }
        #endif
        audio.goOn(part, onResult: resultHandler(run))
    }

    private func fail(_ run: Int, _ failure: DictationFailure) {
        fail(run, failure.notice(keyboardIsUp: keyboardIsUp()))
    }

    private func fail(_ run: Int, _ notice: SystemAccessNotice) {
        guard run == generation, isListening else { return }
        finish(run)
        onNotice(notice)
    }

    /// Stops listening; what was heard stays in the field. Not while the system asks: its question
    /// can close the field.
    func stop() {
        guard isListening, !isAsking else { return }
        finish(generation)
    }

    private func heard(_ text: String, span: ClosedRange<TimeInterval>? = nil, endsUtterance: Bool, run: Int) {
        let now = ContinuousClock.now
        let gap = now - lastResult
        let before = transcript
        transcript.hear(text, endsUtterance: endsUtterance, afterPause: gap >= FixedChoices.dictationPause, span: span)
        let words = transcript.words
        if endsUtterance || gap >= FixedChoices.dictationPause {
            // How this system's recogniser treats a pause: counts only, never the words.
            Self.logger.notice("""
                dictation: result after \(gap / .milliseconds(1), format: .fixed(precision: 0)) ms, \(text.split(separator: " ").count) words, \
                ends an utterance \(endsUtterance), has times \(span != nil), field \(before.words.count) then \(words.count) words
                """)
        }
        if transcript.text != before.text { onText(transcript.text) }
        // Empty, repeated or with only a comma more: no new word, so the clock runs on.
        guard words != before.words else { return }
        hasHeard = true
        lastResult = now
        shortParts = 0
        armQuietEnd(run)
    }

    /// Ends it after `quietEnd` without a new word. With none at all, one nudge on the way.
    private func armQuietEnd(_ run: Int) {
        quiet?.cancel()
        quiet = Task { [weak self, nudgeAfter, quietEnd] in
            var left = quietEnd
            if let self, !hasHeard, !nudged {
                try? await Task.sleep(for: nudgeAfter)
                // Cancelled may also come after the sleep and before this line.
                guard !Task.isCancelled else { return }
                nudge(run)
                left -= nudgeAfter
            }
            try? await Task.sleep(for: left)
            guard !Task.isCancelled else { return }
            self?.finish(run, byItself: true)
        }
    }

    private func nudge(_ run: Int) {
        nudged = true
        #if DEBUG
        if script != nil { return onNudge() }
        #endif
        audio.lettingHapticsThrough { [weak self] in
            // A word or a stop may have come while the audio let haptics through.
            guard let self, generation == run, isListening, !hasHeard else { return }
            onNudge()
        }
    }

    private func finish(_ run: Int, byItself: Bool = false) {
        guard run == generation, isListening else { return }
        generation += 1
        quiet?.cancel()
        quiet = nil
        isListening = false
        release(thenSay: byItself)
        onChange()
    }

    /// The run that ended last still holds the recogniser and the microphone; nil once they are free.
    private var releasing: Task<Void, Never>?

    /// Returns once the run just ended has let go of the recogniser and the microphone, at most
    /// `FixedChoices.dictationReleaseLimit` after its end. Nil when nothing holds them.
    var released: (@MainActor () async -> Void)? {
        guard let releasing else { return nil }
        return { await releasing.value }
    }

    /// Stops the audio (submitted now, in order with any later start) and follows its end.
    private func release(thenSay: Bool) {
        let (signal, end) = AsyncStream<Void>.makeStream()
        #if DEBUG
        if let script {
            if let time = script.release {
                Task {
                    try? await Task.sleep(for: time)
                    end.finish()
                }
            }
        } else {
            audio.stop { end.finish() }
        }
        #else
        audio.stop { end.finish() }
        #endif
        let run = generation
        releasing = Task { [weak self] in
            let limit = Task {
                do { try await Task.sleep(for: FixedChoices.dictationReleaseLimit) } catch { return }
                Self.logger.error("dictation: the recogniser did not say it ended")
                end.finish()
            }
            for await _ in signal {}
            limit.cancel()
            guard let self, self.generation == run else { return }
            self.releasing = nil
            if thenSay { self.onEnded() }
        }
    }

    /// An input format a tap can be installed on: audio comes in at some rate, on some channel.
    nonisolated static func inputIsUsable(sampleRate: Double, channelCount: UInt32) -> Bool {
        sampleRate > 0 && channelCount > 0
    }

    nonisolated private struct NoInput: Error {}

    /// Dictation's hold on the audio session: how the session was set before, to put it back. Left
    /// on record, the intro's music takes the session for someone else's and stays silent until
    /// Plain starts again (`SoundtrackPlayer.takeSession`).
    nonisolated struct SessionLoan {
        private let category: AVAudioSession.Category
        private let mode: AVAudioSession.Mode
        private let options: AVAudioSession.CategoryOptions

        /// Sets the session to record, other apps' sound ducked.
        init(taking session: AVAudioSession) throws {
            (category, mode, options) = (session.category, session.mode, session.categoryOptions)
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        }

        /// Ends the session, so other apps' sound comes back, then sets it as it was: no other app
        /// hears of that change. A session that something else has set meanwhile (a video, Listen
        /// to Page) is left to it.
        func giveBack(_ session: AVAudioSession) {
            guard session.category == .record, session.mode == .measurement else { return }
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            do {
                try session.setCategory(category, mode: mode, options: options)
            } catch {
                FieldDictation.logger.error("dictation left the audio session on record: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// What iOS says about speech recognition and the microphone. Tests give their own answers.
    struct Permissions {
        var status: (SystemFeature) async -> SystemAccess
        var ask: (SystemFeature) async -> Bool

        static let system = Permissions(status: { await systemStatus($0) }, ask: { await askSystem($0) })
    }

    @concurrent
    nonisolated private static func systemStatus(_ feature: SystemFeature) async -> SystemAccess {
        if feature == .speech {
            return switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: .allowed
            case .denied: .denied
            case .restricted: .restricted
            case .notDetermined: .notDetermined
            @unknown default: .notDetermined
            }
        }
        return SystemAccessMonitor.map(AVCaptureDevice.authorizationStatus(for: .audio))
    }

    /// iOS's own question. An Allow counts once Plain is active again: the question made it
    /// inactive, and the field can't take the keyboard back before. Leaving Plain first drops it: it
    /// never starts to listen on a later return, without a tap.
    private static func askSystem(_ feature: SystemFeature) async -> Bool {
        let allowed = feature == .speech ? await askSpeech() : await AVAudioApplication.requestRecordPermission()
        guard allowed else { return false }
        while UIApplication.shared.applicationState != .active {
            guard UIApplication.shared.applicationState != .background else { return false }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return true
    }

    nonisolated private static func askSpeech() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
    }

    /// The audio engine and the recogniser, kept off the main thread: starting the audio session
    /// and the engine can take tens of milliseconds.
    nonisolated private final class Audio: @unchecked Sendable {
        /// The recogniser's number, its words, when they were said, whether they end an utterance, whether they are its
        /// last, and its error.
        typealias ResultHandler = @Sendable (Int, String?, ClosedRange<TimeInterval>?, Bool, Bool, NSError?) -> Void
        private let queue = DispatchQueue(label: "plain.dictation")
        /// Made on the queue, at the first start: building the engine touches the audio hardware.
        private var engine: AVAudioEngine?
        /// Held from the session's change to the tear down, also when the start fails between them.
        private var loan: SessionLoan?
        /// Where the microphone's buffers go: the request of the recogniser now listening, or, from
        /// one recogniser's end to the next one's start, `waiting`. Used by the audio tap's thread.
        private struct Feed {
            var request: SFSpeechAudioBufferRecognitionRequest?
            var waiting: [AVAudioPCMBuffer]?

            /// Bounded: about 10 s of sound, should the main thread be that late.
            mutating func wait(_ buffer: AVAudioPCMBuffer) {
                guard let count = waiting?.count, count < 500 else { return }
                waiting?.append(buffer)
            }
        }
        private let feed = OSAllocatedUnfairLock(uncheckedState: Feed())
        private var recognizer: SFSpeechRecognizer?
        private var observers: [any NSObjectProtocol] = []
        private var task: SFSpeechRecognitionTask?
        /// The end of `task`, kept past the tear down: a cancelled task still says when it is over.
        private var end: End?

        /// When one recognition task is over. Used on the queue only.
        final class End: @unchecked Sendable {
            var isOver = false
            /// More than one where a new run ended before this one let go.
            var onOver: [@Sendable () -> Void] = []

            func over() {
                isOver = true
                onOver.forEach { $0() }
                onOver = []
            }
        }

        /// `onLost`: the system took the microphone (a call), or its route went.
        func start(
            _ part: Int, onResult: @escaping ResultHandler, completion: @escaping @Sendable (Bool) -> Void,
            onLost: @escaping @Sendable () -> Void
        ) {
            do {
                queue.async { [self] in
                    // A run that was not torn down (a start right after a start) goes first.
                    tearDown()
                    guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
                        return completion(false)
                    }
                    do {
                        let session = AVAudioSession.sharedInstance()
                        loan = try SessionLoan(taking: session)
                        try session.setActive(true, options: .notifyOthersOnDeactivation)
                        let engine = AVAudioEngine()
                        self.engine = engine
                        let input = engine.inputNode
                        // No usable input (a simulator on a Mac with no microphone, a route that dropped): a 0 Hz or
                        // 0 channel format made the old installTap raise an Objective-C exception.
                        let tapFormat = input.outputFormat(forBus: 0)
                        let hardware = input.inputFormat(forBus: 0)
                        guard FieldDictation.inputIsUsable(sampleRate: tapFormat.sampleRate, channelCount: tapFormat.channelCount),
                            FieldDictation.inputIsUsable(sampleRate: hardware.sampleRate, channelCount: hardware.channelCount)
                        else { throw NoInput() }
                        // The throwing tap: a bad format or a tap already there lands in the catch below.
                        try input.installAudioTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [feed] buffer, _ in
                            let copy = AVAudioPCMBuffer(copying: buffer)
                            feed.withLockUnchecked { feed in
                                if let request = feed.request { request.append(copy) } else { feed.wait(copy) }
                            }
                        }
                        feed.withLockUnchecked { $0 = Feed(waiting: []) }
                        engine.prepare()
                        try engine.start()
                        self.recognizer = recognizer
                        recognise(part, onResult)
                        observe(engine, onLost)
                        completion(true)
                    } catch {
                        FieldDictation.logger.error("dictation did not start: \(error.localizedDescription, privacy: .public)")
                        tearDown()
                        completion(false)
                    }
                }
            }
        }

        /// The next recogniser, on the microphone already open. Nothing after a stop.
        func goOn(_ part: Int, onResult: @escaping ResultHandler) {
            queue.async { [self] in
                guard engine != nil else { return }
                recognise(part, onResult)
            }
        }

        private func recognise(_ part: Int, _ onResult: @escaping ResultHandler) {
            guard let recognizer else { return }
            let next = SFSpeechAudioBufferRecognitionRequest()
            next.requiresOnDeviceRecognition = true
            next.shouldReportPartialResults = true
            next.taskHint = .search
            feed.withLockUnchecked { feed in
                feed.waiting?.forEach(next.append)
                feed = Feed(request: next)
            }
            let end = End()
            self.end = end
            task = recognizer.recognitionTask(with: next) { [queue, feed] result, error in
                // The last call: an error (a cancelled task's too) or the final result.
                if error != nil || result?.isFinal == true {
                    // What is said from here on waits for the next recogniser.
                    feed.withLockUnchecked { if $0.request === next { $0 = Feed(waiting: []) } }
                    queue.async { end.over() }
                }
                let segments = result?.bestTranscription.segments ?? []
                // Results on the way can come with every time at zero: no times.
                var span: ClosedRange<TimeInterval>?
                if let first = segments.first, let last = segments.last, last.timestamp + last.duration > first.timestamp {
                    span = first.timestamp...(last.timestamp + last.duration)
                }
                onResult(
                    part, result?.bestTranscription.formattedString, span, result?.speechRecognitionMetadata != nil,
                    result?.isFinal == true, error.map { $0 as NSError }
                )
            }
        }

        /// The session going inactive under a run (a call, an alarm, Siri), and an engine that a new
        /// route stopped. Watched from the session's start to just before Plain ends it itself.
        private func observe(_ engine: AVAudioEngine, _ onLost: @escaping @Sendable () -> Void) {
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: nil) { notification in
                    // Plain's own end of the run before can be told late.
                    let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                    if context?.source != .app { onLost() }
                },
                center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                    // Not from inside the notification: the engine may hold its own lock there.
                    self?.queue.async { [weak self] in
                        guard let engine = self?.engine, !engine.isRunning else { return }
                        onLost()
                    }
                },
            ]
        }

        /// iOS mutes haptics while the microphone is open: they are let through for `play` alone.
        func lettingHapticsThrough(_ play: @escaping @MainActor @Sendable () -> Void) {
            queue.async { [self] in
                guard let engine else { return }
                let session = AVAudioSession.sharedInstance()
                try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
                DispatchQueue.main.async { play() }
                queue.asyncAfter(deadline: .now() + FixedChoices.dictationHapticWindow / .seconds(1)) { [self] in
                    guard self.engine === engine else { return }
                    try? session.setAllowHapticsAndSystemSoundsDuringRecording(false)
                }
            }
        }

        /// Stops listening; `then` runs once the audio session is inactive and the recogniser is over.
        func stop(then: @escaping @Sendable () -> Void) {
            queue.async { [self] in
                tearDown()
                guard let end, !end.isOver else { return then() }
                end.onOver.append(then)
            }
        }

        private func tearDown() {
            guard let loan else { return }
            self.loan = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let engine {
                if engine.isRunning { engine.stop() }
                engine.inputNode.removeTap(onBus: 0)
            }
            engine = nil
            feed.withLockUnchecked { feed in
                feed.request?.endAudio()
                feed = Feed()
            }
            task?.cancel()
            task = nil
            recognizer = nil
            let session = AVAudioSession.sharedInstance()
            // Where a run ended while the nudge's haptic was let through.
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(false)
            loan.giveBack(session)
        }
    }
}
#endif
