# Links that belong to an app

Research and plan, 2026-12-04 (lane `app-links`). Owner's ask, as clarified the same day: do
what Safari does. When a link Plain opens belongs to an installed app (a universal link: an
https link an app claims, for example Spotify, Instagram, Maps, YouTube), go straight to the
app, with no question and no page flashing first. That covers links arriving from the system
(Plain is the default browser) and links the user taps in a page, a Messages chat or Site
Comments. Links in Site Comments open in a new tab. Custom schemes (`spotify:`) may keep a
confirmation, as in Safari. Other apps linking into Plain is out of scope.

Status: built on branch `app-links` (2026-12-04), simulator gates passed; section 12 says what
was built and what differs from the plan. The device checks in section 9 are open.

## 1. Bottom line

- **Tapped links in a page already work like Safari, through WebKit.** When the delegate answers
  `.allow` to a main-frame navigation that a user gesture started, and the target host differs
  from the page's, WebKit asks LaunchServices to open it as an app link and drops the load when
  an app took it. Same-host taps, back/forward, and every load Plain starts itself (`load(_:)`:
  the address bar, links from other apps, Messages, restores) never try the app. Source: WebKit
  (section 2.1).
- **Plain's own loads need Plain's own check.** For a link from another app, a chat or a
  comment, Plain calls `UIApplication.open(url, options: [.universalLinksOnly: true])` first.
  It opens the app and answers true, or answers false without showing anything when no
  installed app claims the link. Only on false does Plain open its tab. Measured in the
  simulator: 4 to 161 ms for a no-app answer, 37 to 385 ms when an app opened (section 3).
- **Redirects are the real gap today.** The system already hands a claimed link straight to
  its app; Plain only receives links no app claimed, and most of those that end in an app go
  through a tracker first (`t.co`, `l.instagram.com`, mail and ad click tracking). Safari
  follows such a chain into the app; Plain's own loads cannot, because WebKit never tries app
  links for loads the app started. Plain checks each GET redirect of a load it started from
  outside, before the page commits, with the same call. The simulator shows the redirect
  reaches `decidePolicyFor` with its new address, so this needs no private API.
