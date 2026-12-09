@testable import BrowserCore
import Testing

@Suite struct ListenScriptTests {
    @Test func titleComesFirstUnlessTheTextStartsWithIt() {
        let script = ListenScript(title: "Night Trains", text: "They are back. Europe loves them.\n\nTickets sell out.")
        #expect(script.sentences.map(\.text) == ["Night Trains", "They are back.", "Europe loves them.", "Tickets sell out."])
        #expect(script.paragraphStarts == [0, 1, 3])
        let again = ListenScript(title: "night trains", text: "Night Trains\n\nThey are back.")
        #expect(again.sentences.map(\.text) == ["Night Trains", "They are back."], "the title is not read twice")
        let untitled = ListenScript(title: "  ", text: "One.")
        #expect(untitled.sentences.map(\.text) == ["One."])
    }

    @Test func blocksBecomeOneLineAndEmptyOnesGo() {
        let script = ListenScript(title: nil, text: "\n\nA line\nthat wraps.\n\n   \n\nNext  one.")
        #expect(script.sentences.map(\.text) == ["A line that wraps.", "Next one."])
        #expect(script.sentences.map(\.paragraph) == [0, 1])
        #expect(ListenScript(title: nil, text: " \n\n ").isEmpty)
    }

    @Test func abbreviationsAndOtherLanguagesKeepTheirSentences() {
        let english = ListenScript(title: nil, text: "Mr. Smith arrived at 3 p.m. today. He left.")
        #expect(english.sentences.count == 2)
        let spanish = ListenScript(title: nil, text: "¿Dónde está? Aquí. ¡Qué bien!")
        #expect(spanish.sentences.map(\.text) == ["¿Dónde está?", "Aquí.", "¡Qué bien!"])
        let japanese = ListenScript(title: nil, text: "今日は晴れです。明日は雨です。")
        #expect(japanese.sentences.count == 2)
    }

    @Test func aRunOnSentenceIsCutAtSpaces() {
        let long = Array(repeating: "word", count: 30).joined(separator: " ")
        let script = ListenScript(title: nil, text: long, maxSentenceLength: 40)
        #expect(script.sentences.count > 1)
        #expect(script.sentences.allSatisfy { $0.text.count <= 40 })
        #expect(script.sentences.map(\.text).joined(separator: " ") == long, "nothing is lost")
        #expect(Set(script.sentences.map(\.paragraph)) == [0], "the parts stay one paragraph")
        let word = String(repeating: "x", count: 25)
        #expect(ListenScript.split(word, limit: 10) == ["xxxxxxxxxx", "xxxxxxxxxx", "xxxxx"])
    }

    @Test func forwardGoesToTheNextParagraphAndBackActsAsPrevious() {
        // Paragraphs: [0, 1], [2], [3, 4, 5]
        let script = ListenScript(title: nil, text: "Alpha one. Beta two.\n\nGamma three.\n\nDelta four. Echo five. Foxtrot six.")
        #expect(script.paragraphStarts == [0, 2, 3])
        #expect(script.nextParagraph(after: 0) == 2)
        #expect(script.nextParagraph(after: 1) == 2)
        #expect(script.nextParagraph(after: 2) == 3)
        #expect(script.nextParagraph(after: 4) == nil, "nothing after the last paragraph")
        #expect(script.previousParagraph(before: 5) == 3, "later in a paragraph: its start")
        #expect(script.previousParagraph(before: 3) == 2, "at its start: the one before")
        #expect(script.previousParagraph(before: 0) == 0, "the first stays the first")
        #expect(script.previousParagraph(before: 99) == 0)
    }

    @Test func progressAndTimesFollowTheCharacters() {
        let script = ListenScript(title: nil, text: "Aaaa. Bbbb.")
        #expect(script.progress(at: 0) == 0)
        #expect(script.progress(at: 1) > 0.4 && script.progress(at: 1) < 0.6)
        let times = script.estimatedTimes(at: 1)
        #expect(times.duration == Double(script.characterCount) / FixedChoices.listenCharactersPerSecond)
        #expect(times.elapsed > 0 && times.elapsed < times.duration)
        #expect(ListenScript.seconds(forCharacters: 29, speed: 2) == 1)
    }
}

@Suite struct ListenVoicePickTests {
    typealias Voice = ListenVoicePick.Voice
    let voices = [
        Voice(identifier: "us", language: "en-US", quality: 1),
        Voice(identifier: "us.premium", language: "en-US", quality: 3),
        Voice(identifier: "gb", language: "en-GB", quality: 2),
        Voice(identifier: "bells", language: "en-US", quality: 3, isNovelty: true),
        Voice(identifier: "fr", language: "fr-FR", quality: 1),
        Voice(identifier: "ptbr", language: "pt-BR", quality: 1),
        Voice(identifier: "ptpt", language: "pt-PT", quality: 2),
        Voice(identifier: "tw", language: "zh-TW", quality: 1),
        Voice(identifier: "cn", language: "zh-CN", quality: 1),
    ]

