#if canImport(UIKit)
import Foundation
import Testing
@testable import ShellUI

/// The system's "no" to a new window may come on any thread: the handler runs there without Swift's
/// isolation check ending the app (b91's tilt crash shape), and `failed` runs on the main actor.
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
