import AVFAudio
import BrowserCore
import Foundation

/// The system's voice (`AVSpeechSynthesizer`). Made on the first Listen, never before. Sentences
/// go to it two at a time, so the next one is already queued when one ends (no gap between
/// sentences) and a skip or a pause throws away at most one.
@MainActor final class SystemSpeech: NSObject, ListenSpeaking, AVSpeechSynthesizerDelegate {
    var onEvent: ((ListenSpeechEvent) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var script: ListenScript?
    /// The next sentence to queue.
    private var next = 0
    private var rate: Float = AVSpeechUtteranceDefaultSpeechRate
    private var voice: AVSpeechSynthesisVoice?
    /// Utterances given to the synthesizer and not yet finished, with their sentence. Kept (not
    /// their addresses), so a late report about one thrown away can never match a new one.
    private var queued: [(utterance: AVSpeechUtterance, index: Int)] = []
    private static let window = 2

    override init() {
        super.init()
        synthesizer.delegate = self
        #if os(iOS)
        // Plain's own session (spoken audio, playback), so it plays with the screen locked.
        synthesizer.usesApplicationAudioSession = true
        #endif
    }

    func speak(_ script: ListenScript, from index: Int, rate: Float, voice: String?) {
        silence()
        self.script = script
        next = index
        self.rate = rate
        if self.voice?.identifier != voice {
            self.voice = voice.flatMap(AVSpeechSynthesisVoice.init(identifier:))
                ?? AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        }
        fill()
    }

    func silence() {
        let wasSpeaking = !queued.isEmpty
        queued = []
        script = nil
        if wasSpeaking || synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    private func fill() {
        guard let script else { return }
        while queued.count < Self.window, script.sentences.indices.contains(next) {
            let utterance = AVSpeechUtterance(string: script.sentences[next].text)
            utterance.rate = rate
            utterance.voice = voice
            queued.append((utterance, next))
            next += 1
            synthesizer.speak(utterance)
        }
    }

    // MARK: AVSpeechSynthesizerDelegate (any thread: hops to the main thread in order)

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        nonisolated(unsafe) let utterance = utterance
        DispatchQueue.main.async { MainActor.assumeIsolated { self.started(utterance) } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        nonisolated(unsafe) let utterance = utterance
        DispatchQueue.main.async { MainActor.assumeIsolated { self.finished(utterance) } }
    }

    private func started(_ utterance: AVSpeechUtterance) {
        guard let entry = queued.first(where: { $0.utterance === utterance }) else { return }
        onEvent?(.began(entry.index))
    }

    private func finished(_ utterance: AVSpeechUtterance) {
        guard let position = queued.firstIndex(where: { $0.utterance === utterance }) else { return }
        queued.remove(at: position)
        fill()
        guard queued.isEmpty, let script, next >= script.sentences.count else { return }
        self.script = nil
        onEvent?(.reachedEnd)
    }
}

/// Lists the system's voices off the main thread (the first call loads them) and picks one by
/// `ListenVoicePick`.
enum SystemVoices {
    @concurrent static func pick(language: String?) async -> String? {
        guard let language else { return nil }
        let voices = AVSpeechSynthesisVoice.speechVoices().map { voice in
            ListenVoicePick.Voice(
                identifier: voice.identifier, language: voice.language, quality: voice.quality.rawValue,
                isNovelty: voice.voiceTraits.contains(.isNoveltyVoice) || voice.voiceTraits.contains(.isPersonalVoice)
            )
        }
        return ListenVoicePick.voice(
            for: language, among: voices, preferred: Locale.preferredLanguages,
            systemDefault: AVSpeechSynthesisVoice(language: language)?.identifier
        )
    }
}
