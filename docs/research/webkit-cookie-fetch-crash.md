# WebKit: a crash in the first cookie fetch at launch (test runs only)

Lane ci-green-3, 2026-12-17. A bug report for Apple, drafted here, not sent.

## What happens

Plain ends with `EXC_BAD_ACCESS (SIGSEGV)` 4 to 5 s after a launch, on the main thread:

```
libsystem_platform.dylib  _platform_memmove
WebKit  API::HTTPCookieStore::fetchCookies<Messages::WebCookieManager::GetCookies>(...)::'lambda'(...)
        ::call(HashSet<RegistrableDomain> const&)
WebKit  WebsiteDataStore::getAppBoundDomains(...)::$_0::call(...)
WebKit  WebsiteDataStore::ensureAppBoundDomains(...)::$_0::operator()()::'lambda'()::call()
JavaScriptCore  WTF::RunLoop::performWork()
CoreFoundation  __CFRunLoopDoSource0 ...
UIKitCore  UIApplicationMain
```

Plain's only call on that path at launch is `SessionCookieKeeper.check()`: the store's
`WKHTTPCookieStore` asked for the marker cookie (`cookies(for:)`), then `allCookies()` when the
marker is gone. No Plain frame calls WebKit off the main thread in any of the reports.

## Where it was seen

Six crash reports with this stack, all in UI test runs on the test Macs (iOS 27.2 simulator,
Xcode 27.3), every one 4 to 5 s after the app's launch:

| Mac | Date | Test |
|---|---|---|
| test Mac 1 | 2026-12-10 (2) | NoticesCaptureTests and a capture run |
| test Mac 1 | 2026-12-11 | NewDeviceJoinTests/testAFullAccountSaysWhereAndOKCloses |
| test Mac 2 | 2026-12-14 | a full gate |
| test Mac 2 | 2026-12-16 | a full gate |
| test Mac 1 | 2026-12-16 | LaunchTests/testRelaunchWithTabsShowsTheLastTabOnTheFirstScreen (b97's gate) |

The reports are kept in `build/ci-green-3-proof/cookie/reports/` (gitignored). TestFlight's crash
reports for the same 10 days hold none of it (lead, 2026-12-17).

What the test runs do that the app does not: they use a store of their own
(`WKWebsiteDataStore(forIdentifier:)`, `AppWebsiteData`, test isolation) where the app uses
`.default()`, and they remove older runs' stores at launch (`IsolatedStores.prune`).

## What did not reproduce it

On the iPhone 17 simulator (package tests, 5 runs of 40 rounds each, 600 rounds in all, 0 crashes):

- fresh persistent stores, each asked for all its cookies twice at once;
- a store let go before its first fetch answers (only the cookie store kept, as the keeper does);
- a new store's first fetches while three older stores are removed (the isolated launch's prune).

The launch test itself, 20 relaunches on this Mac: 0 crashes.

Plain keeps every store it uses alive for the run (a static for Personal's, a dictionary for the
profiles'), so a store freed under a fetch is not the cause in the app's own path.

## Reading

A memory error inside WebKit's cookie filter for app-bound domains, at the first cookie fetch of a
store, under a test run's launch. Plain's use is the documented API on the main thread. Until it
reproduces on demand, no change in Plain: a guess would not be proven to fix it. The gates name it:
a test that fails with "crashed" and this stack in its report is this crash.

## For Apple

Feedback: "Crash in API::HTTPCookieStore::fetchCookies via WebsiteDataStore::ensureAppBoundDomains
at app launch (iOS 27.2 simulator)". Attach one report, the stack above, the store kind
(`WKWebsiteDataStore(forIdentifier:)`), and the call (`WKHTTPCookieStore.allCookies()` within
seconds of launch). Not reproducible on demand.
