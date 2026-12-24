import BrowserCore
import Testing

/// Words said before a pause stay (docs/state-rules.md, "The field's options").
@Suite("Dictation across pauses")
struct DictationTranscriptTests {
    private func text(_ results: [(String, Bool, Bool)]) -> String {
        var transcript = DictationTranscript()
        for (next, ends, pause) in results { transcript.hear(next, endsUtterance: ends, afterPause: pause) }
        return transcript.text
    }

    @Test func resultsReplaceEachOtherWhileSomeoneSpeaks() {
        #expect(text([("whether", false, false), ("weather in", false, false), ("weather in Lima", false, false)]) == "weather in Lima")
    }

    @Test func aRecogniserThatStartsOverAfterAMarkedPauseAdds() {
        #expect(text([("best ramen", false, false), ("Best ramen", true, false), ("near", false, true), ("near the station", false, false)])
            == "Best ramen near the station")
    }

    @Test func aRecogniserThatRunsOnAfterAMarkedPauseRepeatsNothing() {
        #expect(text([("best ramen", true, false), ("Best ramen, near the station", false, true)]) == "Best ramen, near the station")
        #expect(text([("one", true, false), ("two", true, true), ("two three", false, true)]) == "one two three")
    }

    @Test func aRecogniserThatStartsOverWithNoMarkAdds() {
        #expect(text([("best ramen near", false, false), ("the", false, true), ("the station", false, false)]) == "best ramen near the station")
    }

    @Test func aLongerPhraseAfterAPauseTakesNothingAway() {
        #expect(text([("weather", false, false), ("in New York", false, true)]) == "weather in New York")
    }

    /// With the recogniser's own times, the same first word is no reason to replace.
    @Test func laterSpeechAddsWhateverItsWords() {
        var transcript = DictationTranscript()
        transcript.hear("best ramen", span: 0.4...1.2)
        transcript.hear("best pizza near", afterPause: true, span: 4...5)
        #expect(transcript.text == "best ramen best pizza near")
    }

    @Test func aRepeatedFirstWordKeepsTheUtteranceBefore() {
        var transcript = DictationTranscript()
        transcript.hear("hello", endsUtterance: true, span: 0...0.5)
        transcript.hear("hello", afterPause: true, span: 2...2.5)
        transcript.hear("hello world")
        transcript.hear("hello world", span: 2...3.2)
        #expect(transcript.text == "hello hello world")
    }

    @Test func aCorrectionThatMovesEveryWordReplaces() {
        #expect(text([("I am looking for coffee", false, false), ("I'm looking for coffee near me", false, true)])
            == "I'm looking for coffee near me")
        #expect(text([("weather in Boston", true, false), ("the weather in Boston tomorrow", false, true)])
            == "the weather in Boston tomorrow")
        #expect(text([("best ramen", false, false), ("the best pizza", false, true)]) == "best ramen the best pizza")
    }

    @Test func aLastResultWithEveryUtteranceRepeatsNothing() {
        #expect(text([("best ramen", true, false), ("near me", true, true), ("Best ramen near me.", false, true)]) == "Best ramen near me.")
    }

    @Test func aCorrectionAfterAMarkedPauseReplaces() {
        #expect(text([("best ramen", true, false), ("best rahmen near me", false, true)]) == "best rahmen near me")
    }

    /// The recogniser hears in the phone's own language, and these have no spaces.
    @Test(arguments: [
        ("今天", "今天天气", "上海", "今天天气上海"), // Chinese
        ("東京の", "東京の天気", "ラーメン", "東京の天気ラーメン"), // Japanese
        ("ร้าน", "ร้านอาหาร", "ใกล้ฉัน", "ร้านอาหารใกล้ฉัน"), // Thai
    ])
    func aLanguageWithNoSpacesKeepsItsWords(_ first: String, _ more: String, _ later: String, _ all: String) {
        #expect(text([(first, false, false), (more, false, true)]) == more, "it ran on")
        #expect(text([(first, true, false), (more, false, true)]) == more, "it ran on after a mark")
        #expect(text([(more, false, false), (later, false, true)]) == all, "it started over")
    }

    @Test func punctuationIsNoNewWord() {
        var transcript = DictationTranscript()
        transcript.hear("best ramen")
        let words = transcript.words
        transcript.hear("Best ramen.")
        #expect(transcript.words == words)
    }

    @Test func aLateCorrectionOfTheSameWordsReplacesThem() {
        #expect(text([("best ramen", false, false), ("best ramen near the station", false, true)]) == "best ramen near the station")
        #expect(text([("best ramen", false, false), ("best rahmen", false, true)]) == "best rahmen")
    }

    @Test func aNewRecogniserAddsEvenTheSameWords() {
        var transcript = DictationTranscript()
        transcript.hear("bora")
        transcript.recogniserEnded()
        transcript.hear("Bora Bora")
        #expect(transcript.text == "bora Bora Bora")
    }

    @Test func anEmptyResultTakesNothingAway() {
        #expect(text([("trail shoes", false, false), ("", true, true), (" ", false, true)]) == "trail shoes")
    }
}
