# WebKit and Screen Time: a crash when a web view is freed (Apple's bug)

Lane screentime-teardown, 2026-12-17. A bug report for Apple is drafted, not sent.

## What happens

The process aborts on the main thread while a `WKWebView` is freed:

```
Foundation  -[NSKeyValueNestedProperty object:didRemoveObservance:recurse:]   (throws)
Foundation  -[NSObject(NSKeyValueObserverRegistration) removeObserver:forKeyPath:context:]
ScreenTime  -[STScreenTimeConfigurationObserver dealloc]
WebKit      -[WKWebView _uninstallScreenTimeWebpageController]
WebKit      -[WKWebView dealloc]
```

`NSInternalInconsistencyException`: "Cannot remove an observer <STScreenTimeConfigurationObserver>
for the key path "webBrowserSettings.hasMigrated" from <STScreenTimeWebBrowserSettingsObserver>, most
likely because the value for the key "webBrowserSettings" has changed without an appropriate KVO
notification being sent."

Seen once: a loaded WebEngineTests run on test Mac 1 (iOS 27.2 simulator, load 69), when a test's
harness window was freed (`build/flakes-5-proof/jobD/`). None of the six TestFlight crash reports in
`build/testflight-crashes/` (builds 2611280102 to 2612160705) has it.

## Why: Apple's code only

- Every web view in a window that has committed an http(s) page gets a `WKScreenTimeConfigurationObserver`
  (WebKit `WKWebView.mm`, `_installScreenTimeWebpageControllerIfNeeded`, called from
  `_updateScreenTimeBasedOnWindowVisibility`). It makes an `STScreenTimeConfigurationObserver` with
  WebKit's serial queue `com.apple.WebKit.ScreenTimeUpdateQueue` and frees it in `WKWebView dealloc`.
- `STScreenTimeConfigurationObserver initWithUpdateQueue:` (ScreenTime.framework, iOS 27.2 simulator,
  disassembled) makes its own private `STScreenTimeWebBrowserSettingsObserver` on that same queue and
  adds three KVO observers to it in init; `dealloc` removes them. The app never sees either object.
- The settings observer (ScreenTimeCore, Swift) sets `webBrowserSettings` when Screen Time answers;
  it is given the update queue at init (inferred: the setter runs there, not seen in a trace). Adding and removing the nested key path happen on the main thread. A change
  between the two that the nested observance does not see (a cross-thread race) leaves it on the old
  value, and the removal throws.
- The same class of bug, on the sibling key path `configuration.enforcesChildRestrictions`, was
  WebKit bug 303024 (REGRESSION iOS 26.1, fixed in 307131@main by making the update queue serial;
  an Apple engineer on forum thread 824225 says fixed in iOS 26.5). Comment 12 there reports the
  dealloc variant on macOS 27.0.1, after that fix. Forum threads 809860, 824225, 825805 report it
  from apps that do nothing with Screen Time; app-side workarounds tried there did not help.

## What Plain does, and why it cannot cause or avoid it

- The pool frees web views only on the main thread (WebEngine is main-actor by default): tab close
  and discard, memory warnings included, go through `tearDown`; side web views through
  `releaseAuxiliaryWebView` and `discardEmbed`. Never during a KVO callback, never twice. Freeing state (in a window or not, loading or not) does not
  matter: the bad registration is made when Screen Time's answer lands, and dealloc only reveals it.
- The only lever would be to free fewer web views (every tab's web view is freed sooner or later)
  or to turn Screen Time off (a private preference, and against the rule).
- Users can hit it in principle: every tab that loads an http(s) page makes one observer. The race
  needs Screen Time's answer to land as the observer starts; on phones this is rare, and no report
  so far.

## Repro

Not reproduced. A stress test with no Plain code (plain `WKWebView`s in a window, 8 at a time, each
loading a local http page, then freed; half at once, half 20 ms later) made and freed 8,000 web
views in 10 iOS package runs beside a clean-build loop (load 94 to 131): 0 crashes (2026-12-17,
`build/screentime-teardown-proof/stress1/`, test kept as `diag-stress-test.patch`, not merged).
The race needs Screen Time's answer to land in a short window; one hit in a few thousand loaded
web views is all we have.

A Codex read of the pool, harness and crash (one round, `codex1.txt`) found no app path that frees
a web view off the main thread, twice or from a KVO callback, no app KVO on Screen Time objects,
and no app-side change that removes the cause.

What to do: nothing in Plain. If it shows up in TestFlight crash reports, file the report; a test
run that hits it is reported as this crash, not as a flaky test.

Report text for Apple: `build/lead/webkit-feedback/3-screentime-teardown.txt` (not filed).
