import Foundation
@testable import Plain
import XCTest

/// A background refresh's expiration handler: iOS does not say which thread calls it. It runs off
/// the main thread without Swift's isolation check ending the app (b91's tilt crash shape) and
/// cancels the work.
@MainActor
final class BackgroundTaskExpirationTests: XCTestCase {
    func testTheExpirationRunsOffTheMainThreadAndCancels() {
        // Work that runs until it is cancelled.
        let work = Task<Void, Never> { while !Task.isCancelled { await Task.yield() } }
        nonisolated(unsafe) let expire = AppServices.expiration(cancelling: work)
        let done = expectation(description: "expired off the main thread")
        DispatchQueue.global(qos: .utility).async {
            expire()
            XCTAssertFalse(Thread.isMainThread)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(work.isCancelled)
    }
}
