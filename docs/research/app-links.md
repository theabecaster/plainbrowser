# Links that belong to an app

Research and plan, 2026-12-04 (lane `app-links`). Owner's ask, as clarified the same day: do
what Safari does. When a link Plain opens belongs to an installed app (a universal link: an
https link an app claims, for example Spotify, Instagram, Maps, YouTube), go straight to the
app, with no question and no page flashing first. That covers links arriving from the system
(Plain is the default browser) and links the user taps in a page, a Messages chat or Site
Comments. Links in Site Comments open in a new tab. Custom schemes (`spotify:`) may keep a
confirmation, as in Safari. Other apps linking into Plain is out of scope.

Status: plan, for the lead's review. Nothing here is built yet.

## 1. Bottom line

- **Tapped links in a page already work like Safari, through WebKit.** When the delegate answers
  `.allow` to a main-frame navigation that a user gesture started, and the target host differs
  from the page's, WebKit asks LaunchServices to open it as an app link and cancels the load
  when an app took it. Same-host taps, back/forward, and every load Plain starts itself
  (`load(_:)`: the address bar, links from other apps, Messages, restores) never try the app.
  Source: WebKit (section 2.1).
- **Plain's own loads need Plain's own check.** For a link from the system, a chat or a
  comment, Plain calls `UIApplication.open(url, options: [.universalLinksOnly: true])` first.
  It opens the app and answers true, or answers false without showing anything when no
  installed app claims the link. Only on false does Plain open its tab. Measured in the
  simulator: 4 to 161 ms for a no-app answer, 37 to 385 ms when an app opened (section 3).
- **Redirects are the real gap today.** The system already hands a claimed link straight to
  its app; Plain only receives links no app claimed, and most of those that end in an app go
  through a tracker first (`t.co`, `l.instagram.com`, mail and ad click tracking). Safari
  follows such a chain into the app; Plain's own loads cannot, because WebKit never tries app
  links for loads the app started. Plain checks each cross-site hop of a load it started from
  outside, before the first page commits, with the same call.
- **The way back to Plain** is Safari's: a long press on a page link and Open in New Tab (Plain's
  own load never hands off), and, after a handoff from outside, the app's own "open in browser"
  or the system's back link. When the same link comes back from the app, Plain loads it and
  remembers the site; a page of that site then offers "Open in App" in its page sheet.
- **Custom schemes keep one question**, Safari's: "Open in “Spotify”?" for a known scheme,
  "Open in another app?" otherwise. Mail, Messages, phone and FaceTime links a user taps open at
  once (iOS asks before a call itself). Shortcuts links always ask.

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

Probe app (scratch, deleted): iOS 27.2 simulator, iPhone 17 Pro, on m6desk. Each row is a fresh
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
| `canOpenURL("maps://")` | true, with a deprecation warning at build | 16 ms |

A false answer comes back fast (161 ms at worst, cold); a true answer comes after the app is
opening and can take longer (385 ms at worst).

The simulator has none of the apps the owner means (Spotify, Instagram, YouTube), and no App
Store or Music. What it shows: the call is fast enough to make before opening a tab, a link no
app claims answers false with nothing on screen, and loads the app starts do not hand off.
WebKit's own tapped-link handoff needs a real tap; the simulator has no tap tool on the test
Macs, so it is a device check (section 9), backed by the source above.

## 4. Decided behaviour

### 4.1 Source × link → action

"Check" = `UIApplication.open(url, options: [.universalLinksOnly: true])`: on true the app has
it and Plain does nothing more; on false Plain goes on as written.

