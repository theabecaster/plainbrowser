#if canImport(UIKit)
import Foundation
import Testing
import UIKit
@testable import DesignSystem

/// Never traps on Swift's isolation check, as a provider written in main-actor code does.
@Suite struct PaperAnyThreadTests {
    @MainActor @Test func paperResolvesOffTheMainThread() async {
        let paper = Paper.makeDynamicColor()
        let traits = UITraitCollection(userInterfaceStyle: .light)
        let (color, offMain) = await withCheckedContinuation { (done: CheckedContinuation<(UIColor, Bool), Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                done.resume(returning: (paper.resolvedColor(with: traits), !Thread.isMainThread))
            }
        }
        #expect(offMain)
        var alpha: CGFloat = 0
        color.getWhite(nil, alpha: &alpha)
        #expect(alpha == 1, "the flat Paper color")
    }
}
#endif
