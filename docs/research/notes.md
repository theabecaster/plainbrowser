# Platform facts

What iOS, WebKit and Apple's frameworks really do, where Plain depends on it and the documentation
does not say it or says otherwise. Checked on iOS 27.2 unless a line says more. **Measured** means
seen in a simulator or on the test iPhone; **source** means read in WebKit's or an SDK's source;
**reported** means a forum or the press. What Plain decided from these facts is in
`docs/decisions.md`.

## WebKit

- **iOS 27 `WKWebView` additions:** `load(_ url:)`, `willSubmitForm`/`WKFormInfo`,
  `mainFrameNavigation`, `WKJSHandle`, `WKContentWorld.Configuration`,
  `WKHTTPCookieStore.getCookies(for:)`, `globalPrivacyControlEnabled`.
- **`WKProcessPool` has no effect** since iOS 15.
- **First web view:** 47 to 100+ ms, and the first load adds 100 to 150 ms while the network process
  starts. Later web views cost 2 to 8 ms. Warm one up after the first frame with `about:blank`.
- **Tab restore:** `interactionState` saves the back/forward history and scroll;
  `fetchData(of: .sessionStorage)` and `restoreData` (iOS 26) save sessionStorage. Restored loads
  count as app-initiated (WebKit bug 232486).
- **Thumbnails:** `takeSnapshot(configuration:)` with a small `snapshotWidth` and
  `afterScreenUpdates = false`. A full-size snapshot is 70+ MiB. Repeated `drawViewHierarchy`
  breaks a web view's animations.
- **Content rules:** at most 150,000 rules in one `WKContentRuleList`. Look a compiled list up by an
  identifier that holds the content hash. Compiles with the same identifier must run one after the
  other (WebKit bug 296313). No public API reports a block, but a blocked load fires a trusted
  `error` event on its element (measured): the Privacy Report counts those.
- **Frame rate:** WebKit holds page content near 60 fps and no public API lifts it (bug 294338).
  Native chrome runs at 120 Hz.
- **Process termination:** `webViewWebContentProcessDidTerminate` sometimes does not fire.
- **Security mode:** keep `WKWebpagePreferences.securityRestrictionMode = .none`;
  `.maximizeCompatibility` turns the JIT off.
- **Patching a page's API from a user script:** patch the prototype
  (`CredentialsContainer.prototype.get`), never the instance. JavaScriptCore can collect a DOM
  wrapper and remake it without the property (measured on about half of fresh pages).
- **Frames have no public list.** `evaluateJavaScript(_:in:in:)` needs a `WKFrameInfo`, which comes
  only from a delegate call or a script message. Plain records subframes from
  `decidePolicyFor navigationAction`, per main-frame document.
- **Pop-ups:** when `targetFrame == nil`, `createWebViewWith` must return a web view made from the
  configuration it is given, or `window.opener` breaks. No public API reports a window WebKit
  refused. `javaScriptCanOpenWindowsAutomatically` lives on the `WKPreferences` that every web view
  of the configuration shares.
- **Downloads:** return `.download` in `decidePolicyFor navigationResponse` for
  `Content-Disposition: attachment` or `!canShowMIMEType`;
  `WKNavigationAction.shouldPerformDownload` covers `<a download>`.
- **Google sign-in refuses embedded user agents,** so `applicationNameForUserAgent` must look like
  Safari's.
- **Not possible with public API:** a `beforeunload` hook, Web Push in `WKWebView`, the Viewport
  Segments and Device Posture web APIs.
- **Search suggestions:** Bing's `osjson` endpoint is dead.
- **A prohibited usage string turns off page scripts** (source, `DefaultWebBrowserChecks.mm`). If
  the Info.plist has `NSHomeKitUsageDescription`, `NSBluetoothAlwaysUsageDescription`,
  `NSPhotoLibraryUsageDescription`, `NSHealthShareUsageDescription`,
  `NSHealthUpdateUsageDescription`, `NSLocationAlwaysUsageDescription` or
  `NSLocationAlwaysAndWhenInUseUsageDescription`, WebKit logs "used prohibited usage string" and
  disables every injected script: Dark Pages, Reader, Translate, Summaries, post frames.
  `NSLocalNetworkUsageDescription`, `NSBonjourServices` and `NSPhotoLibraryAddUsageDescription` are
  allowed.
- **Private browsing:** UIKit has no "do not learn" flag for the keyboard, and `WKWebView` has no
  public keyboard-appearance control for a page's fields.

### Permissions

