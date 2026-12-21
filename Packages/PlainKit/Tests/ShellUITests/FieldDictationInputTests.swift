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
}
#endif