    @Test func thePagesLanguageInTheReadersAccent() {
        #expect(ListenVoicePick.voice(for: "en", among: voices, preferred: ["en-GB"]) == "gb")
        #expect(ListenVoicePick.voice(for: "en", among: voices, preferred: ["es-MX"], systemDefault: "us") == "us",
                "no accent of the user's: the system's default voice for it")
        #expect(ListenVoicePick.voice(for: "en", among: voices, preferred: ["es-MX"]) == "us.premium", "else the best")
        #expect(ListenVoicePick.voice(for: "pt-BR", among: voices, preferred: ["pt-PT"]) == "ptbr", "the page's own region first")
        #expect(ListenVoicePick.voice(for: "fr", among: voices, preferred: ["en-US"]) == "fr")
    }

    @Test func noveltyVoicesAndOtherScriptsAreNeverPicked() {
        let novelty = [Voice(identifier: "bells", language: "en-US", quality: 3, isNovelty: true)]
        #expect(ListenVoicePick.voice(for: "en-US", among: novelty, preferred: []) == nil)
        #expect(ListenVoicePick.voice(for: "zh-Hant", among: voices, preferred: []) == "tw")
        #expect(ListenVoicePick.voice(for: "zh-Hans", among: voices, preferred: []) == "cn")
    }

    @Test func unknownOrMissingLanguageFallsBackToTheSystem() {
        #expect(ListenVoicePick.voice(for: nil, among: voices, preferred: ["en-US"]) == nil)
        #expect(ListenVoicePick.voice(for: "sw", among: voices, preferred: ["en-US"]) == nil)
        #expect(ListenVoicePick.language(recognized: nil, page: "de-AT") == "de-AT")
        #expect(ListenVoicePick.language(recognized: "fr", page: "en") == "fr", "the text wins over what the page says")
        #expect(ListenVoicePick.language(recognized: nil, page: "x-default") == nil)
        #expect(ListenVoicePick.region(of: "zh-Hant-TW") == "TW")
        #expect(ListenVoicePick.region(of: "es-419") == "419")
        #expect(ListenVoicePick.region(of: "en") == nil)
    }
}

@Suite struct ListenRulesTests {
    let script = ListenScript(title: nil, text: "Alpha one. Beta two.\n\nGamma three.\n\nDelta four. Echo five. Foxtrot six.")

    func playing(at index: Int = 0) -> ListenRules {
        var rules = ListenRules()
        _ = rules.handle(.request)
        _ = rules.handle(.prepared(script, at: index))
        return rules
    }

    @Test func startTakesTheSessionThenSpeaks() {
        var rules = ListenRules()
        #expect(rules.handle(.request) == [.publish])
        #expect(rules.phase == .preparing && rules.isPlaying)
        #expect(rules.handle(.prepared(script, at: 3)) == [.activateSession, .speak(from: 3, speed: 1), .publish])
        #expect(rules.phase == .playing && rules.index == 3 && rules.holdsSession)
        #expect(rules.handle(.began(4)) == [.publish])
        #expect(rules.index == 4)
    }

    @Test func noTextEndsWithoutTouchingTheSession() {
        var rules = ListenRules()
        _ = rules.handle(.request)
        #expect(rules.handle(.prepared(ListenScript(title: nil, text: ""), at: 0)) == [.silence, .publish])
        #expect(rules.phase == .idle)
        _ = rules.handle(.request)
        #expect(rules.handle(.prepareFailed) == [.silence, .publish])
        #expect(!rules.isActive)
    }

    @Test func pauseAndPlayStartTheSentenceOver() {
        var rules = playing()
        _ = rules.handle(.began(1))
        #expect(rules.handle(.toggle) == [.silence, .publish])
        #expect(rules.phase == .paused(.user))
        #expect(rules.handle(.pause) == [], "pausing twice does nothing")
        #expect(rules.handle(.toggle) == [.activateSession, .speak(from: 1, speed: 1), .publish])
        #expect(rules.handle(.play) == [], "playing twice does nothing")
    }