- **A camera, microphone or location that iOS denies never reaches `WKUIDelegate`** (source). WebKit
  checks the app's own authorization first. Not determined: it shows iOS's prompt itself, then asks
  the delegate. Denied or restricted: it refuses the page (`NotAllowedError`, `PERMISSION_DENIED`)
  without a callback. Plain hears those calls through `AccessRequestWatch`, installed only for a
  feature that is off.
- iOS ends the app when its camera, microphone or Photos access is turned off in Settings, and keeps
  it running for location and cellular data.
- A simulator's stand-in cameras skip WebKit's authorization check, and `simctl privacy` has no
  camera service.
- iOS has no call that says whether Local Network is allowed and none that asks. A Bonjour browser
  learns a refusal as `kDNSServiceErr_PolicyDenied` (-65570). The simulator never enforces it.

### Obscured insets and the bars

- **The `obscuredContentInsets` setter relayouts the page each time.** Animate bars with transform
  and alpha, never the web view's frame, `contentInset` or `additionalSafeAreaInsets`.
- `obscuredContentInsets.top` does not change the scroll view's `contentInset`. A page at offset 0
  draws its first lines under a top bar, so a top bar sets `scrollView.contentInset.top` too.
- **A fixed element sits at the obscured inset,** not at the web view's edge. WebKit fills the inset
  above a fixed or sticky element with that element's main color. No public API turns the fill off;
  an inset of 0 on that side has none.
- **WebKit's page top is the obscured inset.** A first commit, a history restore and
  `scrollTo(0, 0)` put the scroll offset at minus that inset. With an inset of 0 the first line
  lands under the controls, so Plain moves the page on to the range's start in the same
  `scrollViewDidScroll` pass (`keepPageTopUnderBar`).
- `setMinimumViewportInset(_:maximumViewportInset:)` sets CSS `svh` and `lvh` only.
- **A fixed header can stay about 1 pt low** after the insets changed every frame of a scroll
  (measured on a loaded Mac, 7 of 21 runs). It holds until the next inset change or scroll. This is
  WebKit's; `StickyHeaderTests` names the case instead of failing.
- **A frame change makes the page lay out again.** Resizing a web view every frame of a drag makes
  its lines jump. Plain freezes both sides of a divider and commits once per rest.

### Desktop and mobile sites

- `.recommended` content mode is always mobile on an iPhone, the Duo included. On an iPad it is
  desktop, but mobile in a window at most 375 pt wide and on an iPad mini.
- The mode belongs to the navigation: a page on screen keeps its mode when the window resizes.
- On an iPhone, desktop mode changes the user agent, `navigator.platform` and inline video, but the
  page's meta viewport is still honored.
- Safari on the Duo's inner screen asks for mobile sites (measured).

### Media

- **Element fullscreen:** Safari never offers the Fullscreen API on an iPhone. With
  `isElementFullscreenEnabled` on, sites show their own web player instead of iOS's. Plain follows
  the idiom, so a page never sees the API appear when the Duo unfolds.
- Sound with the phone locked, automatic picture in picture and lock-screen controls need the
  `audio` background mode. WebKit sets the audio session's category itself.
- An audible page keeps its process running when its web view leaves the window.
- The simulator has no picture in picture.
- WebKit refuses sound to a player that starts playing after the tap's own event has ended, when all
  media waits for a touch. TikTok's player starts late, so its embed is not held for a tap.

### Crashes and faults that are WebKit's or iOS's

- **Freeing a `WKWebView` can abort in Screen Time's teardown.** The stack holds
  `-[STScreenTimeConfigurationObserver dealloc]` and the message "Cannot remove an observer … for
  the key path "webBrowserSettings.hasMigrated"". Every web view that commits an http(s) page gets
  such an observer, and two queues race inside Screen Time (sibling of WebKit bug 303024). Seen
  once in a loaded test run, never in a crash report from users. Nothing in the app causes or
  avoids it. Report a test run that hits it as this crash, not as a flaky test.
- **A cookie request that carries a URL can read freed memory at launch.**
  `WKHTTPCookieStore.cookies(for:)` made before WebKit has read the app-bound domains crashes in
  `_platform_memmove` under `API::HTTPCookieStore::fetchCookies`. `allCookies()` carries no URL and
  is safe: use it for the first cookie request of a process.
- **Screen Time is built into `WKWebView`** since iOS 26 (`isBlockedByScreenTime`). A second
  `STWebpageController` would count usage twice and stack two covers. The cover is a view over the
  page: `takeSnapshot` and scripts still reach the page beneath it.
