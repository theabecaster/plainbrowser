import PerfSignposts
import UIKit

// Time before `main` (dyld, static initializers) is in neither interval.
let launchInterval = Signposts.signposter.beginInterval(Signposts.launch)
let launchFirstFrameInterval = Signposts.signposter.beginInterval(Signposts.launchFirstFrame)

#if DEBUG
// Before `UIApplicationMain`, so every UIKit animation start enters the ledger.
TestAnimationIdle.balanceFreedStatesIfTesting(beforeLaunch: true)
#endif

_ = UIApplicationMain(
    CommandLine.argc, CommandLine.unsafeArgv, NSStringFromClass(PlainApplication.self), NSStringFromClass(AppDelegate.self)
)
