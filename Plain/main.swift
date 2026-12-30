import PerfSignposts
import UIKit

// The earliest point the app's own code runs. `launch` ends when the search field becomes first
// responder (SceneDelegate). Time before `main` (dyld, static initializers) is in neither interval.
let launchInterval = Signposts.signposter.beginInterval(Signposts.launch)
// For the perf gate: ends at the first frame of the first window (SceneDelegate).
let launchFirstFrameInterval = Signposts.signposter.beginInterval(Signposts.launchFirstFrame)

#if DEBUG
// Before `UIApplicationMain`, so every UIKit animation start enters the ledger.
TestAnimationIdle.balanceFreedStatesIfTesting(beforeLaunch: true)
#endif

_ = UIApplicationMain(
    CommandLine.argc, CommandLine.unsafeArgv, NSStringFromClass(PlainApplication.self), NSStringFromClass(AppDelegate.self)
)