- A device-only safe-area regression of `WKWebView` in iOS 27.2 is reported (forum 853762).

## Links that belong to an app

- **WebKit hands a tapped link to its app by itself** (source, `NavigationState.mm`). It happens on
  `.allow`, for a main-frame navigation under a user gesture whose host differs from the page's, and
  not for Back or Forward. The load then fails with WebKit error 102, which is silent in Plain.
- **A load the app starts never opens an app,** and neither do its redirects. Plain checks those
  itself with `UIApplication.open(url, options: [.universalLinksOnly: true])`: it opens the app and
  answers true, or answers false with nothing on screen (measured: false within 161 ms).
- A server redirect calls `decidePolicyFor` again with the new address before the commit, so one hop
  can be checked with public API.
- `canOpenURL(_:)` is deprecated in iOS 27. An app cannot learn what is installed before opening.
- An app with the default-browser entitlement may not claim universal links for its own domains.
- `simctl openurl` sends a web link to Safari. Tests hand Plain a link through its own scheme.
- On a simulator, Shortcuts links test a handoff best: Maps and Health put system alerts over Plain.

## Sign-in, passkeys and passwords

- **`com.apple.developer.web-browser`** gives the default-browser choice, passkeys for every site in
  `WKWebView`, service workers, and AutoFill's Passwords button on web fields. Apple granted it to
  the App Store bundle id only. Plain Dev signs without it and steers sites to passwords
  (`WebEngine/SignIn.swift`).
- Without the entitlement every passkey request fails, and WebKit answers only after seconds.
- The simulator shows no AutoFill bar, even with the entitlement.
- **No third-party browser can offer "Save password?"** or write into the Passwords app.
- **Web passkeys never pass through Plain's code.** Under Stolen Device Protection, away from
  familiar places, a failed Face ID ends in iOS's sheet with no passcode field. That is the
  system's, in every browser.
- **WebKit cancels a passkey request when the web view leaves its window** (source,
  `cancelModalRequestIfViewLeftWindow`). The shell must never take the page's web view out of its
  window while a passkey sheet is up.

## AutoFill for addresses and cards

- WebKit maps contact tokens to `UITextContentType`, so the keyboard can suggest one value for one
  field. It maps no `cc-*` token, and no public API returns Safari's or Wallet's cards.
- `WKContentWorld.Configuration.autofillScriptingEnabled` (iOS 27) lets a script set an input's
  `autofilled` state. `allowAccessingClosedShadowRoots` opens closed shadow roots to that world.
- A Keychain item guarded by Face ID cannot sync, and a synced one cannot be guarded.
- The simulator's Keychain skips access control, so only a device proves the guard.
- Fill through the element's native setter, then send a bubbling `input` event, or React and Vue
  drop the value.

## Apple Pay and injected scripts

Injected scripts no longer turn Apple Pay off: WebKit commit 247095@main (bug 236254) removed the
check. Not seen with a Wallet card on a device.

## Printing and PDF

- `viewPrintFormatter()` lays the page out with print CSS and gives real pages.
- `createPDF` paints the screen's look, ignores print CSS and makes one tall page per 14,400 pt.
  Plain uses it only for the full-page screenshot.
- Lazy images that never came on screen print empty (WebKit bug 224547). Set `loading="eager"`
  first.
- Counting the pages of a print formatter blocks the calling thread until WebKit answers.
- Share a PDF as a file URL; raw `Data` arrives without its name.

## Translation

- `TranslationSession(installedSource:target:)` works without UI but cannot download languages. The
  download prompt needs SwiftUI's `.translationTask` on a view that stays in a window.
- Keep that view still while the download sheet is up, or the sheet closes itself (forum 783311).
- One batch holds one source language. Batch results may arrive out of order; match them by
  `clientIdentifier`.
- The simulator does not support the framework.
- `NLLanguageRecognizer` is unsure on short text and on close pairs such as Danish and Norwegian.

## On-device model: guardrails and refusals

- **Permissive guardrails cover `String` answers only.** Guided generation runs the default
  guardrails and refuses ordinary news. The same requests as `String` all answered (measured).
- With a `String` answer the model writes a refusal as text; no error is thrown. Asked to reply with
  only `[[NO SUMMARY]]` when it will not summarize, it does so in English and Spanish, also for a
  404 page and a login form.
