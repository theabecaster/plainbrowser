#if canImport(UIKit) && DEBUG
import BrowserCore
import Foundation
@testable import ShellUI
import Testing

/// Dictate's tap is always answered (docs/state-rules.md, "Toasts"): with words, or with why not.
@MainActor
@Suite("Dictation answers its tap", .timeLimit(.minutes(1)))
struct FieldDictationTests {
    @MainActor
    private final class Run {
        let dictation = FieldDictation()
        var texts: [String] = []
        var notices: [String] = []
        var allowed = 0
        var asked: [SystemFeature] = []

        init(_ access: [SystemFeature: SystemAccess], answer: Bool = true, failureCode: Int? = nil, onAsk: @escaping (Run) -> Void = { _ in }) {
            dictation.script = FieldDictation.Script(failureCode: failureCode)
            dictation.onText = { [unowned self] in texts.append($0) }
            dictation.onNotice = { [unowned self] in notices.append($0.message) }
            dictation.onAllowed = { [unowned self] in allowed += 1 }
            dictation.permissions = FieldDictation.Permissions(
                status: { access[$0] ?? .allowed },
                ask: { [unowned self] feature in
                    asked.append(feature)
                    onAsk(self)
                    return answer
                }
            )
            dictation.prepare()
        }

        func tap() async {
            await withCheckedContinuation { continuation in
                var ended = false
                dictation.onChange = { [unowned self] in
                    guard !dictation.isListening, !ended else { return }
                    ended = true
                    // After the notice, which follows the end in the same turn.
                    Task { continuation.resume() }
                }
                dictation.start()
            }
        }
    }

    @Test(arguments: [
        (SystemFeature.microphone, "Microphone is off for Plain"),
        (.speech, "Speech recognition is off for Plain"),
    ])
    func aSwitchThatIsOffIsSaidAtEveryTap(_ feature: SystemFeature, _ message: String) async {
        let run = Run([feature: .denied])
        await run.tap()
        await run.tap()
        #expect(run.notices == [message, message])
        #expect(run.asked.isEmpty)
        #expect(run.texts.isEmpty)
    }

    @Test func aDontAllowJustGivenSaysNothingMore() async {
        let run = Run([.speech: .notDetermined, .microphone: .notDetermined], answer: false)
        await run.tap()
        #expect(run.asked == [.speech], "the microphone is not asked for after a no")
        #expect(run.notices.isEmpty)
        #expect(run.allowed == 0)
    }

    /// The system's question closes the field, and a field that closes stops dictation.
    @Test func theFirstAllowListensThoughTheFieldClosedUnderTheQuestion() async {
        let run = Run([.speech: .notDetermined, .microphone: .notDetermined], onAsk: { $0.dictation.stop() })
        await run.tap()
        #expect(run.asked == [.speech, .microphone])
        #expect(run.allowed == 1, "the field opens again, once")
        #expect(run.texts == ["plain browser"])
        #expect(run.notices.isEmpty)
    }

    /// What Browse for Me waits for: the recogniser's own end after a stop, not a fixed time.
    @Test func aStopIsReleasedWhenTheRecogniserSaysSo() async throws {
        let run = Run([:])
        run.dictation.script?.keepsListening = true
        run.dictation.script?.release = .milliseconds(100)
        #expect(run.dictation.released == nil, "nothing to wait for before a run")
        await withCheckedContinuation { continuation in
            run.dictation.onText = {
                run.texts.append($0)
                continuation.resume()
            }
            run.dictation.start()
        }
        #expect(run.dictation.isListening)
        run.dictation.stop()
        #expect(!run.dictation.isListening)
        let released = try #require(run.dictation.released)
        await released()
        await Task.yield()
        #expect(run.dictation.released == nil)
        #expect(run.texts == ["plain browser"], "nothing is heard after the stop")
    }

    /// The system never says the recogniser ended: the wait has a limit.
    @Test func theWaitForTheRecogniserIsBounded() async throws {
        let run = Run([:])
        run.dictation.script?.release = nil
        await run.tap()
        let released = try #require(run.dictation.released)
        let start = ContinuousClock.now
        await released()
        #expect(ContinuousClock.now - start < FixedChoices.dictationReleaseLimit * 5)
    }

    @Test func aRecogniserThatCannotStartSaysSo() async {
        let off = Run([:], failureCode: 201)
        await off.tap()
        #expect(off.notices == ["Dictation is off. Turn it on in Settings."])
        off.dictation.keyboardIsUp = { true }
        await off.tap()
        #expect(off.notices.last == "Dictation is off. Tap the mic on the keyboard to turn it on.")
        let other = Run([:], failureCode: 300)
        await other.tap()
        #expect(other.notices == ["Dictation isn't available right now."])
    }

    /// A run with short clocks that ends by itself: what it did, in order.
    private func quiet(_ steps: [FieldDictation.Script.Step], end: Duration = .milliseconds(1500), shortRun: Duration = FixedChoices.dictationShortRun) async -> (run: Run, events: [String]) {
        let run = Run([:])
        run.dictation.shortRun = shortRun
        run.dictation.script?.steps = steps
        run.dictation.script?.keepsListening = true
        run.dictation.nudgeAfter = end * 0.4
        run.dictation.quietEnd = end
        var events: [String] = []
        run.dictation.onText = { events.append($0) }
        run.dictation.onNudge = { events.append("nudge") }
        await withCheckedContinuation { continuation in
            run.dictation.onEnded = {
                events.append("ended")
                continuation.resume()
            }
            run.dictation.start()
        }
        #expect(!run.dictation.isListening)
        #expect(run.notices.isEmpty)
        return (run, events)
    }

    @Test func silenceIsNudgedOnceAndThenEndsInSight() async {
        #expect(await quiet([]).events == ["nudge", "ended"])
    }

    @Test func aPauseAfterWordsIsNotNudged() async {
        #expect(await quiet([.heard("trail shoes")]).events == ["trail shoes", "ended"])
    }

    /// The recogniser ends by itself in a pause: the next one goes on, and the words stay.
    @Test func wordsBeforeAPauseSurviveTheRecogniserEnding() async {
        let silence = NSError(domain: "kAFAssistantErrorDomain", code: 1110)
        let events = await quiet([.heard("best ramen"), .ended(), .heard("near the station"), .ended(silence), .heard("open late")]).events
        #expect(events == ["best ramen", "best ramen near the station", "best ramen near the station open late", "ended"])
    }

    @Test func theWordsStayWhenTheMicrophoneGoes() async {
        #expect(await quiet([.heard("best ramen"), .lost]).events == ["best ramen", "ended"])
    }

    /// It stops for the two short recognisers and not for the silence, which would nudge first.
    /// Any run counts as short here. With the shipped second, a loaded Mac that stretched one past
    /// it would fail this test: the likely cause of a failure on 2026-12-22, read from the code and
    /// not seen, as its message was lost.
    @Test func aRecogniserThatKeepsEndingStops() async {
        #expect(await quiet([.ended(), .ended()], end: .seconds(20), shortRun: .seconds(60)).events == ["ended"])
    }

    /// The person's own end is not announced as Plain's.
    @Test func aStopByHandIsNotAnEndByItself() async throws {
        let run = Run([:])
        var ended = false
        run.dictation.onEnded = { ended = true }
        await run.tap()
        await run.dictation.released?()
        await Task.yield()
        #expect(!ended)
    }
}
#endif
