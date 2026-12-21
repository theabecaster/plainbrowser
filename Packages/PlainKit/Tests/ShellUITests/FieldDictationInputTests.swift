import AVFoundation
@testable import ShellUI
import Testing

#if canImport(UIKit)
@Suite("Dictation input check")
struct FieldDictationInputTests {
    @Test func noRateIsNotUsable() {
        #expect(!FieldDictation.inputIsUsable(sampleRate: 0, channelCount: 1))
    }

    @Test func noChannelsIsNotUsable() {
        #expect(!FieldDictation.inputIsUsable(sampleRate: 48_000, channelCount: 0))
    }

    @Test func normalInputIsUsable() {
        #expect(FieldDictation.inputIsUsable(sampleRate: 48_000, channelCount: 1))
    }

    /// On a Mac with no microphone (the simulator host): the tap must report an error, not abort.
    @Test func tapOnAnInputlessEngineThrowsInsteadOfAborting() {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard !FieldDictation.inputIsUsable(sampleRate: format.sampleRate, channelCount: format.channelCount) else { return }
        #expect(throws: (any Error).self) {
            try input.installAudioTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in }
        }
    }
}
#endif