- The model is slower to refuse a page than a page that asks for harm: only the second is refused.
- `rateLimited` is thrown only in the background. Use `respond`, not a stream, there.
- Apple documents nothing about the model in Low Power Mode or under heat.
- `SystemLanguageModel` runs on the device. `PrivateCloudComputeLanguageModel` is a separate type
  Plain never uses.

### Short tab titles

- The rules (`TitleShortener`) alone match a person's short title on 102 of the corpus's 130 real
  titles, and never make one longer (`TitleShortenerCorpus`).
- The model helps with store product lines and long headlines. Alone it rewrites titles and leaks
  its instructions on very short ones, so `ShortTitleGuard` accepts only the title's own words in
  order.
- About 0.2 s a title once the model is loaded, 0.5 to 1.0 s for the first.

### On-device model: shortening countdown labels

When the model reaches `maximumResponseTokens` it ends the answer early **without throwing**. The
caller must check the length.

## Page appearance, both ways

- **No browser engine lightens a dark page,** and `WKWebView` exposes neither Safari's Adaptive Dark
  Mode nor its reverse. Plain's engine does both (`WebEngine/DarkPagesEngine.swift`).
- `:root { color-scheme: light !important }` in an adopted sheet of the engine's world wins over the
  page's `<meta name=color-scheme content=dark>` (tested).
- **A web view outside a window ignores `overrideUserInterfaceStyle`** but honors
  `traitOverrides.userInterfaceStyle`. A trait change updates the page live, without a reload.
- `cssRules` of another origin's sheet is null in WebKit; reading it again with a CORS `fetch` uses
  the HTTP cache.
- **A root filter is the wrong tool:** it turns the dark parts of a light page light and washes
  colors out.
- A rule inserted into a sheet in the middle of a slice makes the next `getComputedStyle` restyle
  the whole page. Add patch rules at the end of a slice.
- Drawing an SVG on the main thread to judge its colors costs 14 to 30 ms. Read its source instead.
- Cost on a page of 6,300 elements and 4,000 rules: about 45 ms of script in either direction, off
  the scroll path.

## Browser bars on a scroll

What other browsers do, for the bar's rules (`docs/decisions.md`):

- No browser keeps a full or a slim tab row while someone reads. The tabs leave with the toolbar and
  come back with it.

### Safari: the bar on a move up

- Safari brings the bar and its tabs back on a move up anywhere in the page, not only at the top.
- Apple's minimizing bars do the same: `.onScrollDown` "expands when scrolling back up".
- Apple publishes no distance or speed. Chrome's dead zone is 10 pt and Firefox commits at 20 pt.

## State-driven presentation in UIKit

- **Observation:** UIKit tracks `@Observable` reads in `updateProperties()`, `layoutSubviews()`,
  `updateConstraints()`, `draw(_:)` and a button's `configurationUpdateHandler`. They run on the next
  update pass, not in the tap's own turn. A handler reads the owner, never a rendered copy.
- `present` during another presentation does nothing. `presentationControllerDidDismiss` is not
  called for a dismissal made in code.
- `UIView.frame` is undefined under a transform. Set bounds and center.
- **Safe area under a transform:** a child view first laid out while moved off screen gets no safe
  area, and UIKit does not work it out again. Move it with a layer animation.
- **A system bar item can lose the next tap** when `item.image` or `setSymbolImage` changes in the
  first tap's turn. Changing only `isSelected` or `badge` loses none (measured on the Duo).

## Motion

- `CADisableMinimumFrameDurationOnPhone = true` is needed for 120 Hz.
- `UIView.animate(_:changes:completion:)` with a SwiftUI animation retargets from the value on screen
  and keeps the velocity. When a retargeted run's completion fires is not documented, so a
  completion never writes state.
- `preferredTransition = .zoom` needs a stable id from its closure, not a view.
- Liquid Glass goes on the control layer only, never glass on glass.
- A `CATransaction` with none open around it commits at once: end values in one and animations in
  the next show the end for a frame or two. Put both in one transaction.
- A symbol image's box is not centered on the circle it draws, so a turned `arrow.clockwise` wobbles
  (forum 759373). Plain draws its refresh arrow.
- No waveform access exists for the Taptic Engine. A continuous haptic event lasts at most 30 s.

## iPhone Duo

- **No API says "this is a Duo"** or gives its posture. Layout comes from size classes, bounds and
  reserved regions.
- **Size classes:** outer screen compact by regular; inner screen regular by regular; inner screen in
  Split View compact width. A Pro Max on its side is regular width and compact height.
- **Sizes:** inner screen 951 by 669 pt with the vertical bar's 84 pt column on the trailing edge;
  outer screen 466 by 678.