- **The way back to Plain** is Safari's: a long press on a page link, then Open in New Tab
  (Plain's own load never hands off); after a handoff from outside, the app's own "open in
  browser" or the system's link at the top right, which iOS remembers per domain. Plain adds no
  setting and no remembered list of its own; it only refuses to send the same link back to the
  same app within a minute (no ping-pong).
- **Custom schemes keep one question**, Safari's, without an app name Plain cannot verify:
  today's "Open this link in another app?". Mail, Messages, phone and FaceTime links the user
  really taps open at once (iOS asks before a call itself). Shortcuts links always ask.

## 2. Findings

### 2.1 What WebKit really does (source, `main`, 2026-12-04)

| Fact | Source |
|---|---|
| `.allow` (and allow-in-new-process) runs `tryInterceptNavigation`, which calls `[LSAppLink openWithURL:…]` when `navigationAction->shouldOpenAppLinks()`. If the app opened, the load is ignored (`WasNavigationIntercepted::Yes`) and the page gets `willOpenAppLink()`. | [NavigationState.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/Cocoa/NavigationState.mm) |
| The private value `_WKNavigationActionPolicyAllowWithoutTryingAppLink` (`.allow.rawValue + 2`) skips that step. Firefox iOS and Chrome iOS use it; Plain does not (decisions.md, "Universal links: left to WebKit"). | same; firefox-ios `BrowserViewController+WebViewDelegates.swift`; Chromium `crw_wk_navigation_handler.mm` |
| `shouldOpenAppLinks()` = the computed flag **and** `shouldOpenExternalURLsPolicy == ShouldAllow`. | [APINavigationAction.h](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/API/APINavigationAction.h) |
| The computed flag for a navigation: not suppressed, **main frame**, the main frame's current **host differs** from the target's (exact host: `www.a.com` and `a.com` differ), and **not back/forward**. | [WebPageProxy.cpp](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/WebPageProxy.cpp) `decidePolicyForNavigationAction` |
| New windows (`target=_blank`, `window.open`): the flag is "opener host differs from target host", and the new page suppresses app links for its first decision when the hosts match. | same, `decidePolicyForNewWindowAction`, `createNewPage` |
| Public `loadRequest` passes `ShouldAllowExternalSchemesButNotAppLinks`: **a load the app starts never opens an app**, and neither do the redirects that follow it (the policy is inherited by the navigation). | same, `WebPageProxy::loadRequest(ResourceRequest&&)` |
| The page's policy is `ShouldAllow` only for navigations under a user gesture (link taps, form submits by a tap, `window.open` in a click). Script navigations without a gesture never open an app. | WebCore `FrameLoader` (policy propagation); consistent with Apple's "tap or click" wording below |
| When WebKit hands off, the provisional load fails with WebKit error 102 (frame load interrupted). Chromium discards the uncommitted entry on that error; Plain already treats 102 as silent (`NavigationRules.isSilentError`). | Chromium `crw_wk_navigation_handler.mm` |

So, for Plain today: a tapped cross-host link in a page opens its app (Safari's behaviour), a
same-host tap stays, a tapped link whose redirect lands on an app's domain also opens it (the
tap's policy carries through the redirect), and nothing Plain loads itself ever does.

### 2.2 Apple's rules for universal links

- "When users tap or click a universal link, the system redirects the link directly to your app
  without routing through the person's default web browser." Links open in the app "when they
  click links to your website within their browser app and WKWebView, and when they click links
  that result in a call to `open(_:options:completionHandler:)`."
  ([Apple](https://developer.apple.com/documentation/xcode/allowing-apps-and-websites-to-link-to-your-content))
- "When a user browses your website in Safari and taps a universal link in the same domain, the
  system opens that link in Safari … If the user taps a universal link in a different domain,
  the system opens the link in your app." (same page)
- "Once a user selects 'Open in App' or 'Open in Browser,' iOS retains this choice for that
  domain." A long press in Safari can choose Open in App for one link. (Apple DTS,
  [forum 807843](https://developer.apple.com/forums/thread/807843))
- Some script-driven navigations get a system confirmation instead of an automatic open; Apple
  calls it intentional, for security. (Apple DTS, [forum 808071](https://developer.apple.com/forums/thread/808071))
- "Other browsers have the option to implement Universal Links support, but it is up to them."
  (Apple, [forum 665025](https://developer.apple.com/forums/thread/665025))
- `canOpenURL(_:)` is deprecated in iOS 27 ("Prefer attempting to open URLs and handling any
  failures"; seen in our own build), and apps linked on iOS 27 may list at most 25
  `LSApplicationQueriesSchemes` ([summary](https://blakecrosley.com/blog/canopenurl-deprecated-ios-27)).
  Plain cannot learn which apps are installed, or an app's name, ahead of opening.
- Plain holds the default-browser entitlement, so it may not claim universal links for its own
  domains (docs/research/sign-in.md). That limits links **into** Plain, not Plain's handing links
  to other apps.

What follows for links reaching Plain from the system: a claimed link normally never reaches
Plain at all. It reaches Plain when (a) no installed app claims it, (b) the user told iOS to
open that domain in the browser, (c) it is a tracker or shortener that redirects to a claimed
link, or (d) the app opened it itself with plain `open(_:)` (an app's own links do not open
itself). Case (c) is what the owner sees in Safari and not in Plain.

### 2.3 Other browsers (ideas only)

| Browser | Universal links | Custom schemes |
|---|---|---|
| Safari | Cross-domain taps and outside links go to the app, same-domain taps stay; long press shows "Open in <App>"; the smart banner offers the app | "Open this page in “<App>”?" Cancel / Open ([vendor report](https://www.airbridge.io/en/blog/deeplink-101-ios-safari-alert)); no app: "Safari cannot open the page because the address is invalid." |
| Chrome iOS (BSD) | WebKit's, blocked in Incognito, for session restores, and for the default search engine's results and home page (`ShouldBlockUniversalLinksForURL`: the Google app claims google.com search) | Link taps open without a prompt; anything else prompts; App Store and Shortcuts schemes always prompt; Incognito never opens apps; a repeated-launch detector blocks or prompts ([app_launcher_tab_helper.mm](https://chromium.googlesource.com/chromium/src/+/main/ios/chrome/browser/app_launcher/model/app_launcher_tab_helper.mm)) |
| Firefox iOS (MPL) | WebKit's, blocked in private tabs, on hosts containing "google", and under the "block external apps" setting | `sms`/`tel`/`facetime` confirm, throttled; App Store links confirm; mail goes to the chosen mail app |
| Brave iOS (MPL) | A setting, "Allow universal links to open in external apps"; private windows never open apps ([community](https://community.brave.com/t/ios-allow-wikipedia-app-to-open-when-url-link-is-tapped/513759)) | Prompts |
| DuckDuckGo, Arc Search | Not verified (code search rate-limited); no reason to expect different from WebKit's default | Prompts |

Only Safari hands off links that arrive from outside and their redirects. That is what Plain adds.

## 3. Measured in the simulator

Probe app (scratch, deleted): iOS 27.2 simulator, iPhone 17 Pro, on test Mac 1. Each row is a fresh
launch; times are from the call to the completion handler.

| Call | Result | Time (2 launches) |
|---|---|---|
| check `https://maps.apple.com/?q=Paris` | **true**, Maps opened | 121 ms, 37 ms |
| check `https://maps.apple.com/place` | false (Maps claims some paths only) | 9 ms, 10 ms |
| check `https://www.icloud.com/shortcuts/abc` | **true**, Shortcuts opened | 385 ms, 81 ms |
| check `www.apple.com`, `example.com`, `music.apple.com`, `open.spotify.com` (no app) | false, nothing on screen | 4 to 12 ms |
| check `apps.apple.com`, `podcasts.apple.com` (app absent in the simulator) | false | 20 to 161 ms |
| `WKWebView.load` of the Maps link (app-started load) | page loaded in the web view (it redirected to `/search`), Maps not opened | — |
| A page's script sets `location.href` to the Maps link (no gesture) | page loaded in the web view, Maps not opened | — |
| Server redirect during an app-started load (`/?q=Paris` 302 to `/search?query=Paris`) | `decidePolicyFor` called again for the redirect request (type `.other`, main frame) before commit | — |
| `canOpenURL("maps://")` | true, with a deprecation warning at build | 16 ms |

A false answer comes back fast (161 ms at worst, cold); a true answer comes after the app is
opening and can take longer (385 ms at worst). A server redirect reaches the delegate's
navigation-action decision with the new request, so Plain can check a hop with public API.

The simulator has none of the apps the owner means (Spotify, Instagram, YouTube), and no App
Store or Music. What it shows: the call is fast enough to make before opening a tab, a link no
app claims answers false with nothing on screen, and loads the app starts do not hand off.
WebKit's own tapped-link handoff needs a real tap; the simulator has no tap tool on the test
Macs, so it is a device check (section 9), backed by the source above.

The UI tests (`AppLinkTests`) use the Shortcuts link, not the Maps one (2026-12-07). Both are
taken on the iOS 27.2 (24B8117) simulator, on a template clone and on a simulator made from
scratch, and so are `news.apple.com/<id>` (News) and `health.apple.com` (Health). But Maps' first
launches ask for location and then contacts, and Health's for notifications: system alerts that
stay over Plain when a test comes back to it. Shortcuts and News open with a screen of their own.

## 4. Decided behaviour

### 4.1 Source × link → action

"Check" = `UIApplication.open(url, options: [.universalLinksOnly: true])`: on true the app has
it and Plain does nothing more; on false Plain goes on as written.

| Source | https link | Custom scheme |
|---|---|---|
| Another app or a notification hands Plain a web link (`scene(_:openURLContexts:)` and a cold launch's URL contexts: source `.otherApp`) | Check before any tab exists. False: today's new tab | Ignored (today) |
| Handoff, Spotlight, Siri, Shortcuts, widgets (`SystemActivity`, `NSUserActivity`: source `.system`) | Never checked: the user asked for Plain | — |
| A redirect of a load Plain started from outside or from a chat or comment link (4.2) | Check each GET hop, at most 5 checks, before the page commits. True: the tab Plain made for it closes (4.4) | As a page navigation without a tap |
| User taps a link in a page, to another host | WebKit: the app if one claims it, else the page. Unchanged | Mail, Messages, phone, FaceTime: open at once. Shortcuts: ask. Any other: ask (4.3) |
| User taps a link in a page, same host | Stays in Plain (WebKit) | as above |
| A page navigates without a tap (script, meta refresh, redirect after commit) | Stays in Plain (WebKit) | Ask, at most 2 per 10 s per tab, only for the tab on screen; never from a subframe without a tap; after one Cancel, only a tap may ask again on that page (4.6) |
| `target=_blank` / `window.open` from a tap | WebKit: the app, no child tab, when the hosts differ | as a tap |
| Messages: a link in a bubble | Check. False: a child tab whose opener is the conversation (messages.md §4) | Ask, as a tap |
| Messages: a post card | The post frame (messages.md §4, the owner's Messages design). Long press adds **Open in App** (check; false: the toast "No app opened this link.", nothing else). Owner question in 4.8 | — |
| Messages: a tapped link leaving the post frame ("View more on Instagram", the author) | Check. False: the full site in the same tab, as messages.md §6 (changes its "https links an app might claim load the full site" to "try the app first") | Refused (unchanged) |
| Site Comments: a link in a comment | Check. False: a **new tab** after the current one, shown, of the window's mode and profile | Ask, as a tap |
| Address bar, favorites, history, reading list, restore, back/forward, reload | Never checked (Safari: typed and saved links stay) | — |
| Long press on a link: Open in New Tab / Private Tab / Background / Other Pane / New Window, and the link preview | Never checked: this is the "open in Plain instead" path | — |
| `intent:` (Android) links | — | A tap loads its `S.browser_fallback_url` in the tab when that is http(s); otherwise nothing |
| `plainbrowser:` (Plain's own, branch `messages`) and Plain's own domain | Handled inside Plain, never checked | Handled inside Plain |

**Arrivals in order.** Links from other apps go through one queue per app process: tabs appear
in arrival order (a later false waits for an earlier pending one), and an arrival that reaches
`appLinkArrivalWait` without an answer shows its unloaded tab and leaves the queue, so one
silent check never holds the ones after it. The tab's window, mode and profile are decided when it appears, by today's rules
(`tabForArrivingContent`, D11), not when the link came: nothing was shown before, so the tab
lands where the user is now. A window that closed meanwhile hands its pending links to the
active window, as pending commands do today.

Plain's checks skip: Plain's own domain (`plainbrowser.com` and its subdomains, exact suffix
match on the host); the search engine's results and home pages (Chrome's rule: the Google app
claims google.com search, and a search typed in Plain must stay in Plain); and any link while
the window's scene is not in the foreground (the check waits for it to be active, as a cold
launch's link already waits for the saved tabs). These exceptions are Plain's checks only: a
tap on a page follows WebKit, as in Safari, which has no such exception either.

### 4.2 The redirect check, exactly

- **Who owns it.** Only a load Plain starts with `load(_:)` for `.otherApp`, a chat link, a
  comment link or a link leaving a post frame: into the tab Plain made for that link (a chat's
  child tab is one: Plain makes it and loads it), or, for a frame exit, the frame's own tab
  (the full site is a Plain load in a normal tab web view, messages.md §4). Tabs a page opens (`window.open`, `target=_blank`, WebKit's
  `createWebViewWith`) never get a window, so sign-in popups and their callbacks are untouched.
  The slot keeps an `AppLinkRedirectWindow`: the `WKNavigation` that `load(_:)` returned, the
  URLs already checked, and a check count.
- **What counts as a hop.** A main-frame `decidePolicyFor` whose `action.mainFrameNavigation`
  (public since iOS 27) is the window's navigation, method GET, for a URL not yet checked. That
  identity is what ties a hop to the load: a replacement load or a page script is another
  navigation and never matches. The first implementation step confirms with a simulator test
  that a server redirect keeps the same `mainFrameNavigation`. Same-host hops count too: Maps
  claims `/?q=` and not `/place` (section 3), so the path decides, not the host.
- **What ends it.** `didCommit`, `didFail` or `didFailProvisionalNavigation` for that
  navigation, a stop, any user action in the tab (a touch on the page, typing in the field,
  Back), any other load in the tab, the tab closing, or 5 checks.
- **POST and sign-in.** A hop that is not GET (a 307 or 308 keeping a POST, a form
  resubmission) is never checked and ends the window: Plain never replays a request as a URL.
  A 303 after a POST becomes GET, but the POST already ended the window.
- **Answering WebKit.** The hop's decision handler is held in a one-shot owned by the window.
  Plain answers `.cancel` when the check says true and `.allow` when it says false. Ending the
  window settles a held handler at once with `.cancel` (a stop, a new load, a close: the user
  moved on, so nothing stale loads), and the check's answer, when it comes, is dropped. No
  timer: while a hop is held the tab shows its progress bar, and Stop, Back, closing the tab
  or typing an address always settles it. Plain never loads a page while a check for it is out.
- **Cost.** Only outside loads with a hop pay it: 4 to 161 ms per checked hop (section 3), off
  the main thread's work (the call is async; the main thread only starts it).

### 4.3 The custom-scheme question

Plain's existing presenter (`EngineHost.tab(_:openExternally:)`), unchanged in words:

- Title **Open this link in another app?** (today's words), no message, buttons **Cancel** and
  **Open** (preferred). Safari names the app; Plain cannot know which app owns a scheme (any app may register
  `spotify:`, and `canOpenURL` is deprecated in iOS 27), so it names none.
- If an open fails (after Open, or a direct scheme with no app, such as `mailto:` without
  Mail): a toast, **Couldn't open this link.** Once per tab per page.
- Not asked for mail (`mailto`), Messages (`sms`), phone and FaceTime (`tel`, `telprompt`,
  `facetime`, `facetime-audio`) links **the user tapped**: the composer can be cancelled and iOS
  confirms calls itself (Chrome and Firefox do the same). Untapped, they ask like any other.
- Always asked for `shortcuts:` and `workflow:`: they run automations (Chrome's rule).
- Maps (`maps:`) and App Store (`itms-apps:`) schemes ask, as today; whether Safari asks for a
  tapped one is a device check (section 9). Their https forms (`maps.apple.com`,
  `apps.apple.com`) are universal links and follow 4.1.
- Not remembered. Safari does not remember it, and a remembered yes would let the site open the
  app later without a tap.
- "Tapped" means a real tap: `navigationType == .linkActivated` (or a new-window action, which
  WebKit asks for only from a gesture, since `javaScriptCanOpenWindowsAutomatically` is off)
  **and** a tap (a touch that ended without moving, not a scroll), a hardware Return or Space,
  or an accessibility activation on that tab's web view within `tapWindow` (1 s). WebKit
  reports `.linkActivated` for a script's synthetic click too, so the type alone is not proof.
  The tap time comes from a passive tap recognizer on the web view (recognizes with everything,
  cancels nothing; Chrome uses the same "tapped recently" test for call schemes). What "tapped"
  unlocks is small on purpose: the direct schemes skip the question (a mail or message composer
  the user can cancel; iOS's own call confirmation), and a page may ask again after a Cancel.
  Every other scheme still asks. The remaining hole, a script clicking a `mailto:` link within a
  second of a real tap elsewhere, opens a composer once; that is the accepted cost.
  A subframe may ask only when tapped (today's rule; an embedded map's "Open in app" button is
  a real case).

### 4.4 The tab after a handoff

| Case | What the user sees |
|---|---|
| Link from another app, chat link, comment link: the app has it | No tab is made. The app opens. Coming back, Plain is as it was. |
| A redirect hop of a post-frame exit handed off | The frame's tab stays on the frame, as it was. |
| A redirect hop handed off (a tab Plain made for the link) | The new tab was on screen for the hops (its progress bar showing, as Safari shows its tab while a tracker redirects). It closes without the Reopen toast (it never showed a page; that is navigation, not a close by hand) and the tab before it shows again. A chat's child tab returns to the conversation (its Back target). As the window's only tab, the window's fallback applies (state-rules §6, "Closing a tab"). Only while that redirect window is still open: a user action ends it first. |
| Tapped page link handed off by WebKit | The page stays as it was; the provisional load ends silently (error 102). A `target=_blank` tap makes no child tab. |
| The arrival check has not answered after `appLinkArrivalWait` (3 s) | A failure fallback, not the normal path (no-app answers took 161 ms at worst): the tab appears with the link's address and its progress bar, but loads nothing yet. On false it loads; on true it closes as above. The tab owns the pending answer like a redirect window: Stop, typing an address, Back, another load or closing the tab drops it, and a late answer then changes nothing. So the link is never lost and no page shows under an app. |

### 4.5 Back to Plain, and back to the app

- **From a page:** long press the link, Open in New Tab (Safari's way). Plain's own load never
  hands off.
- **After a handoff from outside:** iOS's link at the top right of the app (the site's name)
  opens the link in the default browser and, per Apple, iOS keeps that choice for the domain;
  the app's own "open in browser" does the same without the memory. Either sends Plain the URL
  again as `.otherApp`. Plain keeps, in memory only, the hosts it handed to an app in the last
  60 s (`appLinkReturnWindow`, never written to disk). A link from another app to such a host
  loads in a tab with no check and no redirect window (so its redirects cannot bounce it back
  either). The host, not the exact URL: apps add or drop tracking parameters when they send a
  link back. A return after 60 s is checked again, as a new link. Nothing is remembered per site: whether iOS's own per-domain choice also
  makes the check answer false is a device check (section 9). If it does not, the next link to
  that domain goes to the app again, which is what Safari does after a plain "open in browser".
- **Back to the app:** the site's own banner or button (usually a custom scheme or a link to
  another host), or a link from outside once more. Plain adds no Open in App control on pages:
  it cannot know which pages an app claims without opening it, and a control that may do
  nothing does not earn its place.

### 4.6 Private browsing

- Plain's check runs for links from other apps even when the window is private (D11 = B): the
  link came from another app, and the app it belongs to learns nothing of the private session.
  If no app takes it, it opens in a new private tab, as today. Messages and Site Comments are
  not part of private browsing (Site Comments is hidden in private tabs; Messages is its own
  place), so their links are checked the same way.
- No redirect window in private tabs: nothing that loads in a private tab is handed to an app
  by Plain.
- Taps in a private page follow WebKit, like Safari's Private Browsing (to confirm on the
  device, section 9). Chrome, Firefox and Brave block app links in private tabs with the
  private policy value; Plain keeps not using it (decisions.md).
- The return list keeps no private-tab URL (none is ever handed off by Plain from one).

### 4.7 Abuse

| Threat | Answer |
|---|---|
| A page loops app prompts | 2 per 10 s per tab (today), tab on screen only; after a Cancel, only a tap may ask again until the next navigation the user starts (a tap or a load from Plain; never a script or a reload) |
| A redirect chain bounces to the App Store or an app | Untapped chains never hand off in WebKit; Plain's redirect check runs only for loads Plain started from outside, GET only, at most 5 checks, only before the first commit |
| `itms-apps:` from an ad's script | Asks, rate-limited, and the Cancel rule stops repeats |
| `tel:` / `sms:` / `facetime:` from script | Asks; a tapped one goes straight to iOS, which confirms calls itself |
| `shortcuts:` | Always asks. Its https form (`icloud.com/shortcuts/...`) opens the Shortcuts app's import screen (section 3), which runs nothing |
| `intent:` | Never handed to iOS; only an http(s) fallback loads |
| Ping-pong with an app that sends links back | `appLinkReturnWindow`, per host, and no redirect window for the returned load |
| A script fakes a click (`a.click()`, `dispatchEvent`): WebKit still reports `.linkActivated` | "Tapped" also needs a real tap (not a scroll), key press or accessibility activation on that tab's web view in the last second, and only unlocks the direct schemes and asking again (4.3) |

### 4.8 For the owner

The card tap is the one place this plan keeps Plain over the app, because Messages exists to
show posts without the app (messages.md §1). Everything that leaves the frame follows the
owner's rule (the app first). Options for the card tap: (A) the frame, with Open in App in the
card's long press (this plan); (B) the app when installed, the frame otherwise.

## 5. State-rules additions (docs/state-rules.md §6, new "Links that belong to an app")

| Control or event | Shows when | Never |
|---|---|---|
| "Open this link in another app?" alert | A custom-scheme navigation as in 4.3, tab on screen | Untapped subframes; background tabs; after a Cancel until a navigation the user starts |
| Toast "Couldn't open this link." | A custom-scheme open failed (confirmed, or a direct scheme) | More than once per tab per page |
| Toast "No app opened this link." | A card's Open in App found no app | — |
| Open in App (post card's long press) | Every card | Elsewhere |
| A new tab for a link from another app | The check answered false, or `appLinkArrivalWait` passed | When the app took the link |
| A tab Plain made for an outside link closes by itself | A redirect hop went to an app before anything committed | After a commit, a user action, or a new load in the tab |

## 6. FixedChoices (`EngineChoices`, each with its reason)

| Name | Value | Reason |
|---|---|---|
| `appLinkArrivalWait` | 3 s | A failure fallback only: no-app answers came in 161 ms at worst and app answers in 385 ms (section 3); a link must never be lost when the system never answers. |
| `appLinkRedirectChecks` | 5 | Trackers use one to three hops; more is a loop or an ad bounce. |
| `appLinkReturnWindow` | 60 s, per host | Long enough for "open in browser" in the app; short enough that a later link tries the app again. |
| `tapWindow` | 1 s | A real touch before `.linkActivated`; a navigation a second later is the page's, not the user's. |
| `directSchemes` | mailto, sms, tel, telprompt, facetime, facetime-audio | A tap is the intent; the composer can be cancelled and iOS confirms calls (Chrome, Firefox). |
| `alwaysAskSchemes` | shortcuts, workflow | They run automations (Chrome). |
| `externalAppLimit` / `externalAppWindow` | 2 / 10 s (kept) | firefox-ios `PopupThrottler` numbers. |

## 7. Signposts (`PerfSignposts`)

- Interval `appLink.check`: from the call to the answer; message `<source> opened|web|late`
  (source: otherApp, redirect, chat, comments, card).
- Event `appLink.return`: a link came back within the return window and loaded in Plain.
- Event `appLink.tabClosed`: a redirect handoff closed the tab Plain made.
- Kept: `engine.prompt` "external" for the custom-scheme question; `link.fromOtherApp`.
- Not added: an event for WebKit's own tapped handoff. Its only sign is error 102, which a
  download also gives, so a count would mislead.

## 8. Tests

**Unit (`NavigationRulesTests`, new `AppLinkRulesTests`), with an injected checker
(`AppLinkOpening` protocol: answers true, false, late, or never)**
- Scheme classes: direct, always-ask, generic, `intent:`, in-page, Plain's own.
- `intent:` fallback parsing: http(s) fallback taken, other schemes and missing fallback refused,
  percent-encoding.
- Sources: `.otherApp`, chat, comments, card are checked; `.system`, typed, restore,
  back/forward, long-press opens are not; private tabs get no redirect window; search results,
  search home and Plain's own host (and a look-alike `plainbrowser.com.evil.example`) handled.
- Redirect window: GET same-host and cross-host hops checked once each, at most 5; POST, a
  user action, a new load, a commit and a closed tab end it; a late answer after the end
  neither closes the tab nor answers the handler twice; the handler is always answered.
- Arrival: true makes no tab; false makes one; no answer shows an unloaded tab at 3 s that
  loads on false and closes on true; two arrivals keep their order when answers come reversed;
  a link that arrives while the scene is inactive waits; a closed window's pending link moves.
- Return window: a link to a host handed off 59 s ago (other parameters) loads unchecked with no
  redirect window; at 61 s it is checked again.
- Tapped: `.linkActivated` with a tap 0.5 s before is tapped; with a scroll 0.5 s before, no
  touch, or a tap 1.5 s before, it is not.
- Arrival queue: the first never answers and the second answers false: the second's tab shows
  at the first's 3 s mark, after the first's unloaded tab. A pending arrival tab that the user
  stops or types into ignores a late answer.
- Prompt gate: after Cancel, an untapped navigation does not ask, a tapped one does; a script
  navigation or reload does not reset it; a tap-started navigation does.

**UI tests (simulator, `AppLinkTests`, the local test server)**
- `simctl openurl` a test-server URL that 302s to `https://maps.apple.com/?q=Paris`: Maps comes
  to the front; the tab Plain made is gone; the previous tab is on screen. (A claimed link
  itself cannot test the arrival path: the system sends it to Maps without Plain.)
- The same through a same-host hop to a claimed path is covered by the unit tests (the
  simulator has no app with a same-host redirect).
- A debug-only launch argument `-PlainOpenFromOtherApp <url>` calls the `.otherApp` entry: with
  the Maps link, Maps opens and no tab is made; with the test server's page, a new tab.
- `simctl openurl` a test-server page: a new tab with it (false path, timed with
  `appLink.check`).
- Tap a `spotify:` link on a test page: "Open in another app?"; Cancel; a script retry does not
  ask; Open with no such app shows "Couldn't open this link."
- Tap a `shortcuts:` link: asks. Tap a `mailto:` link: no Plain alert.
- A page whose script calls `a.click()` on a `mailto:` link after 2 s with no touch: asks (not
  direct); on a `spotify:` link after a Cancel: nothing.
- Test-server chains through `simctl openurl`: 302 then 302 to the Maps link (Maps, tab gone);
  303 after a POST form (no check, page loads); 307 keeping a POST (no check); a GET callback
  page (`/callback?code=`) that 302s to a plain page (one check, false, page loads).
- Two quick `simctl openurl` of two test pages: two tabs, in order.
- Smoke on one phone; `scripts/matrix.sh --quick` for the alert and toast; `scripts/perf-gate.sh`
  before the merge, as for every change.

## 9. Device checks (owner's at-home list, TestFlight build: it has the entitlement)

1. With Spotify, Instagram and YouTube installed, Plain as default browser: a `t.co` or
   `l.instagram.com` link from Apple's Messages opens the app; no Plain tab is left.
2. A tapped cross-site link to `open.spotify.com` in a page opens Spotify; a same-site tap on
   spotify.com stays; a `target=_blank` one leaves no tab.
3. In Spotify after a handoff, the site link at the top right: the page loads in Plain; then a
   new outside link to that domain: does the check answer false (iOS's memory) or open Spotify?
4. A tapped cross-site link in a private tab: does it open the app, as in Safari Private?
5. Plain cold-launched by a tracker link to a claimed app: the app opens; no stuck splash.
6. `tel:` tapped: only iOS's call confirmation. `maps:` and `itms-apps:` tapped in Safari: does
   Safari ask? Match it.
7. `appLink.check` latency on the Duo with many apps installed.
8. VoiceOver double tap on a `mailto:` link: one Plain question, then Mail (section 12). If
   the double tap does reach the web view as a touch, it opens at once; either is correct.
9. "Open in browser" from an app that answers on another host, or after a minute: does it bounce
   back to the app? (The return list is a bounded loop guard, not full parity.)
10. A hardware keyboard (iPad or the Duo with one): Tab to a `mailto:` link, Return. Mail opens
    with no Plain question (the recognizer's key path could not be driven in the simulator).
11. Scroll a page with a flick that starts on a `mailto:` link, and pinch on one: no composer
    and no question (a scroll or a pinch is not a tap).
12. A tracker link whose chain passes through an http address that upgrades to https
    (HTTPS-first): the app still opens, and the extra hop does not show as a delay.
13. Two windows (iPad or the Duo's inner screen): a link from another app while the other window
    is in front lands in the window iOS brought forward; closing that window within the
    3 s wait moves the link to the window left.

## 10. Implementation plan (next round)

1. **Rules (WebEngine, pure), tests first:** `NavigationRules` gains `ExternalScheme` (direct,
   alwaysAsk, generic, intent, own) and `intentFallback(_:)`. New `AppLinkRules.swift`:
   `LinkSource` (otherApp, system, chat, comments, card), `shouldCheck(source:url:isPrivate:
   searchEngine:)`, `AppLinkRedirectWindow` (generation, checked URLs, count, `end()`),
   `AppLinkReturnList` (in memory, per host, 60 s), `ExternalPromptGate`, `ArrivalQueue`. `EngineChoices` gets section 6.
2. **The check (ShellUI):** `AppLinkOpening` protocol, live type calling
   `UIApplication.shared.open(_:options:completionHandler:)` with `.universalLinksOnly`; waits
   for a foreground-active scene; records the return list; `appLink.check` signpost.
3. **Provenance and arrivals:** `PlainCommand.open(URL)` gains a source: `PlainLink.command(from:)` (URL
   contexts, cold and warm) gives `.otherApp`; `SystemActivity` gives `.system`. Only
   `.otherApp` runs the check in `open(externalURL:source:)`
   (`BrowserViewController+SignIn.swift`), which makes the tab on false or at the wait's end.
4. **Redirect hops:** `Slot.appLinkWindow` holds the `WKNavigation` from the loads in 3 and 6.
   `TabWebViewHandler.decidePolicyFor` matches `action.mainFrameNavigation`, holds the handler
   in the window's one-shot and asks the host; `didCommit`, failures, stops, user actions and
   new loads end the window and settle the handler with `.cancel`. On true, the host closes the
   tab if the window is still open (no Reopen toast; `appLink.tabClosed`). First step: a
   simulator test that a 302 keeps the same `mainFrameNavigation`.
5a. **Touches:** a passive recognizer on each web view (the pool owns web views; the slot
   records the time) gives "tapped" to the scheme rules.
5. **Custom schemes:** `TabWebViewHandler` passes "tapped" to `openExternally`; the pool applies
   direct / always-ask / gate; the presenter keeps its title; the failure toast.
6. **Entry for Messages and Comments:** `BrowserViewController.openLink(_:from: LinkSource)`
   (`.chat(conversation:message:)`, `.comments`, `.card`) runs the check, then opens the child
   tab or the new tab, opening a redirect window for the load. Dev gets the entry and its tests;
   the `messages` and `site-comments` lanes call it.
7. **Docs:** a decisions.md entry ("Links that belong to an app", superseding "Universal links:
   left to WebKit" in part: WebKit keeps taps; Plain checks its own loads), state-rules §6 table,
   ui-reference prompt and toast strings, architecture.md's "external apps" line.
8. **Gates:** the unit suites, `AppLinkTests`, Smoke on one phone, matrix quick for the alert
   and toast, perf-gate.

## 11. Review

Codex (`codex exec`), adversarial technical pass plus a UX pass, three rounds:

| Round | Blocking | What changed |
|---|---|---|
| 1 | 13 | Redirect detection specified (GET, path not host, POST never); provenance (`.otherApp` vs `.system`); no app names (schemes are not owned; `canOpenURL` deprecated); no remembered sites or page Open in App; private and abuse rules tightened; tests that reach Plain (a claimed link itself never does) |
| 2 | 8 | Hops tied to `action.mainFrameNavigation` (public in iOS 27); held handlers settle on any end, no timer; arrival queue and destination at show time; "tapped" needs a real touch; chat child tabs vs page popups; links leaving the post frame try the app; today's prompt words kept |
| 3 | 4 | Queue releases a silent check at 3 s; the unloaded arrival tab owns its answer; a scroll is not a tap and "tapped" unlocks only the direct schemes; frame exits get a redirect window |

Left as logged, non-blocking after round 3: the return list is a bounded loop guard (another
host or a return after 60 s is checked again; device check 9); accessibility activation is in
the "tapped" rule and on the device list (check 8).


**Owner decision (2026-12-04):** tapping a Messages post card opens Plain's post frame, as the Messages plan says, even when the platform's app is installed. The card's long press offers "Open in <App>". Links that leave the frame try the app first.

## 12. As built (2026-12-04)

Files: `WebEngine/AppLinkRules.swift` (pure rules), `WebEngine/WebViewPool+AppLinks.swift`
(real taps, redirect window, held tab, custom schemes), `ShellUI/AppLinks.swift`
(`AppLinkCenter`: the check, the arrival queue, the return list),
`ShellUI/BrowserViewController+AppLinks.swift` (`open(externalURL:source:)`,
`openLink(_:from:)`, the engine's questions). Tests: `AppLinkRulesTests`, `AppLinkEngineTests`,
`AppLinkTests` (UI).

Differences from the plan:

- **Simulator links.** The simulator's default browser is Safari, so `simctl openurl` of a web
  link never reaches Plain. UI tests hand Plain a link through a Debug-only form of Plain's own
  link (`plainbrowser://open?url=…&from=app`), which takes the same path as a web link from
  another app; a cold launch uses `XCUIApplication.open`.
- **`.chat` takes ids, not a tab.** The conversation is not a tab on `dev`. `openLink` opens a
  new tab after the one on screen and returns it (`OpenedLink.tab`); the Messages lane makes
  the conversation its Back target.
- **A link leaving a post frame** is its own source, `.frameExit(tab:)`.
- **The tab before.** A tab made for an outside link is added at the end of the list, so when
  an app takes it Plain shows the tab that was on screen before (remembered per tab in
  `AppLinkCenter`), not the list neighbour.
- **Accessibility activation** is "VoiceOver or Switch Control is running and WebKit reports a
  link activation": their activation has no touch on the web view to see. It counts as tapped
  for asking only (an iframe may ask, a Cancel does not silence it); a mail or call link then
  asks instead of opening at once, because a script's click looks the same (code review).
  Device check 8 now expects one question.
- **The 3 s wait starts when the link arrives**, not when the check starts, so a scene that
  never becomes active cannot hold the links after it; a scene that disconnects answers false
  and the link goes to the window the user is in.
- **A finger coming down** ends the redirect window (not only a finished tap), and a check that
  has not reached iOS when its window ends opens nothing.
- **`intent:` and Plain's own links need a real tap**, also with VoiceOver running (their
  fallback replaces the page, so an unverified activation does nothing).
- **Logged, not fixed (review round 2, polish):** a check waiting for a scene that never
  becomes active keeps its observers until the scene activates or disconnects.
- **One tap, one direct open.** A real tap is spent when it opens a mail, message or call link,
  which closes the "script click within a second of a tap" hole for repeats.
- **`-PlainAppLinkAnswer never`** (Debug) makes the check silent, to test the 3 s fallback.
- **POST hops** are covered by the unit tests only: a load Plain starts is a GET, so a POST
  hop inside its navigation cannot be made from a test page.

Added to the owner's at-home list (section 9): checks 10 to 13.
