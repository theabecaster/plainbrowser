import BrowserCore
import PerfSignposts
import UIKit

// The earliest point the app's own code runs. The `launch` interval starts here and ends when the
// search field becomes first responder (SceneDelegate). Time before `main` (dyld, static
// initializers) is outside it, and outside `launch.firstFrame` too.
let launchInterval = Signposts.signposter.beginInterval(Signposts.launch)
// Cold launch for the perf gate: ends at the first frame of the first window (SceneDelegate).
let launchFirstFrameInterval = Signposts.signposter.beginInterval(Signposts.launchFirstFrame)

// A test build on real data, opened any other way than for its probe, runs none of the app:
// decided here, before anything of the app's own exists (`TestBuildGuard`, `StoppedLaunch.swift`).
let appDelegate: AnyClass = TestBuildGuard.current == .stopped ? StoppedAppDelegate.self : AppDelegate.self
_ = UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(appDelegate))