- **Fold and unfold** are a size and trait change of the same scene. Partly opening changes only the
  reserved regions. Transient sizes come through; ignore them.
- **`reservedRegions(kind: .division, options: .includeInactive)`** reports the crease as 40 pt
  wide, flat (`isActive` false) and partly open (true). `.occlusion` reports the status items.
- **`UIArrangementViewController`:** never inside or around a scroll view, a split view or a tab view
  controller. It has no delegate; read `state(for:)` in layout. A primary with a fixed width that
  crosses the active division hides both views, so a page that spans the fold must not be in it. In
  a portrait-shaped area it does not split side by side.
- **The vertical bar:**
  - Turn it off with `preferredVerticalBarBehavior = .disabled` and
    `setNeedsUpdateOfVerticalBarConfiguration()`. `verticalBarEdge` still reports the edge then.
  - An item with a custom view goes vertical only when `axisBehavior` is `.verticalPreferred`. Its
    slot is the view's height plus 10 pt; 38 pt matches the system's buttons.
  - It takes its light or dark style from the navigation controller, not from the toolbar.
  - A scale animated on an image view that already has one is drawn as the two multiplied. Animate a
    plain view around it.
- **Windows:** several windows of one app run on the inner screen only, about 385 pt wide in Split
  View. An app cannot ask for a size or a place. Removing the app's card discards its scenes;
  `didDiscardSceneSessions` comes at the next launch.
- **Simulator:** the fold state is set only through Device Hub (`scripts/duo-fold.sh`). Never use
  `screenConfig power`: it crashes SpringBoard. `XCUIApplication.webViews.count` counts several
  elements for one web view. Home does not put the app in the background.
