import BrowserCore
import Foundation

/// A silent voice for UI tests and captures (`-PlainTestListen`, and every isolated test run):
/// each sentence "speaks" for a fixed time, so the chrome, the state and the timing are the real
/// ones and nothing is heard. Also the audio session and lock screen that do nothing.
@MainActor final class ScriptedSpeech: ListenSpeaking {
    var onEvent: ((ListenSpeechEvent) -> Void)?
    private var task: Task<Void, Never>?
    private let sentence: Duration

    init(sentence: Duration = .milliseconds(1200)) {
        self.sentence = sentence
    }

    func speak(_ script: ListenScript, from index: Int, rate: Float, voice: String?) {
        silence()
        let sentence = self.sentence
        task = Task { [weak self] in
            for current in index..<script.sentences.count {
                guard !Task.isCancelled else { return }
                self?.onEvent?(.began(current))
                try? await Task.sleep(for: sentence)
            }
            guard !Task.isCancelled else { return }
            self?.onEvent?(.reachedEnd)
        }
    }

    func silence() {
        task?.cancel()
        task = nil
    }
}

final class SilentListenSession: ListenAudioSession {
    func setEventHandler(_ handler: @escaping @MainActor @Sendable (ListenAudioEvent) -> Void) {}
    func ticket() -> Int { 0 }
    func revoke() {}
    func activate(_ ticket: Int) async -> Bool { true }
    func deactivate(_ ticket: Int) async {}
}

@MainActor final class SilentNowPlaying: ListenNowPlaying {
    var onCommand: ((ListenRemoteCommand) -> Void)?
    func show(_ info: ListenNowPlayingInfo) {}
    func clear() {}
    func release() {}
}
