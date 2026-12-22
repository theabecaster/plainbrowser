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
    /// The phone can recognise speech on the device. Checked once, off the main thread.
    private(set) var isAvailable = false
    private(set) var isListening = false
    /// `isAvailable` or `isListening` changed.
    var onChange: () -> Void = {}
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
    private var quiet: Task<Void, Never>?
    nonisolated private static let logger = Logger(subsystem: Signposts.subsystem, category: "dictation")

    #if DEBUG
    /// UI tests, captures and unit tests: no audio. It "hears" a fixed phrase, or fails with an
    /// error code of the Speech framework's.
    struct Script {
        var failureCode: Int?
        /// It hears the phrase and keeps listening, until something stops it.
        var keepsListening = false
        /// How long the recogniser takes to let go once stopped (nil: it never says so).
        var release: Duration? = .zero

        init(failureCode: Int? = nil) { self.failureCode = failureCode }

        /// `-PlainTestDictation`, and with it `-PlainTestDictationFails <code>` or
        /// `-PlainTestDictationKeepsListening`.
        init?(_ arguments: [String]) {
            guard arguments.contains("-PlainTestDictation") else { return nil }
            keepsListening = arguments.contains("-PlainTestDictationKeepsListening")
            if let index = arguments.firstIndex(of: "-PlainTestDictationFails"), arguments.indices.contains(index + 1) {
                failureCode = Int(arguments[index + 1])
            }
        }
    }
    var script = Script(ProcessInfo.processInfo.arguments)
    #endif

    /// Finds out whether dictation can run here, away from the main thread and from any tap.
    func prepare() {
        #if DEBUG
        if script != nil {
            isAvailable = true
            return
        }
        #endif
        Task.detached(priority: .utility) { [weak self] in
            let supported = SFSpeechRecognizer()?.supportsOnDeviceRecognition == true
            await MainActor.run {
                guard let self, supported != self.isAvailable else { return }
                self.isAvailable = supported
                self.onChange()
            }
        }
    }

    func toggle() {
        isListening ? stop() : start()
    }

    func start() {
        guard isAvailable, !isListening else { return }
        generation += 1
        let run = generation
        isListening = true
        hasHeard = false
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
        #if DEBUG
        if let script {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, self.generation == run, self.isListening else { return }
                if let code = script.failureCode {
                    return self.ended(run, error: NSError(domain: DictationFailure.speechDomain, code: code))
                }
                self.hasHeard = true
                self.onText("plain browser")
                if !script.keepsListening { self.stop() }
            }
            return
        }
        #endif
        // Submitted from the main actor, in order with any stop: the queue runs them as asked.
        audio.start(onResult: { [weak self] text, isFinal, error in
            Task { @MainActor in
                guard let self, self.generation == run, self.isListening else { return }
                if let text { self.heard(text, run: run) }
                if let error { self.ended(run, error: error) } else if isFinal { self.finish(run) }
            }
        }, completion: { [weak self] started in
            Task { @MainActor in
                guard let self, self.generation == run, self.isListening else { return }
                guard started else { return self.fail(run, DictationFailure.unavailable.notice) }
                // Silence from the start ends it too.
                self.armQuietEnd(run)
            }
        })
    }

    /// The recogniser gave up. With words in the field that is an end like any other.
    private func ended(_ run: Int, error: NSError) {
        Self.logger.error("dictation ended: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
        guard !hasHeard, let failure = DictationFailure(domain: error.domain, code: error.code) else { return finish(run) }
        fail(run, failure.notice)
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

    private func heard(_ text: String, run: Int) {
        // A last result can come empty: the words already in the field stay.
        guard !text.isEmpty else { return }
        hasHeard = true
        onText(text)
        armQuietEnd(run)
    }

    /// A pause ends it, as the keyboard's dictation does.
    private func armQuietEnd(_ run: Int) {
        quiet?.cancel()
        quiet = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.dictationQuietEnd)
            guard !Task.isCancelled else { return }
            self?.finish(run)
        }
    }

    private func finish(_ run: Int) {
        guard run == generation, isListening else { return }
        generation += 1
        quiet?.cancel()
        quiet = nil
        isListening = false
        release()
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
    private func release() {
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
            if let self, self.generation == run { self.releasing = nil }
        }
    }

    /// An input format a tap can be installed on: audio comes in at some rate, on some channel.
    nonisolated static func inputIsUsable(sampleRate: Double, channelCount: UInt32) -> Bool {
        sampleRate > 0 && channelCount > 0
    }

    nonisolated private struct NoInput: Error {}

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
        private let queue = DispatchQueue(label: "plain.dictation")
        /// Made on the queue, at the first start: building the engine touches the audio hardware.
        private var engine: AVAudioEngine?
        private var request: SFSpeechAudioBufferRecognitionRequest?
        private var task: SFSpeechRecognitionTask?
        /// The end of `task`, kept past the tear down: a cancelled task still says when it is over.
        private var end: End?

        /// When one recognition task is over. Used on the queue only.
        final class End: @unchecked Sendable {
            var isOver = false
            var onOver: (@Sendable () -> Void)?

            func over() {
                isOver = true
                onOver?()
                onOver = nil
            }
        }

        func start(
            onResult: @escaping @Sendable (String?, Bool, NSError?) -> Void, completion: @escaping @Sendable (Bool) -> Void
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
                        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
                        try session.setActive(true, options: .notifyOthersOnDeactivation)
                        let request = SFSpeechAudioBufferRecognitionRequest()
                        request.requiresOnDeviceRecognition = true
                        request.shouldReportPartialResults = true
                        request.taskHint = .search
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
                        try input.installAudioTap(onBus: 0, bufferSize: 1024, format: tapFormat) { buffer, _ in
                            request.append(AVAudioPCMBuffer(copying: buffer))
                        }
                        engine.prepare()
                        try engine.start()
                        self.request = request
                        let end = End()
                        self.end = end
                        task = recognizer.recognitionTask(with: request) { [queue] result, error in
                            // The last call: an error (a cancelled task's too) or the final result.
                            if error != nil || result?.isFinal == true { queue.async { end.over() } }
                            let text = result?.bestTranscription.formattedString
                            onResult(text, result?.isFinal == true, error.map { $0 as NSError })
                        }
                        completion(true)
                    } catch {
                        FieldDictation.logger.error("dictation did not start: \(error.localizedDescription, privacy: .public)")
                        tearDown()
                        completion(false)
                    }
                }
            }
        }

        /// Stops listening; `then` runs once the audio session is inactive and the recogniser is over.
        func stop(then: @escaping @Sendable () -> Void) {
            queue.async { [self] in
                tearDown()
                guard let end, !end.isOver else { return then() }
                end.onOver = then
            }
        }

        private func tearDown() {
            guard let engine else { return }
            self.engine = nil
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            request?.endAudio()
            task?.cancel()
            request = nil
            task = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
#endif
