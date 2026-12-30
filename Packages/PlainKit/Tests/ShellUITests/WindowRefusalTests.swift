#if canImport(UIKit)
import Foundation
import Testing
@testable import ShellUI

/// The system may answer on any thread: the handler runs there without Swift's isolation check
/// ending the app, and `failed` runs on the main actor.
@Suite struct WindowRefusalTests {
    @MainActor @Test func aRefusalOffTheMainThreadReachesTheMainActor() async {
        var ran = false
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            nonisolated(unsafe) let refusal = Windows.refusal {
                ran = true
                done.resume()
            }
            DispatchQueue.global(qos: .userInitiated).async {
                refusal(CocoaError(.userCancelled))
            }
        }
        #expect(ran)
    }
}
#endif
