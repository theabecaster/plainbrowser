#if os(iOS)
import CoreMotion
import Foundation
import Synchronization
import Testing
@testable import FeatureUI

/// CoreMotion calls the tilt's handler on the motion queue, never the main thread. b91 (2026-12-16)
/// wrote it inside the main-actor tilt, so it was the main actor's, and Swift's check ended the app
/// on the first sample on every real phone; a simulator has no motion, so no test met it. Here the
/// handler runs on a queue of its own, as CoreMotion runs it, without a sensor.
@Suite struct PassportTiltMotionTests {
    /// Taken where the tilt makes it (the main actor), called where CoreMotion calls it.
    @MainActor @Test func theMotionHandlerRunsOffTheMainThread() async {
        let feed = PassportTiltFeed()
        feed.publishes = false
        nonisolated(unsafe) let handler = PassportTilt.motionHandler(feed: feed)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let offMain = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            queue.addOperation {
                // No sample: the call itself is what trapped (the isolation check on entry).
                handler(nil, nil)
                done.resume(returning: !Thread.isMainThread)
            }
        }
        #expect(offMain)
        #expect(feed.latest == .zero, "no sample, nothing delivered")
    }

    @Test func aSampleOnTheMotionQueueReachesTheFeed() async {
        let feed = PassportTiltFeed()
        feed.publishes = false
        let received = Mutex<SIMD2<Float>?>(nil)
        feed.sink = { value, _ in received.withLock { $0 = value } }
        let queue = OperationQueue()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.addOperation {
                // Roll 0.3 and pitch 0.9 radian: halfway right, halfway up from a phone held at 0.6.
                PassportTilt.deliver(roll: 0.3, pitch: 0.9, to: feed)
                done.resume()
            }
        }
        #expect(abs(feed.latest.width - 0.5) < 1e-9 && abs(feed.latest.height - 0.5) < 1e-9)
        #expect(received.withLock { $0 } == SIMD2(0.5, 0.5))
    }
}
#endif