    @Test func skipsMoveByParagraphAndPausedStaysPaused() {
        var rules = playing()
        #expect(rules.handle(.skipForward) == [.speak(from: 2, speed: 1), .publish])
        _ = rules.handle(.skipForward)
        #expect(rules.index == 3)
        _ = rules.handle(.began(5))
        #expect(rules.handle(.skipBack) == [.speak(from: 3, speed: 1), .publish])
        _ = rules.handle(.pause)
        #expect(rules.handle(.skipBack) == [.publish])
        #expect(rules.index == 2 && rules.phase == .paused(.user))
        #expect(rules.handle(.skipForward) == [.publish])
        #expect(rules.index == 3)
        #expect(rules.handle(.skipForward) == [], "paused on the last paragraph: nowhere to go")
        _ = rules.handle(.play)
        #expect(rules.handle(.skipForward) == [.silence, .deactivateSession, .clearNowPlaying, .publish], "past the end: done")
        #expect(rules.phase == .idle)
    }

    @Test func speedIsHeardAtOnceAndOnlyFromTheFixedSet() {
        var rules = playing()
        #expect(rules.handle(.setSpeed(1.5)) == [.speak(from: 0, speed: 1.5), .publish])
        #expect(rules.handle(.setSpeed(1.5)) == [])
        #expect(rules.handle(.setSpeed(3)) == [], "not one of the speeds")
        _ = rules.handle(.pause)
        #expect(rules.handle(.setSpeed(0.75)) == [.publish])
        #expect(rules.speed == 0.75)
        #expect(ListenRules(speed: 9).speed == 1, "a stored value that is no longer offered")
    }

    @Test func aCallPausesAndTheSystemSaysWhetherToResume() {
        var rules = playing()
        #expect(rules.handle(.interruptionBegan) == [.silence, .publish])
        #expect(rules.phase == .paused(.interruption))
        #expect(rules.handle(.interruptionEnded(shouldResume: true)) == [.activateSession, .speak(from: 0, speed: 1), .publish])
        _ = rules.handle(.interruptionBegan)
        #expect(rules.handle(.interruptionEnded(shouldResume: false)) == [.publish])
        #expect(rules.phase == .paused(.user), "not resumed: the user plays")
        #expect(rules.handle(.interruptionEnded(shouldResume: true)) == [], "a late resume never overrides it")
    }

    @Test func theUsersPauseWinsOverTheSystemsResume() {
        var rules = playing()
        _ = rules.handle(.interruptionBegan)
        #expect(rules.handle(.pause) == [.publish])
        #expect(rules.handle(.interruptionEnded(shouldResume: true)) == [])
        #expect(rules.phase == .paused(.user))
        var paused = playing()
        _ = paused.handle(.pause)
        #expect(paused.handle(.interruptionBegan) == [], "already paused by the user")
    }

    @Test func headphonesPulledOrAPagesSoundPauseForGood() {
        var rules = playing()
        #expect(rules.handle(.routeLost) == [.silence, .publish])
        #expect(rules.phase == .paused(.user))
        var page = playing()
        #expect(page.handle(.pageAudioBegan) == [.silence, .publish])
        var interrupted = playing()
        _ = interrupted.handle(.interruptionBegan)
        #expect(interrupted.handle(.routeLost) == [.publish])
        #expect(interrupted.handle(.interruptionEnded(shouldResume: true)) == [])
    }

    @Test func theEndAndStopGiveEverythingBack() {
        var rules = playing()
        #expect(rules.handle(.reachedEnd) == [.silence, .deactivateSession, .clearNowPlaying, .publish])
        #expect(rules.phase == .idle && rules.script == nil && !rules.holdsSession)
        #expect(rules.handle(.stop) == [])
        var paused = playing()
        _ = paused.handle(.pause)
        #expect(paused.handle(.stop) == [.silence, .deactivateSession, .clearNowPlaying, .publish])
        var failed = playing()
        #expect(failed.handle(.failed) == [.silence, .deactivateSession, .clearNowPlaying, .publish])
    }

    @Test func anotherPageReplacesTheFirstAndKeepsTheSession() {
        var rules = playing()
        #expect(rules.handle(.request) == [.silence, .publish])
        #expect(rules.holdsSession, "the session goes on into the next page")
        #expect(rules.handle(.began(1)) == [], "the old voice's late report is dropped")
        #expect(rules.handle(.prepareFailed) == [.silence, .deactivateSession, .clearNowPlaying, .publish],
                "a replacement with no text still gives the session back")
    }

    @Test func eventsBeforeAnythingIsReadDoNothing() {
        var rules = ListenRules()
        for event: ListenRules.Event in [.play, .pause, .toggle, .skipForward, .skipBack, .began(0), .reachedEnd,
                                         .interruptionBegan, .interruptionEnded(shouldResume: true), .routeLost, .stop] {
            #expect(rules.handle(event) == [], "\(event)")
        }
        #expect(rules.handle(.setSpeed(1.25)) == [.publish], "the speed is kept for the next page")
    }
}
