import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// A background wake collects what waits in the queue (protocol §7 rule 1).
extension MessagesEngine {
    /// Read, stored and acknowledged as in front (`drainQueue`), then told as delivered. Nobody
    /// looks: nothing counts as read, no connection shows, and pictures wait (`picturesWait`). Ends
    /// by itself, at its limit from `start`, or soon after iOS cancels the wake; the next read goes
    /// on from what is stored.
    func collectAway(since start: ContinuousClock.Instant) async {
        guard let s = scope, s.live, !active, !s.collectsAway, !updateRequired, !hasUnreadableBootState else { return }
        s.collectsAway = true
        s.picturesWait = true
        let (ended, end) = AsyncStream<Void>.makeStream()
        let limit = start + .seconds(config.awayCollectLimit), settle = config.awayCollectSettle
        let work = Task {
            await self.collectAwayNow()
            s.collectsAway = false
            end.finish()
        }
        // A batch being stored does not hear the cancel. It is waited for only so long: what is not
        // committed by then comes again.
        let stop: @Sendable () -> Void = {
            work.cancel()
            Task {
                try? await Task.sleep(for: .seconds(settle))
                end.finish()
            }
        }
        let timer = Task {
            try? await Task.sleep(until: limit, clock: .continuous)
            if !Task.isCancelled { stop() }
        }
        // Its own task: a cancelled one would not wait.
        let waiting = Task { for await _ in ended {} }
        await withTaskCancellationHandler { await waiting.value } onCancel: { stop() }
        timer.cancel()
    }

    private func collectAwayNow() async {
        // The countdown cards' pass of the same wake may be reading it.
        while queueDrains > 0, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        guard !Task.isCancelled, !active else { return }
        let before = await committedQueue()
        let isAtEnd = await drainQueue()
        if isAtEnd {
            notifyCountdownDrained()
            if await hasAnyHeldCommits() { await resumeHeld(from: nil) }
        }
        // No loop sends in the background. Opened meanwhile, Plain's own goes on.
        while !Task.isCancelled, !active {
            await drainOutbox()
            guard draining else { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // The account's other devices read from the log what this one acknowledged.
        guard !Task.isCancelled, !active, await committedQueue() > before else { return }
        await flushHistory(byItself: true)
    }
}