- **Screenshots:** `xcrun simctl io <udid> enumerate`, then `screenshot --display=<id>`, and
  `--mask=black` for the display's corners. On a device: `xcrun devicectl device capture screenshot
  --device <udid> --destination out.png [--display-unique-id <id>]`.

### Concentric corners and the display's corners

- `UIView.cornerConfiguration` with `.containerConcentric(minimum:)` takes the nearest ancestor with a
  configuration, else the display. Corners read: iPhone 17 62 pt, SE 0, Duo outer 59 on the right
  and 8 at the hinge, Duo inner 55.
- The display is known a layout pass after the view joins the window; before that the radius is the
  minimum.
- A radius is never over half the view's shorter side.
- A `UIGlassEffect` view takes its shape only from `cornerConfiguration`, not from
  `layer.cornerRadius`.

## Alternate app icons

`setAlternateIconName` fails for an iPhone app on a Mac, and macOS has no alternate icon API. The
picker shows only where `supportsAlternateIcons && !isiOSAppOnMac` (`AppIconSupport`).

## An iPhone app on a Mac

Not checked on a Mac: haptics are silent, trackpad scrolls do not start pan gestures, the window has a
phone's shape, Settings links and "Show in Files" have no iOS app to open.

## Is Plain the default browser?

- `UIApplication.isDefault(.webBrowser)` answers **at most four times a year**, then throws
  `CategoryDefaultError.rateLimited` with a date to retry. Plain keeps each answer with its date and
  asks sparingly (`DefaultBrowserStatus`).
- A web link that another app opens in Plain proves it without asking.

## Import from another browser

- Safari's export is a ZIP. Its file names are localized, so files are recognized by content.
  `Bookmarks.html` holds the reading list in the folder `com.apple.ReadingList`.
- BrowserKit's `BEBrowserDataImportManager` (iOS 26.4) shows the system's import sheet. It needs the
  browser entitlement and cannot be tested in a simulator.
- Chrome's history comes only through Google Takeout.

## System integration

- App Intents metadata is taken from each target's own sources, so an intent that opens the app from a
  control must be compiled into the app and the widget extension. A URL scheme does not open the app
  from a control (forum 758911).
- App Shortcut phrases need `\(.applicationName)`; a parameter in one must be an entity or an enum.
- A Spotlight item without an `expirationDate` expires after about 30 days.
- Handoff gives web pages to a browser only when it is the default one.

## Share extension

- A custom share extension gets only the large detent: `preferredContentSize` and detents are
  ignored (forum 694643).
- `modalPresentationStyle = .overFullScreen`, set in the principal view controller's initializers,
  presents it with no sheet, so the extension draws its own card. `viewDidLoad` is too late.

## Notifications

- `apns-collapse-id` replaces a row and is at most 64 bytes. `thread-id` only groups. There is no
  remove-by-thread call.
- APNs keeps **one** undelivered notification per app, not one per collapse id.
- The notification extension has about 30 s and 24 MB (reported). If it does not answer, the original
  content shows. It does not run when alerts are off.
- The notification extension may go on after it called the content handler, under
  `ProcessInfo.performExpiringActivity`: on an iPhone 14 Pro all of 16 short requests (150 to 330 ms) made that
  way finished, and a burst of 10 pushes ran in one process. iOS promises no length of time.
- Hiding a push needs `com.apple.developer.usernotifications.filtering`
  (`docs/messages-followups.md`).
- `%u` in a hidden-preview placeholder is the system's count of rows, not an app count.

## Live Activities

- The card's timer text is the only thing that moves without an update: `Text(timerInterval:)`,
  `.timer` and a date-relative `ProgressView`, which takes no custom style. It cannot change its
  format when the time crosses an hour, and has no "1h" form.
- An animation lasts at most 2 s and plays only on an update.
- Attributes and state together are at most 4 KB. A Lock Screen card over 160 pt may be cut.
- No haptic can come from a card or its intent.
- **A tap:** the intent runs in the app's process. A `Toggle` shows its "on" look at once, from a copy
  made before the tap; a `Button` does not. `invalidatableContent` dims the row until the app's
  update is drawn. XCUITest cannot read a card toggle's state.
- **`privacySensitive` does not follow Show Previews.** It redacts only where Allow Access When Locked
  is off, so Plain leaves names and words out of the card itself.

### Live Activities on narrow islands

- The environment's `isDynamicIslandLimitedInWidth` is the cue, never the device model.
- `GeometryReader` and `ViewThatFits` in the compact trailing region leave a narrow island empty or
  cut the time. A fixed size with `minimumScaleFactor` draws it whole.

### A Live Activity that renders blank on a device

`.fixedSize()` on `Text(timerInterval:)` in the Lock Screen view draws an empty card on a device, while
the simulator draws it right. Size the time by a hidden template ("0:00:00") with the timer over it.
A card's look needs a device check.

### A countdown card while Plain is closed

- The server's push starts the card, wakes Plain in the background and gives it time to run. The
  message's own push runs the notification extension. Their order is not promised.
- **The extension cannot redraw a card:** `Activity.activities` is empty there. A record it writes
  after the first draw shows only at the next update.
- An update at the card's own timestamp is not drawn on a card a push started. The server sends a
  second push at priority 10; priority 5 can come minutes late.

## Emoji

- iOS has no public emoji picker and no emoji keyboard type. A responder whose `textInputMode` returns
  the mode with `primaryLanguage == "emoji"` asks for that keyboard. Someone who turned it off gets
  their own.
- `Unicode.Scalar.Properties.isEmoji` is true for digits, `#` and `*`. An emoji newer than the phone
  has an unassigned scalar in U+1F000 to U+1FAFF.

## Package codes

`DataDetector` finds shipment numbers, but its `trackingURL` goes through Apple and its carrier can be
wrong. Plain builds the carrier's address itself.

## People Nearby

- `NWListener` and `NWBrowser` with `includePeerToPeer` find phones on the same Wi-Fi and phones with no
  shared network. Bonjour keeps a service listed for minutes after the phone has gone, so a found
  phone counts only while it answers a connection.
- Multipeer Connectivity is deprecated in iOS 27. Wi-Fi Aware needs devices paired first.

## Tools

- **Install and launch:** `xcrun devicectl device install app --device <udid> <app>`, then
  `devicectl device process launch --terminate-existing --console <bundle id>`.
- **Test results:** `xcrun xcresulttool get test-results summary|tests|metrics --path R.xcresult`.
- **Hitch trace:** `xcrun xctrace record --template 'Animation Hitches' --device <UDID> --time-limit
  20s --no-prompt --attach <app> --output t.trace`, then `xctrace export --toc`.
- `XCTHitchMetric` records nothing on a simulator. `XCTMemoryMetric`'s Memory Physical is a change over
  the block, not the footprint.
- **MetricKit:** iOS 27 replaces `MXMetricManager` with the Swift `MetricManager` and
  `ScrollHitchTimeMetric` with `HitchTimeMetric`.
- **Icon Composer:** `/Applications/Xcode.app/Contents/Applications/Icon
  Composer.app/Contents/Executables/ictool <x.icon> --export-image --output-file o.png --platform iOS
  --rendition Default|Dark|TintedDark --width 1024 --height 1024 --scale 1`.
