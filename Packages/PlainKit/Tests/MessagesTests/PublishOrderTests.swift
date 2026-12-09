@testable import Messages
import Testing

/// `publishAll` calls overlap: only lists read later than the ones already sent go out.
struct PublishOrderTests {
    @Test func theOlderReadNeverLandsLast() {
        var order = PublishOrder()
        let first = order.begin(), second = order.begin()
        // The second finishes first: its lists go, and the first's (read earlier) do not.
        let newer = order.take(second), older = order.take(first)
        #expect(newer)
        #expect(!older)
    }

    @Test func callsThatDoNotOverlapAllSend() {
        var order = PublishOrder()
        for _ in 0..<3 {
            let turn = order.begin()
            let sent = order.take(turn)
            #expect(sent)
        }
    }

    @Test func aNewerCallThatCouldNotReadHoldsNothingBack() {
        var order = PublishOrder()
        let first = order.begin()
        // A second call begins and fails its read: it never asks to send.
        _ = order.begin()
        let sent = order.take(first)
        #expect(sent)
        // And the next one still sends.
        let third = order.begin()
        let next = order.take(third)
        #expect(next)
    }

    @Test func inOrderBothSend() {
        var order = PublishOrder()
        let first = order.begin(), second = order.begin()
        let a = order.take(first), b = order.take(second)
        #expect(a)
        #expect(b)
    }
}
