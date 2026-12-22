import BrowserCore
import Testing

/// Toasts behind a sheet: none lost, failures first, old news not replayed.
struct WaitingToastsTests {
    @Test func failuresFirstThenInOrder() {
        var waiting = WaitingToasts<String>()
        waiting.add("a.txt downloaded")
        waiting.add("b.txt didn't download", isFailure: true)
        waiting.add("c.txt downloaded")
        waiting.add("Not sent to Ben", isFailure: true)
        var shown: [String] = []
        while let next = waiting.next() { shown.append(next) }
        #expect(shown == ["b.txt didn't download", "Not sent to Ben", "a.txt downloaded", "c.txt downloaded"])
    }

    @Test func aboutTheSameThingTakesItsPlace() {
        var waiting = WaitingToasts<String>()
        waiting.add("Saving as PDF…", id: "pdf")
        waiting.add("a.txt downloaded", id: "a")
        waiting.add("This page couldn't be saved as a PDF", id: "pdf", isFailure: true)
        waiting.remove("a")
        #expect(waiting.next() == "This page couldn't be saved as a PDF")
        #expect(waiting.next() == nil)
    }

    @Test func oldNewsIsDroppedAndAnOldFailureIsNot() {
        var waiting = WaitingToasts<String>()
        let start = ContinuousClock.now
        waiting.add("downloaded", at: start)
        waiting.add("didn't download", isFailure: true, at: start)
        waiting.add("just now", at: start + .seconds(121))
        let later = start + .seconds(122)
        #expect(waiting.next(at: later) == "didn't download")
        #expect(waiting.next(at: later) == "just now")
        #expect(waiting.next(at: later) == nil)
    }
}
