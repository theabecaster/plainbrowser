#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// SwiftUI may resolve a dynamic color on its render thread: the sign-up's problem ink must resolve
/// off the main thread without Swift's isolation check ending the app (the shape of b91's tilt crash).
@Suite struct PassportInkTests {
    @MainActor @Test func theProblemInkResolvesOffTheMainThread() async {
        let ink = PassportInk.problem()
        let dark = UITraitCollection(userInterfaceStyle: .dark), light = UITraitCollection(userInterfaceStyle: .light)
        let (inDark, inLight, offMain) = await withCheckedContinuation { (done: CheckedContinuation<(UIColor, UIColor, Bool), Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                done.resume(returning: (ink.resolvedColor(with: dark), ink.resolvedColor(with: light), !Thread.isMainThread))
            }
        }
        #expect(offMain)
        #expect(inDark == UIColor.systemRed.resolvedColor(with: dark))
        #expect(inLight == UIColor(red: 0.72, green: 0.11, blue: 0.10, alpha: 1))
    }
}
#endif