| Source | https link | Custom scheme |
|---|---|---|
| Another app, a notification or the system hands Plain a link (default browser) | Check before any tab exists. False: today's new tab. | Ignored (today) |
| A redirect of a load Plain started from outside (the row above, a chat, a comment) | Check each main-frame hop to another site before the first page commits, at most 5 hops. True: the tab Plain made for it closes (4.3). | As a page navigation without a tap (below) |
| User taps a link in a page, to another host | WebKit: the app if one claims it, else the page. Unchanged | Mail, Messages, phone, FaceTime, Maps, App Store: open at once. Shortcuts: ask. Any other: ask (4.2) |
| User taps a link in a page, same host | Stays in Plain (WebKit) | as above |
| A page navigates without a tap (script, meta refresh, redirect after commit) | Stays in Plain (WebKit) | Ask, at most 2 per 10 s per tab, only for the tab on screen, never from a subframe; after one Cancel, only a tap may ask again on that page |
| `target=_blank` / `window.open` from a tap | WebKit: the app (no child tab) when the hosts differ | as a tap |
| Messages: a link in a bubble | Check. False: a child tab whose opener is the conversation (messages.md §4) | Ask, as a tap |
| Messages: a post card | The post frame, never the app (messages.md §4: the reason Messages exists). Long press adds **Open in App** (check; false: the full site in the frame's tab) | — |
| Messages: links inside the post frame | The full site in the same tab (messages.md §6, unchanged) | Refused (unchanged) |
| Site Comments: a link in a comment | Check. False: a **new tab** next to the current one, shown, of the window's mode | Ask, as a tap |
| Address bar, favorites, history, reading list, Handoff, Shortcuts/Spotlight/widgets, restore, back/forward, reload | Never checked (Safari: typed and saved links stay) | — |
| Long press on a link: Open in New Tab / Private Tab / Background / Other Pane / New Window, and the link preview | Never checked: this is the "open in Plain instead" path | — |
| `intent:` (Android) links | — | A tap loads its `S.browser_fallback_url` in the tab when that is http(s); otherwise nothing |
| `plainbrowser:` (Plain's own, branch `messages`) and Plain's own domain | Handled inside Plain, never checked or handed off | Handled inside Plain |

Never checked by Plain's own code: the search engine's results and home pages (Chrome's rule;
the Google app claims google.com search), a site the user brought back to Plain (4.4), and any
link while Plain is not active (the check waits for the scene to be active).

### 4.2 The custom-scheme question

Safari's alert, Plain's existing presenter (`EngineHost.tab(_:openExternally:)`):

- Title: **Open in “Spotify”?** when the scheme is in Plain's short table of well-known apps
  (`EngineChoices.knownAppSchemes`, below), otherwise **Open in another app?** No message.
- Buttons: **Cancel**, **Open** (preferred).
- If the open fails (no app has the scheme): a toast, **No app can open this link.** Once per
  tab per page.
- Not asked for mail (`mailto`), Messages (`sms`), phone and FaceTime (`tel`, `telprompt`,
  `facetime`, `facetime-audio`; iOS shows its own call confirmation), Apple Maps (`maps`) and
  App Store (`itms-apps`, `itms-appss`) links **the user tapped**. Untapped, they ask like any
  other scheme.
- Always asked for `shortcuts:` and `workflow:`: they run automations (Chrome's rule).
- Not remembered. Safari does not remember it, a remembered yes would let any page of the site
  open the app untapped later, and the tap that asks is already the user's intent. ("Per-site
  choices remembered automatically" applies to choices that change how a site loads; this one
  is a single hand-off.)

Known names, chosen because their scheme is owned by that app and appears on the web (the table
names an app only for its own scheme; anything else gets the generic title):
`spotify` Spotify, `instagram` Instagram, `fb` Facebook, `twitter` X, `youtube` YouTube,
`whatsapp` WhatsApp, `tg` Telegram, `zoomus`/`zoomups` Zoom, `msteams` Teams, `slack` Slack,
`discord` Discord, `comgooglemaps` Google Maps, `waze` Waze, `uber` Uber, `venmo` Venmo,
`snapchat` Snapchat, `tiktok` TikTok, `barcelona` Threads. A name with no installed app still
fails into the toast; the table never claims an app is installed.

### 4.3 The tab after a handoff

| Case | What the user sees |
|---|---|
| Link from outside, chat link, comment link: the app has it | No tab is made. The app opens. Coming back, Plain is as it was. |
| Redirect hop handed off (the tab exists, nothing committed) | The tab closes without the Reopen toast (it never showed a page; navigation, not a close by hand) and the tab before it is shown again. A Messages child tab goes back to the conversation (its Back target). If it was the window's only tab, the window's fallback applies (state-rules §6, "Closing a tab"). |
| Tapped page link handed off by WebKit | The page stays as it was; the provisional load ends silently (error 102). A `target=_blank` tap makes no child tab. |
| Check slower than `EngineChoices.appLinkArrivalWait` (1 s) | The tab opens and loads; if the answer is then true, the tab follows the redirect rule above (closes when nothing committed, else stays). |

### 4.4 Back to Plain, and back to the app

- **From a page:** long press the link, Open in New Tab (Safari's way). Plain's own load never
  hands off.
- **After a handoff from outside:** the app's "open in browser" item or the system's back link
  sends the link to Plain again. When Plain handed that exact URL to an app in the last 60 s
  (`EngineChoices.appLinkReturnWindow`), it loads it in a tab instead of checking again (no
  ping-pong), and remembers the site (regular tabs; in memory for private) as "stay in Plain".
  Plain's checks skip that site from then on. iOS keeps its own per-domain choice for WebKit's
  path and for the check (section 2.2); Plain's memory covers the case where the app keeps
  sending the link back.
- **Back to the app:** on a page of a remembered site, the page sheet's Site Settings menu shows
  **Open in App** (`arrow.up.forward.app`). It forgets the site and checks this page's URL; if
  no app takes it, the toast says **No app opened this link.** and the site stays forgotten.
  Nowhere else: a site never handed off has nothing to undo, and Plain cannot know which pages
  an app claims without trying.

### 4.5 Private browsing

- Plain's own checks run for links from outside even when the window is private (D11 = B): the
  link came from another app, and the app it belongs to learns nothing of the private session.
  If no app takes it, it opens in a new private tab, as today.
- Redirect checks do not run in private tabs: the chain started from a private load.
- Taps in a private page follow WebKit, like Safari's Private Browsing (to confirm on the
  device, section 9). Chrome, Firefox and Brave block app links in private tabs with the
  private policy value; Plain keeps not using it (decisions.md) and keeps Safari's behaviour.
- Custom-scheme questions in private tabs: same as regular.

### 4.6 Abuse

| Threat | Answer |
|---|---|
| A page loops app prompts | 2 per 10 s per tab (today), tab on screen only, no subframes; after a Cancel the page may ask again only from a tap (new: `ExternalPromptGate`, reset by a navigation) |
| A redirect chain bounces to the App Store or an app | Untapped chains never hand off in WebKit; Plain's redirect check runs only for loads Plain started from outside, at most 5 hops, and only before the first commit |
| `itms-apps:` from an ad's script | Asks (untapped), rate-limited, and the Cancel rule stops repeats |
| `tel:` / `sms:` / `facetime:` from script | Asks; a tapped one goes straight to iOS, which confirms calls itself |
| `shortcuts:` | Always asks |
| `intent:` | Never handed to iOS; only an http(s) fallback loads |
| A site spoofs a known name | The name comes from the scheme in Plain's table, never from the page |
| Ping-pong with an app that sends links back | `appLinkReturnWindow` and the remembered site |

## 5. State-rules additions (docs/state-rules.md §6, new "Links that belong to an app")

| Control or event | Shows when | Never |
|---|---|---|
| Open in App (Site Settings menu) | A page of a site Plain remembered as "stay in Plain" | Any other site; the start screen; error pages |
| "Open in …?" alert | A custom-scheme navigation as in 4.2, tab on screen | Subframes; background tabs; after a Cancel without a new tap |
| Toast "No app can open this link." | A custom-scheme open failed | More than once per tab per page |
| Toast "No app opened this link." | Open in App found no app | — |
| A new tab for a link from outside | The check answered false (or timed out) | When the app took the link |

## 6. FixedChoices (`EngineChoices`, each with its reason)

| Name | Value | Reason |
|---|---|---|
| `appLinkArrivalWait` | 1 s | No-app answers came in 161 ms at worst and app answers in 385 ms (section 3), so a slow answer most likely means an app is opening; past 1 s the link must not stay off screen any longer. |
| `appLinkRedirectHops` | 5 | Trackers use one to three hops; a longer chain is a loop or an ad bounce. |
| `appLinkReturnWindow` | 60 s | Long enough for "open in browser" in the app; short enough that a later share of the same link tries the app again. |
| `directSchemes` | mailto, sms, tel, telprompt, facetime, facetime-audio, maps, itms-apps, itms-appss | Apple's own apps; iOS confirms calls; a tap is the intent (Safari, Chrome). |
| `alwaysAskSchemes` | shortcuts, workflow | They run automations (Chrome). |
| `knownAppSchemes` | the table in 4.2 | Safari names the app; Plain can only name a scheme's owner it knows. |
| `externalAppLimit` / `externalAppWindow` | 2 / 10 s (kept) | firefox-ios `PopupThrottler` numbers. |

## 7. Signposts (`PerfSignposts`)

- Interval `appLink.check`: from the call to the answer; message `<source> opened|web|late`
  (source: outside, redirect, chat, comments, card, openInApp).
- Event `appLink.handoff`: WebKit handed a tapped page link to an app (seen as error 102 on a
  tapped cross-host navigation).
- Event `appLink.return`: a link came back within the return window and loaded in Plain.
- Kept: `engine.prompt` "external" for the custom-scheme question; `link.fromOtherApp`.

## 8. Tests

**Unit (`NavigationRulesTests`, new `AppLinkRulesTests`)**
- Scheme classes: direct, always-ask, known name, generic, `intent:`, in-page, Plain's own.
- `intent:` fallback parsing: http(s) fallback taken, other schemes and missing fallback refused,
  percent-encoding.
- Check eligibility: each source of 4.1 (outside, redirect hop, chat, comments, card; never for
  typed, restore, back/forward, long-press opens), private redirects off, search engine results
  and Plain's own host excluded, remembered sites excluded.
- Redirect window: counts cross-site hops only, stops at 5, closes on first commit.
- Return window: a URL handed off 59 s ago loads and remembers; 61 s ago checks again.
- Prompt gate: after Cancel, an untapped navigation is refused, a tapped one asks, a navigation
  resets it.
- `knownAppSchemes` names only exact schemes.

**UI tests (simulator, `AppLinkTests`, the local test server)**
- `simctl openurl` a `maps.apple.com` link: Maps comes to the front, Plain's tab count is
  unchanged.
- `simctl openurl` the test server's page: a new tab with it (false path).
- `simctl openurl` a test-server URL that 302s to `maps.apple.com`: Maps opens; the tab Plain
  made is gone and the previous tab is on screen.
- Tap a `spotify:` link on a test page: "Open in “Spotify”?"; Cancel; a script retry does not ask.
- Tap a `shortcuts:` link: asks. Tap a `mailto:` link: no Plain alert.
- Tap an unknown scheme, Open: the toast "No app can open this link."
- Smoke on one phone.

## 9. Device checks (owner's at-home list, TestFlight build: it has the entitlement)

1. With Spotify, Instagram and YouTube installed, Plain as default browser: a `t.co` or
   `l.instagram.com` link from Messages (Apple's) opens the app, no Plain tab left.
2. A tapped cross-site link to `open.spotify.com` in a page opens Spotify; a same-site tap on
   spotify.com stays; a `target=_blank` one leaves no tab.
3. In the app, its "open in browser" (or the system's back link): the page loads in Plain, and
   the next link to that site from outside stays in Plain; Site Settings shows Open in App.
4. A tapped cross-site link in a private tab: does it open the app (as Safari Private)?
5. Plain cold-launched by a claimed link via a tracker: the app opens without a stuck splash.
6. `tel:` tapped: only iOS's call confirmation.
7. Latency of the check on the Duo with ~100 apps installed (`appLink.check`).

## 10. Implementation plan (next round)

1. **Rules (WebEngine, pure):** `NavigationRules` gains `ExternalScheme` (direct, alwaysAsk,
   named, generic, intent, own) and `intentFallback(_:)`; new `AppLinkRules`
   (`shouldCheck(source:url:isPrivate:rememberedStay:searchEngine:)`, redirect window and return
   window as small value types, `ExternalPromptGate`). `EngineChoices` gets section 6's values.
   Unit tests first.
2. **The check (ShellUI):** `EngineHost.tryAppLink(_ url: URL, source:) async -> Bool` on
   `BrowserViewController`, calling `UIApplication.shared.open(_:options:)` with
   `.universalLinksOnly`, waiting for an active scene, recording the return window, with the
   `appLink.check` signpost.
3. **Links from outside:** `open(externalURL:)` (`BrowserViewController+SignIn.swift`) asks the
   check first, opens the tab on false or after `appLinkArrivalWait`.
4. **Redirect hops:** `Slot` keeps an `AppLinkRedirectWindow` set by the loads in 3, 6 and 7;
   `TabWebViewHandler.decidePolicyFor` calls the host asynchronously for a qualifying hop and
   answers `.cancel` (then closes the uncommitted tab through the host) or `.allow`. Window ends
   at `didCommit`.
5. **Custom schemes:** `TabWebViewHandler` passes "tapped" (`navigationType == .linkActivated`
   or a new-window action) to `openExternally`; the pool applies direct / always-ask / gate; the
   presenter titles with the known name; failure toast.
6. **Stay in Plain:** `SiteAppLinkStore` beside `SiteContentModeStore` (persistent for regular,
   in memory for private, `SiteChoices`); Site Settings menu item Open in App
   (`SiteSettingsRules`).
7. **Entry for Messages and Comments:** `BrowserViewController.openLink(_:from: LinkSource)`
   (`.chat(conversation:message:)`, `.comments`, `.card`) runs the check, then opens the child
   tab or the new tab. Dev gets the entry and its tests; the `messages` and `site-comments`
   lanes call it.
8. Docs: decisions.md entry (supersedes "Universal links: left to WebKit" in part: WebKit keeps
   taps; Plain adds the check for its own loads), state-rules §6 table, ui-reference prompt
   strings, architecture.md "external apps" line.
9. Gates: unit suites, `AppLinkTests` and Smoke on one phone; no perf A/B needed (no hot path;
   the check is off the tab-switch and scroll paths), but `appLink.check` is logged.

## 11. Review

CODEX_ROUNDS
