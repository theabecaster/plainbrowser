import Foundation
@testable import Plain
import XCTest

/// iOS does not say which thread calls the expiration handler: it must run off the main thread
/// without Swift's isolation check ending the app.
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
