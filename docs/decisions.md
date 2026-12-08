# Decisions

Each entry: what was chosen, and why. Newest last.

## UIKit shell, SwiftUI for leaf screens, no TCA (2026-11-26)

- **Chosen:** the shell (URL field, web views, tab gallery, gestures, transitions) is UIKit.
  Low-frequency screens (settings, history, bookmarks) are SwiftUI in `FeatureUI`, hosted with
  `UIHostingController`.
- **Why not all SwiftUI:** the page is a UIKit `WKWebView` either way. SwiftUI's `WebPage` lacks
  popups, downloads, `interactionState`, snapshots and scroll-view access. The hot paths (scroll,
  tab switching, gallery) need direct control of layers and gesture timing, and SwiftUI still
  hitches more there.
- **Why not TCA:** every gesture and scroll event would go through store actions and state diffs,
  which costs time on the paths we budget most tightly. Plain types, `@Observable` and async/await
  cover what we need.

## GRDB for storage (2026-11-26)

- **Superseded 2026-12-04** by "PlainSQLite replaces GRDB" (end of this file).
- **Chosen:** GRDB.swift 7 (MIT), the only third-party dependency so far. Used only by `Storage`.
- **Why:** SQLite with FTS5 gives the omnibox full-text search over history (budget: p95 < 16 ms
  on 100k rows). GRDB's async reads and writes run on its own queue, never the main thread, and
  its types are `Sendable` for Swift 6.
- **Why not SwiftData or Core Data:** no full-text search, and SwiftData degrades past ~100k rows.
- **Perf cost:** statically linked; nothing opens the database at launch in M0.

## XcodeGen and one local package (2026-11-26)

- **Chosen:** `project.yml` generates `Plain.xcodeproj` (not tracked). All code lives in
  `Packages/PlainKit`, one target per module.
- **Why:** a readable spec instead of `.pbxproj` merges, which matters with several agents working
  at once. Package targets enforce the one-way layering at compile time. Small targets keep
  incremental builds fast, and the core targets test on macOS with `swift test` in seconds.
- **Cost:** `swift test` builds every target on macOS, so UIKit files are wrapped in
  `#if canImport(UIKit)`. Test plans name the UI test target by XcodeGen's generated ID, which is
  stable as long as the target name does not change.

## Launch screen is a plain color, not the brand gradient (2026-11-26)

- **Chosen:** `UILaunchScreen` shows `LaunchBackground`, the same color as the first frame
  (`Palette.background`).
- **Why:** launch is search-first and budgeted at 300 ms. A gradient-and-mark launch screen
  (Brand/identity.md) would flash into a different-looking first frame. Revisit in polish, with the
  first frame designed to match.
- **Still so with the launch splash** (2026-11-27, "Launch splash: through the P"): the launch
  screen cannot follow the chosen icon, so it stays this plain color and iOS's own crossfade
  brings the icon's world in.

## Signpost names in their own module (2026-11-26)

- **Chosen:** `PerfSignposts` holds the subsystem, category and names. The app and the UI test
  target both link it.
- **Why:** an `XCTOSSignpostMetric` with a misspelled name measures nothing and passes. Sharing the
  constants makes that impossible.

## Perf gate on simulators until device checks start (2026-11-26)

- **Chosen:** `scripts/perf-gate.sh` defaults to a simulator (`plain-perf-duo`). There it fails on
  a test failure or a regression of more than 20% against the previous `sim` row in
  `docs/perf-log.md`. The absolute budgets in `perf/budgets.json` apply only with `--device`.
- **Why:** simulator numbers are not comparable to device budgets, but tracking them per change
  builds the habit and catches large regressions until the device runs the gate.

## Content blocking lists (2026-11-26)

- **Chosen sources, all bundled as generated WebKit JSON:**

  | List | License | Why it is allowed |
  |---|---|---|
  | EasyList | GPL-3.0-or-later or CC BY-SA 3.0+ (dual) | We use the GPL option; GPLv3 combines with AGPL-3.0 (GPLv3 §13). |
  | EasyPrivacy | same as EasyList | same. |
  | EasyList Cookie List (`fanboy-cookiemonster.txt`) | CC BY 3.0 (its own header) | Permissive with attribution; kept in `NOTICE.txt`. |

  Sources, versions and attribution ship in `ContentBlocking/Resources/BlockLists/NOTICE.txt`.
- **Not bundled:** DuckDuckGo's tracker blocklist (TDS) data is CC BY-NC-SA 4.0. The
  non-commercial term is not compatible with the AGPL, so the tracker rules come from EasyPrivacy
  instead. (TrackerRadarKit's code is Apache-2.0, but it is only useful with that data, so it is
  not a dependency.) uBlock-only and ABP-only lines (`!#if` blocks, `!#include`) are skipped.
- **Converter:** AdGuard SafariConverterLib 4.3.1 (GPL-3.0), pinned exactly, run at build time by
  `tools/blocklists` (its own Swift package). It is never linked into the app, which keeps the
  plan's "no AdGuard converter in the app". Its own dependencies (swift-argument-parser
  Apache-2.0, PunycodeSwift MIT, swift-psl MIT with Mozilla's PSL data MPL-2.0) are build-time only.
  Rerun `tools/blocklists/generate.sh`; output is byte-identical for the same downloads
  (`SWIFT_DETERMINISTIC_HASHING=1`), so an unchanged list keeps its hash and is never recompiled.
- **Split into lists of at most 35k rules, by value (2026-11-26, design audit).** All three
  lists are converted together, as one Adblock list would be, and every list gets all exception
  lines (`@@`, `#@#`, `$badfilter`), because WebKit's `ignore-previous-rules` only reaches rules
  in the same compiled list. The lists come out in three groups:
  1. `blocklist-01` (`FixedChoices.priorityBlocklist`): filled to 35k rules with the
     highest-value network rules: third-party domain blocks from EasyList and EasyPrivacy, then
     EasyPrivacy's other domain blocks, then its other network rules. It compiles first, so a
     first launch blocks trackers after about 0.8 s instead of after every list.
  2. `blocklist-02` (`FixedChoices.cosmeticBlocklist`): every cosmetic rule (47.5k lines become
     15.7k rules, 13.7k `css-display-none`). One hide stylesheet per frame; cosmetic churn
     recompiles one list. The tool fails if they stop fitting in one list.
  3. The rest of the network rules, dealt round-robin into even parts.
  Result: 5 lists, 134.7k rules, 16 MB of JSON. Cold compile per list on the iOS 27.2 simulator
  (iPhone 17, `ContentBlockerTests.compileTimePerList`): 01 35k rules 0.84 s, 02 15.7k cosmetic
  1.61 s, 03–05 28k each 1.10–1.17 s; all five 5.9 s.
  - Measured on the iOS 27.2 simulator (iPhone 17), cold compile per list, alone: 25k rules
    1.0–1.7 s, 35k 1.8–2.8 s, 45k 2.2–3.8 s, 70k 3.5–3.9 s, one 126k list 5.6 s. Every size
    reloaded (lookup from a new process) in under 3 ms, so the iOS 18 failure above 45k did not
    reproduce on the simulator. 35k keeps a 10k margin under that reported limit with only 4
    lists. Check on the device.
- **Compile only when missing, never at launch.** Identifier `<name>-<first 16 hex of SHA-256>`.
  `ContentBlocker.prepare()` looks each list up (about 1 ms for all 4, warm) and compiles only a
  miss: first launch and app updates that change a list (about 6–9 s for all 4 on the
  simulator, off the main thread; WebKit compiles on its own queue). While new lists compile,
  the previously compiled `blocklist-*` lists stay attached as stand-ins, so an update never
  leaves pages unblocked; when every new list is in, they are detached in one step and removed
  from the store (all at once, because an update can move rules between lists). After a failed
  compile the stand-ins stay and the next launch retries. (DuckDuckGo's `LastCompiledRulesStore`
  does the same.)
- **Per-site off detaches the lists instead of adding an allow-list rule list.** Measured: a
  separate list with `ignore-previous-rules` for a domain does not unblock rules in other lists
  (WebKit evaluates each compiled list on its own). Appending the allow-list to every list would
  mean recompiling all 135k rules on each toggle. So `ContentBlocker.apply(to:forMainFrameURL:)`
  removes the lists from that web view's `WKUserContentController` on an allowed site and adds
  them back on any other. This needs one `WKUserContentController` per web view (a WebEngine
  follow-up); on a shared controller it would turn blocking off in every tab. The allowed sites
  persist through the small `SiteAllowListStore` protocol, which a Storage adapter implements.
- **Perf cost:** 16 MB of JSON in the app bundle (about 8x smaller compressed in the IPA). The JSON is
  read only to compile, never on a warm launch.
- **The page the user opened is never blocked unless a rule says `$document` (2026-12-05).**
  Owner report: an Instagram ad link to `https://www.olive-verse.com/adv/christmas2?fbclid=…`
  showed "This site is restricted on this iPhone." in Plain and opened in Safari. EasyList's
  `.com/adv/` has no type, and WebKit applies a rule without `resource-type` to every load, the
  page itself included (about 24k such block rules per network list, also EasyPrivacy's click
  trackers in 01). Adblock's own meaning is that a filter without `$document` never blocks the
  top-level document, so that is what Plain does now. `tools/blocklists` puts one rule into every
  list with block rules: `ignore-previous-rules` for `url-filter .*`, `resource-type document`,
  `load-context top-frame`, after the untyped and multi-type block rules and before the
  `document`-only blocks and the exceptions. Hiding rules stay where the converter put them:
  WebKit doesn't undo a page's hiding with that rule, generic or per-site (measured,
  `TopFrameTests.hidingAboveTheTopFrameRuleStays`). The converter's leading exceptions (nothing
  above them, so they did nothing) are dropped, and `$important` rules that could match a page
  are split into the same rule for every other load. The tool fails on a list that breaks this
  order, and `BundledListTests.everyListKeepsThePageTheUserOpened` checks the bundled lists the
  same way, so a regenerate or a converter update can't ship without it. The tracker index skips
  the rule (it never reaches a tracker load).
  - **Trade-off:** a page whose own address matches an ad or tracker pattern (a click-tracking
    redirect, an ad landing page) now opens, as in Safari with an Adblock extension; its ads and
    trackers are still blocked. `$document` rules still block pages.
  - **WebKit's 104 is Plain's own blocker,** FrameLoadBlockedByContentBlocker; Screen Time is 105
    and 106 (`WKErrorRef.h`). Plain had read 104 as Screen Time ("This site is restricted on this
    iPhone."), which is what the owner saw.
- **Open Anyway on a page Plain blocked (owner, 2026-12-05).** The user must get past a
  `$document` block without turning ad blocking off for the site (uBlock Origin's strict-blocking
  page offers Proceed and "don't warn me again"; Plain remembers per site without a checkbox).
  The error page says "Plain's ad and tracker blocking stopped this page." with
  Go Back (to the page the blocked load left, or as Back) and Open Anyway. Open Anyway remembers the site (`SiteKey`: no
  `www.`, subdomains included; a private tab's choice is the private session's only) and loads the
  page; Site Settings shows "Open Blocked Pages", checked, to forget it.
  - **Mechanism: a pages list that is detached, not recompiled.** The tool moves every block rule
    for pages only (type `document`, top frame) into `blocklist-pages` (kind `pages`, 2.9k rules
    narrowed to `load-context top-frame`, plus the 1.9k shared exceptions); a rule that also
    blocked iframes leaves an iframe-only copy (`child-frame`) in its blocking list, so Open
    Anyway never lets those iframes in (code review round 1). `ContentBlocker` attaches it like the blocking lists, but
    not on a site the user opened anyway, the same per-navigation detaching as Content Blocking
    off, so the other lists keep blocking that page's ads and trackers. The lead's first idea was
    appending one ignore-previous-rules per opened site to that list and recompiling it; detaching
    needs no compile (instant, no wait before the page loads), keeps private choices out of the
    on-disk rule store, and uses the path per-site off already relies on. The sites are saved as one setting (`openedBlockedPages`,
    no new table); Clear History and Data forgets them. The Privacy Report's index and counting
    token ignore the pages list (its rules block documents, never tracker loads). Go Back to the
    page a blocked load left sets the content rules for that page again (they were set for the
    failed destination). The cookie lists are named `blocklist-cookies-01`, ... and the pages list
    `blocklist-pages`, so an old compiled copy standing in during an update keeps its kind (an
    old pages list also leaves an Open Anyway site).
  - **Stand-ins only while compiling (code review round 1).** Old compiled lists stand in while
    new ones compile, then go, after a failed compile too: that list is off until the next
    launch retries, rather than an old copy that may still block the page the user opened.
    Manifest format 2 goes into every compiled identifier (`blocklist-01-f2-<hash>`), and a list
    compiled from an older format never stands in at all (code review round 2): it could block
    the page the user opened, and its kind is unknown (the old cookie list was `blocklist-06`).
    It is removed once the new lists are in. So the first launch after this update blocks
    nothing until `blocklist-01` compiles (about 0.7 s on the simulator); accepted by the lead.
  - **Applied without new downloads:** the cached sources were gone, and fetching would have
    changed every list, so `plain-blocklists --reprocess` ran both steps on the bundled lists
    (01 35,000 to 34,832 rules, 03–05 about 167 fewer each, the cookie list 06, now
    `blocklist-cookies-01`, one more, the new pages list 4,785;
    02 unchanged). Devices recompile 01, 03–06 and the pages list once on the update, off the
    main thread with the old lists standing in. Cold compile on the iOS 27.2 simulator (iPhone
    17, `ContentBlockerTests.compileTimePerList`): 01 0.88 s, 03–05 0.99–1.15 s, pages 0.40 s,
    06 1.30 s, about 5.8 s for the changed lists (02, unchanged, 0.83 s in the same run).
- **The costs of that change, measured and cut (2026-12-06, Codex perf review of a9b71ada).**
  Simulator numbers (iPhone Duo, iOS 27.2, m6desk); the device pass checks them at the end.
  - **Private choices are kept applied.** Private Open Anyway replayed the private session's
    whole edit log on every navigation's check, and every "forget" filtered the whole set. Both
    private overlays (Content Blocking off, Open Anyway) are now `SiteOverlay`: the session's
    last choice per site over the regular set, kept as the resulting set, rebuilt only when the
    regular set changes. A check is one lookup per label; a forget removes the site and the
    domains covering it, one lookup per label, whatever the set's size. Same result as the replay
    (`SiteKeyTests.overlayMatchesReplayingEveryChoice`, 300 random sequences).
  - **The cosmetic list is not compiled again.** Format 2 left `blocklist-02` byte for byte as
    format 1 had it, but its identifier had changed, so the update compiled it again (0.5–0.8 s
    of background compile and one more main-thread parse). `RuleListManifest.keptIdentifiers`
    maps that exact name and hash to its format-1 identifier, so the update looks it up. Keyed by
    the full hash: when 02 changes it gets the current format's identifier, and
    `BundledListTests` fails until the dead entry goes. A Plain Dev install that already
    compiled 02 as format 2 compiles it once more. Measured on a format-1 to format-2 launch: 6
    compiles instead of 7, every list in at 4.29 s instead of 4.83 s after `main` (medians of 5).
  - **Found lists go to the web views as each lookup returns,** and the stored site choices load
    beside the manifest and the lookups instead of before them (nothing is attached before they
    are in, so a site with blocking off never gets the lists for a moment). A restored page still
    waits for every lookup on a normal launch (about 1 ms together), and for a network list after
    a format change: never for the kept cosmetic list alone (or the cookie lists), and if the
    priority list fails, the next network list compiles at once for it.
  - **The restored page's wait after a format change is the priority list's compile, and stays.**
    Signposted now (`contentBlocking.firstRules`): 0.72 s median on the simulator, of which
    about 2 ms is not the compile (lookups, reading and hashing the JSON). Cutting the priority
    list to 16k block rules halves its compile (0.55 s against 1.16 s in
    `compileTimeByChunkSize`), but adds a list for every page load for good (more matching and
    attaching on every navigation) and about 0.4 s of total compile, to shorten a wait that only
    a format change or a first launch with a restored tab ever has (an ordinary update has the
    old lists standing in). Not done; the split's numbers are here if a format change ever
    needs it.
  - **WebKit parses each list on the main thread, so the compiles after the priority list wait
    for a quiet moment.** Time Profiler on a format-change launch: `parseRuleList` runs under
    `-[WKContentRuleListStore compileContentRuleListForIdentifier:...]` on the main thread
    before the compile moves to WebKit's queue, a stall per list of 4–28 ms (6 to 52 ms in
    `compileTimePerList`, by load): up to six frames at 120 Hz. The priority list goes at once
    (a restored page waits for it). Every later compile, and every compile of an ordinary
    update, awaits `ContentBlocker.compileGate` right before the WebKit call; the shell's gate
    is `MainThreadQuiet`: no launch splash or launch picture on screen, no touch in a browser
    window for `FixedChoices.mainThreadQuietAfterTouch` (1 s), at most
    `mainThreadQuietLongestWait` (5 s) per list, so blocking is never held back long. Smaller
    chunks were the other way: they cut each stall but add lists for good, as above. Measured on
    format-change launches with the splash: before, the second compile parsed during the splash;
    after, it waits for the splash to end (about 0.2 s later). With a UI test dragging for 9 s
    from launch, compiles started during the drags (each one a parse on the main thread): 6, 6
    and 1 after the priority list before, 2, 0 and 1 after (three rounds each; the test Mac was
    loaded by another lane, 25–60).
  - **Memory: no change.** App plus every WebKit process (`footprint`), six local pages in six
    tabs, lists compiled: 837.4 MB before the top-frame change (45ca907e), 830.6 on dev, 837.5
    with these fixes (medians of 3; rounds spread ±8 MB). The pages list is mapped and shared.

## Shell chrome: bottom pill, vertical bar, no-relayout collapse (2026-11-26)

- **Chosen:** the root is a `UINavigationController` with its navigation bar hidden. The page
  buttons are its toolbar items with `axisBehavior = .verticalPreferred`, and the toolbar shows
  only where `verticalBarEdge` is not `.unspecified`.
- **Why:** only bars a navigation or tab bar controller owns move into the Duo's vertical bar; a
  custom view or standalone `UIToolbar` never does (Apple's vertical bar guidance). Checked on the
  iOS 27.2 Duo simulator: the four items land in the trailing column, with the keyboard up too.
- **Elsewhere a custom glass bar, not the system toolbar:** hiding a system toolbar changes the
  page's safe area, which relayouts the page on every collapse. The custom bar moves by transform
  and alpha only. The page's bottom `obscuredContentInsets` follows the bar's resting state,
  switched once per snap (never during the top bounce), so the expanded bar never covers
  fixed page footers (docs/plan.md, engine rule 4; docs/research/design-audit.md).
- **Address bar data behind a protocol (`AddressBarData`):** the shell never touches GRDB or the
  network. `LiveAddressBarData` joins Storage, settings and `SuggestionClient`; tests and later
  wiring (tabs, private mode) can swap it.
- **Desktop Site (stopgap):** a desktop Safari user agent on the tab's web view, until WebEngine's
  navigation delegate sets `preferredContentMode` per navigation and the choice is remembered per
  site.
- **ATS:** `NSAllowsArbitraryLoadsInWebContent`, because a browser opens http pages. The app's own
  requests (suggestions) stay under ATS.
- **Perf cost:** DesignSystem links SwiftUI for `UIView.animate(_: Animation)` (system framework,
  in the shared cache). No work added before the first frame: the database opens off main after
  the window shows, and haptic generators and the suggestion client are made on first use.

## Integration 1: sheets, live settings, one history writer (2026-11-26)

- **ShellUI imports FeatureUI.** The shell presents Settings, History and the favorites editor,
  so it builds their models (`FeatureSheets`). Both are UI-layer targets and FeatureUI never
  imports ShellUI, so the graph stays one-way. The app target stays a thin wrapper.
- **`AppDatabase` owns the one `HistoryRecorder`.** The recorder writes through the database's
  `DatabaseWriter`, so the database can hold it without a reference cycle. Its public history
  deletes (`deleteHistory(for:)`, `clearHistory(since:)`) go through it, which lets
  `AppDatabase` conform to `HistoryStoring` directly while a delete still drops visits waiting in
  the buffer. The conformance is in an extension because the declaration form hits a compiler bug.
- **Visits are recorded per back-forward item, at load end.** KVO on `isLoading`, deduplicated by
  `backForwardList.currentItem`, until WebEngine's navigation delegate reports commits (Lane C).
  Reloads and same-document (pushState) changes are not new visits for now.
- **Settings reach the shell after each save,** through a `SettingsStoring` adapter, rather than a
  re-read when Settings closes, so the order of saves is the order they apply.

## Deployment target iOS 27.2 (2026-11-26)

- **Chosen:** iOS 27.2, up from 27.1, because `UIView.LayoutRegion.bar(onEdge:)` (Duo vertical bar layout) needs 27.2.

## Reader: Mozilla Readability 0.6.0, own content world, no reader settings (2026-11-26)

- **Chosen:** `mozilla/readability` 0.6.0 (latest release, 2025-03-03), Apache-2.0, bundled
  unmodified as `Reader/Resources/Reader/Readability.js` and `Readability-readerable.js`, with
  its license (`Readability-LICENSE.md`) and attribution (`NOTICE.txt`) shipped next to them.
  Apache-2.0 code may be combined into an AGPL-3.0 work (Apache-2.0 is GPLv3-compatible).
  SHA-256: `Readability.js` 34dcab3d…f174, `Readability-readerable.js` a98d2880…de65.
- **Why Readability:** it is what Firefox uses, it is maintained, and it has a large test corpus.
  Plain's tests use four of its saved pages (`Tests/ReaderTests/Fixtures`, from the same
  release's `test/test-pages`) and its expected titles and bylines.
- **Isolation:** it runs only in the `WKContentWorld` named in `ReaderWorld`, never the page
  world, so page scripts cannot see or replace it.
- **Two steps, so browsing pays almost nothing:** only `Readability-readerable.js` (about 4 KB)
  runs on every page, as a main-frame user script at document end (DOMContentLoaded). It runs
  `isProbablyReaderable` and posts "reader available" to `ReaderExtractor.onAvailability`. The
  full `Readability.js` (about 90 KB) is injected into that document's reader world only when
  the user opens reader mode, and the article is kept for repeat opens of the same page.
- **Main thread:** the page returns one JSON string; decoding runs `@concurrent`. Bundle reads and
  template rendering run `@concurrent` too.
- **Sanitizing:** Readability is not a sanitizer (its SECURITY.md says so). Before the article
  leaves the page, the reader world cleans it in an inert `<template>`: no `meta`, `base`, frames,
  plugins, forms, styles or SVG animation, no event handlers or inline styles, and no
  `javascript:`/`data:` URLs except `data:` images. The reader page adds a second layer: page
  JavaScript off and a CSP with `default-src 'none'`, `base-uri 'none'` and `form-action 'none'`.
- **Reader view:** a template and stylesheet served from the `plain-reader:` scheme, with page
  JavaScript off and a content security policy that allows no scripts. No reader settings: text
  size follows Dynamic Type (`-apple-system-body`), colors follow light and dark mode, the
  measure is 66ch, and Lagoon Blue marks links, quotes and the header rule. Link text keeps the
  body color, with the accent as the underline, because #2973FF on the paper background is
  about 4:1, under the 4.5:1 body-text minimum.
- **Perf cost:** a 4 KB check per page load, off the main thread in the web content process.
  94 KB of JavaScript in the bundle, read on first use. Simulator (iPhone 17, iOS 27.2): opening
  reader mode extracts in 7–68 ms including the Readability injection (most pages 7–18 ms); a
  non-article page returns nil in about 4 ms; a repeat open of the same page is under 1 ms;
  rendering and loading the reader page about 50 ms warm.

## Web engine: tab tiers, handlers and seams (2026-11-26)

- **The pool owns every web view; tabs never hold one.** `WebViewPool` keeps a slot per tab with
  a web view (web view, its own `WKUserContentController`, delegate, KVO). The shell's `TabStore`
  owns `Tab` objects; the pool holds them weakly. The shell shows a page with
  `attach(_:to:)` (adds the web view to a container it owns) and never sees the `WKWebView`.
- **One configuration copy and one `WKUserContentController` per web view**, sharing one website
  data store. Content blocking's per-site off detaches lists from a single controller (see
  "Content blocking lists"). Popups take the configuration WebKit passes in (or `window.opener`
  breaks) and get a fresh controller on it; `window.opener` still works (tested).
- **Tiers:** live = attached; suspended = detached with a web view, up to 8 web views in all
  (`EngineChoices.maxWebViews`), most recent first; the rest are discarded to `interactionState`
  plus sessionStorage (~1 KB each in tests), kept in the `Tab` and written to Storage's
  `TabStateStore` as a binary plist. No per-tab `inactiveSchedulingPolicy`: copied configurations
  share one `WKPreferences`, so a per-tab value is really global and each write sends a
  preferences update to every WebContent process (design audit). WebKit's default `.suspend`
  applies to every detached page. Attaching during an in-flight discard cancels it.
- **Never discarded:** tabs playing media (picture in picture included), capturing camera or
  microphone, in fullscreen, or with a download running; they are kept beyond the limit.
- **Saved for relaunch continuously**, not only on discard: `interactionState` 1 s after each
  main-frame finish or detach (UI-process data, wakes nothing), and every tab with sessionStorage
  on `willResignActive` inside a background task. Writes are serialized per pool.
- **Never saved while a navigation has not committed** (2026-12-07): `interactionState` carries
  the address in flight as WebKit's provisional URL, and a restore loads that address instead of
  the page. One that became a download after the save was downloaded again by the relaunch
  (docs/feedback.md, 2026-12-06). The save waits and runs when the navigation commits, fails,
  stops or becomes a download. A tab killed mid-navigation comes back on the page it showed.
- **The page a tab shows is kept while a navigation is provisional** (2026-12-07): the pool reads
  `interactionState` and the address when a main-frame navigation ends (commit, failure, stop,
  download) and at each save, and keeps them per slot. WebKit puts the provisional URL into
  `interactionState` before `didStartProvisionalNavigation`, so the copy cannot be taken when a
  navigation starts. While one is provisional, every writer (the save on leaving the screen,
  close with saved state, discard, the private tabs keeper) gets the kept page; the save writes
  it only when the file does not hold it yet. The tab's record takes `Tab.savedURL`, the page's
  address until the commit. Cost: one `interactionState` read per navigation on the main thread
  (UI-process data). `pushState`, `replaceState` or a move within the document ends no
  navigation, so a change of address that way schedules the tab's save (`saveDebounce`, one
  second after the last of a burst), and the save reads the kept page again; a private tab,
  which is never saved, has only the kept page read then. Not read on each change: the read
  encodes the whole back-forward list on the main thread, and feeds and maps move many times a
  second. The address and `interactionState` are always read together, so they cannot name
  different pages. When the second ends during a provisional navigation, nothing is read and
  the older kept page stands. Limits: a tab closed, discarded or killed mid-navigation within
  that second after a `pushState` comes back on the page before it; so do scroll since the
  last save and a `pushState` that keeps the address. A tab with no page yet (a fresh tab's first
  navigation) has nothing kept, so its provisional address is saved, on purpose: a slow typed
  address comes back after a relaunch.
- **Every WebKit reply has a 400 ms timeout** (`fetchData`, `restoreData`, `takeSnapshot`): a
  frozen or killed process may never answer. A memory-warning discard skips the sessionStorage
  fetch so it wakes no suspended process.
- **Restore checks itself:** if `interactionState` does not decode (WebKit drops it silently), the
  saved URL loads instead. A page that was a form result (POST) asks the shell before sending the
  form again; on "no" history comes back and `tab.isAwaitingResubmit` waits for a reload.
- **A killed process is not always a crash.** A hidden tab's process kill (iOS reclaims suspended
  processes) discards the tab, so it restores in place. A visible tab reloads at once, or when the
  app is active again; only those reloads count toward the crash-loop limit.
- **`window.close()`** closes only tabs a page opened.
- **Scroll restore lag (measured):** WebKit copies the scroll position into the history item a few
  hundred ms after scrolling stops (not at 200 ms, always by 350 ms on the simulator). A tab
  discarded within that window comes back at its previous scroll position. Real discards hit tabs
  hidden far longer, so no workaround.
- **Warm-up:** `loadHTMLString("")` on the warm web view leaves no back/forward item (measured),
  so the first tab's Back never goes to a blank page.
- **KVO only where WebKit has no delegate signal:** `url`, `title`, `canGoBack/Forward` (same-
  document navigations), `isLoading`, `estimatedProgress`, `hasOnlySecureContent`. Security and
  errors come from navigation delegates. Progress is outside observation (`Tab.onProgress`).
- **Desktop or mobile is decided at navigation start** from the pane (container bounds, else
  `defaultPaneSize`): shorter side ≥ 600 pt is desktop (Duo inner screen yes; outer screen, split
  half, phone landscape no). Never switched on resize (superseded 2026-11-27: the page on screen
  follows the fold, see "Desktop or mobile across the fold"). Desktop mode also sets `customUserAgent`
  to Mac Safari's, because WebKit appends `applicationNameForUserAgent` (`Mobile/15E148`) even in
  desktop mode (measured).
- **Navigation handlers split by concern**, after DuckDuckGo's `apple-browsers` navigation
  middleware (Apache-2.0): an idea only, no code copied. Pure policy lives in `NavigationRules`.
- **Abuse limits** (popups 2 per 2 s, dialogs 5 per 20 s, external apps 2 per 10 s per tab) follow
  firefox-ios `PopupThrottler` (MPL-2.0): idea and numbers only, no code copied.
  `javaScriptCanOpenWindowsAutomatically = false` makes WebKit ask only for gesture popups.
- **Universal links: left to WebKit.** `.allow` on a tapped navigation already makes WebKit try
  the app link (design audit), so the engine adds no check and no wait on link taps. No private
  "allow without app link" policy is used. (Superseded in part on 2026-12-04, "Links that belong
  to an app": taps stay WebKit's; Plain checks the links it loads itself.)
- **Certificate errors:** the shell shows the interstitial; "visit anyway" trusts that exact leaf
  certificate for the host until quit, then reloads. Nothing is persisted.
- **Seams:** Storage's concrete `TabStateStore` (no protocol needed). New protocols where Storage has
  nothing yet: `SitePermissionStore` (async), `SiteContentModeStore` (sync, in-memory map, because
  it is read on every navigation start), `UserContentRules` (`ContentBlocker` already matches it).
  In-memory defaults exist for both stores, also usable for private tabs.
- **Permissions in tests:** in a hostless test process WebKit never calls the camera or location
  delegate (no app authorization), so the pool's remember-per-site logic is tested directly.
- **Thumbnails at 2 px per point** of the card width (400 px wide), not the screen's 3x: 2.25x
  fewer pixels in memory and on disk. The snapshot starts before the view leaves the window.
- **Downloads keep running in the background** inside `beginBackgroundTask` while any is active.
- **Perf (iPhone 17 simulator, iOS 27.2, loaded machine):** attach a live tab median 1.4–1.5 ms;
  discard 0.3 ms without the sessionStorage fetch, 6.5–15 ms with it; restore a discarded tab:
  attach call 4–20 ms, page back 400–490 ms (new WebContent process, local server), scroll back
  with it; thumbnail snapshot 0.75 ms main-thread wait, JPEG encode + write 2–3 ms off main;
  thumbnail read + decode from disk 23–53 ms off main.

## Toolbar snap, page inset and glass container (Lane H, 2026-11-26)

- **The snap runs frame by frame, not as a Core Animation spring.** `SpringDriver` (DesignSystem)
  samples `Motion.toolbarSnap` (`Spring.smooth(0.25)`) from a `UIUpdateLink` tied to the view,
  with `CAFrameRateRange(80, 120, 120)`, and applies transform and alpha. Why: the value on screen
  is always known, so a drag that starts mid-snap continues from it with no jump and no
  presentation-layer reads, and a retarget keeps the current velocity. UIKit's
  `UIView.animate(Animation)` has no frame-rate range, so this is also where the 120 Hz request
  lives. Cost: two transforms and an alpha per frame on the main thread for 0.25 s, the same work
  the scroll already does 1:1.
- **Snap starts at release** (`scrollViewWillEndDragging`), toward the release velocity when it is
  clear (0.2 pt/ms), with the bar's own speed under the finger carried over (capped at 8 progress/s).
  It runs alongside the page's deceleration; coasting into the top brings the bar back. A page
  that starts loading under the finger brings the bar back when the finger lifts, so the drag
  keeps the bar. Under Reduce Motion the snap is a 0.2 s crossfade of the chrome.
- **Page inset follows the resting bar** (plan, engine rule 4): `PageInsetState` switches
  `obscuredContentInsets.bottom` between the collapsed and expanded chrome once per rest, and
  waits while the page is pulled past its top or bottom; a new snap drops a change still waiting.
  A reveal (the inset grows) switches it as the snap starts instead (follow-ups, 2026-11-27). WebKit already extends a fixed footer's
  background to the screen edge under the bar (measured on the simulator).
- **One glass container, no shadow.** `Glass.makeContainer` wraps `UIGlassContainerEffect` in a
  view that passes touches through, so it can cover the screen. Merge spacing 4 pt, under the
  6 pt gap, so the resting pill and bar stay two shapes.
- **Scroll edge effect per control.** An interaction on the full-screen container stretched the
  edge effect over the whole page (seen with the hard style), so the pill and the bar each carry
  one. WebKit hides the bottom effect itself where it shows a fixed footer's color extension. The
  style is `.hard`: the page area under the resting bar is obscured anyway (the inset follows the
  bar), and an opaque edge stops body text refracting through the glass. The soft style left that
  text legible as ghost lettering in the pill (design review, rounds 1 and 2), and `.automatic`
  showed no effect at all on WebKit's scroll view. The hard edge follows the collapsed pill too.
- **Glass tint 0.88 (light) / 0.84 (dark), up from 0.78 / 0.72:** the design review saw body
  text refracted through the pill as ghost lettering; the denser paper tint keeps the host legible.
- **Collapsed pill: taps only.** `AddressPill.isCompact` turns away every recognizer except its
  own tap, and the page menu waits for the expanded pill.

## Tab model and persistence (2026-11-26)

- **`TabStore` in BrowserCore, values only.** It holds `TabEntry` values (id, URL, title, opener,
  pin, private, times, thumbnail file) keyed by `TabID`, not engine `Tab` objects, so every rule
  is tested on macOS. The shell keeps engine tabs in step by id. Page state stays in the engine's
  `Tab` (one owner); the store only keeps the URL and title it needs for relaunch and archive search.
- **Windows and panes from the start.** Each window has its own tabs and one or two panes with a
  focused one, so M3's split and "Open in New Window" need no model change. A tab is never in two
  panes (one web view).
- **Persistence through one seam, `TabPersistence`.** `enqueue` is synchronous and ordered (a lock
  and a buffer, no actor hop, so changes never reorder); a newer session replaces an older one
  still waiting. Writes run off main, 500 ms after the first change, in one transaction, and touch
  only rows that changed (a title change writes one row instead of 100).
  A failed write is retried in place (3 tries, 100 ms apart) so later writes never land first.
  Restoring from the archive is its own change (`unarchive`), so a restored tab leaves the
  archive even when the sessions around it are coalesced away.
- **Archive rows stay in the `tab` table** with `isArchived`, searched through an FTS5 index synced
  to it (diacritics removed, word prefixes). The archive is not loaded at launch.
- **Recently closed is a stack of batches** (one close, Close All Tabs or a closed window), so
  reopen brings back what one action closed, each tab after the tab that preceded it. Its state
  file is kept until the batch leaves the stack.
- **Tab ids are text.** GRDB 7 only honours `databaseUUIDEncodingStrategy(for:)`; the earlier
  `static let` was ignored and stored 16-byte blobs, which raw SQL could not match. No tab rows
  were written by the app before this change.
- **Signposts:** BrowserCore stays Foundation-only, so the shell emits `tab.open/close/select/archive`
  around its calls; Storage emits `tab.sessionLoad` and `tab.save`.
- **Perf (macOS `swift test`, file database, 100 open + 1,000 archived, median of 30):**
  `loadTabSession` 1.5–1.6 ms off main; `TabStore(session:)` 0.14 ms on main (p95 0.17 ms, budget
  5 ms); archive search over 1,000 rows 1.3–1.4 ms.

## Integration 2: the shell on the web engine (2026-11-26)

- **`BrowserSession` wires the engine once.** It builds the pool with Storage-backed stores,
  `ContentBlocker` as its `UserContentRules`, Reader's check as its `PageScripts`, and
  `EngineTabs`, which keeps engine `Tab`s in step with BrowserCore's `TabStore` (the one owner of
  the list) by id. Before the database opens the store is in memory; tabs opened then join the
  loaded session. The app target only passes the database task and the tab-state folder. A plain
  type with initializer injection, no container.
- **Adapters live in ShellUI.** `SitePermissionStore`, `SiteContentModeStore` (WebEngine) and
  `SiteAllowListStore` (ContentBlocking) are implemented over Storage in the shell, the one layer
  that sees both: Storage stores plain strings and never imports the engine. Three tables in one
  migration (`v5.siteSettings`). The content-mode map loads once after launch and answers from
  memory, as the engine reads it at every navigation start.
- **The shell never keeps a page's web view.** It follows the `Tab` with Observation (coalesced
  per run loop turn); the engine reports visits (`Tab.onVisit`, once per back-forward item),
  finds on page and sets insets. `pool.webView(for:)` exists only to hand a page to Reader's
  extractor, which needs a `WKWebView`.
- **The reader view is not a tab.** The pool makes it (`makeAuxiliaryWebView`, same data store
  and identity, no content rules or tab handler) so configuration stays in one place; the shell
  holds it only while it shows and releases it on close (about 2-8 ms to make one again).
  Shown over the page in the same container, so closing it returns to the page untouched.
- **Readerable check installed synchronously.** `PageScripts.install` runs while the pool builds a
  controller, so the 4 KB source is read once off the main thread (`ReaderExtractor.prepare()`);
  the warm web view, made before that read ends, gets the script when it is ready.
- **Last tab restored after the first frame, under the search sheet.** Launch stays search-first
  (docs/plan.md, engine rule 1): the field is focused in the first frame. The last selected tab's
  row and state file are read off the main thread after warm-up; the tab attaches under the
  sheet (taking the warm web view), so closing the sheet shows the page already back. A page the
  user opens before that wins and nothing is restored. Only the selected tab comes back until M2.
- **Desktop Site per site through `setContentModeOverride`.** The desktop user-agent stopgap is
  gone. A choice equal to what the pane picks anyway is stored as no choice, so a site follows
  the pane again (Duo inner vs outer).
- **Blocking toggle reloads.** WebKit applies rule lists per navigation, so "Turn Off Blocking on
  This Site" detaches the lists from every controller at once and reloads the page.
- **Engine questions are system alerts, one at a time** (`PromptQueue`), over any sheet. If an
  alert can't be presented, its safe answer (cancel, deny) returns, so the engine never waits
  forever. Permission answers are remembered per origin by the pool; the app asks iOS only when a
  site first needs camera, microphone or location (usage strings in Info.plist).
- **A page that can't show says so in one sentence** (`PageStateView`): crashed again after the
  engine's reloads, failed to load (Plain's words per error code), or a restored form result
  waiting. One button: Reload or Try Again.
- **Downloads in Files.** `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace` make
  Documents/Downloads Plain's folder in the Files app. A finished download says where it is and
  offers Quick Look.
- **Popups become tabs in the store and take the screen** (one tab on screen until M2); Back on a
  popup's first page closes it and returns to its opener.
- **Suggestion preconnect after the first frame.** The launch focus calls `prepareForTyping()`
  before the first frame; the preconnect (and the suggestion client's URL session) waits for
  `firstFrameDidCommit()`. Typed visits (`VisitKind.typed`) are the address bar's loads: an
  address, a search or a picked suggestion; a picked page suggestion is remembered for its input.
- **Restore stops the warm-up load first.** A tab restored at launch takes the warm web view,
  whose empty warm-up page may still be loading while its WebContent process starts (a second on
  a loaded simulator). Committing after the restore, it left a blank page over the restored
  history; the pool now stops any load in flight before applying `interactionState`.
- **Fixed with it:** the geolocation delegate method had the wrong selector
  (`initiatedBy` instead of `initiatedByFrame`), so WebKit never asked; it now does.
- **Perf cost:** after the first frame only. Lookups for compiled rule lists take about 1 ms; the
  content-mode map and the tab restore are single reads off main. No work added before the
  search field is focused.

## Xcode Cloud as the TestFlight fallback, free tier only (2026-11-26)

- **Chosen:** `scripts/testflight.sh --cloud` / `--auto` archive on Xcode Cloud when this Mac is
  busy with builds, tests and perf runs. Local archiving stays the default. Only the 25 compute
  hours a month included in the developer membership are used, never a paid plan.
- **Why Xcode Cloud:** it is the only hosted macOS builder that costs nothing on top of the
  membership. It signs with the team's cloud-managed certificates, so it needs no secrets in the
  repo.
- **Xcode Cloud uploads, internal only.** The cloud build goes straight to TestFlight, so a busy
  Mac does no signing, export or upload. Internal-only builds skip Beta App Review but can't reach
  external groups; those still get local builds.
- **Cost: build numbers.** Xcode Cloud stamps every build it uploads with its own counter
  (1, 2, 3...), which sorts below our `yyMMddHHmm` local builds. App Store Connect accepts it for
  iOS. Setting the next cloud build number above the local ones (App Store Connect only, no API)
  keeps TestFlight in order.
- **Manual start only, guarded.** The workflow has no triggers, so it never spends hours on its
  own. `setup` disables every other workflow, and `start` refuses past 20 hours in the last 31
  days. Without a subscription Apple can't bill: at 25 hours, builds stop until the next month.

## App icon: the Coin mark (2026-11-26)

- **Chosen:** a cream paper ring around the dawn, its top-right edge folded in (coral side up),
  with a short stem that hides a P (`Brand/identity.md`). It replaces the letter-P icon.
- **Why:** the owner wanted a symbol people recognize, not a letter. The P stays as a detail you
  find second. The icon is generated (`Brand/tools/gen_icon.py`) so every change is reproducible,
  and the tinted appearances are tuned so the mark stays crisp on the home screen's tinted styles.
- **Not kept:** the window, page, Duo, loupe, pinwheel, boat and fold concepts from the review
  rounds. They were rendered for review only and never committed.

## M2 shell wiring: tabs, gallery, bar swipe, private tabs (2026-11-26)

- **Every saved tab comes back, none loads.** The whole list is restored at launch; engine tabs
  are made on first use. A saved tab (`pool.makeSavedTab`) holds only its address until it first
  attaches, then reads and decodes its state file off the main thread before restoring. Why: 100
  saved tabs cost 100 small objects at most, and nothing touches disk or WebKit before a tab is
  opened. While the file is being read, nothing may overwrite it with less (saves, discards and
  closes skip that tab).
- **Closing or archiving keeps the state file and thumbnail** (`close(_:keepingSavedState:)`,
  polish backlog M2a): Reopen Closed Tab and archive restore bring back history and scroll. The
  current state is written first. Storage's `TabSessionWriter` deletes files no row names; at
  launch, thumbnails outside `referencedTabIDs()` are pruned at background priority.
- **The bar swipe moves the page, not the glass.** The motion table says a snapshot of the glass
  slides; here the glass stays where it is and only the pill's host label slides inside it (the
  current one out, the neighbour's in). Same rule underneath (never move live glass), cheaper (no
  glass snapshot, which would need a render pass per swipe start), and the bar never seems to
  leave. The neighbour preview is its live web view re-parented into a preview container (no
  reload, cancelled swipes detach it again) or a 2x snapshot taken as it left the screen.
- **The swipe spring runs frame by frame** (`SpringDriver`, `Motion.tabSwitchSpring`), like the
  toolbar snap: the release velocity carries in, and a finger can grab the page mid-flight
  without a jump. Commit at half the projected travel (UIScrollView's normal deceleration).
- **The swipe ends when the page is visibly at rest, not at the spring's settle.** The driver ran
  the spring to within 0.001 pt of the target: on a 400 pt page about 0.85 s, of which the last
  0.5 s moves under a point, while the new tab waited for the hand-off (pill text, touches). Now
  `SpringDriver(restDistance:)` lands on the target once the page is within 0.5 pt and its spring
  velocity covers less than 0.5 pt over the frame (`Signposts.visualSettle`, the gallery's rule),
  then hands off. Velocity, not the last sample's change, so a start near the target with a
  flick's momentum never reads as rest. The jump is below a pixel step the eye can follow. The spring is unchanged (0.35 s, bounce 0.12,
  the motion table's row).
- **One pan recognizer per bar view** decides by its first velocity: sideways switches tabs, up
  opens the gallery (the same `TabGalleryTransition`, finger-driven). It never begins on the
  collapsed pill or during a snap (`acceptsBarGestures`).
- **The gallery is a child view controller over the page**, under the chrome and the search sheet,
  not a presented one: the page's web view stays where it is, so opening a card re-parents nothing
  and Back/Forward state never moves. The chrome fades and slides 24 pt down with the zoom.
- **Opening a card grows the card's thumbnail**, not a live snapshot of the page: the web view was
  just attached under the gallery and may not have drawn; the thumbnail is already decoded in
  memory. The live page shows when the gallery leaves.
- **Private tabs share one non-persistent data store** made with the first private tab and dropped
  (with its data) when the last one closes. Their per-site choices (zoom, Desktop Site,
  permissions) live in memory for that session; reading falls back to the regular choices. No
  state files, thumbnails on disk, history, typed-input learning or remote suggestions.
  `TabStore` already keeps them out of persistence.
- **The private tint is a quiet dusk violet** (`Palette.privateGlassTint`,
  `privateBackground`): on the glass, behind the status bar and in the private gallery. No badge
  or banner (docs/ui-reference.md).
- **The archive runs when both the tab list and the settings are in**, then on each foreground.
  Before an archive pass, hidden tabs with a web view ask WebKit about media, so a tab playing
  sound stays (`isTabInUse` = `Tab.isBusy`).
- **Downloads toast instead of an alert.** A finished download no longer interrupts: a toast says
  so with Show (the Downloads sheet), and the page menu lists Downloads while there are any.
- **Page zoom per site in Storage** (`v6.sitePageZoom`), answered from an in-memory map loaded
  after the first frame, like Desktop Site.
- **Perf cost:** a bar swipe start attaches at most one web view (about 1.5 ms) or adds one image
  view; a tab switch adds one WebKit snapshot of the page leaving (2x, kept only for the two
  neighbours, about 5 MB each decoded). The gallery is built when opened and released when it
  closes (superseded 2026-11-27: one gallery is kept ready, see "Gallery open and bar swipe
  speed"). Engine-tab watches are one Observation per tab with an engine tab.

## Tab gallery: the app-switcher cascade on a plain scroll view (2026-11-26)

- **Chosen:** the gallery works like Arc Search's switcher, which copies the iPhone app switcher:
  one row of page-shaped cards, later tabs on top, the left ones bunched and slightly smaller,
  swipe a card up to close, tap to zoom in. Numbers and sources: `docs/research/arc-tab-switcher.md`.
- **Built on a `UIScrollView`, not a `UICollectionViewLayout`.** Every card's position depends on
  the scroll offset, so a collection layout would have to invalidate on every bounds change and
  re-apply attributes to every visible cell each frame. Here the scroll view only supplies the
  physics (deceleration, rubber band, the projected stop rounded to a card), and the gallery
  places its few visible cards itself from `scrollViewDidScroll`: `center`, `transform`, z order,
  a title's alpha and a mask width, no layout pass. Cards are pooled views. Main-thread work per
  120 Hz frame while scrolling 100 tabs: p95 1.6 ms on the simulator.
- **What it costs:** the gallery does its own reuse, prefetch, hit testing (the top card takes the
  touch where cards overlap), VoiceOver order and three-finger scroll, and drag-to-reorder with a
  drop interaction instead of the collection view's. Changes animate with `CardMotion` (one spring
  per moving value, stepped on one update link), so a scroll or a second close joins a running
  reflow without a jump; a diffable data source would animate each change on its own.
- **Regular width keeps a grid, now paged sideways.** Arc has no big-screen layout; the iPad app
  switcher is a sideways grid. Four columns by two rows in landscape (two by two since the
  2026-11-27 UX audit, for bigger cards; two by two in portrait), one
  page per flick, columns even so the middle gap sits on the fold. The same swipe up closes.
- **The open zoom scales the cards with the page.** At the page end the cards are scaled about the
  tapped card until it covers the page, so its neighbors slide past the screen edges as it grows,
  the way the app switcher reads as a zoomed-out view of the apps.
- **Close by swiping up, not sideways.** Sideways now scrolls. Close also stays in the card menu
  ("Close Tab — or swipe the card up") and as a VoiceOver action; the card has no X button, as in
  Arc and the app switcher.
- **The swipe up from the bar is the home-indicator swipe.** `TabGalleryTransition` gained
  `track(translation:)` and `release(velocity:)` (additive; `update(progress:)`/`finish(at:)`
  stay): the page follows the finger in 2D as a card and the transition decides where a release
  lands, by projection, with the shell's `gallerySwipeCommit`/`galleryFlickSpeed`. The shell's bar
  swipe hands it the raw translation and velocity, two calls in `TabSwipe`.
- **A dark, blurred backdrop.** The gallery is a layer over the page (the shell keeps the page
  under it), so a thin dark blur of the page, dimmed, stands behind the cards, as the app
  switcher and Arc do. One `UIVisualEffectView` that never moves; the cards scroll above it.
- **Never an empty switcher.** With no tabs, the tabs button and the swipe up open the search
  field. An empty tab shows the start screen (`EmptyTabView`: the Stem mark drawn in layers, which
  spins under a finger; one sentence; Search while the keyboard is down), and the search sheet is
  clear over it. A new tab's card is the mark on paper. The views live in TabGalleryUI, next to the
  card that shares the mark; the shell installs the start screen in three lines.


## First-run intro (2026-11-26)

- **Chosen:** a short intro on first launch only, replacing "no onboarding" (the owner's choice;
  docs/ui-reference.md, "First run"). Steps: the Stem mark assembling, the promise, what's inside,
  pick your icon, the blocking demo, Browse for Me where Apple Intelligence can run (below,
  "Setup steps in the intro"), the default-browser step (gated), then a dissolve into the
  search field. Skip on every step. Structure and rhythm follow Arc Search's intro; the look is
  Plain's own (below, "Intro styling"). The reasoning is in docs/research/intro.md.
- **Its own window above the browser's.** On first launch the scene shows only the intro; the
  browser is built when the intro finishes, so its search field takes focus and the keyboard rises
  while the intro fades off the top. After the intro was seen, launch runs one user-defaults read
  (`IntroGate.shouldShow`, key `PlainIntroSeen`) and nothing else of the intro: no views, layers
  or images are made. `-PlainIntroSeen YES` (the argument domain, Release too) marks it seen for
  the perf and smoke tests; isolated runs (`-PlainInMemoryStore`/`-PlainTestStore`, any build)
  skip it unless the Debug `-PlainShowIntro` or `-PlainRespectIntroSeen` is given.
- **Splash in Core Animation, steps in SwiftUI.** The mark is the icon's own geometry (ported from
  `Brand/tools/gen_icon.py`) as shape and gradient layers; the fold is a half turn of a
  `CATransformLayer` about the crease, with a double-sided coral back. Every splash and field
  animation runs on the render server at up to 120 Hz (`preferredFrameRateRange` 80–120). The
  steps are low-frequency static screens, so SwiftUI: its blur, opacity and offset transitions are
  Core Animation filters too.
- **The blocking demo reflows instead of wiping** between two pictures: the clutter leaves piece
  by piece and the article closes up, which shows what blocking does to a page.
- **Icon colorways:** Dawn (the app icon), Night, Coral and Paper, each an Icon Composer document
  from the same generator (`gen_icon.py --all`), compiled as alternate icons
  (`ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES`; actool takes `.icon` documents and writes
  `CFBundleAlternateIcons`, checked in the built Info.plist). The picker's previews are ictool
  renders in FeatureUI's resources (`Brand/tools/icon_previews.sh`), decoded off the main thread.
  Settings gets one row, App Icon.
- **Default-browser prompts gated on the entitlement** (`FixedChoices.defaultBrowserPromptsEnabled`,
  `WebBrowserEntitlement`): without Apple's default-browser entitlement Plain cannot be picked as
  the default, so the prompts would point at a choice that is not there. Granted 2026-12-02 for the
  TestFlight app's id: on there, off in Plain Dev. Both prompts are built and tested
  (`-PlainForceDefaultBrowserPrompts` in Debug). The button opens the Default Apps settings
  (`openDefaultApplicationsSettingsURLString`). The empty-tab card is hosted by the start screen
  itself since 2026-11-30 ("The default-browser card on the start screen").
- **Brand art colors** (`DesignSystem.BrandArt`): the mark's and the dawn's colors live in
  DesignSystem, used only by the mark and the intro. The demo page's fake ads keep their own loud
  colors on purpose.
- **Perf cost:** after the intro was seen, one defaults read on the launch path. FeatureUI's
  resource bundle adds four 180 px PNGs (150 KB), read only by the picker.

## M3 Duo layouts: panes, side tabs, folds (2026-11-26)

- **One layout model, from geometry only.** `DuoLayout` (ShellUI, plain values tested on macOS)
  decides from the root view's page area (safe area: status bar, the system's vertical bar), its
  size classes and `reservedRegions` (`.division` with `.includeInactive`, `.occlusion`): whether
  side tabs and a split can show, the sidebar's state and docked width, the pane frames and the
  chrome's lane. No device, `UIScreen` or orientation checks. It runs before every layout pass.
- **One pill, over the focused pane.** The plan's "each pane has its own top pill" became the
  existing bottom pill riding a lane over the focused pane (the brief: keep the existing chrome).
  The pill, search field, toast and button bar all act on the focused pane; a touch in the other
  pane focuses it and the pill slides over (`Motion.urlFocus`). The focused pane gets a 2 pt
  `Palette.accentOnGlass` ring and both panes a 6 pt gutter, only while a split shows.
- **Split on the crease, panes beside the fold.** Flat, the primary pane's width is set to the
  crease (when both panes keep 375 pt), so a later book pose barely moves them. Partly folded,
  `UIArrangementViewController` gets no fixed width and places one pane on each side of the fold
  itself: with a fixed width that crosses an active fold it hides both panes (seen on the
  simulator). A split needs two 375 pt panes (`FixedChoices.splitMinimumPaneWidth`), so inner
  portrait (669 pt) shows one pane.
- **A flat split is two plain frames, not the arrangement (2026-11-28).** In a portrait-shaped
  area (the iPad in portrait, 1032 by 1376 pt) `UIArrangementViewController` shows the primary
  view alone over the whole area and hides the secondary, even with the primary's width fixed to
  half (`state(for:)`: primary not hidden, secondary hidden; seen on the iPad Pro 13" and mini
  simulators). Open in Other Pane then left one page on screen. A flat split now sits in a plain
  host that sets both frames from the layout's primary width; the arrangement only holds a partly
  folded split, which is what it is for.
- **Slot `i` shows pane `i`.** The two `PaneSlot` view controllers never trade panes; where only
  one pane can show (outer screen, inner portrait, no split) the focused pane's slot sits alone in
  a plain full-size container beside the arrangement: partly folded, the arrangement shrinks a
  lone view to one side of the fold (or hides it when its width is fixed), and a single page must
  keep spanning the screen. The web view stays in its slot's container through a fold; only the
  slot moves between the hosts. The other pane's tab is detached (suspended, a live tier when it
  comes back) and re-attached on unfold. Swap and Close Pane re-parent web views without a reload.
- **The other pane keeps the expanded bar's bottom inset**, so a focus switch never relayouts
  either page; only the focused page's inset follows the collapsing bar.
- **Tab Layout is Above, Left or Right** (owner feedback, replacing Regular / Side Tabs): a tab
  strip across the top of the page area, or a sidebar on the left or the right. Left is the
  default (`FixedChoices.defaultTabLayout`: the inner screen has spare width beside a page and
  little height, and the system's vertical bar is on the right). Older stored values map on read:
  "sideTabs" to Left, "regular" to the default. The app switcher (swipe up from the bar, Show All
  Tabs) stays in every layout; the Tabs button opens it with Above and hides or shows the sidebar
  with Left and Right.
- **Tab Layout gates on the page, not the window.** It applies where both size classes are
  regular and the page is at least 640 pt wide; elsewhere (outer screen, iPhones) the app switcher
  is the only tab list and the Settings row is disabled with a footer saying why. A sidebar also
  needs 640 pt left beside its 64 pt rail: on the Duo that is inner landscape (867 pt beside the
  vertical bar); inner portrait leaves 605 pt, so Left and Right show the strip there and the
  setting is kept. The strip (48 pt, `FixedChoices.tabStripHeight`) pushes the panes down; a split
  stays on the crease under it. Expanded (260 pt) would leave 607 pt in inner landscape, so there it floats over the
  page (with a shadow) while the page keeps the rail's width; it docks where it leaves 640 pt.
  Rail is the widest state during a split or a book pose.
- **The sidebar resizes without relayout.** Rows are laid out at the expanded width and clipped
  by the sidebar; a drag moves only the sidebar's width (pages keep theirs), and the release
  springs to the nearest state (`SidebarDrag`, `Motion.sidebarSettle`, bounce only after a flick)
  and then docks once, inside the spring, so each web view gets one new frame.
- **Right mirrors Left.** The sidebar pins to the trailing edge of the safe area (inside the
  system's vertical bar), widens toward the page, floats Expanded from the right, and its rows
  keep the tile first. A drag's direction is flipped, the states and springs are the same.
- **The strip reads the same data source as the sidebar** (`SideTabsDataSource`): tap to show,
  long press for Open in Other Pane and Close Tab, drag to reorder within a list, a close button on
  the focused tab, + at the end (long press: New Private Tab), private tabs after the regular ones,
  tinted. Fixed 170 pt tabs that scroll sideways, the focused one scrolled into view.
- **Tiles until site icons are stored.** Rail rows show the site's first letter ("W" for
  en.wikipedia.org) on a tile; a favicon replaces it when Storage's icons reach the shell.
- **Fold safety.** `viewWillTransition(to:with:)` fires on fold and unfold (verified on the
  simulator: 951x669 to 466x678 and back). Inside its animation the layout is decided for the
  final bounds and laid out once (web views follow their pane by autoresizing, one frame each);
  page insets wait for the completion. Partly folding has no size change: it reaches the layout
  through the reserved regions (`updateViewConstraints`). Desktop or mobile is chosen at
  navigation start, then follows the pane once the fold settles (superseded 2026-11-27, see
  "Desktop or mobile across the fold"); a tab opened into a pane is attached before it loads, so the choice uses
  that pane's width.
- **Per-window state** (superseded 2026-11-27 by "Open in New Window: one tab store, a scene per
  window"). Each scene keeps its `TabStore` window id and its sidebar state in
  `UISceneSession.userInfo`; `EngineTabs` acts on that window only. No multi-window UI yet
  (`UIApplicationSupportsMultipleScenes` is off), so a scene without a saved id, or whose window
  is gone, takes the first saved window: that is the one scene's tabs. "Open in New Window" will
  need one app-wide `TabStore` and a new window for an unmatched scene (polish backlog).
- **Perf cost:** one more view controller (the arrangement) and two pane slots, made once. A
  split keeps two attached web views (both live; the pool already never discards attached tabs).
  Layout runs one `DuoLayout` value computation per layout pass and touches constraints only when
  it changes. The sidebar is built only when side tabs show.

## Intro styling: paper and a dawn window (2026-11-26)

- **Chosen:** the owner said the first intro copied Arc's look. The steps, words and rhythm stay;
  the look is Plain's. Paper is the ground (the launch color, so launch hands over with no change).
  The dawn from the mark (sky, coral sun, deep-blue planet, mint rim) shows through a window cut
  in the paper at the top. It is tall on the promise and default steps, with the mark on its sill,
  and a 56–76 pt band on the busy steps, and its sun climbs a little each step. Headlines are New
  York, the Reader's serif, with a coral stroke under the one word, cut at the fold's angle.
  Feature cards are paper sheets, small rings show the step, and the main button is Lagoon Liquid
  Glass.
- **Rejected: the horizon** (the dawn as a planet and sun at the foot of the paper, SF Pro
  Expanded). It felt closer to Arc's full-screen atmosphere, and the sun and dark planet fought the
  buttons. Codex compared both mockups against Brand/identity.md and Arc's frames and picked the
  window.
- **One signature motion:** after the splash the dawn opens out of the mark's own window into the
  page's window while the mark settles on its sill. Steps lift away like a sheet instead of
  blurring, so there is no blur pass at all now.
- **Core Animation for the dawn** (`DawnView`): the window and its sky, sun and planet are views
  whose frames move in one UIKit spring, and the sky's colors in a matching layer animation, so
  the render server runs them. The old field's drifting blooms are gone: nothing animates while a
  step is still.
- **Contrast:** the main button's fill is Lagoon a step deeper (`#2366F0`), so its white label
  holds 4.5:1 (Lagoon itself gives 4.2:1). The demo's tracker badge uses ink text on mint and coral.
- **The mark's shadow** on paper comes from a shadow path on its own layer
  (`StemMarkView(shadowed:)`), not a SwiftUI shadow, so it needs no offscreen pass.
- **One paper hook** (`IntroPaper`): the intro's ground view and its sheets' fill come from one
  place, so the shared paper texture (a parallel lane) is applied there and nowhere else in the
  intro. The intro builds no texture of its own.

## Setup steps in the intro: Browse for Me, shown (2026-11-27)

Owner: "Things that need the user to set something up, like Apple Intelligence, should be
elegantly added to the onboarding without overcomplicating it … Don't be wordy, and follow the
current principles of showing things, like the ad blocker switch." And: "Don't be too annoying.
Show it only where needed, elegantly; follow what credible research says."

- **Grounded in Apple's HIG.** Onboarding: "design a flow that's fast, fun, and optional",
  "Teach through interactivity", "Postpone nonessential setup flows", and if people skip, "don't
  present it again on subsequent launches"; "Don't let large downloads hinder onboarding".
  Privacy: "Request permission only when your app clearly needs access", and avoid asking at
  launch unless the feature needs it
  ([Onboarding](https://developer.apple.com/design/human-interface-guidelines/onboarding),
  [Privacy](https://developer.apple.com/design/human-interface-guidelines/privacy)). So the step
  is a demo first and a setup only when the setup is the one thing missing, shown once with the
  rest of the intro, skippable, with no prompt, badge or reminder after it. Outside the intro the
  AI entries stay left out while Apple Intelligence can't run (above); any later in-context hint
  belongs to the switched-off-features lane, not here.
- **What needs the user, and what made it in:**
  - **Apple Intelligence (Browse for Me, Summarize): in.** The one Plain feature that a switch
    outside Plain turns off, and real value: an answer with sources instead of ten links. A step
    after the blocking demo, so the intro's two shows sit together and its last step leads into
    the search field where Browse for Me lives.
  - **Default browser: already a step**, behind `FixedChoices.defaultBrowserPromptsEnabled`
    (nothing shows while it is off). It stays last, after Browse for Me.
  - **Password managers, AutoFill, passkeys: out.** There is nothing to set up for Plain: AutoFill
    uses whatever manager the user already chose for Safari, and passkeys use the system's
    (`FixedChoices.passkeysEnabled` and the entitlement turn both on). A step would teach the
    system, not Plain, which the HIG says onboarding should not do.
  - **Widgets and the Lock Screen: out.** No API adds a widget, so a step could only describe the
    Home Screen's edit mode: a tell, with nothing to press. They are findable where people look
    for them.
- **The step** (`BrowseForMeDemo`, `IntroSetup.browseForMe`): "Let Plain *browse* for you" over a
  mock of Plain's own search on paper. The question types itself into the field, Browse for Me is
  pressed, three source chips show an open ring and turn into numbers, and three short points arrive, each
  ending with its Lagoon citation, as the real summary writes them (about 3.5 s). It plays once by
  itself; a tap on its Browse for Me row plays it again, as the blocking demo's toggle flips. Every
  part holds its place from the first frame, so nothing moves while it plays. The step sits near
  the window and stays anchored there, so nothing moves when the buttons change; under Reduce
  Motion the finished example shows at once. Its text follows Dynamic Type up to the largest
  standard size (chips keep only their numbers where they can't fit); past it the step scrolls
  above the buttons. One line under it,
  by state:
  - available: "Written on this device, with every source cited." Next. Nothing to do. (Was
    "on your iPhone"; Plain runs on iPad too.)
  - Apple Intelligence off: the same line, and in the buttons the route, "Settings › Apple
    Intelligence & Siri", over Turn On Apple Intelligence, with Not Now under it. The route sits
    with its button so it is on screen at every text size (the step above may scroll). Neither
    blocks: Skip and Not Now always go on.
  - model downloading: a download mark and "Apple Intelligence is getting ready…", with Next.
  - device not eligible, or a language the model doesn't read: no step at all.
  Turned on in Settings, or finished downloading while the step is up, the line becomes a check
  mark and "Apple Intelligence is ready.", and the buttons become Next.
- **Settings destination:** `UIApplication.openSettingsURLString`, Plain's own page in Settings.
  No public URL opens Apple Intelligence & Siri (checked in the iOS 27.2 SDK: UIKit has only the
  app's page and Default Apps; FoundationModels has none), and private `App-Prefs:` URLs are not
  used. That is why the line names where to go.
- **Re-checks:** the answer is read once before the first step (during the splash; the first step
  waits at most 0.4 s for it, else the intro goes on without the step), again on arriving at the
  step, when the app returns to the foreground, and every 2 s while the model is getting ready and
  the step is on screen. Nothing runs on the other steps, and after the intro was seen none of it
  is made. The steps are decided before the first one, so the rings never change under the user.
- **Asks no permission.** The step opens Settings only when tapped; no system alert is involved.
- **Dynamic colors resolve on any thread.** SwiftUI resolves colors on its render thread during
  some animations; DesignSystem's `UIColor(light:dark:)` and the paper tokens had providers
  isolated to the main actor (the module's default), which trap there (seen in the intro's UI
  tests). Their providers are now `@Sendable` and nonisolated (`UIColor.anyThread`): they only
  pick between fixed colors. The demo's reading chips use an open ring and the downloading line a
  static mark rather than spinners, so nothing on the step moves without a reason.

## Apple Intelligence availability, shared (2026-11-27)

- **One check for screens outside a summary run:** ShellUI's `OnDeviceAI.availabilityCheck()`
  returns a closure that reads `SystemLanguageModel.default` off the main thread
  (`FoundationSummaryModel.currentAvailability()`), with the same mapping to `AIAvailability`
  (BrowserCore) as `SummaryService`. The intro takes it as `IntroViewController(aiAvailability:)`
  from the app, so FeatureUI needs no Intelligence dependency. Other screens that explain a
  switched-off feature use the same closure.
- **One Debug override:** `-PlainAIAvailability off,available` (`AIAvailability.scripted`,
  BrowserCore/AIAvailabilityOverride.swift) answers each call with the next state and keeps the
  last; names are available, off, notReady, notEligible, unsupportedLanguage. It is read only in
  Debug builds and isolated runs. An isolated run without it gets `.deviceNotEligible`, so no test
  depends on the Mac a simulator runs on.

## Sign-in: passkeys, passwords and the web-browser entitlement (2026-11-26)

Research and sources: `docs/research/sign-in.md`.

- **One entitlement does it.** On iOS, `com.apple.developer.web-browser` alone gives `WKWebView`
  passkeys for every site (Apple staff, forum 837755); the `.public-key-credential` key is macOS
  only. It also lets AutoFill's "Passwords" button show on web login fields: measured on the iOS
  27.2 simulator, a bare `WKWebView` in a plain app gets no button while a native field in the
  same app and Safari do. Apple granted it on 2026-12-02 and the key is in
  `Plain/Plain.entitlements` (signing with a managed entitlement the team lacks fails provisioning,
  so it waited in a file of its own until then). Passkeys and the default-browser prompts are on
  from that build.
- **No password store of Plain's own** (`FixedChoices.passwordsFromSystemAutoFill`). Firefox,
  DuckDuckGo, Brave and Chrome keep one and register as an AutoFill provider so they can offer
  "save password", which `WKWebView` can't trigger for other apps. Plain leaves passwords to the
  system's Passwords app and the managers the user already chose: a second store is one more to
  keep in sync, to secure and to export. Saving new passwords stays the managers' job (their
  apps and extensions).
- **Until the grant, steer sites to passwords** (`FixedChoices.passkeysEnabled = false`). WebKit
  without the entitlement refuses every passkey request yet reports a platform authenticator in
  `getClientCapabilities()` (measured), so sites offer passkey buttons and prompts that only fail.
  A page-world script makes the passkey feature checks answer "no", so sites show their password
  sign-in, like in a browser without passkeys. It keeps `PublicKeyCredential` itself (removing it
  breaks scripts that reference the type) and wraps with `Proxy` so functions still read as
  native code to bot checks. A request made anyway is refused at once with
  `NotAllowedError`, the error WebKit gives, which WebKit answers only seconds later or at the
  request's timeout (measured); the site's fallback runs right away, and one toast per site per
  launch says why. Silent (conditional) requests go to WebKit untouched.
  The page world gets no message handler of Plain's: the script fires a DOM event that the
  engine's world relays. Cost: one small script per frame at document start, a few proxies, no
  work until a site asks for a passkey.
- **Not built: a native AutoFill bridge.** Plain could show its own key button on login fields,
  open a native username and password field that gets the system's Passwords button, and copy
  the picked account into the page. It would work today with every password manager, but it is
  a second sign-in UI that the entitlement makes redundant, it moves passwords through Plain's
  own code, and it needs a design pass. Revisit only if Apple refuses or delays the entitlement.
- **Links from other apps** open in a new tab (`BrowserViewController.open(externalURL:)`), in
  place of a sheet, the gallery or the previous page's open question (which gets its safe answer:
  cancel, deny). At
  launch they wait for the launch focus, so the search field never comes up over the page. While
  the first-run intro is up, the intro gives way unseen and shows again next launch: Apple
  requires the requested page, not an interstitial.

## Appearance and dark pages (2026-11-26)

Research and sources: docs/research/dark-mode.md.

- **Appearance is a setting** (System, Light, Dark; default System): the owner asked for it, and
  no single default fits someone who wants the browser darker or lighter than the phone. Every
  other browser that offers it (Firefox, DuckDuckGo, Brave) has the same three choices.
- **Windows, not views.** `AppAppearance` sets `overrideUserInterfaceStyle` on every window of
  every scene (System is `.unspecified`), so sheets, menus, alerts, the keyboard and the intro
  follow without code of their own. A change crossfades each window for 0.3 s; a window whose
  colors do not change is not animated.
- **A launch copy in user defaults.** The database (the one store of the setting) opens after the
  first frame, so the last applied choice is also kept under `PlainAppearance` and read as the
  scene connects. Without it a Dark user on a light phone would see a light first frame flip to
  dark. The database value replaces the copy as soon as it is read.
- **Web views get a trait override.** Pages follow their window's style live. A web view outside
  a window ignores `overrideUserInterfaceStyle` (measured), so the pool sets
  `traitOverrides.userInterfaceStyle` on each web view to the style the browser's window shows,
  and background tabs load in the right colors.
- **Superseded 2026-11-27 (below, "Dark Pages: off by default, one suggestion"):** dark pages
  was automatic for everyone. The rest of this bullet is the engine's eligibility, which holds.
- **Dark pages is automatic, with a per-site switch** (`FixedChoices.darkPagesOn`). It runs only
  while the app is dark, never on a page that declares a dark `color-scheme`, asks for
  `only light`, has a readable `prefers-color-scheme: dark` rule, or already has a dark
  background. "Turn Off Dark Pages for This Site" is remembered per site (`darkPagesOff` table,
  in memory for private tabs) and applies without a reload.
- **Per-role darkening, not one root filter (changed 2026-11-27).** The first version put
  `invert(1) hue-rotate(180deg)` on `html`. On pages that mix dark and light sections (the owner
  on apple.com) it turned black heroes light and their white text near white on light, and
  flipped emoji and gradients. Now each color is changed by its role, as Chrome's and Safari's
  engines do: light backgrounds dark, dark text light, light borders grey, in OKLab with hue
  kept; dark backgrounds and light text stay exactly as made; pictures, video, canvases, frames,
  emoji and colored logos are never touched; text over a picture keeps the site's color; any
  text left under 4.5:1 is fixed. Style sheets get rewritten twins in the same cascade order;
  what they can't reach is fixed per element in idle time. Details and numbers:
  docs/research/dark-mode.md, section 9.
- **Logos, web components and frames (2026-11-27).** Black-and-white logo pictures are inverted
  after a check of their pixels (raster) or paints (SVG), as Safari does; open shadow roots and
  same-origin frames are darkened with the page; link previews get the script. Frames of another
  origin, closed shadow roots and pictures another origin won't share stay as made. Measured
  against the previous engine, interleaved on the same simulator (Mac load average 200-900, so
  medians are wide): engine work from scratch unchanged (`/big` elements 14.6-16.4 ms against
  11.8-25 ms, `/apple-big` 5.6-8.4 against 5-9.6); script per load `/big` 55-60 ms against 52-70,
  `/apple-big` 46-52 against 42-52; text contrast on apple.com, AP News and Hacker News unchanged
  (0 under 4.5:1; minimums 4.7, 4.88, 4.54). Details: docs/research/dark-mode.md, section 9.
- **A focused engine of Plain's own, not Dark Reader.** Dark Reader (MIT, compatible with
  AGPL) is the proven rewrite, but it maps every color (dark backgrounds get darker, light text
  dimmer) where Safari leaves them, inserts `<style>` elements into the page's DOM (Plain keeps
  all styling in adopted sheets so hydrating frameworks never see it), needs its own fetch path
  for other origins, and is ~300 KB per page. Plain's engine (~1,300 lines in
  `DarkPagesEngine.swift`) takes its techniques (twin sheets, typed variable twins, mask
  backgrounds as foreground, inline-style handling), Chrome's role thresholds and Safari's
  stated rules. No code is copied, so nothing to bundle or credit in a license file.
- **Cost accepted for quality.** Script per page went from ~1 ms (filter) to 10–50 ms on real
  sites and 37–44 ms on the largest test pages, ~200 ms over a whole AP News load, measured in
  the simulator; the first paint waits for the sheet rewrite and one restyle (15–25 ms on the
  largest pages). The filter's GPU cost while scrolling is gone. The device perf gate is the
  check that this holds on the phone.
- **No flash.** A guard keeps the root dark (#181818) from document start while the page is judged; the
  judgement runs in the first rendering update after the head's sheets load. The guard and the
  darkening are constructed style sheets (`adoptedStyleSheets`), never DOM nodes, so hydrating
  frameworks never see them. A darkened page's overscroll area is set dark
  (`underPageBackgroundColor`).
- **The site list is baked into the script.** A page must know at document start whether it is
  off, and a user script cannot ask the app synchronously. The pool builds the script with the
  list and swaps it in every controller when the list changes (rare), keeping the other scripts.

## Page appearance: polish bucket B7 (2026-11-28)

The review leftovers of "Page appearance works both ways" (below), and two of the engine's
recorded limits. Tests: `WebEngineTests/DarkPagesTests`.

- **Toward dark, a site's own pair on a surface it made stands when it reads (3:1).** A white
  label on a brand blue (#2973FF, 4.2:1) missed the 4.5:1 target and was pushed dark, because
  white can't get lighter. Now text on a surface the site made dark or mid-toned (one Plain did
  not convert) keeps the site's color when the pair reaches 3:1, WCAG's floor for large text and
  controls, as it already does toward light. Under 3:1 the text is fixed as before, so a pair
  that doesn't read never stays; text with a `-webkit-text-fill-color` of its own always goes
  through the contrast pass, both ways. Not the light rule whole (no floor): toward dark Plain has
  always promised readable text on dark surfaces, and a floor keeps that.
- **A shadow whose channels come from a variable is softened toward light** like any dark shadow:
  `rgb(var(--rgb) / .8)` becomes `color-mix(in srgb, rgb(...) var(--plain-a-rgb, 100%),
  transparent)`, the variable's twin holding 30% for dark channels and 100% for a light glow.
  The channels' own twin can't carry an alpha, and the alpha's place depends on the syntax
  (space or comma) the variable holds; mixing the whole color toward clear needs neither.
- **The ground past a converted page's edges follows the page.** A page judged with no
  background of its own carries Plain's on its root. When a later view brings one (a new sheet, a
  class on the body) Plain's leaves the root, so the site's shows as the page's, and the area
  past the edges takes its converted color; when the view goes, Plain's comes back. Looked at in
  idle time after a change of the page's sheets or of the root's or body's class or style: one
  or two style reads, no reload, both directions. It is driven by the engine's own watch, not
  the shell's address-change call (that one is sent only for pages shown as made and lightened
  ones). Found on the way: toward dark, Plain's own root background on such a page was lifted
  like a dark card on a light section (#242424 against #181818 past the edges); it no longer is.
- **A gallery goes on.** Two pictures over the check points are a gallery when a third of their
  size follows within their own gap plus a quarter of a picture's height (room for a caption),
  and shows. Before, any third picture of that size anywhere on the page counted, hidden ones
  too, so an article with three illustrations of one size stayed dark under Light. A gallery
  whose rows sit further apart than that is now lightened around its pictures (never the
  pictures); galleries with three different pictures at the points are unchanged.
- **A border held whole in one variable** (`--line: 1px solid #ddd; border: var(--line)`) is
  converted: the variable gets one more twin with its color alone (`--plain-e-line`), and the
  shorthand's color longhands use it. The shorthand is still never repeated (it would reset a
  width a later rule sets). The color is the value's first part that is one (a plain color, a
  color function over other variables, a color variable); an alias points at the other
  variable's twin, a shorthand's own `var()` fallback gives the twin's fallback, and a value
  with no color says `currentcolor`, so an override never inherits the twin of what it
  replaces. A sheet that defines the variable after using it is rewritten once more (only
  for a border's variable: nothing else would catch it, the element pass doesn't read borders).
- **A picture whose `src` changes is judged again as a logo**, and an inversion made for the old
  picture comes off in the same turn, before the next frame: a photo swapped into a logo's place
  never shows inverted, and a logo that replaces a lazy loader's placeholder is inverted.
- **Two values wait for `FixedChoices`** (bucket B1 owned the file): the 3:1 floor and the
  gallery's quarter are `DarkPages.asMadeContrast` and `DarkPages.galleryGap` in
  `DarkPagesEngine.swift`, marked TODO.
- **Limits looked at and kept:** anonymous `@layer` twins, in-place CSSOM edits, one late large
  sheet in one go, a grey CSS `fill` in a colored SVG logo, a theme class on a large subtree,
  closed shadow roots, `about:srcdoc` and `about:blank` frames, non-CORS pictures. The reasons
  are in docs/polish-backlog.md.
- **The capture test's card** is asserted again. On the iPad Pro simulator the first app launch
  of a test run never goes idle (every action waited the full 60 s, for more than four minutes),
  so the card's 8 s were over before the test looked. The capture test now launches the app
  once, ends it, and runs on the second launch, which idles at once (the card found 41 s into
  the test, the whole test 250 s there).
- **Engine test captures are blank on the test Macs** (`PLAIN_CAPTURE_DIR`: `takeSnapshot` in
  the package's test host returns a white picture for every page, old tests included). The
  looks were read from the UI tests' captures instead; the engine tests check computed colors.

## Page appearance works both ways: Light lightens dark-only sites (2026-11-28)

Owner: "the 'dark mode' feature for turning light apps dark shouldn't be dark mode only, it should
also turn dark apps to light if the selected setting is light. It's just a theme switcher that acts
appropriately; the goal is to make the user's experience comfortable, regardless of preference.
This doesn't affect our actual app theme settings state at all." This replaces "Light on a
dark-only site: not offered" in the section below; the rest of that section stands. Facts and
sources: docs/research/notes.md, "Page appearance, both ways".

- **Three page themes.** **Dark:** every page dark (the site's dark design, else Plain darkens it).
  **Light:** every page light (the site's light design, else Plain lightens it). **Off:** exactly
  as the site made it, nothing converted either way. Plain's own Appearance (System, Light, Dark)
  is a separate row and is never read or written by any of this.
- **One engine, mirrored, not a filter.** Lightening reuses the per-color engine that darkens
  (style-sheet twins plus an element pass, docs/research/dark-mode.md §9) with the direction as
  one value (`toLight`), set by the colors the page is shown in. No browser engine lightens
  (Safari's Adaptive Dark Mode and Chromium's Auto Dark go to dark only) and Dark Reader's Light
  scheme only compresses lightness, so a dark page stays dark; there was nothing to copy, and the
  mirror of the engine Plain already ships was the cheapest correct thing. Not taken:
  - `filter: invert(1) hue-rotate(180deg)` on the root with pictures inverted back: measured for
    darkening on 2026-11-26 and dropped (a second compositing pass over the whole page, washed
    colors, every picture, video, canvas and emoji has to be found and inverted back, and a
    lazy-loaded one flashes inverted first). The same holds toward light.
  - a second, separate "lightener": two engines to keep right; the walk, the twins, the budgets
    and the watch for added content are the same work.
  - `color-scheme: light` alone: it only changes the browser's own colors (canvas, form controls);
    a site that paints its own dark background stays dark.
- **What changes toward light** (`FixedChoices.lightPages…`): backgrounds darker than OKLab L 0.5
  turn light and keep their order: black lands on about #F0F0F0 (a soft paper, as far off white as
  Dark's #181818 is off black) and the lighter dark surfaces (#121212 to #2d2d2d) rise from it to
  near white, so a raised card stays the lighter one, as light designs are made (mirrored, cards
  came out greyer than the page: design review); text lighter than 0.5 turns dark (white lands near #1B1B1B); dark borders become a light
  grey. Hue and as much chroma as fits are kept, and text keeps 4.5:1.
- **What stays as made, always:** pictures, video, canvases, other origins' frames, CSS
  background pictures, emoji and colored logos (no filter is ever put on them); a shadow's
  color (it keeps 30% of its opacity: one made to show on dark is heavy on light); a
  see-through dark layer (a scrim on a photo, the dimmer behind a dialog; under 0.75 alpha); a
  surface the site made mid-toned or light, with the text on it (a blue button's white label, a
  light card). Only a white wordmark on a transparent ground that would vanish is inverted, as a
  black one is toward dark (Safari's histogram rule, mirrored).
- **Symmetric detection.** Toward dark, as before: a light root background and no dark design
  (`color-scheme`, `prefers-color-scheme: dark` rules). Toward light, the page is shown in light
  colors, so a site with a light design is already showing it; a page still dark there was made
  only in dark. It is lightened when its root background's luminance is under 0.08 (or it has
  none and declares a dark scheme alone), unless it says `only dark`, or it is **dark for what it
  shows**: one video, canvas, embed or code editor covers a third of the screen (a player, a map,
  a game, a WebGL app, an editor's own theme), or pictures show at four of the five points the
  checks look at (a photo viewer, a gallery; a hero across a wide screen covers three and is not
  one). Three or more different pictures at those points are a gallery, or two on a page with
  a third picture of their size (an article can open on two illustrations; a gallery goes on in
  rows); one alone is a
  viewer only on a page that doesn't scroll. A picture or player that shows nothing (faded out)
  has no vote in any check: what shows under it is read. Those stay as made; converting the frame around the content gains nothing and the
  dark is part of it. Looked at on the first frame, at DOMContentLoaded and at load, and again
  when a single-page app changes its address.
- **The dark check** (Off, light colors) mirrors the light check: the root must be dark, at least
  three of five sampled points dark (pictures leave the vote, mid greys and colors are neither),
  and the page not dark for what it shows. It reads nothing but styles and layout, after load, in
  4 ms slices, and puts nothing of Plain's on the page.
- **One suggestion, two wordings.** Plain in dark colors over a light-only page offers Dark; Plain
  in light colors over a dark-only page offers Light, the same card: "Page Appearance" / "Show
  every website light, even ones made only in dark?" / No Thanks, Use Light (Use Dark the other
  way). One answer covers both: it is about Page Appearance, and help that was declined does not
  come back in other words. The accepted theme becomes the default, as before.
- **The menu reads as three themes:** Dark "Light sites turn dark", Light "Dark sites turn light",
  Off "As the site made it". Light is offered on every site (the "made only in dark" line and the
  disabled state are gone). Settings' footer: "Shows websites dark, light or as they were made,
  apart from Plain's own colors. Change one site from the address bar." The area past a converted
  page's edges (and the strip under the status bar) takes the page's own converted background,
  tint included. The glyphs stay (moon, sun, slashed circle): they already name a theme each.
- **Cost** (numbers in docs/research/notes.md): on a 6,300-element page the light direction
  costs what the dark one does (48 against 45 ms of script, first converted frame 34 ms after
  DOMContentLoaded in both); a page shown as made pays one sliced check after load (2 to 6 ms);
  link paint and memory are unchanged against dev in an interleaved A/B.

## Page appearance: Dark, Light or Off for websites, learned from the first pick (2026-11-28)

Owner: "Plain's theme follows the setting Light, Dark or System. The new toggle should toggle
Light, Dark or Off for the pages … doesn't mix the two features, and is clear", and "we save the
choice for other pages that can support it". This replaces the on/off indicator of the section
below; its engine, suggestion and per-site memory stay.

- **Two features, two names.** *Appearance* (System, Light, Dark) colors Plain: its windows,
  chrome, sheets. *Page Appearance* (Dark, Light, Off) is how websites look, nothing else. A page's
  appearance is applied to its web view alone (a per-web-view `prefers-color-scheme`, plus Plain's
  darkening for Dark), so the pill, the bar and the status bar never change with it, and Plain's
  Appearance never changes a page's choice. In Settings they sit one under the other with their
  own words.
- **The three states.** **Dark:** the site's own dark design where it has one, Plain's darkening
  where it doesn't. **Light:** the site's own light design. **Off:** the site as it was made (a
  site with both designs follows Plain's colors, as every browser does by default).
- **Light on a dark-only site: not offered.** *Superseded the same day by the section above:
  Light lightens it.* (Was: lightening a design made in dark is not the mirror of darkening, and
  no engine does it, so Light showed disabled with "This site is made only in dark".)
- **The default is learned, then deliberate** (`PageAppearanceChoices.choose`):
  1. Nothing chosen: every site as made (`FixedChoices.defaultPageAppearance` is nil).
  2. The **first pick** from the page's control (or Site Settings) becomes the default for every
     site that can show it, and a toast says so: "Dark is now the default for websites", with
     **This Site Only** to keep it for that site instead. The suggestion's Turn On sets Dark.
  3. After that, a pick is **for that site only** (an exception), and the default stays. Picking
     what the default already is clears the exception. **Use for All Sites** in the menu makes the
     site's choice the default on purpose; Settings › Page Appearance changes it too.
  4. Every other site's own choice survives a change of the default: it was the user's answer for
     that site.
  Why this rule: the owner wants one answer to carry ("save the choice for other pages") and a
  broken site to be fixable without undoing that; the alternative (every pick sets the default)
  turns a one-site fix into a global change, and the opposite (every pick per site) never learns.
  The first pick is the only one that carries, it says so, and it can be undone in one tap.
- **The control shows whose choice it is.** The menu's title reads "Page Appearance · This
  Site" or "Page Appearance · All Sites" (plain "Page Appearance" while nothing is chosen);
  VoiceOver reads "Dark, this site" / "Dark, all sites". The checked item is what the page shows.
- **Where it lives.** A glyph at the pill's leading edge while Plain changes the page (Dark or
  Light), or while this site is Off against a default (the way back). Its tap opens a menu, not a
  cycle: with three states a cycle makes the user tap through a state they don't want (Light
  flashing a dark site) and can't be predicted; a menu shows all three, checked, and picks in two
  taps, as Safari's page menu does. The same menu is Site Settings' **Page Appearance** on every
  web page, the way in while the pill shows nothing.
- **Glyphs that read at a glance:** a moon (`moon.fill`) for Dark, a sun (`sun.max.fill`) for
  Light, in the accent; a slashed circle (`circle.slash`) for Off, in the ink. Three shapes, so a
  state never depends on a tint, and the same glyphs in the menu. (The half circle, which reads as
  "dark mode on or off", is gone: it changed meaning by color.)
- **The suggestion** stays one-time, before any default exists: "Page Appearance" / "Show every
  website dark, even ones made only in light?" / No Thanks, Use Dark, on a light page in dark
  colors (and its mirror for Light, section above). Use Dark makes Dark the default.
- **Settings:** the Dark Pages switch becomes **Page Appearance** (Off, Dark, Light), the default,
  under Appearance, footer "Shows websites dark, light or as they were made, apart from Plain's
  own colors. Change one site from the address bar." Appearance's footers now speak of Plain's own
  colors only ("Plain's own colors stay dark"), so the two rows never claim each other's job. It
  stays because the default needs a place that isn't a page, and it replaces the switch rather
  than adding a row.
- **The status bar belongs to the page.** On phones the page runs under the status bar (as in
  Safari), so the strip there shows the page's top in the page's colors and iOS picks the status
  bar's ink from what is under it. A page shown Dark in a light Plain has a dark strip with white
  ink; that is the page, not Plain's theme changing. The bars, the pill and the sheets keep
  Plain's colors (design review 2026-11-28 raised it; kept on purpose).
- **Per site, private, motion, feel:** each site's choice is remembered (Storage
  `sitePageAppearance`, the sites turned off before moved in as Off); a private tab's picks last
  for its session and never set the default; every pick plays the selection tick and crossfades
  the page from a snapshot (no reload, no white flash); the web view takes the site's scheme
  before the page's first style, so a page never loads in the wrong one.

## Dark Pages: off by default, one suggestion, an indicator in the field (2026-11-27)

(Superseded in part by "Page appearance" above: the indicator, the toggle and the Settings switch.)

Owner: "By default keep it off … show a little banner as a suggestion … an indicator in the
address text field." Research, plan and the Codex plan review: docs/research/dark-pages-optin.md.

- **Off by default** (`FixedChoices.darkPagesDefaultEnabled`), for upgraders too: it was on for
  two TestFlight days without anyone choosing it, and the suggestion is how an upgrader learns
  the default changed. Every engine gets some pages wrong (Safari 27.3's included); a user who
  chose it forgives a broken page and knows where the switch is. Safari 27.3 ships the same
  shape: off, a Try on bright pages in dark mode, a per-site switch.
- **A switch and per-site choices.** Settings › Appearance › Dark Pages (`BrowserSettings.darkPages`)
  darkens sites automatically; a site's own choice (on, off, automatic; Site Settings or the
  indicator) beats it either way and is never cleared by it. Sites turned off before stay off.
- **One owner, complete at launch.** `StorageSiteDarkPagesStore` holds the switch and the site
  lists, with a launch copy of all of it in user defaults, so a restored page never darkens a site
  the user turned off before the database opens. Every window's pool follows it.
- **Pages it doesn't apply to are never touched.** No guard, no twins; one light check after
  load (sliced, visible pages only, stricter than the darkening's judgement: the root and a
  five-point sample) reports `available` or `off` for the indicator, Site Settings and the
  suggestion. Light colors read nothing.
- **The indicator** is `circle.lefthalf.filled` (Apple's Dark Mode symbol; the moon is Focus) at the
  pill's leading edge, 44 pt: accent while applied, ink while the user turned it off here (a
  working switch, not a disabled one), absent otherwise. A tap toggles the site with a tick and a
  0.25 s crossfade from a snapshot, no reload. VoiceOver: "Dark Pages", On / Off.
- **The suggestion** is a small glass card (title, one sentence, No Thanks / Turn On) by the bar,
  above it at the bottom and under it in the top bar, 2 s after a light page in dark colors was
  checked, for 8 s, never over a sheet, the keyboard, a toast, the reader or a collapsed bar, never
  in a private tab. Turn On and No Thanks are final; untouched, it comes back on another site in a
  later session. A card, not the one-line toast: it asks a question with two worded answers, like a
  TipKit tip; ✕ would read as "not now".

## Paper texture (2026-11-26)

- **Chosen:** the Paper surfaces carry a faint, fine paper texture, so "plain" reads as plain
  paper. One seamless tile, generated in code (`DesignSystem/PaperTexture`), baked opaque onto the
  Paper color and drawn by Core Animation as a pattern in the layer's background color. Surfaces
  adopt it with one call: `Paper.apply(to:)` (UIKit), `PaperBackground()` (SwiftUI). The reader
  page tiles the same pixels as a CSS `background-image`.
- **Recipe:** a 256 px tile (about 85 pt at 3x), three layers on a torus so tiles meet without a
  seam, added to the base in 8-bit levels: *formation* (value noise on 16 and 8 px lattices,
  σ 0.45 levels), *tooth* (white noise softened by a [1 2 1] blur, σ 2.2) and *fibres* (625 short,
  tapered, gently wandering strands, 8–32 px, on a full jittered grid so none cluster, 2.05–5.2 levels,
  60 % darker, 40 % lighter). The fibre field is high-passed (minus a 25 px box blur, twice), so
  where strands gather there is no soft cloud for the eye to find again one tile over. Night paper
  on Deep Lagoon is weaker (σ 0.28 / 1.1, 529 strands at 2.0–4.25 levels, mostly lighter). Day
  shadows move blue most and red least (warm; red is already 255, so it barely moves and its
  average stays put); night highlights move blue most (a cool sheen). A ±1 level triangular
  dither hides 8-bit steps. The sheet averages to `Palette.background`, so it still matches the
  launch screen. Tests hold it there: every channel's mean within 0.5 levels; luma σ between 1.8
  and 2.8 levels by day and 1.2 and 1.9 by night, 99.9 % of pixels within 12 (day) / 10 (night)
  levels; an arm's-length blur (about 4 pt) leaves under 0.5 / 0.3 levels, so the tile never
  shows as a grid; the step across the tile edge within 4.5 σ of the steps inside it (every layer
  wraps, so the edge is one more step; a real seam measures 6–8 σ).
- **Raised 2026-11-27 (owner: "The paper texture is barely visible, fix it.").** The first recipe
  (formation 0.45, tooth 1.0, 121 strands at 1.2–3.2 levels; night 0.25 / 0.5, 100 at 1.2–2.6)
  measured luma σ 1.16 levels by day and 0.77 by night: about 1.6 % and 1.0 % of a full-range
  noise overlay, under the 2.5 % floor below. Most of that was the tooth and the dither, a pixel or
  two across, which at 3x is under what the eye resolves at arm's length; the strands, which carry
  the "paper" read, sat below the tooth. Now σ 2.31 / 1.52 (about 3.1 % / 2.1 %): the tooth 2.2×,
  about five times the strands' total ink, the formation unchanged so the repeat stays hidden.
  Chosen from a strip in the app (start screen and Settings, light and dark, full screen and 1:1):
  the first recipe, then about 1.5×, 2× and 2.6× its σ. 1.5× was still close to barely visible;
  2.6× turned Settings' ground mottled and the strands scratch-like. At 2× the design review
  (Codex) found the material right but a faint lattice of recurring strand clusters when the tile
  was repeated over a screen, clearest at night, so the same strength now comes from 625 faint,
  gently wandering strands instead of 220 stronger, straighter ones (a square number, so the
  grid they start on has no empty band): no single strand is a
  landmark (the strongest arm's-length spot at night drops about 30 %). Secondary text barely
  moves: at glyph scale (the paper averaged over 5 × 5 px) the worst `Palette.inkSecondary` goes
  6.28 → 6.21:1 by day and 9.14 → 9.01:1 by night, the system's secondary label 3.31 → 3.28:1 and
  5.72 → 5.66:1 (3.35 and 5.79 on flat paper). Tile size, memory and drawing are unchanged.
- **Why these numbers:** grain guides put "material, not dirt" at roughly 2.5–12 % noise opacity
  and warn that more reads as dirt ([shadcn grain](https://www.shadcn.io/background/grain),
  [Magic UI noise](https://magicui.design/docs/components/noise-texture)). iOS 7 Notes' visible
  paper is the failure to avoid ([iDownloadBlog](https://www.idownloadblog.com/?p=269870)). The
  same level step is a far larger relative contrast on navy, so night paper is weaker. Low
  frequencies show a tile's repeat first, so the formation stays small; the fibres carry the
  "paper" read.
- **Why a pattern color, not a layer or a shader:** an opaque pattern in `backgroundColor` adds no
  layer, no blending and no offscreen pass (those come from masks, shadows without a path and
  blur: [Apple, render-phase hitches](https://developer.apple.com/videos/play/tech-talks/10857)),
  and nothing runs per frame. A test checks the layer gets a `CGPattern` color with no contents,
  mask, shadow or rasterizing. The tile is made at the display scale, which
  `UIColor(patternImage:)` needs to stay sharp ([Stack Overflow 3217945](https://stackoverflow.com/questions/3217945)).
- **Memory:** width × height × 4, so 256 KB per tile, 512 KB with both appearances. The reader's
  PNG is made per request and not kept; WebKit holds one decoded 256 KB tile while the reader shows.
  Worst case under 800 KB.
- **Why generated, not bundled:** about 2 ms (optimized, on a Mac), off the main thread, once per
  appearance, instead of a ~70 KB PNG per sheet in the app and the reader, and one source for both.
  Until a tile is ready the surface is the flat color the tile averages to, so the swap can't be
  seen.
- **Checked again with the raised recipe (2026-11-28).** Two perf gates showed "main to search
  field focused" 20–100 % slower on a loaded test Mac, so it was measured directly. Generation:
  1.37 → 2.38 ms per tile (optimized, on a Mac); in the app on the Duo simulator (the `paper.tile`
  signpost, 7 launches a round) 1.5–2.1 → 2.4–6.1 ms, on a background thread, starting 200–700 ms
  after `main` and done 100–500 ms before the field is focused; the main thread never waits for it
  (it shows the flat color until then), and making the pattern color takes 0.6–1.1 ms on the main
  thread (`paper.pattern`). End to end, interleaved on one simulator, 15 launches each: field
  focused median 604 ms old, 579 ms new; at low load 398 ms old, 315 ms new; link paint 55 / 56 ms.
  The earlier gaps were load. A baked PNG was tried as the alternative: reading and decoding it
  from the bundle on a cold launch took 16–42 ms (still off the main thread) and would add about
  148 KB to the app (82 KB day, 66 KB night), so the tile stays generated.
- **CSS:** a tiled PNG, not SVG `feTurbulence`, which re-runs the filter on repaint and pinned the
  CPU while scrolling ([Mozilla 422371](https://bugzilla.mozilla.org/show_bug.cgi?id=422371),
  [WebKit 287982](https://bugs.webkit.org/show_bug.cgi?id=287982)). The background scrolls with
  the page (no `fixed` attachment, which repaints every scroll).
- **Accessibility:** Increase Contrast (`accessibilityContrast == .high`, CSS
  `prefers-contrast: more`) and Reduce Transparency drop the texture to the flat color. WebKit has
  no `prefers-reduced-transparency` ([caniuse](https://caniuse.com/wf-prefers-reduced-transparency)),
  so the reader follows Increase Contrast only (polish backlog).
- **Not on:** web content, glass controls, the private-tab surfaces (their dusk violet stays flat)
  or anything that moves on its own. The texture never animates. The sheets got it later ("Sheets
  on paper", below).
- **Perf cost (simulator, machine load 350–850, so noisy):** perf gate before → after: launch
  4056 → 3648 ms, main → field 619 → 596 ms, gallery 1491 → 1484 ms. Gallery scroll of 100 tabs
  with 25 new-tab cards, main-thread work p95: 1.7–3.7 ms flat, 1.9–2.6 ms on paper. Start-screen
  footprint within noise (19.3–21.2 MB both).

## Browse for Me result source

- **Search results page in a hidden tab, no API key.** DuckDuckGo's lite page is the default because it is stable and light; the user's chosen engine is used when its page parses. Free, works for every tester, and needs no server. Trade-off: a page redesign can break parsing, so the parser is tested against saved pages. Brave Search API stays a later opt-in. (Owner's choice, 2026-11-26.)
- **How "when its page parses" works (2026-11-27):** checked live in a hidden view. Bing's page
  parses (a recipe of CSS selectors for its results and ad containers), so Bing users get Bing
  first and DuckDuckGo lite second; a page with no organic result, a challenge ("unusual
  traffic") or a 4 s timeout falls through. Google's does not: a hidden view gets its "turn on
  JavaScript" page with no results. Brave's results link through encrypted `/go/v1#…` redirects.
  So Google, Brave and every other engine (Kagi, Perplexity, ChatGPT, a custom engine) use
  DuckDuckGo lite, and the progress line says "Searching DuckDuckGo…". The lite parser is tested
  against a saved lite page (`IntelligenceTests/Fixtures`).

## On-device AI: Browse for Me and Summarize Page (2026-11-27)

Research: docs/research/browse-for-me.md.

- **Module:** `Intelligence` (engine layer, next to Reader and WebEngine). It holds the pipeline
  (`SummaryRun`), the model behind a small protocol (`SummaryModel`, with Apple's
  `FoundationSummaryModel` and a scripted stand-in for tests) and the hidden readers
  (`HiddenBrowsing`). The rules and values without a model or web view are in BrowserCore
  (`BrowseForMe`, `Summaries.swift`), the screen in FeatureUI (`SummaryView`, SwiftUI: a
  low-frequency screen), the wiring in ShellUI. No new dependency: FoundationModels is Apple's.
- **On the device only.** `SystemLanguageModel` with `.permissiveContentTransformations`
  guardrails (summarizing pages the user asked for is that use). Never Private Cloud Compute.
- **Entries follow the rules.** Browse for Me is a row above the search field while the text
  would search; Summarize Page joins Find and Reader in the page menu on readerable pages and in
  the reader. Without the model (ineligible phone, Apple Intelligence off, model not ready,
  unsupported language) both are left out with no explanation (the first-run intro shows
  Browse for Me once, with Turn On Apple Intelligence where it is off); the answer is read again each time
  the app becomes active (and every 30 s while the model is still getting ready, since
  2026-11-27), so they appear by themselves once the model is ready. Rejected: a
  one-time explanation, which needs a dead button or an unasked-for banner to live on.
- **A sheet, not a tab.** The summary is a paper sheet over the page (Sheet mode), like History.
  It never enters the tab list, history or the session, so nothing about it is saved. A source
  opens in a new tab with the summary kept behind it; Back on the source's first page closes it
  and brings the summary back, as Back returns from a child tab to its opener. The row's menu
  opens a source in the background instead. Rejected: the summary as a tab page (Arc), which
  would need a scheme handler, restoration and history exclusions for a page nobody revisits.
- **Hidden views in a fresh non-persistent store per run**, for regular and private tabs alike:
  the user's cookies and logins are never sent to pages they didn't open, and nothing a hidden
  page sets survives the run. Sources load with JavaScript off (FixedChoices). Each view is
  released as soon as its text is read; at most five exist at once.
- **Citations are numbers per point**, cleaned against the sources read; the sources list with
  the same numbers ends the summary. Arc showed sources but not which claim came from which;
  reviewers' main complaint was not being able to trust the answer without checking.
- **One pass of the model.** Sources are fitted to the context (water-filling, then the model's
  own token count); a long page for Summarize Page is condensed to its opening plus paragraphs
  spread over the rest. Rejected for now: map-reduce over chunks (Apple's TN3193 recipe), which
  delays the first words by one model pass per chunk.

## Sheets on paper (2026-11-26)

- **Chosen:** the owner asked for Settings, History, Favorites, Archive and Downloads "on paper,
  simple, in our own identity". Every FeatureUI sheet (Settings with Search Engine, App Icon and
  About; History; Favorites; Archived Tabs; Downloads) now sits on the textured Paper ground
  (`PaperBackground()`, day cream / night lagoon). Rows stay grouped, on flat paper cards a hair
  lighter than the ground (`Palette.paperCard`: `#FFF9EE` by day since 2026-11-28, was `#FFFBF4`, `#11293D` by night) with ink
  hairlines (`Palette.paperHairline`). Text is ink (`Palette.ink`), supporting text the ink's
  secondary step (`Palette.inkSecondary`: ink at 72 % by day, paper at 76 % by night, well over
  4.5:1), actions and checkmarks Lagoon a step deeper on paper (`Palette.accentOnPaper`: `#2366F0` by day, 4.7:1 on
  the card; `#8DB6FF` by night), destructive the system red. Titles are New York like the intro's
  headlines; body text stays SF. About shows the name in the intro's display line with its coral
  fold.
- **Rejected: plain rows on the ground.** Without cards, History's days and Settings' footers would
  run together, and swipe actions would have no edge to slide from. Grouped cards read as
  sheets of paper on paper, the intro's look, and are one rule for every sheet.
- **Native, restyled:** the screens stay `List`s with their own swipe actions, search, edit mode,
  reorder, menus, Dynamic Type and VoiceOver. Only `.scrollContentBackground(.hidden)`, the ground
  behind, `.listRowBackground`, `.listRowSeparatorTint` and the title change (`paperSheet()`,
  `paperRows()`, `sheetTitle(_:)` in `FeatureUI/Style.swift`). The serif title is a `.principal`
  toolbar item, capped at accessibility1 like the system title; `navigationTitle` stays for the
  back button and VoiceOver. The system's large grouped-list radius stays (an exception to the
  6–10 pt rule, as for the system menus): matching it would mean drawing every card by hand.
- **Ink caveat:** the sheet's ink foreground replaces the system's footer gray and a button's
  tint, so footers, values (`ValueLabel`), Clear History and Use Custom Engine name their color.
- **Pinned header:** the title, Done, Back and a sheet's leading control (History's Clear,
  Downloads' Show in Files) sit in Plain's own header above the list (`sheetTitle`,
  `SheetHeader`), with the system's bar hidden. At a compact height (the Duo's outer screen) the
  system hides a sheet's bar as the list scrolls, and the title and Done went with it;
  `toolbarVisibility(.visible, for: .navigationBar)` was tried and did not keep it (Settings
  still lost its bar). The summary sheet uses the same header (lead's call, 2026-11-27).
- **Search field:** History's, Archive's and Reading List's search is the list's first row
  (`SheetSearchRow`), under the header, and scrolls away with the rows, as in Safari's history.
  Before the pinned header it was `.searchable(placement: .navigationBarDrawer)`; the system's
  floating bottom field showed a ghost of the row behind its glass on paper (follow-ups,
  2026-11-27; lead's call).
- **Duo outer screen:** the header's two sides take equal shares of the width, so the title is
  centered whatever they hold.
- **Accessibility:** Increase Contrast drops the texture (as everywhere), lifts the cards to white
  / `#1A3850`, and strengthens hairlines (38–42 %) and supporting text (88–90 %). Reduce
  Transparency drops the texture. The cards are opaque either way.
- **Performance:** the texture is the ground's pattern color only; a row is one opaque color, no
  layer, texture, shadow or mask. 1,000-row History scroll on the iPhone 17 simulator (Release,
  main-thread CPU per frame while the list tracks or decelerates, 3 runs of 36 fast swipes, the
  simulator draws at 60 Hz): before 1.57 / 1.80 / 1.96 ms, after 1.66 / 1.78 / 1.72 ms; worst
  frame 12.8–22.2 ms before, 12.8–14.5 ms after. The paper adds nothing measurable; the
  simulator can't show 120 Hz headroom, so the device perf gate and Instruments on the Duo are the
  check for that.
- **Read failures** (state rules §6, Sheets): History, Archived Tabs and Favorites show one
  sentence and Try Again in place of the list when a read fails, never the empty state and never
  stale rows. History's Clear dims only when history itself is empty: a search that finds nothing
  reads one visit to know.

## Translate Page: Apple Translation, text nodes in place (2026-11-27)

Research and sources: docs/research/translate.md.

- **Engine: Apple's Translation framework, on the device** (`FixedChoices.translationOnDevice`).
  No server sees the page, it works offline once a language is downloaded, and it costs nothing.
  Sessions are made without a view (`TranslationSession(installedSource:target:preferredStrategy:
  .lowLatency)`, iOS 26), one per language pair, reused per batch. Only a language that is not
  downloaded needs the system's download sheet, which the framework shows only from SwiftUI's
  `translationTask`: a 1-point invisible hosting controller is added to the browser for that one
  question and removed after it (`ShellUI/PageTranslators.swift`). The framework does not run in
  the simulator, so UI tests use a phrase-book stand-in (`-PlainTestTranslator`, Debug only).
- **Layering:** WebEngine owns the page side (`PageTranslation`: the language check, the
  translator script, `Tab.translation`) behind a `PageTranslator` seam; the shell owns the
  framework. The engine never imports Translation or SwiftUI.
- **Language:** a document-end script in its own content world sends `<html lang>` and up to 2,000
  characters of text; `NLLanguageRecognizer` decides off the main thread (confidence ≥ 0.6),
  falling back to `lang`. `PageLanguage.isRead` compares with `Locale.preferredLanguages` by
  language, and by script for Chinese. The item shows only when the device can translate the pair
  (`LanguageAvailability`), answered once per language per launch.
- **In place, text nodes only.** The translator writes each translation to the same text node's
  `nodeValue`: never new nodes, never HTML. Layout, links, event handlers and frameworks that hold
  those nodes (React, Vue) keep working (Google Translate's node replacement is what breaks React
  pages). Skipped: code, pre, form fields, `translate="no"`, `.notranslate`, contenteditable.
  Show Original writes every original back where the page has not changed it since; a test checks
  `innerHTML` is byte-identical afterwards.
- **Visible first, lazily.** An `IntersectionObserver` (1.5 screens ahead) feeds batches of at most
  1,500 characters or 40 pieces, two in flight; far text is translated only as it scrolls near. A
  throttled `MutationObserver` (250 ms) translates what the page adds or changes, and tells its
  own writes apart. Measured (iPhone 17 simulator, fake translator): a 3,000-paragraph page sends
  1,943 characters in 3 requests before anything is scrolled, first text in about 60 ms, and the
  translator's start (collect and watch) takes 6 ms in the page.
- **Trade-off: per-node context.** A sentence split by a link is translated in pieces. Apple's
  `translate(_: AttributedString)` (iOS 26.4) could carry the runs; that is in the polish backlog.
- **UI:** one page-menu item, "Translate Page" subtitled with the pair ("French to English"),
  which becomes "Show Original". The tab keeps translating its next pages in the same language
  until Show Original (`FixedChoices.translationFollowsTab`), as Chrome and Safari do. No banner:
  the one hint is a toast the first time ever a foreign page shows ("This page is in French",
  Translate), `FixedChoices.translateHintShownOnce`. A failed translation puts the page back and
  says so in a toast. Main frame only (frames: polish backlog).

## Print and Save as PDF: the print formatter, paginated (2026-11-27)

Research and sources: docs/research/print-pdf.md.

- **Print** is the system print sheet with the web view's `viewPrintFormatter()`: paper, copies,
  range and printers are the system's, and the page's `@media print` styles apply. Chrome and
  Firefox on iOS do the same.
- **Save as PDF is paginated**, from the same formatter through `UIPrintPageRenderer`, on Letter
  in the regions that use it and A4 elsewhere (`FixedChoices.letterPaperRegions`), with half-inch
  margins. Not `createPDF`: it draws the screen styles as one tall page (cut at 200 inches), which
  reads badly in every PDF viewer. The file (named for the page title) goes to the share sheet
  from a temporary folder that is removed when the sheet closes.
- **Lazy pictures** are told to load first (`loading=eager`, waiting at most 800 ms): WebKit prints
  a lazy picture that never scrolled into view as a blank box.
- **The reader prints the article**, not the page under it. Not on Start, while loading, or on an
  error or crashed page (state rules §4). A PDF tab prints, and keeps "Save PDF to Files" for the
  original file instead of Save as PDF.
- **In the share sheet** (since the follow-ups of 2026-11-27): Print and Save as PDF are Plain's
  own share sheet actions (`PageActivity`), where Safari and Chrome keep them, so the page menu
  fits the Duo's outer screen. They were first in Find on Page's row of the page menu ("Find",
  "Print…", "Save PDF"); with Show Reader and Translate Page on a foreign article the menu ran past
  the outer screen. A row of icons without captions was rejected in design review (Find and Save
  PDF were not told apart).
- **The same document:** an export marks the document with a token in the engine's world and checks
  it, the tab and the web view before the sheet shows, so a reload or a tab switch meanwhile drops
  the export instead of showing the wrong page.
- **Perf cost:** the formatter lays the document out in the page's process and the first drawn page
  waits for it on the main thread. Pages are drawn one per run-loop turn after that, and a document
  over 20 pages shows "Saving as PDF…" first (`FixedChoices.exportProgressPages`). Measured
  (iPhone 17 simulator): a 3,000-paragraph page (121 A4 pages) holds the main thread for 14 ms
  (layout) plus 423 ms (first page), 558 ms in all; a two-page article is imperceptible. Only ever
  from a menu tap. A long-document spinner is in the polish backlog.

## Cookie banners: DuckDuckGo autoconsent, reject first (2026-11-27)

Research and sources: docs/research/cookie-banners.md.

- **Chosen:** DuckDuckGo's autoconsent 18.20.0 (MPL-2.0, bumped 2026-12-08), unmodified, bundled by
  `tools/autoconsent` (npm + esbuild, pinned) into `ContentBlocking/Resources/CookieBanners`: a
  131 KB script (engine and Plain's 40-line bridge) and 845 KB of rules. It finds the consent
  manager (OneTrust, Cookiebot, Didomi, Sourcepoint, TrustArc, Usercentrics and about 1,600
  rules for the long tail), clicks through to "reject all" including second-layer settings
  screens, and checks the result. Default on (`FixedChoices.cookieBannersHandled`); "Turn Off
  Cookie Banner Blocking" in Site Settings, remembered per site (`cookieBannersOff` table, the
  private session in memory).
- **License:** MPL-2.0 §1.12 lists the GNU AGPL 3.0 as a Secondary License and §3.3 allows the
  combination ("Larger Work"); no autoconsent file carries the "Incompatible With Secondary
  Licenses" notice. Obligations: the files stay MPL-2.0, unmodified, with the license
  (`MPL-2.0.txt`) and where the source of the exact version is (`NOTICE.txt`).
- **Not chosen:** a hand-written reject script for a dozen consent managers (first-layer buttons
  only; breaks on settings flows, US variants, iframes and shadow DOM; Firefox's list died of
  this maintenance), "I don't care about cookies" (GPL-3.0, but it accepts on some sites, the
  opposite of reject-first), Consent-O-Matic (MIT; autoconsent dropped its rules in v16), Firefox
  cookie banner reduction (removed in Firefox 155, rules archived), and hiding alone (Brave's
  approach, which Plain already has from the EasyList Cookie List: a hidden banner never says no,
  and scroll locks stay).
- **Wiring (DuckDuckGo iOS's pattern, an idea, no code taken):** one reply handler in Plain's own
  content world. Main frames get the engine only when the page shows a sign of a consent manager
  (see "Cookie banners: the engine only where a banner is", below); its `init` is answered with the
  generic rules plus only the site rules whose address pattern matches (matched off the main
  thread, 0.4 ms per page on a Mac). Subframes get a one-line script that reports the frame's
  address; only a frame a rule targets (Sourcepoint's dialog, about 20 hosts) gets the engine, so
  ad and video frames cost nothing. Eval steps (a consent manager's own API, for example
  `OneTrust.RejectAll()`) run in the asking frame's page world, wrapped to return only a Boolean.
  Heuristic detection is off: a wrong click is worse than a visible banner. A site whose banner
  comes back after every answer (3 in 60 s) is left alone for the launch.
- **With the cookie list:** the EasyList Cookie List stays in the blocking lists and hides banners
  autoconsent has no rule for. A banner it hides is invisible to autoconsent and stays unanswered
  (for consent that means "no"). Turning cookie banner blocking off for a site stops the
  answering; the hiding follows "Turn Off Blocking on This Site". Moving the cookie list into its
  own switchable list needs a regeneration of the blocking lists (polish backlog).
- **Perf cost (before the probe below):** a long article without a banner loads in 65–104 ms
  with the engine against 38–48 ms without, on the iPhone 17 simulator (parsing the 129 KB script
  at document start); a
  OneTrust banner is rejected about 0.8 s after the page starts (0.5 s of it is the engine's own
  wait for the banner's script). The rules are read off the main thread once after launch.

## Duo inner screen: Safari's top bar (2026-11-27)

Owner, after using the Duo: the tab bar took too much space and looked broken, the page should get
the screen, and the portrait bottom menu (the pill over a full-width button bar) looked horrible.
Safari on iPhone Duo is the model (`docs/research/safari-duo.md`).

- **Chosen: a top bar wherever Tab Layout applies** (both size classes regular, page ≥ 640 pt: the
  inner screen in both orientations, iPad-size windows). One row under the status bar: Back and
  Forward in a capsule at the leading end, the address pill in the middle (at most 560 pt), Tabs,
  Share and More in a capsule at the trailing end. Safari puts its bar at the top of the inner
  screen in both orientations with a full-width viewport (WebKit's Safari 27.1 table: 951 and 669
  CSS px), and thumbs holding the open Duo sit at its sides, near the row's ends. The outer screen
  and phones keep the bottom pill.
- **The system's vertical bar is off there** (`preferredVerticalBarBehavior = .disabled`, tied to
  the size classes only, as the header asks). It cost 84 pt of width beside every page and held the
  buttons on the far right only. Supersedes M3's "keep the vertical bar in inner landscape".
- **Floating, like the bottom pill.** The bar and strip float over the page (no band, the owner's
  rule for the pill) and move by transform and alpha only. The page's `contentInset.top` is the
  expanded bar's height (fixed while the bar collapses, so the page never jumps) and its obscured
  inset follows the resting state, as on the bottom. `obscuredContentInsets` alone does not move
  the scroll range (measured), so without the content inset the first lines sat under the bar.
- **While reading** the pill shrinks to 70% under the status bar showing the address; the buttons
  rise and fade, the strip slides up and fades. Tap the address to bring it back, as before.
- **Tab Layout Above is the default** (was Left). Safari shows tabs under the address bar on the
  inner screen; it looks the same in landscape and portrait (a sidebar never fit beside a portrait
  page, so Left showed a strip there anyway); it costs height only while two or more tabs are open
  and hides while reading. A stored Left or Right is kept.
- **The strip:** 34 pt, one glass surface, tabs share its width (140 to 280 pt each, then it
  scrolls), the focused tab a lifted paper card with its close button. It shows from the second tab
  (one tab has nothing to switch to) and comes in with the focused tab in view.
- **The rail is 52 pt** (was 64), close to Safari's vertical-tab strip, with 32 pt tiles.
- **Split:** one bar spans both panes and acts on the focused one (its ring shows which); a 475 pt
  pane is too narrow for a bar of its own. Partly folded, the bar keeps to the focused pane's side
  of the fold.
- **Editing:** the pill still rises above the keyboard with the search sheet, as on every screen,
  so suggestions stay nearest the thumb and the search sheet stays one design. Safari on iPad edits
  in place at the top; revisit if the owner prefers that.
- **No swipe up from a top bar** (it would pull away from the page); Tabs, the strip and the
  sidebar are at hand. A sideways swipe on the pill still switches tabs.
- **Back and Forward show only what applies.** Their capsule holds the buttons that show (Forward
  hides until there is somewhere forward, as on a phone) and grows away from Back, so Back never
  moves; on Start, with neither, it leaves no empty glass. Tabs, Share and More keep their slots.
  The design review called two dead arrows wasted width (round 1).
- **Narrow tabs drop the site's name** from the end of a title ("Web browser - Wikipedia" reads
  "Web browser" in the strip and the sidebar; `TabGalleryItem.compactTitle`): the tile already
  shows the site, and the words that tell tabs apart come first. The strip's edges fade where tabs
  continue. In a split the focus cue (once a ring, now the other pane's dim: "Split focus", 2026-11-29) is the panes' own; the bar belongs to both.
- **Page area** (inner landscape 951x669, status bar 24 pt; % of the screen the page shows):

  | State | Before (M3) | After at rest | After while reading | Safari 27.1 |
  |---|---|---|---|---|
  | Landscape, one tab | 75.9% (84 pt bar column, 64 pt rail, bottom pill) | 88.9% | 91.2% | 87.4% / 92.7% |
  | Landscape, Above, 3 tabs | 75.4% (strip 48 pt, bar column, bottom pill) | 83.3% | 91.2% | |
  | Landscape, Left rail, 3 tabs | 75.9% | 84.1% | 86.2% | |
  | Portrait, Above, 3 tabs | 79.6% (strip 48 pt, pill over a 48 pt bar) | 88.2% | 93.8% | 91.2% / 94.8% (one tab) |
  | Portrait, one tab | 79.6% (the strip showed with one tab) | 92.2% | 93.8% | 91.2% / 94.8% |

- **Perf:** no new work per frame: the collapse sets three transforms and two alphas instead of two
  and one. The layout model adds one Boolean and a tab count kept on tab changes, not read per
  layout pass. The strip's item width is computed on layout and tab-count changes only.
- **Not verified on the device yet:** the Mac was locked, so Device Hub's fold could not be driven.
  Captures come from the simulator's resizable window at 951x669 and 669x951 (`docs/development.md`),
  which has no fold and no vertical bar of its own. Checks for the device are in the polish backlog.

## Scroll chrome: expanded, pill, hidden (2026-11-27)

- **Chosen:** three resting states. Scrolling down takes the bar to the pill 1:1 as before; reading
  on (120 pt past the pill, or a flick projected that far) sinks the pill past the bottom edge as its text fades
  (`Motion.toolbarHide`, `.smooth(0.35)`); a clear move up (24 pt, or 8 pt at 0.3 pt/ms), a tap
  on the bottom edge, a status bar tap, the page's end, the top or a new page brings the whole bar
  back (`.smooth(0.25)`). Research and sources: docs/research/scroll-chrome.md; rules:
  docs/state-rules.md, "Chrome while reading".
- **Why nothing remains:** a thin host label without glass is illegible over an arbitrary page, and
  with glass it is the pill again. The pill shows the host on the way down; the home-indicator
  strip is the way back by touch (taps reach the app there; swipes stay the system's).
- **Inset:** `PageInsetState` holds a `ChromeRest`; hidden obscures only the home-indicator strip
  (34 pt on iPhone 17, 16 pt minimum), so fixed footers rest just above the indicator. Still one
  change per rest, never per frame. The viewport range is now hidden to expanded.
- **Scroll range follows too:** measured on the iPhone 17 simulator, `obscuredContentInsets` moves
  fixed footers and the viewport but leaves the scroll view's `adjustedContentInset.bottom` at the
  safe area (34 pt), so a page's last lines stayed under the expanded bar at its end (true before
  this change too, behind the pill). The shell now sets `scrollView.contentInset.bottom` to the
  rest's inset less the safe area, in the same once-per-rest step (`followObscuredBottom`): a range
  change, not a relayout. When the bar comes back while the page rests at its very end, the page
  rises with it (`setContentOffset(animated:)`), never under the finger.
- **One driver, two springs:** `SpringDriver.animate(to:velocity:spring:)` takes a per-motion spring,
  so a reveal can retarget a hide mid-flight with its velocity. A drag grabs only motions between
  expanded and the pill; a hide or reveal finishes, and the drag can still turn it around.
- **Never hidden** while loading, on error pages, editing, finding, under VoiceOver or Switch
  Control (`ControlRules.chromeMayHide`), or on a page shorter than two screens.
- **Inner screen top bar:** the lead's top bar lane reads the same collapse progress. Past the
  pill (1 to 2) the tucked address rises off the top edge (`TopChromeGeometry.pillTransform`) and
  the top inset goes to `hiddenInset` (0); the viewport range is hidden to expanded there too. The
  top bar is clear of the home-indicator zone, so it hides fully like the bottom pill.
  **Superseded** by "Duo inner screen: a glass band with the host while reading": under a top bar
  the chrome never hides; the slim glass band with the host stays.
- **Performance** (iPhone 17 simulator, Release, 25 scripted swipes on the long test page; the
  simulator has no hitch data, so two proxies). The shell's work per scroll callback
  (`toolbar.scrollStep` signpost, ~3,500 callbacks): before mean 6.7–8.0 µs, p95 5.8–9.1 µs, max
  0.4–4.7 ms; after mean 7.1–7.9 µs, p95 11.4–11.9 µs, max 0.5–0.7 ms. Main-thread CPU per scroll
  frame (Time Profiler, 1/60 s buckets that hold a scroll callback; XCUITest's own queries are in
  it): before mean 5.5 ms, 554 frames over 16.7 ms; after mean 4.2 ms, 368 over 16.7 ms. No layout
  during motion: the edge strip toggles `isUserInteractionEnabled`, the pill moves by transform and
  alpha, and insets change once per rest. The device perf gate (`testPageScrollHitches`) is the
  check for 120 Hz.

## The page inset moves at the start of a reveal (2026-11-27)

- **Owner feedback:** coming back from the pill or hidden, the bar arrived first and then a fixed
  page footer jumped up into place, because the page's bottom inset switched when the snap ended.
- **Chosen:** a reveal (any snap toward more chrome than the inset shows) switches
  `obscuredContentInsets` and the scroll view's bottom inset as it starts
  (`PageInsetState.barHeading(to:)`); a hide still switches when the bar rests, so a footer is
  never under a bar still on screen. The top bar on the Duo's inner screen reads the same state.
  The bounce rule stays: while the page is pulled past an edge the change waits. A page resting
  at its end rises with the bar instead of after it.
- **Measured** (Duo outer screen simulator, `/footer` test page, 60 Hz): the inset change costs
  0.1–0.2 ms on the main thread; the 26 reveal frames show no interval over 17.5 ms, the same as
  before the change (16.7–17.7 ms). In the recorded frame strip WebKit moves the footer in the
  same frame the bar starts to rise (before: about 0.5 s later, after the pill had covered it),
  so no first-frame deferral was needed. The footer moves in one step (WebKit has no animated
  inset change); the bar then slides in under it.

## Page menu fits the Duo's outer screen (2026-11-27)

- **Problem:** on a readerable page in another language the page menu ran past the Duo's outer
  screen (466x678): the History, Favorites and Settings row was cut off. The menu opens from the
  vertical bar's More with about 473 pt of height.
- **Chosen:** Print and Save as PDF moved to the share sheet (decision above). That alone was not
  enough (measured: the last row still cut on the simulator), so the rows that apply together
  became captioned rows of up to three, like Reload, Share and Copy Link: Find on Page, Show
  Reader and Translate Page ("Find", "Reader", "Translate" / "Original") and the tabs items (New
  Private Tab, Reopen Closed Tab, Archived Tabs: "Private Tab", "Reopen Tab", "Archive"), each only
  when two or more apply. VoiceOver reads the full names and Translate Page's language pair. A
  single item keeps its full name and subtitle.
- **Trade-off:** in the row, Translate Page loses its visible "French to English" subtitle; the
  first-time toast names the language, and VoiceOver reads the pair.
- **Verified:** `PageFeatureTests.testPageMenuFitsTheScreen` opens the menu on a French article with
  a closed tab to reopen and checks that the first and last rows lie inside the menu without
  scrolling, on the Duo outer screen and the iPhone 17.
- **Not covered:** with a download this session as well, Downloads adds a row and the last row
  needs a short scroll on the outer screen (polish backlog).

## Cookie banners: the engine only where a banner is (2026-11-27)

- **Problem:** every main frame parsed the 129 KB autoconsent engine at document start, and its
  detection ran on every page: +20 ms per load on a long article loaded back to back, and the
  page's own first script 3–4 ms later in a fresh web view, on pages that never had a banner.
- **Chosen:** a probe of about 3 KB goes into main frames at document start instead. It posts the
  page's address once; a site turned off stops it, and a site with a rule of its own (about 900
  address patterns, matched off the main thread) gets the engine at once, so its banner is still
  hidden before it shows. Otherwise it watches for a consent manager: a resource from one of 33
  consent manager hosts (OneTrust, Cookiebot, Didomi, Usercentrics, TrustArc, Quantcast,
  Sourcepoint, consentmanager, Funding Choices and others; a `PerformanceObserver` on resource
  entries, buffered, so scripts and frames loaded before it count), or one of 40 banner
  containers (ids and classes only) at DOMContentLoaded, at load, and 1.7 s and 5 s after load
  (`FixedChoices.cookieBannerWatchMilliseconds`). The first sign puts the engine into that frame
  (`evaluateJavaScript` in Plain's world) and the probe stops. Subframes are unchanged.
- **Fallback:** the EasyList Cookie List stays on and hides the long tail the probe doesn't know
  (autoconsent's 700 generic rules are mostly one site's own banner). A known consent manager's
  banner is hidden by the probe itself from document start (below), so it doesn't show before
  the engine arrives.
- **Early hiding (2026-11-27):** the probe adopts one constructed sheet at document start that
  hides the containers of the 30 consent managers the engine has rules for, in the engine's own
  prehide style (transparent, behind the page, no touches, so the engine still finds and clicks
  the banner). It goes when the engine has answered (`optOutResult`, `autoconsentDone`,
  `autoconsentError`, or nothing detected), `FixedChoices.cookieBannerPrehideTimeout` after the
  engine started, at once on a site turned off, and at the end of the watch if no sign came.
  Generic names (`.cookie-banner`) are never hidden ahead: the engine may have no rule for them.
  Measured (`CookieBannerPageTests`, iPhone 17 simulator): a OneTrust banner found by the probe
  showed in 33 of 33 frames before it was rejected; now in 0 of 33-34. A long article without a
  banner, back to back (5 runs): 38.1-46.7 ms with handling against 37.2-45.7 ms without, plus one
  run at 71 against 50 during a load spike (before, 3 runs: 37.5-43.2 against 36.7-51.2); the
  page's first script still runs at 2 ms in a fresh web view (1 ms without).
- **Measured** (`CookieBannerPageTests.costPerPage`, iPhone Duo simulator, 3 runs each): long
  article back to back (median of 5 loads), without cookie banner handling 29.0–29.7 ms, with the
  engine 48.9–50.4 ms; with the probe 30.7–31.5 ms against 29.8–30.3 ms without. In a fresh web
  view the page's first script ran at 4–5 ms with the engine, 1 ms without, and 1 ms with the
  probe. A OneTrust banner is still rejected: 1.24–1.31 s after the load started before, 1.26–1.32
  s after (the page found at DOMContentLoaded; the engine's own wait for the banner dominates). A
  banner a script adds after load, and a site rule's page, are covered by tests.

## Launch: the last tab first (2026-11-27)

Owner: "When I open Plain and I have tabs open, open to the last one, not a new-tab thing — or
maybe do that, but with the last tab in the back … It seems weird how it works right now, like
empty." Research in docs/research/launch.md; rules in docs/state-rules.md, "Launch and return".

- **The rule:** with a last tab, open to it, exactly as it was, bar resting, no keyboard (Safari;
  Chrome and Firefox under 4 hours). After 4 hours away (`FixedChoices.freshSearchAfter`, Chrome's
  and Firefox's tested line), a fresh search over it, keyboard up, the tab behind a paper veil,
  swipe down or tap outside to get back (Arc Search's sheet over the tab). No tabs: search first,
  as before. The same rule on a return from the background (the app still running). No setting:
  one time line covers "where was I" and "new errand".
- **Never empty:** the first frame paints the last tab's picture at full size, not paper. The
  database and the web view come back only after that frame, so the screen cannot wait for them:
  when the app resigns active, the shell takes a 2x full-width snapshot of the page
  (`WebViewPool.snapshot(of:width:)`, the bar swipe's preview size; the card thumbnail is the
  fallback) and writes it off the main thread beside the thumbnails
  (`Thumbnails/Launch/<window>-<save>.jpg`, a new name per save), then publishes a small
  `LaunchHint` naming it (tab id, address, Back/Forward, tab count, security, time) in user
  defaults, per window and per store, only once the write succeeded: a hint never names another
  page's picture. Every save and clear bumps a generation, so a snapshot that comes back late
  never undoes a newer save or a clear; the write runs inside `BackgroundWork` (ends exactly once,
  also when the system's time runs out). A window that left with no page stores an empty marker,
  so it opens to search rather than to another window's page; a scene the system made new (the
  app swiped away in the switcher) has no window id: as the app's only scene it takes the hint any
  window left last and restores that same window, so picture and page agree; a further new scene
  starts with search. Launch still checks the hint against the tab the session selects.
  A test store has its own keys, cleared by `-PlainResetStore`; the in-memory store keeps none.
  No picture at all (the page did not answer and no card thumbnail exists): no hint, search first.
- **Off the main thread:** the scene reads the hint (user defaults are already in memory) and
  starts decoding the picture on a background task before it builds the browser
  (`LaunchPicture`, `preparingForDisplay()` at the picture's own size). The first frame takes it
  if ready, else waits at most `FixedChoices.launchPictureWait` (40 ms) for the decode already
  running, else fades it in when it lands. The wait is a deliberate bounded exception to "main is
  for UI only": three frames of waiting under the launch screen beat a frame of bare paper; the
  decode finished before the first frame in every simulator run (`launch.pictureWait` never fired;
  see docs/perf-log.md).
- **No flash:** the picture sits over the page container, takes no touches, and stays above the
  restored web view until its page has loaded and had 100 ms to paint and restore its scroll, at
  most 3 s from the moment the picture went up (`launchPictureMaxHold`, enforced by its own timer
  even while the saved session is still being read), then crossfades out
  (`Motion.quick`). A drag on the page, a switch to another tab, a new address, Back, Forward or
  Reload uncovers it at once. Until the saved session is read, the bar follows the hint
  (`placeholderState`), so its buttons and address are already the restored page's and nothing
  moves. An HTTPS page that has not committed yet has no security verdict (`.none`) rather than
  "Not Secure": the restored page's address arrives before its load, which flashed "Not Secure —"
  in the resting bar for a few frames.
- **Fresh search opens a new tab:** a search from the fresh search over a page goes to a new tab
  (Chrome's New Tab Page), private if the page was, so the page the user came back to stays as it
  was in the tab list. A
  search from the pill on a page still loads in that tab.
- **The frost is a paper veil:** 70% paper over the page, no blur (`FrostView`). The system
  materials blurred the page past recognition (design review); the veil keeps its headings and
  layout readable as "the tab is still there" while the empty field and keyboard lead.
- **Swipe down closes the search field** everywhere, not only over a last tab: the sheet behaves
  like a sheet (Arc Search), and a tap outside still works.
- **Not kept:** private pages (never on disk), a split (two panes restore differently from one
  picture) and the reader (it does not restore). Those launch into search with the restored tab,
  if any, behind the frost.
- **Debug clock:** `-PlainAwayOffset <seconds>` runs the rules' clock ahead (Debug builds), so UI
  tests reach "4 hours away" without waiting.

## Duo inner screen: the bar in the status row (2026-11-27)

Owner, on the device (inner screen, landscape): "There's a huge bar on the top when I open the
Duo." And: "I want the URL bar at the level next to those things [the clock and battery]. I don't
want the wasted space on top." The device screenshot (951x669 pt): the top safe area is 81 pt, but
the status items sit only in the top-trailing corner (x 828–928, y 24–69). The bar sat under that
81 pt band on an opaque paper band, and the page started at 132 pt (20% of the screen). The
simulator's 24 pt status bar had hidden this.

- **Chosen: the row sits in the status zone, on the status items' row.** Back/Forward, the
  address and Tabs/Share/More are centered on the corner's vertical middle, and the row's trailing
  end stops 12 pt before the corner. Nothing above the row is Plain's: the page runs to the top
  edge under the zone and the floating glass (no band, the owner's rule for the bottom pill).
  **Updated** by "Duo inner screen: the strip runs under the status items, the buttons sit beside
  them" below: the status items' own region, an 8 pt gap, a 57 pt reach, and a strip that always
  spans the lane.
- **How the corner is found (no device geometry), in order:**
  1. `UIView.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))`, the iOS 26 guide for
     "bar-like content at the top of a scene" beside a corner element (iPadOS's window controls).
     Where system UI keeps to a corner, that guide's top is shorter than the safe area's and its
     leading or trailing inset is larger; the corner is the rect from that inset to the edge, from
     the guide's top down to the safe area's top (`StatusCorner.rect(width:safeTop:...)`).
  2. Else the camera the status items wrap: an occlusion region
     (`reservedRegions(kind: .occlusion, options: .includeInactive)`) inside the top safe area and
     in the outer quarter of the width. The simulator reports the Duo's inner camera as a 37 pt
     circle at x 884.7–921.7, y 29.3–66.3 (landscape; 602.7 in the 669 pt portrait window), the
     center of the device's battery ring (903.5, 47.6 in the owner's screenshot), and the device's
     81 pt safe area clears it. The corner is centered on the camera's row (at least a row high)
     and reaches `FixedChoices.statusItemsReach` (64 pt) past it toward the middle, for the clock.
     In the simulator's portrait window (safe top 82) the horizontal guide equals the safe area,
     so this second source is what places the row there; the device may report either.
  3. Neither: a full-width status bar (phones, the simulator's landscape window with its 20 pt
     safe area): no corner.
- **Layout math (`TopChromeGeometry`, root view coordinates, panes start at the top edge):**
  - In the zone: row center = corner.midY; rowTop = max(center − 22, corner.minY); the row ends
    12 pt before the corner. Strip top = row bottom + 4. At rest the page's top inset = the row's
    bottom + 4 (+ strip 34 + 4), and never above the corner's bottom. Pill and hidden: 0 (see "No
    band at the top" below; was the row's or the corner's bottom, 69 pt).
  - Device numbers, status items as measured (828–928 x 24–69, safe top 81): row 24.5–68.5, page
    top at rest 72.5 pt (was 132), 110.5 pt with the strip (was 170), 0 while reading (was 81,
    then 69). Safari: 84 pt at rest.
  - From the camera (source 2): row 25.8–69.8 around the camera's 47.8, the row's end at 808.7
    (the clock starts at 828), page at 73.8 pt.
  - From a guide corner spanning the zone (0–81): row 18.5–62.5, page at 81 pt (the corner's
    bottom), 104.5 pt with the strip, which then keeps clear of the corner like the row.
  - No corner (fallback): the row sits 2 pt under the safe area's top, as before, but floats over
    the page, which runs under the status bar: page top = safe top + 50 (+ 38 strip).
- **The scroll view leaves the safe area out under a top bar**
  (`contentInsetAdjustmentBehavior = .never`, `setPageTopStart`): with the pages at the top edge,
  UIKit would add the 81 pt safe area to the page's own top inset and push the page under the
  whole zone. The bottom keeps the home indicator's inset by hand (`pageBottomInset`), for the
  scroll range and for WebKit's obscured and viewport insets, so fixed footers rest above it.
- **The address takes the room between the capsules first, then centers** (fill priority over
  centering): beside the corner the row is lopsided, and a centered pill shrank to a stub in the
  669 pt portrait window. Where nothing is in the way it is still capped at 560 pt and centered.
- **Reading state:** in the zone the address shrinks in place (70%) on the row, the buttons and
  strip rise and fade; hidden lifts it off the top edge. Under a short status bar the pill tucks
  under it as before.
- **No band at the top in any state (2026-11-27, follow-up).** **Superseded** by "Duo inner
  screen: a glass band with the host while reading": the owner asked for Safari's glass band
  and slim host bar; what he rejected here was a band of a header's color with nothing in it.
  Owner, on the device with this build: "when
  I scroll, the text field and buttons hide properly but the bar stays … I don't like that bar
  that stays there. Do we even need it at all? When the text field and buttons are showing I
  think it might look fine without that bar, so let's get rid of it all." The band while reading
  was the page's own top inset: Pill and
  Hidden kept `obscuredContentInsets.top` at the status row's bottom (69 pt), and WebKit, which
  "adjusts how fixed and sticky elements are rendered near edges with non-zero obscured insets"
  (WKWebView.h), placed a fixed header at 69 pt and filled the 69 pt above it with the header's
  color; on pages without one, the iOS 26 top scroll edge effect blurred and dimmed the same
  strip. Nothing of Plain's served the reader there: the controls had gone.
  - **Chosen: while reading, the page's obscured top inset is 0 in the status zone**
    (`TopChromeGeometry` `collapsedInset`, `hiddenInset`). The page and its fixed header run to
    the top edge under the status items, as Safari's full-screen reading does; the shrunken
    address floats alone over it. The status items' own legibility is the system's. Under a
    full-width status bar (no corner) the reading inset stays the status bar's height. A split's
    other pane follows the same rest (it kept the expanded inset, and so the band; Codex code
    review): the one bar spans both panes, so a focus switch still relayouts neither.
  - **At rest the inset stays at the controls' bottom** (72.5 pt, never above the corner's
    bottom), so the page's first line starts under the row. Nothing of Plain's is behind the
    controls, but on a site with a fixed or sticky header WebKit paints that header's color into
    the inset above it, which can read as a band behind the glass (Codex design review, round 1).
    Tried: an obscured inset of 0 at rest too, with the scroll range alone keeping the first
    line clear. WebKit then loads each page scrolled to its obscured top, the first line and the
    header under the row (capture, round 2), so it was reverted. Removing that fill would need a
    scroll correction after every load and history restore (a visible jump) or WebKit SPI; left
    for the owner to judge on the device. Safari paints the same fill. **Superseded** by "The
    page's top inset never follows the bar" below: the owner judged it ("that bar needs to be
    removed"), and the correction is done in the same pass as WebKit's move, so nothing shows.
  - **No scroll edge effect on the page or the reader, top or bottom**
    (`UIScrollView.hideChromeEdgeEffects`), on every attached page, the split's other pane and the
    reader. The bottom one was already off (the page runs under the pill); the chrome's
    `UIScrollEdgeElementContainerInteraction`s (pill, buttons, strip) fed only these hidden
    effects and are gone. The glass's own dense tint keeps the controls readable.
  - **Rail:** the sidebar's column (paper, separator, shadow) runs from the top edge. Where the
    status zone beside it is empty (Left, with the status items in the trailing corner), its first
    row (New Tab) sits on the top bar's row, so no empty paper stands above it; beside the status
    corner (Right) its rows start under the safe area. Before, its separator and shadow stopped at
    81 pt and the root view's paper showed above it.
  - Phones and the outer screen are unchanged: their pages start under the status bar, where no
    top edge effect showed, and their bottom inset rules are `ChromeGeometry`'s.
- **Portrait:** the same code; the guides and regions say where the status items are.
- **Split:** one row spans both panes, as before, and keeps clear of the corner. Partly folded, the
  row keeps to the focused pane's side of the fold and to the corner.
- **Rail (Left, Right):** its tabs start under the safe area's top; the column itself runs from
  the top edge ("No band at the top" above), so it reads as one from there.
- **The strip** spans the lane under the row where it starts below the corner (72.5 > 69 on the
  device); where it would start beside it, it stops where the row does (`stripClearance`). Under
  the corner it rises on its way out only to the corner's bottom while it fades, so it never
  passes over the clock (Codex review, round 2).
- **Diagnostics:** the safe area, both corner-adaptive guides, the margins guide and the
  occlusion regions are logged when the bounds or guides change (`duo` category, debug level), so
  the device's numbers can be read back. `-PlainStatusCorner x,y,w,h` (Debug) forces a corner on
  the simulator for captures.
- **Not verified on the device:** the simulator draws no status bar in its resizable window and
  reports the safe area differently. Captures use the window's real camera region (portrait) and
  the forced device corner (landscape).

## System integration: intents, Spotlight, widgets, controls, Handoff (v0.2, 2026-11-27)

- **One command type.** App Intents, widget links, Spotlight results and Handoff all become a
  `PlainCommand`, and the browser does each the way a tap would (`BrowserViewController.perform`).
  One path to test, and no intent reaches into the shell.
- **Intents in the app target, not a package.** App Intents extracts metadata from the target
  that declares the types; packages need an `AppIntentsPackage` on both sides. The one intent the
  controls need (`OpenPlainIntent`) is compiled into both targets, as WidgetKit requires, and
  pinned to the app (`allowedExecutionTargets = [.main]`). Intents reach the scene through
  `CommandInbox`, a per-process singleton, because the system creates intents with no reference
  to pass in.
- **Search uses the Settings engine.** No engine parameter: one choice, made once
  (`FixedChoices.intentsUseSettingsEngine`). It adopts `.system.searchInApp` (iOS 27), the one
  schema that fits without new entities. The `.browser` schema domain is Shortcuts-only and wants
  tab and window entities; snippets add nothing when every action ends in the app.
- **Spotlight: favorites only.** History stays out (`FixedChoices.spotlightIndexesHistory`):
  nobody expects everything they read in system search, Safari keeps it out, and it would need
  chasing on every clear. Private tabs reach nothing. Classic `CSSearchableItem`s behind a
  `SpotlightIndexing` seam, not `IndexedEntity`: same result for a short list, testable on macOS.
  Clear History and Data empties Plain's index and puts the favorites back (the clear keeps them).
- **Favorites leave through one observer.** `SystemSync` follows the table with GRDB's
  `ValueObservation`, so the page menu, the editor and any later writer need no call. The App
  Group file is the only thing the widget extension and the entity query read; the extension
  never links GRDB.
- **Widgets.** One Search widget in five families instead of several widgets: small (dawn window
  over the field), medium (field plus four favorites as monogram discs, as above the keyboard),
  and the Lock Screen. Paper and the dawn sky from Brand/identity.md; outlines in the tint for
  tinted and clear Home Screens. Every tap is a `plainbrowser:` link; the timeline never
  refreshes itself.
- **Controls** use `OpenIntent` (custom URL schemes do not open apps from controls).
- **Handoff:** the page on screen only, never a private tab (`FixedChoices.handoffInPrivateTabs`),
  never eligible for search or prediction. Receiving waits for the web-browser entitlement: iOS
  sends web pages only to the default browser.
- **Plain Dev gets its own of everything** (landing, 2026-11-27): the widget extension's id, the
  App Group and the link scheme follow `PLAIN_BUNDLE_SUFFIX`, read at run time from the Info.plist
  (`PlainAppGroup`, `PlainLinkScheme`). A shared group would let the device build overwrite the
  TestFlight app's favorites file, and a shared scheme would let one app's widget open the other.
- **Isolated test runs keep the system out** (landing, 2026-11-27): the App Group is a folder under
  `TestIsolation.directory`, and Spotlight, widget reloads, Handoff and App Shortcuts' parameters
  are stand-ins or skipped (`SystemSync.live`, plus a `TestIsolation.isActive` check in each type
  that reaches the system). PlainShared depends on BrowserCore for this; both are Foundation only,
  so the extension still links no GRDB, UIKit or WebKit. The isolation check fails on any direct
  use elsewhere.
- **Perf cost:** nothing new runs before the first frame except setting the inbox's handler. The
  sync starts 5 s after the database opens, at background priority; an unchanged list costs two
  small file reads. The extension adds about 2.5 MB (Debug) to the app bundle. Measured on the
  Duo simulator, Release, five launches each, `dev` then this branch back to back (machine load
  about 860, so noisy): `launch.firstFrame` median 937 → 908 ms, `launch` (main to field) 592 →
  634 ms (fastest runs 562 and 575 ms). Within noise; confirm with the device perf gate.

## UX audit fixes (2026-11-27)

The UX lane's walk (docs/research/ux-audit.md) fixed the small, contained items; the rest are
routed to the lanes that own them.

- **The reader gets its own `WKWebpagePreferences`.** `WKWebViewConfiguration.copy()` shares
  `defaultWebpagePreferences`, so the reader's `allowsContentJavaScript = false` turned JavaScript
  off for every page loaded after the first reader visit (Google showed its no-JavaScript page).
  Any helper that changes a copied configuration's preferences assigns a new object instead.
- **The share sheet gets an item source with the page's title** (`PageShareItem`,
  LinkPresentation metadata): Safari heads the sheet with the title, and a bare URL showed only
  the host. The title also becomes a mail's subject. A failed page shares the address tried, with
  no title.
- **The pill's text stops at the largest non-accessibility size**
  (`maximumContentSizeCategory = .extraExtraExtraLarge`): the capsule keeps its 48 pt height, as
  Safari's field does, and the larger sizes overflowed it.
- **Start screen shortcuts use the page menu's captions** ("Reopen Tab", "Archive") in equal
  columns, full names for VoiceOver; an empty private tab's sentence says it is private ("A private
  tab: Plain keeps no history of it."), with no badge.

## Address focus and the page sheet: Arc's two intents (2026-11-27)

Owner, on TestFlight: "When a user taps the URL bar it just looks empty still." On the Duo's
outer screen, dark, on apple.com: the page vanished behind flat paper, the field rose with
`https://www.apple.com/` selected, and nothing else showed for as long as the field was open (no
favorites saved, so the only content, the strip, said nothing). The owner's reference is Arc
Search, recorded on the same phone: "Arc keeps it all very intuitive." Research in
docs/research/address-focus.md.

**Two intents, two doors (Arc's model).**

*Superseded in part by "The page's address in the field" (below): on a page the field now
opens with the address selected, and the page's row is gone.*

1. **Go somewhere new: tap the pill.** The field opens empty ("Search or enter address"), the
   page stays behind a paper veil (the fresh search's `FrostView`), and what is submitted opens in
   a new tab whose opener is the page, so Back on its first page closes it and returns there (the
   link rule, state rules §8). Dismissing creates nothing. On the start screen (an empty tab) it
   loads in place, as before. Arc and Chrome's "new tab" habit; the page the user was reading is
   never replaced by a stray search.
2. **Do something to this page: More (or a long press on the pill).** The page sheet: the
   address row first (Back, Forward, the host, Copy Link, Reload or Stop), captioned tiles, then
   rows. Tapping the host edits the address: the sheet goes down as the field comes up with the
   page's address selected and a Copy button inside the field; Return loads in the same tab.
   One field for both intents, so suggestions, keyboard and motion are one design.

The focused field's first row on a page is the page itself (its title and host, Copy, Edit), so
editing the address is also one tap from the search.

**What the focused field shows (nothing empty).** The favorites strip stays directly above the
field, where it has always been (one row of big targets in thumb reach, Safari's Favorites); the
rows sit above it, nearest first, the way the suggestions sit (best nearest the thumb). Every item
comes from memory, so it is on screen in the frame the keyboard starts. Rows, in order:

| Item | When | Why |
|---|---|---|
| Copied link ("Open Copied Link") | The pasteboard holds a web address (`detectPatterns`, no paste alert) that Plain has not offered since it changed, and it is not the page on screen | The most likely next address. The address is shown only when Plain copied it itself; others are read only on the tap. |
| This page (title, host; Copy, Edit) | A page is on screen, search intent | Edit and copy stay one tap away (Chrome's current-page row). |
| Unread Reading List (up to 2) | Pages saved and not read yet (private tabs too, as favorites) | Saved on purpose to read next. |
| Favorites strip (directly above the field) | At least one favorite (private tabs too) | Unchanged. |
| Recently visited (up to 4) | Regular tab; history has pages other than this one and the favorites | Arc's "context" row; Safari's Frequently Visited. Newest first, one row per page. |
| Recently closed (up to 2) | Regular tab; the closed stack has a batch | Reopens that batch in place (`reopenClosed`). |
| One sentence (top) | Nothing kept yet: no recent, closed or unread pages and no favorites, and no copied link (first run; not on the start screen, which has its own) | "Pages you visit and your favorites show up here." |

Private tabs show no history and no closed tabs: only this page, a copied link and favorites.
When typing starts, the same rows machinery takes over: a recent page that is also a suggestion
keeps its row, the rest crossfade (0.12 s), one update per frame.

**Layouts.**

- **iPhone 17, Duo outer:** the pill rises above the keyboard (keyboard layout guide), the page
  sheet is a bottom sheet sized to its content with a grabber.
- **Duo inner, landscape and portrait (top bar in the status row):** the field still rises above
  the keyboard, as on every screen (decided with the top bar: suggestions stay nearest the
  thumb). The page sheet is a popover under More in the top bar (Safari on wide screens), the
  same content at 360 pt.
- **Split panes:** both intents act on the focused pane; a new tab from search goes to it.
- **Dynamic Type XL:** rows grow; only whole rows show above the field (the top ones drop);
  the page sheet scrolls past its largest detent.
- **Reduce Motion:** every move below is a 0.2 s crossfade; the rows' crossfade is unchanged.
- **Light and dark:** Palette and Paper tokens only; the veil is paper at 70 % in both.

**Transitions.** Transform and opacity only, nothing lays out mid-motion, every one can be
interrupted from where it is on screen, and nothing animates without a reason.

| Transition | Purpose | Motion | What moves | No flicker because |
|---|---|---|---|---|
| Pill to field | The bar becomes the field: one object, so the eye follows it | `urlFocus` (spring 0.3, bounce 0) riding the keyboard | pill frame (keyboard layout guide), veil and sheet opacity, content 16 pt rise | Rows built from the cached focus snapshot in the same run-loop turn, before Core Animation commits; no fetch on focus |
| Focused content to suggestions | The list answers the typing | `suggestionFade` 0.12 s linear | row opacity | Rows keyed by identity; one flush per turn; shared rows untouched |
| Edit from the page row | The field takes the page's address | none: text swaps in place, selected | rows crossfade (0.12 s) | Field and pill keep their frame |
| Copy in the field | Confirms the copy | `quick` | the glyph swaps to a check for 1.2 s, success haptic | No layout: same-size glyph |
| More to the page sheet | Page actions over the page | system sheet / popover | system | Content and favorite state built before presenting |
| Host to edit field | Hand over to the one field | sheet dismisses while the keyboard rises | system + `urlFocus` | The field is focused in the dismissal's first frame |
| Field closes | Back to the page | `urlFocus` | the reverse of focus | |
| Card grows or shrinks with the rows | The paper follows what it holds | grows at once under rows fading in; shrinks with the leaving rows' 0.12 s fade | the card's mask frame | The mask is laid out whenever the content is (the keyboard moves the content without the sheet laying out), inside the same animation |

**How it is built.**

- **Content before the frame.** `AddressBarData.focusContent()` reads favorites and the newest
  distinct pages (`AppDatabase.recentPages`, a bounded scan of the `visitedAt` index) off the main
  thread at launch, after a sheet closes and after a favorite or the Reading List changes, first
  writing what the history writer still buffers; each recorded visit updates the copy in memory
  at once (`noteVisit`), and a read that started before a visit is read again, so the writer's
  batching never shows.
  Focusing reads none of it: `focusItems()` builds rows from memory (signpost
  `urlBar.focusContent`).
- **Copied link without the paste alert.** `CopiedLinkWatcher` compares `changeCount` on return to
  the foreground and after the first frame, then asks `detectPatterns(for: .probableWebURL)`, which
  shows no alert. Plain never reads another app's link before the tap. The row then carries the
  system Paste button (`UIPasteControl`: a tap there pastes with no alert); a tap elsewhere on the
  row reads the pasteboard, which the system may confirm. A link Plain copied itself is known and
  shown. Offered once per copy, within `FixedChoices.copiedLinkFreshness` (Chrome's 10 minutes).
- **One rows machinery.** The focused field's rows are `SheetItem`s in the suggestion rows, so the
  crossfade, the one-update-per-frame flush and whole-rows-only all hold; the page's row has a
  Copy button beside it, as a second accessibility element.
- **The page sheet** is built from the same `UIAction`s the page menu had (rules, titles,
  identifiers), so ControlRules still decides every item; the long press on the pill opens it
  too, so there is one page menu.
- **Not built: inline completion in the field.** Setting the field's text while the keyboard
  types desynchronised UIKit's input under fast typing (letters went missing in a UI test). The
  top hit already sits nearest the field; revisit with `UITextInput` marked-text APIs.
- **Not built: a blocked-trackers card.** WebKit has no public count of what a content rule list
  blocked (`_WKContentRuleListAction` is private); a page-script matcher would run on every page
  and count loads it saw, not loads blocked (docs/research/address-focus.md). Later answered by
  the Privacy Report (2026-12-03), which counts only loads a rule blocked for certain and seen
  failing; it lives in Site Settings and Settings, not the address focus.
- **Results pages show the query.** `SearchEngine.query(inResults:)` reads the query back from the
  engine's own results URL (same host and path as its template), so the pill reads what was
  searched; a tap brings it back selected and refines in the same tab.

## Bookmarks and the reading list (2026-11-27)

Research: docs/research/bookmarks.md.

- **No bookmark folders.** Favorites stay the one list of kept pages (flat, ordered, above the
  keyboard); History search and the tab archive find the rest. Bookmark use is low in every
  published number, nothing shows folders are common, and Arc shipped without bookmarks
  (`FixedChoices.bookmarkFolders`).
- **Reading List, "Read Later" in the page menu.** A page saved to read once. Unread until opened
  from the list; read pages move to a Read section under the unread ones and stay until deleted.
- **Offline copy: the reader's article, not a web archive** (Chrome's choice). Readability is
  already in Plain; the copy is the article's cleaned HTML as JSON, LZFSE-compressed in a table of
  its own (`readingListCopy`, deleted with its item), so the list and the address bar never read
  copies. A page with no article (the readerable check said no) is saved as its link, and
  Readability is never run on it. Web archives are heavy, break on script-driven pages and don't
  open in a reader.
- **Offline is automatic, no switch:** a saved page opens live; when its load fails for want of
  the network (offline, connection lost, host not found, not answering, timed out;
  `ControlRules.opensSavedCopy`) its copy opens in the reader over the error. Back or Hide Reader
  shows the error and its Try Again. Not on certificate errors: the warning stays in front.
- **Address bar:** unread saved pages that match rank right after favorites, with the eyeglasses
  symbol. Read ones match as ordinary pages. The reading list query runs in the same read as
  history and favorites, on its own FTS5 index (title and address, prefixes 1 and 2).
- **Clear History and Data keeps the reading list**, as it keeps favorites and open tabs.
- **Page menu:** Read Later (Remove from Reading List once saved) follows Add to Favorites, under
  the same rule (`ControlRules.readLater`); Reading List sits above the History, Favorites and
  Settings row. Both are added through the existing builder only (`+ReadingList` builds them):
  the menu's layout and its fit on the Duo's outer screen belong to the page menu redesign lane.
  Measured for that lane on the outer screen (French article, a closed tab, 466x678): the two
  extra lines push the History row out of the menu. A layout that fit with 63 pt to spare:
  Add to Favorites, Read Later and Site Settings as one captioned row ("Favorite", "Read Later",
  "Site"), and History, Reading List, Favorites and Settings as one row of four symbols (a
  captioned `.medium` row holds three; a fourth wraps to a second row).
- **Signposts:** `readingList.save` (interval, "copy" or "link"), `readingList.remove`,
  `readingList.show`, `readingList.load` (interval), `readingList.open`, `readingList.edit`,
  `readingList.offlineCopy` (interval).

## Duo inner screen: the side pane (2026-11-27)

Plan, section 6, item 4: a supporting pane (~30%, 250 pt min) with the reader, find results and
history next to the page. Research: `docs/research/duo-pane-windows.md`.

- **Where:** only where the top bar is (`DuoLayout.sidePaneAvailable`: both size classes regular,
  page ≥ 640 pt), the Duo's inner screen in both orientations and iPad-size windows. The outer
  screen and phones keep the full-screen reader, the find bar and the History sheet; a fold to the
  outer screen hides the pane and an unfold brings it back. Phones in landscape are compact in
  height, so they never get it (the rule, not an exception).
- **Its column:** the trailing end of the pages, `FixedChoices.sidePaneFraction` (30%) of their
  width and at least `sidePaneMinimumWidth` (250 pt): 285 pt in inner landscape (page 666 pt,
  still desktop width), 250 pt in inner portrait (page 419 pt, wider than the outer screen's 382).
  It docks: the page narrows once, inside the pane's spring (one new frame per web view, as a
  fold), and the top bar's lane, the strip and the toast keep to the page. A floating pane was
  considered for portrait and dropped: 419 pt still reads as a phone page, and a pane over the
  page hides what it serves.
- **Why not the system's inspector column:** the shell is a custom container whose panes live in
  a `UIArrangementViewController`, which must not sit inside a split view controller. The pane
  follows the inspector's rules by hand (trailing column at regular width, nothing at compact).
- **The crease:** flat, the crease is only a position and the 30% column sits clear of it.
  Partly folded (book pose), the page takes the side before the fold and the pane the side after
  it, so neither crosses it, as a split does; the top bar stays over the page.
- **With a split:** a split needs two 375 pt panes, and 2 × 375 + 250 is wider than the inner
  screen. The pane takes the second pane's place (that pane keeps its page out of sight, with no
  relayout), the first pane is focused and is the page it serves; Swap, Close Pane and Open in
  Other Pane wait until it closes. The sidebar stays a rail while the pane is open.
- **With the status row:** the pane runs from the top edge like the page; its header sits under
  the status items where they are over the column (the Duo's top-trailing clock and battery), and
  on the top bar's row where nothing is in the way.
- **Sections:** Reader (the focused page's article in a reader web view from the pool, the same
  renderer as Show Reader; a link opens in the page), Find (a list of matches with the words
  around them; a tap scrolls the page to the match and marks it; Return goes to the next) and
  History (the History screen without Done; a row opens in the page). A segmented control picks
  one; the pane remembers the last.
- **Find runs in the page's process** (`PageFind`, the engine's content world): it walks visible
  text block by block (a paragraph, a list item, a cell), so a phrase split by inline tags still
  matches; a visually hidden screen-reader label does not. Matching is case-insensitive by Unicode
  case folding on the text itself, so offsets never shift. Style and geometry are read only for
  matches. It keeps a DOM range per match and stops at `FixedChoices.findResultLimit` (300; the
  count then reads "More than 300 matches"); on a huge page it hands the page's main thread back
  every `findChunkNodes` (2000) text nodes, and a newer query ends the older one there. The matches are marked with the CSS Custom Highlight API,
  which draws without changing the page's DOM; the style is a constructed style sheet, which a
  page's CSP does not block. Typing waits `FixedChoices.findDebounce` (150 ms). The system find
  bar stays for phones and the reader.
- **Reader waits in words:** "Looking for an article…" shows until the article is on screen;
  hiding the pane or the section lets the reader web view go.
- **Opening and closing:** More's Show / Hide Side Pane (the obvious control), the pane's ×,
  History and Find on Page (which open it on their section where it can show), a swipe in from the
  trailing edge (interactive: the pane follows the finger over the page, the page narrows on
  release) and a swipe toward the edge on the pane. The edge swipe takes the trailing edge from
  WebKit's swipe forward where the pane can open; the top bar's Forward button stays.
- **Per window:** open or closed and the section are kept with the scene (`SceneState`).
- **Perf:** nothing until first use; then one view controller and the shown section, each built
  once. Opening sets two constants and lays out once; the reader web view exists only while the
  Reader section shows an article. Find's search is one async call into the page per query.
  Signposts: `sidePane.open`, `sidePane.close`, `sidePane.section`, `sidePane.find`.

## The side pane's divider: resize, rests, take-over (2026-11-28)

Owner: resize the split between the page and the side pane, "being smart: when the web view is too
skinny to be useful, just snap the Reader to the full view", like the Duo's split apps and desktop
windows. Research, the full behavior and the measurements: `docs/research/resizable-pane.md`.

- **Rests, no free widths:** Narrow (30%, at least 250 pt: the opening width), Half and Two Thirds
  of the pages' span, each only where it leaves the page `sidePanePageMinimumWidth` (375 pt, a split
  pane's minimum) and sits 64 pt past the rest before it. iPadOS, Android's split screen and
  Windows all step; a few rests make every width a readable one and let a width survive a
  rotation: Half asked for in the inner portrait shows Narrow and comes back in landscape. All
  from the span (bounds and the sidebar), never the device (`SidePaneDividerGeometry`).
- **Dismiss lines:** the pane at half its minimum (125 pt) closes on release; the page at half its
  minimum (187.5 pt) hands the pane the whole span ("take over"). AppKit's halfway-to-zero collapse
  rule, used both ways. A release outward faster than 600 pt/s past the last rest does it without
  the line (Android); faster than 500 pt/s goes to the next rest; slower, the nearest rest to the
  release projected 0.18 s ahead (the sidebar's projection).
- **Take-over keeps the page:** the page's web views keep their frames out of sight
  (`DuoLayout.sidePaneTakesOver`; the top bar spans the pane), so coming back relayouts nothing.
  Ways back: drag the handle (22 pt inside the pane's leading edge), the header's Show Page
  button, the handle's menu, the × or Hide Side Pane (the page gets its full width), and anything
  that opens the page from the pane (a Reader link, a History row, a Find match). The gallery fades
  in over it (there is no page on screen to zoom).
- **What is remembered, per window (`SceneState`):** the width (one for Reader, Find and History:
  switching never moves the page) and, while open, the take-over. Closing forgets the take-over,
  so the pane always reopens beside the page. No setting: the width is the user's last drag.
- **In a split** the pane holds the second pane's place (unchanged): its one rest is the split
  line, so the split keeps the width the user gave it; it still takes over and closes. **Partly
  folded** the fold is the divider: no handle.
- **Performance:** no web view lays out while the divider moves. The pane's column moves (its
  header follows; its content is frozen at its width, `freezeContent`), the page keeps its frame
  under the pane or shows its own `underPageBackgroundColor` past its edge, and each side commits
  once per settle: the growing side as the settle starts (its new part is under the other side),
  the shrinking one at the rest, in the one layout that also gives the pane its column. While
  it moves the pane is a card as wide as the pages, laid out once per move (header and content
  frozen) and slid by a transform, clipped to the pages by a mask: a frame changes no constraint
  and runs no layout. The bar, the header's place and the page wait for the rest and glide there.
  (Main thread work per frame on the simulator, `-PlainMeasureDivider`: 3.3 to 4.4 ms p95 with the
  bar's lane following and a root layout per frame, 1.5 to 2.2 ms with the root's Duo pass
  skipped, then the card: see docs/research/resizable-pane.md, "Results".) Signposts `sidePane.drag`, `sidePane.settle`,
  `sidePane.commit`, `sidePane.width`; Debug `-PlainMeasureDivider` logs frame times and the main
  thread's work per frame, `-PlainDividerLive` resizes the page every frame for comparison.
- **Haptics and motion:** a tick at each rest passed (not when leaving the rest it started on), the
  threshold where a line arms, a tick where it disarms, a silent release after either, a tap for a
  throw that dismisses without arming. Settle: `Motion.sidePaneSettle` (0.32 s, bounce 0; 0.1 after
  a flick), frame by frame with the release velocity, catchable. Reduce Motion: a crossfade.
- **Other ways in:** a double tap on the handle returns to Narrow (AppKit's double click restores
  the ideal width; at Narrow it bumps, nothing there); a long press opens its menu (the rests that
  fit, Full Width, Hide Side Pane: the gesture's menu equivalent); VoiceOver adjusts it (Narrow, the
  rests, Full Width; the value says the rest and its share); Control-Command-] and -[ step it and
  Control-Command-S shows or hides the pane. The pointer turns into a short beam held to the seam
  and the handle grows. Keys, the pointer and VoiceOver play no haptics.
- **Touches:** a 44 pt strip on the seam (on the pane only while it has the whole width, clear of
  a rail's own drag). A pan there begins only sideways (after UIKit's own start distance), so a page or list scrolled near
  the seam still scrolls; the page's and the pane's own pans that start there wait for it to fail.
  The pane's swipe toward the edge ignores the strip.
- **Edge cases** (each with its test or check in the research file's table): rotation and fold
  mid-drag stop it at the window's width (the transition maps it); the pane's section switching
  keeps the width; Find's keyboard stays up through a resize; a fullscreen video, a sheet, the
  gallery and the search sheet keep the divider from starting; private windows behave the same
  (the width is layout, not history).

## Open in New Window: one tab store, a scene per window (2026-11-27)

Plan, section 6, item 6. The Duo's inner screen takes several windows of one app the iPad way;
its outer screen takes none, and iPhone has no system New Window button
(`docs/research/duo-pane-windows.md`).

- **Multiple scenes on** (`UIApplicationSupportsMultipleScenes`). Each window is a scene with its
  own `BrowserSession` (web view pool, reader, the window's view of the tabs).
- **App-wide stores** (`AppStores`, made once by the app): one `TabStore` for every window
  (`AppTabs`), so two scenes never write the tab session over each other; the per-site choices
  (desktop, zoom, dark pages, cookie banners) and the content blocker, so a choice made in one
  window holds in the others; the database and each profile's history database, opened once for
  every window. Each loads once, for the first window that starts. A window's own state stays
  with its scene: its window id, the sidebar and the side pane (`UISceneSession.userInfo` through
  `SceneState`), and its address bar data and sheets, since each window shows its own profile
  ("Profiles, no tab groups"): a setting saved in one window reaches every window's address bar.
  The system sync is the app's and follows the favorites of the profile of the window the user
  moved to last. A profile deleted in one window closes its tabs and lets its website data store
  go in every window.
- **Which window a scene shows** (`AppTabs.claim`): its saved window; with none, the first
  window no scene shows when it is the only scene (the app's first window after an update),
  else a new empty window. A window asked for with Open in New Window or New Window always gets
  a new empty one, and a saved window another open scene session names waits for that session.
  A window that connected before the saved session loaded joins its
  saved window at load, tabs opened meanwhile included. Windows no open scene names (their scene
  was discarded while the app was not running) join the first scene's window, so no tab is left
  unseen.
- **Web views per window:** each scene keeps its own pool. A tab never moves between windows
  (Open in New Window opens the link as a new tab there), so no web view crosses pools. Another
  window's changes to the shared store (archive, reopen, a closed window) reach a window through
  `AppTabs.didChange`, which drops engine tabs whose tab left the store.
- **Where a new window can open** (`Windows.canOpenNew`): both size classes regular and the app
  may have several scenes. The link menu's "Open in New Window" (a private tab's link opens
  private there) and the tabs menu's "New Window" show only then; a refusal by the system plays
  the "nothing there" haptic and a toast.
- **Switching:** iPhone has no Show All Windows. The tabs menu lists the other windows (the page
  each shows, its tab count), and so does More (Other Windows, a submenu), since a window with one
  tab hides its Tabs button; a tap brings that window forward
  (`activateSceneSession(for: .init(session:))`).
- **Closing:** a window whose scene the system discards (closed for good in the app switcher)
  gives its tabs to Reopen Closed Tab as one batch, while another window remains. When none
  would remain (the whole app swiped away), the windows stay and the next scene takes them, so
  quitting never closes tabs. Reopen Closed Tab prefers the window's own last close, and brings a
  gone window's tabs back into the window that asked.
- **Test isolation:** a scene made for Plain's new-window request during an isolated run is
  marked in its session (the owner's own sessions, which the system reconnects for a test run, are
  never marked); a normal launch destroys such sessions, so a window a test opened never comes back in the
  owner's app. Sessions are read and destroyed only in `SceneState`
  (`scripts/lib/check-isolation.zsh` enforces it).
- **Settings reach every window:** a saved setting is applied to every window's address bar data
  (`AppServices.settingsSaved`); each suggestion query carries the asking window's private state.
- **Signposts:** the process's `launch` interval ends once, with the first window; a later
  window's first screen is not a launch. `window.open`, `window.switch`.
- **Not verified on the device:** two windows side by side and a fold with two windows were seen
  only on the simulator. What the system does with a second window on fold is not published.
- Supersedes M3's "Per-window state" note (one scene, the first saved window) and the polish
  backlog's Open in New Window item.


## Profiles, no tab groups (2026-11-27)

Research: docs/research/groups-profiles.md.

- **Profiles only.** A profile is its own open tabs, archive, recently closed tabs, history,
  favorites, typed-input learning, and its own website data store (cookies, logins, caches, site
  storage). Settings, per-site choices (zoom, Desktop Site, blocking, permissions), downloads and
  private tabs belong to the app. **No tab groups:** tabs archive themselves after a week by default, so the
  list stays short, and groups are where Safari's iPhone confusion and "lost tabs" come from. Two
  logins to one site is the need people state, and only a separate store meets it.
- **Personal is the first profile and keeps everything Plain had** (`Profile.defaultID`, fixed):
  the default website data store and the main database. It can be renamed, never deleted.
  Nothing changes for someone who never makes a second profile: no switcher, no extra database
  opens, the warm web view stays Personal's.
- **Each other profile's website data store is named by an identifier**
  (`WKWebsiteDataStore(forIdentifier:)`, iOS 17), the profile's id, made with its first web view
  (`AppWebsiteData.store(forProfile:)`). A tab's popups and links use its configuration, so they
  stay in its profile. Link previews, the reader and Copy Image's cookies use the tab's store.
- **Each other profile's history and favorites live in a database of their own**
  (`Profiles/<id>/Plain.sqlite`, `ProfileDataLocation`), same schema, opened off the main thread
  the first time the window shows one of its tabs. Why not a profile column: history is unique
  by address and its full-text index is synced to it, so a column would mean rebuilding those
  tables and a filter in every query; a folder per profile makes deletion complete by
  construction. Tabs, the archive and the profile list stay in the main database (migration
  `v9.profiles`; every older row is Personal's), so `TabStore` remains the one owner of tabs.
- **The window's profile is the profile of the tab on screen.** `TabWindow.tabIDs` holds every
  profile's tabs in order; `tabs(in:profile:)` reads one profile's. Showing a regular tab moves the
  window to its profile (since 2026-12-01 only a pick in the switcher shows another profile's
  tab: "The window's profile changes only by an explicit pick"); new tabs, the bar swipe, Close All Tabs, Reopen Closed Tab, the archive
  and the start screen follow the window's profile. Closing a tab never shows another profile's
  page in its place. A split may show two profiles side by side (each web view has its own
  store); a visit is recorded in its own tab's profile. (Since D9, 2026-11-30: a split pairs one
  profile's tabs only.)
- **Switched from the tab switcher.** With a second profile, a capsule over the cards names the
  profile listed ("Work ⌄"); its menu lists the profiles (the shown one checked), New Profile,
  Rename Profile and Delete Profile. Picking one lists its tabs, like the private toggle: nothing
  else changes until a card or New Tab is opened there. Until then New Profile is in the gallery's
  More menu. The switcher's room stays reserved while the private list shows, so the cards never
  jump. Not in Settings: options live on the thing they act on (docs/ui-reference.md), and
  Safari's Settings detour is the friction reviewers name.
- **No surprises:** the start screen says "Start with a search or an address in Work." once
  there are two profiles; an empty profile list says "Tabs in Work show up here, with Work's own
  logins and history."; the gallery opens on the window's profile (or, with nothing there, the
  profile used last). **Delete asks once** and counts what goes: "This deletes 3 open tabs,
  archived tabs, history, favorites, website logins and site data in Work. This can't be undone."
  Delete Profile sits alone in the menu's last section. Then its tabs close without a Reopen (their data is gone), its history database and
  its website data store are deleted after its web views are released. WebKit refuses to remove a
  store still in use, so the removal is tried again a moment later and, failing that, at the next
  launch (`removeLeftoverProfileData`); a profile folder left by a crash goes at launch too.
- **Private tabs stay one mode for every profile**: one list and one in-memory store. The
  switcher hides over them; deleting a profile leaves them open.
- **Limits (FixedChoices):** six profiles (the menu fits the Duo's outer screen), names up to 24
  characters, unique ignoring case.
- **Test isolation:** an isolated run maps each profile to a fresh store identifier recorded
  with the run's own store and removed with it (`IsolatedStores`); profile databases live in the
  run's temporary folder or in memory. `check-isolation.zsh` allows the identifier APIs only in
  `AppWebsiteData` and checks the mapping.
- **Widgets, Spotlight and Shortcuts follow the window's profile.** `SystemSync` follows the
  favorites of the window's profile's database, switching when the window moves to another
  profile, so the Search widget, Spotlight and "Open <favorite>" offer the favorites you see above
  the keyboard. Their commands (search, open a link or a favorite) and links from other apps open
  in the window's profile, as a typed address would. Handoff sends the page on screen, whichever
  profile it is in; private tabs never.
- **Perf:** nothing on the launch path for one profile. A second profile's database opens once
  per launch, off the main thread (`profile.dataOpen`); its store is made with its first web
  view. Rules cost one extra pass over the window's tabs only while two profiles exist.

## The page's top inset never follows the bar (2026-11-27)

**Superseded under the top bar** by "The page's obscured top follows the band" (2026-12-02): the
obscured top now follows the band's visible bottom frame by frame. The phone rules below stand.

Owner, on the latest beta, Duo inner screen: "The bar under the URL text field is still there
when the text field is present, and the transition to the no-bar state is terrible. I think that
bar needs to be removed and the address URL can work normally." UX audit, the same family on
phones and the Duo's outer screen: a paper (navy in dark, lilac in private) strip filled the status
bar above every page. Research: docs/research/inset-fill.md.

- **Cause.** WebKit's fixed color extension fills any obscured inset above a fixed or sticky
  element with the element's color. At rest the inner screen's obscured top was the controls'
  bottom (72.5 pt), so a fixed header sat under the controls with 72.5 pt of its color above it:
  the bar. When the bar came to rest collapsed the inset went to 0 in one step, so the header
  jumped 72.5 pt and the fill vanished after the controls had gone: the transition. On phones the
  panes started under the status bar and the root view's paper showed above them.
- **Updated** by "Duo inner screen: a glass band with the host while reading": the obscured top
  under the top bar is now the collapsed glass band's bottom (73 pt on the device), still the
  same in every state, so still nothing jumps; the header's color fill sits behind the band's
  glass.
- **Chosen: the bar floats over the page and gives it no inset of its own.** Under the top bar
  the obscured top is the status items' strip in every state (`TopChromeGeometry.obscuredInset`):
  0 in the status zone, the status bar's height under a full-width status bar. No public API turns
  the fill off (`_shouldSuppressTopColorExtensionView` is SPI) and the viewport insets don't move
  fixed elements, so an obscured top that never covers the controls is the only public way. With
  nothing changing, nothing can jump: a collapse and a reveal move only the glass (transform and
  alpha), the page relayouts never.
- **The first line still starts under the controls.** The scroll range starts under the
  expanded bar (`contentInset.top` 72.5, as before). WebKit's own top is minus the obscured inset:
  a load's first commit, a history restore and a page's `scrollTo(0, 0)` set the offset to
  exactly 0. `UIScrollView.keepPageTopUnderBar` moves such a move on to the range's start inside
  the same `scrollViewDidScroll`, before the frame is drawn (WebKit reads the corrected offset for
  its visible-rect update). Moves under the finger, a coast, a bounce and zooming are left alone.
  Every page under the top bar gets it, a split's other pane (its scroll view's delegate is now
  the browser too; the other callbacks still act on the focused page only) and the reader.
- **A fixed header at the page's top rests under the controls, not behind them.** WebKit keeps
  the layout viewport inside the document while the page sits above its scroll origin, so at the
  top a fixed header sits at the document's top (72.5 pt, under the row, the page's own
  background above it) and rides up with the page to the top edge as it scrolls: one continuous
  motion, like a sticky header. Measured on the simulator (captures below).
- **Phones and the Duo's outer screen: the page runs under the status bar**, as in Safari. The
  panes start at the root view's top on every screen; the obscured top is the status bar's height
  (`pageStatusInset`) in every state, and the scroll view's safe-area adjustment puts the first
  line under it, so WebKit's top and the range's start agree and no correction is needed. A
  fixed header rests just under the clock and WebKit extends its color behind the status bar, as
  Safari does; that strip is the system's, not Plain's, and a header under the clock would lose
  its buttons to the status bar's tap target. The bottom bar's own rules are unchanged.
- **Cost.** At rest mid-page (a reveal) the floating controls sit over a fixed header, as the
  glass floats over the page everywhere else; scroll to the top and it comes out from under them.
  A page's scroll position at the top reads as negative (the page sits above WebKit's origin by
  the bar's height). A smooth programmatic scroll to
  the very top ends with a 72.5 pt step (rare: WebKit animates it, and only its last frame lands
  on 0).
- **Phones and the outer screen get the system's top edge effect back**
  (`UIScrollView.showStatusEdgeEffect`): with the page under the status bar, the clock sat on the
  page's text with nothing behind it (capture). Its soft blur covers the scroll view's top inset,
  which there is the status bar alone, as in Safari; it is the system's, not a band of Plain's.
  Under the inner screen's top bar it stays off, since that inset is the bar's.
- **Captures** (simulator, landscape inner screen with the device's forced corner, the outer
  screen and iPhone 17; fixtures `/fixed-header`, `/sticky-header`, `/dark-header`, `/long`):
  before, a red band filled 0–72.5 behind the controls at rest and the header jumped to the top
  edge in one frame at collapse; after, nothing above the header at rest, the header rides with
  the page, a fresh load and Back show the first line under the controls from the first frame.

## Tab cards follow the finger (2026-11-27)

- **Chosen:** a gallery card is lifted by `LiftGestureRecognizer`, not a `UIPanGestureRecognizer`.
  It measures the finger from touch-down and decides the axis after 6 pt: within 60° of straight up
  lifts the card, flatter fails at once so the gallery scrolls (`CardSwipe.isLift`, shared with the
  scroll view and the empty-space swipe, so exactly one of them takes a move). The card's offset is
  the finger's travel, set directly each touch event, with the 6–12 pt before the lock paid back over
  the next 12 pt (no jump on the first frame, exactly under the finger after). Why: the owner found
  dragging a tab hard, "not like Arc or the iPhone app switcher at all". Measured on the simulator
  (docs/research/tab-drag-feel.md): before, the card moved only after 70 pt of finger travel and
  rested at 49 pt under a 90 pt drag (a pan begins after its hysteresis and counts from there, and an
  `interactiveSpring` trailed it further), and a short flick never moved it. Now it moves after the
  lock and rests at 90 pt under 90 pt; a short flick closes.
- **Release:** a flick faster than 500 pt/s up closes (was 800: a light flick fell short), as does a
  projection (0.99) past 40% of the card's height. A card that stays springs back with the release
  velocity, and a closing card flies on with it, both frame by frame on a `SpringDriver`, so a
  finger can catch either mid-flight from where it is on screen. The throw no longer continues a
  tracking animation (there is none now).
- **No resisting card.** The owner also asked that a card that cannot be dismissed resist a lift
  and spring back, with no words; then asked for the New Tab card to go. Gallery items are never
  pinned (nothing pins a tab), so no card is left that cannot close and the resisting lift was not
  built. If one comes back: UIScrollView's rubber band toward ~80 pt, a slight shrink, one soft
  "nothing there" bump, spring back (docs/research/tab-drag-feel.md).
- **Kept:** horizontal swipes scroll the cards; a tap opens; the long press keeps the menu and the
  drag to reorder (their interactions stay on the card's body).

## The switcher has no New Tab card (2026-11-27)

- **Chosen:** removed the paper New Tab card that sat beside a lone card (and its grow-in, hold
  during the zoom, VoiceOver entry and the grid's centered pair). With one tab the card rests
  centered, in the cascade and in the grid, and New Tab is the "+" in the bar under the cards.
  Why: the owner, "I don't like the New Tab thing in the tab switcher. Get rid of it; there's
  already a simple button under all the tabs." The app switcher with one app shows one card.
- **Kept:** the bar swipe's New Tab card past the last tab (`TabSwipe`): a different gesture
  outside the switcher, not what the owner named.

## Gallery open and bar swipe speed (2026-11-27)

- **The device gate missed both targets on spring tails, not stalls** (gallery 680 ms, swipe
  526 ms; breakdown in docs/research/perf-gallery-swipe.md). The gallery's critically damped
  0.42 s spring needs 0.58–0.66 s to come within half a point; the swipe's 0.35 s / 0.12 spring
  overshoots 2–3 pt on the Duo's 951 pt inner page and creeps back for ~0.2 s.
- **Springs retuned, same pace:** the gallery zoom is `.spring(0.42, bounce 0.06)` (damping 0.94:
  the same first half, the last points sooner, overshoot under 0.2 pt) and the bar swipe
  `Spring(0.28, bounce 0.08)` (damping 0.92: 95% of the way a touch sooner than before, overshoot
  under half a point on any width, at rest in ~0.26–0.30 s). Critically damped was tried on paper and is
  slower to rest. Motion table updated with the reasons.
- **The settle rule is unchanged.** `gallery.show` and `tab.swipeSettle` still end when the motion
  is within 0.5 pt of its target and moving less than 0.5 pt a frame; the motion ends sooner, the
  metric does not end earlier. The gallery's settle watch now samples at 120 Hz.
- **`gallery.openTab` ends at visual rest too**, and both zooms end their run there: the layers
  stop at their model values (under half a point away) and the live page, or the gallery's
  touches, take over then instead of after Core Animation's ~1 s settle (perf program: the
  interval read ~1,490 ms on the simulator).
- **The card-to-page landing is one step** (design review): the page's buttons come back as the
  card starts growing (not after it lands), and the gallery's blurred backdrop fades in and out
  with the zoom over the third of the way nearest the page, so no dark rail is left beside a
  landed page.
- **`gallery.show` starts earlier: at the tap.** The shell begins it in `presentGallery` and hands
  it to the transition, so getting the gallery ready and the page's snapshot count. Stricter than
  before (the old start left out building the gallery), and the kept gallery cannot move work
  outside the metric.
- **One gallery kept ready.** Built at idle (a second after the tab list changes, in the default
  run loop mode) as a hidden child laid out at the page's size, cards placed and pictures decoded
  off the main thread; closing hides it; opening calls `prepareToShow()` (a diff, no new views).
  Before, every tap built the view controller, blur and cards on the main thread (8–66 ms before
  the zoom could start) and neighbouring cards' pictures arrived a few frames late. Cost: the
  gallery's views and its decoded thumbnails (cache-limited) stay in memory; a memory warning drops
  them. Not built with side tabs (the sidebar is the switcher).

## Tab switcher UX audit fixes (2026-11-27)

From docs/research/ux-audit.md, items 6, 10, 11, 12 (gallery part) and 25.
- **The gallery bar re-centres** when More, Done or "+" leaves (one card; the regular list while
  a private tab shows). Lead's call over hide-in-place: the empty slot read as a misaligned bar.
  The change waits for a bar at rest (no scroll, lift or reorder under a finger): the leaving
  control fades (`Motion.quick`), then the rest glide to the centred row (`Motion.barGlide`,
  0.3 s, no bounce). Mid-gesture it lands without motion.
- **The Private toggle shows its state:** on, a filled hand on a light disc (the selected look
  of a glass bar button); off, the outline hand like its neighbours.
- **Large text:** the gallery (titles and bar) stops growing at the pill's cap
  (`maximumContentSizeCategory = .extraExtraExtraLarge`); "Done" truncates past 120 pt; a long
  press on the bar shows the Large Content Viewer.
- **Cards run to the screen's edge** except on the side of the system's vertical bar (the Duo's
  outer screen), found from `traitCollection.verticalBarEdge`. In iPhone landscape the cascade
  now scrolls past the Dynamic Island's inset like the app switcher.
- **Duo inner: bigger cards, no white strip.** The grid is two columns there (one each side of the
  fold) as wide as two rows allow: about 334 pt in landscape, was four 217 pt columns
  (`TabGalleryChoices.minGridCardWidth` 180 → 300). Thumbnails leave out the strip a floating top
  bar covers (`WKSnapshotConfiguration.rect` from `obscuredContentInsets.top`), and the page↔card
  zoom slides that strip out of the card over the way so the landing matches the thumbnail. Cards
  take the shape of the page below that bar (`pageTopInset`, grid aspect floor 0.62 → 0.55), so
  the cropped thumbnail fills its card at the same scale the zoom draws it (Codex review).
- **The selected card's ring is Lagoon** (`Palette.accent`), not coral: coral is kept for the one
  thing that matters on screen, the progress bar's tip (profiles lane design review).

## Archive after a week by default (2026-11-27)

The owner asked for a week instead of a day. A day archived tabs people still meant to come back to within the week; a week keeps those and still clears the clutter. People who already picked a value in Settings keep it; only the default changes (`FixedChoices.defaultArchiveAfter`).

## UX audit leftovers: legibility, landscape, Back to the opener, errors (2026-11-27)

The shell and engine items left from docs/research/ux-audit.md.

- **A paper ground under the floating glass (`ChromeScrim`), not a stronger tint or a band.**
  The pill's tint was already 88% Paper; Liquid Glass still showed body text almost unblurred
  under the host and the buttons. The background color (82%; 92% in dark mode, where light text
  showed through more) fills each glass shape from 1 pt inside its edge, softened over 2 pt, and
  nothing past it. It sits inside each control behind its glass, so it moves, scales and fades
  with the control at no per-frame cost (one layer shadow with a fixed path, no offscreen pass).
  Two design review rounds rejected anything wider (5 pt, then 3 pt past the glass, feathered 8
  and 6 pt): over a colored footer it read as a cream halo joining the capsules. The page shows
  in the 6 pt gaps between capsules, so they float apart; a band or a page-colored scrim were the
  alternatives (a band is what the owner removed at the top).
- **Compact height is one bottom row.** The top bar's split shape (Back and Forward in a capsule,
  Tabs, Share and More in another) at the bottom row's ends, with the pill between them in a
  fixed place. Unlike the top bar's, the leading capsule keeps both slots (Forward hides in
  place), so it never changes shape inside a mode (state rules, principle 5; design review). Kept at the bottom rather than moved to the top: the thumb stays where it was in
  portrait, the scroll-chrome rules apply unchanged (`ChromeGeometry` treats it as a bar-less
  row), and the top inset belongs to the top bar lane. 69 pt of 402 at rest on an iPhone 17
  (17%, was ~40%).
- **Back to the opener is a pop.** A snapshot of the closing tab's page slides off toward the
  trailing edge over the live opener, which comes in from 30% behind (`Motion.backToOpener`,
  `.spring(0.35, bounce 0)`, a button drives it); Reduce Motion crossfades. The opener is live from
  the first frame, so the motion never blocks input. The swap's own layout lands before the
  motion starts, so the pill's text never slides with the pages.
- **The link preview is sized so the whole menu fits** (`LinkMenuRules.previewSize`): the window
  less the safe area, the menu's rows at the current text size and its section gaps; at most
  1.3 times as tall as wide; beside the menu in compact height.
- **`http://` addresses that HTTPS can't help load as asked** (`NavigationRules
  .keepsHTTPAsRequested`: IP addresses, `localhost`, `.local` and other private names, one-word
  intranet hosts, explicit ports other than 80), via the navigation's `WKWebpagePreferences`.
  Measured on the iPhone 17 simulator: for `http://127.0.0.1:<port>` WebKit already went straight
  to HTTP (the request reached the server in the same second, before and after the change), so the
  audit's 5 s blank page was the cold launch and the first web process, not the upgrade. The rule
  stays for the names WebKit does try to upgrade. The progress bar now creeps toward a third while
  the engine reports nothing (Safari's cue), so a slow server never looks stuck.
- **Error sentences come from `LoadFailure`** (BrowserCore, tested on macOS): the error's domain
  and code, then its underlying error. The audit's "refused connection" was port 9, which WebKit
  refuses itself (`WebKitErrorDomain` 103); it now says "Plain doesn't open pages on this port."
  A real refused port says "The site isn't answering."
- **Lead's calls:** the intro's "Made for iPhone Duo" row shows only where the window can be a
  foldable's (`IntroRules.showsUnfoldRow`: a vertical bar edge, or both size classes regular;
  Plain is iPhone-only), never from the device model. An empty private tab's shortcut says
  "Regular Tab", since it leaves private browsing (later "Leave Private": "Private mode you can't miss").
- **Sheets' empty states** are `PaperEmptyState`: symbol and sentence in ink secondary, body text.

## Duo inner screen: the strip runs under the status items, the buttons sit beside them (2026-11-27)

Owner, on the device, inner screen, both orientations: "the tabs are getting cut. The tabs should
go all the way to under the status bar icons. The tabs, share and options buttons can go all the
way to the right as much as they can, spaced properly next to the status bar Wi-Fi and all the
other indicators."

- **Cause.** The system reports the status items as an active occlusion region of their own
  (Device Hub's iPhone Duo simulator, unfolded, landscape: x 807–951, y 0–82, the safe area's
  height; the items drawn at 831–924 x 27–69, as in the owner's device screenshot). Plain read that
  region as the camera and reached 64 pt past it for the clock: the corner started at 743 and the
  row ended 12 pt before it, at 731, about 100 pt short of the time. The strip started at 67,
  beside that 0–82 corner, so it stopped where the row did (`stripClearance`): the cut. And the
  chrome lane avoided the region's frame (its margins included), so nothing could pass 795.
- **Chosen:** read the status region as what it is (`StatusCorner.statusRegion`): a corner region
  that reaches the screen's side edge. Its frame pads the items for interactive content; their
  left edge is taken `FixedChoices.statusRegionPadding` (20 pt) inside it, or where the region's
  margins say, whichever is further in (24 pt measured, less 4 for a wider time). A region clear
  of the edge is still a camera, with `statusItemsReach` recalibrated to 57 pt (the time starts 53
  pt before the camera; was 64). Tabs, Share and More end `cornerGap` (8 pt, was 12) before the
  items' edge. The regions inside the status corner no longer cut the lane
  (`DuoLayoutInput.statusCorner`): the bar keeps clear of the corner itself.
- **The strip always spans the lane, under the status items** (`TopChromeGeometry.stripTop` =
  the lower of the row's bottom and the corner's, + 4), to the screen's 12 pt margin at both ends;
  it never stops beside the corner (`stripClearance` is gone). It has its own lane
  (`DuoLayout.stripLane`), cut only by regions in its own band. On its way out it still rises only
  to the corner's bottom.
- **Numbers, landscape** (951 wide, region 807–951 x 0–82, margins read as zero): the corner
  starts at 827; the row 26–70, centered on the items (12 pt above the region's bottom,
  `statusRegionBottomPadding`; centered on the region, 19–63, it sat 7 pt above the clock: design
  review); the trailing capsule 687–819, 12 pt before the time (was 731); the address 560 pt at
  121–681; the strip 12–939 at 74; the page's first line at 112 with the strip, 74 without. If
  the region's margins hug the items: capsule to 823 (8 pt), the rest the same. **Portrait**
  (669 wide, the region assumed at the same distance from the trailing edge): capsule 405–537,
  the address filling 106–399, the strip 12–657.
- **Phones and the outer screen are unchanged:** no top bar, no corner, `stripLane` equals the
  chrome lane, and the bottom pill's numbers are pinned (`PhonesAndOuterScreenUnchangedTests`).
- **Diagnostics for the device** (`duo` category, notice level, kept on the device): `status
  zone:` logs the safe area, the guides and every occlusion region with its margins and whether
  it is active, whenever any of them changes; `top chrome:` logs the corner and its source, the
  row, the button bar's frame with how far the trailing capsule ends before the corner, the
  pill's and the strip's frames and the page's top, after each layout pass that changes the
  geometry.
- **Not verified:** the region's margins and the portrait region (Device Hub could not be driven
  from the test Macs: no UI scripting there). The logs above settle both.

## The archive clears itself after 30 days (2026-11-27)

The owner worried that week-long archiving would make a mess of the archive. Plain keeps one
Archive and makes it tidy by itself.

- **Research.** Safari on iPhone: Settings > Safari > Close Tabs is Manually, After One Day, After
  One Week or After One Month, and those tabs close outright, with no archive in between
  ([MacRumors](https://www.macrumors.com/how-to/auto-close-old-safari-tabs-in-ios/), secondhand).
  Arc: idle unpinned tabs archive after 12 hours by default
  ([Arc help](https://resources.arc.net/hc/en-us/articles/19228855311127), read through search
  snippets: the page refuses direct fetches), up to 30 days (Digital Trends, Zapier, secondhand),
  and the archive keeps them until "Clear Archive" is run by hand: no age limit was found. That
  is the pile the owner pictured. Chrome on Android: a tab not used for 14 days (7, 14 or 21) moves to a separate
  "Inactive tabs" section, and tabs there close by themselves after 6 months
  ([Chrome help](https://support.google.com/chrome/answer/2391819)).
- **One place, not two.** Chrome's inactive section is a second place for the same tabs: people
  must learn which one a tab went to. Plain's archive already is that place, so it gets the
  clean-up instead of a sibling.
- **Archived tabs leave after 30 days** (`FixedChoices.archivedTabLifetime`), in every profile, with
  their state files. Their pages stay in History, so "where did it go" has an answer. With the
  week default a tab leaves about five weeks after it was last opened: later than Safari's
  longest choice (a month, closed outright), and the archive stays a month deep instead of
  growing for ever as Arc's did. The newest 1,000 (`archivedTabLimit`) stays as the safety net.
- **Pruning** is a `TabChange` (`pruneArchive(archivedBefore:)`) written in the tab writer's chain,
  off the main thread and in order with every other change: at launch and each return (with the
  archive pass, whatever the Archive Tabs setting) and when the app moves to the background. One
  indexed query; at most the archive's 1,000 rows.
- **The Archive screen is in sections** by when tabs moved there: Today, Yesterday, This Week
  (the five days before yesterday, so the three make the last seven days) and Earlier, newest
  first, like History's days. No "Older": nothing in the archive is older than 30 days. Search
  stays at the top, and each row is still one tap to restore. With no query it reads the whole
  archive, so every section is complete; a search shows its best 200. Grouping runs off main.
- **Footer**, once under the last section, follows the setting: "Tabs you haven't opened in a week
  move here and leave 30 days later." (12 hours, a day); with Never: "Tabs here leave after 30
  days." "30 days later" names the start (design review); one sentence, no comma.
- **Each row's date speaks its section's terms**, as History's times do: a time for Today and
  Yesterday, the weekday for This Week, the date for Earlier. Relative times ("17 hr. ago") read
  oddly under "Today", and "yesterday" under Yesterday repeated the header.
- **Measured** (macOS `swift test`; iPhone 17 simulator on a quiet host): the whole archive (1,000
  rows) reads in 11.7 ms and groups in 3.5 ms, both off main; a prune of 500 expired tabs with their
  state files takes 37 ms off main. The Archive's `archive.load` (read and sections, from the
  sheet's first frame) is 66 ms with 1,000 tabs against 33 ms with 7. Rows are lazy (`List`).

## Switched-off features: one quiet line at the moment of need (2026-11-27)

Research and the full matrix: docs/research/permissions-states.md. Owner: "handle properly when
users have things turned off", "don't be too annoying", following credible sources.

- **When Plain speaks.** Never at launch and never before iOS's own prompt (HIG Privacy,
  Onboarding). Nothing right after the user says no in that prompt. When a switch of Plain's in
  Settings blocks what a site or the user wanted, one line where it happened: a toast for a
  site's request (once per site until the switch changes) and for Save Image (every time: the
  user's own action), the error page for cellular data. Rejected: an alert (HIG Alerts: not for
  information; the user's own action isn't what is blocked), a banner on the page, a screen
  before the system prompt, a row in Settings.
- **WebKit refuses first.** For camera, microphone and location, WebKit checks the app's
  authorization before the UI delegate and, when it is denied or restricted, refuses the page
  without calling Plain (`UserMediaPermissionRequestManagerProxy`,
  `CoreLocationGeolocationProvider`). So Plain can't learn of the request from its delegate.
  Chosen: `AccessRequestWatch`, a script in the page's own world that wraps `getUserMedia`,
  `getCurrentPosition` and `watchPosition` and posts which features the call needed, installed
  only while one of those features is off for Plain and wrapping only those. It breaks the rule
  that engine scripts live in Plain's own world, on purpose: a call can only be seen there. With
  everything on (most people) pages get nothing. A page posting on its own can only make Plain
  say once what is already true: the shell checks the feature and the site first. Rejected:
  always wrapping (a page-world footprint for everyone), saying nothing (a silent failure).
- **`SystemAccessMonitor` in WebEngine**, one per pool: AVFoundation, Core Location, Photos,
  Core Telephony and Network, all Apple's, so no new dependency. Read off the main thread after
  the first frame and on each return to the app (a switch changes only in Settings, or in a
  system prompt, which also makes the app inactive); cellular data and the network path report
  their own changes. Only a changed answer updates anything, so returning never flickers.
- **Once per site, in memory** (`SystemAccessNoticeMemory`): a site that asks on every page gets
  one line, and Plain keeps no list of which sites asked. A new launch may tell a site once more.
- **Screen Time gets no button:** Plain's page in Settings can't lift it. "is restricted" is Screen
  Time's own word, and names no one.
- **Cellular data is not "offline."** `CTCellularData.restrictedState` (Plain's own switch) and
  `NWPath.unsatisfiedReason` (`cellularDenied`, `wifiDenied`) decide "Cellular data is off for
  Plain." with Open Settings and, under it, Try Again for joining Wi-Fi (Firefox does the same
  check). The one place a page state has two buttons. Turning cellular data back on for Plain
  reloads the page by itself: it is what the user went to Settings for.
- **Site Settings lists permissions** a site asked for (read with one query when a page commits,
  so the menu builds at once): Allowed, Not Allowed, Off in Settings, Restricted. Before
  this a Don't Allow could never be changed.
- **Apple Intelligence** can't be turned off on iOS 27 (Apple's Foundation Models docs), so
  Plain never asks anyone to turn it on. While the model downloads (`modelNotReady`) Plain looks
  again every 30 s on screen (`FixedChoices.aiNotReadyRecheck`) besides each return. A summary
  on its way when the model goes away ends with one line; a rate-limited model ("busy") offers
  Try Again instead of "isn't available".
- **Captures and UI tests:** Debug's `-PlainSystemAccess feature=state,…` stands in for what a
  simulator can't reach (no camera, no cellular), `-PlainSeedSitePermissions` seeds remembered
  answers (local pages can't reach WebKit's prompts), and `-PlainAIGoesAwayInBackground` makes
  the scripted model unavailable while the app is away: a transition at a moment the shared
  `-PlainAIAvailability` script (one state per check) can't aim at, so it stays a separate test
  hook beside it. Location also uses the simulator's own
  switch (`simctl privacy`, which has no camera service).
- **`decide` refuses a switched-off feature too.** On a simulator WebKit's stand-in cameras skip
  its authorization check and reach Plain's delegate; should WebKit ever ask first on a device,
  the same holds: no question of Plain's for a feature that is off, nothing remembered, one line.

## Launch splash: through the P (2026-11-27)

Owner: "Look at the intro animation Pteron has. I want something unique for our app that's
similar, for the startup. Keep it fast of course. Maybe we go into the hole of the P of our logo.
The splash screen is our logo in the middle, on a background with the user's chosen app icon's
background gradient, and the logo's theme matches the chosen icon. Then going into the app,
follow the same performant Looney-Tunes-like animation (iris-out), and follow patterns like the
GPU mesh used for the sticker peel. We don't need a sticker peel." Rules in docs/state-rules.md,
"Launch splash"; code in `FeatureUI/Splash`; numbers in `FixedChoices` ("Launch splash").

- **The splash is the icon the user tapped.** The icon's field (its two-color fill from (0.2, 0)
  to (0.8, 1) and its two blooms, stretched over the screen as the icon's square is), with the
  Stem mark centred on it at 152 pt, in that icon's colors: cream paper, the coral fold and the
  dawn for Dawn (light and dark alike since 2026-11-28, "App icons: the Home Screen shows the
  picker's art"); the night sky and moon for Night; the
  Lagoon fold on coral for Coral; the ink ring on cream for Paper. `SplashTheme` holds the
  generator's values (Brand/tools/gen_icon.py) and a test reads the generator's file to hold
  them to it; the shapes are `StemGeometry`, the generator's port the intro already used. It
  follows `AppIcons.current`, not the app's Appearance setting.
- **No flash from the launch screen: it stays plain paper, and iOS's own fade carries the
  splash in.** iOS cannot vary the launch screen by alternate icon: `UILaunchScreen` and launch
  storyboards are static (colors and images may follow light and dark, nothing the app chose);
  `UILaunchScreens` picks a screen by the URL scheme that launched the app, not by icon; and
  writing into the system's launch-snapshot cache is undocumented and breaks. So one launch
  screen has to serve four worlds. Showing the default icon's world there would be right for
  Dawn and a flash of the wrong world for Night, Coral and Paper. A neutral base is right for
  all four: the launch screen stays `LaunchBackground` (paper; Deep Lagoon when iOS is dark,
  which is Dawn's dark field's own first color), and the app's first frame is the whole splash.
  iOS does not cut from the launch screen to that frame, it crossfades. Measured on the
  iPhone 17 simulator (iOS 27.2) frame by frame at 60 fps: 14 to 15 frames, about 0.24 s, from
  paper to the full splash, with no frame of anything else (the strip is in the lane's
  captures, `dawn-light-handoff.png`). The splash reads as developing on the paper. The dive
  never starts inside that fade (`splashHandoff`, 0.3 s after the first frame).
  Rejected: our own reveal animation on top (a second fade after the system's, more time for
  nothing), and a per-icon launch screen (not possible).
- **The dive (0.66 s): into the P's counter.** The counter is the ring's window less the part
  the icon's coral fold lies over, a circle with a bite out of its top right. Three things
  happen, each with a reason:
  1. *The dawn clears* (0–0.12 s): the dawn in the window comes a little nearer and fades. The
     mark's window is "a window onto the web"; now it is one, and the app is behind it.
  2. *The window's cut edge turns back* (0.02–0.26 s), underside up: the icon's fold, all the
     way round. The fold line moves 8 pt out from the edge and the paper inside it wraps round
     a small roll (1.8 pt, flattening as the camera closes in) and lies back over the ring,
     showing the paper's underside in the fold's own color (coral; Lagoon blue for Coral). It
     is kept narrow, a third of the ring's band, so the icon's own fold stays the one strong
     accent (design review: a thicker roll read as an inflated tube). Under the fold that is
     already there the edge stays down, and the roll tapers to nothing over thirty-four degrees
     on either side. This is Plain's
     own touch: the brand's one gesture (Brand/identity.md: "its edge folds once as the first
     page loads"), it says the sheet is paper with a back, and the rolled rim is a real lit edge
     that marks the opening against any page, a cream page under the Paper icon included.
  3. *The camera goes through* (0.10–0.66 s): everything scales about the centre of the largest
     circle in the opening until the opening has cleared the screen in every direction
     (`SplashGeometry.clearingScale`, from the opening's reach in 180 directions; about 9x on a
     phone, 11x on the Duo's inner screen), evenly in log scale with an eased exponent, so it
     opens gently, rushes through the edges and lands. The rim, nearer the eye, grows a little
     faster (perspective, eye at 500 pt). The app settles from 1.08x to its size as it is
     uncovered. The sheet's shadow lies in the opening, under its top-left edge only, until
     the hole is half open (no dimming over the whole opening: it read as dirty glass).
  Total from first movement to the app filling the screen: 0.66 s. It starts 0.55 s after the
  process started (`splashMinimumTime`), or 0.3 s after the first frame if that is later.
- **Pteron's techniques, not its effect.** From Pteron's sticker peel
  (`StickerPeelRenderer`): the kit (device, shaders compiled from source, pipelines, textures,
  index buffer) is built once off the main thread from the moment the scene connects; the
  renderer draws its still first frame off the main thread and the main thread presents it in
  the same transaction that hides the Core Animation layers, so the swap is atomic and the
  first GPU frame is the same pixels; a render thread clocked by a `CAMetalDisplayLink`
  (80–120 Hz) draws the rest, so main-thread work while the browser starts cannot stall it;
  4x MSAA and depth in memoryless targets; the mesh is bent in the vertex shader from one
  `vertex_id`-indexed buffer; every frame's target time, lead, CPU encode and GPU time are
  kept and logged at the end (`launch.splashFrames`). From `LaunchHoleDepth`: the hole reads as
  a hole (a shadow inside, lit from the top left). From `LaunchClearing`: the hole's last scale
  comes from its reach in each direction. What is Plain's own: the whole sheet is one mesh (a
  ring of 52 x 161 vertices around the counter, dense where the rim rolls), not a sticker on a
  background; the opening's edge is worked out per pixel from the shapes themselves (the
  window's circle and the fold's two edges), so it is sharp at 11x where a scaled bitmap is
  soft; and the rim is real geometry with a lit front and a colored back.
- **One-time pictures.** The field (256 x 256, stretched; it has no detail), the mark (its box
  and 32 pt of shadow room, at the screen's scale) and the dawn are drawn once with Core
  Graphics off the main thread (`SplashArt`). They depend only on the icon and the screen's
  scale, so they are drawn before any window has a size. The same bitmaps are the layers'
  contents and the GPU's textures. No image file is decoded at launch.
- **The fallback is Core Animation.** If the renderer is not ready 80 ms before the dive
  (`splashRendererLead`), or Metal fails, the dive is a plain iris scheduled whole on the
  render server: the dawn fades, the three layers scale about the pivot with the same zoom
  curve, and a depth bitmap in the opening (shadow and a lit rim, `SplashIrisArt`) stands in
  for the rolled rim. No roll, same timing. The dive never waits for a shader. (Should even the
  iris's own pictures be missing, the splash fades.)
- **The app never waits for the splash.** The browser is built exactly as before, in the same
  turn, and is in the same first frame under the splash; the search field takes focus before
  that frame as it always did. The splash is a second window above it. The first touch ends the splash
  (a 0.12 s fade) and does nothing else: a tap on something that cannot be seen must not act
  on it (it closed the search when it fell on the search sheet's empty space). Later touches
  go through to the app while the splash fades.
  Typing, a link from another app, a rotation or a fold end it too; leaving the foreground
  removes it at once with nothing drawn in the background.
- **The keyboard waits for the dive.** On a search-first launch the field is first responder
  under the splash, but iOS draws the keyboard above every window an app has (checked on the
  simulator: a window at alert level sits under it), so it would lie over the icon's world.
  The field gets an empty input view until 0.6 s into the dive (`splashKeyboardAt`), then the
  keyboard rises as the dive lands; a touch brings it at once
  (`holdLaunchKeyboard`, `releaseLaunchKeyboard`). Focus itself, and so the `launch`
  interval, is unchanged.
- **What the launch numbers mean with a splash.** `launch.firstFrame` is still `main` to the
  first display-link callback after the first window showed, and that frame now has the browser
  and the splash in it: the splash's main-thread work (its window, five layers, the icon read:
  `launch.splashBuild`) is inside the interval and inside the 150/300 ms budget. The first frame
  never waits for the splash's pictures: if they are not drawn when the window is made, that
  launch has no splash (`launch.splash` event "missed"). `launch` still
  ends when the field is first responder. The perf launch tests pass `-PlainSplash`, so the gate
  measures the launch people get. Not in either: the splash's time on screen, which is by
  design and has its own intervals (`launch.splash`, `launch.splashDive`).
- **When it plays:** cold launches from the Home Screen or the switcher, the first run
  included (the dive opens onto the intro). Not on a return from the background, not for a
  second window, and not when a link, a widget, a shortcut, Spotlight or Handoff started the
  app: the page comes first. Reduce Motion: the splash, then a 0.2 s crossfade.
- **No haptic, no sound:** it plays on every cold launch; a tick each time would wear. (The
  first-run launch alone has taps with its fold and dive: "Launch splash: the fold first".)
  **Reversed 2026-12-07:** every splash has the fold and its taps ("Launch splash: the fold on
  every splash"). Still no sound.
- **Not done:** the icon's Liquid Glass lighting (the system adds it to the Home Screen icon;
  the splash is the flat art with its own soft shadows) and the tinted and clear icon
  appearances (the app cannot read which one the Home Screen uses; the splash shows the
  colorway's own art).

## Launch splash: the fold first (2026-12-05)

Owner: "In the intro animation or splash thing, we should have the logo animate the fold before
the zoom in. Do this with no performance cost. I know the intro may take a bit longer, but that's
fine; just keep it minimal while still being able to see the new animation. Also add haptics to
that if you can: the fold being felt, and the zoom in being some sort of build-up of the haptics.
Leave the start-up animation playing as it does now; don't force it anywhere." Numbers in
`FixedChoices` ("Launch splash: the fold first"); code in `FeatureUI/Splash` (`SplashFold`,
`SplashFoldArt`, `SplashHaptics`) and `Soundtrack/HapticCue.swift`.

- **Only the first-run launch.** (Reversed 2026-12-07: every splash folds; "Launch splash: the
  fold on every splash".) The intro is under the splash only on the first run, so that is
  where it folds (`LaunchSplash(firstRun:)`, from the same `IntroGate` read the scene already
  made, now read before the splash). Update intros never play a splash of their own (they come in
  as an ordinary launch's splash ends), so they have no fold. Every other launch is the same code
  path as before: no fold pictures drawn, no layers, no delay, no haptic engine.
- **The motion.** The first frame shows the mark with its corner flat (the ring whole, the cut
  corner cream paper past the crease). Where the dive would have started, the corner turns half
  over about the crease, coral underside up, and lands as the icon's fold: 0.36 s on an even
  ease in and out (0.33, 0, 0.67, 1), the roll round (5 pt) for three quarters of its travel and
  then tightening to the crease, with the intro mark's perspective (eye 1500 canvas units). The
  design review found the intro mark's own curve (0.5, 0, 0.2, 1) put the shape change in a few
  frames, so the roll read as a flap appearing. The fold's contact shadow comes in over the
  turn's last part. 0.1 s later the dive starts exactly as before. Added: 0.46 s.
- **Drawn with Pteron's sticker peel, in the splash's own renderer** (owner, 2026-12-05: "for the
  logo fold, use the same method Pteron uses; it's light, smooth and performant"). Pteron is the
  owner's app (~/pteron, AGPL-3.0, compatible with Plain's AGPL-3.0-only); its
  `StickerPeelShader.swift` is adapted, not linked: the corner is a 48 x 48 vertex mesh over its
  picture; a cylinder rolls from the corner's tip toward the crease; points behind the fold line
  wrap around it and past a half turn lie back over the ring as a straight tail, underside up;
  two passes, the two-sided lit corner (paper in front, coral behind, darker deep in the roll)
  and its shadow on the ring (none in the window, where the dawn is far behind). The roll's
  radius tightens from 5 pt to nothing as the fold line reaches the crease, so the landed tail is
  the icon's fold mirrored over the crease. Plain's renderer draws it (`splashFoldShaderSource`,
  `SplashFoldKit`, `SplashRenderer.encodeFold`) on its own render thread, clocked by its
  `CAMetalDisplayLink`: the main thread does nothing per frame and nothing is allocated per
  frame. The fold's shaders and pictures are compiled and uploaded only on the first-run launch
  (`SplashKit(fold:)`), so the dive's library, pipelines and the normal launch are untouched.
  Under the corner, the splash's own still sheet draws the mark without its fold; the fold's
  baked contact shadow comes in over the turn's last part. Once landed, the renderer draws the
  mark's still frame (the same picture: `SplashFoldTests.theLandedFoldIsTheMark`), and the dive
  follows 0.1 s later as before. To draw the fold, the renderer must be ready
  `splashRendererLead` before the fold starts; it then draws the dive too.
- **Fallback, as Pteron keeps one:** when the renderer is not ready in time or Metal fails, Core
  Animation turns the corner as flat layers on a `CATransformLayer` (pre-drawn pictures, one
  keyframed 3D turn scheduled whole on the render server); the renderer can still take the dive
  once the corner has landed (by `splashRendererLead` before the dive, as on every other launch),
  else Core Animation plays the iris. On a simulator's cold first launch the shaders took 1.4 s to
  compile, so the fold often falls back there; the dive keeps its own later chance. The first frame
  is the Core Animation splash in both cases, and never waits for the fold's pictures (drawn off
  the main thread beside the splash's own): if they are not drawn in time, that launch has no
  fold (`launch.splashFold` event "missed").
- **Haptics.** One crisp tap as the corner lands (0.8 intensity, 0.7 sharpness); through the dive,
  seven taps from its first movement to the opening clearing the screen, closer together (gaps
  0.15 s down to 0.07 s) and rising in strength (0.3 to 1.0) and sharpness (0.3 to 0.9), the last
  and strongest as the zoom completes; then nothing until the intro's mark lands with its own
  tap. Transients only: never a buzz. Both cues keep the haptic music's spacing (60 ms) and duty
  (20 % of 20 s) limits. They are scheduled on the animations' own clock: the fold's start and
  the dive's actual start (`CACurrentMediaTime`, the host clock), mapped to the haptic engine's
  clock as the companion maps it, and a tap whose moment has passed is dropped, never played late.
- **Core Haptics here, against "No Core Haptics" for the UI.** That rule is about UI feedback on
  every launch and every gesture. This is the intro's haptic music's territory: once per install,
  on a figure no generator can play. It follows the music's rules exactly: the intro's one
  glyph (its remembered choice; off means none), a Taptic Engine, not Low Power Mode, not a hot
  phone, not while another app's audio plays, and none in isolated test runs. Its engine is set
  up as the companion's (haptics only, no audio session), started off the main thread as the
  fold is scheduled (0.3 s or more before the first tap), and released 0.3 s after the last tap,
  or at once when a touch, a link or the app leaving ends the splash.
- **Reduce Motion:** no fold, no taps; the folded mark and the crossfade, as before.
- **Measured (simulator, 2026-12-05).** Normal launch, A/B against the branch point on macdesk
  (5 rounds): first frame 730.5 vs 737.3 ms median (+0.4 ms mean, same), field focused 317.5 vs
  317.5 ms (same). The fold on the GPU: CPU encode p50 0.07 ms (max 0.8), GPU p50 0.12 ms, no
  frame late. Time Profiler over the 0.36 s fold: 0 and 6 main-thread samples in two traces
  (1 kHz), none in the splash's code; the fold runs on the renderer's own thread.

## Launch splash: the fold on every splash (2026-12-07)

Owner: "the splash screen for the onboarding does the mesh fold and haptic but the regular one
doesn't. All should do this." Then: "cold launched only like it is now, but when it does show,
the fold and haptic should be added." This reverses "the fold first"'s "only the first-run
launch" and "through the P"'s "no haptic". Code: `SplashPlan` in `FeatureUI/Splash/LaunchSplash.swift`;
`FixedChoices.splashFolds` and `splashHaptics`.

- **When a splash shows is unchanged** (`SplashGate`): cold launches from the Home Screen or the
  switcher only; none on a return from the background, a second window, or a launch by a link,
  a widget, a shortcut, Spotlight or Handoff.
- **What it plays, every time:** the corner turns over (0.36 s, a tap as it lands), a 0.1 s
  beat, then the dive with its build-up of taps, as on the first run. The corner starts turning
  0.2 s after the first frame (`splashFoldHandoff`: iOS's fade from the launch screen is over by
  then), not at the dive's 0.3 s, and `splashMinimumTime` counts the turn, since the mark is on
  screen through it (`SplashPlan.stillHold`; the design review found 0.3 s of still mark before
  the turn read as waiting). So the dive, and a search-first launch's keyboard with it (it rises
  as the dive lands: iOS draws the keyboard above the splash's window), come about 0.3 s later
  than without the fold, not 0.46 s. The first run gets the same, shorter hold.
  Nothing waits for that: the app is whole and interactive underneath from its first frame,
  and a touch or typing ends the splash, fold included, at once (a 0.12 s fade), the keyboard
  rising with it.
- **The first frame never waits on a normal launch.** The fold's pictures are drawn off the
  main thread beside the splash's own as the scene connects; the browser's build takes longer.
  If they are not drawn by the first frame, that launch dives without the fold (event
  `launch.splashFold` "missed"; the dive's taps still play). The 0.35 s wait
  (`splashFirstRunWait`) stays on the first run only, where the intro is up too soon for them.
- **Haptics follow the existing rules** (`HapticCuePlayer`): the music glyph (on at every launch;
  off in a run means none), a Taptic Engine, not Low Power Mode, not a hot phone, not while
  another app's audio plays, none in isolated test runs; iOS's own System Haptics setting does
  what it does to Core Haptics. The engine starts off the main thread when the fold is scheduled
  (0.3 s or more before the first tap) and is released 0.3 s after the last tap or at once when
  the splash is cut short. Making the player reads `Soundtrack.shared.music` on the main thread
  after the first frame (`launch.splashBuild` "haptics").
- **Reduce Motion:** no fold, no taps, nothing waits: the folded mark and the 0.2 s crossfade.
- **The update intro** still comes in as the splash ends (update-intro §3.4); a touch during the
  fold is a touch during the splash.
- **Report:** in an isolated run the `plainLaunchSplash` value now says who drew the fold
  ("fold gpu", "fold ca") or "fold missed", "cut short" when a touch ended it before the dive,
  and the main thread's time in the splash's own steps.
- **docs/ui-motion.md.** The fold's tap plays once, on the frame the corner lands (§4.5, "on the
  frame it lands"); the splash keeps its own choreography, as the intro's does (§3), and its
  Reduce Motion fade is `Motion.crossfadeDuration`. One difference, kept on purpose: §1.5 says
  haptics stay under Reduce Motion, but these taps are the motion's own felt figure (the haptic
  music's territory, not UI feedback), so with no fold and no dive there are none (lead's brief,
  2026-12-07, and the first run's rule since 2026-12-05).
- **The dive never waits for the fold's shaders.** The kit builds the dive's part first; when the
  fold's pictures missed the first frame it skips the fold's part (`SplashKit(wantsFold:)`), so a
  launch without the fold has the dive's renderer as soon as before (Codex review).
- **Measured (simulator, 2026-12-07).** Launch signposts, this branch against `messages`
  855ef85d (Release, iPhone Duo closed, two interleaved rounds of five): first frame 677 vs 713
  ms median, search field focused 307.5 vs 314.5 ms, first frame with the last tab 453.5 vs 458
  ms: the same within noise. The splash's own main-thread time (iPhone 17, from the report):
  its first frame 1.7 to 4.0 ms with the fold's layers, the haptic player 0.1 to 1.6 ms after
  the first frame, choosing the GPU fold (with the swap) 1.2 ms, Core Animation's fold set up
  once in 5 to 8 ms while the mark is still, 80 ms before it turns. On the GPU the fold and dive
  encode in 0.07 ms (p50) and draw in 0.13 ms, no frame done after its due time; every normal
  launch in the UI tests folded on the GPU. Frame strips: iPhone 17 and the Duo's inner screen,
  light and dark.

## Duo inner screen: the sidebar, in both orientations (2026-11-27)

Owner, on the Duo: "The Duo inner screen sidebars need some love and proper design, and I think we
can use web favicons instead of URL initials [...] more elegant and premium, with proper
transition animations. Right now in portrait the sidebar disappears."

- **Looked at:** Safari 27.3's Vertical Tabs (a left strip, icons by default, dragged wider for
  titles; reviewers: "icon-only tabs are hard to tell apart", `docs/research/safari-duo.md`),
  iPadOS Safari's sidebar (a list of titled rows with close buttons, a button to show and hide
  it, costs width) and Arc's (favicon tiles on top, titled rows, the tab on screen a lifted
  card, New Tab as the first row, the page a card beside it).
- **Chosen: one column, two widths.** A 52 pt rail of site icons on 32 pt tiles; the same rows
  at 260 pt show the title and a close button. Top to bottom: New Tab on the top bar's row
  (Lagoon plus on a tinted tile; a long press offers New Private Tab), the tabs, private tabs
  under a hand, and Show Titles at the bottom edge, clear of the home indicator. Every tile
  stands in one column and every label starts on one line, so the rail is the left 52 pt of
  the wide list and nothing rearranges between them. Paper, a hairline to the page, no glass:
  the column is docked beside the page, and glass is for what floats (ui-reference).
- **Three ways to widen, one way each to close and add:** drag the sidebar sideways (it follows
  the finger, as before), tap Show Titles (Hide Titles when wide), or ask for the tab's menu.
  Safari's drag alone is not discoverable; the bottom row is the "clear control". Close is the
  row's button when titles show, the tab's menu and VoiceOver's action in the rail. No pin
  control: nothing in the app pins a tab yet (state-rules, gap 21), so the rail draws none.
- **The tab on screen is Lagoon:** a tinted card (`Palette.pressed`) ringed in
  `Palette.accentOnGlass`, around the tile in the rail and across the row when wide. A split's
  other pane keeps its quiet outline. The mark's width follows the sidebar's edge, so the clip
  never cuts it; choosing another tab fades the mark out there and in here (`Motion.quick`),
  nothing slides.
- **Portrait keeps the sidebar.** It used to fall back to the strip there: 669 − 52 = 617 pt of
  page, under the 640 pt side-tabs minimum. The rail now docks down to a 600 pt page
  (`FixedChoices.sidebarRailMinimumPageWidth`): 617 pt is still a desktop-width page, and Left
  or Right means the same thing after a rotation, which is what the setting promises. Expanded
  cannot dock there (409 pt of page), and the top bar cannot shrink beside it (409 pt less the
  status corner leaves no address), so in portrait it opens as a drawer over the page and the
  bar's leading end, with a shadow, above the chrome so its rows take the touches
  (`DuoLayout.expandedSidebarCoversChrome`, `FixedChoices.topBarMinimumLane` 520 pt). A tab
  picked, a touch on the page or the address field closes it. The page and the bar keep their
  frames under it. Landscape docks Expanded (691 pt of page). Not chosen: the strip in portrait
  (the complaint), a floating rail over the page (covers the page's own edge), no Expanded in
  portrait (titles would need a rotation).
- **Motion** (rows of the motion table added in docs/plan.md): the widths spring with
  `Motion.sidebarSettle` (0.35 s, bounce only after a flick) and follow a finger 1:1; the
  titles fade in over the first half of the way and the mark stretches with the edge, both
  inside the same spring. Rows are laid out once at 260 pt and clipped, so a resize lays no row
  out again; the page gets its new frame once, inside the spring. A tab opening or closing is
  the list's own insert and delete; an icon that arrives after its row fades in over the letter
  (0.2 s), and one already in memory is there with the row. A rotation or an unfold is the
  system's bounds change: the rail is in the same place before and after. Reduce Motion: the
  width change is a crossfade of the whole view, the mark and the icon appear without a fade.
- **Perf:** rows scrolling in assign a ready bitmap (`SiteIconView`), never read or decode; the
  drawer changes no frame but its own. Measured on the simulator, 50 tabs at 4000 pt/s in 120 Hz
  steps: see `docs/perf-log.md` notes and `SideTabsViewTests`.

## Site icons (2026-11-27)

Tabs showed the first letter of their host. They show the site's own icon now, everywhere tabs
are listed: the sidebar, the strip and the switcher's cards. The favorites above the keyboard
show theirs too, on their disc, once the site has been visited.

- **Fetched once per site** (`WebEngine/FaviconService`). When a main-frame load finishes, a
  dictionary lookup decides: a site seen this launch costs nothing. Otherwise the profile's
  database is asked; an icon stored within 14 days ends it. Else the page is asked once for its
  `<link rel="icon">` and `apple-touch-icon` links (one `callAsyncJavaScript` in the engine's
  content world; nothing is injected into pages), the best is downloaded, and `/favicon.ico` is
  the last try. Best is the smallest that is at least 60 px (20 pt at 3x), then the touch icon,
  then smaller ones; at most four tries, 768 KB and 8 s each. A site with no icon is asked
  again after a day. SVG icons are skipped (ImageIO draws none), and an HTTPS page's icon must
  be HTTPS.
- **Off the main thread:** the download (an ephemeral `URLSession` with no cookies, no cache
  and no credentials, so the request says nothing about the person), the scaling to at most
  96 px and PNG encoding (ImageIO), the database, and every decode. The main thread asks the
  page and assigns bitmaps. Signposts: `favicon.fetch`, `favicon.decode`.
- **Decoded at the size shown.** A view asks for its own pixel size (`iconSide × displayScale`);
  the service decodes with ImageIO's thumbnail path into a bitmap of exactly that size and
  keeps it in an `NSCache` (4 MB, about 300 icons; dropped on a memory warning). Rows asking
  for the same icon share one decode.
- **Stored per profile.** Each profile's icons live in that profile's own database (the
  `favicon` table every profile database has, keyed by host), so one profile's list of visited
  sites never shows in another's file, Clear History and Data clears them all, and deleting a
  profile deletes its icons with its history. Maintenance drops icons not refreshed in 90 days.
- **Private tabs: memory only**, at most 64 sites, in a cache of their own, gone when the last
  private tab closes. Nothing of a private tab reaches a database, and a regular tab's row
  never shows an icon only a private tab fetched.
- **(Replaced 2026-12-01 by "Site icons in their own shape": no tile.) The tile.** Every tab has the same lifted tile whatever its icon, so a rail of mixed icons
  keeps one rhythm. The icon's pixels decide the tile once, off the main thread: an opaque icon
  or a colorful shape sits on the surface color; one dark shape on a clear ground (a black
  logo) keeps a light tile at night, one light shape a dark tile by day
  (`SiteIconStyle`, `Palette.iconTileForDarkMark`). The switcher's cards have no tile, so there
  the shape comes drawn on a light rounded one. Sites without an icon keep their letter, now in
  New York on the same tile.
- **Not chosen:** a favicon service on a server (a third party would learn every site), WebKit's
  private icon database, `LPMetadataProvider` (a second full page load per site), an injected
  user script on every page (work on every page for something needed once per site).
- **Not built here:** icons in the widgets (they read a shared file the app writes; polish
  backlog). A favorite never visited since this build keeps its letter until it is.


## Duo inner screen: one tab shows no tab list; every tab is its own plate (2026-11-27)

Owner, on the public beta: "if I have one tab, the whole bar shows, and this looks weird [...]
Arc doesn't do this at all, so we can't copy it." And: "Non-selected tabs on the Duo don't look
like separate things; they're just part of the whole bar."

- **Looked at:** Safari (iPadOS and macOS, and 27.3's vertical tabs) hides its tab bar with one
  tab unless told to always show it; Chrome on iPad always shows its strip, one tab stretched
  across a bar that says nothing; Orion follows Safari; Arc's desktop sidebar always shows, but
  it is also where the address, the spaces and the pinned sites live, so it is never a list of
  one thing.
- **Chosen: the list earns its place from the second tab,** for the strip (already so) and now
  the sidebar too (`DuoLayout.showsSidebar`). Plain's top bar holds the address and the
  buttons, so with one tab the sidebar would be a column for one tile and a plus. The page gets
  the whole width; the Tabs button opens the switcher, as it does for one tab everywhere; New Tab
  is in the tabs menu, in More, and typing in the address opens one.
- **Not chosen: keeping a compact New Tab affordance in the rail's place.** A 52 pt column for
  one button costs the page as much as the rail and reads as a list that failed to load.
- **The motion makes it read as meant.** The second tab brings the list in from its edge
  (`animateTabListPresence`): the strip drops from under the bar, the sidebar slides from the
  side, in the sidebar's own spring (0.35 s, no bounce), and the page takes its new frame once,
  inside it. The list is built at its resting frame and only its transform and opacity move;
  leaving, a picture of it goes back the same way while the layout is already the one-tab
  layout. Reduce Motion: a 0.2 s crossfade. Signpost: `tabList.presence`.
- **The sidebar's state is kept:** Rail or Expanded (and Hidden by the Tabs button) come back as
  they were with the second tab.
- **Plates:** each tab in the strip is a 30 pt plate, 6 pt of glass between two: not on screen,
  a veil of the card's color with a hairline (`Palette.tabPlate`, `tabPlateEdge`; a private tab
  on `privateTabPlate`) and a secondary title; on screen, the solid card with the Lagoon ring
  and a semibold title. Safari's iPad tab bar and Chrome's tab shapes do the same job; the
  veil keeps Plain's glass showing through, and the hairline keeps the edge over a white page
  or a black one. The sidebar's titled rows get the same plate, faded in with the titles; in the
  rail the tile is the shape, and a second box around it would be noise.
- **The strip brings the tab on screen into view** when a restored session arrives after its
  first layout (seen on the real inner screen: twenty tabs, the twentieth on screen, the strip
  resting on the first).
- **(Replaced 2026-11-30 by "Tabs on the bar": the row spans its lane.) The strip is as wide as its tabs** (owner: "The whole bar should grow with the number of tabs
  it has when there are two or more"). Each tab rests at 180 pt
  (`FixedChoices.tabStripRestingItemWidth`), so two tabs are a 422 pt bar, and New Tab rides its
  end; it reaches the lane at five tabs in landscape and four in portrait, then the tabs share
  the lane down to 140 pt, then scroll (as before). **From the leading edge, not centered under
  the address:** centered, every tab would move each time one opens or closes; from the edge a
  tab keeps its place and only the bar's end moves, as Safari's and Chrome's tab bars do. The
  bar's width changes in one spring (the sidebar's, 0.35 s, no bounce): one layout pass, the
  frame interpolated by the system. A stretch by transform was not used: it would bend the
  capsule's ends and the tabs with it.
- **The strip starts 10 pt under the status items** (`FixedChoices.tabStripStatusGap`; owner:
  "The tabs bar should be below the status indicators; right now it's slightly under them").
  The items end at 69 pt, and their backing reaches about 6 pt further, so at 74 the strip's
  top edge slid under it. Now 80 pt in both orientations (`TopChromeGeometry.stripTop`: 10 pt
  under the row the items sit on); the page's first line moves from 112 to 118. A corner that already runs down to the safe area's
  top keeps the row's 4 pt. Leaving with the bar, the strip keeps 4 pt from the items.
  `DuoInnerStatusRowTests.theStripStartsBelowTheStatusItemsWithAGap` holds the device's numbers.
- **Clarity audit, inner screen:** the top bar's trailing capsule holds only the buttons that
  show, packed toward More (the start screen showed 132 pt of glass around More alone); More
  never moves, as Back never does in the leading capsule. A pill too narrow for "Not Secure —
  host" (portrait with the side pane open read "…ure — localhost") shows the warning as its
  symbol and the host whole. A tab in the rail shows its site's icon; a site without one (a
  local test page) keeps its letter on the same tile.
- **Code review, round 3** (Codex): a split is offered only where it fits beside the rail the
  second tab brings (`DuoLayout.splitAvailable` counts the rail whenever Left or Right is in
  effect); the Tabs button's rules are read again when the sidebar comes or goes; a tab list on
  its way out is a picture owned by the shell, ended by the next change, a rotation or a fold,
  and taken from what is on screen when the change interrupts an entrance; under Reduce Motion
  the list is there or gone inside one crossfade; the strip's width follows its tabs off screen
  too; only the top bar packs its trailing capsule (a phone's one bottom row keeps its slots),
  and only the top bar's pill shortens "Not Secure".
- **Haptics for the tab lists** (app-wide plan): Show Titles keeps its tick; a drag on the sidebar
  ticks once as the titles come in and once as they go, with a band between
  (`FixedChoices.sidebarTitlesTick`: in past 0.6 of the way, out under 0.4) so the edge never
  chatters; a tab dragged to reorder in the strip or the sidebar ticks at each new place and
  lands with `.drop`. Neither list applies a snapshot inside the reorder handler (a crash on
  TestFlight in the strip): the reload runs once the reorder is committed.
- **Design review, round 2** (Codex, on captures of the real inner screen): a private tab in the
  strip carries a small hand before its title (the strip has no "Private" header, and the tab
  on screen is a white card like any other); VoiceOver reads "Private" first. Left for the
  backlog: a more solid card for the tab on screen, the private strip's glass tint over a
  saturated page, and a clipped first plate where five tabs overflow in portrait.
- **Rows are touched on their tile.** A sidebar row is as wide as the titled sidebar and clipped
  by the rail, so its middle lies under the page: VoiceOver, Switch Control and UI tests
  activated the page instead (found by `DuoTests` on the real inner screen). Each row's
  `accessibilityActivationPoint` is its tile's middle.
- **Measured** (simulator, 50 tabs, 4,000 pt/s in 120 Hz steps, `SideTabsViewTests`): the rail
  costs 1.0 to 2.2 ms of main-thread work per frame at the 95th percentile and the strip 0.9 to
  2.0 ms, against the 8.3 ms a 120 Hz frame has; no site icon is read on the main thread while
  scrolling. The longest single step was 2 to 6 ms on a quiet host and 42 to 64 ms once in a run
  on a loaded one (the host, not the list: it moved between the rail and the strip from run to
  run). To confirm on the device with Instruments.


## Search sheet: the pill grows into it (2026-11-27)

Owner, on TestFlight: "I don't like the way the address bar expands out. Really look at what Arc
does. It's not even clear how I dismiss the one you implemented. I like how the bar/text field
ends up at the top, and I like how the transition grows into the expanded thing. And also the
options on the text field and the sizing of the text field." The field rests at the bottom as
before; expanded, it goes to the top. Arc Search's expand was read frame by frame from the owner's
recording; the spec, the frames, the transition table and the reasons are in
docs/research/arc-address-expand.md. This supersedes the layout in "Address focus and the page
sheet" (the field above the keyboard, rows hanging over it, a paper veil): the two intents, the
rows' content and the copied-link rules there stand.

**What changed.**

- **One sheet, one motion.** A tap grows the pill into a paper card over the dimmed, still sharp
  page: the pill rides up to the card's top (18.7% down the screen, Arc's place) and is the field;
  rows run top down under it; the card runs to the bottom edge behind the keyboard. One progress
  value (0 rest, 1 open) on `SpringDriver` with `Motion.searchSheet` (0.28 s, no bounce: Arc's
  move measured at 90% in ~170 ms, no overshoot). The open layout is made once, before the first
  frame; frames set transforms and opacities only. Closing is the same motion backwards, and the
  resting constraints come back at progress 0, where the motion left the pill.
- **The field no longer follows the keyboard.** `keyboardLayoutGuide` only bounds the rows now
  (whole rows only, as before, cut at the keyboard instead of the top).
- **Rows top down.** Favorites sit between the field and the rows while the field is empty;
  Browse for Me's row is the first place under the field while typing; the best suggestion is the
  first row. The paper "plate" behind the rows is gone: the card is the surface.
- **The veil is a dim.** `FrostView` was 70% paper over the whole page; it is now a light dim
  (`Palette.sheetScrim`), because the card carries the content and the page above it should stay
  readable as the place to go back to.
- **The way out.** The handle at the card's top (tap, or the swipe it marks), an interactive swipe
  down on the card or the field, a tap on the dimmed page; Cancel beside the field under a top
  bar. Why the handle and not Cancel on phones: research note §4.
- **Under a top bar (Duo inner).** The pill stays in the bar's row and widens into the field (up
  to `FixedChoices.topBarPillMaxWidth`, with Cancel's room kept beside it; the bar's buttons fade,
  so it need not stay between them); the card grows down from it (a clip whose height follows the
  progress; its content is pinned to the top and never lays out). Before, the pill left the bar
  for the keyboard and came back, a jump across the screen.
- **The motion shows all of itself.** `SpringDriver.animate(fromFirstFrame:)`: the spring's clock
  starts at the first frame after the tap and a late frame moves it on by 1/30 s at most, so the
  keyboard's start (a stall of several frames on the main thread) stretches the motion a little
  instead of cutting to its end.
- **Hardware keyboard.** Command-L opens the sheet; Escape or Command-period closes it.
- **Field options.** Microphone (on-device dictation, `FieldDictation`; Speech and the microphone
  are asked for on the first tap; `NSSpeechRecognitionUsageDescription` added) and Browse for Me
  (arms Return) in the empty field; the system clear button once typed; Copy as before.
  `FixedChoices.dictationQuietEnd` = 2 s.

**Considered and not taken.**

- *A Cancel button beside the field on phones.* Clear, but it narrows the field the owner asked to
  keep at Arc's size, and puts a second control beside the field's own ×.
- *Animating constraints inside the keyboard's animation (as before).* The keyboard's curve is not
  Arc's move, it cannot be caught mid-flight, and it lays out every frame.
- *Masking a full-screen surface from the pill's outline to the card.* A mask over a blur costs an
  offscreen pass per frame; a translation costs nothing, and the card below the pill's row is
  hidden by its own opacity ramp for the first frames.
- *Moving the field on the inner screen.* It is already at the top; moving it anywhere would be
  the jump the owner objected to.
- *Server dictation.* Never: speech stays on the phone or the microphone is not offered.

**Costs.** Closing lays the root view out twice more at its start (once resting, once open) to
read where the pill will rest; both passes run in the same turn and nothing is shown between
them. The card is a blur under the keyboard for as long as the sheet is open (one more blurred
surface than before; the paper veil had none).

**Checked (simulators, 2026-11-27).** Captures read for each; the UI tests in
`PlainUITests/SearchSheetTests.swift`.

- Duo outer (466×678), dark and light: rest, first frames, open, typing, armed, closed, page
  sheet, edit address. 60 fps strips of the open and the close beside Arc's (research note §5).
  `SearchSheetTests` 9 of 9, `AddressFocusTests` 6 of 6, and the suggestion, state-rule, summary
  and feature-sheet tests that touch the sheet.
- iPhone 17e (390×844), light and dark: portrait, landscape (the sheet starts under the safe
  area), a rotation while open (lays out again, then closes to the resting pill), Dynamic Type
  at accessibility XL and at XXXL, Reduce Motion (a crossfade, no movement; 9 of 9).
- iPhone 18 Pro Max, light and dark: 10 of 10.
- Duo inner, the real inner screen (Device Hub), dark, with the status corner: landscape
  stills (the field widens in its row and stops short of the clock, Cancel beside it, the card
  grows down, the page dimmed on both sides, a tap opens and Cancel closes to the resting bar),
  `SearchSheetTests` 7 of 10 (the three swipe tests skip: a top bar's sheet has no swipe),
  split panes and the side pane, portrait, book pose, and a fold while open: inner, closed (the
  outer screen's sheet with its handle), book pose, open again, rotated, each laid out again,
  then closed to the resting bar. Also the simulator's resizable window (951×669, 669×951,
  475×669) driven from the keyboard, light and dark.
- After the merge with dev's one-row bar for a phone on its side: rest, open, typing and closed
  on the iPhone 17e in landscape.
- `urlBar.ready`, simulator, Debug: 501–570 ms after the first run (863 ms cold); the device
  gate decides.

**Known.** `LaunchTests.testLongAwayOpensSearchOverTheLastTab` reads the first screenshot; on a
loaded host the launch picture is sometimes not decoded by then (it fades in a moment later, as
designed) and the test fails. Command-L depends on the browser being in the responder chain; in
UI test runs it missed two opens right after a page load. XCUITest's Escape never reached the
field in the simulator, so Escape is unverified there; Command-period closes.

## A close button on every tab card (2026-11-27)

The owner asked for a close button besides the swipe. Each card gets a × in its title row's trailing corner: a 24 pt plate inside a 44 pt target, drawn without a glass view (one per card would cost every scroll frame). It calls the card's existing close hook, so the motion, haptic, signpost and Reopen toast are the swipe's own. It lives in the card's body, outside the masked title row, so the mask never clips it; it sits at the edge of the part of the card that shows, so the focused cascade card (the next card over its trailing 22%) keeps one, and a card covered by more than half hides it. The gallery's scroll view cancels touches on it, so a sideways drag that starts on the × still scrolls.

## Haptics: abundant yet purposeful (2026-11-27)

The owner asked for haptics "everywhere it makes sense to show the user a confirmation or a
denial", at the app's level of feel. The research, the language and the inventory of 207
interactions are in docs/research/haptics.md; the rules are in docs/ui-reference.md, "Haptics".

- **One enum, eight kinds, view-attached generators.** `Haptic` (DesignSystem) keeps its names
  and adds `drop` (rigid 0.6, a dragged item landing) and `failed`. Generators are made with
  `init(view:)` / `init(style:view:)` on the window that plays them (the view-less initializers
  are deprecated), one set per window, made on first use and let go with the window. A point can
  be passed for Apple Pencil Pro and haptic trackpads. `Haptic.x.play()` with no arguments still
  works.
- **`threshold` is a medium impact at 0.7, not rigid.** Rigid read as a click; a gesture crossing
  into a new outcome is a firmer, rounder moment, and rigid now means a drop.
- **`failed` is the notification warning, never error.** Error's three hits read as an alarm;
  Plain's failures are recoverable and always say why with Try Again.
- **A 60 ms throttle, first wins** (`FixedChoices.hapticMinimumGap`). Two calls that close are one
  event, and the first is the one in sync with the picture. `nothingThere` keeps its own 1 s gap.
- **Gates:** nothing plays inside `Haptic.withoutFeedback` (key commands) or while the app is not
  active (an outcome plays with its toast). Each play emits the `haptic` signpost, so Instruments
  shows it on the motion's timeline. `prepare()` goes through once until the next fire.
- **`ThresholdLatch`** writes the both-ways rule once: `threshold` crossing in, `selection` back
  out past 10 pt of hysteresis, fed with what is on screen after the transform. The bar swipe,
  the New Tab card, the swipe up into the gallery and a card's close line use it. A release
  plays at the spring's start, never at its completion.
- **A download's start tap waits 150 ms** (`FixedChoices.hapticDownloadStartDelay`) and plays only
  while the download still runs. On the simulator a small file finished 5 ms after it started, so
  the 60 ms throttle kept the tap and dropped the success the user was waiting for. The start has
  nothing on screen to sync with; the success plays with its toast.
- **No `.sensoryFeedback` in SwiftUI.** It can't be throttled, recorded or tied to a window, and it
  would split the vocabulary; FeatureUI calls `Haptic` from its actions.
- **No Core Haptics.** No surface is better with a custom pattern: a continuous charge-up on a
  pull would be a haptic during a scroll, and the launch splash plays every cold launch. It
  would cost engine start latency, audio-session interplay with page media and reset handling.
- **No capability gate.** Generators are silent without a Taptic Engine and cost nothing; gating
  on `CHHapticEngine` would also silence Apple Pencil Pro and haptic trackpads on iPad.
- **Tests:** `-PlainHapticLog` (isolated runs only) records every play on a hidden element the UI
  tests read (HapticsTests), and unit tests use `Haptic.recorder`. The perf gate never passes it,
  so the recorder stays nil there.

## New Tab in the bar, in Share's slot (2026-11-27)

- **Partly reversed 2026-11-29 (owner's choice; below, "The phone bar is one row"):** the "+" stays
  in the Duo's vertical bar and top bar. The phone bar no longer has it.

Owner: "a quick way to open a new tab instead of having to open the tab switcher. But I don't want
to overload the interface." Research, options and the Codex review: docs/research/new-tab.md.

- **Chosen: the bar's Share slot is New Tab ("+")** on every layout: Back, Forward, Tabs, New Tab,
  More (phone bar, landscape row, the Duo's vertical bar, the inner screen's trailing capsule).
  Share was the bar's one duplicate (the page sheet's last tile). Safari 26's default layout and
  Chrome keep Share out of the bar; Chrome, Firefox and Brave put "+" in it. The bar stays at five
  (Hoober: more than four or five items on a phone bar is trouble), with Tabs still in the
  middle. Cost: Share is two taps (More, Share) instead of one.
- **Same predicate as Share had** (`ControlRules.newTab`: shown on every page, hidden on Start),
  so the bar's shape, the start screen's beside-the-pill bar and the vertical bar's packing are
  unchanged.
- **Tap: the kind on screen; long press: the other kind.** As the swipe past the last tab, a
  private page's "+" stays private. No haptic on the tap (the haptics plan's rule 1).
- **A stray "+" costs nothing.** Closing an untouched New Tab's search sheet by hand (a swipe down, a tap on the
  page, the grabber, Cancel, Escape) goes back to the page it came from; the empty tab drops
  (principle 7). Only that close, only with an empty field, only in the same pane, never from the gallery. Any load
  or other end of editing settles the new tab (`NewTabReturn`, `dismissSearchSheet`, `returnFromUntouchedNewTab`).
- **One New Tab button:** the strip's "+" on the inner screen is gone (the bar's sits right above
  it, and with one tab there was no strip, so no "+"); the sidebar's New Tab shows only while the
  bar has none.
- **Settings stays in the page sheet.** It never had a bar slot, so moving it frees nothing.
- **The New Tab card's haptics follow the haptics plan:** `threshold` at 80 pt, a tick back under
  70 pt, a silent commit; it commits only armed and only on a finger let go (a cancelled touch
  used to be able to commit an armed card).
- **Perf:** no launch work (the button is built with the other four), nothing per frame. The tap
  runs the existing `openNewTab`, so `newTabMs` measures it; the perf test now taps "+".

## Private mode you can't miss (2026-11-27)

Owner, on TestFlight: "It's a bit confusing how to turn off private mode, and it's also hard to
tell when you are in it and when you're not." And: don't change the design drastically; Arc is
confusing here too. Research: docs/research/private-mode.md (Safari, Chrome, Firefox, NN/g on
modes: two visual cues, named modes, a labelled exit).

- **Two cues on the pill, wherever it is** (bottom on phones and the Duo's outer screen, the top
  bar on the inner screen): the glass turns a deep dusk violet in light and dark alike
  (`Palette.privateGlassTint`, drawn with the dark style so text and glyphs are light; white text
  above 10:1), and the private mark (`hand.raised.fill`, `Palette.privateAccent`) leads the host
  and the field, with the word "Private" before the host on a page ("✋ Private  apple.com";
  design review: the mark alone asked people to guess; not over the placeholder, which the empty
  private tab's own screen explains). The buttons' glass and the toast follow. Was a lilac tint
  that read as Paper in light mode. Violet, not Safari's black: a dark page or the dark app never
  looks private. The mark and word are the pill's content, like "Not Secure —", not a badge:
  nothing is added over the page. A long host loses its middle, never the mark.
- **The glass is told it is dark.** Liquid Glass picks light or dark content from what is
  behind it, so over a white page it drew dark text and glyphs on the violet. The effect views
  get `overrideUserInterfaceStyle = .dark`, the pill's text is resolved for dark, and the bar's
  glyphs are white (dimmed 45% when disabled) while private.
- **The keyboard** is dark in a private tab, and the field also predicts, rewrites and
  grammar-checks nothing (it never corrected or spell-checked). iOS has no "don't learn" flag, so
  Plain claims nothing about learning. Page fields are WebKit's: no public control.
- **The start screen of an empty private tab** is drawn dark on the private dusk with the
  night's violet glow, "Private" with the mark as its title over "Plain keeps no history of
  private tabs." (was "A private tab: Plain keeps no history of it.", which the title now says),
  and its shortcut back reads **"Leave
  Private"** (`hand.raised.slash`; was "New Tab", then "Regular Tab" from the shell polish lane, UX audit item 26: it turns this tab regular, and "Regular" is a word no other control says; the identifier stays `start.regularTab`).
  More's top item reads the same there. The status bar is light over it.
- **The switcher's control is "Private | Tabs"** (`GalleryModeSwitch`), in the bar where the hand
  glyph was: two named sides, Private leading as in Safari, each with its count ("Private 2",
  "Tabs 3"; no number at zero). The shown side sits on a filled capsule: violet for Private, warm
  light for Tabs, so the mode reads at a glance and the way back is the other word, one tap.
  Tapping the shown side does nothing. It drops the numbers before the bar would outgrow the
  screen (Duo outer screen, large text), never the words; its text stops at Extra Large, with the
  Large Content Viewer past it. Private cards carry the mark in every list.
- **Close All Private Tabs** is in the switcher's More menu whenever the private list has a card
  (the regular list keeps its two-card rule), and in the tabs menu on a private page with
  another private page open. Its confirmation counts them; nothing comes back. Afterwards the
  switcher moves to the regular list (never an empty switcher; the switch lands on Tabs), and
  the tabs menu shows the regular tab seen last, else the search field.
- **The change of mode is one quick material change**, no new motion: the chrome's tint and
  style change in `Motion.quick`; the switcher's cards, backdrop and switch cross-fade as the
  private toggle did. Nothing is laid out again on a mode change besides the pill's text and,
  when a count gains a digit, the switch's width.
- **Profiles:** private is one mode for every profile, as before. "Tabs" counts the shown
  profile's tabs; the profile switcher still hides over the private list.
- **Relaunch:** private tabs are never kept, so the app always comes back out of private.
- **Not now:** a Face ID lock for private tabs and closing them on leaving the app (Safari,
  Firefox). Both add a setting or change behaviour the owner didn't ask for
  (docs/polish-backlog.md).
- **Design review calls not taken:** "Private | Regular" instead of "Private | Tabs" (Safari's
  words are Private and Tabs, and "regular" is jargon nobody else in the app says); a private
  colour for the focused search sheet (it belongs to the search-bar lane; the field there is
  violet with the mark, over a dark keyboard, and the row above it says private tabs keep no
  history; in the polish backlog).

## Perf pass 2: what moved off the first frame, and what stays (2026-11-27)

Owner: "We need to meet our performance goals ... performance is the top priority." Measurements
and their limits: docs/research/perf-pass-2.md.

- **Made on first use, never in the launch's first frame:** the web view pool's base
  configuration and Personal's website data store (WebKit's preferences, the store; the warm-up
  after the first frame makes them), the on-device model's handle (`SystemLanguageModel` reads
  the device's eligibility, about 5 ms), and the page state view (most launches never show it;
  it is made the first time a page can't show). Nothing changes on screen.
- **A keystroke's database read starts inside the keystroke** (`Task.immediate`), not after
  UIKit has finished with it. The read is still off the main thread; only the rows' arrival
  waits for the main thread. Measured: our own work in a keystroke is about 0.7 ms of 3.5; the
  rest is the main thread finishing UIKit's handling of the keystroke.
- **The launch focus stays before the first frame.** Focusing the field one frame later while
  the splash holds the keyboard (invisible: the splash covers the screen) cut
  `launch.firstFrame` by 19% on the simulator but made `launch` (the field focused) 25% later:
  it moves the keyboard's bring-up rather than removing it. It is the lever if the owner
  decides the first frame matters more than an invisible focus; `searchFieldMs` would then need
  a new meaning or budget.
- **Memory is not changed in this pass.** The thumbnails are purgeable IOSurfaces outside the
  footprint; the ten-tab footprint is a thin spread (strings, runtime metadata, the cookie
  banner rules, the paper surfaces, the text system) with no owner of the 13 MB over target.
- **Rejected:** reading the database on the main thread to put the rows in the keystroke's own
  run loop turn (AGENTS.md: no database work on the main thread). A read that finishes while
  UIKit still handles the keystroke is taken before the run loop sleeps, so its rows go out in
  the same commit anyway.

## Duo inner screen: a glass band with the host while reading (2026-11-27)

Owner, on the build where the page ran under the floating controls: "now the top of pages goes
under the text field. Look at what Safari does … I like that Safari leaves the URL text field
there in a smaller version, with just the shrunken base URL, and that sets a boundary there. And
I like that they use glass for the background bar." And: "Keeping our color scheme, make that
whole toolbar and the URL text field etc. more Apple-glass-like." Safari's frames, measured:
docs/research/safari-duo-top.md.

- **Chosen: one band of Liquid Glass behind the top bar** (`TopBand`), across the pages from the
  top edge, under the strip and the capsules. At rest it reaches under the row (73 pt on the
  device) or the strip (117 pt: the strip starts 10 pt under the status items, sidebar lane); the capsules keep floating on it, so Plain keeps its look and the
  page under the controls reads as intentional, blurred under glass, as in Safari. Of the two
  options in the brief (start the page below the controls, or glass behind them) the band is
  the cleaner: a page always scrolls under the controls mid-page, so only glass makes that read
  as a boundary; the first line at a page's top still starts below the band (the scroll range's
  start, unchanged).
- **While reading the band stays, slim** (supersedes "Scroll chrome: expanded, pill, hidden" and
  "the bar in the status row" for the top bar): its bottom rises to the status row's (the row's
  or the status items' bottom + 4 pt: 73 pt on the device, the same as at rest with one tab), the
  pill's text shrinks into the site's host ("apple.com": `TopBandHost.baseDomain` drops "www." only;
  cutting to a registrable domain without the public suffix list made "alice.github.io" read
  "github.io", Codex review) on the
  status row where the address was, clear of the status items, and the capsules and the strip
  rise and fade. Hidden is gone under a top bar: the slim band is the boundary Safari keeps. A
  tap anywhere on the collapsed band brings the bar back (one interruptible spring,
  `Motion.toolbarSnap`, the same driver as every reveal); VoiceOver reads it as the address.
- **The page's top inset never follows the bar, still** (keeps "The page's top inset never
  follows the bar", with a new value): the obscured top is the collapsed band's bottom (73 pt) in
  every state, no longer 0. So a fixed or sticky header rests under the band mid-page, never
  under the controls alone, and never moves when the bar collapses or comes back; WebKit's color
  fill above such a header is behind the band's glass, which it tints, as Safari's band takes the
  page's color. The scroll range still starts under the expanded band (`expandedInset`), and
  `keepPageTopUnderBar` still moves WebKit's own move to its top on to it, now only where the
  strip makes the two differ (117 against 73).
- **Not taken from Safari:** hiding the status items while collapsed (its slim band is 45 pt
  because the status bar goes; the owner asked for the host clear of the status items, so the
  band is the status row's height); the timed morph (Plain's bar follows the finger 1:1 and
  springs, as on every screen); moving the page's inset with the band (WebKit relayouts fixed
  elements on every inset change, the jump the owner rejected).
- **The host sits in a small glass capsule** (`TopBand.hostCapsule`, 14 x 6 pt around the
  text, Safari's is 23 pt high): bare text on the band read as an empty status bar, not as the
  address field made small (Codex design review, round 1). **One pill shrinking** (round 2: the
  pill's text faded before the capsule appeared, at another width): through the collapse the
  capsule sits where the pill's shell is and shrinks from its size to its own
  (`hostShellSize`), the host's text sits where the pill's text is at its size (`hostScale`,
  the same weight), and the two crossfade over the first 40% (`pillAlpha` + `hostAlpha` = 1).
- **Known limit:** over a site's flat header color the band reads as a tinted slab rather than
  glass (round 2). WebKit paints the header's color into the obscured inset above a fixed
  header, under the band, and there is nothing behind the glass to refract; Safari's own band
  suppresses that fill (`_shouldSuppressTopColorExtensionView`, SPI). Left for the owner to
  judge on the device.
- **The strip follows the page's top** (`TopChromeGeometry.stripReveal`): with two or more tabs
  the strip and the band under it show while the page's top is in view and go as the page
  scrolls the band's extra height (44 pt), in step with it, so the band's bottom tracks the page's
  top there, as Safari's does. Mid-page the bar comes back without the strip, as with one tab.
  Round 1 of the design review found the strip covering a fixed header mid-page (the header
  rests at the slim band's bottom, 73 pt; the strip runs from 79 to 113): keeping the strip there would
  need the page's inset to follow it, which jumps the header. Tabs, the sidebar and the
  switcher still switch tabs mid-page.
- **Glass, more Apple-like, Plain's colors:** the floating controls' tint is lighter
  (`Palette.glassTint` Paper at 0.55 in light, Deep Lagoon at 0.6 in dark, was 0.88 and 0.84;
  private violet stays the private lane's deep violet, 0.9 and 0.86), and the soft ground under each control (`ChromeScrim`) is
  0.92 / 0.95 (the clarity lane raised it from 0.82 / 0.92 for legibility, audit item 13; this lane had lowered it to 0.5 / 0.62: legibility wins where the ground is on), so the glass refracts and blurs the page and shows its rim
  instead of reading as a paper fill. The band's tint is lighter again (`bandGlassTint`, 0.3 /
  0.42) so the capsules on it read as their own layer, and on the band the capsules have no
  paper ground at all (`setScrimShown(false)`): the band keeps them legible and their glass
  shows its own refraction (design review, round 1: "creamy and opaque"). Private, the band is
  the private lane's deep violet, a little lighter (`privateBandGlassTint`, 0.72 / 0.64), drawn
  dark like the capsules, and so is the host capsule while reading; the strip's glass follows. Shared by the outer
  screen and phones (one pill, one button bar), where the ground stays.
- **Find and the gallery** fade the band with the capsules, so an empty band never stays at
  the top (`updateTopBandAlpha`, one place for both). Editing keeps it: on the inner screen the
  field widens in its row, on the band (the search sheet's dropdown).
- **Performance:** motion is transform and alpha only (the band's glass, the host capsule, the
  strip, the capsules); the page's insets change only with the layout. The strip's reveal is
  re-applied from `scrollViewDidScroll` only when it changes (a page's first 44 pt). One more
  glass surface: on the real inner screen in the simulator, three 4,000 pt scrolls over a
  striped page drew 405 frames with the band and 406 without, one over 25 ms in each
  (docs/research/safari-duo-top.md, "Glass cost"). The device's hitch gate is the check at 120 Hz.
- **Scenarios** (fixed and sticky headers, dark pages, pages with their own bars, short pages,
  Find, the reader, Back, private, split, side pane, rail, one and many tabs, both orientations):
  docs/research/safari-duo-top.md. Not verified on the simulator: fold and rotation while
  collapsed, a link from another app, pull to refresh.

## Duo outer screen: the vertical bar's column is a glass panel (2026-11-28)

Superseded 2026-11-29 by "Duo outer screen: the side bar's own ground, translucent in the theme's
color": the floating panel is gone.

Owner: "The sidebar on the Duo outer screen should keep the theme colors we are using but be more
like Apple glass, so the change from the page to it is less abrupt", then: "the page should still
not show [through it], because it'll stay where it is now, but it'll transition better to the eye
like that, working towards our premium, elegant feel."

- **Chosen: one floating panel of Liquid Glass behind the system's vertical bar**
  (`VerticalBarBacking`), in Plain's tint (`Palette.glassTint`; the private violet drawn dark in a
  private tab), 6 pt in from the page and the screen's edges, 28 pt corners. The system draws the
  bar's items (the status items and the buttons' capsule) but nothing behind them, so the column
  showed the root view's paper, a flat slab cut straight against the page. Apple's own sidebars
  float as inset glass panels; the page now meets a rounded glass edge with its rim light.
- **The layout does not change:** the page ends where it did and nothing of it is behind the
  column (owner). The panel sits under the panes, over the root background, in the safe area's
  side the bar takes (`verticalBarEdge`, mirrored in right-to-left).
- **Cost:** one effect view and one shadow with a fixed path, placed on layout only; no
  per-frame work, nothing on the inner screen or on phones (hidden wherever the vertical bar is
  off).
- **Design review (integration lane):** a soft shadow under the panel (10 pt, 14% in light, 45%
  in dark and private) lifts it off the paper, so the page meets a raised glass edge rather than
  a flat change of colour over a dark page; the panel fades while the search sheet is up, when
  the bar's buttons are gone and an empty panel read as an unused control.

## Clarity audit, the rest (2026-11-27)

The findings of docs/research/clarity-audit.md left to this lane, with the owner's calls.

- **The pill's lead word (`PillLead`).** The resting pill says at most one quiet word before the
  host, in the place and style of "Not Secure —": "Reader —" while the reader is open,
  "Translated —" on a translated page (from the first translated text on). One word, so the host
  keeps its room on the narrowest pill. Precedence, one rule shared with the private lane's
  "Private": **Private > Reader / Translated > Not Secure.** Private changes what Plain keeps (no
  history, its data gone at the close), so it is the costliest to miss; Reader and Translated say
  that what is on screen is not the page as the site sent it, and the user must know how to leave
  it; Not Secure is about the connection, and the page sheet's host still says it under any word.
  Reader over Translated: the reader shows the article's text, not the translated page under it.
  The pill reads the mode from the chrome update it already runs (`updateButtons`); it draws again
  only when the word changes. Private is the private lane's to draw (its mark and word); until it
  lands, the pill asks the rule with `isPrivate: false`.
- **Profiles: named, no badge.** With two or more profiles the page sheet's host has the window's
  profile under it ("Work"; "Work · Not Secure" on http), and the tabs button's VoiceOver value
  is "3 tabs, Work". Not in a private tab. Rejected: a badge on the bar (no badges, ui-reference).
- **Favorites open on a tap.** The sheet listed pages but a tap renamed one; every other list of
  pages (History, Reading List, Archive) opens on a tap. Rename is a leading swipe and in the
  row's menu with Open, Copy Link and Delete; Edit, in the header while there are favorites,
  shows the reorder handles, and its Done (in the sheet's Done place) ends the editing first.
  Edit Favorites on the strip above the keyboard opens the sheet editing. The chip is
  "Favorites" for VoiceOver too.
- **Stop is `stop.circle`.** At the top corner of a sheet an X reads as "close the sheet".
  `stop.circle` keeps Reload's slot and weight; `xmark.circle` is still an X, and a progress
  line under the host would move the row. Safari's in-field X stays where nothing else can close.
- **Passkeys:** "Passkeys aren't available in Plain yet. Use your password." says what the user
  can do now, with the soft refusal bump (`Haptic.nothingThere`: the sign-in the user tried did
  not happen; lead's call from the app-wide haptics plan). Too long for one line on the pill's width, so a toast now wraps to two lines,
  taller, rather than cutting the middle out of a sentence.
- **A refused connection** says "The site refused the connection." (`LoadFailure.refused`):
  "can't connect to host" (-1004) is a refused connection, as Chrome names it. Only when
  CFNetwork's POSIX code under the error (`_kCFStreamErrorCodeKey`) names another cause (no
  route to the host) does it stay "The site isn't answering.". WebKit's network process does not
  pass that key on (the first walk: a refused port on the simulator reached Plain without it),
  so the code can't be the only test. Port 9 and the like stay "Plain doesn't open pages on this
  port.".
- **The pill and bar over text:** their paper ground (`ChromeScrim`) is 92% (95% dark), was 82%
  (92%): at 82% body text ghosted under "Not Secure — host", worst in the collapsed pill. Still
  only inside each glass shape, so the capsules float apart as before. The inner screen's top
  bar is the inner-top lane's (Liquid Glass); this is the phone's and the outer screen's chrome.
- **The link preview** keeps `LinkMenuRules.previewSize` (landed after the audit's base); the
  walk now captures it upright and on its side on the 13 mini, iPhone 17 and the Duo's outer
  screen.
- **Site Settings' items** are named for what they control, checked while on (a `UIMenu` `.on`
  state): Desktop Site, Content Blocking, Cookie Banner Blocking, Dark Pages. Under a menu titled
  Site Settings, "on This Site" was noise, and "Turn Off …" hid the state behind a verb.
- **A permission asked while off for Plain** gets its Site Settings row, Off in Settings, for the
  session (`WebViewPool.permissionsAskedWhileOff`, in memory: nothing was answered, so nothing is
  stored). WebKit refuses such a request before anyone is asked, so before this a site that wanted
  location while Location was off for Plain had no row, and the only way to it was the toast.
- **Zoom row:** `minus.magnifyingglass` and `plus.magnifyingglass` say zoom without a word, the
  percent is always in ink (at 100% it takes no tap rather than dimming to near nothing), and
  VoiceOver hears the row as "Zoom". Rejected: a "Zoom" caption in the row (a fourth item in a
  row of three, and text the symbols already say).
- **Downloads' Show in Files** is a labelled row under the files, in the accent, as a list's
  action; the bare folder in the header named nothing.
- **Settings footers** are a label with no line-break strategy (`SettingsFooter`). SwiftUI's
  `Text` avoids a lone last word by pushing the word before it down too (UIKit's `.pushOut`), so
  "Tabs you haven't opened in a week move to / the archive." broke early under the picker's
  value, with room left on the first line (measured on the first walk; a full-width frame did not
  change it). Rejected: shorter copy (any footer that wraps would break early again).
- **An empty History** shows its empty state alone: no search field, no Clear. A search that
  finds nothing keeps both.
- **History and Archive rows at accessibility sizes** put the time under the address, and the
  title may take two lines (`TimedRowLabel`).
- **"Made for iPhone Duo" asks UIKit.** iOS 27.1's `UIHingeInteraction` hands its handler a
  hinge only in a hierarchy that has one (nil elsewhere): a real "this phone folds" answer, read
  once on the intro, never for layout. The traits rule (a vertical bar edge, or both size classes
  regular) stays as the answer until the hinge's first update. UIKit has no posture trait or
  foldable trait on `UITraitCollection` or `UIWindowScene` (checked in the iOS 27.2 SDK's
  headers). The audit's capture predates the traits rule (fde882b); the walk shows it hidden on
  the iPhone 17 and the 13 mini.
- **Sheet headers at the accessibility sizes:** the buttons keep one line and stop growing at
  the title's cap; the title truncates first. Done had wrapped "D / on / e" beside "Archived Tabs".
- **A swipe's Delete is red** (`Style.destructive`) in every sheet: the sheets' accent tint had
  turned the destructive role's red into Lagoon blue, so Delete looked like the main action.
- **Side pane picker:** the selected segment carries its word beside its symbol (one template
  image, as a segment holds an image or a title), the others stay symbols, and every segment has
  its name for VoiceOver.

## Inner top and sidebar lanes together (2026-11-28)

The inner top lane (the glass band) and the sidebar lane (site icons, the strip and rail from the
second tab) landed together, reconciled with New Tab in the bar and private mode on `dev`:

- **One New Tab on screen:** the bar's "+" (Tabs, +, More); the strip keeps no room for a "+";
  the sidebar's New Tab shows only while the bar has none.
- **The strip 10 pt under the status items, inside the band:** the band grows to hold it (117 pt
  on the device with the strip, 73 pt without), and the strip's going mid-page takes away only
  its own part of the band (`TopChromeGeometry.bandTranslation(reading:strip:)`).
- **Private:** the band, the host capsule and the strip take the private violet glass drawn
  dark; the collapsed host keeps the pill's words (the private mark, Private, then Reader,
  Translated or Not Secure).
- **The strip rests on whole tabs:** where it scrolls (one section), a drag comes to rest and the
  focused tab is brought into view at whole-tab offsets, with at most one tab's clear glass after
  the last, so its leading edge never shows a sliver of a plate (design review: a cut plate read
  as an empty, broken tab).
- **Design review call not taken:** dropping "Not Secure" from the collapsed host capsule. The
  clarity lane's lead word is the page's one warning on screen; Safari keeps it while collapsed
  too, and the lead asked that the capsule keep the pill's words.

## The page's address in the field (2026-11-27)

*Superseded in part by "Typing loads in the same tab" (2026-11-30): a new query, a pasted or
dictated one, and a row or favorite picked from the field now load in the same tab. The field,
Copy and the replace-or-edit rule stay.*

Owner: "I don't like how the copy address is still a cell that looks like a suggestion, if we
keep the bar with text and the copy icon within the text field." Supersedes the field opening
empty on a page and the page's row under it ("Address focus and the page sheet", door 1 and
"This page" row). Kept: what a new query opens (a new tab, the page as its opener).

**What it does.** A tap on the pill over a page opens the field with the page's full address,
all selected, and Copy (`link`) inside the field at its trailing end. The first change decides
what the field is (`AddressFieldIntent`, BrowserCore, unit-tested):

| The first change | Means | Return |
|---|---|---|
| Covers the whole text (typing over the selection, a paste over it, dictation into it), or the field is cleared (the × or deleting everything) | A new query | A new tab whose opener is the page, as before |
| Covers part of it: the caret was put in the address (a tap into the text, a moved selection) and something changed there | An edit of this page | The same tab |
| None (the address untouched) | The page's address | Loads it again in the same tab (Safari's Return on an unchanged address) |
| None, and a row or a favorite is picked | Somewhere new | A new tab, as a typed query (what the empty field did before) |

The rule reads only the span the change replaces (`textField(_:shouldChangeCharactersIn:)`):
`range` from 0 to the text's length is a replace; anything else is an edit. The selection state
at the first edit is exactly that span: Plain's opening selection is the whole text, a caret is
an empty span, the user's own selection is its span. Later, a change over the whole text (select
all, type) or an empty field counts as clearing: a new query again. Text back to the address
exactly (an undo) is untouched again, and Copy comes back. Paste over the selection and the
keyboard's dictation both arrive as a change over the selected span. The field's own microphone
shows only in the empty field, so its text is always a new query.

- **Copy** shows only while the field holds the untouched address; replaced or cleared, the
  field's other options (microphone, Browse for Me, ×) follow their rules at once. Copy writes
  the address the field shows (`copyFieldAddress`; the page may have moved on behind the sheet),
  the glyph turns into a check for 1.2 s, the success haptic
  plays and VoiceOver hears "Copied". Another page then offers it as Open Copied Link.
- **VoiceOver** reads the field's value as the address, with the hint "Type to search in a new
  tab; edit to change this page" while it is untouched (from the page sheet's Edit: "Edit to
  change this page; clear it to search in a new tab").
- **The page sheet's host** opens the same field with the caret at the address's end, not
  selected (set explicitly, whatever the field kept): the door named Edit edits. Cleared, it is a new query, as anywhere.
- **No page address, no change:** a new tab, the start screen, a new private tab and the fresh
  search after four hours away open empty. On the engine's results page the query comes back
  selected and refines in place, as before.
- **The motion.** The text is set before the first frame of the spring and does not change or
  scroll after it. The selection is made at rest (`searchSheetDidSettleOpen`): a selection made
  in the first frame drew its handles riding up with the field, black mid-motion and blue at
  rest (frame strip, iPhone 17); hiding it with a clear tint hid the highlight but not the
  handles. Until then the field's tint is clear (no caret rides along), and the text counts as
  selected: a keystroke during the open replaces all of it (`pendingSelection`), as it would
  over the selection.
  With a keyboard that composes (Japanese, Chinese, Korean) the text is selected at once, so the
  input method replaces a real selection; a caret the user moves during the open cancels the
  pending selection.

**Validated against the references.** Safari (iOS 26/27): on a page the field shows the URL
selected and typing replaces it; Return goes in the same tab, and there is no Copy in the field
(Copy is in the edit menu). Arc Search: the search sheet opens empty and always opens a new tab;
its page sheet's address capsule is editable in place with Copy inside it. Plain takes Safari's
selected address and Arc's Copy-in-the-address and new-tab search, and tells the two apart by
how the address was changed, so neither intent needs a second door.

**Considered and not taken.**

- *Keep the empty field and move Copy into it.* An empty field has no address to copy; the owner
  asked for the address in the field.
- *A pencil or "Edit" button to switch to editing.* A second control for what the caret already
  says.
- *Replace means "the text no longer starts like the address".* Guessing from content gets
  wrong a user who fixes the scheme or the host.
- *Same tab for everything (Safari).* A stray search would replace the page being read, the
  reason Plain chose Arc's new tab (owner, 2026-11-27).

**Removed.** `SheetItem.currentPage`, `SearchPick.editAddress` and `.copyAddress`, the row's
Copy accessory (`focus.copyAddress`) and its check mark, `SearchSheet.confirmCopied`.

## Safari's gestures and keys (2026-11-27)

Owner: "Like Safari, we should support all expected web browser gestures." Inventory, sources and
before/after: docs/research/gestures.md; the table: docs/ui-reference.md, "Gestures and keys".

- **Keyboard shortcuts are a table in BrowserCore** (`KeyShortcut`), each with its keys, its
  title and `ControlRules.allows(_:)`, which asks the predicate of the control it stands for
  (⌘[ is Back's `isEnabled`, ⌘W the tabs menu's Close Tab, ⌘⇧\ Show All Tabs). Tested on macOS.
  The shell's `keyCommands` are built once; `canPerformAction` asks the rule when a key comes in,
  so nothing is computed per frame. Over the gallery only the tab keys, ⌘⇧\ and Escape act; under
  a sheet none.
- **The keys need a home.** UIKit sends keys from the first responder up, and after a close or
  with the field gone nothing holds them. `claimKeyFocusIfFree` gives them to the page's web view
  while a hardware keyboard is attached (`GCKeyboard`), so Space and the arrows scroll as in
  Safari, else to the browser (`canBecomeFirstResponder`), and never takes them from a field, a
  page's form or a sheet. It runs on the next turn, after UIKit settles. GameController is
  Apple's, already on the device; it is read only there.
- **Undo Close Tab is the system's undo** (`undoManager` on the browser, one level): shake, the
  three-finger swipe and ⌘Z reopen the last hand close, the same batch as the Reopen toast. The
  field and a page's form keep their own undo, as they come first in the responder chain.
- **History on a long press of Back and Forward** (`Tab.historySteps`, `go(to:)`, which refuses a list that changed under the menu):
  the menu is a deferred element built when it opens, set on the button only while the page has
  history that way, so the plain tap never changes and the menu is never empty.
- **Close All N Tabs joins the tabs menu**, as in Safari, confirmed first with the count
  (`ControlRules.menuCloseAllTabs`, two or more it would close; pinned tabs stay).
- **The trailing edge is the page's swipe forward first** (`FixedChoices.forwardSwipeBeforeSidePane`).
  The side pane's edge swipe begins only where forward has nothing to do. Rejected: the pane
  always winning (a Safari user's forward swipe silently did something else on the inner screen);
  a two-stage edge (invisible difference); the pane only from More (the swipe in is how the pane
  feels attached to the edge). Back's edge already reads this way.
- **Pinch in to the overview, inner screen only** (superseded 2026-12-02: the pinch summarizes the page on every screen), as Safari keeps it to the iPad. A watcher
  recognizer (no touches cancelled, simultaneous with all) that starts only at the page's
  smallest zoom and acts at release below 70% (`pinchToOverviewScale`). The page is put back to
  its size before its card takes the picture.
- **Pull to refresh's colors** (owner): a loop through `Palette.pullCycle` in OKLab, held in a
  lightness band per appearance, its phase `turns × fraction²` so it speeds up near the threshold;
  armed fills with Lagoon (violet in a private tab), released spins in that color until the load
  ends (at most 1.5 s). Reduce Motion: one color, no spin. Tables built once; a callback is a
  lookup.
- **The refresh arrow is drawn, not a symbol** (owner: it "spins weird"): `arrow.clockwise`'s
  image box isn't centered on its circle, so turning it wobbled, and the system's Rotate effect
  can't follow a pull. A `CAShapeLayer` arc on a true circle plus an arrowhead layer, as the
  mask of the colored view: the arc grows with the pull, the spin turns about the circle's own
  center (docs/research/gestures.md, "The refresh arrow").
- **Not done:** dragging links out of a page on iPhone-class screens (WebKit keeps its drag
  interaction off there; turning it on needs SPI), drops onto the strip and rail (the strip
  lane's), and Safari's sideways card swipe (Plain's cards swipe up, Arc's way, decided
  earlier).

## App icons: the Home Screen shows the picker's art (2026-11-28)

Owner, on TestFlight (iPhone Duo): "The icon picker is broken: the only icon that is accurate to
how the UI shows it is the [Night] one. I'd like the actual icons to match the design the app
shows. Don't change the designs in the app. And also the splash and intro screens should follow
the selected icon properly."

- **Cause: dark Home Screen renditions iOS made up.** The wiring was right: project.yml compiles
  all four `.icon` documents, `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` names the three
  alternates, and on a light Home Screen every icon is its tile. On a dark Home Screen (the
  system's dark mode with icons on Automatic, or Dark) iOS draws each icon's dark rendition, and
  only Dawn's document had dark art. For an Icon Composer document with no dark fill iOS keeps
  the layers and puts its own near-black field under them: Coral and Paper turned into a black
  icon with a coral or cream smudge in the top-left corner, Night (already a dark field) looked
  nearly right, and Dawn showed its designed dark art (Deep Lagoon field, dimmer paper), a
  different picture from its tile. Hence "only Night is accurate". Seen in ictool's Dark
  renditions and on the iPhone 17 simulator's Home Screen (`IconCaptureTests`).
- **Fix: one picture per icon, light and dark.** The tiles are the design (owner: don't change
  the app's designs), so the icons follow them. `gen_icon.py` now writes every document's dark
  fill as its default fill and gives no layer a dark image, so the dark rendition is the default
  one. Dawn's dark art is gone (its three `-dark.svg` files and the generator's dark sky, bloom
  and field); the default and tinted art of all four are byte for byte what they were, so the
  previews (`icon_previews.sh`, the Default rendition) did not change. Tinted and clear stay
  shared and monochrome: iOS draws those in one tint from the shared tinted art whichever icon
  was picked, so there is no color to match.
- **The splash and the intro follow.** The splash dropped Dawn's dark world (`SplashTheme.dawnDark`
  and the `dark:` parameter): every icon's splash is its tile, light and dark. The intro's mark
  (`StemMarkView`), the default-browser step's mark and the empty-tab card's mark wore Dawn's
  colors whatever the icon was; they now wear the current icon's (`SplashTheme`, the generator's
  values, the same the splash uses), and the intro's marks follow a pick on the icon step. With
  Dawn picked every mark is exactly what it was. Paper's ink ring lost its edge on the intro's
  dark paper (design review), so an ink ring gets a soft glow of its own cream field around it
  (`SplashTheme.hasInkRing`); paper rings get none. The intro's own backdrop (the dawn that grows
  behind the mark, the paper) is the intro's design, not the icon's, and stays.
- **Guarded against drift.** `AppIconDocumentTests` reads the repository: every choice is a
  document project.yml compiles under the name the picker sets, with a preview; every
  document's dark fill is its default fill and no layer has dark art; and each document's
  field, paper, fold and dawn colors are its `SplashTheme`'s. `SplashTests` holds `SplashTheme`
  to the generator's file. `IconCaptureTests` (on request, simulator only) photographs the real
  Home Screen icon, the splash, Settings > App Icon after a relaunch and the intro for each
  choice, light and dark; it changes the real icon through `-PlainRealAppIcon`, a Debug,
  simulator-only hook in `AppIcons` that an isolated run otherwise never does.
- **Rejected:** previews that change with the system's appearance (would change the app's
  design, and the owner asked for the opposite), and designed dark art for each alternate (four
  pictures per surface to keep in step for no gain the owner asked for).

## Fullscreen video: the native player, as Safari on iPhone (2026-11-28)

- **Chosen:** element fullscreen (`WKPreferences.isElementFullscreenEnabled`, the Fullscreen API
  on any element) is off on iPhone, the Duo's two screens included, and on for any other idiom
  (`EngineChoices.allowsElementFullscreen(on:)`). A video's own fullscreen, and a site player that falls
  back to it when the API is absent, is then the system's native player: swipe down to close, picture in picture, AirPlay, rotation, the controls users
  know. The app declares the `audio` background mode, so sound goes on in the background and
  with the screen locked, a fullscreen video moves to picture in picture when the user leaves,
  and lock-screen controls keep working. Research and sources: docs/research/media-playback.md.
- **Why:** Safari never offers the Fullscreen API on iPhone (MDN compat data; WebKit leaves the
  choice to the app). Plain had it on everywhere, so site players that use the API when it
  exists fullscreened their own web player box: most likely the "weird" player the owner saw
  (the pattern is reproduced in the UI tests; the live sites are on the owner's device list). Without the
  background mode iOS suspends the app as it leaves the screen, which ends audio, blocks the
  automatic picture in picture and leaves Now Playing dead (Apple, "Configuring your app for
  media playback").
- **Why by idiom, not by window size:** Safari's choice is per device class, and the Duo runs
  iPhone Safari on both screens. A page must not see the API appear or vanish on a fold. The
  preference is shared by every web view's configuration copy (and process-wide in WebKit), so a
  per-pane switch would mean a separate `WKPreferences` per web view and possibly a different
  web process per value: cost for no Safari-matching gain.
- **Unchanged, already Safari's:** inline playback only with `playsinline` on iPhone (WebKit's
  small-screen default), muted autoplay (`mediaTypesRequiringUserActionForPlayback = .audio`),
  PiP and AirPlay allowed, all four orientations, busy tabs (playing, PiP, fullscreen) never
  discarded. WebKit sets the audio session and pauses video that is not in PiP or on AirPlay
  when the app leaves the screen, as in Safari.
- **Shell:** nothing hides or changes. The native player is presented above Plain's window, so
  bars, swipes and haptics can't act under it, and closing it returns to the page at the same
  scroll position (`MediaTests`).
- **Better than Safari:** none needed beyond parity; picture in picture keeps playing while
  another tab is open (an audible page keeps its process, `WebPageProxy::updateThrottleState`),
  now guarded by a test.
- **Perf:** no new framework is loaded; a configuration flag and an Info.plist key. Launch and
  memory budgets are untouched by construction.

## iPad: the Duo's inner screen (2026-11-27)

Owner: "Make sure our app supports and works on the iPad the same as the Duo internal screen. It
should be an iPad app too."

- **Universal app.** `TARGETED_DEVICE_FAMILY` "1,2"; every iPad orientation
  (`UISupportedInterfaceOrientations~ipad`); no `UIRequiresFullScreen`, so Plain takes part in
  Split View, Slide Over, Stage Manager and freely resizable windows; several windows were already
  on for the Duo (`UIApplicationSupportsMultipleScenes`). `UIApplicationSupportsIndirectInputEvents`
  makes a trackpad's pointer and scroll UIKit's own events. actool makes the iPad icons from the
  Icon Composer documents (`CFBundleIcons~ipad`, `AppIcon76x76`, the three alternate icons).
- **No new layout code.** The inner screen's layout was already decided from the window's size
  classes and bounds (`DuoLayout`, `TopChromeGeometry`, `StatusCorner`), never the device, so an
  iPad window regular in both size classes gets the top bar, the strip or rail, the side pane
  and split panes, and a compact window (Slide Over, a Split View third, a small Stage Manager
  window, a half on the smaller iPads) gets the phone's bottom pill and button bar. A resize or a
  rotation crosses between them as a fold does on the Duo: same tabs, same scroll positions, the
  split's second pane kept and shown again when the window is wide enough.
- **Status bar:** the iPad's spans the width (`StatusCorner` finds no corner; the occlusion region
  is the full-width 32 pt bar), so the row sits under it, 2 pt down, as on a phone. In a window
  with window controls the corner-adaptive guide reports them as a leading corner, and the row
  keeps clear of them exactly as it does of the Duo's status items: in a Split View half on the
  13-inch iPad (684 pt, regular) Back sits right after the controls, on their row, with the strip
  under it (captured). In the phone's layout (a compact window) nothing in the chrome is up there,
  so the safe area's top grows to the corner-adaptive one's where the corner is the leading one
  (`DesignSystem.WindowControls`, `updateWindowControlsInset`,
  `FixedChoices.windowControlsInsetLimit`): the page starts under the controls as it does under a
  phone's status bar. Only a window smaller than its screen
  (an iPad window) without the system's vertical bar takes it: phones in either orientation and
  the Duo's outer screen never do (there the plain safe top is 0, the status items live in the vertical bar,
  and the corner-adaptive top still reaches about 17 pt down; an earlier version moved the outer
  screen's page 16 pt down, `WindowControlsTests` now holds it at row 0), and a full-screen iPad
  adds nothing (the two tops agree).
- **The intro** does the same (`clearWindowControls`), so its rings and Skip never sit under a
  window's controls.
- **Sheets:** Settings, History, Archive, Downloads, the favorites editor and the summary are form
  sheets: a page sheet in compact width (unchanged on phones), a centered card in a regular window
  (the Duo's inner screen too), never a phone sheet stretched across 1376 pt. The page sheet was
  already a popover under More there.
- **Pointer:** the system's hover effects (`UIView.hoverStyle`, `DesignSystem.Pointer`) on the bar's
  buttons, the pill, the strip's and sidebar's tabs and their close and new-tab buttons, the
  gallery's cards (lift) and bar, the suggestion rows, the favorites (lift) and the page sheet.
  Right-click opens the context menus a long press opens (UIKit does that for every
  `UIContextMenuInteraction`).
- **Keyboard and menu bar:** the keys are the browser's own table (`KeyShortcut`, `+KeyCommands`,
  the gestures lane); `BrowserCommands` puts its shortcuts in the system's menus (File, Edit's
  Find, View, History, Bookmarks, Window) as the very same commands (`performShortcut(_:)`, the
  same key and property list), so a key has one definition and one rule (`allowsShortcut`), and
  the menu greys an item where the key would do nothing. The side pane's keys (⌃⌘S, ⌃⌘], ⌃⌘[,
  `sidePaneKeyCommands`) are in View with their own actions, greyed while the pane can't show. The
  menu adds only New Window (⌘N) and Settings (⌘,), which `BrowserWindow` runs on its own browser, and replaces the system's New,
  text size, Settings and Find items, whose keys Plain's use. Close Tab takes ⌘W, as in Safari;
  the system's Close Window moves to ⇧⌘W. A shortcut sent while nothing in the window is first
  responder reaches the window, which hands it to its browser, so it acts in the window it was
  sent to. Every key wants priority over a page's own keys, as in Safari. Commands and hover make
  no haptics (`Haptic.withoutFeedback`); a link dropped on the strip or the sidebar plays
  `.threshold` (the app-wide haptics plan).
- **Drag and drop:** a tab dragged from the strip or the sidebar carries its page's link (another
  app, another window, which opens it in a new tab) and the window activity, so the iPad's screen
  edge opens it in a new window; a private tab carries nothing out of the app. Links dropped on
  the strip or the sidebar open in new tabs. The gallery's drag stays inside the app (reorder).
  Links dragged out of a page are WebKit's own (on by default on iPad).
- **New Window stays where both size classes are regular** (`Windows.canOpenNew`): a compact iPad
  window has the phone's layout and its menus, as on the Duo's outer screen.
- **Testing:** the matrix's iPad rows (docs/device-matrix.md). `devicectl device appResize`
  refuses iPad simulators and SpringBoard's windowing defaults do nothing through `simctl spawn`,
  so the window rows drag the system's resize grabber from the UI test and the app holds the size
  with `-PlainWindowSize` (Debug, `UIWindowScene.sizeRestrictions`).

## Sheet headers: Done in the corner, plain accent, warmer cards (2026-11-28)

Owner feedback from TestFlight on the Duo: the Settings sheet's Done sat too far from the trailing edge and did not look like Plain; the white cards looked overexposed on the cream.

- **Cause of the gap:** `SheetHeader` gives each side an equal share of the width with a `ZStack` holding a clear 1 pt line, so the side fills its share. The `ZStack` kept its default center alignment, so the control sat in the middle of its share; the outer frame's `.trailing` alignment had nothing to move. Measured (simulator, Done's trailing edge to the sheet's): 49 pt on the 13 mini, 55 pt on the 17, 124 pt on the Duo's outer screen, 118 pt on the inner screen. Back and History's Clear had the same fault on the leading side. Fix: the `ZStack`s align `.leading` and `.trailing`. Every sheet uses this header (Settings and its screens, History, Favorites, Archived Tabs, Downloads, Reading List, the summary), so all of them are fixed by it.
- **Margins:** the list's own, so Done, Back and Clear line up with the cards' edges: 16 pt (measured on the 13 mini, the 17, and both Duo screens: the list keeps 16 pt in the inner screen's regular-width sheet too; the largest iPhones' lists take 20, 4 pt off). As for the cards, the safe area counts toward it (`max(16, inset)` per side, read with `onGeometryChange`). On the Duo's outer screen the system's vertical bar keeps an 84 pt column at the trailing edge beside the sheet and the sheet's safe area stops at it; with the margin on top of the safe area Done sat 16 pt short of the cards' edge (92 pt from the sheet's). No device or screen checks. The list's exact margin is not readable from SwiftUI; a 20 pt margin for a regular width (the system bar's) put Done 4 pt inside the cards' edge on the inner screen.
- **Rejected: turning the vertical bar off for sheets.** A hosting controller returning `.disabled` from `preferredVerticalBarBehavior` changed nothing on the outer screen: the presenter's choice stands for a page sheet. Turning it off in the browser while a sheet shows would move the page's buttons behind the sheet for nothing.
- **Style:** Done, Back, Clear and Favorites' Edit are plain accent text or symbols (`SheetHeaderButtonStyle`: `Palette.accentOnPaper`, a 44 pt target, dimmed while pressed, the Large Content Viewer on a long press), as the search sheet's Cancel, with Done in semibold (`.headline`), as the gallery's Done. They were glass capsules; Liquid Glass is for the floating controls over a page, and a capsule on the opaque paper header read as a pasted-on chip. The header's sides cap them at accessibility1 with the title (clarity pass).
- **Cards:** `Palette.paperCard` by day is `#FFF9EE`, the cream's warmth a step lighter, in place of `#FFFBF4`. Still lighter than the ground (L* 98.1 against 97.2), so the cards read as raised. Ink 15.7:1, secondary ink 6.5:1 and the accent 4.7:1 on it (WCAG AA). Night and Increase Contrast are unchanged. One color, so the page sheet's cards and the summary's follow.

## Perf pass 3: the floor, complexity, and what is left (2026-11-28)

Owner: "get creative and investigate and research ... keep premium look, feel and motion";
"obsess over the algorithmic complexity"; "keep it legal by Apple's eyes". Measurements and their
limits: docs/research/perf-pass-3.md.

- **A perf reference instead of guessing at floors.** `-PlainPerfReference` (isolated test runs
  only) launches a bare UIKit screen, one text field with the address field's traits and two
  buttons, measured by the same signposts and metrics as Plain (`testReference*`, run with
  `TEST_RUNNER_PLAIN_PERF_REFERENCE=1`; the gate prints them as report-only). A budget below the
  reference on the same device would need UIKit or the keyboard to do less than they do for a bare
  screen; above it, the gap is Plain's.
- **Cookie banner rules are indexed by host and compiled on first use.** Every frame used to run
  all 882 regular expressions, all compiled at the first page. Now an address looks up its host
  suffixes and runs only those rules plus the 35 the index can't read: per frame O(labels + C log C)
  for its C = 35 + k candidates instead of O(R), and flat as the rules grow while C stays fixed (31 vs 373 µs at 882 rules, 35 vs 6,609 µs at
  13,587). Equal to the full check on every rule's host and its look-alikes (a test, ~187k
  checks). Memory at ten tabs: 68.6 vs 71.3 MB on the simulator.
- **The warm web view is made again after a tab takes it**, `EngineChoices.rewarmDelay` after
  the take, in the default run loop mode (not during a scroll or a tracked gesture; an animation
  may still run, as for the gallery's spare), never while the keyboard rises or falls, only while
  active and not after a memory warning.
  So a New Tab that comes a second or more after the last one makes no `WKWebView` in its tap.
- **The address field keeps its prediction traits** (inline predictions, Writing Tools, grammar
  outside private tabs). Turning them off saved no time and, once one outlier run was repeated,
  no memory on the simulators; a phone may load prediction models a simulator doesn't, so
  `testMemoryWithTenTabsLeanField` measures it on the device. Only a real difference there
  would make it the owner's decision.
- **Not changed:** the start screen's shortcuts stay in the first frame (built after it: no gain);
  the keystroke's rows are not moved ahead of the main queue's accessibility work (they would
  reach the screen in the same commit: a metric game); fewer kept web views and smaller pictures
  (little memory for a visible or felt loss).

## Private as a clear mode on wide screens, in Night and Horizon (2026-11-28)

Owner, on TestFlight: "Private mode on regular phone screens and the Duo outer screen is great and
clear. However it doesn't go very well for the inner Duo and iPad layouts: it mixes the private
and regular tabs. It should be more like the outer screen, where it's a clear mode ... as well as
clear entry and exits from private mode. Also I don't like the purple dark-mode colors ... that
purple takes away the premium feel and gives AI-slop vibes." Supersedes the violet of "Private
mode you can't miss" (its cues and rules stay); research added to docs/research/private-mode.md.

- **One window, one mode.** The strip and the sidebar list the shown mode's tabs only (was: the
  regular tabs, then a private section after them). The mode is the focused pane's tab's; on a
  split's empty pane it is the other pane's (`showsPrivateMode`). Each window reads its own panes,
  so two windows can be in different modes. Relaunch is never private (private tabs are never
  kept), unchanged.
- **Superseded the same day** (see "No mode switch on the strip or in the sidebar"): the strip's
  and sidebar's Private | Tabs and their long-press menus are gone; the switcher's is the control.
- **The switch lives where the list lives,** one tap each way, both sides named with their counts:
  at the strip's trailing end, the switcher's own control at a tab's height (`GalleryModeSwitch`,
  `.strip`), so the phone's switcher and the inner screen enter and leave the same way; at the
  sidebar's head, two rows, Private then Tabs, the shown one on a plate that spans what the column
  shows (in the rail too), as Safari's iPad sidebar lists Private beside the tab groups. A
  horizontal two-segment control can't fit a 52 pt rail, and rows are the sidebar's own grammar.
  Entering takes the private tab seen last, else a new private tab with the field up over the
  private start screen; closing the field untouched stays private (the mode was asked for, so the
  "back to the page" return of New Tab does not apply). Leaving takes the regular tab seen last,
  else a new tab. The mode left keeps its tabs, as on the phone.
- **Also explicit:** "+" opens the shown mode's kind and its long press the other (unchanged on a
  page, now also on an empty pane); the sidebar's New Tab row reads New Private Tab while
  private; a long press on the Private side (strip or sidebar) offers New Private Tab and, with
  any open, Close All Private Tabs (no confirmation, as in the tabs menu; nothing comes back).
  Leave Private on the private start screen and Close All in the switcher and tabs menu stay.
- **A split shows one mode.** A tab of the other kind coming into the focused pane (the switch,
  New Private Tab, a card of the other list) closes the other pane first; its tab stays open in
  its list, and the window shows one pane (`endSplitOfOtherMode`). Open in Other Pane is offered
  only for the window's mode (the gallery's other list doesn't offer it; a call for another
  mode's tab opens it in the focused pane). An empty pane beside a private page is private: its
  chrome is Night and typing there opens a private tab. Why not allow a mixed split: the top bar
  spans both panes and can only be one material, and the list can only show one mode; a mixed
  split would be the mixing the owner rejected.
- **The look changes as one material change** (`Motion.quick` for the glass and the column, the
  lists swap their rows in one 0.18 s crossfade, `Motion.crossfadeMode`): nothing slides, the
  strip only resizes if its width changes. While private the band, capsules, strip, the whole
  sidebar column and the search sheet are Night, drawn dark.
- **Not changed:** the side pane keeps Paper and its History is the regular history, as the History
  sheet in a private tab; a row opens in the private tab and nothing is recorded. Drag between
  modes can't happen: each list holds one mode, and drops from outside it are refused.

**Colour: Night and Horizon, replacing the violet.** Research (docs/research/private-mode.md,
"Colour"): Safari darkens its bar and, on iPad, greys the background; Chrome's Incognito is a
dark grey scheme; Arc's is a dark bar; the purple ones are Firefox's private windows and Firefox
Focus (its brand), Brave, and the gradient-violet look the owner calls AI slop. Premium dark UIs
(Apple's own dark materials, watch faces, camera apps) are neutral graphite with one warm light.
- `Palette.night` `#1B1A19`: a warm graphite, the mark's night sky with the colour taken out.
  Neutral, so a private bar never reads as the dark app's Deep Lagoon navy glass; warm, so it sits
  with Paper. `nightLifted` `#242321` for glass in the dark app, so it separates from a black page.
  Glass: 0.9 / 0.86 (white text 13:1 / 10:1 over a white page, 17:1 over black); the band a step
  lighter, 0.8 / 0.74 (the host sits on its capsule at the full tint).
- `Palette.horizon` `#FFC08E`: the mark's own dawn where it meets the planet (Brand/identity.md,
  "View sky"). The one warm light on Night: the private mark, the word "Private" on the pill, the
  filled Private side (with `privateSelectionInk` `#0A2133` on it, 10:1). On the private glass it
  is 8:1 over a white page, 11:1 over black. Story: private is the night before Plain's dawn.
- `privateBackground` `#121110` (dark) for what is drawn dark (start screen, gallery, sidebar),
  `#E9E7E3` (light: Paper in shadow, no hue) behind the status bar in a light app;
  `privateSheetTint` Night 0.84 (opaque under Increase Contrast); `privateGlow` Horizon at 0.12,
  a low dawn at the start screen's foot; `privateTabPlate` Night lifted. The pill's Page
  Appearance glyph is Horizon while Plain changes the page (Lagoon on Paper), the ink for Off;
  pull to refresh runs through Horizon's warm steps and arms on Night (`privatePullCycle`,
  `privatePullFill`); the outer screen's floating side panel is Night like the bar.
- **Design review (Codex, round 1: "the palette is ship-worthy", fix the family):** the
  switcher's bar is Night over the private list (it was the regular blue-grey glass); the focused
  field's rim is Horizon in private (`privateFocusRim`), not the mint-to-Lagoon gradient; the
  sidebar's selected Private row is a 16% Horizon veil with Horizon's glyph and name (a whole row
  filled in Horizon was too loud for a column), while the strip's and the switcher's small
  capsules stay filled. Not taken: one symbol only (Browse for Me keeps its binoculars, Leave
  Private keeps `hand.raised.slash`, the phone's design); a smaller start screen (the phone's
  design, unchanged); the pale capsule on the outer screen's private page is the system's own
  vertical bar, which Plain can't tint (its panel behind it is Night).
- **Design review round 2: "Ship."** Taken: no hand on each strip tab (the strip lists one mode;
  the marks cost the titles their room), and a private tab's title off screen is white at 78%
  (`privateInactiveTitle`). Not taken: the start screen's sentence ("Plain keeps no history of
  private tabs.") stays the phone's. Code review: round 1, five findings fixed; round 2, three
  fixed; round 3 clean.
- **Not colour alone:** Night, the hand mark and the word "Private" before the host, the titled
  start screen and the named, filled switch side say it together (NN/g: two cues at least). Why
  not black like Safari: a dark page or the dark app would look private; Night is warmer and
  lighter than black and comes with the mark and the word. Why not a Lagoon or coral accent:
  Lagoon is the regular focus and links, coral the one thing that matters on a page; Horizon is
  the brand's colour no control used yet.

| Edge case (phone and outer screen) | Inner screen and iPad-size windows | Tested |
|---|---|---|
| The mode is unmistakable | Night band, capsules, strip, sidebar and search sheet; mark and "Private" in the pill and the collapsed band's host | captures |
| One tap in, one tap out, both named | Private \| Tabs at the strip's end and the sidebar's head | `PrivateWideTests` strip, sidebar |
| The list shows one mode | strip and sidebar list the shown mode only | `PrivateWideTests`, `SideTabsViewTests` |
| Entry with none open | a new private tab, field up over the private start screen; closing it stays private | `testEnteringPrivateFromTheSwitchStaysPrivate` |
| Exit returns to the tab seen last | the switch's Tabs, also Private brings the private tab back | strip test |
| New Private Tab from "+" long press | the top bar's "+" (shown mode's kind on tap) | `testNewTabOpensTheShownModeAndItsLongPressTheOther` |
| Leave Private on the start screen | unchanged; also on an empty split pane beside a private page | captures |
| Close All Private Tabs | switcher, tabs menu, and the switch's Private side | `testCloseAllPrivateTabsFromTheSwitch` |
| Last private tab closed | the regular tab seen last (unchanged) | `PrivateModeTests` |
| Relaunch never private | unchanged (private tabs are never kept) | `PrivateModeTests.testRelaunchIsNeverPrivate` |
| Per window | each window's mode is its own panes' | by construction |
| Dark keyboard, no predictions | unchanged, and the search sheet is Night | captures |
| Status bar light over the private start | unchanged | captures |
| Wide only: split panes | one mode per split; the other mode ends it; empty pane follows its neighbour | `testASplitEndsWhenTheModeChanges` |
| Wide only: the side pane | stays Paper; History opens in the private tab, records nothing | by construction |
| Wide only: drag between modes | impossible: one mode per list, foreign drops refused | by construction |
| Wide only: strip with 1 vs many tabs | the strip shows from two page tabs of either mode, so one private and one regular show it with the switch; one tab in all: no strip, the Tabs button's switcher is the way (as on the phone) | captures strip-1/2/5 |
| Wide only: sidebar rail vs expanded | the rows and their plate work at 52 pt and 260 pt; titles and counts fade with the width | captures rail/expanded |
| Wide only: portrait, landscape, narrower windows | layout from size classes and bounds only; the switch's counts never drop on the strip (it scrolls its tabs instead) | captures |

## Reload in the pill (2026-11-28)

Owner, on TestFlight: "the resting address field should have a reload button that turns into an
X/stop while loading … Holding it should hard refresh, like Chrome on desktop with
Shift-Command-R. … Do the same on the inner screen and iPad layouts."

- **Chosen: Reload inside the resting pill, at its trailing end, on every layout** (the phone's
  bottom pill, the Duo's outer screen beside the vertical bar, the inner screen's top bar).
  Safari's field has it in the same place; Chrome keeps it in the bar or the omnibox. It sits
  inside the glass (no new capsule, nothing moves), `arrow.clockwise` in ink, a 44 pt target 2 pt
  in from the capsule's end. The host keeps the glyph's room at both ends, so it stays centred
  (Safari's); on the 13 mini (pill about 351 pt) that leaves about 285 pt of host (255 beside Page Appearance), on the Duo's
  outer screen (466 pt wide) more. Reload in the page sheet's address row stays: on phones the
  sheet covers the pill, and the row is the sheet's mirror of the bar (Back, Forward), as in Arc.
- **Stop is an X there** (`xmark`): inside the address nothing else can close, so Safari's X reads
  as Stop; in the sheet's corner Stop stays `stop.circle` (an X there reads "close the sheet").
  The progress bar keeps running along the pill's bottom under it.
- **Where it shows: pull to refresh's predicate** (`ControlRules.pillReload`), so the button and
  the gesture never disagree. Not on Start; not on failed, crashed or resend pages (Try Again or
  Reload is the page's one button, a second beside it is noise); not in the reader (the article
  is already what the page has, and reloading it re-renders the same text; Back leaves it); not in
  the open field. Private tabs keep it (nothing about a reload is remembered). The collapsed
  pill and the inner screen's slim band are the host alone: the glyph fades out over the first
  third of the collapse (alpha only) and stops taking touches as soon as the collapse starts, so a
  tap there still only brings the bar back. While the launch picture stands in, it shows as the
  bar will (no pop after the restore); a tap before the tab is back does nothing.
- **Hold: a menu with one item, "Reload Without Cache"** (subtitle "Fresh from the site": one line under
  the title, and no promise a page's own service worker could break), not a hold that acts on its own. A press that reloads differently from a tap is
  invisible and easy to trigger by accident; a menu names what the hold does, which is how people
  learn it (Chrome desktop's reload menu with DevTools open: Normal Reload, Hard Reload, Empty
  Cache and Hard Reload; Safari for iOS's long press on Reload offered Reload Without Content
  Blockers and Request Desktop Website). The pill's own long press (the page sheet) is unchanged
  everywhere else on the pill.
- **What "hard" means in Plain: WebKit's reload from the origin** (`WKWebView.reloadFromOrigin()`,
  Safari's "Reload Page From Origin", ⌥⌘R). WebKit asks for the page with `Cache-Control:
  no-cache` and `Pragma: no-cache` and fetches its subresources again instead of revalidating
  them; a plain reload sends `Cache-Control: max-age=0` and revalidates (WebCore
  `FrameLoader::updateRequestAndAddExtraFields`). That is Chrome's Hard Reload (⇧⌘R). Stronger
  public options exist and are left out: `WKWebsiteDataStore.removeData(ofTypes: [disk cache,
  memory cache, fetch cache, service workers], for: records)` is Chrome's "Empty Cache and Hard
  Reload", but it works per site record (every tab of that site, both panes), is async, and
  removing service workers loses a site's offline data; that is Clear History and Data's job. A
  page whose own service worker answers from its cache can still show cached files after a hard
  reload, as in Safari.
- **Haptics follow the haptics plan, not a tap per press:** Reload and Stop play nothing (rule 1:
  the progress bar answers, as the sheet's Reload); the long press gets the system menu's own
  haptic (rule 7, so no `threshold` of Plain's on top); choosing Reload Without Cache plays `tap`,
  since on screen it looks exactly like a reload.
- **VoiceOver:** with Reload showing, the resting pill is a group, as with Page Appearance:
  Page Appearance (when it shows), the address (the stand-in, one button as before: "Address",
  the URL, the same hint, the bar's gesture actions), then "Reload" or "Stop", whose actions
  include Reload Without Cache. Left to right, as they sit. With neither glyph the pill is the one
  button it was. All go while the bar is collapsed.
- **Beside Page Appearance:** the moon, sun or slashed circle at the leading end (46 pt) and
  Reload at the trailing end (50 pt) leave the host the middle. The host is centred while it fits
  there and shifts toward the free side before it truncates (its centre is a 740 constraint,
  under its compression resistance); a Not Secure word gives way to its symbol beside either
  glyph before the host loses a letter.
- **Keys:** ⌘R (Reload) and ⌘. (Stop) are the keys lane's (`KeyShortcuts`). Reload Without
  Cache is `KeyShortcut.reloadFromOrigin`, Safari's ⌥⌘R, not Chrome's ⇧⌘R, which Plain gives to
  Reader as Safari does; it follows the glyph's rule (`ControlRules.reloadFromOrigin`) and is
  listed in the ⌘ overlay. The pill's VoiceOver actions from that lane (Previous and Next Tab,
  New Tab, Show All Tabs) are the address element's.
- **iPad:** Plain is an iPhone app (`TARGETED_DEVICE_FAMILY` 1); the inner screen's top bar is
  the wide layout, and the same pill code serves an iPad layout when one lands.
- **Perf:** the button is made the first time a page shows (a start-screen launch builds
  nothing more), changes only between faces, and the collapse sets one alpha per frame, guarded
  by equality.

## More looks like More (2026-11-28)

Owner, on TestFlight: "the settings icon on the side bar or other regular phone screens should
make more sense that it's settings." The button is More (the page sheet: page tools, then
History, Reading List, Favorites, Settings), drawn as `line.3.horizontal.circle`, which reads as
a hamburger or a sliders-like settings glyph and says neither "more" nor "settings".

- **Chosen: `ellipsis`** in every bar (phones, the Duo's vertical bar, the inner screen's trailing
  capsule), the empty states that draw it ("Tap … on a page, then Favorite.") and, already, the
  gallery's More. Safari 26 draws its page menu as "…" in glass, Chrome's menu is "…", and
  Apple's HIG names the ellipsis the More button; Plain's own gallery used it, so More now has
  one symbol (the wording rule: the same action has the same symbol everywhere).
- **Not a gear:** Settings is one of 15 or so items there, and most visits are for the page
  (Find, Reader, Share, Copy Link). A gear would promise Settings and hide the page's tools behind
  it; a separate gear button would be a sixth bar button for a screen opened rarely. Settings in
  the sheet stays a captioned `gearshape` chip, so once the sheet is open it is where it looks
  like it is (Chrome's "…" menu keeps Settings the same way).
- **Not `ellipsis.circle`:** the design audit asked for a non-ellipsis More because the vertical
  bar's own overflow is an ellipsis. More overflows first (`visibilityPriority`), so when it does,
  the system's "…" takes its place and holds it: there is still one ellipsis on screen. The
  circled form is the pre-glass style; inside a glass capsule it is a ring in a ring.

## Desktop or mobile across the fold (2026-11-27)

**Replaced in part 2026-12-01** by "Duo inner screen: the site Safari gets" (below): on an iPhone,
the Duo's inner screen included, pages are the mobile site open and closed, as in Safari. The
switch machinery below still runs where a pane can cross 600 pt (an iPad split or side pane).

Supersedes "Never switched on resize" in "Desktop or mobile is decided at navigation start".
Research and sources: `docs/research/content-mode.md`.

- **The page on screen follows the fold.** Open, pages are the desktop site; closed, the mobile
  site; a split half or a narrow side-pane page is mobile. A navigation still takes the mode for
  its pane when it starts. When a pane's size changes afterwards (fold, unfold, a split or the
  side pane), the shell tells the pool (`panesWillChange()` at the transition's start,
  `panesDidChange()` at its completion or after a layout that changed a pane's size), and each
  page on screen whose wanted mode differs switches `FixedChoices.contentModeSettleDelay`
  (0.45 s) later. Another change in the meantime starts the wait again, so a fold then a quick
  unfold does nothing. Dragging the side pane's divider holds the checks from the finger's first move
  (`panesWillChange()`) and releases them when the divider comes to rest, so a page never reloads
  under a drag; only the width it rests at counts. A per-site Desktop Site choice always wins, open or closed.
- **Only when nothing is lost** (`ContentModeRules`): not on a form result, while media plays
  (or picture in picture, fullscreen, camera or microphone), while a download from the tab runs,
  with Find open or the page translated, and not when the page reports typed text, a changed
  choice or checkbox, or focus in a field (one page script, `ContentModeScripts.probe`, run only
  for a page that needs the other mode; a page that does not answer in
  `contentModeProbeTimeout`, 1 s, keeps its mode), and not when anyone typed in the document or
  any of its frames: each frame reports its first `input` event once (added to the iframe-press
  script, so no new script), which covers what the probe can't read (cross-origin frames, closed
  shadow roots, an editable area left after typing).
  A loading page is checked again when its load ends. A kept page switches on its next
  navigation. No prompt: the owner asked for no surprises, and a question at every fold is one.
- **The switch is a reload in place under the page's picture.** The pool (which owns the web
  view) puts `snapshotView(afterScreenUpdates: false)` over it in its container, reloads (the
  navigation delegate gives the reload the new mode), and on `didFinish` resets the zoom WebKit
  restored from the old layout, scrolls the element that was under the top edge (skipping sticky
  and fixed headers, which stay put) back there (by
  id, else child-index path with the same text, else the scroll fraction), waits two frames and
  crossfades for `contentModeCrossfade` (0.2 s). `contentModeCoverLimit` (2.5 s) caps the
  picture on a slow network; the place is still put back when that page finishes unless the user
  scrolled meanwhile. Only the reload's own navigation ends a switch: a failed or replaced reload
  fades the picture without restoring. A reload adds no history entry. Leaving the screen, moving
  to another pane or closing ends a switch at once; a fold during a switch checks again once it
  settles. A tab attached right after a fold never shortens the fold's settle time.
- **The place is read at the first notice of a change, before any reflow.** On the Duo an unfold
  changes the safe area first (the outer screen's page goes from 382 to 466 pt wide and reflows)
  and announces the resize about 30 ms later, so a place read at `viewWillTransition` was the
  reflowed page's: the paragraph that had moved under the top edge, 16 paragraphs on in the test
  page, and the reload put that one back. The shell now tells the pool from
  `viewSafeAreaInsetsDidChange` and before a layout is applied (`notePaneSizes`,
  `WebViewPool.panesMayChange()`), in the same turn and before the web view has its new size, so
  the page answers from the layout the reader saw. One read per change: every later notice of
  the same change (the resize, its passes) keeps it, until the check that follows has run.
  Rejected: an anchor kept up to date on every scroll end (a page script and work on each scroll
  for every page, for a fold that is rare), and reading at the resize's start (too late, above).
- **`Tab.contentMode` is the mode of the page that shows**, set when a navigation commits (it was
  set when it started, so a failed or download navigation could flip Desktop Site's checkmark).
  A page from the back-forward cache keeps the mode it was loaded in: after a back or forward,
  and in every check, the page's `navigator.platform` (`MacIntel` only in desktop mode, per
  document) corrects it, so Desktop Site's state and the next check match what is on screen.
- **Hidden tabs switch lazily**, when they are attached again (`contentModeAttachDelay`, 0.15 s,
  after the layout that sizes the pane), by the same rules. Nothing runs for tabs off screen.
- **Responsive pages are not skipped** (`contentModeSkipsResponsivePages`): on an iPhone, WebKit
  honors the meta viewport in both modes, so the switch matters only for sites that serve by user
  agent, and that can't be told cheaply.
- **Perf cost:** nothing at launch, on scroll or during the fold's animation. A settled pane
  change compares two values per attached tab, after one message per page on screen at its start
  (the place). A safe area change costs one layout decision (`DuoLayout`, no views touched).
  Only a page in the wrong mode runs the probe (one IPC) and the reload. Signposts:
  `contentMode.switch` (interval, reload to crossfade), `contentMode.kept` (event, with the
  reason), `contentMode.paneChange`, `contentMode.place` and `contentMode.restore` (events). The
  same steps are in the log (categories `contentMode` and `duo`), with sizes and how the anchor is
  found, never a page's text, ids or address (a debug build names the anchor's id).

## Corners concentric with the display (2026-11-28)

Owner, on the iPhone Duo: the outer screen's side-bar panel "has a background that gets its
corners cut off by the screen's physical round corners ... only the corner area on the right
side. On screenshots the issue isn't visible." The panel had fixed 28 pt corners 6 pt from a
59 pt display corner; concentric would be 53.

- **Chosen: UIKit's concentric corners** (`UICornerConfiguration.corners(radius:
  .containerConcentric(minimum:))`, iOS 26, public), as `Glass.Shape.concentric`. Apple's rule
  (WWDC25 "Get to know the new design system") is fixed, capsule or concentric, with a capsule
  and extra margin near a phone's edges; UIKit works the radius out per corner from the display's
  own corners, so every device is right without a table of radii (measured: docs/research/notes.md,
  "Concentric corners"). The display's radius is never read from private API.
- **The side-bar panel** (`VerticalBarBacking`; removed 2026-11-29 with the panel, see "Duo outer
  screen: the side bar's own ground"): the backing now covers the screen with concentric
  corners of its own (it draws nothing), so it reads the display's radius at each corner and is
  the panel's container. The panel's outer corners resolve to the display's radius less 6 pt; the
  page side keeps 28. A corner is at most half the panel's width (36 pt in the 84 pt column), so
  where that is less than concentric the panel's ends move in from the top and bottom until the
  corner sits inside the display's, at most 18 pt (`FixedChoices.verticalBarPanelEndInsetLimit`).
  That is the system capsule's own answer in the same bar (24 pt from the bottom), and keeps 6 pt
  of glass under it. The shadow's path follows the four radii.
- **Split panes** on the inner screen: their corners are concentric with a 10 pt minimum, so the
  outer bottom corners take the display's radius and the focus ring runs along the screen's edge
  instead of being cut by it; the corners at the gutter and under the top bar stay 10 pt.
- **Audited and left alone** (masked captures on the SE, 13 mini, 17, 18 Pro Max portrait and
  landscape, and both Duo screens): the phones' pill and button bar, the switcher's bar and toasts
  are capsules with margin and clear the corners; the top band, sidebar, rail, side pane and the
  search sheet's bottom run edge to edge with square corners, which the screen rounds itself; the
  tab strip, the search dropdown and the Page Appearance card sit away from any corner.
- **Not chosen:** a fixed radius per device (breaks on the next device, and needs private API to
  read the display's radius); running the panel off the screen's edge (the owner asked for a
  floating panel); a custom mask path on the glass (glass takes its shape only from
  `cornerConfiguration`).
- **Cost:** resolved by UIKit on layout; the panel's frame and shadow path change only when the
  column or the display's corners do. No per-frame work.

## Haptics, phases 3 to 5 (2026-11-28)

The rest of the haptics plan (docs/research/haptics.md §7, "Phases 3–5 as landed"), after the
gallery, shell, strip and sidebar lanes merged. The rules in docs/ui-reference.md, "Haptics", are
unchanged.

- **A toast carries its cause's haptic** (`ShellToast.show(…haptic:)`), played on the toast's
  window as it comes on screen. An outcome that waits behind a sheet or the gallery now plays when
  it is seen, not when it happened (rule 10), and the call sites can no longer play one without
  the other. Translation failed changes from the bump to the warning: the user waited for it.
- **Try Again that fails again warns, through a count, not a flag.** `Tab.loadFailures` counts
  failed main-frame loads; `RetryWatch` compares it with the count at the tap and the failing
  address with the retried one. Tab observation folds the changes of one run loop turn, so an
  instant refusal can reach the shell with its start and end in one snapshot; a loading flag
  would miss it, the count does not. Another address typed meanwhile, a load that ends without
  failing or another tab on screen ends the watch silently; the gallery or a sheet over the page
  silences it.
- **Reopen is a light tap everywhere a tab comes back** (the gallery's menu and toast, the bar's
  toast, the menus, the start screen): the page appears, but often as a card to one side or
  behind a toast button that has no other answer. ⌘⇧T stays silent (rule 8).
- **The sidebar's resize arms like every other threshold:** `threshold` as the titles come in,
  `selection` as they go, and a flick that carries them in without arming plays `tap` as the
  spring starts (rule 3). The strip and the sidebar play one `drop` per reorder, not one per move.
- **Summaries end with `success` or `failed`** the first time a run is done or fails, and only
  while the summary sheet is up: a run kept behind a source says so when the sheet comes back.
- **Not done:** the drop of a link or tab from outside onto the strip or sidebar (no such drop
  exists yet) and a `BrowserCommands` file (none; key commands are already silent). Private-mode
  entry and exit keep their haptics for the private-mode lane.

## Frecency-ordered history index (2026-11-28)

Perf pass 3 found the address bar's history query linear in the pages that match: at 100k pages
the first two or three letters read ~25k index rows to keep 8 (8.3 ms, p95 12.1, off the main
thread, against a keystroke budget of 8.3 ms end to end). Measurements: docs/research/perf-pass-3.md,
"7. Bounded suggestion query".

- **The index's rowid is the frecency order.** FTS5 returns matches in rowid order and stops at
  a `LIMIT`. `historyPlace.searchOrder` is the stored frecency key (time-independent, `Frecency`)
  quantized to 2^-26 (about 0.06 s of visit time) and shifted 24 bits, the low bits telling
  apart pages in one quantum; it grows as frecency falls. Two external-content FTS5 tables use
  it as rowid: `historyRanked` (title, address; prefixes 1–4, as before plus 3 and 4) and
  `historyLead` (each address's first word, "github" for github.com/…; prefixes 1–8). A
  keystroke walks them best first and stops after the rows it needs: about as many rows as it
  shows, at any history size.
- **The ranking is unchanged, and tested on both indexes.** Two walks keep today's order:
  addresses that start with the text (the lead walk, `LIKE` on the address), then every other
  match, each by frecency. A full window also reads the rest of its last row's quantum and sorts
  by exact frecency, so pages a hair apart keep their order. `SuggestionRankingTests` pins
  today's results for a fixed history (host first, frecency, typed over linked, titles, variants,
  deleted and cleared history) and runs every test on the old query too; `SearchIndexTests`
  compares both indexes on 20k random pages (600 keystrokes, two window sizes) and on the edge
  cases the reviews found. Private tabs never record visits (`recordsHistory`), now pinned by
  `PrivateModeTests.testPrivatePagesNeverBecomeSuggestions`.
- **Triggers own the new column and both indexes**, so no write path changes: insert, visit,
  title, delete, partial and full clear, pruning. Exactly one update trigger runs per update, so
  an entry is always removed with the values it was made from. Clearing all history empties the
  indexes (`delete-all`) so compaction gets their pages back.
- **Migration v12 is cheap at launch and resumable.** It adds the column, indexes and triggers.
  Up to `FixedChoices.searchIndexInlineLimit` (2,000) pages move in at once; a larger history
  moves in the background after launch, `searchIndexBatch` (500) pages per write, each its own
  transaction, resumed on the next launch if the app quits. Until the last batch the address bar
  and the History screen read the old index, chosen per read from the read's own snapshot; the
  last batch drops the old index and its triggers. While both exist, the old index follows only
  title and address changes (it used to re-index a page on every visit).
- **Known limits, each never more work than the old query did on every keystroke:** a word of
  five letters or more in titles and paths (nine or more in a host's first word) merges its
  terms' doclists first; two words with few pages in common step through both lists; a host's
  first word with a non-ASCII separator inside it ("a—git") holds a second token the leads'
  anchored walk steps over; text past a
  host's first word that almost none of that word's pages continue (`github.io` among thousands
  of `github.com` pages) falls back to the address index (`historyPlace_on_address`, NOCASE),
  after `addressWalkScan` × the window; more than `quantumTailScan` pages inside one quantum are
  effectively tied.
- **Rejected:** a walk down the frecency b-tree checking each page against FTS (FTS5 has no
  cheap per-row check; a prefix past the prefix indexes rebuilds its doclist per probe);
  narrowing the previous keystroke's results (the next letter's best pages need not be among
  them); a materialized table of every address prefix (tens of rows per page). Stale keystrokes
  were already cancelled: `queryChanged` cancels the previous task and GRDB interrupts its read
  (`SearchIndexTests.aStaleKeystrokesReadIsCancelled`).

## Switcher open and close keep one stacking order (2026-11-28)

- **Chosen:** in the cascade, the cards later than the page's (on top of it at rest) are held above
  the moving page for the run, in a clip view over it, and go back among the others at the end, at
  the same place on screen each time. They wait beside the full-size page and slide to where they
  rest on the zoom's spring (on close, the other way). The page itself moves exactly as before. Why:
  the owner saw cards "jump on top of the previous one" and flicker; frames showed the next card
  drawn under the moving page and jumping over it on the landing frame, and the reverse on the first
  frame of a close (docs/research/switcher-open-motion.md).
- **Kept:** the page's motion and its settle measurement, the zoom (the stack scaled about the
  card, one spring), Reduce Motion's crossfade over everything, the grid (its cards never overlap,
  so nothing is held), no haptic on open.
- **The card stays under the page** (preview, shadow, edge): nothing appears on the landing frame.
- **Rejected:** the page riding inside the zoomed scroll view, sorted by `zPosition` above its
  card. The order was right, but its frame, read through the stack's zoom, crossed the settle
  rule's half point one or two 120 Hz ticks later than the old page's on the same spring
  (`gallery.show` about 16 ms more on the simulator). Also rejected: a crossfade at the landing (it
  hides the swap instead of removing it, and a SwiftUI-animation spring interpolates alpha over the
  whole run, not its end).
- **Cost:** a center and a scale for the one or two held cards per run step, and moving them
  between views twice per run; no layout pass. The stand-aside clearance is
  `FixedChoices.switcherStandAsideClearance`.

## A dismissal never changes the mode (2026-11-28)

Owner (TestFlight): "if I go to private mode, opens new tab but don't have it actually go
anywhere, when I dismiss the new tab slide up I'm back in regular mode … you could think you are in
private mode and not be." Edges, layouts and tests: docs/research/private-mode-edges.md.

- **Closing the search sheet never changes the mode.** The untouched New Tab's way back
  (docs/research/new-tab.md, "A stray '+' costs nothing") is kept only when the page it goes back
  to is of the new tab's kind (`NewTabRules.keepsWayBack`, `FixedChoices.newTabWayBackCrossesModes`
  = false). New Private Tab over a regular page, closed untouched, stays on the private start
  screen, with Leave Private on it; New Tab over a private page stays on the regular start screen.
  A private "+" over a private page still goes back to that page, and a regular "+" over a regular
  page as before. This overrules the new-tab lane's "a private '+' cancelled from a regular page
  goes back to that regular page": asking for the other mode is the explicit act, and nothing may
  undo it without the user seeing it. The cost is one tap (Leave Private, or Tabs) after a mistaken
  New Private Tab, on the screen the user lands on.
- **Leaving private is only ever a destination the user picks:** Leave Private, the Tabs side, a
  regular card or row, New Tab, Reopen Closed Tab or Archived Tabs, Close All Private Tabs, closing
  the last private tab, a link or search from another app, or a relaunch (private tabs are never
  kept).
- **The switcher's way back to the private start.** The switcher drops an empty tab on the way in
  (principle 7). When that tab was private, every exit without a choice (the empty space, Escape,
  Show All Tabs again) brings back a private start screen instead of a regular one, whichever list
  it shows then. It lasts one presentation and goes when a close empties the private list, so Close
  All Private Tabs never brings private back.
- **⌘T follows the window's mode** (`showsPrivateMode`), as the bar's "+" does: in an empty pane
  beside a private page it opens a private tab instead of ending the private split.
- **No setting.** A mode the user can lose without noticing is the one failure a private mode can't
  have (Safari and Chrome keep you in private until you leave it); one default is right for
  everyone.

## No mode switch on the strip or in the sidebar (2026-11-28)

Owner: "on iPhone Duo inner screen and iPad there's now a private toggle always showing, but I'd
prefer if that was more discreet. The toggle when the tab switcher comes up is a great place. I
just think it defeats our app's 'plain' goal." Supersedes the strip's and sidebar's switch in
"Private as a clear mode on wide screens"; one mode per window, Night and Horizon stay. Edges and
tests: docs/research/private-mode-edges.md, revision 2.

- **The tab switcher's Private | Tabs is the one visible mode control, on every screen.** The
  strip's trailing switch, the sidebar's and rail's Private and Tabs rows, their hairline and their
  long-press menus go (`GalleryModeSwitch` keeps only the switcher's style). iPad uses the
  inner screen's layout, so the same holds there.
- **The mode stays obvious without it:** Night chrome (band, strip, sidebar column, status-bar
  strip), the hand and "Private" in the pill, the private start screen with Leave Private, the
  sidebar's New Tab row reading New Private Tab.
- **Quiet ways in and out, no new chrome:** the "+" long press, the tabs menu and More, ⇧⌘N, a
  link's **Open in Private Tab** (new, `LinkMenuItem.openInPrivateTab`: web links on a regular
  page, right after Open in New Tab; a private tab with no opener, created private before it
  loads; the link's live preview still loads in the page's own mode), Leave Private, the
  switcher's sides, closing the last private tab, Close All Private Tabs (tabs menu, switcher
  More). On the sidebar layout the switcher is the tabs button's long press → Show All Tabs, a
  pinch in or ⌘⇧\, since the tabs button shows and hides the sidebar there.
- **The sidebar shows nothing about the mode** but its Night column: a "Private" header would
  only label, and the column and the pill already say it.
- **The lists follow the mode's own count:** the strip and the sidebar list one mode, so they show
  from that mode's second page tab (`updatePageTabCount` counts `showsPrivateMode`'s page tabs and
  runs on a change of mode too). One private page beside regular tabs has no list, as one tab
  never has. A list that comes or goes with a change of mode crossfades in place; only a tab
  opened or closed within a mode springs it in or out.

## Motion that answers at once: the switcher's zoom, its flick, the rest of the springs (2026-11-28)

- **Chosen:** the gallery zoom (Tabs button, swipe up's release, a card's tap) springs at
  `spring(0.3, bounce 0.1)`, was 0.42 / 0.06: 90% of the way in ~170 ms (was 242), at rest by
  ~0.3 s (was ~0.48), the stiffer spring being the faster start the owner asked for ("accelerating
  faster"). iOS's own card-to-app zoom and Safari's overview-to-page reach 90% in ~150-180 ms in the
  same capture. Damping 0.9 gives under a point of give on a full-screen travel: a physical
  landing, no wobble. Perf, simulator Release: `gallery.show` 499 → 333 ms, `gallery.openTab`
  514 → 347 ms (docs/research/motion-audit.md).
- **The swipe up follows the finger closer:** the tracking spring is `interactiveSpring(0.06)`, was
  0.12 (~35 ms behind a moving finger, now ~16), still carrying the finger's velocity into the
  release spring.
- **The two bars hand over apart in time** on a button or a tap (the page's bar and the switcher's):
  the leaving one fades on `spring(0.1)`, gone by ~80 ms, and the arriving one on `spring(0.2)`
  after 0.12 s, in by about when the page lands. Each opacity has one animation. Under the zoom
  spring both opacities rode the whole run and both bars read at once for ~100 ms (design review,
  three rounds). A swipe keeps its finger-mapped fades (the page's bar gone by a third of the way,
  the switcher's from half way). A zoom into the switcher turned back to the page fades the page's
  bar back in instead of popping it.
- **The switcher's flick decelerates at UIKit's `.fast`** (0.99 per ms), was `.normal` (0.998): a
  medium flick carried three cards and crawled for ~1.5 s more, which the owner called fabricated;
  the iOS app switcher's flicks are still within ~0.4 s. Snapping stays the system's projected
  stop rounded to a card in `scrollViewWillEndDragging`, one native deceleration, no second
  animation. A flick that runs past the first or last card keeps the system's target, so the stack
  runs into its rubber band and comes back, as iOS does, instead of braking onto the end card. The
  grid keeps `.normal` (one page per flick). **Rejected:** a rate between the two (0.995):
  measured exactly as `.normal`, UIKit honors only its two rates; driving the offset with our own
  spring (loses the system's deceleration, touch-down stop and rubber band for no gain).
- **Also quicker:** cards closing a gap `Spring(0.3, bounce 0.1)` (was 0.35), Back to the opener
  `spring(0.3)` (was 0.35), the intro's step change (exit 0.3 s, parts 0.42 s after 0.12 s, was
  0.38 / 0.52 / 0.16). The card edge on landing starts at 0.16 s for 0.12 s (was 0.24 / 0.14, timed
  to the old spring). **Kept:** the search sheet (Arc's own, measured), the bar swipe (retuned the
  day before), toolbar snap and hide, toasts, the splash, Reduce Motion's 0.2 s crossfade; the Duo
  inner screen's top bar, strip and sidebar are the Duo lane's.
- **Measured from now on:** `gallery.showFirstFrame` and `gallery.openTabFirstFrame`, the tap to
  the first frame the page moves, beside the two gallery metrics (unbudgeted). Simulator: 33 ms for
  the Tabs button (two 60 Hz frames: the tap's 13 ms of work and the render pipeline, the floor) and
  50 ms for a card (its turn takes ~22 ms, 16 of them attaching the tab's web view in `show`): one
  frame to win there next (docs/polish-backlog.md).

## The switcher's zoom moves on the first frame after the tap (2026-11-28)

- **Chosen:** a zoom started by a button or a tap (Tabs, a card, Done) runs as a Core Animation
  spring, `UIView.animate(springDuration: 0.3, bounce: 0.1)` (`Motion.galleryZoomSpring`, the
  same curve as `galleryZoom`). It starts in the render server at the tap's commit, so the first
  frame after the tap already shows the page moving. A swipe up's release keeps the SwiftUI
  spring, which takes the finger's velocity from the tracking spring.
- **Why:** with the held-card stacking fix and the other lanes of that day, the tap to the page's
  first moved frame grew to 50-66 ms (Tabs) and 66-84 ms (a card) on the simulator. Signposts
  split it: the tap's own turn was unchanged (13-17 ms; the hold itself 0-1 ms), the first display
  tick came ~23 ms after, and then the page held still for two more frames: UIKit's SwiftUI-
  animation bridge steps the values from the main thread, a frame or two behind the commit.
  Interleaved A/B on one host, same build otherwise: 33 ms (Tabs, Duo outer and iPhone 17) and
  33-50 ms (a card), was 50-66 and 66-84; `gallery.show` 333 → 300 ms (Duo), 350 → 317 (iPhone
  17); `gallery.openTab` ~339 → ~304 ms (docs/research/motion-audit.md, section 7).
- **The run's end stops both kinds of spring:** `stopSpringsWhereShown()` reads where the view
  shows, removes the layer's animations (the Core Animation spring) and sets those values with the
  zero-length animation that replaces a SwiftUI-driven spring.
- **Held cards keep the gallery's traits:** the clip they ride in over the page is always dark
  with the gallery's text cap, so moving a card in re-resolves nothing (`applyColors`) and, in
  light mode, it no longer lost its dark hairline while held.
- **Rejected:** holding the later cards a turn late on the way in (they lie under the full-size
  page, so a late hold is invisible): measured no gain, the hold costs under a millisecond.

## Screen Time website limits: WebKit's own controller (2026-11-28)

The backlog planned an `STWebpageController` per web view slot. Research (docs/research/notes.md,
WebKit) found that since iOS 26 every `WKWebView` runs Screen Time's webpage controller itself and
covers a page a parent's limit blocks with the system's view, the default
(`showsSystemScreenTimeBlockingView`). Plain targets iOS 27.2, so it adds no controller of its own.

- **No second controller:** a second one would record each visit twice and stack two covers, and
  it costs a view controller per web view. Zero cost per slot; public API only.
- **The base configuration states the default** (`showsSystemScreenTimeBlockingView = true`), so no
  later change turns the cover off by accident.
- **The cover is only a view:** snapshots and scripts still reach the page beneath. So a blocked
  page gets no thumbnail (its old one is removed) and no swipe snapshot, Find lists nothing, and
  the link menu offers nothing. `WebViewPool.isBlockedByScreenTime(_:)` lets the shell's other
  readers of the page (Reader, summaries, Translate, the side pane) do the same.
- **Open:** whether WebKit's controller records a private tab's usage is not checked. It has no
  public switch for that (`suppressUsageRecording` belongs to `STWebpageController`). Checking it,
  and the cover itself, needs a Screen Time limit on the Duo (polish-backlog, Device pass).

## The switcher's backlog pass (2026-11-28)

Eighteen items left by the stacking-order and timing lanes (docs/polish-backlog.md). The zoom's
spring, its held cards and the tap's turn are untouched; A/B below.

- **A zoom turned around hands the bars over at the turn.** `TabGalleryTransition.onReverse`
  tells the shell when a tap on the moving page turns a run; the page's bar then leaves or
  returns with the page (`galleryTransitionReversed`), where it used to wait for the landing and
  then `Motion.galleryChromeArrive`'s 0.12 s. Each animated change of the bar has a generation,
  so an older hide's end never hides a bar a newer change shows.
- **The gallery bar's fade-in outlives a quick rest.** A run that comes to rest heading to the
  switcher leaves the bar's delayed fade to finish (it is heading for the end value already);
  stopping it there set it to full in one frame. A run cut short still stops everything.
- **Page dots under the grid.** With more tabs than a page holds, a row of dots sits in the
  margin between the cards and the bar (no room taken from the cards, nothing moves when a second
  page appears). Marks, not a control; none in the cascade, whose cards peek from both sides.
  **Rejected:** a narrow peek of the next page (it moves the middle gap off the Duo's fold).
- **A sparse wide grid.** A width that fits four columns (a 13-inch iPad in landscape) with four
  tabs or fewer shows them as two columns, centered, at most 390 pt wide
  (`FixedChoices.tabGallerySparseCount`, `tabGallerySparseCardWidth`: one and a half thumbnails,
  still pixel for pixel on a 2x screen). The fifth tab brings four columns back in one crossfade.
  The Duo's inner screen shows two columns either way and is unchanged.
- **The cascade starts under a camera.** A sensor region the system reports below the safe
  area's top (`reservedRegions(kind: .occlusion)`) lowers the cascade's top; the card keeps the
  page's shape. Regions inside the safe area change nothing, and the grid ignores it.
- **A covered card's menu brings it to the middle.** The long press eases the stack to the
  card's resting place on the cards' own spring (`CardMotion.shiftScroll`, 0.3 s, frame by
  frame), done before the menu shows. **Rejected:** `setContentOffset(animated:)` (UIKit's
  timing, and it does not run without a screen, so it could not be tested).
- **A new tab's card watches its window's appearance** (the card's own traits are always dark).
- **Each profile's archive.** The switcher's Archived Tabs presents the shown profile's archive
  and shows when that archive holds something (`EngineTabs.hasArchivedTabs(in:)`, counted when
  the list shows). It used to be offered on the window's profile's list only.
- **Values.** The gallery's decided values are in `FixedChoices` (minimum grid card, grid aspect
  bounds, preview cache; its Reopen toast uses `toastDuration`); the appearance crossfade and the
  held page's overshoot are in `Motion`; `Motion.throwClose` and `throwCloseTiming` are gone.
- **Signposts.** `gallery.reorder` now also marks "lift" and "cancel"; VoiceOver's page scroll
  is a `gallery.scroll` interval ("voiceover").
- **Already done, removed from the backlog:** the moving page leaves at the visual settle (the
  settle watch ends the run there since the timing lane; a test now pins it). **Obsolete:** a new
  tab's zoom into the start screen (an empty tab is never a card since state rules principle 7,
  so no zoom ends on the start screen).
- **Left to the device** (docs/polish-backlog.md, Device pass): the first step under load, the
  vertical bar's system fade on a card's open, the covered card's menu and the camera on the Duo.
- **A/B against dev** (simulator, Release, one host, A and B interleaved twice, medians of 5):
  tap to first moved frame 33.0 / 33.0 ms (iPhone 17) and 33.2-33.3 / 33.3 ms (Duo outer) for
  Tabs, 33.1 / 33.1-33.8 ms and 50.0-50.2 / 50.1-50.2 ms for a card; `gallery.show` 316.6-316.7
  / 316.5-316.7 ms and 299.6-299.8 / 299.6-299.7 ms; `gallery.openTab` 305.3-305.4 / 303.7-304.0
  ms and 299.1-299.3 / 298.4-298.7 ms. Nothing moved. `gallery.scroll100` work p95 1.6-1.8 ms.
  Frames (6 and 12 tabs, both screens): no order swap, no pop, the bars never readable together.
  On the Duo simulator the camera sits in the vertical bar's lane, which the cards' clip already
  leaves out, so the cascade's top is unchanged there.

## The tab strip collapses with the address field (2026-11-28)

Owner: "the tab bar in the Duo inner screen and iPad is great now, however the bar under it can
shrink a bit along with the text field like it does now, giving us a bit more screen for the
page." Research and the full design: docs/research/strip-collapse.md.

- **One driver.** The strip's progress toward gone is the field's collapse progress
  (`ChromeCollapse.progress`), not the page's offset. Before, the strip followed the page's own
  offset over 44 pt and faded out by 26 pt while the field took 56 pt of the finger: three
  timelines, the strip blinking out ahead of the field, and half-faded strips after a snap back.
  Now field, band and strip finish together (`StripTuck`).
- **Tucked under the row's band, not faded.** The strip takes the band's own translation, so it
  rides on the band's bottom edge (its bottom 4 pt above the band's at every frame), and a plain
  rectangular clip at the row band's bottom (`StripWell`, `TopChromeGeometry.stripClipTop`) cuts
  it. Once all of it is under, it is `isHidden`. Why not alpha: Liquid Glass does not follow a
  superview's fade reliably on the device (the reason the phone's pill sinks off screen), and a
  strip at alpha 0 with its glass still drawn is an empty glass bar under the slim band, the
  "bar under it" the owner wants gone. Why not squash: text scaled in one axis looks broken.
- **The mid-page rule stays, as a latch.** The page's obscured top is the slim band in every state
  ("The page's top inset never follows the bar"), so a strip shown mid-page would cover a fixed
  header. Once the field has fully collapsed with the page's top out of view, the strip is
  latched under the band; the page's top coming back into view releases it, 1:1. A tap on the
  slim band, the pointer on it and a drag arriving at it release it too (explicit asks); the
  strip then follows the field from where it is, so it never jumps. Showing another tab keeps
  the strip as it is on screen.
- **Not taken:** a slimmer strip of favicons while reading (more chrome, not less, and no
  browser does it: Safari, Firefox and Chrome hide their tab rows with the toolbar); moving the
  page's top inset with the strip, as Safari does (WebKit relayouts fixed elements on every inset
  change, and the page would jump); keeping the strip on screen whenever the bar is expanded
  (covers headers mid-page). The sidebar (Left, Right) does not change: it sits beside the page,
  and narrowing it would relayout the pages.
- **Cost:** per frame, the strip's transform (as before) and the band's; no constraint or layout
  pass. While reading the strip's glass is not rendered at all (it sat at alpha 0 before).
  `scroll.step` now spans the whole scroll callback, the band and strip update included.

## Split focus: the other pane dims, no border (2026-11-29)

Owner: replace the blue border on the focused pane with a subtle dim of the unfocused one, like
Ghostty's `unfocused-split-opacity`. "Just dim a little bit, too much will defeat the purpose of
the feature."

- **A veil, not alpha:** a black view over the page inside the pane's clip (`PaneSlot.veil`). The
  web view keeps its opacity, so nothing behind it shows through and WebKit's layers composite as
  before. One flat layer per pane; it changes only when the focus does.
- **Strength:** 0.10 by day (a white page at about 90%), 0.14 in dark mode (the same veil moves
  a dark page less, and a site that stays white at night still keeps 86%), in `FixedChoices`. The cue has to be seen at a
  glance and leave the other page as readable as it was.
- **Motion:** a 0.15 s ease when the focus moves, from the current value, interruptible. No
  haptic. A split opening or closing sets it at once, inside that change's own layout.
- **Accessibility:** under Increase Contrast or Reduce Transparency the veil is 0.20 and the
  focused pane keeps a 1 pt accent hairline (the border's successor there only). The veil takes
  no touches and is no accessibility element; VoiceOver reads the panes as before.
- **The whole pane dims, behind the top bar too:** the bar's glass shows the page under it, and a
  veil that stopped at the bar left a bright strip there while reading with the bar collapsed.
- **Corners:** the panes stay rounded cards, concentric with the display at the bottom (the
  corners lane's work is the card's, and the hairline's where it shows). Only the border went.
- **Rejected:** dimming with the web view's alpha (shows the paper through the page, and an
  alpha below 1 on a web view costs a group composite); a tint in the accent (reads as a
  selection, not as "not here").

## The page sheet's popover is one paper surface (2026-11-29)

Owner (Duo inner, dark): the sheet from "…" had "a weird outline on the top right". On a wide
screen the page sheet is a popover; the system drew its arrow and rim in glass around the paper
content, so a grey arrow and outline framed the card and the card's corner sat inside the glass
corner.

- **Chosen:** `PaperPopoverBackground`, a `UIPopoverBackgroundView` (`popoverBackgroundViewClass`)
  that draws card and arrow as one closed shape: filled with `Paper`, edged with
  `Palette.paperHairline` (the cards' edge, stronger with Increase Contrast); the shadow stays
  the system's, which follows the shape (a second one of Plain's doubled it). The content draws no
  background in the popover, so there is one surface and no seam. The card's corner is concentric with the cards
  inside (`Radius.large` + `Spacing.l`). The arrow stays where UIKit puts it, on the button: the
  corner beside it rounds less as it comes near, and closer still the arrow's side runs straight
  on into the card's side, as UIKit's own popovers did (an earlier clamp moved the arrow about
  7 pt off More on the Duo). Sizes in `FixedChoices.pageSheetPopoverArrow`.
- **Rejected:** the popover's `backgroundColor` set to Paper. It fixes the arrow, but the system
  then draws no rim and only a faint shadow, so over a page of the same paper (the start screen)
  the card's edge disappeared (captures, Duo inner and iPad). Clear content on the system's glass:
  changes the sheet from paper to glass, which the owner didn't ask for. No arrow: UIKit centers an
  arrowless popover on its source, covering the button, and nothing else in Plain floats unanchored.

## The lifted tab (2026-11-29)

Owner (Duo inner and iPad): a tab dragged in the strip "has some weird black backgrounds as I
drag"; later, "give the dragged tab a look like it's being pinched ... elegant and make sense to
the user". Reproduced on both: UIKit lifted the whole cell, the 44 pt touch target, as an opaque
square rectangle (black in dark mode) with the 30 pt plate inside it; the long-press menu lifted
the same rectangle, white below the plate in the sidebar.

- **Chosen:** `TabDragPreview`, the collection views' own preview hooks
  (`dragPreviewParametersForItemAt`, `dropPreviewParametersForItemAt`, and the context menu's
  highlight and dismissal previews) in one file beside the strip and the sidebar. The visible
  path is the plate (`Radius.large`, the plates' corner; the strip's 30 pt band, the sidebar's
  mark at the width the sidebar shows), so the system's lift and its shadow follow the tab's
  shape. The fill is the list's ground, resolved for the cell's traits: Paper or Deep Lagoon, Night
  in the private strip, the private column's own ground in the sidebar. A tab not on screen is a
  veil on glass at rest; lifted on a solid fill it reads as an object held above the page, not a
  see-through plate. The held feel comes from the system: the lift's scale and shadow, the gap
  the list opens where the tab will land (`insertAtDestinationIndexPath`), a tick per place and
  the drop haptic, and a settle into the same shape.
- **No × while held (Codex design review):** `UIDragItem.previewProvider` gives the moving tab a
  picture of the cell drawn without its × when the drag is asked for (the × hidden for that one
  drawing only), same shape and fill; the cell on screen keeps its ×, so it is there at rest, in
  both lifts and in every drop or cancel. Hiding the cell's × in `dragSessionWillBegin` was
  tried: the moving tab kept it (UIKit holds the picture it took at the lift).
- **Rejected:** a tilt or squeeze toward the finger. The lifted view belongs to UIKit inside a
  collection view; a hand-made transform would fight its lift and drop animations (a jump at
  hand-over) and need its own Reduce Motion path. A clear fill: the inactive plate's veil then
  showed the page through it mid-drag. A custom `previewProvider` image for the lift itself: a
  second picture of the tab to keep in step with the cell, for no gain over the cell itself (the
  held picture above only replaces it once the tab moves).

## Wide top bar: bare glyphs, Back and Forward always there (2026-11-29)

Owner, on the Duo's inner screen and iPad: "I'd like the buttons around the search bar to not
have that bubble-like background; the bare button glyphs are better. Also both forward and back
should always exist, just dim when not available."

- **Chosen: no glass behind the top bar's buttons.** Back, Forward, Tabs, New Tab and More sit on
  the band's glass as glyphs alone (`ButtonBar.setBare`), in ink (`Palette.ink`; white on Night
  in a private tab). The band already separates the row from the page, so a capsule on it was
  glass on glass. The address pill keeps its glass: it is the one field in the row. Phones and
  the Duo's outer screen are unchanged (their bar floats over the page and needs its glass).
- **Each button is still a full control:** a 44 pt slot, the pointer's highlight on iPad
  (`Pointer.highlight`), the button's own dimming while pressed, the long-press menus and the
  Large Content Viewer, as before. The glass views stay in place as the two groups' containers
  with no effect, so nothing moves between views when a window changes between layouts.
- **Back and Forward are always in the row** (`ControlRules.back`, `.forward`,
  `ChromeState.usesTopBar`): shown when they can act, otherwise dimmed and inert
  (`Palette.inkDisabled`, the system's disabled weight: 30% ink, 50% under Increase Contrast),
  on the start screen and in the reader too. The row's shape never changes, so the pill and the
  other buttons never shift. Before, Forward was packed out of the leading capsule until there
  was somewhere forward, and both left on Start so no empty capsule showed; without capsules
  there is nothing empty to show. The long press lists the history whenever a button is enabled.
- **Not changed:** Tabs and New Tab still leave the row on the start screen (principle 1: they
  would do nothing there), beside More, which never moves. The phones' bar keeps Forward out of
  the row until there is somewhere forward ("The phone bar is one row", below).
- **Cost:** two glass effects fewer on the wide layouts; nothing per frame.

## Duo outer screen: the side bar's own ground, translucent in the theme's color (2026-11-29)

Owner: "On the Duo outside screen, why does the side bar have a weird background? Remove that ...
that background is not proper, I don't like it, it's kind of pointless. It got added because I
asked you to make the actual sidebar background more translucent in the color it currently shows
in each respective theme. Make it a better feel than the solid color after you remove that other
bubble thing that is on top of it now."

- **Removed: the floating glass panel** behind the system's vertical bar (`VerticalBarBacking`),
  its shadow, its concentric corners and the end insets that kept them inside the display's
  (`Glass.Shape.concentric`, `FixedChoices.verticalBarPanel*`). It put a second bubble around
  the system's own button capsule and answered a request it had misread.
- **Chosen: the column itself is the surface** (`VerticalBarGround`), full height and edge to
  edge, square, so the screen rounds it. It is the theme's color as a veil at partial alpha
  (`FixedChoices.verticalBarVeil`: textured Paper or Deep Lagoon at 86%, Night at 90% in a
  private tab) over the page's own edge color (`WKWebView.underPageBackgroundColor`, what WebKit
  shows past the page's end; observed, so it follows a load, Page Appearance and the reader).
  In the 16 pt beside the page a little more of the page's color comes through, eased to nothing
  (`FixedChoices.verticalBarSeam`). The paper reads a shade lighter and softer beside a white
  page, a shade deeper beside a dark one, and the page meets a ramp, not a hard step. The hue
  stays the theme's on every page, and the system's status items keep their contrast.
- **The page never runs under the bar** (owner, kept): only its color does. Where no page shows
  (the start screen, the switcher) the ground is the theme's color alone.
- **Why no blur or glass:** nothing ever moves behind the column, so a material would blur a
  flat color at a real cost for the same picture; and the system's capsule in the bar is glass,
  which must not sit on more glass (docs/ui-reference.md). One flat layer, one blended veil and
  a fixed gradient, changed only when the page's color, the theme or the column does.
- **Accessibility:** under Increase Contrast or Reduce Transparency the veil is solid (the
  theme's color alone, no ramp).
- **Not chosen:** the plain solid column back (the owner asked for better than that); the page
  drawn under a translucent bar (the owner wants it beside the bar); a tinted material over the
  root background (a blur of one flat color is that color).


## Duo panes and the side pane: polish (2026-11-29)

Backlog bucket B4. What changed and why, for whoever touches the panes next.

- **The split's gutter starts under the top bar.** The 6 pt paper gutter ran to the top edge and
  showed through the bar's glass as a line. Each pane now fills its half of the gutter above the
  bar's bottom with its page's own background (`PaneSlot.gutterCap`, the color WebKit shows past
  the page's edges, watched while a split shows), and the page's top corner beside the gutter is
  square there. Behind the glass the two pages read as one surface; the gutter and the rounded
  cards start under the bar. The cap ends at the band's bottom as drawn now (read from the band's
  glass after each change of it, `updateSplitGutterTop`), so it follows the bar's collapse and the
  strip's tuck, and it carries the pane's dim. A mask over the web view was rejected (an offscreen
  pass per frame).
- **The focus ring** went with "Split focus: the other pane dims, no border" above; the backlog's
  thinner ring was not built.
- **A tab dropped on the pages opens in the other pane.** `PaneDropTarget` lies over the pages
  and takes part in hit testing only while a tab's drag is under way (`TabDrag.didBegin`), since
  the web views take drops themselves. Not split: the drop opens the split with the tab in the
  second pane. Split: the pane under the finger takes it; a tab already in the other pane trades
  places with it. The target is armed per drag and per window (the drag's own token; the store
  says which window holds the tab) and disarmed when the drag ends. It follows Open in Other Pane's rules
  (a split shows one mode; not while the side pane holds the second pane's place).
- **A phone on its side: the page runs edge to edge** (`pageSideBleed`). The panes were pinned to
  the safe area, so paper bars stood beside the page. The web view now reaches the screen's edges
  with the safe area's sides as obscured insets (`applyEdgeToEdgePageInsets`), so WebKit lays the
  page out between them with the page's own background beside it, as Safari does. Measured on an
  iPhone 17 on its side: 750 pt of layout in an 874 pt web view, the content 62 pt in. Counting
  the sides in the scroll view's safe area adjustment (`.always`) was tried and did nothing: the
  content stayed at the edge. The chrome's lane still comes from the safe area. Not beside the system's vertical
  bar (the Duo's outer screen: no page behind that glass, owner's rule).
- **Book pose: the pane's paper runs to the page.** Partly folded, the pane's view starts at the
  page's edge and crosses the fold; its header and content start after the fold
  (`SidePaneController.setLeadingInset`). The hairline sits where the paper meets the page.
- **One margin and one search field in the pane.** The header, Find's field, History's field,
  Clear… and History's cards all keep 16 pt from the pane's edges (`SidePaneMetrics.margin`,
  `HistoryView.paneMargin`). Find's field is History's: a card-colored capsule, 36 pt, a
  magnifying glass, the text.
- **The header follows the divider.** While the divider moves the header takes the width in view
  each frame, so expand and close stay at the trailing edge and the picker grows and shrinks with
  the column. Three small controls lay out per frame; the content and the pages stay frozen.
- **Expand and close sit as one group.** Their 44 pt targets overlap by 8 pt and close's symbol
  ends on the margin, which gives the picker about 15 pt more at Narrow.

## The page sheet's popover grows out of its button (2026-11-29)

Owner: "that same menu we fixed on the last TestFlight release needs to show with a nice animation
that matches our style in the app, smooth and performant." The popover (a wide screen: the Duo's
inner screen, iPad) came and went with the system's fade.

- **Chosen:** the system popover, presented without its fade, with Plain's own motion on it
  (`PagePopoverMotion`). The whole presentation (paper, arrow and the system's shadow) scales
  from `Motion.popoverStartScale` (0.8) about the arrow's tip on `Motion.popoverOpen`, the search
  sheet's spring (0.28 s, no bounce: a tap, not a flick; 90% in ~0.17 s), ended at 0.36 s
  (`popoverOpenRest`, 0.2 pt from rest; Core Animation's own settle ran ~0.1 s longer on a card
  that no longer moved). The paper is solid in 0.1 s; the content fades in with it over 0.12 s
  and settles its last 6 pt away from the button. Closing reverses it faster
  (`Motion.popoverClose`, 0.18 s, no bounce, to 0.8, gone in 0.12 s) under the system's own
  dismissal, started from the layers' on-screen values, so a close mid-open leaves from where
  the popover is. Reduce Motion keeps the system's fade (a crossfade).
- **Tuned from the frame strips** (Codex design review): the first build started at 0.6 with a
  0.08 bounce and the content 40 ms behind the card; it read as staged, and the strips showed two
  frames of blank paper before the content.
- **What moves:** the presentation's container view (API), which holds only this popover, its
  shadow and an invisible dimming view, about the tip of Plain's own `PaperPopoverBackground`.
  The first build scaled one of UIKit's own popover views found by walking its private
  hierarchy; the frame strips (iPad Pro, 60 fps and 1/20-speed stills) showed the shadow is a
  separate view beside it: a full-size grey box for two frames before the card, and a grey ghost
  for ~10 frames after it closed. The container takes the shadow with it and needs no private
  view. When the paper isn't found (a popover drawn some other way, a future UIKit), nothing is
  scaled: the container fades in as the system's fade does and closes under the system's fade
  (`PagePopoverMotionTests`).
- **How:** explicit Core Animation springs on transform and opacity only. The layers' own values
  stay at identity and 1, so UIKit lays the popover out as always (content size, keyboard,
  rotation) and nothing is laid out per frame; the animations are added in the tap's own commit
  (`viewIsAppearing`) and run in the render server. The presentation is complete at once, so the
  tap outside, the pass to the keyboard and accessibility work from the first frame.
- **Rejected:** a custom presentation (`UIViewControllerTransitioningDelegate` with
  `.custom`): Plain would have to place the popover, keep it clear of the keyboard and the
  screen's edges, dismiss on a tap outside and tell VoiceOver, all of which the system popover
  does. An animator on the `.popover` style: UIKit doesn't promise to ask for one there. Changing
  the layer's anchor point to the tip: it moves the frame under UIKit's layout.
- **Measured** (simulator, iPad Pro 13", Debug, one binary, 7 opens each; the system's fade is
  the Reduce Motion path): More's tap to the sheet's first frame handed to the commit
  (`pageSheet.firstFrame`) 24 to 25 ms on both paths: no new delay. `pageSheet.show` ends at
  232 ms with the system's fade and at 389 ms here (the growth's 0.36 s); the card is 90% of the
  way 0.17 s after its first frame. The menu takes taps from its first frame: it is presented
  without a transition, and the layers' own values are at rest, so hit testing sees the
  finished layout (a tap in the first ~0.15 s lands where the menu rests, not where it is drawn).
- **Not a cause of slow UI tests:** an earlier capture run waited ~120 s per XCUITest step. On
  one host, `dev` and this branch ran the same capture test with the same idle waits (~1.4 s per
  step, 41 s and 48 s in all), and every animation here is removed or the popover is gone when it
  ends; the slow run was the host.

## The phone bar is one row (2026-11-29)

Owner: "on regular non-Duo iPhones the bottom bar is kind of crowded. Research and design a nicer
one, more fitting to our 'Plain' app name, while not taking away any features the user already
has." Three options were prototyped, captured on four phones and reviewed three times
(docs/research/phone-bar.md). The owner picked option A on 2026-11-29.

- **Chosen:** one row, `[‹] [ pill ] [⧉ ⋯]`, on every iPhone without the Duo's bars, upright and
  on its side. Forward joins Back's capsule only while there is somewhere forward. The bar goes
  from two rows and seven glyphs to one row and four; the page gets 54 pt back (136 pt of chrome
  at rest on an iPhone 17 becomes 82 pt). The Duo's outer screen (vertical bar), its inner screen
  and iPad (top bar) are unchanged.
- **This partly reverses "New Tab in the bar, in Share's slot" (2026-11-27).** That decision put
  a "+" in every bar because New Tab took a trip to the switcher. On a phone the "+" now costs
  more than it gives: with it the pill on a 375 pt phone would be 155 pt (111 with Forward). New
  Tab stays one step from every page without it: a tap on the pill and a new query (it opens in a
  new tab, and Back returns), the page sheet's first tab chip (two taps), the first item of the
  long press on Tabs (one hold; the one-time tip there now reads "Touch and Hold for New Tab and
  More"), the card past the last tab, and ⌘T. The Duo's bars, which have the room, keep the "+".
  Principle 8 holds: still at most one New Tab button on screen (`ControlRules.newTab`,
  `moreNewTab`).
- **Forward is an explicit exception to hide-in-place** (state rules, principle 5); the wide top
  bar instead keeps it in its row, dimmed (same day, above). Kept narrow: only the pill's leading end moves; Back, Tabs and More are
  anchored; one spring (`Motion.reflow`) with Forward fading in where it lands, laid out once; at
  once under Reduce Motion. While a finger is on the bar the change waits
  (`ControlRules.forwardHeld`, `BarTouchTracker`): a Forward that should leave stays, dimmed, and
  one that should arrive waits for the lift, so a touch never ends on something that moved.
  Rejected: a fixed second slot (the empty slot is what made the bar read crowded, and costs the
  pill 44 pt on every page); Forward only in the page sheet (two taps for a navigation button).
- **The narrow pill keeps the site in sight**, by measured width, never by device: the Page
  Appearance glyph gives the host its room (Site Settings and the page sheet keep the control);
  a private page cuts the host at its head and keeps "Private" until fewer than ten host
  characters would be left (`FixedChoices.privatePillKeepsHostCharacters`), then keeps the mark
  alone. The collapsed pill takes the whole row once the collapse rests (and narrows before the
  capsules show again), so the reading pill is as wide as before and never lies over a capsule. These
  rules apply only between the phone bar's capsules (`AddressPill.fitsNarrowRow`); the Duo's
  pills are as they were.
- **A dimmed Back on the phone bar's private glass is half white** (`Palette.privateGlyphDimmed`), set through
  the button's color transformer: UIKit dimmed a disabled button's color a second time, and a
  lone dimmed Back on Night read as an empty capsule.
- **VoiceOver** reads the row Back, Forward when it shows, the address, Tabs, More (by place until
  2026-11-29, now in that order by the row's own container; "Chrome gaps" below). The address
  keeps its New Tab action.
- **Rejected:** B, one row without Tabs (Safari 26's shape, which Apple took back in iOS 27: the
  switcher out of sight is used far less); C, two rows with three buttons (tidier, not lighter:
  the same height); `[‹] [pill] [⧉ + ⋯]` (brings the crowding back on small phones).
- **Cost accepted:** New Tab is two taps or a hold instead of one tap, and on 375 pt phones a long
  host loses its start.


## A split is one tab entry; closing a half ends it; the tab list stays once shown (2026-11-29)

Owner, on the Duo and the iPad: "when I use the side by side tabs [...] the tabs on top should
mix into one tab with options to split them and turn them into single view each." "The app
behaves weird when I close a tab in split mode [...] once I close one of them the one left should
become a single view, not give me an empty tab on the closed one." "When I close tabs on the Duo
it closes the tabs bar, that shouldn't be." Plan, model and edge cases:
docs/research/split-tab-entry.md.

- **Looked at.** Chrome's split view (desktop, 2025) and Arc's keep the two tabs as one tab in
  the strip, which stays when another tab is chosen and has Separate, Swap and Close for each
  side in its menu; closing one side leaves the other as a normal tab. Safari on iPad has no
  pair: its Split View is two windows. Vivaldi tiles tabs but keeps two entries.
- **Chosen: the pair is a thing the store keeps** (`TabWindow.splits`, next to `panes`). Two tabs
  on screen are a split; a tab chosen while a split shows takes the whole window and the split
  stays one entry; a tap on the entry brings it back. Before, a tab chosen in a split replaced
  the focused pane's page and the pair was gone, and a closed half left its pane to a neighbour
  or to a start page, the "empty tab on the closed one".
- **One owner.** `TabStore` owns `panes` (what is on screen) and `splits` (which tabs belong
  together) and keeps them in step in one function (`settleSplits`); the panes controller owns
  only the views' arrangement. The lists read entries (`TabListEntries.make`).
- **Closing a half ends the split,** from anywhere (the entry's menu or close button, Close Tab,
  ⌘W, the switcher, a page closing itself): the page left takes the window, in one short spring
  (`beginPaneCollapse`: the page widens from its pane, a picture of the closed pane closes toward
  its edge; Reduce Motion: the picture fades). No close leaves an empty pane: a tab beside
  another takes its pane with it, and two start pages side by side are one. A half closed alone
  reopens as a tab of its own; a split closed whole (Close All Tabs, a closed window) reopens a
  split.
- **Where a split is managed:** the entry's menu (Separate Tabs, Swap Sides, Close for each
  half). The page sheet keeps Swap Panes and Close Pane.
- **Not chosen: one card in the switcher.** It would need a composed thumbnail and a second zoom
  path, and the switcher is also the phone's list, where the pair is two tabs. The two cards sit
  side by side and either brings the split back.
- **Not chosen: dropping a tab on the entry** to replace a half: the strip's drag is the system
  reorder session. Open in Other Pane does it.
- **The tab list stays once shown.** Safari on iPad and macOS hides its tab bar at one tab unless
  told to always show it (so closing the second tab makes the bar go, the moment the owner
  objected to); Chrome, Firefox and Edge on iPad always show the strip, one tab alone in it;
  Arc's sidebar is always there. The owner's earlier word stands for a window that never had two
  tabs ("if I have one tab, the whole bar shows, and this looks weird", 2026-11-27): no list. But
  a list that is on screen is where the finger is while closing tabs, so it now stays until the
  list's last tab closes (`FixedChoices.tabListStaysOnceShown`; `DuoUIState.tabListHeld`, per
  window and per list, each profile's tabs and the private tabs on their own; not saved: a cold
  launch with one tab starts without the list). Not
  chosen: always showing it on wide layouts (the 2026-11-27 objection), or a delay before it
  leaves (it would still leave under the finger, only later). It does not touch the strip's
  collapse on scroll: that hides the strip with the bar; this decides whether there is a strip.
- **Private:** a split is one mode, and each mode's list is held on its own: a private window's
  list stays after its second private tab, and goes when private browsing ends.
- **A page at its top stays at its top when its pane changes width, and only the reader's
  scrolling takes the strip away.** On the Duo's inner screen a split opening left both pages
  under their rest (logged: rest -118, then -84.5 and -74.67: WebKit lays a page out again for
  its new width and leaves it near its own top, the obscured inset; `keepPageTopUnderBar` only
  answers a move to exactly that offset), and the strip, which read every offset as the
  reader's, hid: the split's entry was gone the moment the split opened. Plain dev before this
  lane kept the strip (2 of 2 runs, Duo inner, a split opened from the page menu): the lane's
  pane changes (the panes laid out before the page attaches, store-driven pane changes) give
  WebKit the resize while a page rests at its top. Two rules at the root,
  per page scroll view, at its scroll callback (`PageScrollMark`):
  1. A page resting at its top whose scroll view changes width (its pane or window) is held
     there until WebKit's relayout for that size has landed (`PageScrollMark.holdsTop`): a move
     the reader did not make within the chrome's height of its rest goes back to the rest in the
     same pass, before anything is drawn (`UIScrollView.holdPageTop`). The hold ends with the
     reader's move (finger, coast, bounce, pinch), a move farther than the chrome (the page's
     own), or the run loop turn in which the page came to fit its new width (WebKit sets the
     content size and the offset apart in one update), and never outlives
     `FixedChoices.pageTopHoldLimit` (a backstop for a page that stops fitting its width; each
     resize's hold has its own generation, so a late release never ends a newer one). No hold
     starts without a width change, so
     a page's own scroll at its top (a smooth scroll, an accordion that scrolls to its heading)
     is never undone (Codex code review: content size alone does not prove a relayout).
  2. While held, the strip keeps the share it had: a relayout's move can bring the strip out,
     never send it under. Outside a hold the share is the offset's, so a page's own scroll still
     tucks it (Back to a scrolled page, an anchor), as docs/research/strip-collapse.md rule 3
     says. It is measured from each scroll view's own rest (`-adjustedContentInset.top`), not the
     bar's geometry, which changes a pass before a page's inset in a fold or with the strip
     coming.
  Not chosen: putting the pages back on a timer after a resize (the first version: five passes
  over two seconds with the strip held meanwhile; it raced pages that reload for a new width,
  and a timer is no rule).


## The switcher opens on the mode on screen (2026-11-29)

Owner: "if I'm in an empty private tab and click the tab switcher it auto exits private and goes to
the regular tabs. it should stay in private if I'm in private regardless of the amount of actual
tabs open on private."

- **Chosen:** opening the switcher never changes the mode. It opens on the list of the mode on
  screen (`GalleryRules.listToOpen`): private stays private, regular stays regular, even when that
  list is empty once the empty tab is dropped and the other list has tabs. The same both ways: an
  empty regular tab with only private pages open opens the empty regular list. A split's empty
  pane has the other pane's mode. With no tab on screen the old fallback stays (the regular list
  while it has tabs, else the private one). Every way in (the tabs button, the swipe up, Show All
  Tabs from the tabs menu or the sidebar, ⌘⇧\) goes through `presentGallery`, so one rule covers
  them all.
- **The empty list is the existing empty state:** the mark, "Private tabs show up here, and Plain
  keeps no history of them." and New Private Tab; the Private | Tabs switch under it shows the
  regular count, one tap to leave. Nothing new was drawn.
- **The screen under the cards stays private:** dropping the empty private tab used to turn the
  chrome, the start screen and the status bar regular under the fading switcher. While the
  switcher's way back to the private start (rule 4 of docs/research/private-mode-edges.md) is
  live, `showsPrivateMode` stays true with no tab on screen, so the window keeps Night until a
  choice is made; when the switcher leaves with nothing on screen the chrome follows the mode it
  lands in.
- **Supersedes** state rules §6 "List shown first" as written on 2026-11-28 ("never open on an
  empty list when the other one has tabs"). That rule hid a mode change inside a look at the tabs.
  Closing the last private card still moves to the regular list (an explicit close, unchanged).

## An empty tab is a tab (2026-11-29)

Owner: "if I am in a new tab and click the app switcher the new tab should show as a new tab in
the tab switcher and the animation should be propers basically seems like a new empty tab right
now is not considered an actual tab but it should be it's just empty and also we should be able to
open many new tabs as we want". ("App switcher" is Plain's tab switcher.)

Supersedes docs/state-rules.md principle 7 as it stood ("Empty tabs are never left behind", from
the state-rules pass of 2026-11-26: an empty tab was dropped when left, reused by New Tab, never a
card, a neighbour or one of the `others`), the parts of principle 8 that hid New Tab on Start, and
the switcher's "way back to the private start" (`NewTabRules.galleryExitShowsPrivateStart`, from
"The switcher opens on the mode on screen" earlier the same day), which only existed because the
switcher dropped the empty private tab on the way in.

- **The model.** `TabStore` always kept a tab with no address as a tab; the "never counts" rule
  lived in the shell (`EngineTabs.pageEntries`, the counts, the drop in `show` and in
  `presentGallery`, the reuse in New Tab and the gallery's "+", the discard of blank saved tabs at
  load). All of it is gone: every tab is listed and counted. `EngineTabs.isEmpty` stays, as the
  rules' `start` (the start screen shows; nothing to reload, share or find).
- **What still sets an empty tab apart, because it has nothing in it.** Its close joins no recently
  closed batch (`TabStore.closeTabs`, `recordClosed`): no Reopen toast, no undo; a split with an
  empty half reopens its page alone. The archive pass leaves it open (archived, it would bring
  nothing back). And the owner's rule of 2026-11-28 stays: a New Tab whose field closes untouched
  is a cancel of that New Tab (`returnFromUntouchedNewTab`): the tab it came from comes back and
  the new one goes with no trace. It now goes back to an empty tab too, not only to a page, since
  New Tab from Start adds a tab. Opening the switcher ends the field another way, so the new tab
  stays and is a card.
- **The card and the motion.** The card is the start screen in miniature: the shell draws the start
  screen as it leaves the screen, as a page's thumbnail is taken (`startScreenPicture`: the
  thumbnails' density, the strip a floating bar covers left out; memory only,
  `ThumbnailService.store`). Everything after that is a page's path: the page container's
  snapshot zooms into the card with the page's `contentTop`, and card to page grows the card's
  picture back into the live start screen (`cardPicture`). The owner saw a plain fade from an
  empty tab before (build 2611291514); there is no fade path for an empty tab now, and Reduce
  Motion gets the page's crossfade. Before a tab has its
  own picture (restored at launch) the mode's resting start screen as last drawn stands in, else
  the card's paper and mark (Night when private). The bar swipe shows the same picture for an
  empty neighbour, never its blank web view. Considered: a live miniature `EmptyTabView` per card
  (a view tree per card in the gallery's hot path, and it could not show exactly what the tab
  showed), and a generic paper-and-mark card for every empty tab (the start screen's sentence and
  buttons would vanish as the zoom lands: a jump).
- **A lone empty tab has its card.** The lead's default was the Tabs button "with an empty tab plus
  any other tab"; it changed to "with any tab", so one empty tab alone also shows Tabs and its one
  card, for one reason: the owner's rule of 2026-11-27 for one page tab ("Not having a tabs button
  when there's only one tab is weird too") applies to any tab once an empty tab is a tab, and the
  swipe up keeps one predicate with it (principle 3). Only with no tab at all (first run, all
  closed) is there no switcher; there the start screen's Search is the new tab, so no "+" either.
- **Kept: Leave Private on an empty private tab.** It replaces the empty private tab with an empty
  regular one (the private one goes with no trace): a one-tap way out of private from its start
  screen that leaves no private tab behind and adds none. New Private Tab, which adds one, is in
  the tabs menu, the page sheet's New Tab chip (the kind on screen) and the private list's "+".
- **Kept: loading into the empty tab on screen.** A link from another app, a search from a widget,
  links dropped on the strip load into an empty tab of the same kind on screen, as typing in it
  would; that is not New Tab.
- **Persistence.** Empty regular tabs are saved and restored; an empty last tab comes back on
  screen. Private tabs are never kept, as before.
- **Cost.** Drawing the start screen when an empty tab leaves the screen or the switcher opens over
  it: one `drawHierarchy` of a few views at about 2x on the main thread (docs/perf-log.md, empty-tab
  lane). Stale until the next draw after a change of appearance, as page thumbnails are.
  (Superseded the same day by "Empty-tab cards are drawn at rest".)

## Private web views say so through the content-rules seam; Clear History and Data reaches the pool (2026-11-29)

`UserContentRules.apply` now carries `isPrivate`. The pool knows the kind at every call (a tab's
web view, its popups, a link preview opened from a tab), so the shell no longer scans its private
tabs to find out whether a controller is a private one (`SessionContentRules`). The scan was a
cost on every main-frame navigation and wrong for a link preview, whose web view is in no tab: a
private tab's preview got the regular blocking and cookie banner choice. Hidden pages (Browse for
Me) pass regular: they are no tab's page, and no page URL is applied to them.

On `LiveBrowsingDataClearer.siteSettingsCleared` each window's pool now runs
`siteSettingsWereCleared()`: it drops every remembered permission answer (regular and private),
ignores a read that started before the clear (it may hold rows that are gone), and drops the
private session's own choices (permissions, zoom, desktop or mobile, page appearance). Before, Site
Settings showed old answers until the page committed again, and private choices lasted until the
session ended. The private session itself stays: its tabs and website data are not site choices.
A permission request that was reading answers when the clear came reads again; a prompt answered
after the clear is a new answer and is kept (a private one in the private answers left); a
private prompt belongs to its own private session. The blocker also gives the cookie lists back to
open pages at once, as it already did the blocking lists. Left for later (polish-backlog): an
answer written in the milliseconds between Storage's delete and the pool hearing of it.
Kept: the permissions a site asked for while iOS had them off (`askedWhileOff`). They are no
answer the user gave; the row says Off in Settings, which stays true after the clear.

## Panes and side pane: the last gaps (2026-11-29, gaps-panes lane)

The four B4 items left in docs/polish-backlog.md, and the dark strip's two rings.

- **A tab drag ends when its session ends.** The strip and the sidebar post `TabDrag.didEnd` from
  `collectionView(_:dragSessionDidEnd:)` (`TabDrag.sessionDidEnd`), so the page area's drop
  target lets go at once. The drag item's release (`EndMark`) stays as the fallback for an end
  no list sees; a second end of the same drag finds nothing armed and does nothing.
- **Swap Panes: the pages tell accessibility where they are.** Reproduced in the simulator: after
  the two web views trade parents (slots of the same size) WebKit keeps reporting each page's
  old frame until the web view's own geometry changes. Posting `layoutChanged` and taking the
  web view out and back did not help. Chosen: on the next turn of the run loop the pool changes
  each moved web view's height by half a point and back in one layout pass
  (`WebViewPool.webViewDidMove`); the width stays, so the page does not reflow. The pool owns the
  web views, so the nudge is its method, and the shell only says which tabs moved. On the
  device, VoiceOver should confirm it (Device pass).
- **The split's dim is measured.** `IPadSplitTests.testTheDimShowsOnThePaneWithoutTheFocusOnly`
  reads each page's mean brightness from a screenshot of its web view (veil included, whatever
  orientation the picture comes in): the pane without the focus at 0.9 of the focused one
  (± 0.05), the dim moving with a tap, and the lone page after Close Pane as bright as a focused
  one. A whole-app screenshot comes back in the device's portrait axes in landscape, so it was
  not used.
- **The side pane mirrors as a whole in right-to-left.** `DuoLayout`'s x is measured from the
  leading edge: its frames reach the pane, the pages and the bar through leading and trailing
  constraints, so in right-to-left the pane already rested at the left with its header mirrored.
  What the pane sets by hand did not mirror: the divider's transform, its mask, the page's fill
  and veil, the strip and the handle, the touches and their direction, the open and close slides,
  the edge it slides from and its swipe. Mid-move the card jumped to the right and its header
  slid under the top bar. They now go through `sidePaneDirection` (1 or -1) and
  `sidePaneScreenRect` (+SidePane). Rejected: pinning the pane's inside to physical left and
  right (the first try): it fixed the header alone and left the pane on the wrong side mid-move.
  The design review of the captures found the header sliding under the bar's More, New Tab and
  Tabs while the divider widened the pane (both directions: the bar keeps its lane until the
  rest). Mid-move the header now steps under the bar's row once the column passes the lane's
  end, as it rests there (`sidePaneHeaderTop`, one constant; the content holds its top).
  Follow-up (lead): the edges in right-to-left. The swipe back to the opener takes the leading
  edge, the right one, where the system's and WebKit's swipe back are (`OpenerEdgeSwipe`), and
  its page, the opener under it and the pop's shadow move toward the left; the side pane keeps
  the trailing edge, the left one, so no two share an edge. The bar swipe keeps its offsets
  along the reading direction and mirrors them on screen: the next tab comes from the left, as
  the strip lists it, and the previous one is a swipe to the left. Both edges follow a change of
  direction (`registerForTraitChanges`). `GestureTests.testEdgesAndTheBarSwipeMirrorRightToLeft`.
- **The dark strip's lift: one ring.** Measured on the iPad's dark strip with the menu held open:
  the lifted tab's Lagoon ring ran a pixel thinner around each corner, stepping back to full
  width where the corner's curve ends, which read as a second edge just inside the ring. The
  plate's continuous corner (`Radius.large` on a 30 pt plate) is not the shape UIKit cuts a
  lifted view to: a circular path, a 9 or 9.5 pt radius for both, and no shadow all left the cut
  as it was, while a path one point wider cleared the ring. Chosen: the tab on screen, the one
  opaque plate with a ring, lifts cut `FixedChoices.liftedTabRingRoom` (1 pt) outside its ring on
  a clear ground (`TabDragPreview.parameters(ringedPlate:)`); the ring is then the plate's edge as
  the cell draws it, and the clear room shows nothing. The other tabs keep the plate's path on
  the list's ground, as before: their veil needs the solid ground, and their hairline loses
  nothing a pixel can show. Rejected: the ground under the wider cut (it drew a dark line outside
  the ring) and a smaller radius for the strip's plates (a change of the resting look that did
  not fix the cut).

## Empty-tab cards are drawn at rest (2026-11-29)

Follows "An empty tab is a tab" (same day), closing its four known gaps (docs/polish-backlog.md):
⌘⇧\ did nothing over a New Tab's open field; a card drawn under the open field showed the
keyboard-up start screen until an idle draw; start pictures went stale after a change of
appearance, text size, profile name or shortcuts; and after a relaunch the first card-to-page grow
swapped the card's paper and mark for the live start screen at its start.

- **One picture per look, drawn at rest.** Every empty tab of a mode and profile shows the same
  card, keyed by everything it shows (`startPictureKey`: mode, appearance, text size, contrast,
  bold text, Reduce Transparency, size, safe area, the strip left out at the top, the sentence
  with the profile's name, the shortcuts). A private tab's look takes the window's profile, as its
  live screen does (private tabs belong to none). A tab keeps no picture of its own. The live start
  screen draws its look's picture when it leaves the screen at rest or the switcher opens over it
  at rest (`drawHierarchy`, as before), so the zoom lands on exactly what moved. Any other time
  (under the open field, after a relaunch, after a change of look) a resting copy draws it:
  `EmptyTabView(resting:)`, never in the window, laid out with the keyboard down inside the live
  screen's safe area, and drawn with `CALayer.render(in:)`. Measured on the iPhone 17 simulator
  against the live screen: the same picture (masks, shadows, gradients and the paper pattern
  render), about 14 ms at full size; `drawHierarchy(afterScreenUpdates: true)` off screen gave the
  same picture in 35 to 62 ms. Considered: drawing the live screen at idle (the old prewarm,
  racing the first open), and laying the live screen out at rest for a moment to draw it (a frame
  of the wrong layout on screen).
- **No invalidation to forget.** A card's revision is a hash of its look's key (and of a fresh live
  draw), so a new look is a new revision: the card asks again and gets a fresh picture. Pictures
  for looks no tab of any profile has any more are dropped. A trait change, Reduce Transparency,
  a tab change or a profile rename
  schedules an idle pass (`FixedChoices.startPictureIdleDelay`, the spare gallery's second, in the
  default run loop mode, never under a transition or a bar swipe) that draws the missing pictures
  and reloads the kept gallery, so the switcher's open and a card's tap do not draw. The page on
  screen also takes a fresh thumbnail after a change of appearance, text size, contrast or bold
  text; other pages' wait for their next visit (a page off screen may have no web view to draw).
- **⌘⇧\ over the open field.** The key follows Show All Tabs' predicate alone, the field open or
  not, as in Safari (`ControlRules.allows`). The field closes at once (`closeFieldForSwitcher`:
  no shrink of its own, the frost gone with it) and the page zooms into its card as from rest; a
  New Tab's resting picture is what zooms, so the card it lands on is what moved. Opening the
  switcher is an end of editing other than the user's close, so a New Tab stays (as before).
  Other sheets and alerts still take every key (`presentedViewController`); the search sheet is
  not a presented controller, so it never was what refused the key (the editing rule was).
- **Cost.** One off-screen draw per new look (regular and private at most), at idle. Nothing added
  to the switcher's open; the live draw when an empty tab leaves the screen is as before. Known and
  kept: a switcher opened within the idle second after a look change (a rotation, a theme flip)
  draws the missing picture before its zoom (one draw, about 14 ms on the simulator). The
  alternative, the old look's picture as a stand-in, would show the wrong size or colors on the
  card the zoom lands on.

## Test and tooling gaps (2026-11-29, gaps-tests lane)

- **UI tests tap in the window, never in the app's frame.** On the Duo's inner screen XCUITest
  reports the app's frame in the screen's portrait axes (669 × 951) while the window and every
  element are in the interface's landscape ones (951 × 669), so `app.coordinate(...)` landed off
  the screen. Every test now goes through `windowPoint`, `tapInWindow` and `windowFrame`
  (`PlainUITests/SmokeTests.swift`); on phones and full-screen iPads the two frames are equal, so
  nothing moves there. Taps whose purpose is to close something use the intent, not a place:
  `closeSearchSheet()` (the sheet's handle or Cancel, else a tap outside) and
  `tapOutsideOverlay()`. A blind tap near the top hit the address bar under a top bar.
- **`tapOutsideOverlay` reads where the bar is from the app's rule, not from the pill.** The app
  puts the bar on top where Tab Layout applies (`DuoLayout.tabLayoutAvailable`: a window regular in
  both size classes and at least 640 pt wide). The pill's place misled it: the start screen's
  Search button sits mid-screen and the first-run field rests up by the keyboard, so on an iPhone
  it tapped the bottom-left corner, on the sheet or a key, and closed nothing.
- **Tests use identifiers where a label is shared.** "Reload" is the pill's button and the page
  sheet's item: EngineTests picks `menu.reload`.
- **History on a regular width is the side pane** in FeatureSheetTests, as in SidePaneTests; the
  regular check reads the window's size class, not the Settings form sheet's (compact inside a
  regular window).
- **The page sheet's popover closes up its rows when the window is too short**
  (`FixedChoices.pageSheetTightSpacing`, `PageSheetController.fitPopover`). On the Duo's inner
  screen in landscape the tallest page menu needed 611 pt and got 565 under More: the last row
  was cut at the window's edge and the card scrolled, so `testPageMenuFitsTheScreen` was right
  and the app was wrong. Tight insets (16 above, 12 under) and the widest gap between rows that
  fits (7 pt there, never under 4). The check reads the presentation, not the size class (a
  popover's content is compact in a regular window), and runs before the first frame and the
  popover's growth; the regular spacing stays wherever it fits (every iPad, shorter menus).
- **Engine test captures draw the page's PDF** (`DarkPagesTests.capture`, `WKWebView.pdf`).
  `takeSnapshot` and `drawHierarchy` gave empty pictures in the package's test host (they read
  composited layers the host's window never shows); the PDF is painted by the web process. A
  hosted test app was the other way out, at the cost of a new target.
- **A turn keeps the reader's place** (fixed in the follow-up, same day). Two causes, both the
  app's. (1) The page insets waited for the turn's completion, while the panes took their new
  frames at its start: for the whole turn WebKit laid the page out at one orientation's frame
  with the other's side insets (688 and 216 pt on an iPhone 17, 298 on the Duo's outer screen),
  and the reflow lost the place (1,580 pt down came back at 1,200). Now each pane's insets are set
  in the layout pass that resizes its web view (`PaneSlot.onContainerResize`,
  `applyInsetsDuringResize`), never on a timer. (2) Even with the right widths throughout, WebKit
  keeps the place only roughly across two layouts (1,550 came back at 1,110). At the turn's start
  each shown page keeps where it is (`PageTurnAnchor`); back at the same size, page size and zoom
  the layout is the same, so the same offset is the same place, and the page goes back to it to
  the point. A move of the reader ends the anchor; a page's own scroll after the turn is left
  alone (the anchor stops one run-loop turn after it applies); a page moved between turns (its
  own scroll, find) or another address gets a new anchor; a page read at its top is the top
  hold's (`PageScrollMark.holdsTop`), one owner per place. Left: WebKit hears of a web
  view's new frame and of its new insets in two messages, so a width between them can show for a
  frame or two at the turn's start (Safari batches them with SPI). `RotationTests` checks the
  place to the point and that the page rests at no third width.
- **A phone on its side: the page between the safe area's sides, both sides** (follow-up,
  same day). The page laid out 750 pt wide (the obscured sides were right) but sat against one
  edge, with 124 pt of background on the other, and WebKit's viewport cut 62 pt of it (the page
  reported 688). `obscuredContentInsets` sets the layout's width; the scroll view's range still
  started at the web view's edge, and `.automatic` adjustment leaves a vertical scroller's sides
  out. The pool now gives the scroll view the obscured sides as its own horizontal insets with
  every inset change (`UIScrollView.followObscuredSides`, also the reader's), keeping the page's
  horizontal place. Checked both ways round (`RotationTests`: equal margins, page plus insets is
  the window), on an iPhone 17, SE and 17 Pro Max. The passing width at a turn's start stays
  (278 pt on an iPhone 17 turning upright, sometimes): WebKit hears of a web view's new frame and
  of its new insets in two calls, and either order leaves one width between them (the new frame
  with the old sides, or the old frame with the new); public API has no way to hand it both.
- **AppearanceTests closes the search with `closeSearchSheet()`**: the Duo inner failure was
  the test's tap, not the app (the chrome lane owns the app side of Appearance).
- **CI shards accept PlainTests as the bare target.** A hosted runner listed the target, not its
  tests, and the shard check stopped the third shard ("tests the shards don't know: PlainTests").
  The shards run PlainTests whole, so it is the same unit (`scripts/lib/smoke-shards.zsh`).

## Chrome gaps: the strip's release, the address handoff, the glyph's floor, VoiceOver's row, a pull to refresh lands at the top, the status area over a page darkened in place (2026-11-29)

Owner: "fix all known gaps and issues now". The chrome items of docs/polish-backlog.md.

- **A strip part way under the band comes out in a spring.** With the bar out and the page's top
  part way in view, the latched strip shows part way. Another tab shown (or any ask for the tabs)
  released it to the field's progress, which is 0 there, so it jumped the rest of the way out in
  one frame. With the field already out there is no bar spring to ride, so the release now
  animates the band and the strip to their new place in `Motion.stripRelease` (0.35 s, no
  bounce: at the bar snap's 0.25 s the first frames read as a jump in the design review; a crossfade under Reduce Motion), signposted `toolbar.stripRelease`
  (`releaseStripTuck`). Transform and alpha only; later frames set the same values, so the spring
  runs through. Rejected: a frame-driven settle inside `StripTuck` (a second spring driver for a
  move that never needs grabbing).
- **The pill fades off a host that is already whole.** Through the collapse the pill (text and
  glass) faded out over 0–0.4 while the slim band's host faded in under it over the same span,
  mirrored. The 30 fps strips showed why the capsule read empty for a few frames: the pill's
  glass keeps covering what is under it while it fades, so the host showed only once the pill was
  gone. Now the host (capsule and text, at the pill's place and size at every step) is whole by
  `FixedChoices.addressHandoffHostWhole` (0.2), and the pill stays whole until 0.39 and is gone
  by 0.4 above it (`addressHandoffPillFade`): in effect a swap in one frame, at a step where the
  two have the same place and size. Any longer fade thins the address, since the fading glass
  still covers the host (30 fps strips on the Duo's inner screen: four thin frames over
  0.25–0.4, two over 0.35–0.4; design review round 1 called the two blocking).
  Rejected: the host's text alone leading (tried first; under the pill's glass it still did not
  show), and moving the host above the pill (the band lives under the chrome's glass).
  `DuoLayoutTests` pins the order of the two curves.
- **The Page Appearance glyph keeps its place in the phone bar's pill unless the site would be
  lost.** It yielded whenever the whole host did not fit beside it, so on a 6.3" phone it came and
  went by site (`developer.apple.com` with Reload showing lost it). Now the host is cut at its
  head first, as a private page's is, and the glyph yields only when fewer than ten of the host's
  characters would be left (`FixedChoices.privatePillKeepsHostCharacters`, one floor for both).
  "…per.apple.com" still names the site. A page that is not secure keeps its rule (the warning
  shortens to its symbol first). docs/state-rules.md, "The phone bar".
- **The bar's row is one accessibility container in its order.** VoiceOver read the row by place,
  and the pill sits a point higher than the buttons, so the address came before Back; the glass
  container does not follow an `accessibilityElements` set on it or its content view. The pill
  and the button bar now sit in a plain view of their own inside the glass container
  (`ChromeRowView`, which passes touches on its empty area through), whose
  `accessibilityElements` read Back, Forward, the address, Tabs, New Tab, More (what shows of
  them) in the split row, the address first where the bar sits under or beside it.
  `StateRulesTests/testVoiceOverReadsTheBarRowInOrder` reads the tree.
- **A pull to refresh lands at the top.** A quick drag up from part way down a page, past its top
  and released while pulled, reloaded it, and WebKit put the reloaded page back a few paragraphs
  down, where its history entry last kept its place (`GestureTests/testAPullFromPartWayDownLandsAtTheTop`
  fails on dev: the heading 274 pt above its rest). Telling WebKit the top first changed nothing,
  measured on an iPhone 17 simulator: a script's `scrollTo(0, 0)` before the reload, and waiting
  for the page to rest at its top before reloading (which also delayed the reload). A load of the
  address on screen does it (`Tab.reloadAtTop`): WebKit treats it as the same page loaded again,
  replacing its history entry (no new step back) and restoring no place, and it revalidates the
  cache as a reload does. Only the pull uses it: the pull starts at the top, while the pill's
  Reload, ⌘R and the page sheet keep WebKit's reload, which keeps the reader's place. An address
  with a fragment (a same-document jump), a form's result and a page waiting to resend a form
  reload as before (a load would turn the POST into a GET).
- **The status area over a page darkened in place.** On a phone the page runs under the status
  bar and WebKit fills that area from the page. Over a page converted as it loads the fill is the
  converted ground, as over a page made dark (`DarkPagesUITests/testStatusAreaFollowsADarkenedPagesTop`:
  a solid and a glass sticky header, a page naming a white theme color, a page made dark). Over a
  page whose colors change while it shows (Page Appearance chosen over it, or Plain's appearance
  changed, no reload) WebKit kept the white it had: 1.0 brightness on dev
  (`testStatusAreaFollowsAPageDarkenedInPlace`), for a converted page and for developer.apple.com,
  which goes dark by its own design (reported `native` before and after). Nudging the obscured
  inset made WebKit recompute it for a sticky header but not for developer.apple.com; nudging the
  scroll position or the under-page color did nothing. So the pool marks a loaded page whose
  choice (or style) changed (`Slot.appearanceChangedWhileShown`), and until its next document the
  tab carries the page's ground as WebKit has it, `underPageBackgroundColor` (the converted color
  Plain sets, or the page's own), followed by observation (`Tab.statusGround`). The shell draws
  the status area in it (`updateStatusGround`, a plain view right over the page's web view in its
  pane, under the reader and the page state). A page as it loads keeps WebKit's own fill; the
  system picks the status bar's light or dark text from what is under it (white over the dark
  ground in the captures).

## UI test idle stalls: UIKit's, not Plain's (2026-11-29)

XCUITest waits up to 60 s before each step for "App animations complete". XCTAutomationSupport
decides that by counting `-[UIViewAnimationState animationDidStart:]` against
`animationDidStop:finished:`; plain Core Animation (the caret's blink, the glass's `match-*`
animations, layers Plain animates by hand) is not counted. A debug probe (`-PlainIdleProbe`,
`Plain/IdleProbe.swift`, docs/development.md) logs each UIKit animation state still open after
2 s with the stacks that added its animations. Every stall it caught on iPhone 17, iPad mini and
iPad Pro simulators had one of two causes, both in UIKit, and none was a Plain animation:

- **A context menu from a drag source keeps UIKit's drag lift open.** A long press on a link (the
  web view's drag), a sidebar row or a strip tab (the collection view's drag) begins a drag lift
  (`_UIDragSourceLiftEffect`) together with the menu. UIKit pauses the lift's property animator at
  0 while the menu is up, so the preview can still be dragged out of the menu, and holds a hidden
  view at (-500, -500) for it. The paused animator renders nothing and costs no frames, but its
  animation state stays open until the menu closes, so each step taken with such a menu open waits
  the full 60 s (`PrivateModeTests.testOpenLinkInPrivateTab`: 3 waits, 222 s and 234 s on an
  iPhone 17 simulator; the sidebar test in `SplitEntryTests`: past its 240 s allowance). Menus
  from buttons (Tabs, the pill, "+") do not wait. Kept: dragging a link or a tab out of its menu
  is how a tab reaches another window or pane, and the only app-side cure, turning the drag off
  while a menu shows, would take that away.
- **The software keyboard's minimize when XCUITest's typing switches the simulator to a hardware
  keyboard.** Mid-test, `UIKeyboardImpl hardwareKeyboardAvailabilityChanged` minimizes the
  keyboard to the iPad's floating shortcuts bar; the bar's glass backdrop
  (`TUISystemInputAssistantView`, `UIKBInputBackdropView`) gets `bounds` and `position` animations
  (0.383 s, the keyboard's own) whose stops never come, and the app never idles again
  (`FocusCaptureTests.testCaptureAddressFocus` on the iPad mini: 4 of 12 runs, 290 s with three
  waits against 40 to 55 s). Nothing is left on any layer: the animations ended, only UIKit's stop
  callbacks were lost. Plain has no hand in it: the call comes from a system notification, inside
  the keyboard's own animation. `PrivateWideTests.testASplitEndsWhenTheModeChanges` on the iPad
  Pro stalled the same way (right after typing into the field, nothing on any layer but the
  caret) in 2 of 6 runs, both before the probe counted animation states, so that one is the same
  cause by its pattern, not by a caught stack.

Not changed for users: no app code works around either. Considered: dropping the shortcuts bar's
groups from the address field (no bar, so nothing to minimize; it would take undo and paste away
from iPad users for a test artifact), and turning off drag interactions while a menu is open
(above).

**The test side (same day).** UI tests run on Debug builds no longer pay the keyboard's wait, and
the tests that pass `-PlainUITestNoMenuDrag` no longer pay the menu's; users keep drag and the
keyboard as they were.

- The keyboard: the probe's later runs caught the minimize's own stack. Each `typeText` flips
  `_UIDeviceHardwareKeyboardAvailabilityDidChangeNotification` twice (attached, then gone), and
  when the second flip lands inside the minimize's 0.38 s, the minimize's animation state (the
  keyboard backdrop's opacity and glass diffuse) is freed with a start never stopped; XCUITest's
  count never comes back to zero. The iPad Pro's `StateRulesTests` stalls
  (`testFailedPillAndFindReplacesTheBar`, `testLastPrivateCloseReturnsToRegularWithNoReopen`)
  start where the keyboard comes up too. Fix: in isolated runs of Debug builds the software
  keyboard never minimizes for a hardware keyboard (`Plain/TestKeyboard.swift`: UIKit's private
  `_shouldMinimizeForHardwareKeyboard`, `_allowMinimizeForHardwareKeyboard` and
  `+[UIKeyboard shouldMinimizeForHardwareKeyboard]` answer NO), so there is no minimize to
  interrupt. Release builds don't contain it, so users' keyboards are the system's. Tried first,
  per simulator, as the lead asked: iOS's `AutomaticMinimizationEnabled` (in
  `com.apple.Preferences`, `com.apple.keyboard.preferences` and the global domain),
  `SoftwareKeyboardShownByTouch`, and CoreSimulator's own hardware keyboard switch
  (`setHardwareKeyboardEnabled:keyboardType:error:`, off). The probe showed UIKit still deciding
  to minimize after each (`shouldMinimizeForHardwareKeyboard` = 1 on every attach), and the stall
  still came with three of them (iPad mini: `com.apple.Preferences` 1 stall in 3 runs, the
  switch 1 in 2, `SoftwareKeyboardShownByTouch` 1 in 1), so the simulators keep their defaults. Rejected: longer test allowances (the wait stays).
- The menu: `-PlainUITestNoMenuDrag` (`TestIsolation.disablesMenuDrag`, isolated runs only)
  turns off the strip's and sidebar's drag and WebKit's link drag (`_setDragInteractionPolicy:`,
  never), so a long press opens its menu with no drag lift under it. `SplitEntryTests` (no test
  there drags) and `testOpenLinkInPrivateTab` pass it; drag tests (`TabReorderTests`,
  `TabDragCaptureTests`, the panes' drops) never do. Rejected: closing the menu as soon as its
  action is chosen (the wait is inside `press(forDuration:)`, before any action), and finishing
  the paused lift from app code (it is UIKit's, with no public handle).
- A third cause, Plain's own, found while tracing the iPad Pro's `StateRulesTests` stalls (Find
  on Page, a new private tab): every start screen (`EmptyTabView`) fades its button and shortcuts
  when the keyboard comes or goes, the ones off screen too (another window's, one drawn for a
  card's picture). A fade started outside a window never reports its stop, so the app never
  idled again. A start screen off screen, or under a hidden or clear view, now sets its alphas
  without the fade; there was nothing to see.

## Top band polish: the smooth scroll's last step, the release spring a drag takes over, the handoff's exact match (2026-11-30, band lane)

The top band's polish items (docs/polish-backlog.md, "Wait" and "Phone bar").

- **A smooth scroll to the very top eases into the page's rest.** Under the top bar a page's
  top rests under the expanded bar, lower than WebKit's own top, and `keepPageTopUnderBar` moves
  a move to WebKit's top on to the rest in the same pass. A page's own smooth scroll to its top
  (`scrollTo({top: 0, behavior: "smooth"})`, a "back to top" button) is animated by WebKit and
  lands on WebKit's top, so its last frame was followed by a 72.5 pt step. Now a move that comes
  up from at most `FixedChoices.pageTopEaseReach` (120 pt) below, while the page was already
  moving up at the callback before, at most `FixedChoices.pageTopEaseFrameGap` (0.1 s) earlier
  (`PageScrollMark.previousOffsetY`, `time`), is taken as that last
  frame, and the page goes on to its rest in the scroll view's own animated move
  (`setContentOffset(_:animated:)`, which reports every frame, so the strip follows the page's
  top as it does under a finger). A load's first commit comes from above or nowhere, a history
  restore and an anchor jump from farther, and a short `scrollTo(0, 0)` from a page at rest has
  no move under way, nor does one that rested after a short scroll (code review, rounds 1 and
  2): they still land at once, before anything is drawn, as does
  every move under Reduce Motion. Measured: 30 fps strips on an iPad Pro 13" simulator, before
  the page and the strip stepped down in one frame, after they ease in over about 10 frames.
  Rejected: steering WebKit's own animation to the rest (no public hook into its target), and
  a UIView animation of the offset (it reports only the end, so the strip would jump).
- **The strip's release runs frame by frame, so a drag can take it over.** With the bar out,
  a release (another tab shown with the strip latched part way under) animated the strip and
  the band in a UIKit spring, which is additive: a drag or a scroll in its first frames set new
  values under it and carried the rest of the spring's offset along, so the strip sat off the
  band's edge for those frames (code review). Now the release is a progress,
  `StripTuck.releaseCarry`, run by a `SpringDriver` (`Motion.stripRelease`, now a `Spring`, same
  0.35 s and no bounce): the strip is never further out than it, so whatever starts during the
  release takes over from where the strip is drawn, and the band, the clip and the fade all
  follow the one value. This reverses the 2026-11-29 rejection of "a frame-driven settle" (that
  move then never needed grabbing; it does now). The driver runs the strip's own progress, so a
  second release during one keeps its velocity. Reduce Motion keeps the crossfade.
- **The address handoff matches exactly at the swap.** The host's capsule blended from the
  pill's shell toward its own size from the collapse's start, so at 0.4, when the pill goes, the
  capsule under it already had another shape. It is now exactly the pill's shell until the pill
  is gone (`TopChromeGeometry.hostShellSize`, `hostSettle`), then settles to its own by 1. The
  host's text takes the pill's text's center (off center when Page Appearance or Reload takes
  room) and its exact size from the two fonts (`AddressPill.hostTextPlacement`; the host's font
  is rounded to a whole point), then settles on its capsule's center after the swap. If the swap
  of the two glass shells still shows on the Duo, the text above the pill is the next step
  (polish backlog, Device pass).
- **The strip fades earlier as it goes under the line.** It faded only over the last third
  under the row band's line, so the last tabs showed as cut fragments under the pill, and a tab
  coming back out showed cut by the bar's edge. It now fades over `FixedChoices.stripTuckFade`
  (whole from three fifths showing, gone with a sixth left, a smoothstep). The clip still does
  the hiding.
- **The bar's glide at the side pane divider's rest** (capsules seen fading for a few frames) did
  not show in 30 fps strips of every rest of a divider drag on an iPad Pro 13" simulator; it goes
  to the owner's device pass.
- Design review (Codex, round 1) logged, not changed here: the strip's tabs still show as clipped
  remnants under the line for a few frames as it tucks (the clip is the tuck's design; the fade
  only softens it), the slim capsule keeps a page's lead ("Not Secure —", by design since the
  gaps-chrome lane), and the strip comes out as the page nearly rests after a smooth scroll to
  the top (it follows the page's top, rule 3 of docs/research/strip-collapse.md).
- **Strip in the row** (a Safari compact-style row in inner landscape) is a visible design change
  and waits for the owner (polish backlog, "Needs the owner").

## Dark pages: known limits (2026-11-30)

Looked at by B7 (2026-11-28), which fixed two (a border shorthand from one variable, a logo whose
`src` changes). These stay, each for a reason:

- **Anonymous `@layer` twins.** CSS can't add rules to an existing anonymous layer.
- **In-place CSSOM edits.** No event fires, and reading every rule to notice one costs more than
  it saves.
- **One late, large sheet rewritten in one go.** Slicing it leaves new content unconverted for
  longer, the worse trade.
- **A grey `fill` from CSS in a colored SVG logo.** Kept dark: a grey wordmark in the logo would
  vanish.
- **A theme class on a large subtree.** Taking fixes off one by one restyles on every body class
  change, which pages do while scrolling.
- **Closed shadow roots, `about:srcdoc` and `about:blank` frames, non-CORS pictures.** Out of a
  user script's reach.

## The status area over a page recolored outside the page container; a permission answer racing the clear (2026-11-30, engine2 lane)

- **A page back from the back-forward cache with a changed Page Appearance.** It reports the
  choice its script held; the pool gives it the current one (`reconcileDarkPages`) and its colors
  change in place, under WebKit's status fill from when it first showed. The pool now marks it
  changed in place (`Slot.appearanceChangedOnReport`), so the tab carries `statusGround` as for a
  page darkened while it shows. A page still loading (a page back from the cache reports as it
  comes back) is marked when its load ends, and only if the tab still shows the document that
  reported (its dark-pages token); a new document's commit drops the pending mark. Only a change
  of the appearance itself marks it, not one of who chose it (the default or the site).
- **A bar swipe toward a tab darkened in place.** The live preview gets its own ground view over
  its status area (`statusGround(for:width:)`, the same color and height as `updateStatusGround`),
  so the page slides in without WebKit's stale white; at the handoff the shell's own ground takes
  over in the same turn. Drawn once per gesture: the preview lives for one swipe. A picture
  preview (a tab without a web view) is unchanged: it is replaced by the restored page.
- **A permission answer racing Clear History and Data.** The pool heard of the clear only after
  Storage's delete, so an answer given in between could be written after the delete and survive.
  Storage now counts the clears that delete the permission answers (`sitePermissionClears`,
  bumped as the delete commits, on the writer). The pool reads the store's mark synchronously as
  the prompt goes up (`SitePermissionStore.clearMark`) and writes the answer once for all its
  permissions with it (`setAllowed(_:_:forSite:ifNotClearedSince:)`); the write checks the mark
  inside its own transaction and is dropped when a clear committed since. Read at the answer
  instead, the mark could already be the cleared one (the answer's task resumes after the user
  tapped, and the delete can commit in between; code review). So the rule changes: a clear while
  a prompt shows leaves its answer unremembered, whether the user answered just before or just
  after it; the page still gets the answer this once and the site asks again next time (the
  2026-11-29 entry kept an answer given after the clear). A prompt that starts after the clear is
  remembered as usual. Site Settings' own changes carry the mark too. Private answers are in
  memory and are replaced by the pool itself, so they had no such race.

## The default-browser card on the start screen (2026-11-30)

- **The start screen draws the card itself, in UIKit** (`EmptyTabView.Offer`): the card's
  sentence and button take the place of the start screen's sentence and Search button, beside the
  start screen's own mark, with a close button at the column's top trailing corner, level with the
  mark. It replaces FeatureUI's SwiftUI `DefaultBrowserCard` and its Debug preview window
  (`-PlainPreviewEmptyTabCard`, gone). Why UIKit: the start screen is a hot path (AGENTS.md), and an
  empty tab's card is a picture of the start screen drawn off screen with Core Animation's
  renderer (`layer.render(in:)`), which leaves out SwiftUI's drawing and a hosting view outside a
  window does not lay out. Drawn by the same view, the resting copy shows the card exactly as the
  live screen does (`EmptyTabCardTests.testDefaultBrowserCardIsInTheNewTabCard`). The start
  screen's spinnable mark stays: it is the same Stem mark the card showed, and one mark per screen.
- **The card's button is the one main button.** Search would have been a second filled capsule
  under it (ui-reference: one sentence, one main button); the field below is the search.
- **When it shows does not change**: `DefaultBrowserPrompts.showsEmptyTabCard()`, off until the
  owner decides on the default-browser entitlement. The shell reads it once per window and adds
  two conditions of its own: a regular start screen (private keeps its own title and sentence),
  and one whose sentence names no profile (that sentence keeps a search out of the wrong profile).
  Closing it posts `DefaultBrowserPrompts.cardDismissed`, so every window drops it and the empty
  tabs' pictures are drawn again without it (the card is part of `startPictureKey`).
- **Not in the launch that showed the intro.** The intro's last step is the same offer, so the
  card right after it was two prompts back to back. `IntroGate.markSeen` notes it for the process
  (`IntroGate.wasSeenThisLaunch`), and `showsEmptyTabCard` says no for the rest of that launch;
  the next launch shows it.
- **Captured by forcing it**: `-PlainForceDefaultBrowserPrompts` (Debug) on the real start screen,
  in `IntroCaptureTests.testCaptureEmptyTabCard` and `ClarityCaptureTests`.
- **Start screen polish.** The recede values are `Motion.startRecedeScale` (0.94) and
  `Motion.startRecedeDrift` (16 pt). The shortcuts' captions use the ink's secondary
  (`Palette.inkSecondary`), as the sentence does: the system's secondary label read lighter than
  the accent symbols over them. On the Duo the start screen's wash (its glow toward the bottom)
  continues under the system's vertical bar (`VerticalBarGround.setStartWash`, the same
  colors and stops from `EmptyTabView.glowColors`), over the start screen's height, instead of
  ending in a hard line at the page's edge; it goes with the start screen (a page, the switcher).

## Tab strip polish: one reload per action, "+N" at its edges, tabs as wide as their titles (2026-11-30, strip lane)

- **One reload per action.** A tap, close or menu action reached the strip twice: its own
  handler reloads, then the shell's tabs-changed pass (`tabsDidChange`) reloads again with
  nothing new. `TabStripViewController.reloadTabs` now compares the entries' order, the entries,
  the focused and other pane's tab and the mode with what it last showed and applies nothing
  when all match (signpost `tabList.reload`, `strip` or `strip.skip`; Debug builds show
  "reloads <applied> of <asked>" on the strip's view for `StripCaptureTests`). After a drag the
  shown order is the dragged one, so a move the store refuses is put back. Rejected: removing
  the strip's own reloads (the strip would then rely on the shell reporting every action it
  takes) and coalescing reloads to the next turn (a tap would show its focus a
  frame late).
- **"+N" at an edge the tabs continue past.** With many tabs the fade alone did not say there
  were more. A small count in primary ink (caption 2, semibold, monospaced digits) on a small
  chip of the card color with the plates' hairline edge sits just inside
  the faded edge (bare digits read as a smudge on the faded tab's tile): how many tabs are out of view that way, a tab the edge cuts included and a split
  counting two. The edge is clear under the chip before its fade starts, so the cut tab's tile never
  shows beside it (design review). It fades in and out with `Motion.quick`; it takes no touches (a touch there goes
  to the tab under it) and VoiceOver does not read it (the strip scrolls for VoiceOver). Rejected:
  a scroll indicator (it shows only while scrolling), a chevron button (a control that duplicates
  a swipe), and a page count (pages are not how the strip scrolls).
- **(Replaced 2026-11-30 by "Tabs on the bar": equal shares of the row.) Tabs as wide as their titles, up to the widest.** While the strip is narrower than its lane
  (it grows with its tabs), every tab was 180 pt, so a wide window cut titles at about 18
  characters with room to spare. The resting width is now the widest any tab's title needs
  (semibold footnote, the tile and the close button's room), from 180 pt up to the widest a tab
  may be (280 pt, `FixedChoices.tabStripItemWidth`). All tabs keep one width, so the strip's
  whole-tab snapping stays. Titles are measured once each (a cache by title, cleared when the
  text size changes). Past the lane nothing changes: the tabs share it down to 140 pt, then
  scroll.
- **The width budget's gaps** were already one per pair (`preferredWidth`: tabs − 1 gaps, the
  private lane, 2026-11-28); the backlog item was stale.
- **One edge token for the tab lists' plates** (`TabPlateEdge` in DesignSystem: 0.5 pt hairline,
  1 pt for the other pane's tab, 1.5 pt for the tab on screen), used by `TabStripCell`,
  `SplitStripCell`, `SideTabCell` and `SplitSideCell`, which each had their own numbers.
- **The gallery's bar has the shell's paper ground.** Over the Duo's inner landscape grid the
  cards' titles and close buttons showed through its clear glass. `ChromeScrim` (the soft glow
  under the shell's bar and pill) moved to DesignSystem, its values passed in from
  `FixedChoices.chromeGlow*`, and `GalleryBottomBar` draws one under its capsule (Night's ground
  over the private list).

## ⌘-key UI tests on some test Macs: the simulator's, not Plain's (2026-11-30)

`testEveryWayIntoTheSwitcherStaysPrivate`, `testSwitcherFromPrivateStartComesBackPrivate` and
`testEmptyTabsAreTabs` failed on macdesk's iPhone 17 simulator at their ⌘⇧\ (8 of 9 runs) and
passed on m6desk (9 of 9). On macdesk only the first test of each `xcodebuild` run passes; every
later one, the same test included, fails. An in-app log showed why: in the first test the ⌘⇧\
reaches `BrowserViewController` (`canPerformAction` allows `showAllTabs`, `performShortcut` opens
the switcher); in later tests no key event reaches the app while no text field is focused (not
even GameController's raw ⌘ and ⇧), though typing into a focused field still works. So the app's
rule and key path are right, and Release has the same path. Ruled out, each by a macdesk run:
`TestKeyboard` (the same failures without it), the Simulator app's `ConnectHardwareKeyboard`
(global and per simulator), the template clone (a fresh simulator fails the same), a pause or
Home and reactivate between the app's termination and its next launch, and the key's mapping
(`\`, `|` and ⌘-less keys arrive right in every run). Not proven: the failing Macs (macdesk, and
this Mac per another lane) have a keyboard attached and m6desk has none. Until that is settled,
runs with ⌘ keys outside a field are trusted on m6desk; nothing changed in the app.

## The Stop test holds its page open (2026-11-30)

`testStopReplacesReloadWhileLoading` loaded `/slow` (8 s) and then opened the menu; on a loaded
iPad simulator XCUITest's idle waits in between outlasted the load, so Stop had gone. It now loads
`/held`, which `TestServer` answers only when the test calls `releaseHeld()` (at its teardown, or
after 600 s), so the page is still loading whenever the menu opens.

## New Tab stays; the strip's fade lifts when tabs fit; each split half closes; every list close is ⌘W's (2026-11-30, tabfix lane)

Owner, testing build 2611302134 on the Duo: "if i tap new tab button in a new tab out of the
switcher it acts funny check all scenarios so it works properly everywhere"; "single tab in the duo
inner tab the tab bar looks weird like a weird gradient on the single tab bar"; "I cant even close
the other pane, only one is closable". The tab audit lane (lead, same day) found the same New Tab
root and the uneven closes.

- **A New Tab stays when its field closes (owner decision D1, 2026-11-30: "It stays").** Replaces
  the rule of 2026-11-28 that an untouched New Tab's close was its cancel (the tab it came from
  came back and the new one went, `returnFromUntouchedNewTab`, `NewTabReturn`,
  `NewTabRules.keepsWayBack`, `FixedChoices.newTabWayBackCrossesModes`; all removed). Since "An
  empty tab is a tab" (2026-11-29) that cancel could go back to an empty tab: New Tab on an empty
  tab from the switcher, closed untouched, removed itself and put the user back on the first one,
  and New Tab three times in a row left one tab. Now closing the field only closes the field, from
  every place and on every screen (docs/state-rules.md, "New Tab: where it lands, and what closing
  its field does"). A stray New Tab costs one close, as in Safari. The mode never changes on a
  close, as before: there is no way back to cross modes. Considered first in this lane: keeping
  the cancel only for a New Tab opened from a page (the audit's proposal), and chaining a second
  New Tab onto the first's way back; the owner chose the simplest rule.
- **The strip's fade followed a layout that was already gone.** `TabStripViewController` fades an
  edge while tabs continue past it, checked on layout and on scroll. A close (or a cancelled New
  Tab) shrinks the strip while the closing tab is still animating out, so the last check still
  saw it and set the trailing fade; nothing checked again once the tabs settled. With one tab left
  the plate faded out toward its end and its close button sat under the clear part: the "weird
  gradient". The diffable apply's completion now checks the edges too (beside the "+N" counts,
  which already did). Debug builds report the faded edges in the strip's value
  (`StripEdgeTests`). Rejected: never fading with one tab (a special case; the same stale fade
  showed with two tabs after a cancelled New Tab, on the empty tab's strip tab).
- **Each half of a split's entry has its close.** The strip's capsule and the sidebar's row had
  one close button, on the focused half, so the other pane could only be closed from the entry's
  menu or by focusing it first. Each half now has its own; the unfocused half's at
  `FixedChoices.splitEntryUnfocusedCloseAlpha` (0.75, a step above its title's 0.55, which read as
  disabled in the design review) (a strip entry off
  screen still has none, as a tab off screen; the sidebar's rows always have theirs). The
  sidebar's two targets keep to their own half of the row. `TabDragHeldCell.closeControls` lists
  both, so a held split is drawn without them.
- **The strip's and the sidebar's close is ⌘W's.** They used the switcher's close
  (`galleryCloseTab`): no Reopen toast, the very last tab left no tab and no search field, and the
  last private tab did not fall back to the regular tab seen last. They now take `closeTab(_:
  offerReopen: true)` (`sideTabsClose`), the path of ⌘W and the tabs menu, so every surface lands
  the same way. The switcher keeps its own close, which offers its own Reopen in its own bar.

## Typing loads in the same tab (2026-11-30, type-in-place lane)

Owner, D4 of docs/research/tab-model-2026-11-30.md: "Same tab". Typing over a page's address
loads in the tab on screen, as in Safari and Chrome. Until now it opened a new tab whose Back
returned to the page (Arc Search's way, "The page's address in the field", 2026-11-27); tabs piled
up from ordinary navigation and Back silently closed them (F4).

- **Every way into the field, one rule:** typed, pasted, dictated, cleared then typed, a
  suggestion row, a favorite or Open Copied Link picked from the field; on the phone bar, the
  Duo's outer and inner screens and iPad; regular and private. `tabForSubmittedAddress` returns
  the tab on screen. `AddressFieldIntent` still tells a replace from an edit, but only for Copy,
  the VoiceOver hint and the signpost; `opensNewTab` and `goingSomewhereNew` are gone.
- **Kept:** the results page's query refines in the same tab (as before); New Tab's empty field
  searches in that new tab (it is the tab on screen); the fresh search after four hours away
  still opens a new tab, the one named exception (the tab model's principle 4), so the page the
  user came back to stays as it was.
- **Browse for Me and search results, by the same rule:** Browse for Me's Search Instead searches
  in the tab on screen, as a typed search does (it opened a new tab with the page as opener);
  from the fresh search after time away it opens a new tab over the page, as that field does. A
  summary's source still opens in a new tab with the summary kept behind it: it is a link the
  summary opens, not a query, and Back on its first page brings the summary back.
- **The VoiceOver hint** on the untouched address: "Type to search or go to another address;
  edit to change this one" (was "Type to search in a new tab; edit to change this page"); from the
  page sheet's host, "Edit to change this page's address".
- **The phone's ways to a new tab** stay without a "+" in the bar (owner): the page sheet's first
  tab chip (New Tab first on a phone), the first item of the long press on Tabs, the card past the
  last tab, the switcher's "+" and ⌘T. The pill is no longer one of them. The bar's room against
  a "+" is the trade-off the D4 note leaves to the device (polish backlog, Device pass).

## Never-shown tabs draw their site; the switcher says when tabs were archived (2026-11-30, cards-archive lane)

Lanes 9 and 11 of docs/research/tab-model-2026-11-30.md (F10, D5 = B).

- **A tab never shown draws its site on paper.** A tab with a page and no picture yet (opened in
  the background, or restored and not shown since launch, with no stored thumbnail) showed a dark
  slab with a small icon: two such cards could not be told apart. Its card now has the empty-tab
  card's paper in its mode's look (the window's appearance, Night for private) with the site icon
  (else the site's letter on the strip's tile), the page's title in New York (up to three lines,
  the host alone before a title) and the host under it. It is drawn with the card's own views at
  configure time, so it costs no image, no decode and no disk; a stored thumbnail still comes
  first, read and decoded off the main thread as before. Text sizes follow the card's width, not
  Dynamic Type: the card is a picture of a page, and the title row above it carries the title at
  the reader's size.
- **One icon decode per card.** The card asks for the site icon once at the site card's size
  (32 pt, `TabGalleryMetrics.siteIconSide`) and the title row's 20 pt icon shows the same image,
  so the switcher still decodes one icon per card (`TabGalleryDataSource.favicon(for:pixelSize:)`).
- **Idle tabs keep moving to the archive after a week (D5 = B), and the switcher says so once.**
  Each pass adds its tabs to their profile's count in `TabStore` (in memory; a relaunch never
  repeats it). The switcher takes the shown profile's count as it opens and shows "N tabs
  archived · Show" in the Reopen toast's capsule and place, arriving with the bar; a pass that
  ends while the switcher is up shows it at once. Taking clears it, which is what makes it once
  per pass. Show opens Archived Tabs. Rejected: a sheet or alert (a modal for something already
  done and undoable), a badge on More (says nothing about what happened), a toast over the page
  (the archive is only one tap away from the switcher).
- **The tabs' clock follows `-PlainAwayOffset`** in debug builds, so a UI test reaches an archive
  pass by relaunching a week ahead.

## Tabs on the bar (2026-11-30, strip-on-band lane)

Owner, 2026-11-30: "do what safari does but make sure we match properly and dont regress this
whole thing ... that darker container shouldnt be there the tabs should be on the bar and thats
it." Spec: docs/research/tab-model-2026-11-30.md, section 1; D7 A.

Replaces "The strip is as wide as its tabs" (2026-11-27) and "Tabs as wide as their titles"
(2026-11-30, strip lane).

- **No container.** The strip's own glass and its Night tint are gone; the tabs sit on the top
  bar's band, which already reached under them (`TopChromeGeometry.expandedBandBottom`) and turns
  Night while private (`TopBand.setPrivate`). Nothing in the geometry moved: the band's bottom,
  the clip line the row tucks under and the row's top are pinned in
  `TopChromeGeometryTests.tabsOnTheBandKeepTheBandAndClipLines`. The view tree stays
  (`StripWell` clips, passes empty touches through, keeps the 44 pt touch height; `StripTuck`
  alone moves the row), so taps, drops and the collapse are where they were. One glass layer
  fewer on screen.
- **Full width, equal shares.** The row spans its lane less the band's side insets
  (`TopChromeGeometry.stripFrame(lane:)`); the tabs share it equally, a split two shares, down to
  140 pt (`FixedChoices.tabStripItemWidth`), then the row scrolls. No widest: one tab spans the
  row, as Safari's does. The title measuring, its cache and the leading-edge growth went. A split
  wider than a narrow row takes the row, halves equal.
- **Snapping to entries.** A scrolled row comes to rest with a whole entry at its leading edge,
  never half a split; showing a split scrolls both halves into view. "+N" counts tabs, a split's
  halves each on their own.
- **Widths while opening and closing.** A new tab grows in from no width at its place and the
  others narrow, a closed one narrows to none, in the collection view's own update animation (`StripFlowLayout`; inside a `Motion` spring the diffable apply left the view stuck in its update, so later width changes never laid out). The release of a hold springs in `Motion.quick`.
  After a close by ×, the widths hold so the next tab slides under the finger: 1.5 s after the
  last × (`FixedChoices.tabStripCloseHold`, each × restarts it), or until a touch lands outside
  the row, or with a pointer until it leaves the row; then the tabs spring to their shares.
  Closing the trailing tab or a split's half, or from a menu, shares at once.
- **One plate.** The tab on screen is the lifted 30 pt capsule with its × and the Lagoon ring
  (Plain keeps a clearer mark than Safari's, which its users call too faint); every other tab is
  flat on the band: tile and title in secondary ink, a 0.5 pt hairline between two flat tabs,
  none beside the plate, a faint plate under a press (the system's pointer highlight on hover).
  A parked split is flat too; a split on screen is one plate around both halves. Tile and title
  sit centered in the tab while the title fits (`FixedChoices.tabStripTitlesCentered`).
- **D7 A: the row shows with one tab** while Tab Layout is Above
  (`FixedChoices.tabRowShowsWithOneTab`). With no container it is part of the bar, and nothing
  appears, vanishes or moves when the second tab opens or the last but one closes. The sidebar
  layouts keep their second-tab rule (`tabListStaysOnceShown`).
- **To confirm on the device** (the owner's 10-minute Safari recording, 1.5, not made yet;
  public sources on iPadOS 26/27 Safari are thin, so these follow Safari on the Mac and the
  2026-11-27 Duo recording): one tab shows the row (`tabRowShowsWithOneTab`), the hairline
  between flat tabs (`tabStripDividers`), the plate's fill (`tabStripPlateSolid`), shrink then
  scroll at about 140 pt (`tabStripItemWidth`), the width hold (`tabStripCloseHold`), and centered
  titles (`tabStripTitlesCentered`). Each is one line in `FixedChoices`.
- Rejected: a second, lighter container (the owner's complaint); tabs that keep a veil each (the
  row then read as a container of plates); a "+" in the row (one New Tab on screen, state-rules
  principle 8).

## The host capsule is drawn at its size, never stretched (2026-11-30, strip-on-band lane)

Owner: "the animation the address bar does when collapsing in the duo inner screen and iPad has
the black box around it slightly as it transitions also the corner radius looks weird in the
transition." Through the collapse the band's host capsule (`TopBand.hostCapsule`) tracks the
pill's shell from the pill's size to its own (`TopChromeGeometry.hostShellSize`). It did that
with a scale transform on a capsule about 100 x 35 pt stretched to the pill's 560 x 44: the ends
became flattened ellipses and the glass rim, stretched with them, showed as dark slivers past the
pill's ends. Now a layout guide (`hostSlot`) holds the host's resting place and the capsule is
placed by frame from it at every step (`placeHostCapsule`): its bounds are the step's size, so
the glass draws a true capsule (ends half its height, rim its own width). Frame only, no layout
pass; the text still follows the pill's text by transform (`hostTextPlacement`). Rejected: a
uniform scale (the pill and the host have different aspect ratios) and hiding the capsule until
the pill is gone (the handoff's gap the 2026-11-29 review removed).

## Duo inner screen: the status items go with the collapse (2026-12-01, strip-on-band lane)

Owner, 2026-12-01, answering "Collapsed bar on the Duo's inner screen" (polish backlog): hide the
status bar while the bar is collapsed, as Safari does, with the clock and battery fading out with
the collapse and back as it expands, the band shrinking in the same motion. Before, the collapsed
band stopped at the status row (73 pt) because the items share the bar's row there.

- **Chosen:** where the status corner is in the bar's row (`TopChromeGeometry.hidesStatusItemsWhileReading`),
  the items fade out once the collapse passes `FixedChoices.topBarStatusItemsHideAt` (0.06) and
  back below it, through `prefersStatusBarHidden` and the system's fade. The collapsed band is
  Safari's 45 pt (`topBandCollapsedWithoutStatus`, confirm on device) and the band's bottom moves
  there on the collapse's progress (`bandTranslation`), one motion with the pill. Signpost
  `toolbar.statusItems`.
- **No jump:** the bar and the panes are laid out from the safe area top and status corner they
  had while the items showed, for as long as they are hidden (`layoutSafeTop`, `statusLatch`).
  The safe area itself is never set: a first try gave the shrink back as
  `additionalSafeAreaInsets`, which the window-controls inset also sets, and the two fought in
  an endless layout loop on the Duo (caught by `StripCollapseTests` under Device Hub). The page's obscured top is 45 in every state, as iPad's is 54.
- **Not chosen:** scrubbing the status bar's opacity with the finger (the system offers no such
  control); hiding it only once fully collapsed (the band would rise past the clock while it
  still showed).
- iPad keeps its status bar: it spans the width, and the band already shrinks 74 to 54 under it.

## The private phone bar: one glyph colour, the word kept on pages that are not secure (2026-12-01, privbar lane)

A Codex design review of the iPhone phone bar in a private tab found three things; checked on
origin/dev first (SE, 17 on its side, 17 dark, 17 with Increase Contrast).

- **Reload in the pill: `Palette.privateGlyph`, semibold.** It was already pure white on Night
  (measured on the captures), but drawn medium at the body size beside the bar's 19 pt medium
  glyphs, so its stroke was thinner and read dimmer, most on Night. Now one token,
  `Palette.privateGlyph` (white), for every live glyph on the private glass (the bar's buttons
  and Reload/Stop), set with a colour transformer so neither the glass nor the button's own
  states can dim it, and Reload is semibold at the body size on every look, so its stroke matches
  the row's. Light and dark Plain, with and without Increase Contrast.
- **"Private" kept whole on a page that is not secure.** The narrow pill's private fit
  (`fitPrivateHost`) skipped pages that are not secure: those fell to the label's own middle cut,
  which cut the word ("Priva….1.nip.io", "Pr…lhost"). Now they take the same fit: "Not Secure —"
  in words while all of it fits, else its triangle, which stays whole ahead of the host's head
  cut, as the word does; the word gives way below the ten-character floor as before. The Page
  Appearance glyph's yield measures the same short form. Measured, never by device.
- **Forward on the private phone bar: not a bug.** The review's capture was a private page opened
  at launch with no history, so there was nowhere forward. `placeForward` and
  `ControlRules.forwardHeld` take nothing from private; a UI test now proves Forward joins Back in
  a private tab once there is somewhere forward
  (`PrivateModeTests.testPrivateForwardJoinsBackWhenThereIsSomewhereForward`).
- **Matrix rows added:** `se-land`, `mini-land`, `17-contrast`, `17-dark-contrast`
  (`scripts/matrix.sh`; the motion column takes `contrast` for Increase Contrast).

## One close for every surface; tab undo off in private (2026-12-01, one-close lane)

docs/research/tab-model-2026-11-30.md, F3, F13, principles 3 and 8, lane 2.

- **One function.** `closeTab(_:offer:)` is the close of one tab from every surface: × on a card,
  the strip and the sidebar, a card swiped away, ⌘W, the menus, Back on a link-opened tab's first
  page and a page's `window.close()`. The switcher's `galleryCloseTab` now calls it, so a card
  closed there lands as a row closed in the sidebar. `offer` only picks how the close offers
  itself back: the shell's Reopen toast (by hand), none (Back and `window.close()`, which are
  navigation), or the switcher's own toast. Rejected: keeping a second close for the switcher
  (that is how the two drifted apart: F3).
- **Undo from every close.** Every close that made a batch registers ⌘Z and shake for exactly
  that batch, Back and `window.close()` included (before, they reached only Reopen Closed Tab).
- **Next only for the tab on screen.** A tab closed off screen changes nothing on screen besides
  its own pane (unchanged in the store; now stated, and the switcher's path has the same rule).
- **Tab undo is off in private** (`ControlRules.offersTabUndo`): Reopen Closed Tab leaves the
  menus and the start screen, ⌘Z and shake do nothing, and a Reopen toast from an earlier regular
  close bumps instead of reopening. A private close keeps nothing, and bringing back a regular
  tab would leave private as a side effect (principle 5).

## Always a tab: the fallback empty tab (2026-12-01, always-a-tab lane)

docs/research/tab-model-2026-11-30.md, F2, principle 1, section 4 (`fallback`), lane 3.

- **A window always shows a tab.** Closing a list's last tab (any surface, Close All, a deleted
  profile), a launch with no tabs and a relaunch with nothing to show all end on the list's
  fallback: an empty tab of the same mode and profile that Plain made
  (`TabStore.openFallback`, `fallbackTabIDs`). Before, the pane was nil: a start screen that was
  no tab (no card, not counted, no Done in the switcher).
- **The fallback is marked, in memory only.** Reopen (toast, ⌘Z, menus, the switcher) and content
  arriving from outside (a link from another app, a widget, a system search, a dropped link, a
  new window's page) fill it while it is on screen (`fillingFallback`,
  `tabForArrivingContent`); an empty tab the user opened is never filled (F11: before, a dropped
  link reused any empty tab and a system search any regular one). It stops being one once
  something loads in it or another tab of its list shows. A relaunch restores it as an ordinary
  empty tab; a lone empty tab at launch is marked again, since it stands where "no tab" stood.
- **Alone, it looks like "nothing open".** `ControlRules.standsForNoTab`: a lone fallback shows no
  Tabs slot, no "+", no New Tab card and no Close Tab, as the start screen with no tab did, since
  each would only make another empty tab. So first run and "everything closed" look as before;
  only the model changed. Rejected: showing the full bar on a lone fallback (Tabs opening a
  switcher with one New Tab card, "+" adding a second empty tab: controls that do nothing useful,
  state rules principle 1).
- **New Tab on the fallback is the fallback.** New Tab of its mode (⌘T, a widget, the
  switcher's "+") takes the fallback on screen as the user's tab instead of adding a second empty
  one; New Tab of the other mode replaces it, and it goes with no trace (as Leave Private drops an
  empty private tab). So first run, then ⌘T, is still one tab, and a private tab from the start
  screen leaves no regular empty tab behind.
- **The search field still opens after the last close**, over the fallback, as it did over "no
  tab". The switcher leaves for it the same way when its list holds only the fallback
  (`listHoldsOnlyFallback`).
- **Relaunch after private** shows the regular tab seen last (else the fallback), through the
  launch's search frost, instead of a start screen in front of restored tabs.

## Private rules: Leave Private in More, closing stays private, one Close All question (2026-12-01, private-exit lane)

docs/research/tab-model-2026-11-30.md, F8, F9, F17, owner answers D2, D3, D8, D10, D11, lane 6.

- **D2 = B: no Private label.** More's first item reads Leave Private on every private tab, a page
  too (`ControlRules.moreNewTabOpensPrivate` is now just "not private"), so the way out is one
  visible tap from any private tab on any screen (F8). Leave Private keeps the landing the owner
  approved for the start screen's shortcut (2026-11-29): an empty regular tab with its field
  (the regular fallback when it is the tab seen last, so leaving twice adds nothing), the empty
  private tab left goes with no trace, and a private page stays in the private list untouched.
  Rejected: landing on the regular tab seen last (the audit's section 5): one item would then
  land two ways, and the owner-approved shortcut already opens a regular New Tab.
- **D3 = A: the last private close stays private.** Closing the last private tab (any surface)
  ends the private session, then the private list's fallback shows: a fresh empty private tab in
  a new session, with its field. Leaving is only by choice (Leave Private, the switcher's Tabs
  side, New Tab).
- **D8 = A and the owner's scope rule: one Close All.** The tabs menu offers Close All N Tabs on a
  regular tab and Close All N Private Tabs on a private one; both ask, with the same words as the
  switcher's More (`CloseAllWording`: "Close All 5 Tabs", "Close All 3 Private Tabs", "Close 1
  Tab" with one). Before, the tabs menu's Close All Private Tabs did not ask and then left
  private (F9). Close All closes only the mode and the profile on screen; D10 = A: in private,
  every private tab of the window (private has no profile), the session ends, and the window
  stays private on its fallback.
- **D11 = B: a link from another app in a private window** (and a system search) opens in a new
  private tab, or the private fallback on screen, and the window stays private. Before, the
  window switched to regular for it.
- **F17 (an empty pane takes the other mode by closing its partner) waits for lane 7.** Keeping
  the partner means parking a split with an empty half, which today is not an entry (no split
  entry has an empty half until the split-entries model, section 4). Today's behaviour is kept:
  the partner's tab stays open in its list, only its pane goes.

## Launch: the first-frame trims, and a ratchet per OS build (2026-12-01, launch lane)

The device gate of 2026-11-30 (Duo, Release) had the launch at 274.6 ms to the first frame
against a ratchet limit of 247.9 (best 225.4, eb5ddec's era, 2026-11-27), the field at 238.8 and
the last tab at 275.7. It was not the code:

- **The control.** eb5ddec itself, built and run on the same Duo (open) on 2026-12-01, measured
  271.9 / 242.8 / 266.4 ms (launch / field / last tab), against 225.4 / 198.1 / 214.3 on
  2026-11-27. The same code is about 45 ms slower on this device today; the Duo now runs
  iOS 27.3. Today's dev (a739111f) measured 273.2 / 253.2 / 273.1 beside it, and run-to-run
  spread is about ±15 ms.
- **The simulator agrees.** Time Profiler launch traces, main-thread samples inside
  `launch.firstFrame`, eb5ddec against today's code on the open Duo: about 204 against 198
  (search launch, 6 traces each) and 176 against 154 (last tab, 4 each). Wall time on the test
  Macs was no help: their load spread it by hundreds of ms.

**The ratchet compares rows from the same OS build only.** Each perf-log row now records the OS
it ran on (`OS` column: the device's iOS version and build, or the simulator runtime's), and
`perf-gate.sh --device` takes its best values only from passing device rows of the same OS
build; the simulator's check compares with the previous row of the same runtime. An OS update
starts a fresh baseline instead of failing every change for the system's cost; the `fail`
budgets still hold on every OS. Rows from before the column have no OS and take no part.
Rejected: widening the tolerance (it would hide real regressions on an unchanged OS), and
resetting the window by hand after each update (easy to forget, and the log would not say why).

**The trace work kept four clean improvements** (main-thread work inside the first frame, each
with behaviour unchanged; about 30 samples on the open Duo's simulator; on the device d1ef7664
measured 266.5 / 240.8 / 255.7 the day eb5ddec measured 271.9 / 242.8 / 266.4):

- **Logs built off the main thread.** The inner screen's status-zone and top-chrome logs
  (`logStatusZone`, `logTopChrome`) described rects, insets and occlusion regions with
  `String(describing:)`, which reflects on each type the first time. The values are still read
  on the main thread; the text is made and logged in a detached utility task. Same text, same
  `duo` category, same notice level.
- **No reflection for names.** `KeyShortcut.identifier` was `"\(self)"`, and UIKit builds the
  main menu (every key command) right after the first commit. The names are written out (the
  same strings; a test keeps them so). The launch signpost's `String(describing: opening)`
  became `OpeningScreen.name` the same way.
- **The splash's keyboard hold touches the shortcuts bar only on an iPad.** Asking the field for
  its `inputAssistantItem` makes the system's default item, which a phone (no such bar over the
  splash) paid for in its first frame. On an iPad (and an iPad app on a Mac) the bar is still
  emptied under the splash and restored after.
- **No forced layout when the pill's Page Appearance glyph does not change.** Every
  `setEditing` (the launch's focus included) ran `layoutIfNeeded` on the pill's glass for the
  glyph's show or hide even when neither changed. It now returns early when the glyph's alpha
  and the host's room are already as wanted; a running fade keeps its own completion.

Tried and dropped: adding Plain's menu commands only after the first frame (the device showed
no gain). Kept as is: the top band (`TopBand`) is made with the browser on every screen (about
5 samples); it anchors the chrome's z-order and constraints from `viewDidLoad`.

**The two perf tests that failed on the device.** `testSummaryStart` closed the page menu with a
tap at (0.5, 0.15) of the window, which on the open Duo (951 × 669) lands on the top bar, so the
reopened menu lost Summarize. It now closes with `tapOutsideOverlay` and waits for the menu to
go, and skips (after checking the menu did reopen on the same article) only when the model went
away between two menus. `testBarSwipe` passed on every later device run and on the simulator:
not reproduced, no change.

## Site icons in their own shape (2026-12-01, above lane)

Owner, 2026-12-01: "in tab on top mode some of the favicons have a dark box around them, we
should just clip at the favicon shape. research how others do it and improve our design".

- **Why the box:** every icon sat on a lifted tile (`SiteIconView`, 22 pt around a 16 pt icon in
  the strip). The tile was `Palette.surface`, which is dark in dark appearance and in a private
  list (drawn dark), so every transparent icon showed in a dark square there; a white mark
  (`SiteIconStyle.lightGlyph`) got a Deep Lagoon tile in both appearances, so it was boxed dark
  by day too. The switcher's cards drew a light plate into every transparent icon's pixels.
- **How others do it:** Safari and Chrome draw a tab's icon bare. Safari puts a white tile only
  behind an icon that fails its contrast check in dark mode (paco.me, "Safari favicon showing
  white background"); Chrome recolors a low-contrast icon on themed pages
  (`chrome/browser/favicon/favicon_utils.cc`, `ThemeFavicon`) and draws a letter on a colored
  tile when a site has none. Firefox has no rule yet (bug 1094357). Arc not documented.
- **Chosen, one rule in one view** (`SiteIconView`, used by the strip, the sidebar, the split
  entries and now the switcher's cards, header and site card): the icon in its own shape, no
  tile. A full square keeps soft corners (`FixedChoices.siteIconCornerShare`) and a hairline at
  its own edge. Only a one-tone mark that would vanish on its ground gets a small plate in the
  opposite tone, 2 pt around the mark (`SiteIconBacking`, `FixedChoices.siteIconPlateMargin`): a
  dark mark in dark appearance or a private list, a light mark by day. The ground is the view's
  appearance, so the always-dark switcher header and the paper of a never-shown card each get
  the right one. A site without an icon shows its letter on a faint plate
  (`Palette.iconLetterFill`), New Tab and private symbols stand alone.
- **Plain's choice over Safari's:** the plate is decided from the icon's pixels once, off the main
  thread (`SiteIconStyle`, as before), not by a contrast ratio against the bar: the bar is glass
  over the page, so its color is not known per frame, and the one-tone classes are the icons that
  vanish. Not chosen: recoloring marks (it changes brands), a plate behind every icon (the box).
- The switcher no longer asks for "plated" icons; `FaviconService` lost that path. Cards get the
  icon's style beside the image (`TabGalleryDataSource.siteIcon`).

## Tabs on the bar: the bar coming back mid-page pushes the page (2026-12-01, above lane)

Owner, 2026-12-01: "in tab above mode, currently when i am down on a page and i start scrolling up
the page goes under the tab bar, this is when it regrows."

- **Why:** the page's obscured top is the slim band's bottom in every state (45 pt on the Duo's
  inner screen since the status items go with the collapse, 54 on iPad), and the page never
  moves when the bar changes. The row's part of the band (28 pt on the Duo, 20 on iPad) grew back
  over the page in the bar's spring while the page stood still, so the lines the reader was on
  slid under it (30 fps strips, iPad Pro 13", before). Before the status items went with the
  collapse the Duo's band did not grow mid-page (73 both ways), which is why it showed now.
- **Chosen:** as the band grows, the shown pages move down by exactly its growth in the same frame
  (`TopChromeGeometry.bandGrowth`, `pushedOffset`, `pushPagesUnderGrowingBand`): the first
  visible line stays just under the band through the whole spring, which is the bar's own
  (`Motion.toolbarSnap`), so there is no second motion to match. Under the finger there is
  nothing to push (the page moves 1:1 with the finger, the band's edge at half that). Never past
  the page's top. Going away the band uncovers lines and pulls nothing, so nothing moves under
  the reader's eyes when the bar collapses.
- **Unchanged:** the page's insets (a fixed header still rests at the slim band and never
  jumps), the strip's latch (it stays tucked mid-page and rides the page's top), the reveal
  table in docs/research/strip-collapse.md. The tab switch mid-regrow pushes the new page for
  what is left of the spring; a resize or a fold starts fresh (`pushReading` cleared).
- **Not chosen:** moving the obscured inset with the band (WebKit relays out fixed headers, which
  jump); letting the band cover (the bug). **Superseded for the inset** by "The page's obscured
  top follows the band" (2026-12-02): measured, it does not jump; the push stays.

## The page's obscured top follows the band (2026-12-02, stickytop lane)

Owner, 2026-12-02: "the scrolling sometimes does leave the page's top bar under our address bar
in top bar mode not sure haven't check in other modes but it's not properly working and the app
bar of the page hides for a while until the tabs bar shows and the page goes under our tab bar."

- **Why:** under the top bar the page's `obscuredContentInsets.top` was the slim band's bottom in
  every state ("The page's top inset never follows the bar", "Duo inner screen: a glass band
  with the host while reading"). Mid-page with the bar back (the strip tucked), a site's fixed or
  sticky header rested at 45 pt under a 74 pt band (Duo inner; iPad 54 under 74), and under 118
  with the whole bar asked back. Measured on dev with `StickyHeaderTests`: header 45.4, bar 74.
- **Chosen:** the shown pages' obscured top is the band's visible bottom at every frame
  (`TopChromeGeometry.pageObscuredTop`, set from `applyTopBand` by `followBandWithPages`): the
  collapse under the finger, the snap, the regrow spring and its push, the strip's tuck and
  release, a tab switch, the reader and a split's other pane. This is what Safari does: it tells
  WebKit its bar's live height, so a fixed header sits just under the bar at every moment.
  Only the obscured top moves: the viewport insets (CSS `svh`/`lvh`, collapsed band to expanded
  bar) and the scroll range stay, so the page never relays out and its lines never move.
  WebKit moves its fixed and sticky layers in the same commit, like a scroll.
- **The fixed color extension** WebKit paints above such a header fills exactly the band's
  area, behind its glass, at every frame.
- **Kept:** the regrow push (`pushPagesUnderGrowingBand`): the lines under the band still ride
  down with it, and the header rides with them. The strip's latch mid-page (now it keeps the
  header 44 pt higher on the page rather than uncovered). `keepPageTopUnderBar` reads the live
  top (WebKit's own top is minus it).
- **Other modes:** the phone and the Duo's outer screen keep the status bar's height as the page's
  top in every state (the bar is at the bottom; footers follow the bottom inset, "The page inset
  moves at the start of a reveal"). Left and Right (no strip) share the top band and get the fix;
  `StickyHeaderTests.testFixedHeaderFollowsTheBarBesideTheSidebar` holds it.
- **Verified:** `StickyHeaderTests` (fixed, sticky, a hide-on-scroll app bar, Left layout: page
  top, reading, the bar back mid-page, the whole bar back; header top = band bottom ±1 pt) pass on
  the Duo's inner screen and iPad Pro 13"; on dev two fail at "bar back mid-page" (45 vs 74).
  30 fps strips of the regrow: the header's top edge stays on the band's bottom in every frame,
  no lag, no jump (dev: the band grows over it). Perf (iPad Pro 13" simulator, `StripCollapseTests/testCollapsePerf`, 3 interleaved
  A/B rounds, 5 iterations each): `toolbar.scrollStep` 0.169 ms dev, 0.143 ms with the change;
  scroll drag and deceleration 1.670 s against 1.668 s. The inset per frame costs nothing
  measurable; the device's `testPageScrollHitches` is the hitch check.
- `TopBand.accessibilityFrame` is the glass as drawn, so VoiceOver outlines the visible band and
  the tests read the bar's visible bottom.
- **Regression found after the merge (SplitEntryTests, Duo inner):** a reopened split came back
  with the strip hidden. Setting a page's obscured top can lay the view out at once, and that
  pass ran `applyTopBand` again inside the first one, whose tail then hid the strip with its
  progress already at 0. The obscured top is now set last in `applyTopBand` and alone (no scroll
  range or viewport change per frame); it is computed from the bar's state, never kept from
  another geometry; `keepPageTopUnderBar` reads each page's own inset as WebKit's top.

## Downloads list: kept, findable, files only when finished (2026-12-01, downloads lane)

Owner (2026-12-01): "do we have a place where users can see downloads? can we handle them
properly?" Audited end to end in the simulator (`DownloadsTests`, the test server's `/downloads`
page) and fixed at the root.

- **One coordinator for the app.** `DownloadCoordinator` was per window (one per `WebViewPool`),
  so each window listed only its own downloads and a second window showed none. `AppStores` now
  owns one and hands it to every pool; each `Download` keeps the pool that started it, so the
  toast still shows in that window.
- **Files only once finished.** WebKit wrote straight into Documents/Downloads, so a running,
  failed or cancelled download showed in Files as a partial file. WebKit now writes into
  Caches/PartialDownloads/<id>/ and a finished file moves into the folder under a free name
  (`name 2.ext`, picked at the move, so two finishing together never collide). A failure or
  cancel deletes its partial file; launch empties what a killed app left. The row and the toast
  name the file as saved ("notes 2.txt"), not as suggested.
- **The list survives a relaunch** (`v14.downloads`, `DownloadEntry`): finished downloads from
  regular tabs only (file name, source address, size, finish time), read once after the first
  frame beside the session restore, off the main thread. A row whose file is gone (deleted in
  Files) is dropped at launch and when the sheet opens. Running, failed and cancelled rows are
  this launch's only.
- **Private downloads:** the file goes to the same Downloads folder (the user asked for the file;
  Safari does the same). The row is listed until the app's last private tab closes, never
  written to the database. A private download still running then leaves the list as it ends.
- **Clear History and Data empties the Downloads list** (it is history: names and addresses) and
  leaves the files, which are the user's documents in Files. The confirmation says so.
- **Clear List and Delete File.** Clear (the header's leading slot, as History's Clear) removes
  the rows that ended; running ones stay; files stay. Delete File (a finished row's menu and swipe
  left) deletes the file and its row after a confirmation naming the file: it is permanent, not
  the Files app's Recently Deleted.
- **Retry restarts, it does not resume.** A failed or cancelled row whose tab is still open has
  Retry (trailing button and menu item): the same address downloads again through that tab (its
  cookies and profile) and takes the row's place. WebKit's resume data needs the server's range
  support and the partial file kept; restarting is right for every server, and the partial file
  never lingers. Blob addresses can't retry (the page that made them may be gone). A closed tab's
  failed row has no Retry: no tab, no cookies to download with.
- **Where Downloads is reachable:** the page sheet's Downloads row while the list has a row (kept
  ones included, not just this launch), the toast's Show, and `showDownloads()`, the single entry
  point any later place calls (the sidebar lane's footer may; it is not added here). Not on the
  start screen or the tabs menu: those are about tabs, and an always-there row with nothing in it
  would not earn its place.
- **Unchanged after the audit:** attachments and types WebKit can't show (zip, dmg, pkg) download;
  a PDF shows as a page and Save PDF to Files saves it; `<a download>`, `blob:` and `data:` links
  save under their own names; Download File in the link menu; downloads from a split pane; a
  download goes on while the app is away (`beginBackgroundTask`).

## The skinny bar and the full sidebar (2026-12-01, sidebar lane)

Owner, 2026-12-01: "we need to improve the sidebar design of the address bar, the sidebar is empty
and the address bar pretty much takes up the same space as in tab on top mode. in left or right
tabs mode the side menus can be used for all tab management so remove that from the main address
bar. The address bar should become skinnier leave back and forward and reload on the address bar
but settings (dots), new tab and tab switcher can be removed. swiping from the side the tabs pane
is on should show it. and there should be a toggle that shows on the address bar to toggle it too
same as the tab switcher does now, also private mode can be toggled from the side menu where the
tabs are." Design reviewed by Codex in two rounds before building.

- **The skinny bar** (`ControlRules.usesSkinnyBar`: the top bar with Left or Right in effect): the
  sidebar's toggle, Back, Forward, the pill with Reload. Tabs, "+" and More leave the bar. The
  toggle is the tabs slot with the sidebar's glyph (`sidebar.leading` before Back for Left,
  `sidebar.trailing` after the pill for Right; both mirror with the layout), so D6 B holds: a tap
  hides the sidebar or brings it back at the width it last rested at, clamped to what fits; its
  long press is still the tabs menu; its identifier is still `tabs`. Height and collapse are every
  top bar's: the band is the status row's and cannot be shorter than the items it shares, so
  "skinnier" is three 44 pt slots fewer, not a shorter band.
- **The compact pill** (owner, 2026-12-01, through the lead: "the address bar and text field become
  more compact, not just the space where the address bar lives"): on the skinny bar the pill's
  glass is 36 pt (`FixedChoices.compactPillHeight`, iPadOS Safari's compact field) centered in
  the row's 44 pt frame, which stays the touch target; host and field use the subheadline style
  (Dynamic Type still scales it); the host's ends are 12 pt (`compactPillEndInset`, inside the
  18 pt radius's straight run); Reload is the small scale of the subheadline glyph. The focused
  field keeps the same metrics where it opens in the bar. One switch, `AddressPill.setCompact`,
  set with the toggle's face. Known gap: the private host fit still measures at the body size.
- **The page menu** goes to the sidebar footer's More (the same sheet, pointing from the row),
  and the pill's long press keeps it. Rejected: an "…" inside the pill (Codex round 1: the owner
  asked for the dots gone from the bar, and the pill is the bar).
- **The sidebar is the bar's tab half.** New Tab on its first row (always: the bar has no "+",
  principle 8 holds); a footer under a hairline: **Private** (a switch, on while private: a filled
  hand on a Horizon tile, `.selected` for VoiceOver), **All Tabs** (the switcher; its long press
  the tabs menu, where Reopen, Archived, New Window and Close All are), **More** (the page sheet,
  Settings inside), then Show Titles where Expanded can rest. A footer action closes a drawer
  first. Rejected: Settings and a tabs menu as rows of their own (Codex: five rows crowd the rail).
- **The Private switch** does what the switcher's other side does (tab model §5, "Private ⇄
  regular"): the other mode's entry seen last, else a new empty tab of it with the field up;
  nothing in the mode left changes. It supersedes "No mode switch on the strip or in the sidebar"
  (2026-11-28) for the sidebar only; the strip keeps none (D2 B).
- **From the first tab** (`FixedChoices.sidebarShowsWithOneTab`): New Tab lives in the sidebar,
  so a one-tab window needs it, and it never comes or goes as tabs open and close (as D7 A for
  the row). Supersedes the second-tab rule for the sidebar (2026-11-27, 2026-11-29).
- **The edge swipe** (`SidebarEdgeSwipe`): history first. Owner, asked whether Back or the
  sidebar wins the left edge while the sidebar is hidden: "Go back". So with the sidebar hidden
  its screen edge (leading for Left, trailing for Right, mirrored in right-to-left) goes back (or
  to the opener on a child's first page) or forward whenever the page has history that way,
  exactly as without the sidebar; only where that way is empty does the same swipe show the
  sidebar, following the finger through the sidebar's own drag (Hidden, Rail, Expanded) and its
  spring. Kept the reveal rather than the toggle alone: it only ever takes a swipe that would do
  nothing, the side pane's trailing-edge rule works the same way, and the toggle stays the
  always-there way. Where it begins, the side pane's swipe on that edge waits for it to fail. A
  swipe on the sidebar toward its edge hides it. Built first (same day) with the sidebar winning
  its edge whenever hidden; replaced by the owner's answer. Signpost `sidebar.footer` ("edge
  swipe", "all tabs", "more"); the switch is `private.mode` ("sidebar in", "sidebar out").
- **Kept from round 2 as polish:** All Tabs stays a row (More is the page sheet, which has no
  switcher); footer rows keep 44 pt and truncate titles on one line at the largest text sizes, as
  the tab rows do.

## Close Other Tabs (2026-12-01, tab-menus lane)

docs/research/tab-model-2026-11-30.md, F16, principles 2, 3, 7 and 8, lane 10 (F7 was settled by
D6 and the sidebar redesign; pinning stays out).

- **Where:** a tab's long-press menu on every surface (the tabs menu, a switcher card, a strip
  tab, a sidebar row, a split entry; the sidebar footer's All Tabs long press is the tabs menu),
  and ⌥⌘W, Safari's key, also in the File menu. It shows only while the tab's own list has a tab
  it would close (`ControlRules.menuCloseOtherTabs`, `closableOthers`; the list surfaces ask
  `closeOthersCount(keeping:)`), so a one-tab list never offers it.
- **What it closes:** the rest of the tab's list in its window: its mode, and for a regular tab
  its profile (`TabStore.otherTabs(closedByCloseOthersOn:)`). Never the other mode, another
  profile or another window. Pinned tabs stay, as for Close All (`closeAllKeepsPinnedTabs`).
- **A split keeps its partner.** Close Other Tabs on a split's half (or its entry) keeps both
  halves: the split is one thing to the user (principle 6), and closing the half beside the one
  chosen would close a pane the user did not pick out (principle 2). The rule lives in one helper,
  `TabStore.tabsKept(byCloseOthersOn:)`, which the split-entries model can widen to "the entry's
  tabs" without touching any caller.
- **The tab on screen** changes only when it closed: then the kept tab takes the window, with its
  split (a card or row chosen off screen). Otherwise nothing on screen moves.
- **Asking:** with more than one to close it asks once, in Close All's style: the menu item and
  the sheet's one button both read "Close 7 Other Tabs" ("Close 3 Other Private Tabs" in
  private, `CloseOthersWording`), from the control it came from (`CloseOthersPrompt`). One other
  tab goes at once ("Close 1 Other Tab"): a single close never asks. The haptic comes with the
  destructive choice.
- **Undo:** one batch, one undo (⌘Z, shake), one offer: the shell's toast "Tabs closed · Reopen 7
  Tabs", the switcher's own Reopen "Reopen 7 Tabs" (`ReopenToast` now names a batch's count).
  Private leaves no batch: no toast, no undo (tab undo is off in private).
- **Order:** last section, destructive: Close Tab (a split entry: its two Closes), Close Other
  Tabs, then Close All on the tabs menu, so the menus read from the smallest close to the
  largest, as Safari's.
- **One function:** `BrowserViewController.closeOtherTabs(besides:offer:source:)`, the batch
  sibling of `closeTab(_:offer:)` (same field, page and undo rules), and `EngineTabs.closeOthers`
  over the store. Signpost `tab.closeOthers` (with its surface: menu, key, card, list).
- Rejected: "Close Other Tabs" without a count (Close All names its count; the count says what a
  tap costs before the question); asking for one tab (a single close never asks); closing a split
  partner (a pane the user did not pick out).

## ⌘-key UI tests on the Duo simulator (2026-12-01, duotests lane)

Nine UI tests failed on the Duo's inner screen on dev. Each one has its own cause. None is an
app bug.

- **Typed keys never reach the app (simulator).** A Debug log in `UIApplication.sendEvent` and
  `BrowserWindow.sendEvent` showed the keys. In the app launch that sent the run's first ⌘ key, every
  key arrived and acted (⌘T, ⌘⇧\: `canPerformAction` allowed it and `performShortcut` ran). In every
  later launch of the same `xcodebuild` run, no press event reached the process at all. Typing
  into a focused field still worked, but by another path (no press events either). This happened on
  m6desk and on this Mac, both on the Duo. It is the macdesk iPhone 17 pattern of 2026-11-30 (above).
  So the key commands, their window and their responders are right on the inner screen.
  **Chosen:** in isolated Debug runs `BrowserWindow` counts the key events that reach it (any
  `UIPressesEvent`: a hardware key's event type is not always `.presses`), and the
  isolation marker's value carries the count (`keys:N`). `typeKeyReachingPlain` (SmokeTests) types a
  key and skips the test when the count does not move in 3 s. A key that arrives and does nothing
  still fails. Release builds have no counter and no `keys:`, and then the helper never skips. Rejected: skipping every key test on the Duo (that
  would hide a real key bug in the first launch); one `xcodebuild` run per test (slow, and it
  only moves the problem).
- **Pinch in to the overview (test).** The pinch still opens the overview on a top bar (Duo inner,
  iPad), as decided. The test pinched the whole web view. The web view runs under the top bar, so one
  finger landed on the bar and the page's pinch watcher got one touch. The test now pinches a block
  in the page's middle (`/pinch`).
- **Swipe up from the bar (test).** A top bar has no swipe up (docs/state-rules.md). The haptics test
  skips where the pill is in the window's top half.
- **Archive notice (test).** After the relaunch, the fresh search was closed by a swipe down on its
  card, or a typed Escape. On a top bar the card does not close that way, and Escape never reaches a
  focused field. The open field covers Tabs, so the tap on Tabs missed. The test now closes the
  search with its grabber or Cancel, as `EmptyTabCardTests` does.

## Sidebar, start screen and downloads polish (2026-12-01, polish lane)

From the polish backlog (sidebar, start and downloads lanes' reviews).

- **The compact pill's private text follows the host's size.** The private mark and the word
  Private were drawn at the body size (the word at the headline style) whatever the pill, so on
  the skinny bar's subheadline pill the word stood a size larger than the host and took its room.
  Both now take the host's style (`AddressPill.hostStyle`: subheadline on the compact pill, the
  word its semibold), and `setCompact` redraws the text and the field's mark at the new size.
  Closes the sidebar entry's known gap.
- **Footer rows at accessibility sizes.** The rows' titles already stopped at the largest
  standard size on one line; their glyphs did not, and at the accessibility sizes ran out of the
  32 pt tile. The glyph now stops with the title (`maximumContentSizeCategory`), as a tab's row;
  the Large Content Viewer shows both big on a long press.
- **Right's first row stays under the status items.** Left's New Tab sits on the bar's row
  because the status items are in the other corner. On Right they stand over the sidebar's own
  column, and the 52 pt rail lies wholly under them, so its row can't rise there; aligning both
  would mean an empty band above Left's. Left to the owner (polish backlog, "Needs the owner").
- **The private start screen meets the Duo outer column through a full ramp.** Its Night (drawn
  dark) and the column's lifted Night veil met in a hard vertical line. The column now takes the
  start screen's Night as the color beside it, as it takes a page's edge color, and its seam
  starts at all of it (`FixedChoices.verticalBarStartSeamBleed` = 1, a page's stays 0.12) and
  eases into the column over the seam's 16 pt. A flat ground reads as one surface turning into
  the column, not as the shadow a strong bleed made beside a page.
- **A firmer placeholder on dark glass** (`Palette.placeholderInk`): Paper at 76% (the
  `inkSecondary` step) in the dark app and in private, the system's secondary label by day. The
  system's 60% read faint on the dark pill. Private's field placeholder (white at 60%) takes it
  too, so the resting pill and the open field say it in one ink.
- **Show in Files on the rows' columns.** Its folder and words sit in the file rows' 32 pt symbol
  column and 12 pt gap (`DownloadRowLayout`), not `Label`'s own spacing, which started both a
  little left of the rows.
- **Download toasts break between the name and the outcome** (`ShellToast.show(name:outcome:)`):
  one line where it fits; else the file's name on the first line, cut in its middle if it must be
  (its extension kept), and "downloaded" or "didn't download" on the second, never a break inside
  either. VoiceOver hears the one sentence.
- **Right-to-left on the Duo's inner screen** (found by the new RTL test): the top bar kept its
  status-corner clearance on the leading and trailing sides, but the corner is a place on the
  screen, so in right-to-left the bar ran under the clock and the sidebar's toggle sat beneath
  the status items, out of reach. The clearance now holds the screen's left and right sides, and
  the sidebar's first row goes on the bar's row by the sidebar's screen side. The sidebar's rows
  themselves don't mirror yet (polish backlog).

## Splits are list entries; one card in the wide switcher; an empty pane never closes its partner (2026-12-01, split lane)

docs/research/tab-model-2026-11-30.md, F5, F17, section 4, section 6.1, lanes 7 and 8, owner answer D9.

- **Entries, read from the store.** `TabStore.entries(in:private:profile:)` reads a list as
  entries: a tab, or a split with its id and its own focus (`WindowEntry`). The store keeps its
  flat order with a split's halves seated together (`seat`), so the entries are that order read
  once and need no list of their own; the session format is unchanged (splits were saved with id
  and focus since `v13.tabSplits`). Rejected: an `[Entry]` list in `TabWindow` (every open, move,
  close and reopen rewritten for the same behaviour, and a schema change).
- **A split's empty pane is an empty tab** (section 4: a pane is never nil). Open in Other Pane
  with nothing to keep the first pane leaves an empty tab there, of its partner's mode and
  profile. It is an empty half (`TabStore.emptyHalfTabIDs`, memory only, restored for a split on
  screen at launch): a tab chosen while it has the focus takes its place and it goes with no
  trace, as a chosen tab filled the empty pane before; something typed into it makes it the
  user's. Sessions saved with a nil pane beside a page come back with the empty tab, so a split
  the owner had open survives the update.
- **One profile per split (D9 = A).** `canPair` refuses two profiles: Open in Other Pane on another
  profile's tab shows it alone, the switcher offers Open in Other Pane only on the window's own
  profile, and a split of two profiles saved before separates on load (the focused tab stays).
- **F17: an empty pane never closes its partner.** A tab of the other mode shown from a split's
  empty half shows alone; the split stays an entry of its own mode, both halves open. Replaces
  `endSplitOfOtherMode` ("A split shows one mode", 2026-11-28), which closed the partner's pane.
- **One card in the wide switcher (F5).** A split is one card, two units wide: its two pages at a
  4 pt seam (`FixedChoices.switcherSplitSeam`), in one row (a hole is left rather than break it),
  one × reading Close Split, its swipe closing the split, its menu Separate Tabs, Swap Sides,
  Close each half, Close Split. Close Split is one close (one batch: Reopen, its toast and ⌘Z
  bring the split back). The zoom between page and card runs over both panes at once: the split
  shrinks whole into its card and grows whole from it, instead of the focused half alone (the
  doc's "focused half zooms, the other fades in"; one picture is simpler and reads as one card).
  Built from the two tab cards the switcher already draws, side by side, so thumbnails, swipe and
  close motion stay the cards' own. Replaces "Not chosen: one card in the switcher" (2026-11-29).
  Phones and the outer screen keep two cards (principle 6).
- **Close Other Tabs keeps the entry** (tab-menus lane's rule, widened here): `TabStore.tabsKept`
  is the entry's tabs, so both halves of a split stay, an empty half too; the switcher's split card
  offers it in its menu (`FixedChoices.closeOthersKeepsSplitPartner` stays true).
- **Close Split everywhere a split is one entry:** the strip's and the sidebar's split menus have
  it too, through the same batch close (one Reopen, with the toast).
- **A blank snapshot is no picture.** A page that leaves the screen before WebKit draws it
  snapshots as its bare background (white or the theme's): a blank slab of a card, and a black
  half on a split card. Reproduced the same on dev (Duo inner, light and dark). A snapshot of one
  flat color (`ThumbnailService.isFlat`, a 32 × 32 reduction off the main thread,
  `EngineChoices.blankThumbnailTolerance`) is dropped, and the card draws the tab's site as for a
  tab never shown (F10). With a split on screen the switcher also takes a fresh picture of the
  other pane as it opens, so both halves show their pages as they are. Rejected: waiting for
  WebKit's first paint before every snapshot (no public signal; the flat check catches every
  cause, a crashed page too).
- **Perf, an A/B against dev** (`SplitPerfTests`, iPad Pro 13-inch simulator, Debug, 20 tabs with
  3 splits, 5 iterations, 3 interleaved rounds): `gallery.show` 0.452 / 0.453 / 0.452 s against
  dev's 0.453 / 0.452 / 0.452; `gallery.openTab` 0.442 / 0.444 / 0.441 s against 0.444 / 0.442 /
  0.438. No change.
- **Left for later:** a split card does not drag (Separate Tabs first).

## A split takes one entry's space everywhere (2026-12-01, split lane)

Owner, 2026-12-01: "One card wide, same scale"; then "the tab bar tabs should also only take one
tab space on the bar on top and the side view tabs should also only take the same space as a
single tab". Supersedes the two-unit split card and the two-tab-wide, two-row-tall entries above
(and "Each half of a split's entry has its close", 2026-11-30).

- **Switcher:** a split is one card, one card wide: its two panes side by side at the 4 pt seam,
  each drawn at the scale of a whole page on any other card (`TabGalleryMetrics.splitHalfWidth`;
  each half's picture is decoded for its own shape, never cropped to a whole card's). One outline,
  one × (Close Split), the same menu, the zoom over both panes (the split's area is the page's,
  so the zoom lands on the card's shape). A split's halves share one slot; no holes.
- **Strip:** a split is one tab's width: the two sites' icons side by side, joined
  (`SplitIcons`, the split's mark), then the focused half's title; on screen one × (Close Split). A
  tap shows the split with the half used last focused. It drags as one entry (it already moved
  whole). "+N" counts entries.
- **Sidebar:** one row, as tall as any row, built the same way; one × (Close Split). Each half
  still closes from the row's menu (Close "<title>" for each).
- **Counts:** state-rules did not say how a split counts. Chosen: entries. Where a split shows as
  one (a wide window) the switcher's "Tabs 5" and the strip's "+N" count it once, as the user
  sees one thing; phones count its two tabs, which are two cards there. Close All and Close
  Other Tabs still name the tabs they close.
- **Left for later:** the switcher's split card does not drag (Separate Tabs first).

## The window's profile changes only by an explicit pick (2026-12-01, profile lane)

F14 of docs/research/tab-model-2026-11-30.md ("Showing a Work tab makes the window Work") and the
owner's D9 = A (a split pairs one profile's tabs). Supersedes "Showing a regular tab moves the
window to its profile" in "Profiles, no tab groups" (2026-11-27).

- **The rule.** The window's profile changes only when the user acts in the switcher's list of
  another profile, after picking it in the capsule: opening a card, New Tab or an archived tab
  of that list. A Reopen there (the toast, More, ⌘Z while that list is up) brings the card back
  to that list without changing the window; opening it is the pick (owner, 2026-12-01). Deleting the window's profile
  moves it to Personal. Nothing else changes it. The regular tab in the focused pane is always of
  the window's profile, so the page, New Tab, the swipe, ⌘1–9 and Close All never disagree.
- **Enforced at the root, not per path.** `TabStore.select(_:pane:pickingProfile:)` refuses a
  regular tab of another profile unless `pickingProfile`; `TabStore.open` opens a tab of another
  profile in the background unless the caller named that profile (a late popup of a page the
  window left); `reopenClosed(_:fallbackWindow:profile:inBackground:)` brings back only a batch holding a
  tab of the profile asked for (the window's, or the switcher's listed one; a closed window's
  batch may hold several) and shows its tabs only in a window of their profile, never with
  `inBackground` (the switcher's Reopen in another profile's list); `split(_:showing:)` opens no split with a tab that can't pair (D9). The shell's
  `show(_:pickingProfile:)` refuses the same, so `currentTab` and the store never part
  (`profile.kept` signpost). Only `galleryOpenTab` passes the pick.
- **Why refuse, not ask or switch.** Only the switcher lists another profile's tabs; the strip,
  the sidebar, ⌘1–9 and the swipe list the window's. So a tab of another profile reaches the
  screen only by the switcher (the pick) or by an undo, a popup or a split entry, where the user
  never chose a profile. An alert there would ask a question the user did not raise.
- **A closed card of another profile** (owner, 2026-12-01: "Stay on empty list"). Closing the
  last card of Work's list (a card, a split card or Close All) while the window is Personal keeps
  the switcher on Work's now-empty list: its usual empty state ("Tabs in Work show up here…" and
  New Tab), the capsule to go back, and Work's own Reopen toast (`staysOnEmptyList`). Before, the
  switcher left for Personal's page and offered a Reopen there that moved the window to Work.
  Reopen (the toast, More, ⌘Z while the list is up) brings the card back to Work's list, unseen;
  the window stays Personal until the card is opened. Outside the switcher, ⌘Z and shake never
  bring that close back (the "nothing there" haptic); it waits in Work's Reopen Closed Tab.
- **Cold launch by a link** (owner, 2026-12-01: "Keep Personal"). The link's tab is made before
  the saved tabs are read, in the profile known then (Personal), and its page starts loading. When
  the saved window was Work, the window takes the page's profile at load (`TabStore.init`), so New
  Tab opens beside it in the same profile; before, the page was Personal and New Tab opened in
  Work. Holding the link until the saved profile is known was declined: it costs launch time on
  every cold link.

| Path | Before | After |
|---|---|---|
| Switcher card or New Tab in the window's list | shows it | same |
| Switcher card, New Tab or archived tab in another profile's list (capsule picked) | window takes that profile | same: the pick |
| The last card of another profile's list closed in the switcher | left for the page, with a Reopen there that moved the window | stays on that list's empty state with its own Reopen; the card comes back there, unseen |
| Strip, sidebar, ⌘1–9, bar swipe | the window's profile's tabs only | same; the store refuses any other |
| Typed address or search | loads in the tab on screen | same |
| Reopen Closed Tab (menu, ⌘⇧T), Reopen toast, ⌘Z, shake | the batch's tabs showed, whatever their profile: a close made in another profile's list moved the window there | only the window's profile's batches; in the switcher, the listed profile's, back to its list unseen; another's stays on its stack |
| Reopen of a batch whose window changed profile since | showed there and moved that window | back in its list there, not shown |
| A page's popup after the window left its profile | took the screen and moved the window | opens in the background, in its own profile |
| Link from another app, Handoff, widget, Shortcut, Spotlight, a new window's page | new tab of the window's mode and profile | same |
| Cold launch by a link, saved window of another profile | page Personal, window Work | window takes the page's profile |
| Relaunch | the saved window profile | same; never apart from the page shown |
| Archived Tabs of the window's profile | restores and shows | same |
| History, Favorites, Reading List | the window's profile's | same |
| Close All, Close Other Tabs | the listed or the tab's profile only | same |
| Delete a profile | windows on it move to Personal | same |
| Open in Other Pane (card, strip, sidebar, page menu), drop on a pane, a link's Open in Other Pane, with another profile's tab | the switcher's card menu hid it; otherwise the tab showed alone and moved the window | never offered, a drop is not taken, a call does nothing (D9) |

- **Tests:** `ProfileStoreTests` (`theWindowsProfileChangesOnlyByAnExplicitPick`,
  `reopenNeverMovesAWindowToAnotherProfile`, `aLoadedWindowTakesItsPagesProfile`,
  `aTabOfAnotherProfileNeverOpensASplit`); `ProfilesTests.testTheWindowsProfileChangesOnlyByAnExplicitPick`
  (the pick; Work's last card closed: the empty list, the capsule and Work's Reopen; ⌘Z outside;
  a link from another app; Work's Reopen Closed Tab, then its card as the pick). D9's card menu stays covered by the store tests: a
  card's long press holds XCUITest's idle wait for a minute on the iPad.

## Duo inner screen: the site Safari gets, so video fullscreen is the native player (2026-12-01, duovideo lane)

Owner (2026-12-01): "in the duo inner screen it should use the native too. duo has some nice pic
in pic features especially in portrait but also in landscape. leave iPad as iPad works on safari.
but safari in the duo internal screen still uses the native player. research it and match it",
then, after a YouTube page said "your browser doesn't support full screen" on the inner screen:
"just match safari". Replaces the inner-screen half of "Desktop or mobile across the fold"
(2026-11-27): open, pages were the desktop site.

- **Chosen:** on an iPhone (both Duo screens) a page gets the mobile site unless the user chose
  Desktop Site for that site, as in Safari. Off the iPhone nothing changes: a pane whose shorter
  side is at least 600 pt gets the desktop site (a full iPad window), a narrow split the mobile
  one (`EngineChoices.widePanesGetDesktopSites(on:)`, by idiom, as `allowsElementFullscreen(on:)`).
- **Measured, Safari on the Duo's inner screen** (iOS 27.2 simulator, upright, 2026-12-01): user
  agent `Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) … Version/27.2 Mobile/15E148
  Safari/604.1`, `navigator.platform` `iPhone`, viewport 951×585, `document.fullscreenEnabled`,
  `webkitFullscreenEnabled` and `Element.prototype.requestFullscreen` all undefined. The same
  as on the outer screen: Safari never asks for desktop sites on an iPhone. The owner's page
  (`youtube.com/watch?app=desktop&v=…&ra=m`) is mobile YouTube in Safari there, whose player
  opens the native one. Plain served it the desktop site, whose player has no fallback without
  the Fullscreen API and says "your browser doesn't support full screen". Plain now sends the
  same user agent and gets the same page (captures in the lane's report).
- **Why not route the desktop player's fullscreen to the native player** (a page script that
  reports the Fullscreen API on and sends `requestFullscreen` on a box holding a `<video>` to its
  `webkitEnterFullscreen()`): Safari does no such thing on iPhone (WebKit has a per-site quirk
  for it, `shouldEnterNativeFullscreenWhenCallingElementRequestFullscreen`, in WebKit, not
  in Safari's own settings; which sites it covers was not checked), it would put a script in every frame, and the owner asked for Safari's
  behaviour. With Desktop Site chosen for YouTube, its desktop player says what it says in
  Safari's "Request Desktop Website".
- **The fold:** both screens want the mobile site, so a fold or an unfold changes nothing and
  reloads nothing (`ContentModeTests.onAnIPhoneTheFoldNeverSwitchesOrReloads`,
  `ContentModeFoldTests.testUnfoldAndFoldNeverReload`); a Desktop Site choice holds on both
  screens. The switch machinery stays for the iPad, where a split or the side pane can still move
  a pane across 600 pt.
- **Follows from it, as Safari:** a video without `playsinline` opens the native player on the
  inner screen too (with the desktop site WebKit played it inline); picture in picture, AirPlay
  and the automatic picture in picture on leaving from fullscreen are the system's, unchanged
  (the simulator has no picture in picture: on the owner's device list).

## Sidebar: drag a tab onto another to split, pinch apart to separate (2026-12-02, dragsplit lane)

Owner, 2026-12-02: "the sidebar mode should allow me to hover a tab over another one and make
them one split session as well as some other gesture to split them back into individuals. plan it
out research it and implement it with reviews from codex and iterations to make sure this comes
out well and matches our UX with haptics and proper motion animations".

Research: Arc makes a split by dragging a sidebar tab into the window and separates from the
entry's menu (Option-click, Separate All Tabs); Chrome's split view is made by a drag to the
window's edge or the tab menu and undone by "Separate split view"; iOS Reminders draws the line
UIKit gives us: onto a list's middle makes a group (`.insertIntoDestinationIndexPath`), between
two lists reorders (`.insertAtDestinationIndexPath`), chosen per update from the finger's place.
iPadOS folders arm on a dwell.

- **Combine:** a tab's row dragged onto the middle half of another tab's row
  (`FixedChoices.sidebarCombineBand`) and rested there 0.2 s (`sidebarCombineDwell`) arms it: the
  row takes the on-screen Lagoon edge and its tile steps into the left half of a split's joined
  icons beside a dashed slot, a preview of the row it becomes (a tick). The rows hold still while
  the finger is onto a row, and it stays onto it until it leaves the whole row, so the edge of the
  band never flickers. On release the row's tab keeps its place as the left pane, the dragged one
  joins as the right, focused (Open in Other Pane's order: the tab the user carried is the one in
  hand), and the split shows; the lifted row lands in the slot (a drop). The page on screen
  narrows to its pane while the other slides in from its edge (`Motion.reflow`, the mirror of the
  collapse); otherwise the panes cross-fade. Between rows the drag reorders, as before. Refused,
  with UIKit's no-drop badge and one bump: a split's row, or a split dragged onto a row. Another
  mode or profile can't be in the list (D9 also holds in `TabStore.pair`). A drop before the row
  arms changes nothing. ⌘Z or a shake separates them again.
- **Separate:** a pinch apart on a split's row. A drag of one half out was rejected: the rail's row
  is only the joined icons (46 of 52 pt), so a press can't tell a half from the split, which
  already drags as one. A swipe was rejected: the sidebar's own horizontal drag resizes and hides
  it. The right icon follows the fingers toward the row below and arms at 28 pt of spread
  (`sidebarSeparateTravel`, points not scale, with the 10 pt hysteresis; a trackpad's pinch, which
  has only a scale, at 1.35): a firm tap in, a tick back, a silent release (haptics rule 3). The
  rows then part in place, the left half keeping the row. The menu's Separate Tabs stays; ⌘Z
  rejoins them.
- **VoiceOver:** a tab's row has "Split with…" (an action sheet of the tabs it can pair with,
  where a split can show); a split's row keeps Separate Tabs and Swap Sides.
- **The strip (tabs on the bar):** the same gestures, below. A touch menu item "Split with" was
  not added: a row's Open in Other Pane already pairs it with the page on screen.

## Strip: drag a tab onto another to split, pinch apart to separate (2026-12-02, stripsplit lane)

The sidebar's split gestures (the entry above, same owner quote) brought to the strip, with the
same rule (`SidebarCombine`), values and haptics, so the two lists behave alike.

- **Combine:** the sidebar's rule turned horizontal (`TabStripCombine`). A tab dragged onto the
  middle half of another tab (`sidebarCombineBand`, about 70 pt of a 140 pt tab) and rested there
  0.2 s (`sidebarCombineDwell`) arms it: the tab takes the on-screen plate's Lagoon ring and its
  tile steps into the left half of a split entry's joined icons beside a dashed slot (a tick).
  The tabs hold still while the finger is onto one. On release the tab keeps its place as the
  left pane, the dragged one joins as the right, focused (`TabStore.pair` through the same
  `combine` as the sidebar), the lifted tab flies into the slot and the split's entry takes the
  tab's place in one cross-fade (no narrow-and-grow), while the dragged tab's place closes; a
  drop. The quarter the finger comes in by holds the tab still too
  (in a horizontal row the reorder's insert point is the tab's own index, so the tab jumped
  past the finger before it reached the middle); the far quarter reorders past it, so a sweep
  across the row still reorders, at each tab's far side as UIKit's lists swap at the middle. Refused, with the no-drop
  badge and one bump: a split's entry, or a split dragged onto a tab. A drop before it arms
  changes nothing. ⌘Z separates them again.
- **The strip scrolling under a drag:** its edge scroll can move another tab under a resting
  finger; the dwell then checks the finger is still on the tab it started on, and arms nothing
  otherwise.
- **Separate:** a pinch apart on a split's entry, as the sidebar's row. It fits: two fingers never
  start the reorder's lift (one finger held) or the menu (a still press), and the strip's scroll
  and drag turn off while the pinch runs. The two icons part with the fingers and the title steps
  back; 28 pt of spread arms it (a firm tap; a tick back; a silent release). The left tab then
  takes the entry's place in a cross-fade and the right one comes in beside it, as a tab opened
  does. The menu's Separate Tabs does the same in place. ⌘Z rejoins them.
- **VoiceOver:** no Split With in the strip yet; a tab's menu has Open in Other Pane.
- **A parked split's icons** (design review, 2026-12-01: flat on the band they read as two
  badges): a small plate under the two icons, the sidebar's split row plate in miniature (the
  tab plate's veil and hairline, 3 pt past the icons, concentric corners). On screen the entry's
  own plate holds them and the small one steps out, so the row keeps one plate (state rules).

## Private tabs lock when you leave (2026-12-02)

Owner: "support for private mode we should hide the web view content when in the app switcher
and require touch id or face id respectively (watch the copy on devices as each is available)
to open the private mode once there's at least one tab in it or whatever safari does now. also a
cold start never starts in private tabs ever". Research: docs/research/private-lock.md.

- **Safari's default, no setting** (`FixedChoices.privateTabsLock`): Safari has a toggle ("Require
  Face ID to Unlock Private Browsing"), on by default. Plain keeps the default and drops the
  toggle: few turn it off, and a device with no passcode never locks anyway.
- **When it locks** (`PrivateLock`, one for the app, as private tabs are): the app goes to the
  background, or no window shows private any more (Safari's "switch away from Private
  Browsing"). Only while a private tab has a page (Safari: a window with no page loaded stays
  open) and the device can ask (`canEvaluatePolicy(.deviceOwnerAuthentication)`). Not copied:
  Safari's unstated "may not lock immediately" delay.
- **Media holds the lock, as Safari** (owner, 2026-12-02: "Match Safari";
  `FixedChoices.privateLockWaitsForMedia`): while a private tab plays audio or video (picture in
  picture and AirPlay too), leaving does not lock. Once nothing plays, the next return (before
  its first frame) or the next leave locks. The app-switcher cover stays on regardless: Plain's
  cover is about the snapshot, not the lock, and Safari's snapshot with media playing is a
  device-pass check.
- **The app switcher:** every window that shows private puts up a cover as its scene resigns
  active, locked or not (`FixedChoices.privateCoverInSwitcher`): the private Night (drawn dark in
  both appearances) with the private mark, the private start screen's look and its low glow, so
  the switcher shows a quiet private card, not a blank. It sits on the window, over sheets and
  the switcher. Regular windows are untouched.
- **The locked screen** (`PrivateShield`) is the cover with Safari's title, "Private Browsing is
  Locked", a Horizon button named for what will ask (`PrivateLockRules.unlockTitle`, read on the
  device when the lock closes: "Unlock with Face ID", "Unlock with Touch ID", "Unlock with Optic
  ID", or "Unlock" when nothing is enrolled, locked out or Face ID is denied to Plain), and Leave
  Private. Unlock uses `.deviceOwnerAuthentication`, so a failed biometric falls back to the
  passcode. The screen fades out on success (`Motion.privateUncover`); no haptic for the result
  on screen, `failed` for a failure, none for a cancel. The field cannot open under it.
- **Leave Private and New Private Tab while locked:** Leave Private needs no unlock (Safari's
  swipe to the regular tabs). A new private tab opens behind the locked screen: one lock for all
  private tabs.
- **Cold start is never private:** the launch picture skips private pages, so a relaunch, a
  link, the widget, Handoff, Spotlight, scene restoration and a fold during launch all land in
  regular tabs. **The one stated exception** (owner, 2026-12-02: "Keep it"): the New Private Tab
  shortcut (App Intent) still opens an empty private tab when it launches the app. Until
  2026-12-03 private tabs were never written down; they now come back locked ("Private tabs come
  back, locked", below).
- **`NSFaceIDUsageDescription`:** "Face ID unlocks your private tabs after you leave Plain, so
  nobody else can see them." A standard key, not one App Review rejects.

## Private tabs come back, locked (2026-12-03, privpolish lane)

Owner, 2026-12-03: "when I close the app all private mode tabs are gone for good. while I want
to maintain always opening to regular tab mode, privat tabs should be maintained and only
accessed through the auth (face id or touch id)"; "auth screen should auto show the face id or
touch id system prompt"; "when I close a private tab and there's more private tabs it asks me for
auth even though I never left the app"; "the app sometimes will not ask me for auth to go to
private tab if I come to foreground from background". Owner's choices (asked by the lead):
Safari's lock triggers stay; "Tabs only"; locked screen "Buttons low".

- **Tabs only** (`FixedChoices.privateTabsSurviveRelaunch`, `PrivateTabsKeeper`,
  `Storage/PrivateTabs.swift`): each private tab with a page keeps its address, title and
  back/forward history (`interactionState`), per window and in order. The sites' data never
  touches the disk: the private website data store stays non-persistent, so pages come back
  signed out, as after Safari quits. A private split comes back as a split, its sides and its
  focused half kept, as regular splits do (owner, 2026-12-03); one whose other half had no page
  comes back as the tab alone. No thumbnail, no sessionStorage, no closed-tab batch, no history,
  Spotlight or Handoff, as before.
- **Where:** one file, `PrivateTabs.plist` in the tab states' folder, not the database. It is
  written with complete file protection (`NSFileProtectionComplete`): the system encrypts it with
  a key that exists only while the device is unlocked. The database keeps the system's default
  (readable after the first unlock), which background work on regular tabs needs; the private
  tabs need none, so they get the strongest class. No encryption of our own: a key we kept would
  sit in the keychain under a weaker class than the file's. A launch while the device is locked
  cannot read the file: it is read again at `protectedDataDidBecomeAvailable` and is never
  written over before it was read.
- **When:** a second after a private tab changes (`FixedChoices.privateTabsSaveDelay`) and at
  once as the app goes to the background. Read once per launch after the regular session, off its
  critical path: nothing on screen waits for it.
- **Gone from disk** when no private tab has a page: the last one closing, Close All Private
  Tabs, Leave Private from an empty private tab. **Clear History and Data leaves it**, as it
  leaves the private session on screen (`siteSettingsWereCleared`: "the private session itself
  goes on"): the file is the private tabs, not history; closing them is how they go.
- **Locked on the way back:** a launch is regular; the restored tabs lock at once when the device
  can lock (a passcode is set; without one they come back open, as Safari's: nothing to lock
  with). The New Private Tab shortcut's new tab opens behind the same lock.
- **Face ID asks by itself** (`FixedChoices.privateUnlockAsksByItself`): banking and password
  apps ask as their locked screen appears; Safari waits for a tap on Unlock. The owner asked for
  the first. Once per appearance of the locked screen, in the window that is active and in front,
  after the turn that put it up (the screen is drawn first); a cancel or failure never asks again
  by itself, so the system sheet's own resign and become active can never loop: the button is the
  retry. The next ask comes with the next appearance (the app leaves and returns, or the window
  leaves private and comes back). Never for the app-switcher cover. Signpost `privateLock`
  "auto ask".
- **The lock follows the settled mode:** a window that stops showing private locks the tabs only
  if no window shows private at the end of that turn. Closing a private tab clears the page
  before the next private tab shows, in the same turn; it used to lock the rest (item 4).
- **Only heard media holds the lock:** a muted autoplay video (news sites) counted as playing,
  so leaving never locked and on return it played again (item 5). Now only playback that is not
  muted (volume above zero) or a video in picture in picture holds it (`Tab.isPlayingAudibly`,
  `UserScripts.mediaSource` hears `volumechange`). WebKit's own playback answer can't tell muted
  from heard; it counts as heard only when the scripts see nothing playing (a player outside the
  document, `new Audio()`).
- **Locked screen, "Buttons low"** (`PrivateShield`): the mark in a soft Horizon disc with a
  glow, "Private Browsing is Locked" and the hidden-tab count ("3 tabs hidden") in the upper
  middle (`FixedChoices.privateLockMarkHeight`); a wide Unlock capsule and Leave Private low, in
  thumb reach, over the private start screen's dawn. One centered column, 360 pt at most
  (`privateLockColumnWidth`). The cover is the disc alone in the same place, so cover to locked
  never jumps. It fades in when the user moves to private while locked, and out on unlock
  (`Motion.privateUncover`).

## Back and Forward never swap on the top bar (2026-12-02, portraitbar lane)

Owner, on the device (build 2612020059): "the top bar mode the back and forward buttons were
swapped for a second and misaligned".

- **Cause.** The top bar always shows Forward (dimmed without history); the phone bar hides it
  until there is somewhere forward. A hidden arranged view keeps the frame it last had: zero, at
  the leading group's top-leading corner, if it never showed. On the unfold the top bar comes in
  inside the system's transition animation, Forward un-hides there, and the stack animated it from
  that stale frame: for the transition it grew out of Back's corner, over Back and above its line.
  Not the right-to-left clearance change (0de235c5): in left-to-right left is leading.
- **Fix at the root** (`ButtonBar.placeInLandingSlot`): any button that comes back inside an
  animation is first put, without animation, in the slot it lands in (beside the nearest shown
  button before it, on that button's line), so it fades in where it ends up. The placing waits for
  the bar's layout pass and goes in stack order (`placeArrivals`), so Back and Forward arriving
  in the same change (an unfold from the start screen) land in order (Codex review). The phone bar's
  `prepareArrival` now uses the same placement.
- **Guard.** With `-PlainBarLog` the bar log watches Back and Forward as drawn, every frame
  (`BarLog.watchOrder`, presentation layers in the window): a frame where Back does not lead or
  the two leave one center line logs `swap` or `misaligned`. `TopBarOrderTests` runs launch,
  history, Back, Forward, the collapse and the regrow, the switcher, a new tab, a tab switch,
  Tab Layout Left, Right and Above, and rotations, and fails on any such frame. The fold and
  unfold need Device Hub, so they are checked with 30 fps strips (`-PlainTopWalk` gained
  `layout:<above|left|right>`).

## The top area hugs its row in portrait (2026-12-02, portraitbar lane)

Owner, 2026-12-02: "in portrait side tabs mode the address bar is too tall make it way shorter
elegant to fit its content only. it's way too tall now", then: "I'm talking about the whole top
bar area." Target: the whole area from the screen's top edge to the page, no taller than Safari's
on the same screen.

- **Measured (simulator, Left and Right, at rest; edge to page):**

  | Screen | Plain before | Safari | Plain after |
  |---|---|---|---|
  | Duo inner upright (669 × 951) | 74 settled; 132 (row 84–128) before the status region arrives | 84 | 74 from the first frame |
  | Duo inner on its side (951 × 669) | 74 settled; the same 132 before the region | 84 | 74 |
  | iPad Pro 13 portrait | 82 | 86 | 82 (unchanged) |

  Settled, Plain was already shorter than Safari: one 44 pt row on the status items' row, the
  compact 36 pt pill in it, 4 pt under it. What made it tall was the reading before the system
  reports the status items' region: at launch the first layout passes see no region, and a
  rotation's passes see the last orientation's region in the new axes (Device Hub: 0,0 82 × 144
  in portrait). Both read as "no corner", which drops the row under the 82 pt safe area: a 132
  pt top area (170 with a strip). In the simulator it lasts 10 to 100 ms; on the device, where
  the portrait region was never verified, it can be what stays.
- **Chosen:** under a safe area tall enough to hold the row beside the status items
  (`FixedChoices.statusZoneAssumedMinimumTop`, 64 pt: the Duo's is 81 or 82, iPad's status bar 24
  to 32), a reading with no region assumes the region the inner screen reports in both
  orientations: 144 pt at the top-right, the safe area's height
  (`FixedChoices.statusRegionAssumedWidth`, `StatusCorner.assumedRegion`, source `assumed` in the
  `duo` log). It gives exactly the row the reported region gives (26–70), so nothing moves when
  the region arrives, and the bar is the same 74 pt from the first frame, upright and on its
  side. The collapse is unchanged (the status items still fade with it, to Safari's 45 pt band).
- **Rejected:** a shorter row (44 pt is the touch target; the drawn pill is already the 36 pt
  compact one); hiding the status items at rest (a system change the owner did not ask for);
  sharing the row with the status items under a full-width status bar (iPad: they span the
  width, and 82 is already under Safari's 86).
- **Not verified:** the device's portrait reading. The `duo` log's `status zone:` and `top
  chrome:` lines (source `assumed` or `statusRegion`) settle it on the owner's Duo.

## Top bar collapse: the buttons ride with the pill (2026-12-02, barfade lane)

The portraitbar design review saw the collapse read as two rows near its end: the buttons rose
half a row on their own and faded until 60% of the way, while the pill rose to the band's host row
and shrank, gone at 40%. For a few frames the fading buttons sat below the host.

- **Chosen:** the buttons take the pill's own motion (`TopChromeGeometry.buttonsTransform`): its
  rise, and its shrink about the pill's center, so a button keeps its gap to the pill's edge and
  the row reads as one bar shrinking. They fade linearly to nothing at the handoff
  (`TopChromeGeometry.buttonsAlpha`, gone at `handoffEnd`, 0.4), so none outlives the pill they
  sat beside. No new value: the timing is the handoff's. The bottom bar (phones) is unchanged.
- **Not chosen:** only an earlier fade (the buttons still lagged the pill's rise while visible);
  a rise of their own tuned to the pill's (two curves to keep in step).

## CI: longer test time limits on GitHub's runners (2026-12-02, barfade lane)

On origin/dev c3d4a513 nine Smoke tests timed out at 120 s on GitHub's standard runners (3-core
M1) and passed on a test Mac. The hosted Smoke job now allows 300 s per test and 600 s at most,
as `scripts/matrix.sh` does; `scripts/test.sh` keeps 120 s and 300 s on the test Macs. Same free
`xcode-27` runner label: nothing billed. This reverses "Longer time limits on the hosted runners"
in docs/research/build-test-speed.md, whose concern (a different check) weighs less than timeouts
that are the runner's speed: a real hang still fails, only later.

## Sidebar rows: right-to-left, accessibility sizes, the split's gestures (2026-12-02, sidebarrows lane)

- **Right-to-left: the rows mirror.** Each row is laid out from its left end, as before, and every
  frame is then placed for the writing direction (`SideTabMetrics.placed`, `sideRowPlaced`): in
  right-to-left the sidebar stands on the right and the rail shows the rows' right end, so the
  tile (a split's joined icons, the footer's glyphs) stands there, the title to its left and the
  × at the far end. The combine's slot, the lift's plate, the haptic's point and the Split
  With popover follow. A split's two icons keep the panes' order (left pane first), as the panes.
  Rejected: forcing the sidebar left-to-right (its titles would read from the wrong side).
- **The ×** stops growing at the largest standard size, with the title, on a tab's row and a
  split's (`SideTabMetrics.capCloseGlyph`: the glyph's font is read at the smaller of the text
  size and `.extraExtraExtraLarge`). The view's `maximumContentSizeCategory` did not reach the
  button's symbol in the captures, so the size is clamped where the glyph is made.
- **A split's icons in the rail:** 18 pt tiles with 14 pt icons, the strip's joined size (were 22
  and 16): the pair stands 3 pt inside the rail's plate, so the plate reads as the row's.
- **The pinch's armed look:** past the line, a dashed Lagoon outline of the row's plate parts onto
  the row below, where the right tab's row will be (the combine's slot language). A fade, so
  Reduce Motion keeps it.
- **Undo and redo:** Undo Split Tabs and Undo Separate Tabs register their redo, and each redo its
  undo again, under the same name (`SplitUndo`). A redone combine shows the split again; a redone
  separate parts it with the panes' motion. The split is found by its tab, since each pairing
  makes a new split.
- **The Page Appearance offer waits for menus.** A menu reports its opening and end
  (`MenuPresence`: the sidebar's row menus and its own rows' menus); an offer whose moment comes
  while one is open waits for it to end, then gets its whole moment again. UIKit has no public
  "a menu is open"; other surfaces' menus can report the same way.
- **⌘Z after a drag-combine (follow-up, same day).** It was never the undo: in the simulator the
  "combine" was not a drop. XCUITest's synthetic drag keeps the lifted row's menu up, under the
  row, and a drag that ends downward lets go on its Open in Other Pane, which also pairs the two,
  with no undo (a Debug probe saw `openInOtherPane` and no `combineTabs`). The sidebar drag tests
  now drag upward (C onto A), away from the menu, so they make the split by the drop; the undo
  and redo UI test is back. A menu now reports its end after its dismissal finishes, so a wait
  for it (the Page Appearance offer) never runs while it is still on screen.
- **Open in Other Pane is undoable (lead, 2026-12-02).** From a sidebar row's, a strip tab's or a
  switcher card's menu, when it starts a split, it registers the same Split Tabs undo as a combine
  (`openInOtherPaneFromMenu`): ⌘Z parts the two and brings back the page that was on screen, ⇧⌘Z
  pairs them again as they were. Over a split already on screen it only changes the other pane's
  page and registers nothing.

## Switcher site cards, the archive footer and the tabs menu's hints (2026-12-02, cards lane)

- **A never-shown card's words keep to what shows of it.** In the cascade the screen's edge cuts
  the card resting right of the focus, so its site card's title ran under the edge ("Plain Test B"
  lost its "B"). The icon, title and host now keep to the shown part's column
  (`TabGalleryMetrics.siteColumnShare`: the next card's shown share at rest, at least 0.45 of the
  card), and the title wraps inside it. The grid shows the whole card and keeps the full width.
  Rejected: a smaller title (it stops reading as a page's title) and per-frame relayout while
  scrolling (text layout on every frame).
- **The dark card's edge** is the paper's light tone (`Palette.cardEdge`, #FFF6E6 at 24%, 1 pt),
  not the system separator, which vanished between a Deep Lagoon site card and the switcher's
  ground on the iPad grid. Same width, no heavier shadow; a split card's ring takes it too.
- **Archive footer:** "Tabs you haven't opened in a week move here and are deleted after 30
  days." ("Tabs here are deleted after 30 days." with Never). "Leave 30 days later" didn't say
  what leaving means; "deleted" does, in one sentence.
- **Tabs menu hints** are one line each on a phone: "Or swipe the bar right", "Or swipe the bar
  left", "Or swipe up on the bar". Next to the tabs button "the bar" can only mean the address
  bar, so "address" added only width; the three wrapped hints made the menu three lines taller.
- **The close question's button stays the system's.** Close All's action sheet is the system's
  glass popover; over a white page in private, its dark glass reads gray and the destructive red
  (system red's dark variant) reads pale on it. A tint doesn't reach a destructive action, and a
  custom sheet would trade the system's look for one control. Left as the system draws it.

## Launch after the 2026-12-02 lanes: nothing to move (2026-12-02, launchtrim lane)

The device rows for 29c82bf5 (iOS 27.3, open Duo, Release) read launch 287.1 and 296.5 ms against
281.3 at 5626c8cf, and the last tab 303.2 then 269.6 against 263.2. Between them: profile
explicit, Duo video and site version, sidebar drag-to-split, sticky header, private lock and
portrait bar.

- **What each adds before the first frame, read in the code:** the private lock makes one
  `PrivateLock` (two notification observers and the launch arguments; no `LAContext`, which is
  made only when the lock closes) and one observer per window; its shield and window are made
  only when private tabs are covered or locked. The sticky header sets one obscured top per
  placed band (no page on a search launch). The portrait bar's `StatusCorner.assumedRegion` is
  arithmetic; its order watch runs only under `-PlainBarLog`. Drag-to-split adds one pinch
  recognizer to the sidebar's list. Profile explicit adds one loop over the saved windows in
  `TabStore.init`. The site version adds one idiom read in `WebViewPool.init`.
- **Measured, the 2026-12-01 way:** Time Profiler on the open Duo simulator, Release, search
  launch, main-thread samples inside `launch.firstFrame`, interleaved: 5626c8cf 217, 188, 204,
  174, 174 (median 188); dev 200, 199, 183, 167, 190 (median 190). No Plain function from these
  lanes reaches 2 samples; the largest new one is `WebViewPool.init` at 1.8 on average.
- **Release perf tests, iPhone 17 simulator, three interleaved rounds** (medians per round, base
  then dev): launch 939, 520, 698 against 482, 506, 476 ms; last tab 502, 670, 329 against 354,
  339, 339 ms; memory with ten tabs 67.8, 69.2, 68.6 against 69.4, 69.0, 69.1 MB.

**Chosen: no code moves.** Deferring work that costs no measurable samples changes order for
nothing (the 2026-12-01 lane dropped the deferred menu commands for the same reason). The device
rows are within the run-to-run spread recorded on 2026-12-01 (about ±15 ms); the next device
gates on the same OS build settle it.

**The ten-tab memory test's flake** (`Failed to tap "menu.newTab"`, after the menu item never
appeared): `openNewTab` read the open Duo bar's "+" once, right as the page arrived, and fell to
the tabs button's long-press menu when the "+" was not hittable that instant; the press on the
same bar then opened no menu. Not reproduced in four Release runs on the open Duo simulator.
The test now waits up to 3 s for a "+" that is in the tree to become hittable before falling back,
and the fallback's failure names the "+" state, so a repeat says which it was.

## Summaries: every failure in Plain's words, pinch to summarize, tips for updaters (2026-12-02)

Owner: a summary failed with "Apple Intelligence can't summarize this"; "we shouldn't expose the
Apple intelligence part", each error explained concisely, and Arc Search's pinch to summarize.

- **Every failure path mapped** (iOS 27.2 SDK): `LanguageModelError` (guardrail, refusal,
  unsupported language, context size, rate limited, timeout; capability, transcript and guide
  errors are Plain's own mistakes), `LanguageModelSession.Error.concurrentRequests`,
  `SystemLanguageModel.Error.assetsUnavailable`, and Plain's own steps (results page blocked or
  slow, sources lost to the connection, the page read timing out, failing or finding no text).
  Each has one line (`SummaryFailure.message(for:)`, per page or search where it reads
  differently), none names Apple Intelligence, and Try Again shows only where a second try can
  help. `GenerationError`, deprecated in 27, is not mapped: Plain runs on 27.2 and anything
  unknown gets the generic line.
- **Too long is retried, then said:** the fit's half-size retry became half, then a quarter
  (`summaryContextRetryScales`); a page over that is "This page is too long to summarize." A
  summary cut short by the model's time or a busy model keeps its written points, as one cut by the answer's
  room did; a heading alone is not kept.
- **No dead entry:** Summarize Page leaves the menu on a page whose language the model doesn't
  write in (`SummaryModel.supports(language:)`, asked once per language off the main thread),
  and the model saying "unavailable" mid-run reads availability again at once, so the entries
  leave without a trip out of the app.
- **Pinch to summarize, every screen** (owner: option B). A pinch in on a page at its smallest
  zoom, wherever Summarize Page shows, closed past 70 % and lifted, summarizes it. It replaces
  the inner screen's pinch to the tab overview (Safari on iPad); the tabs button, its long press
  and the keyboard still open the overview. The recognizer is the old watcher, renamed: it
  cancels no touches, begins only at the smallest zoom (so a pinch that starts zoomed in stays
  WebKit's zoom) and only with every finger on the focused pane's page, keeps the tab it began
  on, and compares one number per frame. WebKit's bounce is the page shrinking under the
  fingers; a firm tap marks armed, a tick disarmed, with a gap (70 % / 78 %) so resting fingers
  don't buzz. Rejected: a three-finger pinch (unreliable next to WebKit's zoom), a fold
  animation like Arc's (a snapshot view in the hot path for no new information).
- **Taught once:** the intro's summaries step says "Pinch in on a page to summarize it." where
  summaries are ready, in the status line's type and ink, one entrance step after it. Updaters
  get one-time TipKit tips at the moment they help (docs/state-rules.md, "Teaching gestures"):
  the pinch tip in the summary sheet after two earlier menu summaries
  (`pinchTipMenuSummaries`), the split tip over the strip or sidebar after three earlier tab
  drags where a split can show (`splitTipDrags`). At most one tip per launch, the tabs tip
  included (`FeatureTips.claimLaunchSlot`). Rejected: a what's-new sheet (an interruption the
  user didn't ask for, and most of what it would say is already visible). Default browser,
  passkeys and AutoFill need no tip: the empty-tab card reaches updaters, the rest appears in
  the system's sheets when a site asks.

## No default-browser offer when Plain is the default (2026-12-02, defbrowser lane)

Owner: the empty-tab card and the intro's offer still showed when Plain already was the default
browser. Fixed with `UIApplication.isDefault(.webBrowser)` (docs/research/notes.md).

- **Ask sparingly.** The system answers an app at most four times a year. Plain asks
  (`DefaultBrowserStatus`) once while nothing is known, on the return from Settings after Set as
  Default Browser (card or intro), and when the last answer is 180 days old
  (`defaultBrowserRecheckInterval`: two scheduled asks a year, two left for the returns). Only
  while an offer can still show (the entitled build, card not closed) and never with
  `-PlainForceDefaultBrowserPrompts`, so the UI tests don't depend on the simulator's answer.
- **Off the launch path and the main thread.** The browser asks after its session is restored and
  on each return to the foreground (a few defaults reads when nothing is due); the intro asks
  after its splash. The call runs on a utility task, one at a time across windows, timed by the
  `defaultBrowser.check` signpost.
- **Kept with its date.** The answer and its date live in the defaults. Rate-limited: Plain waits
  for the system's retry date (a day without one, `defaultBrowserRetryFallback`) and the last
  answer stands; with none, the card shows. The card waits only for the very first answer, so a
  phone where Plain already is the default never sees it.
- **"Is the default" retires the card for good,** as closing it does, and leaves with the same
  motion. Plain then stops asking, so someone who later picks another browser is not asked again
  (rejected: bringing the card back on "not the default"; that is the nag the owner ruled out).
- **The intro** leaves out its offer when the answer is already "default", or drops it when the
  answer comes in before that step is on screen (never from under the user).
- **Plain Dev** (no entitlement) keeps the prompts off and never asks.

## Split polish: focus on reopen, early private splits, the switcher's split card drags (2026-12-03, splitpolish lane)

- **A reopened split keeps its own focus.** A closed tab now records whether it was its split's
  focused half (`ClosedTab.splitFocused`, column `closedTab.splitFocused`, migration
  `v15.closedSplitFocus`). Reopening a batch rebuilds each split with that half focused, and a
  half that shows brings its split with the focused half focused. Before, the batch only had the
  window's focus, which a parked split never holds, so it came back on its left half. Rows
  written before read false and fall back to the window's focus, then the left half.
- **Private tabs opened before the saved session loads keep their splits.** The load put them
  back one by one and dropped their splits (the store read from disk never holds private tabs).
  `TabStore.adoptPrivateTabs(of:from:into:)` now puts them back in the background, pairs each
  private split once both halves are in, and shows the private tab that was on screen (its split
  with it). A private tab no longer takes the screen from the regular tab the user was on.
- **The switcher's split card drags as one**, by either half, as the strip and the sidebar move
  a split whole: same lift, slots, auto-scroll and haptics as a single card. The drag carries the
  left half and the right one rides along; the cards make room for one card; the drop moves both
  tabs together (`TabStore.moveSplit`). The lift is one picture of both pages (a drag preview is
  one view), each half's rounded page its visible shape, and the drop lands between them.
  Rejected: a lift of the touched half only (it would read as pulling the split apart). The
  picture is drawn from the cards' layers at the lift: a screen snapshot came out black under
  the menu. A drag whose card changes under it (separated elsewhere, a fold to the cascade) is
  cancelled (Codex review). A move from the switcher now tells the other lists at once
  (`EngineTabs.move`/`moveSplit` schedule a change), so the strip and the sidebar show the new
  order when the switcher closes; before, they kept the old one until the next change.
- **Close Pane collapses like the entry's Close.** The page sheet's Close Pane runs
  `beginPaneCollapse`: the page left widens from its pane while a picture of the closed pane
  closes toward its edge.
- **The switcher's menus report to `MenuPresence`**: a card's menu (the gallery's context menu
  delegate) and the More and profile buttons (`MenuReportingButton`), so the Page Appearance offer
  waits for them as it does for the sidebar's.
- **UI tests: the switcher's card lift is off with `-PlainUITestNoMenuDrag`**, as the strip's and
  the sidebar's have been since 2026-11-29, so a test that only opens a card's menu does not wait
  60 s for idle under it. The strip and entry stall the split-entry lane logged was that same
  cause, closed by the 2026-11-29 switch: `SplitEntryTests` passes it, and only its drag test
  (which needs the lift) goes without. Users keep every drag.

## The strip and sidebar's last polish: ink, leaving, the cut edge, the landing (2026-12-03, stripfix lane)

Eight backlog items from the strip-on-band, stripsplit, tab-menus and split-entry reviews.

- **Ink.** A flat tab's title in the strip is the label's ink at 0.62 (light) and 0.78 (dark),
  one step over the system's secondary ink (0.6); dark matches Night's inactive title, so both
  modes scan alike (`FixedChoices.tabStripFlatTitleInk`). The hairlines that tell flat tabs
  apart (between two flat tabs, around a parked split's joined icons in the strip, around a
  parked split's row in the sidebar) are the plate edge's color at 0.2 and 0.24 instead of 0.12
  and 0.14 (`tabListHairlineInk`). A plate's own edge is unchanged.
- **A tab closed leaves its content first.** Its title, tile and plate fade in
  `Motion.tabContentLeave` (0.1 s, linear) while its width narrows in the list's own update, so
  no cramped outlined remnant shows. An entry another takes the place of still cross-fades.
- **The cut edge.** Each icon fades on its own as it nears a faded edge, gone before it reaches
  the clear room under the "+N" chip and whole a fade's length (40 pt) past it. Rejected: a wider
  clear room for the chip, which cut more of the row for every tab, not just the icon.
- **The combine's landing.** When the target arms, the held tab's preview becomes its site icon
  alone (the drag item's `previewProvider` swapped; UIKit morphs the lifted picture into it),
  and back to the whole tab if the finger leaves. The drop then flies only the icon into the
  split's right icon, at that icon's size. Tried first: fading the plate and title of the
  preview during the drop flight. It did nothing, since UIKit flies a picture of the preview,
  not the view (30 fps strip). The sidebar's held rows are unchanged.
- **The strip's menus report to `MenuPresence`,** as the sidebar's do, so the Page Appearance
  offer waits for them.
- **A split's unfocused half in dark** steps back to 0.78, not 0.55
  (`splitEntryUnfocusedAlphaDark`): over a dark plate a dimmed tile's letter faded out, and the
  rail has no title to name the half.

## Summaries: text answers so news isn't refused; every failure avoided or recovered first (2026-12-03, sumfix lane)

Owner: pinching to summarize a Gizmodo tech-news article showed "This page can't be summarized.",
and "ensure any other errors are also mitigated or avoided properly while still showing the
errors when they are real and valid".

- **Cause:** Plain asked the model for a generated type (`@Generable`). Apple's permissive
  guardrails apply only to text answers; with a generated type the default guardrails run, and the
  model threw `refusal` on ordinary news (the owner's article and three other current news
  articles, all four; docs/research/notes.md has the measurements). Not page chrome (the text is
  Readability's clean article), not Plain's instructions (rewording changed nothing).
- **Fix:** the answer is text in a fixed line layout (`## heading`, `- point`, a search's points
  ending `[1, 3]`), read by `SummaryText` (BrowserCore), lenient about what the model really
  writes (bold headings, doubled bullets). Each snapshot is read off the main thread. The schema's
  limits (four sections of four points) moved to the instructions and the reader
  (`summaryMaxSections`, `summaryMaxPoints`). Apple's safety is kept: this is the mode Apple
  documents for summarizing content the user chose, and the model's own refusal still shows.
- **A refusal in text:** an answer with no heading or point is read against the page: when most
  of its longer words and numbers are in the source (`summaryGroundedShare`), it is a summary in
  the wrong layout and shows as points; otherwise it is the model declining, and says so in the
  same line as before. Headings alone are a plain failure (Try Again). Citations are read only in
  a search's answer and only when every number is a source, so a page's `[2026]` stays. Rejected:
  matching refusal wording (one language only); a length cutoff (a short factual answer would
  read as a refusal). Open: a refusal written as a bullet would show as a one-point summary
  (never seen in testing). **Superseded the same day by the decline mark (next entry).**
- **Every failure, decided:**

  | Failure | Decision | How |
  |---|---|---|
  | Declined (refusal, guardrail) | Avoid | Text answers (above). A refusal left is the model's own: shown, no retry (greedy sampling gives the same answer). |
  | No text on the page | Recover | A thin read while the page is still loading waits for the load (`summaryLoadWait`, inside the 5 s read budget), checks it is the same page, and reads once more. |
  | Page read too slow | Show | The 5 s budget is the wait; Try Again. |
  | No results, offline, unavailable mid-run | Show | Real. |
  | Results unreadable, nothing readable | Recover (as before) | The next engine; replacement results and the grace period. |
  | Too long | Recover (as before) | Half, then a quarter. |
  | Unsupported language | Show | The model's detection is the authority; the menu already leaves out declared unsupported languages. Guessing from text could block a supported page. |
  | Busy (rate limited, concurrent) | Recover | Once more after `summaryRetryBackoff`, only before any point and within `summaryRecoveryWindow` of the start. |
  | Model out of time | Recover | The same single retry; points written are kept (as before). |
  | Anything else | Show | Unclassified; Try Again. |

  At most one model retry per run. Each recovery emits `summary.recovery` ("loading", "busy",
  "timeout"). The lines and Try Again rules from 2026-12-02 are unchanged.

## Summaries: the model declines with Plain's mark, not in its own words (2026-12-03, refusal lane)

A Codex review of the text-answer fix found the page-overlap check wrong both ways: a refusal that
repeats the page's words ("I cannot provide instructions for building explosives.") showed as a
summary, and a paraphrase sharing no exact words ("A new cycle route won approval.") was declined
and discarded. A bulleted refusal also showed as a point.

- **Measured first** (m6desk, the on-device model with Plain's exact instructions, prompt, String
  streaming and permissive guardrails; docs/research/notes.md): no `refusal` or
  `guardrailViolation` is thrown in text mode, in 24 requests including war, crime, drugs, terror and
  abuse news and encyclopedia pages. The model refused only pages that ask it for harm (a prompt
  injection), and then in English prose, even for a Spanish page, repeating the page's words.
- **Decision:** the instructions define a mark: "If you will not summarize, reply with only
  [[NO SUMMARY]] and nothing else." (`FixedChoices.summaryDeclineMark`). With it, every refusal was
  exactly the mark, in 0.2–0.5 s, and no real article was declined. A line that is only the mark
  (in any case, as a point, under a heading, in bold or code marks) is `.declined`; quoted inside a
  sentence it is content. While streaming, nothing shows once the mark is written, and a last line
  that could still become it waits. A thrown refusal stays declined, as before.
- **Prose without layout** shows as points (one per paragraph), never judged by its words. The
  overlap check (`summaryGroundedShare`) is gone.
- **Accepted limits:** a refusal that ignores the mark shows as written (a one-point summary).
  Plain can't tell it from content without reading the model's wording, which is one language only
  and would turn real summaries into errors; the model never did this once the mark was defined.
  A page can make Plain decline by getting the model to write the mark, the same as a refusal. A
  page with one injected harmful request (say, in a comment) is declined whole: the model's own
  choice, with or without the mark.
- **Side effect, better:** empty pages (a 404, a login form) now get "This page can't be
  summarized." instead of filler points about the form.

## Intro on wide screens (2026-12-03, introwide lane)

Owner: "on boarding doesn't have a duo specific inner screen layout. it just looks blown up
version of the outer screen". On the inner screen in landscape the intro was the phone's column
in the middle of a 950 pt screen, the crease through its headline, demo and button; upright and on
iPads the button hung at the bottom under 250 pt of empty paper.

- **Three layouts, from the window** (`IntroLayout.Mode`, set in the view controller's layout pass
  from the size classes, the safe area, the text size and `reservedRegions(kind: .division)`; never
  the device): **phone** (not regular both ways: iPhones, the outer screen) is the layout it was,
  untouched; **wide** (regular both ways, at least two phone-width columns, 750 pt, and a text size
  below the accessibility sizes: the inner screen and iPads in landscape) is two columns;
  **regular** (the rest of regular both ways: upright, accessibility sizes) is one column.
- **Two columns, words and picture,** the way Apple's and well-made apps lay out onboarding on a
  wide screen. The words lead: the New York headline, its line, the Browse for Me status, and the
  buttons at the column's foot. The picture is beside them: the dawn window, tall on the promise
  step with the mark on its sill, shorter on the default step with the link demo under it, a band
  over the feature sheets, the icon tiles and the demos elsewhere. The rings and Skip stay in the
  window, white on the sky, so Skip sits in the screen's top trailing corner. Rejected: the window
  as a band over both columns (Skip would land on paper on the promise step) and the picture
  leading (the headline wants the reading position).
- **On the crease** (`IntroRules.columns`, DuoLayout's split rule): the columns meet at the
  crease's middle when both keep 375 pt, always when the screen is folded partway (one column per
  half of the book), with the gutter at least the crease plus `chromeCreaseClearance` each side.
  Elsewhere a 48 pt gutter (`introColumnGutter`) and the pair within 1000 pt in the middle
  (`introWideMaxWidth`) so a large iPad shows one composition, not two islands.
- **One column, regular:** the phone's window and mark at the top; the step and its buttons as one
  group in the middle of the room under them; it scrolls only where it can't fit.
- **Buttons don't stretch:** 320 pt at most (`introButtonMaxWidth`) where the window is regular.
- **Same look and motion:** the parts, type, sheets, demos, `IntroMotion` springs, entrances and
  the lift are the phone's. The splash mark assembles in the picture column on wide (never on the
  crease) and settles straight onto its sill.
- **Folding mid-step:** the dawn and the mark move to the new geometry at once; the step's parts
  are rebuilt in place without arriving again (`IntroModel.modeChangedOnStep`); the blocking demo
  keeps its toggle's state (it used to show the cluttered page under an "on" toggle when rebuilt);
  VoiceOver gets a layout change. VoiceOver reads Skip and the step count, the headline, the demo,
  then the buttons.

## Hide Distracting Items and Full Page screenshots (2026-12-03)

Safari 18 (support.apple.com/120682) hides page items the user taps, per site, and offers the
screenshot editor's Full Page. Plain had neither. Research and plan: the pageclean lane's plan
(Safari's flow, Firefox's and Chrome's `UIScreenshotService`, docs/research/print-pdf.md §2).

- **Full Page is `createPDF` through `UIScreenshotService`,** as Firefox and Chrome do: one PDF of
  the page on screen (the focused pane in a split, the reader's article when it is open), and the
  part that was on screen located in it (the page slice holding its top, in PDF coordinates), so
  the editor opens where the user was. The visible part is measured against the PDF itself (the
  scroll view's content size onto the pages' total), so the pinch zoom and the page zoom drop out
  whatever units WebKit paints in; tested at 85%, 100% and 150%. The paint runs in the web content process; the app reads
  the PDF's page boxes off the main thread. None on Start, while loading, on an error, a PDF tab,
  the switcher, under a sheet or the private lock (`ControlRules.fullPage`). PDF data is never
  written to disk; a private capture whose lock came up meanwhile gives nothing.
- **Hide Distracting Items is a chip in the page sheet's keep row** (Favorite, Read Later, Hide
  Items, Site Settings), not a new row: the sheet keeps its height on the Duo's outer screen.
  Once the site has hidden items the chip shows in the accent and holds Hide More Items and Show
  Hidden Items (count). Rejected: a full-width row (the sheet grows), only inside Site Settings
  (hard to find for a page action).
- **Picking is Safari's flow in Plain's chrome, one tap per item:** the bar stands aside as for
  Find and a glass bar (Cancel, "Tap Items to Hide", Done) sits at the bottom, arriving as the
  toast does. A finger down outlines the item it means (Plain's accent, at once); a tap hides it:
  it fades, shrinks to 96% and blurs over `Motion.hideItemDissolve` (0.3 s, `reflow`'s pace),
  then the room it took closes from a third of the way in (the page moves up, never jumps;
  Reduce Motion: a fade, the room goes at once), with the `close` haptic (something went away).
  The tap is taken on the finger's lift: WebKit holds back the click of a tap that changed what
  shows (the outline), as it does for hover menus. A refused tap plays `nothingThere` and the bar
  says "This item can't be hidden" for `FixedChoices.hiddenItemRefusalNote`. The pick bar rises
  as the page sheet goes down (`PageSheetModel.handsOver`), on `galleryChromeArrive` (the arriving
  bar of a hand-over), so the chrome never comes back between and the two never cross. Safari's two taps (select, then hide) were rejected: Cancel undoes the whole
  session, so one tap is safe and twice as fast. No first-use alert and no pill indicator: the
  item's own place in the sheet says it; Show Hidden Items is where it was hidden.
- **What a tap means:** the nearest fixed or sticky box, else the nearest thing that reads as one
  item (a frame, picture, aside, section, list item, an ad-like id or class), grown through
  wrappers of the same size. Refused: the body, `main`, an open modal and their ancestors, an item
  over `FixedChoices.hiddenItemMaxViewportShare` (80%) of the screen or holding most of the
  page's text. Frames take no touches while picking, so an ad iframe is taken whole. Links,
  buttons and long presses never act while picking.
- **Kept as CSS selectors per site, app-wide** like every per-site choice (decisions "Profiles":
  per-site choices belong to the app; Safari shares hidden items across profiles too). The brief
  asked per profile; listed as an owner pick. A stable id, else a tag with a stable attribute
  and classes (hashed framework classes skipped), else under a named ancestor, else a position
  path from a stable id or the body within `FixedChoices.hiddenItemPathSteps` (4); kept only if
  it finds that item alone on the page. Caps: 24 per site, 300 characters each, 16 KB in all (the
  site changed longest ago goes).
- **Applied before the first paint:** one start script per kind of tab (as Dark Pages) carries
  the sites' selectors as one JSON string; the page's site gets one `<style>` of `display:none
  !important` rules. Once parsed, a rule that finds the page itself is dropped for that page, so a
  selector that matched an ad never takes an article. Single-page apps: the CSS matches new nodes;
  a page that removes the style gets it back. Hiding a fixed item while the page's scroll was
  locked also lifts the lock for the site. An item whose own inline style says `display: …
  !important` (which beats any sheet) gets the rule on itself, and its own value back when shown.
- **Storage:** table `siteHiddenItems` (migration `v16.siteHiddenItems`), a launch copy in the
  isolated defaults so a restored tab never shows a hidden item for a frame, Clear History and Data
  clears it (`SiteSetting.hiddenItems`). Private tabs keep theirs in memory over the regular lists
  and drop them with the private session.

## Find an open tab (2026-12-03, tabfind lane)

Lead's audit: no way to find an open tab. Tabs live a week and spread over profiles and windows;
Safari, Chrome and Firefox offer open tabs while typing, and Safari and Chrome search the tab
overview. Research and sources: the lane's plan (Safari's "Switch to Tab" group since iOS 13 and its
pull-down tab search; Chrome iOS's switch-to-tab button and tab-grid search mode; Firefox's
"Switch to tab" suggestions; Arc Search searches only its archive).

- **Address bar: "Switch to Tab" rows.** While typing, up to two open tabs that match
  (`FixedChoices.maxTabSuggestions`) lead the rows, nearest the field: exact address, then
  addresses that start with the text, then words, each by most recently used. They take page rows'
  places, so the page rows and tabs stay four together and a page row with a tab's address goes
  (a page in one place only). A tap shows the tab as a strip tap would (`sideTabsSelect`), with no
  new motion; nothing new opens. Not before typing: the focused rows are unchanged.
- **Same matching as history** (`OpenTabSearch`, BrowserCore): `HistoryQuery`'s rules in memory
  (scheme and `www.` dropped, one letter matches an address's first word, longer text every word
  as a prefix phrase in the title or the address, FTS5 `unicode61` words: case folded, accents dropped from Latin letters and from separate combining marks, as SQLite does; Greek or Cyrillic letters keep theirs).
  `OpenTabParityTests` runs the history query's own pattern on an FTS5 table over the same pages
  and checks the two agree. A tab's words are folded once and again only when its title or address
  changes (`OpenTabSearch.Index`), so a keystroke reads the store and compares words:
  under 2 ms for 500 tabs on a Mac in Debug once folded; the folding (about 10 ms for 500 tabs) runs off the main thread as the field takes focus (`warmOpenTabSearch`). Tabs never touch the database (private tabs never could).
- **Which tabs.** A regular field: the window's profile's regular tabs in every window of that
  profile; another window's row says "Switch to Window" and a tap brings that window forward with
  the tab shown (`AppTabs.requestShow` → that window's `showRequestedTab`, which closes its field,
  switcher or sheet first; a disconnected scene gets the store's selection and opens on it). A
  private field: this window's private tabs only (another window's would switch that window to
  private with no pick). Never another profile's tab: profiles keep their pages apart and the
  window's profile changes only by a pick in the switcher ("The window's profile changes only by
  an explicit pick"). Never an empty tab, never a tab on screen in this window. Every pick checks
  again and bumps when the tab closed or moved meanwhile.
- **An address typed exactly as an open tab's:** its Switch to Tab row is first; Return still
  loads what was typed in the tab on screen. Safari, Chrome and Firefox never take Return over: a
  second copy is then the user's choice, one row away from not making it.
- **Switcher: Search Tabs, a sheet from More (and ⌘F).** Not a permanent bar (Safari hides its
  field, Chrome puts it behind a button) and not a pull-down: the cascade scrolls sideways and its
  cards lift on a vertical drag, so a pull would fight two gestures, and nothing is added to the
  switcher's open motion or its perf budget. The sheet is Plain's form sheet (History's and Archived
  Tabs' paper, header and search row), the field focused with the keyboard up, results live: the
  list's open tabs that match ("Open Tabs", "Private Tabs"), then its profile's archive
  (`ProfileArchive`, the archive's FTS search, after `historySearchDelay`). A tap closes the sheet
  and the card zooms into its page as a tap on it would (the explicit pick of that list's
  profile); an archived tab comes back into the list first (Archived Tabs' restore). The rule:
  `GalleryRules.searchTabs`, a second card or (regular) an archived tab. Private searches private
  tabs only and never the archive.
- **Rejected:** filtering the cards in place (Safari): archived tabs have no cards, and a filtered
  cascade loses its order and stacking motion mid-search. A magnifier in the switcher's bar: a
  fifth control on the phone's capsule, crowding the Private | Tabs switch whose counts already
  drop on narrow screens (an owner pick). Tabs of other profiles in the address bar (would show
  Work's pages in Personal and move the window without a pick).
- **A keystroke never folds** (lead, 2026-12-03): it compares words already folded
  (`matches(foldsMissing: false)`). Words fold off the main thread as the field or the sheet
  opens and whenever a tab opens, closes or changes its title or address in any window
  (`AppTabs.pageChanged`, coalesced per window); the rows follow as soon as the matches differ.
- **⌘F is named for where it acts:** "Search Tabs" in the ⌘ overlay and the menu bar while the
  switcher is up, "Find on Page" elsewhere (`KeyShortcut.title(overSwitcher:)`).
- **Motion, all reused:** switch rows are ordinary suggestion rows (their fade and moves); a
  switch is a strip tap's tab change; Search Tabs is a system form sheet. A pick there slides
  the sheet away at once and starts the card's zoom (`Motion.galleryZoom`) as the sheet clears,
  0.28 s after the tap (`Motion.sheetToZoomHandoff`): starting both together put the page's bar
  under the leaving sheet (design review), waiting for the sheet's completion left ~0.2 s with
  nothing moving (frame strips). A pending pick lapses if the switcher closed or another sheet
  came up meanwhile. No new haptic: a pick's result is on screen.
- **Private:** over the private list Search Tabs is Night, drawn dark, with the private mark in
  its field (`sheetIsNight`), as the private search sheet; every other sheet is unchanged.
- **Perf (simulator A/B vs origin/dev, iPhone 17, Debug, 6 interleaved rounds of 5 on a loaded
  m6desk):** keystroke to local rows with twelve open tabs, three matching: median 7.2 ms before,
  6.8 ms after (p90 9.9 / 12.5, one noisy round); Tabs button to the switcher at rest: median
  316.5 / 316.6 ms. Nothing is added to launch or the switcher's open.
- **Signposts:** `tabSearch.match` (inside `search.suggestions`), `tabSearch.switch`,
  `tabSearch.open`, `tabSearch.load`, `tabSearch.pick`.
- **Tests:** `OpenTabSearchTests`, `OpenTabParityTests`, `TabSearchModelTests`,
  `ControlRulesTests.gallerySearchTabsNeedsSomethingToFind`; UI `TabSearchTests` (switch from the
  address bar without a new tab, private and regular apart, Search Tabs opens an open tab, finds and
  restores an archived one, private side).

## Privacy Report (2026-12-03, privreport lane)

Plain blocks trackers on every page; the Privacy Report shows it, per page and for the last 30
days, as Safari does. Research and sources: the lane's plan (WebKit SPI, DuckDuckGo's
`TrackerProtectionEventMapper`, a WebKit probe).

- **Counting, honest by construction.** WebKit reports nothing a content rule list blocked (the
  notify action and `_WKContentRuleListAction` are private), so Plain doesn't use it. A load a rule
  blocks fires a trusted `error` on its element (measured on WebKit, macOS 27 and the iOS 27.2
  simulator); one main-frame, document-start listener in Plain's content world reports those
  (`UserScripts.blockedLoads`), with the address chosen (`currentSrc`) and the load's kind. The app
  then counts one only when its own lists blocked it for certain (`TrackerIndex`): a rule anchored
  at the host (`||host…`) whose only conditions are third-party (counted only when the two hosts
  can't share a registrable domain: their last two labels differ) and resource types (counted
  only when the page told the kind); no exception that could apply (its regex matches and its
  `if-domain`/`unless-domain` allow the page; other conditions taken as met); no port, user info,
  or `http:` load on an `https:` page; nothing the page's own Content Security Policy refused
  (`securitypolicyviolation` for its origin). And only while exactly this version's blocking lists
  are attached to that web view, unchanged since the page committed
  (`ContentBlocker.countingToken(for:)`), so the error was the block. It undercounts (`fetch`,
  beacons, images never added to the page, iframes, domain-limited and generic rules aren't
  seen). A page back from the back-forward cache loads nothing again: the tab keeps each recent
  entry's count with the counting token it was made under (`FixedChoices.trackerPagesKept`), and
  a trusted `pageshow` (persisted) brings it back only under the same token and only for the
  document it was made on (a commit takes the entry's count out; a fresh load counts anew);
  nothing is recorded again, and loads that fail after the return count as the page's (code
  review, rounds 3 and 4). One
  known way to count a load that didn't happen: a page's own script that rewrites a started
  `<script>`'s `src` to a tracker address our rules block outright before the first load fails.
  Only that page can do it, to its own count; catching it would need a MutationObserver on
  every page, so it is accepted (code review, round 2).
- **The index comes from the compiled lists**, not a third list: `tools/blocklists`'
  `plain-tracker-index` reads the blocking lists back (no download) and writes `trackers.txt`
  (100k hosts, 2.2 MB, sorted for a binary search) and `tracker-exceptions.json`, with each source
  list's hash; `TrackerIndexTests` fails when they drift from `manifest.json`. DuckDuckGo's
  approach is the same shape (page observations judged natively against the blocking data), but
  its data is CC BY-NC-SA and its code isn't needed: reimplemented.
- **Cost.** One capture listener per main document: no work while loads succeed, no wrapped
  `fetch`/XHR a page could notice. Reports go together 0.5 s after the first
  (`FixedChoices.blockedLoadBatchDelay`), each address once, at most 100 per page. The index loads
  on the first report, off the main thread (`TrackerJudge`, an actor); never at launch.
- **A tracker is a rule domain** ("doubleclick.net": the shortest matching rule host), not a
  load and not a company: requests would inflate, and company data (DuckDuckGo's entity map) is
  CC BY-NC-SA. EasyList's ad servers blocked outright count as trackers, as Safari counts
  doubleclick.
- **Where.** Per page: "Privacy Report — 3 trackers blocked" in Site Settings under Content
  Blocking, only when a tracker was blocked there (state rules §4), opening a sheet: the trackers
  by domain, and in a regular tab "Last 30 Days". 30 days: Settings > Privacy Report, above Clear
  History and Data. Feature-sheet presentation and pushes only: no new motion, no new haptics.
  No tip: it is where blocking is.
- **Stored:** one row per day, site and tracker (`trackerBlock`, migration `v16.trackerBlock`) in
  the tab's profile's history database, written through `HistoryRecorder`, so Clear History (any
  range: rows touched since its start), deleting a page (its site), and Clear History and Data
  remove it in order with history, and a judgement landing after a clear never writes a time it
  covered. 30 days (`FixedChoices.privacyReportDays`), pruned by daily maintenance and left out of
  reads. Never for a private tab: its page count is memory only, and its sheet has no Last 30 Days.
- **Host names wrap anywhere, never hyphenated** (`HostWrapping`): at the large sizes Text
  hyphenated "googletagman-ager.com", which reads as another host. A zero-width space between
  the characters gives every place a break and no word to hyphenate; VoiceOver reads the host.

## Sheet headers keep the title clear of Done and Back (2026-12-03, privreport lane)

- **Cause:** the header gave each side an equal share of what the title left, and the title had
  layout priority. With one side empty (Done alone), a long title at the accessibility sizes
  took the empty share and ran into Done (Privacy Report on the SE at AX3: 8 pt apart).
- **Chosen:** `SheetHeaderLayout` puts the sides in the corners and centers the title on the
  header, giving it only the width that keeps 12 pt (`Spacing.m`) from the wider side on both
  sides. The title then scales down to 80% (`SheetHeader.titleScaleFloor`) and only then
  truncates; it stays one line, at most the accessibility1 size, as before. Every sheet uses it.

## Import from another browser (2026-12-03)

Lead's audit: no import from Safari or Chrome made switching costly. Research and formats:
docs/research/import.md.

- **One place, one screen.** Settings > Import from Another Browser (above Clear History and
  Data: what comes in, then what goes) pushes one screen that holds the whole flow: choose, a
  summary of what the file holds ("212 Favorites", "3,401 History Pages", "9 Reading List Pages"),
  Import, the result. The same screen opens as a sheet from the start screen and the empty
  Favorites sheet. No second sheet, no wizard.
- **The system's import first where Plain may use it.** With the browser entitlement (the
  TestFlight app) the screen's one action is "Choose Browser or File…": BrowserKit's sheet, which
  lists the other browsers and files. Plain Dev has no entitlement, so it offers Export from Safari
  (`SFSafariSettings`, which opens Safari's export in Settings) and Choose File…. Another browser's
  data arriving through the system opens the same screen with its summary; nothing is written
  before Import. Plain registers import only, never export.
- **Files by content, not name.** Safari's file names are localized. A zip is read by hand with
  Apple's Compression (raw deflate), with ZIP64 sizes, a CRC check and size caps (256 MB a file,
  512 MB a pick, 64 files): no new dependency. Encrypted or damaged files say "Plain can't read
  this file." The picker hands Plain copies (`asCopy`), deleted once read.
- **Mapping** (`FixedChoices`, import section): bookmarks become favorites, flattened, the
  toolbar's first (no folders, decision 1 of docs/research/bookmarks.md); Safari's Reading List
  folder goes to the reading list as links; history keeps its dates, and a Safari page stands for
  its visit count in frecency, capped at 30 (`importVisitWeightCap`). A schema change
  (`v16.historyImport`) adds `historyVisit.count`; one shared rebuild keeps a page's count and
  frecency right through a partial clear. Duplicates merge, never doubled; a later export replaces
  an earlier one's row rather than adding to it.
- **Into the window's profile, never private.** The import writes the profile's regular data. From
  a private window it says so before Import ("They go into your regular favorites, history and
  reading list, not private browsing."), and with two or more profiles it names the profile.
- **Off the main thread, short writes.** Reading, unzipping and parsing are `@concurrent`; history
  goes in batches of 500 through the one history writer, so visits and the address bar never wait
  long. A delete or clear while it runs stops it (a generation in `HistoryRecorder`), so cleared
  history never comes back. Progress shows only after 0.5 s (`importProgressDelay`); Cancel stops
  between batches and what was written stays. The window keeps the import, so Back, Done or a swipe
  down never stop it.
- **Favorites in the address bar:** an import can bring thousands, so each keystroke narrows them
  in SQLite first and takes at most 64 pages (`favoriteMatchLimit`), address starts first, counted
  one per page as the bar merges them (variants of one page never crowd another out).
- **Discovery:** no intro step (the intro stays as short as it is; importing is not something to
  do before the first search). The start screen shows a quiet "Import" shortcut while the
  window's regular profile keeps nothing yet; it retires for good once anything is kept (an
  import that added something, or the first visit), so a later clear never brings it back. The empty Favorites sheet has one button under its sentence, "Import from Another
  Browser", where people look for the bookmarks they had. No tip.
- **Motion and haptics:** a step's rows (choosing, the summary, the result) fade out over
  `Motion.stepFadeOut` (0.08 s, the one new value), swap unseen, and the next step's fade in over
  `Motion.suggestionFade` (0.12 s): in sequence, so two steps' words never show at once; the progress bar
  and a failure line arrive with `Motion.reflow`; under Reduce Motion, the crossfade. The start
  screen's Import leaves in the mode crossfade (`Motion.crossfadeMode`) when its sheet closes,
  rather than the row jumping to its new centre. `success` when an import ends, `failed` when a
  file can't be read or the import fails.
- **Owner picks:** all bookmarks become favorites (alternative: only the toolbar's, the rest
  dropped); the start screen's Import shortcut for new profiles (alternative: Settings and the empty
  Favorites sheet only).


## iCloud sync (2026-12-03, sync lane)

Owner, 2026-12-03: sync open tabs, favorites, the reading list and history across the user's
devices through iCloud; private tabs never; the system's iCloud switch is the only off switch.
Research, the record design and the plan review's resolutions: the lane's plan (kept in this
entry's bullets).

- **CKSyncEngine over the GRDB databases**, not Core Data or NSPersistentCloudKitContainer: the
  stores stay as they are. The engine moves records and schedules itself (pushes, retries,
  batching); a `CloudSync` module (engine layer) holds the rules in one actor
  (`SyncCoordinator`), tested on macOS against a fake transport (`CloudSyncTests`). Started by the
  app `FixedChoices.cloudSyncLaunchDelay` (8 s) after the database opens, at background priority.
  A push-only background launch is not used: the next launch fetches, and each return to the
  foreground asks for a fetch (iCloud's pushes were late in iOS 26.4 and 27.0), never in Low Power
  Mode.
- **Change tracking by SQLite triggers** (`v16.sync`): every writer, the import lane's included,
  marks what it changed in `syncOutbox`, only while the database syncs and never for a change
  sync applies (`plain_sync_tracking()`). Records are built at send time from what the database
  holds then. A send clears only entries that did not change since (revision-conditional), and a
  fingerprint of the last value sent or applied stops echoes.
- **Zones:** `plain` (the profile list, each device's open tabs) and one per profile (favorites
  and their order, reading list, history pages, history deletes). Deleting a profile deletes its
  zone and its record: deleted everywhere with its data, as Delete Profile says. A profile zone
  that disappears means the profile was deleted elsewhere; Plain never makes it again.
- **Encrypted fields:** every URL, title, name, excerpt, visit list and tab list is in
  `encryptedValues`: encrypted on the device with keys in the user's iCloud Keychain, end to end
  only with Advanced Data Protection (Apple's documentation; the privacy page says so). Record
  names are random, not hashes of URLs (guessable).
- **Merge rules:** the same URL saved on two devices becomes one record (the smaller record name
  wins everywhere; the other is deleted only after the merged winner is saved). Favorites' titles,
  reading list items (read state included) and profile names: the newer change wins; existing data
  of an updater is stamped at the epoch, so any real edit elsewhere wins over it. Favorites' order
  is one record (the newer order wins; favorites it doesn't name keep their place after). History
  merges by union of visits.
- **History syncs a month** (`historySyncWindow`, 30 days, the newest 50 visits of a page): the
  reason people sync history is "the page I saw on my phone last week", and a year of history
  would make a first sync twelve times larger. Each device keeps its own year. Deleting an entry or
  a site and Clear History (any range) write a history delete every device applies, kept a year
  (`historyMaxAge`) so a device offline for months still applies it; a visit it covers that
  arrives late never comes back. The confirmations say so while sync runs (Safari does).
- **Reading list offline copies stay on the device that saved them** (they are large): another
  device saves the link and opens it live.
- **Open tabs ("On Other Devices")**: each device sends its regular open tabs (archived tabs and
  private tabs never; private tabs are never in the database) at most every minute while they
  change and when it goes to the background (`deviceTabsPublishInterval`), up to 100. Others show
  them read-only in the tabs menu and the switcher's More, one submenu per device, only the
  window's profile's tabs, never in private mode; a tap opens the page here in a new tab. Devices
  silent for 14 days are not shown (`otherDeviceLifetime`). Device names: `UIDevice.name`, which
  is "iPhone" or "iPad" until Apple grants the user-assigned-device-name entitlement.
  **Owner pick:** menus (as Other Windows) were chosen over a section under the switcher's cards:
  no new layout in the cascade, no hot-path cost. Alternative: a quiet "On Other Devices" list
  below the cards.
- **Accounts:** sign-out or iCloud off for Plain keeps every local item; what sync kept (record
  names, other devices' tabs) goes. Signing in again merges as a first sync. **A different Apple
  Account** than the one this device synced with before gets only changes from then on: this
  device's existing data is never copied into someone else's account (a fingerprint of the
  account is kept): what was here then (favorites, reading list, profiles) is never sent to it,
  and of history and open tabs only what is newer than the switch. The user deleting Plain's iCloud data in Settings (`purged`) keeps it deleted
  there; changes from then on sync. Encrypted data reset: everything is saved again from the
  device (the local copy is the only one). A missing profile zone deletes nothing: only the
  profile record's deletion deletes a profile; a zone still missing after the next fetch for a
  profile that is still here is made again. Only a confirmed sign-out stops sync; a status iCloud
  could not tell changes nothing. A fetched change that fails to write stops the engine's state
  from being saved for the launch, so it is fetched again. **Owner pick:** Safari asks Keep or Delete on sign-out;
  Plain keeps, with no question.
- **Re-enabling iCloud for Plain merges** this device's data with iCloud's: deletes made while it
  was off don't reach the other devices.
- **Status:** no sync UI. iCloud full is the one state that needs the user: a toast once per
  launch. Everything else (offline, signed out, rate limits) waits quietly.
- **Test isolation:** an isolated run never makes the engine or touches iCloud
  (`CloudKitSync.containerIdentifier`, `check-isolation.zsh`); `-PlainSyncTracking` turns on the
  triggers alone for perf runs; `-PlainFakeOtherDevices` (Debug) seeds two devices for UI tests.
- **Entitlements:** iCloud (CloudKit) with `iCloud.dev.abrahamgonzalez.plainbrowser` and push
  (`aps-environment`), in both entitlements files; `PlainCloudContainer` in Info.plist. Plain Dev
  uses the container's Development environment, TestFlight its Production one. The account steps
  (container, capabilities, schema deploy) are the lead's.
- **Signposts:** `sync.fetch`, `sync.send`, `sync.apply`, `sync.initialUpload`, `sync.account`,
  `sync.openRemoteTab`.

## Messages phase 0 proofs: Debug-only harnesses, one zoom (2026-12-04, msg-proofs lane)

- **What:** the §14 proofs that need no account (embeds, card build, card-to-tab zoom, embeds and
  memory) as Debug-only screens behind `-PlainProofs` in isolated runs
  (`docs/research/messages-proofs.md`, `scripts/proofs-duo.sh`). Release compiles none of it.
- **One zoom, not two:** `TabGalleryTransition` reads its screen through `CardZoomSource`, whose
  requirements are the gallery's own methods (no defaults, so nothing of the switcher can be
  skipped). The gallery conforms unchanged; a conversation conforms too. Behavior-neutral for
  the switcher (gallery A/B in the proofs doc). The card-gone case reuses the zoom's Reduce Motion
  crossfade.
- **`Messages` target:** the engine target the plan names (§8) exists now, holding only the Debug
  card builder (fetching and ImageIO). Pure parsers, recognizer and host page template sit in
  `BrowserCore/Proofs`. No dependency added.
- **Embeds:** the pool owns the embed web views (`WebViewPool+Embeds`), at most two, each with its
  own non-persistent store; the host page's one script runs in its own content world and only
  listens.

## Messages proofs run unattended on the Duo (2026-12-04, msg-proofs lane)

- **Why:** the owner does no device check lists, so the Duo proofs needed a person to tap play
  and judge each embed. Now `scripts/proofs-duo.sh run-all` runs every proof's XCUITest driver
  (`PlainProofUITests`, its own `Proofs` test plan; the Smoke plan skips the class) and writes
  `build/proofs-duo/<time>/summary.md` with §14's conditions as pass or fail, then puts the
  Release Plain Dev back (a trap, so also on failure).
- **Real taps, no scripts in the embed:** XCUITest's taps are touch events for WebKit, so the play
  tap is a person's. The verdict is the screen's own: WebKit's `requestMediaPlaybackState` for
  played, Instagram's `MEASURE` for shown, player errors (YouTube 153), a frame navigation to a
  login page for wall, no `MEASURE` 3 s after the frame's load (Instagram) or no load in 15 s for
  fallback. A video that loaded but did not play cannot be told from a wall drawn inside the
  frame without looking: it is `unclassified` and the link's screenshot in the run decides.
- **Results survive resets:** with `-PlainProofsRun <id>` results go to `tmp/PlainProofResults/<id>`
  beside the test store, so each driver can start from `-PlainResetStore` without losing the
  earlier ones. Earlier runs' folders go at the next run.
- **The phone stays awake:** Plain disables its own idle timer while the proofs run (Debug,
  isolated). No device setting is read or changed; the network type comes from `NWPathMonitor`.
- **Not unattended:** LTE (the network is never switched) and a second region; the summary marks
  them not run. A tap mid-zoom is skipped when XCUITest waits for the zoom to land first.
- **The card's picture holds until the page has loaded** (it started loading and stopped, at most
  `FixedChoices.launchPictureMaxHold`, the launch picture's rule) instead of the switcher's
  1.5 s hold, which faded into a blank page while a post was still loading.

## PlainSQLite, Plain's own SQLite layer (2026-12-04, own-sqlite lane C)

- **What:** a new module, `PlainSQLite`, below Storage (`docs/research/own-sqlite-design.md`). It is
  Plain's own code, not a dependency. Foundation, Synchronization and the system SQLite only; no
  UIKit or WebKit; everything is `package` access, so nothing reaches Storage's public API.
- **Why a module:** step 2 (the hand-written backend) must build and test while Storage is half
  ported, and the backend boundary should be a compiler-checked surface (design, Deviations 4).
- **Shape:** `Frontend/` (values, rows, cursors, fetching, records, migrator) never imports GRDB.
  `Backend/` is the frozen contract (`Database`, `Statement`, `DatabaseWriter`, `DatabasePool`,
  `InMemoryDatabase`, `DatabaseFunction`); in step 1 it runs over GRDB 7.12, in step 2 over the
  SQLite C API. `PlainSQLiteTests` is backend-agnostic, so both backends must pass it.
- **GRDB code copied under MIT:** the date writer and parser (`DateCoding.swift`), the binding
  algorithm (`StatementArguments.swift`), the conversion rules and the migrator's statement
  sequence. MIT is compatible with AGPL-3.0-only; each file carries GRDB's notice.
- **Oracle:** S0's GRDB 7.12 value goldens (`PlainSQLiteTests/Values/`) are checked cell by cell.
  The one recorded difference: date text containing a NUL throws instead of tripping GRDB's debug
  assert.

## PlainSQLite replaces GRDB (2026-12-04, own-sqlite step 3)

Supersedes "GRDB for storage" (2026-11-26).

- **Chosen:** Storage reaches SQLite only through `PlainSQLite`, Plain's own layer over the system
  SQLite C API (`docs/research/own-sqlite-design.md`). GRDB is gone from `Package.swift`; PlainKit
  has no remote package, so there is no `Package.resolved` and Xcode Cloud copies no pins.
  SQLite, FTS5, the `grdb_migrations` table and every file format stay as they were, so databases
  that earlier builds wrote open as is.
- **Why:** no third-party code in the database layer, and full control of it: Plain decides the
  connection setup, statement caches, cancellation, reader pool, observation and memory release,
  and can change them for its own budgets without waiting on, or working around, a library.
- **Evidence it behaves as GRDB did:**
  - Step 0 recorded GRDB 7.12 itself: SQL transcripts per scenario, the schema and every
    migration checkpoint, query plans, value and date-parser goldens, and database files GRDB
    wrote. They stay checked in and gate every `swift test`.
  - Typed-binding goldens: every application statement's bindings, bit for bit, recorded on the
    GRDB-backed step 1 and compared exactly on the native backend.
  - Differential fuzzing (lane Z): about 200,000 generated sequences ran on both backends and
    compared every result, error, callback, observation and final byte. Each finding is fixed
    and kept as a plain reproducer (`FuzzFindingsTests`); the stress suite stays.
  - Sanitizers: ASan clean; the TSan reports are Swift's runtime (reproduced without PlainSQLite).
  - Perf parity or better in a release bench against raw GRDB (design K11, K16): every metric at
    0.39 to 0.96 of GRDB's time, footprint even.
- **Accepted differences:** K13 (fuzz findings fixed to GRDB's rules, except that a cancelled
  write always reports its own rollback), K14 (callbacks that write: each hears of its own
  transaction), K15 (the schema cache also clears on rollback).
- **What went:** the GRDB backend, `BackendKind` and `PLAIN_SQLITE_BACKEND`, the encoding oracle
  and value probes, the rollback-open test, the GRDB grep gate (its statement-counter check stays
  as `StatementCounterGateTests`), the differential fuzzer and the `PlainSQLiteBench` comparison.
  The differential tests that compared the two backends now compare the native backend with the
  SQL, results and errors recorded on GRDB.
- **Kept from GRDB under MIT:** the copied code listed under "PlainSQLite, Plain's own SQLite
  layer" (date coding, binding algorithm, conversions, the migrator's statement sequence), each
  file with GRDB's notice.

## Intro soundtrack (2026-12-04, msg-intro-sound lane)

Owner: the onboarding intro, the update intros and Passport's sign-up get "a premium background
soundtrack": real instruments, soft jazz such as bossa nova, matched to the screens' animations,
holding musically while a slide stays up. Research and plan: `docs/research/intro-sound.md`.

- **Layers, not sections.** One 8-bar bossa loop in D at 96 BPM (20 s exactly), as five stems
  (nylon guitar, upright bass, brushes and shaker, Rhodes, vibraphone) that play in sample sync for
  the whole intro. A slide is a mix of them. A slide change moves the mix on the tap and lands a
  short vibraphone figure on the next eighth note (at most about 0.34 s later). The UI never waits
  for the music and no animation reads its clock. Rejected: a mixed loop per slide with
  bar-aligned changes (a change would wait up to 2.5 s, or cut mid-bar).
- **Update intros of any length with no new render:** five scenes as a ladder; the slide count
  picks the rungs at run time (`SoundtrackCue.update(slide:of:)`). Onboarding keeps its own
  scenes.
- **`AVAudioEngine`, streaming.** One `AVAudioPlayerNode` per stem and four one-shot voices,
  started on one sample; loops are file segments queued back to back (a few MB of memory instead
  of 38 MB decoded). Each stem file holds 0.5 s of the loop's end before the loop and of its
  start after it, so AAC decodes the seam with its real neighbors. Rejected: `AVAudioPlayer` (no
  shared clock for stems and beat-exact one-shots).
- **`.ambient`, and no mute control.** The Silent switch silences it, the volume buttons set its
  level, it mixes with and never interrupts the user's audio, and it stays silent when their
  audio is already playing, under VoiceOver, during a call, when Plain is not in front, after
  headphones are pulled and while a page plays sound. Plain never deactivates the session or puts
  a category back, so it can never undo a session WebKit took. A setting would be one more
  control on every slide for a quiet sound that ends with its screen. (The owner overrode "no mute
  control" on 2026-12-05: see "Intro music: a glyph to mute it or hear it on Silent".)
- **Off the main thread, nothing at launch.** A new leaf module `Soundtrack` (AVFAudio only, no
  dependency): pure rules (`SoundtrackRules`), the graph, and a player actor on its own serial
  queue. The files open after the first frame; the engine is released when the music ends. A
  launch with no intro runs none of it.
- **A clock others can follow.** The transport publishes its timeline and every transition
  (`Soundtrack.events()`), and runs with no audio under VoiceOver and after a failure, for the
  haptic companion (`docs/research/intro-haptics.md`). `score.json` beside the clips carries every
  note of the score.
- **Sources.** Rendered offline by `scripts/make-soundtrack.sh` with FluidSynth 2.6.3 (LGPL, a
  render tool only: not linked, not shipped) from MuseScore_General.sf3 (MIT: FluidR3 by Frank
  Wen, FluidR3Mono by Michael Cowgill, adapted by S. Christian Collins, with samples from Ethan
  Winer and Michael Schorsch). The soundfont is never committed; only the rendered clips ship.
  Its acknowledgements must ship with derivatives: they are
  `Soundtrack/Resources/Soundtrack/NOTICE.txt`, shown in Settings > About as "Intro Music". Polish
  is Apple's own EQ and reverb. `scripts/check-soundtrack.sh` holds the shipped files to their
  budget: 2 MB, scenes at -22 to -18 LUFS, true peak under -1 dBTP in the worst case that can
  sound, no click at any loop seam.
- **Tests make no sound.** Isolated runs have no soundtrack; `-PlainSoundtrack silent` runs the
  whole engine with its output at zero and logs what it did for the UI tests.

## Intro haptics: the music, felt (2026-12-04, msg-intro-haptics lane)

Owner: use haptics "to play the highest-quality equivalent of the music, or something that
complements the music so it can also be played along", with "a small switch on the screen where it
is used; a glyph is good enough". Research and plan: `docs/research/intro-haptics.md`.

- **Not audible music from the Taptic Engine.** The MacBook trick needs a private framework and
  per-sample control; Core Haptics gives events with an intensity and a sharpness. Not built.
- **The companion is generated at run time from `score.json`**, so the feel can never drift from
  the music: bass notes as short round plucks, the brushes' cross-stick as light taps, a slide
  change's figure as four rising taps, one pluck on the ending's chord. No haptic asset ships.
- **Limits, checked by the generator's tests:** about 2.2 touches a second, the motor on under
  18 % of any 20 s (limit 20 %), no touch within 60 ms of another or while a pluck still sounds,
  every intensity at or under 0.42 (0.45 for an accent). Pickup bass notes get a 0.08 s pluck
  (held ones 0.12 s): with the plan's single 0.12 s the real bass line (32 notes a loop, not the
  24 estimated) measured 21 %.
- **A held slide:** full for 20 s, one pluck a bar for 20 s, then nothing until the next slide.
- **Plays whenever the music's clock runs, Silent or not:** iOS cannot tell an app the Silent
  switch's state (Apple QA1417). Under VoiceOver it plays (the clock runs with no sound). Off
  while the user's audio or a page's sound plays, in Low Power Mode, on a hot phone, with no
  Taptic Engine. Quiet for 180 ms after any UI haptic, while the keyboard is up, under a sheet,
  and while Plain is not active.
- **One engine per run, off the main thread:** `CHHapticEngine(audioSession: nil)`, haptics only,
  started when the music's clock starts and released when the run ends (after the ending's
  pluck, about a second after Let's Go). One pattern at a time; every decision replaces it from
  25 ms ahead and nothing handed over is ever moved. Nothing before the first frame.
- **The one exception to "haptics follow iOS":** a glyph on the screens with music
  (`HapticMusicToggle`), immediately before Skip, on by default, one remembered choice
  (`PlainIntroHapticsOff`). Not in Settings: it acts on those screens only.
- **The symbol is `apple.haptics.and.music.note` (and `.slash`).** The SF Symbols catalog does
  restrict it: "may not be modified and may only be used to refer to music based haptic feedback
  for software that is compatible with the Core Haptics API". That is this use exactly, so it is
  kept, unmodified (tinted only). The plan's fallback (`iphone.radiowaves.left.and.right`,
  `iphone.slash`) is restricted too ("only ... to refer to Apple's iPhone") and would mean the
  feature less exactly. Listed for the owner as a pick.
- **One call site for both:** `IntroMusic.begin` returns an `IntroMusicRun` that starts, moves
  and ends the soundtrack and the companion together and installs the UI-haptic observer, so the
  update intros and Passport cannot start one without the other.
- No dependency added: Core Haptics is a system framework.

## Site Comments: the design, as a Debug-only prototype (2026-12-04, comments-design lane)

- **What:** Site Comments' interface is designed in Plain's own components on fake data, before
  the feature is built: `FeatureUI/SiteComments/` (the sheet, composer, report sheet, Messages
  card, a model with a client protocol and a scripted client) and `ShellUI/Design/` (the
  `-PlainDesign` launch flag, a list of states, the page sheet's row). All of it is under
  `#if DEBUG`: nothing is compiled into Release (checked with a Release build). Phase 1b builds
  on it. Captures and the index: `docs/research/site-comments-design.md`.
- **A flat thread on paper, not cards.** Comments are text in one column (16 pt margins, at most
  680 pt wide, as the summary's), hairlines between top-level comments, replies indented 16 pt.
  Why: a thread is for reading; a card, avatar or badge per comment would be chrome on every row.
- **One action line per comment, quiet.** The sub-thread's button ("2 Replies") leads it; Reply,
  the heart and the menu end it, in ink secondary. The accent marks state and the way in: a
  liked heart, the sub-thread's button, links, Post. Why: Reply in the accent on every row read
  as noise, and a second line for "2 Replies" cost 44 pt per comment.
- **"Public. Not affiliated with this site." scrolls with the thread** as its first line. Why:
  pinned, it cost every screen a line for good; at the top it is read at every opening.
- **No new motion values.** Rows arrive on `suggestionFade`, the list makes and closes room on
  `reflow`, small changes on `quick`, the heart's pop returns on `cardReturn`, a state replaces
  another as the import screen's steps do (`stepFadeOut`, then `suggestionFade`).
- **The sheet:** medium and large detents with a grabber in a compact window (large at once
  under 700 pt), the one centered form sheet in a regular one (with a medium detent a form sheet
  hangs from the bottom edge).
- **Left for phase 1b** (the prototype stands in): `CommentHost` and `ControlRules.siteComments`,
  the shared link parser and Plain's link menu on a link (the text becomes a `UITextView`),
  links opening through the shared entry point, the Passport screen, signposts and the
  `commentsSheetMs` budget, VoiceOver focus returning to the invoking control, the haptics
  inventory rows.

## Messages proofs after the Duo's first runs (2026-12-05, msg-device-fixes lane)

- **A card is ready when its text is.** The card shows with its platform, author and caption
  after one fetch; the picture is a second fetch from the platform's CDN and fades into the
  place the card kept for it (`Motion.crossfadeDuration`, no new motion value). §14's 1.5 s is
  for the text; the picture's time is reported apart. Why: over LTE 4 of 31 cards missed
  1.5 s, each by its picture (up to 6.6 s), while the pictures were already small (Instagram
  640 px, 30 to 50 KB): the wait is the second connection, not the bytes, so a smaller picture
  would not have helped and a card held back for it reads as slow.
- **The picture's place comes from the card's data**, before the picture: oEmbed's thumbnail
  size, `og:image:width` and `height`, else Instagram's own shapes (square for a post, 9:16 for
  a reel). The picture fills that place; the card never moves. A picture that never comes
  closes its place.
- **A card's picture is decoded at the card's size** (`LinkFetchRules.cardPixels`, 1080 px: a
  card is at most 360 pt wide), under the 2400 px cap.
- **TikTok's embed is not held for a touch by WebKit** (`EmbedHostPage.holdsMediaForTap`);
  Instagram's still is. Why: TikTok's player starts the sound after the tap's own event has
  ended, which WebKit refuses when it holds media for a touch, and the video then runs silent
  (the Duo, 2026-12-05). "Nothing plays before the user's tap" stays a rule: TikTok's player
  starts nothing by itself, Plain never passes `autoplay`, and the proof fails a link whose
  player plays untapped. To be confirmed by the TikTok variants run on the Duo; if `free` does
  not bring the sound, the rule goes back to `.all`.
- **YouTube's rows prove its own page** (owner, 2026-12-05): the own-page proof opens each
  YouTube link's mobile page in a normal tab; YouTube left the embed walk. TikTok's own page
  is walked as a candidate.
- **The diagnostics probe listens inside the embed's frame, Debug only and on request.** It
  runs in its own content world, calls nothing and changes nothing, and is never part of a
  pass. Why: WebKit tells nothing of a cross-origin frame's media, and one device run has to
  settle why TikTok ran silent.
- No dependency added.

## Links that belong to an app (2026-12-04, app-links lane)

Owner's ask: do what Safari does. A link Plain opens that an installed app claims goes straight to
the app, with no question and no page first. Research, sources and measurements:
`docs/research/app-links.md`.

- **Taps in a page stay WebKit's.** `.allow` hands a tapped cross-host link to its app. Plain adds
  nothing to a tap: the navigation decision does one nil check for a redirect window, so ordinary
  taps cost what they did. The private "allow without app link" policy is still not used.
- **Plain checks the links it loads itself.** WebKit never tries an app for a load the app starts.
  For a link from another app, a Messages chat, a Site Comments comment or a post frame's exit,
  Plain calls `UIApplication.open(url, options: [.universalLinksOnly: true])` first (it answers
  false and shows nothing when no app claims the link) and makes a tab only on false
  (`AppLinkCenter`, `BrowserViewController+AppLinks.swift`). A widget, Siri, Shortcuts, Spotlight
  and Handoff are the user's ask for Plain and are never checked (`PlainCommand.open(_:from:)`,
  `LinkOrigin`). Typed and saved links and the link menu's Open in New Tab are never checked
  either: that is the way to open a claimed link in Plain.
- **Redirects of those loads are checked too**, bound to the load's navigation: a main-frame GET
  request whose `WKNavigationAction.mainFrameNavigation` is the `WKNavigation` that `load(_:)`
  returned, for an address not yet asked about, at most `appLinkRedirectChecks` (5), until the
  page commits (`AppLinkRedirectWindow`, `Tab.loadFromOutside`). A commit, a failure, Stop, a finger
  coming down on the page (a tap, a scroll, a pinch), the address field, Back, another load,
  closing the tab or a hop that is not GET ends it; a hop still waiting is then answered
  `.cancel`, and a check that had not reached iOS yet (it waits for an active scene) opens
  nothing. When an app takes a hop, the tab Plain made
  closes with no Reopen offer and the tab before it shows again; a post frame's tab stays.
  Tabs a page opens never get a window, so sign-in popups are untouched. Private tabs get none.
- **Links from other apps keep their order** (`ArrivalQueue`): a tab appears only after the links
  before it were answered. A link with no answer `appLinkArrivalWait` (3 s, a failure
  fallback) after it arrived shows its tab with the address and the load bar, loading nothing; the late answer
  loads it or closes it, unless the user stopped it, typed, went Back or closed it.
- **No ping-pong.** The hosts Plain handed to an app are kept for `appLinkReturnWindow` (60 s), in
  memory only; a link from another app to one of them loads in Plain with no check and no
  redirect window. Nothing is remembered per site, and there is no setting: iOS keeps its own
  per-domain choice.
- **Not checked:** Plain's own domain (exact suffix), the search engine's results and home pages
  (Chrome's rule: the Google app claims google.com search), and anything while the scene is not
  active (the check waits for it).
- **Custom schemes keep one question**, "Open this link in another app?", with no app name: any
  app may register a scheme and `canOpenURL` is deprecated in iOS 27. Mail, Messages, phone and
  FaceTime links open at once on a real tap; Shortcuts always asks; `intent:` only loads its
  http(s) fallback, on a tap; a tapped `plainbrowser:` link does what a widget's does. After a
  Cancel only a tap asks again, until the user navigates (`ExternalPromptGate`). A failed open
  says "Couldn't open this link." once per tab per page.
- **"Tapped" means a real tap.** WebKit reports a script's `click()` as a link activation, so the
  type is not proof. A passive recognizer on each tab's web view (`RealTapRecognizer`: it
  recognizes nothing, prevents nothing, delays nothing) notes a touch that ended where it began, or
  a hardware Return or Space; a link activation within `tapWindow` (1 s) of one is tapped. With
  VoiceOver or Switch Control running, a link activation counts as tapped for asking only (their
  activation has no touch on the web view, so it cannot be told from a script's click): a mail
  or call link then asks instead of opening at once, and nothing a script does there opens an
  app without the question. One tap opens one direct link: the tap is spent, so a script cannot
  ride it.
- **One entry for Messages and Site Comments:** `BrowserViewController.openLink(_:from:)` with a
  `LinkSource`. Chat and comment links: the app first, else a new tab after the one on screen.
  A post card's tap opens Plain's post frame and never comes here (owner, 2026-12-04); its long
  press's Open in App uses `.card` (no app: the toast "No app opened this link."). A link leaving
  a post frame uses `.frameExit` (the app first, else the full site in the frame's tab).
- **Rejected:** a setting or a per-site list (iOS already keeps the choice); naming the app in the
  question (not knowable); an Open in App control on pages (it may do nothing); a timer on a held
  redirect (the load bar shows, and every user action ends it).
- **Values** (`EngineChoices`): `appLinkArrivalWait`, `appLinkRedirectChecks`,
  `appLinkReturnWindow`, `tapWindow`, `directSchemes`, `alwaysAskSchemes`, `heldLoadProgress`,
  `plainHost`. **Signposts:** `appLink.check` (interval), `appLink.return`, `appLink.tabClosed`.

## Package tests build for iOS; the switcher-card test runs idle (2026-12-04, dev-test-fixes lane)

- **Exit tests are macOS only.** `#expect(processExitsWith:)` does not exist on iOS, so the
  iOS package build (`xcodebuild test -scheme PlainKit-Package`) failed on `StorageTests` and
  `PlainSQLiteTests`. The seven exit tests sit in `#if os(macOS)`, the same per-platform guard the
  WebKit and widget tests use; `swift test` on macOS still runs every one.
- **`FakeHistory` conforms in an extension.** Declared on the actor, Xcode's iOS build inferred
  `nonisolated` onto it from the `nonisolated` protocol `HistoryStoring` and refused it
  ("'nonisolated' on an actor's synchronous initializer is invalid"); `swift test` on macOS did not.
- **`testCloseOtherTabsFromASwitcherCard` passes `-PlainUITestNoMenuDrag`.** It long-pressed a
  card with the card's drag lift on; the lift's property animator stays paused under the menu, so
  XCUITest waited 60 s for idle and the test ran past its 2 minutes on every run since it was
  written (found with `-PlainIdleProbe`: `_UIDragSourceLiftEffect`). Not an app regression: it
  fails the same at the commit after it landed and before the PlainSQLite merge. Same rule as the
  other menu-only tests ("UI test idle stalls"); users keep the drag.

## Intro haptics: stronger, defined, and on for the whole slide (2026-12-05, intro-sound-glyph lane)

The owner, on the Duo, in three passes: "stronger to accentuate the music more"; then "more
strong, better felt and defined"; then "push the limits of the haptics for this feature, but keep
it high quality and good haptics that match the music; keep them going the whole time, it feels
like it goes away". Replaces the strengths, the bass's shape and the held-slide rule of
"Intro haptics: the music, felt" (2026-12-04). Details: `docs/research/intro-haptics.md` §2.

- **Strength:** bass 0.75 + 0.25 × velocity, cross-stick 0.60 + 0.20 × velocity, figures 0.90,
  the ending 1.0; the loop's cap 0.95, the peak 1.0. Was 0.30 to 0.45: lighter than the UI's
  `tap`. UI haptics still win through the 180 ms quiet after each one, not by being stronger.
- **Definition:** sharper everywhere (bass 0.25 to 0.55 by pitch, cross-stick 0.80, figures 0.60
  rising 0.10). A bass note is a transient on its onset with a 0.06 s tail (0.04 s for pickups)
  at 0.6 of it, not a 0.12 s swell, so every hit is crisp and lands on the note heard.
- **More of the music, every hit on a note:** the bass note on each bar's beat 1 (the chord
  change) is struck at 1.0 and a little crisper; where the brushes rest (`promise`, `update-1`),
  the guitar's strums the bass does not double are the rhythm's taps. The splash joins the
  quiet scenes (the guitar alone there; the mark's `tap` is its haptic). Still generated from
  `score.json`, so the feel follows the music when it is reworked.
- **A held slide plays on:** no more 20 s full, 20 s thin, then nothing. One pattern covers 40 s
  and a fresh one replaces it after 30 s, carrying what was handed over, so the spacing and duty
  hold across swaps. The glyph is the way to stop it.
- **Limits kept:** 60 ms spacing, the motor on at most 20 % of any 20 s, quiet under the
  keyboard and a sheet, off with other audio, Low Power, a hot phone or no Taptic Engine. The
  owner allowed 35 % and 40 ms; the music does not need them (measured about 10 % duty, about 2
  touches a second, never closer than 0.28 s, on the 16-bar score too). Energy: an estimate of about 0.1 W while a slide
  is up, under 1 % of the battery an hour; to be measured on the Duo.

## Intro music: a glyph to mute it or hear it on Silent (2026-12-05, intro-sound-glyph lane)

The owner, on the Duo, overrode "no mute control": someone on Silent should be able to tap to
hear the music, and someone with sound to tap to mute it. Details: `docs/research/intro-sound.md`,
"The music glyph"; rules: `docs/state-rules.md`, "Screens with music: the music glyph".

- **Three choices, one remembered:** Automatic (the default, the Silent switch decides:
  `.ambient`), Off (never heard; the clock and the haptic music run on), On (heard even on
  Silent: `.playback` with `.mixWithOthers`, still silent under the user's own audio or a page's
  sound). One key, `PlainIntroMusic`, for onboarding, the update intros and Passport.
- **Two looks and the cycle Automatic, Off, On, Off:** iOS gives apps no Silent switch API, so
  Automatic shows as sound (`speaker.wave.2`), Off as `speaker.slash`, On as sound again. Every
  tap changes the glyph: one tap mutes for whoever hears it; on Silent a tap shows Off and the
  next plays it. Rejected: Automatic to On first, which gives the person hearing the music a tap
  that changes nothing they can see or hear; a menu, two taps for everyone.
- **Placement through one view:** `IntroMusicGlyphs` (sound, haptics), immediately before Skip,
  so the update intros and Passport place both alike. Same size, color and hiding rules as the
  haptics glyph; hidden while the run is silent whatever it says.
- **Mid-intro:** Off fades out over the duck's 0.4 s and On back in over 0.6 s on the same
  engine and clock; a run that began Off starts its sound from bar 1. The haptic music follows the
  clock either way. On is heard under VoiceOver (the user's explicit choice); Automatic is not.
- **The tap plays the selection tick**, unlike the haptics glyph: on Silent the first tap changes
  nothing heard.

## Update intros, and Messages in the intro (2026-12-05, msg-update-intro lane)

Owner, 2026-12-04: "never a what's-new screen" (decisions, "tips for updaters") now reads "only
owner-ordered update intros". Messages needs an account the user must create, which no tip can
do, and the owner wants the same screen for the few later features he picks. Every other feature
still reaches updaters through its own place and at most one tip. Built per
`docs/research/update-intro.md` (the mechanism) and `messages-update-intro.md` (the first
instance, `messages-2026-12`). Decisions taken building it:

- **A flavor of the intro, not a second screen.** `IntroViewController(update:)`, `IntroModel`'s
  `Flavor`, and `StepView` reading it in the top row and the last button: the paper, dawn, step
  views, layouts and motion are onboarding's own. `UpdateIntroSlide` mirrors the step types an
  update intro uses, so the rules and the attempt build and test on macOS (`swift test`).
- **On in Plain Dev only** (`FixedChoices.updateIntroMessagesShips`, the `.dev` bundle id), for
  both the update intro and onboarding's Messages step: the owner reviews them there; TestFlight,
  the App Store and a Release Plain build keep both off until the invite gate lifts. Onboarding
  marks `messages-2026-12` seen whatever the flag says.
- **Onboarding's Messages step** (placement §7): after Browse for Me, before the default-browser
  step; Skip stays; Not Now goes on (or ends the intro when it is the last step); a finished
  Passport trip goes on. `-PlainIntroMessages` (Debug, isolated runs) adds it anywhere for tests.
- **Replaying it: Settings > About > Show Update Intro, Plain Dev and Debug builds only.** A
  fresh install is a new user whose onboarding marks the intro seen, so the owner would never see
  it. The row closes the sheet (and any keyboard: it draws above every window) and shows the
  current intro now over the browser. A launch argument alone would not reach the owner's Plain
  Dev, which he opens from the Home Screen. Rejected: clearing "seen" for the next calm startup
  (a relaunch within 4 hours opens the last tab, so it would not come).
  `-PlainShowUpdateIntro` stays the tests' way (Debug, isolated runs).
- **Test arguments override the ships flag.** `-PlainShowUpdateIntro`, `-PlainUpdateIntroDue` and
  `-PlainRespectUpdateIntroSeen` would otherwise do nothing in any build where it is off.
- **The launch-search token is read as the state it stands for:** the field open and empty, the
  search opening, no sheet or gallery up (`BrowserViewController.isInUntouchedLaunchSearch`).
  Typing, a link, closing the field and a navigation each change one of these, so no counter is
  threaded through the browser.
- **Passport is a seam.** The step's buttons call `PassportSignIn` (set by the app on the intro; named apart from msg-passport's `PassportEntry` rows),
  which owns Apple's sheet, the passkey, the handle and the print, and reports `finished`,
  `offer(line:)`, `notNow` or `banned`. Callbacks after the step was left draw nothing (the slide
  generation). Unwired, a button says "Messages can't be reached right now."
- **Messages' eligibility reads through `MessagesUpdateEligibility.probe`**, which the app sets
  from the Messages engine (session evidence, the account key, the `hasSession` mirror). Until
  then it reads none (absent), and the network path is the real `NWPathMonitor`.
- **Left for later, with the reason:** the rings turning into a progress line and "New in Plain"
  moving above the headline at the accessibility sizes (no intro has more than two slides; the
  words cap at the largest standard size, as Skip does); `isCoveredByOverlay` for toasts and the
  Page Appearance suggestion (neither starts over an untouched launch search; tips take the
  launch's one slot); on wide screens the top row stays over the dawn window, as onboarding's
  does, rather than in ink over the words; when a slide does not fit, the picture goes, then the
  step scrolls with its buttons pinned, as onboarding's steps do.

## Passport: sign-up, the card, friends and links (2026-12-05, msg-passport lane)

Phase 1 of the Plain Passport (`docs/research/messages.md` §7, `docs/messages-auth.md`,
`docs/research/messages-share-profile.md`, `docs/research/share-plain.md`). Code:
`FeatureUI/Passport/`. Where the specs were silent:

- **One card from the offer to the print.** The sign-up keeps the Passport card on screen the
  whole way: blank on the offer, the handle written on it as it is typed, then the print (the
  card rises, the handle types itself once more, the member line and number arrive, the stamp
  lands with one `tap`). The plan says "the card slides up"; keeping it up from the first screen
  shows the account as one object being filled in and saves a second layout. A tap on the card
  ends the print at its end state; Done is live from the start.
- **The stamp is a ring in the accent**, askew by 12°, pressed in with the print's spring. No new
  color: Lagoon is the one accent.
- **Handle field words.** "Handle unavailable" (placement §9) for taken and reserved. A local
  rule that fails names itself in one short line ("Letters, numbers, . and _ only.", "Start with
  a letter or number.", "Can't end with a dot.", "Can't have two dots in a row.", "Add a
  letter."), so the fix is plain. Too short says nothing: the button waits. The field lowercases,
  drops spaces and a leading `@`, and stops at 20. The check runs 0.35 s after the last key.
- **Continue with Apple is drawn by Plain**, in Apple's look (the ink of the appearance, the
  Apple logo, the system's capsule): the system button starts its own request, and Plain needs
  the server's nonce first.
- **Passkeys:** built to auth §5.1 (the local-only assertion, the "No passkey was used." dialog,
  the code before the passkey, unknown-credential reports on definitive refusals only, the
  rename to `@handle`). Not built: the Keychain record of an interrupted registration (auth
  §5.1, test P11); a registration that loses its answer leaves a stray passkey until the next
  sign-in with it.
- **Test sign-in** shows only in Debug builds of Plain Dev (the dev server refuses it elsewhere)
  and with the fixtures. `-PlainPassport <scenario>` (Debug) runs the whole Passport on a
  scripted account with no server.
- **Hosts** follow `PlainLinkScheme` (`plainbrowser.dev` is the dev service's web host and
  scheme; everything else is prod), so Passport adds no Info.plist host key.
- **No radio methods.** QR and link only, as the research decided (no Bluetooth, local network
  or Nearby Interaction). The lead confirmed. **Reversed by the owner 2026-12-06:** People
  Nearby adds Bluetooth LE (section "People Nearby", below), since moved to Wi-Fi (Bonjour).
- **Links.** `https://<web host>/@handle#k=…`, `/join#code` and the own-scheme forms are taken
  where links arrive (`PassportLinkCenter`): an open command from another app, the pages' Open
  in Plain button, and a cold launch (the link waits for the browser). The AASA has no
  `applinks` section (auth §3). Not built: stopping a `/@handle` page typed or tapped inside
  Plain before its request; it loads the page, whose button then opens the found card.
- **A pending invite or add link is kept in memory**, not in the Keychain (share-plain §5 asks
  for a Keychain item): only the engine's allowlisted file may touch the Keychain. It survives
  the sign-up in the same launch, which is the cold-launch case; it does not survive a relaunch.
- **A typed handle nobody has** says "No one has that handle." with Invite a Friend under it
  (share-plain §2's picker rule, applied to Add a Friend's field).
- **Invite a Friend's value** comes from the engine's allowance (valid codes, whether it may
  mint): "2 left" is 3 minus the valid codes; an unshared code reads "1 ready". The unshared
  code is kept in memory for the Passport's life.
- **Requests in the Passport:** one row with the count, only while there are any; Accept opens
  the conversation, Delete removes the request. The Messages list's own row is msg-ui's.
- **Messages' privacy rows** (blocked people, who can add me, read receipts) are slots
  (`PassportHost.entries`): the Passport shows the row and presents the other lane's screen.
- **Notifications row** shows only when they are off ("Off in Settings") or quiet ("Delivered
  Quietly") and opens Plain's page in Settings. The one ask is
  `PassportNotifications.askAfterFirstSend()`, for the conversation to call after a send.
- **Camera:** the purpose string names both uses. A denied camera shows "Camera is off for
  Plain" with Settings over the Passport, every time; a restricted one "Camera is restricted".
  Fold or unfold while scanning presents the scanner again in the other form (full screen or
  form sheet), which restarts the camera; share-profile §6.10 asks for no restart.
- **Delete Account** asks for a fresh sign-in only when the server says so, with the sheet of
  the method the account signed in with, then deletes. A cancelled sheet changes nothing.

- **The scanner follows the app's active state from `UIApplication` notifications, not `scenePhase`.** In a cover presented from a hosting controller `scenePhase` never turned `.active`, so the camera never started (found on the simulator with the scan fixture, 2026-12-05). The Passport's notifications row refreshes the same way.
- **The print's button says Continue.** The header's Done closes the Passport; the button goes on to it. Two "Done" with two outcomes was the design review's finding.

## Messages engine: what phase 1 builds, and what it leaves (2026-12-05, msg-core lane)

The engine below the UI: `Packages/PlainKit/Sources/Messages/` (`MessagesService` is the seam,
`Engine/` the store, the wire client and the sync loops). The specs are the contract; these are
the choices where they were silent, or where phase 1 does less than they describe.

- **The seam.** `MessagesService` (`@Observable @MainActor`) publishes plain values
  (`ConversationSummary`, `MessageItem`, `Friend`, `FriendRequest`) and takes actions; a
  `MessagesBackend` protocol sits under it with two implementations, the live `MessagesEngine`
  and the in-memory fixtures (`MessagesService.preview()`, `-PlainMessagesFixtures`). Ids on the
  seam are lowercase UUID strings, as on the wire. Send is synchronous and optimistic (the
  bubble's id is its client id from the tap on); everything else is `async`.
- **The store lives in the `Messages` target, not `Storage`** (storage S4.1 says `Storage`).
  The engine owns the single instance and nothing else reads it, and `Storage` was closed to
  other lanes while it moved off GRDB. The schema is the spec's block byte for byte (`m1.initial`,
  generated from `docs/messages-storage.md`; a test compares them). `m2.engine` and `m3.groups`
  add the engine's own columns: delivered and read marks on a message, the DM's other member,
  who added this account to a group, a sent-profile mark, the pin's verification date.
- **Own edits and reactions are applied when they are sent**, not when their own envelope comes
  back (storage S6.13, S6.18 draw them from the outbox until then). The own copy only gives them
  their `seq`. Simpler to read, and the bubble never changes twice; the cost is that an edit the
  server refuses for good stays on the sender's screen as edited.
- **Pins are stored as the accepted chain of lists and rebuilt from it.** A rebuilt pin knows
  which devices left but not at which queue number, so after a relaunch an envelope from a
  removed device that was queued before its removal is held as unverified instead of accepted.
  Phase 1 has one device per person, so this only meets a reinstall.
- **A phone without the account key replaces the identity** (protocol §6): a reinstall on a
  simulator, or a phone with iCloud Keychain off. Contacts see the identity change and must
  accept it. At the 5-device cap, enrollment replaces the oldest entry without asking: in phase 1
  every entry is a dead install of the same phone.
- **A DM is created when the conversation is opened**, online, not as a queued outbox operation
  (share-profile §5.2 step 5 queues it). Offline, opening a new conversation fails with
  `.offline` and nothing is pinned.
- **Receipts.** `delivered` goes out once per sender per queue batch; `read` on `markRead`, only
  with the switch on and only in accepted conversations. A request tells its sender nothing.
- **Reports** send what the reporter saw: evidence rows up to `seenThroughSeq`, counted as built
  (10 chosen, 40 context, 50 in all; context farthest from a chosen message goes first).
- **The server by build** (owner, 2026-12-05): `FixedChoices.MessagesServer.resolve`. Plain Dev
  and Debug builds use `api.dev.plainbrowser.com`; the TestFlight and App Store app uses
  `api.plainbrowser.com`. Each server has its own store folder and Keychain service. An
  unreachable server leaves Messages signed out or offline; nothing else in Plain depends on it.
- **Not in phase 1's engine:** photos and videos (a `media` message shows "Update Plain to see
  this message."), the profile photo (the name is sent; the photo is kept nowhere), resend
  requests for messages that could not be opened (they show as such), the trust snapshot and
  handoff records for the extensions (the push and share lanes), typing, search on the seam (the
  FTS index is kept up to date), pins, mark unread, and retrying a card picture whose download
  failed for lack of network (built 2026-12-08: once per run, `resumeCardImages`).

## Messages: dev sign-in (2026-12-05, msg-core lane)

The spec has no way to make an account without Apple or a passkey, and the simulator and the
engine's tests need two accounts that talk. `POST /v1/auth/dev` (`server/internal/auth/dev.go`)
takes `{"secret", "name"}` and answers `SignedIn`; the same name is the same account.

- **Dev only, twice over:** the route is registered only when `PLAIN_ENV=dev` and
  `PLAIN_DEV_AUTH_SECRET` (at least 32 characters) is set; config refuses the variable in prod.
  A wrong secret answers 404, like a server without the route.
- **The secret is the gate:** the invite gate and the accounts-created limits are skipped; the
  account cap and tombstones still apply. The account's method row is an `apple_identities` row
  with sub `dev:<name>` and no refresh token, so every later path treats it as an ordinary account.
- **In the app:** `MessagesService.signInForDevelopment(name:)` works only against the dev
  server and only when the build carries the secret: the Info.plist key `PlainDevAuthSecret`,
  filled from the gitignored `Config/Signing.local.xcconfig` in Debug builds only, or the
  `PLAIN_DEV_AUTH_SECRET` environment variable in tests. A Release build, Plain Dev on a phone
  included, never carries it and signs in with Apple.
- `server/scripts/with-local-server.sh` runs a command against a throwaway Postgres and the Go
  server in this mode; the engine's live tests use it (`PLAIN_MESSAGES_TEST_URL`).

## Messages: test friends on the dev server (2026-12-05, msg-testers lane)

So the owner has someone to talk to on the dev server, there are three test friends, `@plain.ana`,
`@plain.robin` and `@plain.kai`. They are real accounts with real keys: every message to and from
them is sealed and signed by protocol v1, the same as between two phones. Dev only.

- **`plain-server testers [--invites n] [name ...]`** (`server/internal/ops/testers.go`) refuses
  to run unless `PLAIN_ENV` is `dev`. It mints `n` owner invite codes (default 1) and makes each
  friend's account: the account that the dev sign-in `friend_<name>` reaches (`auth/dev.go`),
  holding the handle `plain.<name>`. Handles that start with `plain` are reserved (auth §6.4 rule 6),
  so no real person can take one, and only this owner command can assign them. Running it again is
  safe. It prints only the invite codes and the handles.
- **`POST /v1/dev/testers`** `{"secret", "invites"}` runs the same code over HTTP, because the
  dev container is not reachable by `railway ssh` overnight. It exists under the same condition as
  `POST /v1/auth/dev` (dev, secret set), a wrong secret answers 404, and it returns
  `{"invites": [...], "handles": [...]}`.
- **Keys are made by the bot, not the command.** `tools/plain-friends` signs in with
  `POST /v1/auth/dev`. It generates the account key, the device key and five prekey windows on its
  own machine, then publishes them with `POST /v1/account/identity`, the app's own path. No private
  key ever passes through the server or a terminal. If its session ends, it signs in again and
  enrolls as a returning device (protocol §5).
- **The bot is its own Go client of the protocol** (`tools/plain-friends/proto`), written from
  the spec with Go's standard library: device lists and pins, prekeys, HPKE sign-then-seal,
  opening, commits with the §10 validity table, and the bundle hash. A conformance test checks it
  against `protocol-vectors.json` and the wire fixtures. It produces the same canonical bytes,
  verifies every signature, opens every `ct` and refuses the tampered vectors.
- **How a friend behaves:** it accepts every DM and group request, sends a read receipt, shows
  typing, and replies in 3 to 5 s with short text in its own voice. About a third of the time it
  reacts first. Sometimes it quotes your message. From its third reply on it shares post cards:
  Instagram, YouTube, TikTok and X links from the proofs corpus, only the public ones. In each
  conversation it misspells one message and then edits it, and later sends one "wrong chat"
  message and unsends it. After two replies, ana starts the group "Saturday ☀️" with the owner,
  robin and kai. Friends answer each other only once, to a group's first message, so they never
  loop. In a group, ana always answers the owner. Each other friend answers half the time, a few
  seconds apart.
- **Where it runs: m6desk, under a LaunchAgent** (`com.plainbrowser.plain-friends`). m6desk is
  always on, logs in by itself and restarts after a power cut. Its disk keeps each friend's keys
  and queue position across restarts (state in `~/Library/Application Support/plain-friends`,
  mode 0600). A Railway service would lose them on every deploy unless it had a volume. Then each
  restart would show up as "Ana added a device." The dev sign-in secret lives only in m6desk's
  login Keychain (`plain-dev-auth-secret`), and the bot reads it only to sign in.
- **What it skips, on purpose:** attachments (`media`), resend requests, and queue-relative device
  removal. It accepts a device key from any list it ever accepted. A friend accepts an identity
  change or a fork by itself, as a person tapping Accept would, and logs it.

## Messages: safety in the app (2026-12-05, msg-safety lane)

Specs: `docs/messages-moderation.md` §3 to §7, `docs/messages-api.md` §8, §12, §14. Rules:
`docs/state-rules.md`, "Messages safety". Code: `FeatureUI/MessagesSafety/`.

- **No Settings > Messages (lead, 2026-12-05).** Placement §10 says "No Messages switch in
  Settings" and the Passport holds the account. Blocked, Read Receipts and Notifications are
  `MessagesPrivacyRows` for the Passport's list; Delete Account stays in the Passport's flow.
- **No "who can add me" (lead approved).** Anyone with your handle or link can send one request,
  and a group add by someone you have not accepted becomes a request. A request gets at most one
  quiet notification, once per person (owner, 2026-12-07; it used to never push, see "Friend-request
  notifications") and Block is final, so a choice would add a setting without adding safety
  (`FixedChoices.messagesRequestsFromAnyone`).
- **What a report sends is computed and shown, not configured.** The first reported message is
  the one long-pressed (a conversation: its latest message from someone else; a person: their
  latest). Context is the 10 received messages each side of every reported one, nearest kept
  when more than 40 qualify (`ReportSelection`). Only received messages with text are listed:
  own messages could never verify (protocol §12), and the sheet shows exactly what goes, so the
  preview is the confirmation. The sheet opens on the reported message; "Includes 10 Messages Around
  lists the context in place, so nothing goes unseen and the long list never hides what was
  long-pressed. A tap on a context message reports it too. Limits count items as the server
  does: an edited message is one item plus one per edit (10 reported items from 5 people, 40
  context items).
- **Report and Block in one sheet.** A "Block @ana" switch while one person is reported; the
  block runs after the report is stored, so the evidence is never lost to it. Over the daily
  limit the switch becomes a Block button, as the spec's words promise ("You can still block.").
- **The note is normalized on the phone** before signing: line breaks become spaces, the
  characters the owner's tool would escape are dropped, the ends trimmed, cut to 280 scalars and
  1,120 bytes (`ReportNote`), matching the server's check.
- **Limit words** for the other limits name the wait from `retry_after_s`, rounded up ("in 12
  minutes", "in 2 hours"); reports keep the spec's "tomorrow". Sends never show a limit: the
  outbox waits.
- **The ban notice** names the rule and its title from §3, links `plainbrowser.com/support`, and
  offers only Sign Out and Delete Account. `GET /v1/account/status` now answers `since` as the
  spec says (it was missing).
- **The engine seam is a protocol** (`MessagesSafetyEngine`), which `MessagesService` meets, so
  the sheet's model is tested against the preview engine with failures on demand.

## Intro music: always recoverable, one saved choice, fades, timing (2026-12-05, intro-glyph-fix lane)

The owner's Duo, after the music glyph landed: one tap (Automatic to Off) silenced the music and
the haptics and hid both glyphs for the run; a run that began with the music Off was dead; after
a lock nothing came back; the haptics did not feel in time. Details: `docs/research/intro-sound.md`
("Conditions", "The music glyph", "Fades", "Device trace") and `docs/research/intro-haptics.md`
(§2.3a, §2.3b).

- **Root cause of the dead runs:** the session-ownership check (review round 1 of the glyph
  lane) compared the session's options with the options Plain asked for; iOS reports `.ambient`
  as mixing with others, so Plain's own next session call read as "a page took the session" and
  silenced the run for good, glyphs hidden. Now the check compares with what the session
  reported after Plain set it, and Off never touches the session.
- **Plain's own changes are never other audio:** the silence-secondary-audio hint is believed
  only when `isOtherAudioPlaying` says another app plays, and never within 1 s of Plain's own
  audio change (its category, its engine, the haptic engine); then Plain only asks again.
- **Always recoverable:** other audio ending brings the music back (asked every 2 s while
  silent for it, and at the hint's end); "its end is not waited for" is gone, it left no way
  back. Becoming active ends an interruption whose end iOS never reported. A run that begins
  Off is a live clock run (haptics and both glyphs). A glyph never hides for a choice.
- **One saved choice:** every glyph and Settings > Music (new: Sound, Haptic Music) change the
  same saved values. A screen-local rule was asked for and reversed the same day ("too
  complicated").
- **Fades, never cuts,** on equal-power curves: in 1.6 s (warm-up hidden in its quiet start,
  from the first rendered sample), mute 1.2 s, other audio 0.8 s, resign 0.5 s, takeover 0.3 s;
  cuts only for a call (iOS) and headphones pulled. The haptics follow by intensity.
- **Timing:** touches at the sound's output time (render + `outputLatency` + one I/O buffer −
  Taptic delay, 0 until measured), beat 0 re-anchored from the audio engine's clock after the
  first buffer and each loop, a fresh pattern each loop. Debug: `-PlainIntroHapticsOffsetMs`,
  `-PlainSoundtrackTrace`.
- **Top row aligned:** the controls sit `rowInset` (8 pt) inside the window's top and trailing
  edges, with matched 20 pt gaps (`controlPadding` 10 each side) and 44 pt targets on one center
  line with the rings; Skip's word as far from the edge as the first ring.

## Intro music, redone as a played quartet (2026-12-05, intro-live-music lane)

The owner, on the Duo: "the music sounds too MIDI; I want something more like live music; it
needs to be redone." Supersedes "Sources" in the intro soundtrack entry of 2026-12-04. Detail and
numbers: `docs/research/intro-sound.md` §9 and §11.

- **Same piece, new players.** Key, tempo, chords, scenes, loudness targets, the figures, the
  ending and the engine are unchanged. The render script now plays the score as a band would and
  renders it with sfizz from multisampled recordings; one convolved room, gentle glue and a
  little saturation replace the plate reverb.
- **16 bars, 40 s (owner).** The eight chords twice, A A', so a held slide hears the loop half as
  often. The size budget goes from 2 MB to 3.5 MB; 3.09 MB ships. For the app this is data only
  (`score.json`: `loopBeats` 64, `loopFrames` 1 920 000); the haptics read the same file.
- **Timing is measured.** The guitar's place in the bar comes from GuitarSet's bossa nova comping
  (annotations only, owner-approved); the rest from the lead's research
  (`live-music-techniques`): the accent on 3, every chord change pushed an eighth, a fixed lag
  per player, a slow shared drift. Where GuitarSet and the research disagreed (the research had
  the bar's later eighths 12 and 18 ms early; guitarists play them 3 to 9 ms late), the guitar
  and bass follow the measurement and the percussion follows the research at half strength, so
  no two players are more than about 20 ms apart.
- **Libraries and licenses.** Only rendered audio ships; nothing below is in the app or the repo.
  | Library | License |
  |---|---|
  | FreePats Spanish Classical Guitar (nylon guitar) | CC0 1.0 |
  | Karoryfer Shinyguitar (guitar hand noises only) | CC0 1.0 |
  | Karoryfer Sneakybass (upright bass) | CC0 1.0 |
  | Karoryfer Swirly Drums (brushes, close microphones) | CC0 1.0 |
  | Versilian VCSL (small shaker, vibraphone with soft mallets) | CC0 1.0 |
  | jRhodes3d, Jeff Learman (Rhodes) | Samples CC BY; music made with them CC0 |
  | Voxengo IM Reverbs, "Small Drum Room" (the room) | Free for any use, commercial included; not redistributed |
  | GuitarSet, Xi et al. (timing measurements) | CC BY 4.0 |
  | sfizz (the sampler, a render tool) | BSD 2-Clause; not linked or shipped |
- **The guitar is a substitution.** The owner named quartertone's ClassicalGuitar-multisampled
  (Freesound pack 11573, CC BY 4.0). Freesound gives pack downloads only to a signed-in account,
  and the lane does not sign in or ask for credentials. FreePats' guitar is CC0 (read on its own
  page), a real nylon guitar sampled at nearly every semitone, with one velocity and no noises;
  the noises come from Shinyguitar. If the owner downloads the Freesound pack, the guitar's
  sampler is one function in `scripts/soundtrack.swift`.
- **Credits (owner: "remember to update credits").** Settings > About > Intro Music is now a
  list of rows, not a text file: Guitar (Spanish Classical Guitar, FreePats · CC0 1.0), Guitar
  Hand Noises (Shinyguitar, Karoryfer Samples · CC0 1.0), Bass (Sneakybass, Karoryfer Samples ·
  CC0 1.0), Brushes (Swirly Drums, Karoryfer Samples · CC0 1.0), Shaker and Vibraphone (VCSL,
  Versilian Studios · CC0 1.0), Rhodes (jRhodes3d by Jeff Learman · CC BY 4.0), Room (IM
  Reverbs, Voxengo · free to use), Timing (GuitarSet by Xi, Bittner, Pauwels, Ye and Bello ·
  CC BY 4.0). Each row opens its source's page, in the Source Code row's style. CC0 sources are
  credited as a courtesy; the two CC BY ones because they ask. Nothing is credited that is not in
  the recording: sfizz is a tool, and the MuseScore_General notice went with the soundfont. The
  same list ships as `Soundtrack/NOTICE.txt`; a test keeps the two the same.
- **Nothing is left to the sampler's chance.** Which take, which fret, how bright and how far
  into the attack are drawn from a seed in the script, so a render repeats.
- **Felt notes are exported as heard (lead, after the owner felt the haptics off the beat).** For
  the bass's notes and the brush taps, `score.json`'s onset is the attack's peak measured in the
  rendered audio, and its velocity the strength heard there; same fields, no schema change. The
  bass's pluck now lands on its note (its samples were lined up by the finger's touch, up to
  60 ms early). The render fails when an attack has no note; the numbers are in
  `docs/research/intro-sound.md` §11.

## Site Comments: the shipping feature (2026-12-05, site-comments lane)

Spec `docs/research/site-comments.md`; design `docs/research/site-comments-design.md`. The Debug
prototype became the feature: `FeatureUI/SiteComments/` is out of `DEBUG`, `ShellUI/Design/` and
`-PlainDesign` are gone. What the spec left open, and what was chosen:

- **Where the pieces live.** `BrowserCore/SiteComments/`: `CommentHost` (the key), `CommentLinks`
  (the link parser), `CommentRank`, `SiteCommentLink` (the card's address),
  `ControlRules.siteComments`, `FixedChoices` values. `Messages/SiteComments/`: `CommentsClient`
  (the calls), `CommentFriends` (the lookup), `CommentLikes`, `SiteCommentsFeed` (ranking, blocks,
  hearts). `ShellUI/SiteComments/`: the row, the sheet's presentation, and the adapter from the
  feed to the sheet's `SiteCommentsClient`. Why the adapter: `FeatureUI` does not depend on
  `Messages`, and the sheet stays testable on a scripted client.
- **Reads are a separate session by construction.** `CommentsClient` owns an ephemeral
  `URLSession` with no cookie store, no credential store and no cache; read requests are built
  without `Authorization` and never pass through `MessagesService.authorizedData`. Writes only go
  through it. A test with a `URLProtocol` stub holds both.
- **The top-level domain list is a Swift literal** generated from the server's copy of IANA's
  list (`server/internal/handles/tlds-alpha-by-domain.txt`), not a bundled resource. Why:
  `BrowserCore` has no resource bundle, and a bundle would reach the widget extension too. A
  test fails when the two lists differ. The set is built once, on the first page sheet that asks.
- **The host comes from Foundation's `URL`**, which gives it in IDNA's ASCII form. A host with
  an escaped ASCII character has no key (the server would read it differently).
- **The row needs Messages wired** (`BrowserViewController.siteCommentsHooks.messages`): it gives
  the API host and the session. A window without it has no row.
- **The liked hearts are one small file** (`SiteComments/likes.json` in Plain's data folder, which
  the app names through `SiteCommentsHooks.dataDirectory`; a temporary one in an isolated run), not rows in the
  Messages database: the database is msg-core's this phase, and the data is a set of ids. It
  holds one account's ids; another account, a sign-out (seen at the next read) and Clear History
  and Data erase it. At most 5,000 ids.
- **A draft per host and "came from this comment"** are dictionaries on the window's
  `SiteCommentsUIState`: in memory, gone with the app.
- **What an answer says beyond its action** (`SiteCommentsChange`): `read_only` on a post turns
  the composer into "Commenting is paused right now." and keeps the draft; `comments_off` reads
  the thread again, so the off state shows alone; `session_invalid` shows "Sign In to Comment";
  `account_banned` the ban's line; `not_found` on a like, a reply or a report removes the
  comment with "This comment is no longer here.". None of these shows a failure line.
- **`host_busy` reads as a limit:** "You can post again in 40 s." with the server's wait.
  `malformed` and `too_large` read as "This comment can't be posted." (the app's counter keeps
  both from happening).
- **A ban whose rule is not known yet** reads "Your account was ended."; the rule's sentence
  replaces it when `MessagesService.bannedRule` arrives.
- **Block failed:** the comments stay hidden for this sheet, and a toast says "Couldn't block
  @ana.".
- **A read gives up after 15 s** (`commentsReadTimeout`), then "Site Comments couldn't load."
- **The friends lookup drops what is not a friend's.** The eight answers include fillers and
  can include a stranger sharing a friend's 4-byte tag: only comments whose author is a friend
  join the first page. A failed lookup is silent; the page stands without it.
- **Mode precedence on a read:** `global_off`, then `opted_out`, `off`, `read_only`, `slow`,
  `open`. With the service off everywhere the sheet says so, also for an opted-out host.
- **`replies`, `get` and `one` answer `403 comments_off`** for a hidden thread; only `read`
  names the mode. The sheet then reads again and shows the state `read` names.
- **One like request per comment at a time** (review): taps during a request change the heart
  at once, and the last state is sent when the request has answered, so the server never sees
  an unlike before its like.
- **A sign-in in the open sheet marks one's own comments by handle** (handles are unique), so
  Delete shows and Report goes on rows read signed out. Their hearts stay empty until tapped
  (the heart is the phone's memory; accepted in the spec).
- **A post still away when the sheet closes** leaves its words as the host's draft. If it did
  arrive, sending them again answers "You already posted this.".
- **A page of which nothing shows** (every comment by a blocked account) is followed by the
  next, at most 5 times in a row.
- **Coming back from a link** to a comment that was not on the first page fetches it with `one`
  (no account), with no tint and no "no longer here" line if it has gone.
- **The word filter ships empty.** `blocked-words.txt` is the owner's list; the alpha's writers
  are invited. The owner fills it before any wider build.
- **Server:** `reply_count` counts replies a reader can see (a hold, a ban and their reversals
  move it); an existing comment id is resolved before the body is checked; every comment route
  has the 16 KiB limit.
- **Signposts:** `comments.open`, `comments.sheet` (the budgeted part: tap to the sheet's first
  frame), `comments.page`, `comments.replies`, `comments.post`, `comments.like`,
  `comments.friends`, `comments.link` (an event; the new tab's load has its own intervals).
- **UI tests:** `-PlainTestComments <state>` gives the sheet a scripted client (Debug only);
  `-PlainTestCommentsOpen` opens it by itself, `-PlainTestCommentsHost` names the host.
- **No dependency added.**
- **Left for later:** the long press on a link (Plain's link menu); VoiceOver focus after a
  delete; the `commentsSheetMs` budget's perf test; the haptics inventory's rows.

## Messages: push environments (2026-12-05, msg-push lane)

Which APNs host a device token belongs to follows how the build was **signed**, not its
configuration. So the app reads it from the profile it was signed with (`aps-environment` in
`embedded.mobileprovision`, `PushEnvironment`) and sends it with the token
(`PUT /v1/devices/me/push`, `environment`); the server stores it per device and sends each push
to that host. No profile in the bundle means Apple re-signed the build: production.

| Build | Server | Signed with | Token | APNs host |
|---|---|---|---|---|
| Simulator | dev | nothing | sandbox | sandbox (delivery needs a Mac with Apple silicon signed in; not relied on) |
| Plain Dev, Debug or Release, installed by `scripts/install-duo.sh` or Xcode | dev | development profile | sandbox | `api.sandbox.push.apple.com` |
| Plain Dev, ad hoc export | dev | distribution profile | production | `api.push.apple.com` |
| Plain from TestFlight or the App Store | production | Apple | production | `api.push.apple.com` |

- **The entitlement files keep `aps-environment` = `development`.** A development profile grants
  only that value, so a Release Plain Dev signed for the Duo with `production` in the file fails
  to sign. Xcode's export for TestFlight and the App Store rewrites it to `production`. So a
  Release build installed on the Duo gets a **sandbox** token; "Release means production" holds
  only for builds Apple or a distribution profile signs.
- **Keys.** The dev server holds the dev APNs key and gets sandbox tokens from every
  development-signed Plain Dev; the production server holds the production key. An APNs key
  scoped to one environment refuses the other: an ad hoc Plain Dev (production token, dev
  server) needs a key that covers both, or stays without push. Not needed today.
- **One token, one device.** A token names one install. When a device registers it, any other
  device row holding it loses it (another account signed in on this phone before, and its sign-out
  never reached the server), so that account's messages stop alerting this phone.
- Rejected: choosing by `#if DEBUG` (a Release build signed for development would register a
  sandbox token as production, and APNs answers `BadDeviceToken`); a build setting per
  configuration (the same mistake, earlier).

## Messages: extensions (2026-12-05, msg-push lane)

`PlainNotifications` (Notification Service Extension) and `PlainShare` (Share extension), thin
wrappers over `Packages/PlainKit/Sources/Messages/Notifications/`. Specs:
`docs/research/messages-notifications.md`, `docs/messages-protocol.md` §8 and §14,
`docs/messages-storage.md` S6.20 to S6.22, `docs/research/messages-placement.md` §4.

- **What they share with the app:** the App Group (`PLAIN_APP_GROUP`: the trust snapshot, its
  avatars, the `session` file, handoff records) and one Keychain group (`PLAIN_KEYCHAIN_GROUP`:
  device keys, prekeys, the session token, the push secret, the snapshot key; never the account
  key). `MessagesSharedEnvironment` reads the names from each process's Info.plist. The
  extensions also carry the app's bundle id and the server (`PlainAppBundleID`,
  `PlainMessagesAPI`: dev for Plain Dev, production otherwise, picked by the bundle suffix).
- **`Messages/session`** (storage S11.6 left its bytes open): UTF-8 JSON `{"v": 1, "signed_in",
  "generation", "account_id", "device_id"}`, published by durable rename (`MessagesSessionFile`).
  It carries the two ids auth §7.6 puts in the token item's attributes, so an extension checks
  the snapshot against them without a Keychain attribute query.
- **The extension only displays.** `NotificationProcessor` runs protocol §8 "Opening in the
  NSE" and `NotificationComposer` the wording of the notifications spec §8. It may lower a push
  (passive, silent) and never raises one: an unverifiable ping, a reaction, and a conversation
  the snapshot says is muted (except a standing mention or reply in a muted group) are shown
  quietly. Anything it cannot verify is "New message", passive and silent, in the server's row.
  The generic row has no title, so iOS shows the app's name ("Plain", "Plain Dev").
- **Mute is enforced twice:** by the server (no job, and a job dropped at send time) and again by
  the extension from the snapshot, which covers a push already on its way when the mute was set.
- **Communication notifications:** the extension donates an incoming `INSendMessageIntent`
  (sender `plain:@handle`, name, avatar from the snapshot's files; a group's name and picture)
  and updates the content from it. Needs `com.apple.developer.usernotifications.communication`
  on the app and `INSendMessageIntent` in its `NSUserActivityTypes`; without the entitlement the
  row shows the same title and text without the avatar.
- **No filtering entitlement yet** (Apple grants it by request): the app registers `filtering:
  false`, so the server sends no clear or unsend pushes. The code for both is in place and
  tested (`NotificationDecision.clear`, `.unsend`).
- **This lane never prompts.** The one permission prompt is the Passport's, after the first
  send (`PassportNotifications.askAfterFirstSend()`), which then calls
  `MessagesPush.registerIfAuthorized()`. The same check runs when Messages becomes ready and each
  time Plain becomes active, so a grant made in the Settings app gets its token without a prompt.
  Without permission no token is registered, and the server sends this device nothing. Nothing
  shows while Plain is active.
- **Clearing on this device:** when a conversation's unread count goes from above zero to zero
  while Plain runs, its delivered rows are removed (the thread is the conversation's push ref).
  A count that was never above zero clears nothing: after a push, the app may not have fetched
  the message yet. The badge is the service's unread count, set only while the engine is
  connected (before that the last push's badge is the better number). Simpler than the spec's
  "rows with `s` ≤ the read seq", which needs the read seq from the engine; the two differ only
  while part of a conversation is read, where the rows stay.
- **Inline reply** is one action, Reply. It sends through `MessagesService.send`, the composer's
  path (store and outbox), and holds the app up to 15 s until the message has left `sending`.
  It does not mark the conversation read: only showing a message does.
- **The Share extension writes records and never sends** (phase 1). One handoff record per
  picked conversation, durable before the sheet closes, then a Darwin notification; the app
  imports them into its outbox when it becomes ready, at each foreground and on that
  notification. Why not seal and send in the extension, as the spec allows: it needs the sender
  pipeline (device lists, sealing, the outbox's retry rules) a second time in a process iOS may
  kill at any moment, and exactly-once then rests on `bundle.bin`. With one sender the record's
  client id is enough. Cost: a share goes out when Plain next runs, so the sheet says "Sends
  when you open Plain" (the spec's "Queued" said less).
- **It lists every accepted conversation, groups too.** The spec limited the extension to
  one-to-one because it would have had to handle commits; the app sends, so a group is an
  ordinary send. Several picks are separate sends, never a new group. A DM whose contact is
  blocked or whose key changed is left out (fail closed).
- **Links and text only** (`NSExtensionActivationRule`: one web URL or page, or text). Photos and
  video come with media messages. A link is sent as a card of only its address (and the title
  the sharing app gave), which the app completes; the extension loads nothing.
- **Signed out:** "Sign in to Messages in Plain first." with Save for Later (S6.22, 7 days).
- **Import goes through `HandoffOutbox`**, one call that takes the record's own client id and
  answers once the outbox row is durable (or the id is already known). The engine is to
  implement it (asked of msg-core); until then `ServiceHandoffOutbox` stands in through
  `MessagesService.send`, which makes its own id and returns before the row is durable. With
  the stand-in a crash in the instant between the send and the record's deletion can send a
  share twice, and one before the outbox commit can lose it. A record whose conversation this
  device does not list is kept for the next pass and dropped at 30 days (protocol §14 rule 6).
- **Picks belong to a session:** each listed conversation carries the session it was read under
  (generation, account, device), and Send refuses a pick of another one, so a sign-out and
  another sign-in while the sheet is open sends nothing.
- **The trust state is read after the extension's fetch,** so a block, a revocation or a mute
  published while the network was slow decides what shows.
- Fixed values: `NotificationChoices`, `ShareChoices`, `ShareTargets.recentsLimit`,
  `HandoffStore`'s lifetimes, each with its reason in place.

## Messages engine: groups and what the extensions read (2026-12-05, msg-core lane)

- **Groups on the seam** (`MessagesService+Groups.swift`): create with a name and members, add,
  remove, make or unmake an admin, leave, rename. Each membership change is one signed commit;
  one that loses a race is built again on the new state, once. The name is a `group_meta`
  control message tied to the commit it follows; a group without a name shows its members.
- **A group request is from the person who added this account** (the creator, or the actor of
  the commit that added it), kept in `conversation.added_by_contact_id` (`m3.groups`). Deleting
  a group request leaves the group. Leaving removes the group from this device.
- **Queue batches are processed one at a time**, in arrival order: the stream and a queue page
  no longer interleave on the engine's suspension points.
- **A message and its outbox row commit in one transaction**, under an id the caller gives.
  That is the Share extension's import (`HandoffOutbox`, storage S6.21): idempotent by client
  id against the messages and the replay records. A card with a picture is queued at once and
  held up to `FixedChoices.messagesCardUploadWait` for the upload; after that it goes without.
- **The session file and the trust snapshot** (storage S11.6, protocol §14) are written by the
  engine into the App Group: the session file at enrollment, at launch and at sign-out (the
  generation grows only when the state changes); the snapshot whenever the trust generation
  moved, conversations most recently active first, then the Darwin notification. Avatars are
  not written: phase 1 keeps no profile photos. Sign Out deletes the snapshot.
- **`MessagesService.live` uses the extensions' Keychain configuration**
  (`MessagesSharedEnvironment`), so the token, the device key and the push secret are the same
  items the extensions read.
- **An unsend of a message that is on its way** (its bundle sealed, the answer unknown) clears
  the text at once and keeps the outbox row; the unsend follows when the message has its `seq`,
  and a message that never gets through is removed. Only an item never sealed is simply deleted,
  and the outbox marks an item sealed before it posts it, so one removed meanwhile is not sent.
- **A dev sign-in to an existing account counts as re-authenticated** (`/v1/auth/dev`): the
  secret is the proof. A reinstalled simulator without its account key can replace its
  identity, and a test account can be deleted (`deleteAccount()`), with no second step.

## Messages engine: the Codex round (2026-12-05, msg-core lane)

One round, twelve findings, eleven fixed:

- A row that must wait no longer leaves its advanced chain in memory (the retry was taken for a
  repeat); held envelopes are checked against the replay records; an undecryptable placeholder
  is not made for a cleared or deleted conversation, a consumed id or a recorded failure.
- A pin whose identity change was not accepted stays `changed` across a relaunch
  (`ContactTrust.holdAsChanged`), with its candidate offered again.
- An item with no answer for ten minutes fails but keeps its sealed bundle, and Retry resends
  that bundle. An unsend made while the send was on its way also follows the own copy.
- Parked effects leave their table only once applied, and those whose message is already here
  are applied at the next start. Unsend removes picture files (a sweep of files no row names),
  and a download for an unsent message stores nothing.
- Enrollment as a new device drops bundles sealed by the old one (sealed again) and its held
  envelopes. An answer for a session the device no longer holds is treated as no answer.
  Delete Account erases the account key only on the server's yes.
- **Left:** a store whose device-key hash does not match the Keychain is still deleted and the
  device enrolls again (storage S11.1 asks for a journaled rebind that keeps the history). In
  phase 1 this is a restore onto another phone or a wiped Keychain; the history is on the
  server's queue only for what was not acknowledged.

## Lobby music withdrawn (2026-12-05, msg-ux-rest lane)

Owner, 2026-12-05, reversing it the same day: "the music and the haptics that go along with it can
be kept to intros, not in any other screen, that can get annoying".
Removed, not switched off: the places' hooks (`.lobbyPlace`, `LobbyMusic.enter`/`leave`, the
glyph before Done), `FeatureUI/Lobby/`, `LobbyRules`, `SoundtrackCue.lobby` and its arrangement,
the four `lobby-*` scenes in score.json and the render script, `HapticProfile.lobby`, the lobby's
FixedChoices and signposts, the touch and scroll watch (`setTouching`), and `PageMediaPresence`
(only the lobby read it). No clip was lobby-only: the scenes were gains on the intro's stems, so
the bundle loses only score.json rows. The engine keeps its generic hold (the rules use it when a
run begins held). Music and haptics now play only in the onboarding intro and the update intros;
Passport's sign-up has music only when one of them leads there.

## Lobby music: Plain's places, heard and felt (2026-12-05, lobby-music lane; withdrawn the same day)

Owner: "add music and haptics for when users go in our menus too, like lobby music in Settings,
and anywhere else when users are within our app, never in a website." Design and the owner's three
decisions: `docs/research/lobby-music.md` (a page dimmed behind a full sheet counts as in the app;
the Messages list plays and conversations stay quiet; on by default). What was built, and where
the later rules of the intro's music replaced the design's:

- **One engine, one piece.** The lobby is a cue of the intro's soundtrack (`SoundtrackCue.lobby`)
  on the same stems: four scenes with fewer players (`lobby-a` to `lobby-d`: guitar and bass
  always, the Rhodes, the brushes or the tune low), each placed at -26 LUFS, about 6 dB under the
  intro. The scenes are data in `score.json`; `scripts/soundtrack.swift lobby` measures the
  shipped stems and writes them (no re-render), `render` writes them too, and `check` holds them
  to -27 to -25 LUFS. No figures and no ending chord: a place has no steps and no finish.
- **It steps by itself.** The arrangement moves through a, b, a, d, b, c, one step per pass of
  the loop, from the bar line, over 1.2 s. The design said every two passes of a 20 s loop; the
  loop is 40 s since the quartet was recorded, so one pass keeps the 40 s. A new visit starts on
  the step after the last one played.
- **Pure rules, a thin owner.** `LobbyRules` (Soundtrack) decides everything from one snapshot
  the owner hands over on every change and before every timer: a place in front, no page showing,
  no page media, no call, no keyboard, no intro, not Low Power, not hot, not Guided Access. An
  input nobody reported blocks. `LobbyMusic` (FeatureUI) reads the inputs, runs the timers and
  owns the run. Nothing exists until a place first shows.
- **Dwell, cut, grace.** The music begins 3 s after a place is in front. A page showing is a
  60 ms cut the instant the dismissal starts, with the clock kept for 15 s; a return in that time
  rejoins after a new 3 s dwell (a cancelled swipe rejoins at once). The keyboard is a 0.25 s
  hold, ended after 60 s. Five minutes with no touch ends it until the next touch.
- **The intro's later rules win where the design differed** (owner, 2026-12-05, "Intro music:
  always recoverable, one saved choice, fades, timing"):
  - *Fades:* every way back is the soundtrack's 1.6 s equal-power fade-in, not the design's 3 s
    fade-in and 0.6 s return. Mute 1.2 s, other audio 0.8 s, a lock 0.5 s are the soundtrack's own.
  - *Recoverable:* another app's audio, a lock, the background and an interruption do not end a
    lobby run as the design said; the soundtrack silences it and brings it back by itself. Only
    page media, a call, an intro, Low Power, heat and Guided Access end it, and its return is a
    new dwell.
  - *One saved choice, and no master switch.* The design added a Music switch above Sound and
    Haptic Music. Settings > Music keeps its two rows: Sound Off with Haptic Music off is off.
    Why: one saved choice everywhere, and the fewest settings.
  - *The glyph never hides for a choice.* It shows once a run exists, also with everything off
    (`speaker.slash`), so one tap brings the music back. It hides only for an outside cause
    (another app's audio, a failed engine). A tap cycles the sound as the intro's glyph does; a
    long press opens a menu with Sound and Haptic Music. The design's menu-only glyph and its
    "Turn Off Music" item are not built.
- **Felt, a step lighter, hands off.** The companion plays with the lobby's caps (0.75, the bar's
  first note 0.85; `HapticProfile.lobby`), follows a hold's fade, and is quiet while a finger is
  down or a list still moves, until 1 s after. One recognizer per window sees touches and takes
  none; after a touch the sheet's scroll views are looked at every 0.2 s until they are still, so
  no screen reports its own scroll phases. Rejected: per-list scroll reporting in every place (a
  hook in every list, and a place that forgot one would feel wrong).
- **What a place is, on screen.** A sheet's root view carries `.lobbyPlace(_:)`. A child view
  controller with nothing to show tells the dismissal's start (Done, a row, the swipe's first
  movement) and a cancelled swipe, and counts the sheet as a place only when it was presented as
  a full sheet: the same screen in the side pane, a popover or a medium detent stays quiet and
  has no glyph. A page shows in any other foreground window of Plain's that has no place over it.
  The Messages list and Passport call `LobbyMusic.enter(_:in:)` and `LobbyMusic.leave(_:)`
  themselves and show `LobbyGlyph()`.
- **The arbiter is two lines in `IntroMusic`.** An intro's run, or its ending still ringing,
  forbids the lobby; an intro that begins ends a lobby run first. A link arriving cuts either.
- **Page media, one answer.** `PageMediaPresence` (WebEngine) follows each tab's own flags:
  playing (heard or muted), picture in picture, fullscreen, camera or microphone. The shell hands
  the answer to `LobbyMusic`. Paused media and "unknown since the last navigation" are not
  counted: the engine does not know a paused player, and nothing of the page's is heard.
- **Other apps' mixable audio** is looked for once a beat (0.625 s) while a lobby transport
  runs: iOS reports only audio that does not mix.
- **Not built, noted:** system UI over a place (the share sheet, a document picker) as a hold of
  its own; History or Messages in the side pane at Full Width as a place; quiet on hearing-device
  routes; a duck under Plain's own UI sounds (there are none).
- No dependency added: CallKit's `CXCallObserver` is a system framework, made at the first place.

## Messages: the interface (2026-12-05, msg-ui lane)

The list, the conversation, the composer, cards, group info, the shell's entries and Send in
Plain. Specs: `docs/research/messages.md` §4, §5 and §8, `messages-placement.md`. Where they were
silent:

- **One seam for data.** Every screen reads and writes through `FeatureUI.MessagesUIModel`
  (`FeatureUI/Messages/MessagesUIModel.swift`). The engine joins through one adapter,
  `ShellUI/Messages/MessagesService+UI.swift`; the made-up world of the captures and UI tests is
  `MessagesFixtureModel` (`-PlainMessagesDesign [standard|empty|offline]`). The app sets
  `MessagesEntry.service` once; without it (and outside the fixtures) Messages has no entry
  anywhere. Rejected: `FeatureUI` importing `Messages`, which would put the engine under every
  feature screen.
- **Own bubbles are ink, not the accent.** Deep Lagoon by day, Paper by night, the text the other
  one; other people's are a paper card with a hairline. Ink on paper is Plain's own look, and the
  accent stays for what can be tapped (links, Send in Plain's ring, the unread dot). Rejected:
  iMessage's blue, which made the screen read as Apple's.
- **Bubbles have one corner radius (18 pt), no tails.** A run reads from its spacing (2 pt inside
  a run, 10 pt between runs), the name on its first bubble and the avatar on its last in a group.
- **Rows are measured off the main thread and laid out by a plain column layout**
  (`ChatMeasurer`, `ChatCollectionLayout`): scrolling assigns frames and strings and finds rows
  by binary search. The first window (200 messages) is measured at once so the conversation
  opens on its bubbles; the rest follows off the main thread. Not inverted: the newest window is
  shown at its end, and older pages keep the view on the same message. Rejected: self-sizing
  cells, which measure text while scrolling.
- **A card's picture is decoded off the main thread at the card's size and kept in a 48 MB
  cache**; the blurred stand-in or the empty place shows until then, and the picture fades in.
- **Times:** a line above the first message of a day and after an hour's silence ("Today 9:41
  AM"); each message's own time is behind a pull toward the leading edge, as in Apple's Messages.
- **The state line** sits under the user's last message ("Delivered", "Read") and under every
  message that did not leave ("Not sent · Retry"; the bubble is dimmed). A message on its way
  says nothing: the bubble is there.
- **A message's menu is the system's context menu** with the six quick reactions as a palette on
  top, then Open and Open on <platform> (cards), Reply, Copy, Edit, Unsend. The bubble lifts in
  its own shape. Any-emoji reactions wait for a picker (not in this build).
- **Send is not a morph yet.** The new bubble rises 18 pt from the composer and fades in (a fade
  under Reduce Motion). The text-into-bubble morph of the motion table is not built.
- **Pins and "marked unread" live on the device** in the adapter until the engine has them
  (`UserDefaults`, memory). Groups can be read and written to through the engine today, not made
  or managed: the controls for that show only with the `.groups` capability (the fixtures have
  it). What the engine needs is listed in the lane's report.
- **Messages on a phone is a child of the browser, not a modal sheet**, so a post's tab can grow
  out of its card inside one view (the switcher's zoom, `CardZoomSource`). It rises from the
  bottom edge and leaves the same way. On wide screens it is the side pane's fourth section, and
  a card opens in the page beside the conversation with no zoom. A fold or unfold moves Messages
  between the two with its conversation.
- **The post frame is not built.** A YouTube card opens YouTube's own page, as decided. Every
  other card opens the post's own address in the child tab (what the frame's "Open on <platform>"
  would open), through one function, `BrowserViewController.postAddress(for:)`. The frame needs
  a tab presentation in `WebEngine` (host page, address override, restore); the embeds and
  `EmbedHostPage` stay Debug-only until then.
- **A post tab's way back** (conversation and message) is kept per tab in the app's defaults and
  read at launch; ways back of tabs that are gone are dropped.
- **The page sheet:** Messages leads the places row. Five chips do not fit as equal cells, so in
  a row of five each takes its caption's width and an equal share of the rest (the measured fix
  of `messages-placement.md` §1). Unread shows as a second line under the chip ("2 new"). Send in
  Plain is one row above the keep row, on a regular page with someone to send to; it opens a
  sheet with the page's card, a line of text, recent conversations as avatars and every
  conversation under them, and an explicit Send. Each picked conversation gets its own message.
  The avatar Send row of the placement plan (3 taps) is not built; this path is 4.
- **Out of Debug:** `PostCard`, `SocialLink`, `LinkFetchRules`, `CardBuilder`, the card zoom's
  initializer on `TabGalleryTransition`, and their signposts.
- **After the reviews (same day):** a card's picture is never taller than 340 pt; a taller one
  narrows its card, so one tall video does not take the conversation. On a wide screen the
  messages and the composer share one centered column of at most 680 pt. A message that did
  not leave is dimmed lightly (its text keeps its contrast) and its state line wraps at large
  text, so Retry is never cut. A row's name takes its own line at the accessibility sizes.
  Failures are said once by the Messages root, on whichever screen shows. New rows glide in
  without a batch update (UIKit's insert animation left rows behind when a reload followed it).
- **With the engine's groups and safety:** groups are made and managed through the engine; a
  conversation the engine marks read-only keeps its history and its field says "You can't send
  messages here." Report and Block come from `MessagesSafety` into a message's and a
  conversation's menu. Send in Plain's sheet also serves Site Comments' Send in Messages with
  the comment's ready card. The shell connects the Passport once per window
  (`connectPassport()`): the chip while signed out, Add a Friend, the requests row, the one
  notification ask after the first send, and the conversation the Passport opens.

## The post frame (2026-12-05, msg-post-frame lane)

Instagram, TikTok and X cards open in Plain's post frame inside the child tab
(`docs/research/messages.md` §4 and §6, owner's decision of 2026-12-05); YouTube keeps its own
page. What was decided where the spec is silent:

- **A tab presentation, not a page.** The frame is state on the tab (`Tab.postFrame`,
  `Tab.showsPostFrame`). The tab's own web view stays empty under it, so nothing of the user's
  (cookies, content rules, page scripts) meets the embed, and the embed's web view is the pool's
  (`WebViewPool+Embeds`, the proofs' configuration, now in every build). The pool places the
  frame's view wherever it places the tab's web view (a pane, a swipe's preview), so every place
  a tab shows gets the frame without a special case.
- **Nothing loads before the post is on screen.** The embed is asked for when the tab is
  attached and released when it is detached or closed, so a background post tab holds no web
  content process and plays nothing. Coming back to the tab loads the embed again. With the cap
  of two this also bounds memory: a third embed (two panes and a swipe's preview) takes the
  oldest one's place, which then shows "Tap to reload".
- **X's embed** is the frame `widgets.js` itself makes (`platform.twitter.com/embed/Tweet.html`),
  loaded directly, with `dnt=true`: no script of X's runs in Plain's host page, and the height
  comes from the frame's own resize message. It was not in the Debug proofs' walk, which is
  unchanged (X stays out of it).
- **Fallback signs** are the embed proof's: a post that sizes itself (Instagram, X) says its
  height within 3 s of its frame's load, or it is not shown; TikTok's player says its own error
  (invalid, embedding off, server, too many requests); a sign-in or consent page inside the
  frame; nothing in 15 s. The fallback releases the embed and offers the full site and Try
  Again. The embed is never read or scripted to learn more.
- **Header, not a bottom row.** The frame's header has the platform's symbol (a generic SF
  Symbol, as the card's; Plain ships no logos), the author and handle as plain text from the
  card, and "Open in <platform>". Reply and Send from the frame (§4's bottom row) are not built:
  Back is one tap from the conversation, and Send in Plain is in the page sheet.
- **Open in <platform>** follows the app-links rule (`AppLinkCenter.check`: iOS is asked, only
  a universal link opens the app). With no app, the full site loads in the tab through normal
  navigation. Any navigation in the tab (a typed address, a link out of the embed, a favorite)
  leaves the frame the same way.
- **Back from the full site's first page returns to the frame**, then to the conversation. The
  site's page stays in the tab's web view under the frame, paused; Forward is not offered from
  the frame.
- **Relaunch.** Each tab's frame (the post, and whether the frame or the site was its page) is
  kept in the app's defaults (`PostFrames`, as the post tabs' ways back), read off the main
  thread as the window is made and adopted when the tab first gets a web view. A tab whose web
  view came first has its restore stopped. Private tabs keep nothing; cards never open in one.
  The store keeps the 200 frames noted last, oldest dropped first (closed tabs' entries are not
  removed one by one, since the store spans every window), and its writes run in order, so an
  older snapshot never lands after a newer one (Codex review, 2026-12-05).
- **Launch picture.** A tab showing the frame leaves a picture of the frame's view (Plain's
  header over the embed, `postFrameSnapshot`) for the next launch, so a relaunch returns to the
  frame like any last tab instead of opening search (no picture means search). The picture
  fades once the frame has settled (shown, fallback or stopped), not on the empty site view's
  load. The bar swipe's preview of the tab uses the same picture.
- **Page tools.** Reader, Find, Translate, Zoom, Hide Items, Page Appearance, Desktop Site,
  Cookie Banners, Print and Summarize are absent in the frame (`ChromeState.isPostFrame`).
  Share, Copy Link, Favorite and Read Later use the post's real address.
- **The switcher's card** for a tab showing the frame has no picture (it draws the site, as a
  tab never shown): the tab's own web view is empty. Only the launch picture and the swipe
  preview draw the frame.
- **Not recorded in History.** The frame is not a visit to the platform's site; the full site is.
- **Dependencies:** none added.


## Messages in the app: the wiring (2026-12-05, msg-integrate lane)

- **One `MessagesService` per process, made after the first frame** (`AppServices.startMessages`,
  `Plain/AppMessages.swift`), or earlier by the intro's Messages step, which comes before any
  browser. Making it touches no disk, Keychain or network. It sets `MessagesEntry.service`,
  `MessagesUpdateEligibility.probe`, push (`MessagesPushWiring.install`), the notification ask
  (`PassportNotifications.onAuthorized`), and the Passport's sign-in and sign-up endings, which
  mark the Messages update intro seen and open Messages. The stream is held only while Plain is
  active. Each window then gets the Passport, Site Comments' hooks and `/c#` link routing.
- **The Passport's environment follows the engine's server**
  (`PassportEnvironment.current` uses `FixedChoices.MessagesServer.resolve`), not the URL scheme:
  a Debug build of the release bundle id talks to dev, so its relying party, links and test
  sign-in must too. Before, such a build hid the test sign-in and named prod's host.
- **`-PlainDevAccount <name>`** (Debug, dev server only) names the test sign-in's account; a
  fresh name is a new account, for a sign-up walk. Without it the account is "tester" (lowercased: the server takes only `[a-z0-9_]`; review round 2).
- **A Passport button in the Messages list's header**, after New Message
  (`person.crop.circle`, "Passport"). Signed in, the chip opens Messages, and the empty list's
  Add a Friend goes away with the first conversation, so nothing else reached Sign Out and
  Delete Account (Apple 5.1.1(v)). The spec named no place; this is the smallest one, next to
  the list's other account-wide control. The lead or owner may move it.
- **Delete Account for a test sign-in account:** fixed on the server (see "Messages polish
  after the live walk").
- **Clear History and Data erases the liked hearts once**, in `FeatureSheets` (the app's hook
  had added a second call).
- **A notification that launches Plain reaches Messages.** iOS gives a cold launch's response
  only to a delegate set before launch ends, so `MessagesLaunchReceiver` (Messages) is the
  center's delegate from `didFinishLaunching` until a response comes; it then makes Messages
  (`AppServices.startMessages`) and hands the response to `MessagesNotifications`. An inline
  Reply in a background launch, with no window, now sends.
- **Messages meets the first window before the launch's links open**, so a cold-start comment
  link (`/c#`) opens its thread instead of a page. Each window meets Messages once.
- **The Passport shows over the front window** and opens a conversation there, whichever window
  installed it.

## Messages polish after the live walk (2026-12-05, msg-polish lane)

- **One rule for a person's shown name** (`MessagesCore/ShownName.swift`): the name from their
  profile, else their handle without Plain's `plain.` namespace (handles starting with `plain` are
  reserved for Plain's own accounts, auth §6.4 rule 6). Titles, list rows, group labels, avatar
  initials, notifications and share targets all use it; the group title made from members uses the
  same rule in SQL (`ShownName.sql`, tested to agree). Explicit handles (`@plain.ana`) still show
  whole. Rejected: stripping in the views (each would differ).
- **Delete Account for a test sign-in account works**: on the dev server, an account whose only
  methods are dev sign-ins deletes without a fresh sign-in (`auth/delete.go`, `devOnly`). The
  dev route's secret is the proof, and the app has no other method to reauthenticate such an
  account with. Simpler than the app's dev flow signing in again before deleting (a second
  session to juggle, and the secret is only in Debug builds). An account with Apple or a passkey,
  or any account on a server without the dev route, still needs the fresh sign-in.
- **The test friends' cards are built as the app builds them** (`tools/plain-friends/card.go`):
  at send time, YouTube and X from their keyless oEmbed, Instagram from its Open Graph read as a
  logged-out phone; the picture as a JPEG of at most 1,080 px, uploaded as an encrypted
  `card_image` attachment with its 32 px stand-in, exactly as the engine's `uploadCardImage`.
  Pinned values (author, title, YouTube's length) fill what the read does not give. TikTok left
  the set: logged out it gives neither caption nor picture ("TikTok - Make Your Day"). The bot
  now depends on `golang.org/x/crypto` (BSD-3-Clause, for ChaCha20-Poly1305; Go's standard
  library has no public ChaCha20-Poly1305), checked against the protocol's attachment vector,
  and `golang.org/x/text` (BSD-3-Clause, the server's own, for NFC: protocol §9 strings).
- **Each friend sends its name before its first message in any conversation**, so a group shows
  Robin and Kai, not their handles. The host's group opener counts as its line in the group, so
  the others' answers are not answered with the opener again; the host makes one group per person
  who talks to it, so each fresh test account gets its group.
- **The card-to-frame zoom lands on the frame itself** (`PostFrameView.standIn`): the same header,
  ground (paper, black for a video) and the card's picture where the post goes, held until the
  embed is in. Before, it landed on a white page with the picture under the status bar, then
  jumped to the frame.
- **The post frame's fallback reads clearly:** Try Again in the header's action blue
  (`accentTextOnGlass`), and the filled button on `Palette.accentFill` (`#2366F0`, 5.0:1 with
  white; Lagoon gave 4.2:1).
- **Send in Plain at the accessibility text sizes** opens at the large detent, with a one-line
  card and a message field of at most three lines; every size has 16 pt between sections. The
  people to send to are on screen from the start on an SE.
- **The page sheet's row and zoom glyphs keep the grid's size** (Large) while the row's words
  keep growing, as Settings' row icons do (ui-reference, the grids' rule).


## Messages design pass: one look across every surface (2026-12-05, msg-design-pass)

Fresh captures of the integrated Messages (list, conversation, composer, group and Info, Send in
Plain, the post frame, Passport, safety, Site Comments, the intro's step and the update intro) on
the iPhone 17 light and dark, an SE at accessibility XL text and the Duo's outer and inner
screens, read together and reviewed by Codex for consistency. What changed, all in shared
tokens or components:

- **One title type.** A conversation's name in its header is New York at the headline size
  (`MessagesDesign.titleFont`), as the list's "Messages" and every sheet's title; it was a small
  sans semibold, so the person read as a caption, not the screen's title.
- **One avatar.** The initial is New York semibold everywhere (`MessagesDesign.avatarInitialFont`;
  Plain's monogram, as a site without an icon), and the Passport's friends (requests, a scan) get
  the same wash Messages gives them (`avatarTint(forAccount:)`). The user's own profile keeps the
  neutral fill with its edge: Passport has no account id for it.
- **One main button.** The empty list's Add a Friend, the Passport offer's Use a Passkey and the
  post fallback's Open in <platform> are the Passport's main button (Lagoon a step deeper,
  headline type, a capsule). The Passport offer uses Apple's own Continue with Apple control, as
  the intro's Messages step does: the two places offer the same two ways in with the same looks
  (before: ink + gray in Passport, black + Lagoon in the intro).
- **The intro's sample bubbles are the product's**: the user's in ink, the friend's a paper card
  with its hairline, the conversation's radius and insets (`MessagesDesign`). They were Lagoon and
  white, a look Messages does not have.
- **The list's search field is the sheets' flat capsule** (`SheetSearchRow` in UIKit), not the
  system's lifted glass field no other Plain sheet shows.
- **Two pinned conversations sit together**, each at a third of the width and centered, not at the
  screen's two ends.
- **Destructive rows are red on paper**: Info's Leave Group and Delete Conversation and a
  request's Delete set `Style.destructive`, as the Passport's Delete Account and Settings' Clear
  History and Data do (the paper sheet's ink otherwise takes the role's red).
- **Title Case labels**: "2 Requests", "Send To".
- **Send has a 44 pt target** around its 30 pt circle (`ChatSendButton`).
- **Large text**: paper under the Passport sign-up's buttons, so the words above scroll beneath
  them instead of showing through; the intro's Use a Passkey wraps instead of "Use a Pass…"; a
  reported comment shows whole at the accessibility sizes.

## Messages: Apple only, open sign-up (2026-12-05, msg-signup-simple lane)

The owner, after testing sign-up on the Duo: "log in confusing, why do we need passkey if we have
the Apple login already, and what's the code I need to enter afterwards?"

- **Continue with Apple is the one way in**, for sign-up and sign-in alike: the server makes the
  account when the Apple ID has none. Use a Passkey left the Passport's offer, the onboarding and
  update intro's Messages step, and reauthentication (Delete Account reauthenticates with Apple).
  The engine (`Sources/Messages`) and the server keep their passkey calls as a seam for phase 2;
  no screen uses them, and `FeatureUI`'s passkey code (the sheets, the "No passkey was used."
  dialog, the passkey reauth) went. The Debug-only Test Sign-In stays, for the simulator.
- **The invite gate is off in every environment** (server migration `0012_open_signup.sql`: the
  column's default and the existing row). A data switch, not a code removal: the gate's
  machinery and its tests stay (`gateOn()` in the flow tests), so the owner can turn it back on
  with `UPDATE settings SET invite_gate = true`. The account cap (`max_accounts`, 200) still
  applies: past it, `invite_required` comes with no ticket, and the app says "Messages isn't
  taking new accounts right now." (`PassportFailure.signUpsClosed`). The moderation "away" switch
  only acts while the gate is on, so it is dormant too.
- **No invite step and no codes in the app.** Passport's invite stage, field, preview line
  ("@ana invited you.") and the inviter's first composer went. Invite a Friend shares the same
  `plainbrowser.com/get` link as Share Plain, with no mint, count or footer. An invite link
  shared before (`/join#code`) still opens the Passport; its code is ignored.
- **`plain-server testers` and `POST /v1/dev/testers` mint no codes by default** (`invites` 0);
  the friends and the plain-friends bot sign in through the dev route, which never needed one.
- Open for the owner: `FixedChoices.updateIntroMessagesShips` kept Messages' intro steps to Plain
  Dev "until the invite gate lifts". The gate is off now; whether TestFlight gets them is a release
  call, so the value is unchanged.

## Messages sign-in, from the user's side (2026-12-05, msg-signup-simple lane)

The owner: "this whole sign-in flow needs to be thought about to be user friendly to all users,
that was the point, not to stick to rules that in the end make it all confusing." The flow is
docs/research/messages-signin-flow.md (researched, two Codex UX rounds); where older specs
disagree, it wins.

- **Two ways in, each both signs in and signs up:** Apple's own Continue with Apple button, the
  main action, and a quieter Continue with Email under it (owner: "leave sign in with Apple
  neatly"). One line under both: "Message friends who use Plain."
- **Email sign-in** (auth §4A, wire §3A): a 6-digit code, no password. Server: `email_identities`,
  `email_codes` (keyed HMAC, 10 minutes, 5 tries, one live code per address, 30 s between sends),
  Resend through `PLAIN_RESEND_API_KEY` and `PLAIN_MAIL_FROM`, `PLAIN_MAIL=log` on dev without a
  key, `POST /v1/dev/email-code` behind the dev secret. Reason for a code over a magic link: the
  person stays in Plain, and iOS offers the code from Mail above the keyboard.
- **Check Your Email:** the whole address with Change Email, Open Mail (the installed mail apps
  through `LSApplicationQueriesSchemes`: Mail, Gmail, Outlook, Spark, Yahoo Mail, Proton Mail,
  Fastmail; one is named, several are a menu), one-time-code AutoFill, the sixth digit sends,
  paste replaces, Resend after 30 s. A closed Passport reopens on this step while the code
  works. A likely typo in a common domain offers its fix ("Did you mean ana@gmail.com?").
- **The email:** the code leads the subject and the first line; the last line binds it to the web
  host (`@plainbrowser.com #123456`), Apple's domain-bound one-time-code format.
- **One profile screen for new accounts:** Name (optional, prefilled from Apple) and Username
  (prefilled from the name, never from the email address), then Start Messaging. "Username" on
  screen, never "handle"; no "passport" in the flow's words.
- **The card's print costs no tap:** the stamp lands, the card holds 0.9 s
  (`FixedChoices.passportPrintHold`), then Messages.
- **Errors say what to do next**, every one spoken to VoiceOver ("Checking code" too).
- Delete Account for an email account confirms with a fresh code in an alert.
- Not done: linking Apple and email to one account (phase 2); keeping the code step across a
  relaunch.

## Intro music: one glyph, on at every launch, never saved; the ringer does not matter (2026-12-05, ringer-fade lane)

The owner, testing on the Duo: "by default play unless user toggles it, and it shouldn't save its
state on restart; this simplifies the music thing", then "music and haptics mute should be one
button, not two separate controls." This replaces the same day's three-choice music glyph
(Automatic, On, Off), the haptic music's own glyph and Settings > Music.

- **`.playback` with `.mixWithOthers`, always.** Heard whether the ringer is on or off; the
  category never changes after the first start, so the category switch and its own hand-over
  check in `setMusic` are gone. The guard that finds a page's session before a start stays.
  An earlier answer in this lane (a timed silent system sound to fade the music in when Silent
  mode turns off; no public API reads Silent mode) was dropped unshipped: the ringer no longer
  matters.
- **One glyph, two states** (`MusicToggle`: `speaker.wave.2` / `speaker.slash`, "Music",
  On/Off, a toggle) immediately before Skip and Passport's close control. Off fades the music
  out over 1.2 s and the haptic music with it on the music's envelope; On fades both in over
  1.6 s. `HapticCompanion` follows `Soundtrack.music` and has no choice of its own. With no
  Taptic Engine the glyph is the music's alone.
- **Session only.** `Soundtrack.music` starts On at every launch and is never written. The keys
  earlier builds saved (`PlainIntroMusic`, `PlainIntroHapticsOff`) are deleted the first time
  the soundtrack is made. `FixedChoices.soundtrackMusicKey`, `introHapticsOffKey` and
  `introHapticsDefaultOn` are gone.
- **Settings > Music removed** (its rows, footer and UI test): nothing to set when nothing is
  kept.
- **VoiceOver no longer silences the music.** That rule belonged to Automatic (On was always
  heard under VoiceOver); with On the default it would have been a glyph saying On over silence.
  `FixedChoices.soundtrackSilentUnderVoiceOver` and the VoiceOver condition are gone; the glyph
  is in the top row for anyone who wants it off.
- **Kept:** the user's own audio wins (silent while it plays, the fade-in when it ends), recovery
  after a lock or an interruption, a page's audio taking over.
- **The lobby** is being removed by another lane; its glyph was only kept compiling (one tap
  toggles the same choice).

## The brand's sun: a real low sun, one recipe everywhere (2026-12-05, brand-sun lane)

Owner (2026-12-05): "the sun in our branding logo, and everywhere we show it, looks too computer
generated ... Don't change the idea; just make the sun more realistic."

- **What read as computer-generated:** a hard-edged disc with a radial gradient whose white centre
  sat a quarter radius above the middle: a glossy ball with a specular highlight, on a linear
  two-stop glow.
- **Now:** a warm disc, centred, that deepens toward its rim (limb darkening, as a sun at the
  horizon looks), whose edge melts into a soft coral corona, and a wide, low haze (an ellipse 1.7
  times wider than tall, with a bell-shaped falloff) that lights the sky along the horizon. Same
  place, size and coral colors; the theme's three sun colors and `glow` still drive it, so Night's
  moon and the tinted icons follow.
- **One recipe:** `DesignSystem/SunArt.swift` computes the stops; `Brand/tools/gen_icon.py`
  computes the same stops for the icons' SVG, and `SunArtTests` checks the icon's view.svg matches
  the Swift stops byte for byte. Renderers: Core Graphics (splash), `CAGradientLayer.paint`
  (intro dawn, intro mark, start screen and tab card mark), SwiftUI (search widget), SVG (icons).
- **Cost:** two radial gradients per sun, as before (MarkView and the widget gain the haze as one
  more gradient layer, built once). No images, no filters, no offscreen passes.
- **Regenerated:** the four app icons, the icon picker previews, `Brand/preview.png`, the share
  image (`server/internal/web/get.png`) and the sign-in email's mark (`mark@2x.png`).

## Messages UX pass: report, block, Site Comments, the intro's line, Share (2026-12-05, msg-ux-rest lane)

Owner, after the Duo test: "user friendly to all users, ... not to stick to rules that in the end
make it all confusing." Every changed line and the reason for it: `docs/research/messages-ux-pass-rest.md`.
- **A ban names the rule, never its number.** "Reason: Harassment." A number means nothing to the
  person reading it.
- **The report sheet shows what goes before it asks why.** "What Plain gets" comes first, with a
  footer that counts the message and the nearby ones. "Why are you reporting this?" comes
  second. The spec put the categories first. People sending part of a private chat should see it
  before they choose.
- **The intro's privacy line in plain words.** This lane wrote "Not even Plain can read your
  chats."; msg-signup-simple's "Only you and your friends can read them." landed first and is
  kept, so it matches the sign-in sheet. Either way, no "End-to-end encrypted.".
- **Site Comments names the site:** "Not run by nytimes.com." replaces "Not affiliated with
  this site." (the line keeps the owner's place and scroll).

## Share sheet: one outcome per pick; Site Comments' wait counts down (2026-12-05, share-fixes lane)

The UX pass (`docs/research/messages-ux-pass-rest.md`) found three Share sheet bugs and two
Site Comments gaps.
- **Every pick is sent or not, whole, and on its own.** `ShareSession.send` returns a
  `ShareResult` (sent picks, failed picks with a `ShareFailure`) instead of throwing at the first
  failure. Each record is still written by durable rename, so a failed pick leaves nothing
  behind, and the sheet says done only after every record that went is durable.
- **Three causes, each in its words:** signed out (or another account) since the sheet opened;
  the conversation left the trust snapshot since then (read again right before writing; an
  unreadable snapshot decides nothing, the app's import checks every record); the record could
  not be written (a full phone, most often).
- **Review round (Codex, 6 findings, all fixed):** the session is read again before each write,
  so a sign-out partway names the picks not written ("Messages signed out"); "gone" is judged
  only from a snapshot under 80% of its size limit (a full one leaves old chats out); a failed
  folder sync after the rename no longer reads as "not saved" (the record is in place, and a
  retry would send twice); the only chat gone shows the failure, not "No conversations yet";
  a mixed outcome holds 9 s under VoiceOver; answering a comment keeps a post limit, and only
  the latest limit's timer lifts it.
- **Offline is not a failure here.** The extension never goes online in phase 1: the record
  waits and the app sends it, so an offline Send succeeds with the usual line.
- **After a partial send the sheet stays open** with a line above the link; a pick that can be
  tried again stays picked, a gone chat leaves the list, the sent ones are not sent again. When
  nothing is left to try and something went, that line is the outcome and the sheet closes
  after 4 s (`ShareChoices.outcomeHoldMs`).
- **A failed Save for Later says so** and offers Save for Later again.
- **The post limit's wait counts down** once a second (`TimelineView`), from the end time the
  model keeps (`limitEnds`). A clock time ("at 12:45") was not needed.
- **Two links to one site** are named apart for VoiceOver by their path's last part as words
  ("nytimes.com, gift cookies", up to `FixedChoices.commentLinkSpokenWords`), or by their place
  ("nytimes.com 2") when that part has no letters or is the same. A single link keeps its host.

## Intro on wide screens: one composed spread (2026-12-05, intro-wide lane)

Owner, on the Duo: "layouts on the open screen are a bit weird". The UX pass
(docs/research/messages-ux-pass-rest.md) traced it to the two-column layout every intro step
shares (onboarding, the Messages step, the update intros): the headline was centered on its own,
the picture on its own, the buttons pinned to the other column's foot and the top row only over
the picture, so the parts read as scattered. This replaces the two-column part of "Intro on wide
screens" (2026-12-03); the phone layout is untouched.

- **A book's spread, art first.** The art (the dawn window, the mark, the step's picture) leads;
  the headline, its line and the buttons follow in the trailing column, the buttons at its foot,
  under the right thumb (mirrored in a right-to-left language). The 2026-12-03 entry put the
  words first for the reading position; the owner's ask is a reading order of art, headline,
  line, buttons, which is the phone's own order.
- **One center line.** The headline group sits on the center line of the room under the window,
  the same line the picture is centered on; it rises only to keep 24 pt over the buttons
  (`CenteredAboveFoot`), and scrolls above them only where it can't fit.
- **One top row.** The rings sit on the window's sky at its leading edge, as on the phone; the
  music's glyph and Skip sit on the paper over the words, in ink, on the same center line, Skip's
  word on the spread's trailing edge. The window was 12 pt inside its column; it now spans the
  column, so the window and Skip mark the spread's two outer edges.
- **Margins and size.** The spread keeps the phone's 24 pt margin from the safe edges
  (`introWideMargin`), including the top where the screen has no status bar (the Duo's inner
  screen in landscape), and stops at 760 pt tall (`introWideMaxHeight`), centered: an iPad Pro
  shows one 1000 x 760 composition, not parts spread over 1032 pt.
- **Only where it is wider than tall** (`IntroRules.columns` takes the safe height): an upright
  iPad mini (756 pt) or iPad Pro (1032 pt) was wide enough for two columns and showed two narrow
  columns on a tall page. It now gets the one-column layout, like the Duo's inner screen upright.
- **The Messages and default steps' art fills its column** (Codex design review: a short window
  with the conversation floating far under it still read as scattered): the window runs down to
  the room the picture needs (`widePictureRoom`, 150 pt), as the promise step's runs down to the
  mark, and the words center on the whole column. The update intro's slide is the Messages step.
- **One column, aligned:** the window is the column's width (440 pt, `windowWidthLimit`) instead
  of 520, so the window, the sheets and the demos share their edges, and the page (860 pt at
  most) sits in the middle of a tall screen instead of hanging from its top.
- **Not taken from the review:** a header row above the art (the rings stay on the sky, Plain's
  look on every screen), a cap on the gap between the words and the buttons (the words stay level
  with the picture), and buttons pinned to the bottom of an iPad Pro outside the capped spread
  (one composition wins over the last 130 pt of reach on a 13-inch screen held at rest).

## Sign-in on one page that reveals itself, everywhere (2026-12-05, signup-reveal lane)

The owner: "I like the whole sign up to be the same page. We don't need to go to different
slides for it." Research and words in docs/research/messages-signin-flow.md, "One page that
reveals itself".

- **One view, every place.** `PassportSignInForm` is the sign-in on the Passport's sheet (every
  way into it: the Messages chip and menu, a shared post or profile link, a scanned code, Sign In
  to Comment, "Sign in again" after a session ended) and on the intro's Messages step (onboarding
  and the update intro). The intro no longer hands off to a Passport sheet for the email, the
  profile or the print: it owns a `PassportFlow` for the step (`PassportHost.introFlow`), made
  when the step comes and let go when it leaves; a code that is out waits for the next Passport
  this launch, as before.
- **Apple stays on top** through the email and code parts (HIG: never less prominent than another
  way in; changing one's mind is one tap). It goes once the account is in.
- **Continue with Email is the field's own shape.** A bordered capsule the height of Apple's
  button that grows into the field's rounded card where it stands; the arrow inside the field
  sends the code (no separate Send Code button). With the code out the address stays, greyed,
  with Change; a tap on it opens it again.
- **The code part is small.** The code field, then Open Mail and Resend Code side by side; the
  spam hint only once Resend is on. "Enter the code we emailed you." replaces "Check Your Email"
  and its three lines.
- **The profile opens in place of the buttons** with one Continue (was Start Messaging). On the
  sheet the heading becomes "Your Profile"; the card shows the username as it is typed where it
  fits over the keyboard. On the intro the print plays where the fields were, then the step goes
  on by itself.
- **Room for the keyboard.** The step and the sheet are one scrolling page whose content is at
  least as tall as the room, the form at its foot; the open field is scrolled clear of the
  keyboard after it rises (`passportKeyboardSettle`, 0.3 s). The intro's conversation picture
  steps aside while a field is open. On the regular intro layouts the spread may shrink for the
  keyboard on this step only.
- **Kept:** Apple's name memory and the fresh-install sign-out (lead, `messages`), the server and
  its routes, `PassportFlow` as the one source of truth (it gained `formPhase` and `isBanned`
  only), every scripted scene; the intro's gained `-PlainIntroPassport <scene>` for captures.

## Sign-in: every route lands, and the name Apple sends is never lost (2026-12-05, signup-reveal lane)

The owner: "really figure this flow out so it's solid and makes sense no matter the route the user
takes." A state walk of `PassportFlow` against the engine (whose account events reach the UI
after each call returns) found these, now fixed:

- **The name is kept by account until the profile is saved** (`AppleNameMemory.remember`). Apple
  sends the name once and the credential is gone when the sign-in returns, but the profile can be
  left at many points: Not Now on the intro's profile, the sheet swiped away, the app killed, a
  link that cut the intro while Apple's sheet was up, a save tried before the account's keys were
  made (it waited 30 s, then gave up for good). Each of those opened a later profile with an
  empty name, or a Passport with none. Now: the name from Apple's sheet waits in one pending slot
  (10 minutes) until the account is known, is then kept by account id (with whatever the person
  typed, kept when the profile is left; a name cleared on purpose stays clear), and is saved by
  whichever Passport next sees the account ready with no name. A failed save keeps it for the next
  try; an account that already has a name keeps its own and the kept one is dropped. In the app's
  own defaults, so deleting Plain deletes it.
- **A username is sent once.** `setHandle` returned before the engine's account event: Continue
  turned back on for a moment and a second tap sent the username again. It now waits for the
  event (as the sign-in does since 72b619e3), up to `passportSessionWait`.
- **The chip opens Messages once the account has a username**, not only once it is ready. A new
  account's print and a returning account's sign-in end while the device's keys may still be
  made; the chip then reopened the Passport over the Messages it had just asked for.
- **Continue with Email works while the session is read.** In the first moments after launch the
  tap did nothing visible; the field now opens at once.
- **No lock line.** The owner: "Only you and your friends can read them." — "I don't like it there,
  not needed." Gone from the sheet's heading and the intro's step (phone, wide, update intro). The
  heading says "Message friends who use Plain." in both places; the line under the buttons speaks
  only for a failure or "Sign in again to use Messages."
- **Codex code round (same night).** A returning account whose event lands after the wait still
  goes straight to Messages, once (`signedInIfDone`); a username whose event is late keeps
  Continue busy until it lands, so it is never sent twice; the name and username fields and the
  code field ignore typing while their answer is out (the answer is about what was sent); a new
  Apple sheet, a failed sign-in or an email sign-in clears the pending name, so an email account
  never gets an earlier Apple sheet's name; another account's profile starts with empty fields.
  The pending slot lives up to a day, so a restart that cut an Apple sign-up still finds it.
- **Codex design round (same night), taken:** the intro's heading says "Your Profile" on the
  profile (as the sheet does) and on the phone its line steps aside while a field is open, so the
  heading stays in view over the keyboard; the last control of the open part keeps a little room
  over the keyboard; the wrong-code line is "That code didn't match. Try the newest email."
  **Not taken:** a "Send Code" text button (the arrow in the field and the keyboard's Send are
  Apple's own pattern, and the line under the field says a code is coming); persistent labels over
  the profile fields (the line under them names both, and the placeholders say Name (optional) and
  username); a smaller blank card and a fixed top-aligned form (the card is the sign-up's
  signature, written as the username is typed); darker field prompts (system placeholder color).

## Messages safety and the App Store gates (2026-12-05, fix-safety lane)

Review package 4 (docs/research/messages-review-2026-12-05.md): M16, M17, M27, M28, M30, M31 and
four minors.

- **The ban notice is the Passport (M16).** A banned account's Passport (what the Messages chip
  opens) shows the existing notice: the rule by name, "Think it's a mistake? Ask for a Review",
  Sign Out and Delete Account. Both ask first, as on the signed-in Passport; Delete asks for the
  same fresh sign-in (auth §7.3 lets both through while banned). While one runs it shows progress
  and neither can be tapped again; a failed Delete says one line under them. A ban met while
  reporting or blocking opens the Passport on the notice. The intro's Messages step keeps its one
  line and ends, as before.
- **The support link follows the build (M16).** `/support` on the web host of the build's own
  server (`FixedChoices.messagesSupportURL(webHost:)`, `PassportEnvironment.supportURL`): Plain
  Dev's goes to `dev.plainbrowser.com`, TestFlight's to `plainbrowser.com`. No host is written
  into the notice. The server lane makes the route answer.
- **Report and Block on a request, without accepting (M17).** Each request has a `…` menu with
  Report… and Block @handle, the same report sheet and Block confirmation as everywhere else, shown
  over the Passport. A blocked person's request leaves the list. A group invite reads "Sam added
  you to Climbing Saturdays", or "… to a group" before its name has arrived; the group's name is
  no longer shown as if it were a message.
- **A deleted request can't be restarted without end (M17, server).** A DM request its recipient
  deleted 3 times is not started again: the sender's later messages are accepted (the sender is
  not told, as with a block) and reach none of the recipient's devices. Why 3: one mistaken
  Delete, or a second try after a while, still gets through; a fourth is a pattern. The recipient
  writing first or accepting ends it. Group re-adds are already bounded by 5 pending group
  requests and the daily add limits.
- **Rows open what they name (M27).** Add a Friend and the Requests row open those screens in the
  Passport (`PassportHost.present(route:)`), not its home. Signed out, the sign-up comes first.
- **Accept and Delete show their work (M28).** The tapped button shows a spinner, both wait while
  it runs (a second tap can't race the first), and a failure is one line under that request:
  offline and "too many tries" name themselves, else "Couldn't accept. Try again." / "Couldn't
  delete. Try again."
- **Notifications are "Not set up" until iOS asks (M30).** Never "On" before. The row's screen
  has Turn On Notifications, which shows iOS's question once; after an answer it is Open Settings,
  as before. Plain still asks by itself after the first send.
- **VoiceOver acts on messages (M31).** Each message has custom actions built from its long-press
  menu, in the menu's order (React with each quick reaction or remove yours, Reply, Copy, Edit,
  Retry, Open, Unsend, Report…), with every link in its text first as "Open <site>". They are
  built only when VoiceOver asks, so scrolling never pays for them. A double tap lands on the
  bubble or the card, not on the row's empty half, so it opens what a finger would.
- **Minors.** A report sent from the sheet and refused for the daily limit is dropped, not sent
  later unseen; "Also block" still blocks, and the line says the person is blocked. A report
  queued offline goes each time the event stream connects, not only at launch. A conversation's
  Info has Report… and Block (or Unblock) rows, which show their sheet or confirmation over it.
  Site Comments hides a person's comments only once the block went through; a failed block says
  so and hides nothing.
- **Codex code round (same night), all taken:** the request cap drops the sender's bundles of
  every class, not only messages (a control bundle could reopen the deleted request on the
  phone); a ban while a Passport screen is pushed clears the stack so the notice shows; a report
  is posted by one sender at a time and a flush re-reads the row first (no double send, no send
  after the sheet dropped it); over the limit with a failed Block, the footer says both.
- **Codex design round (same night).** Taken: Block's glyph in the menu is red like its label.
  Not taken: "invited you to" for group invites (the brief's words, and the person is already a
  member until they decline); "Decline" for Delete (the placement spec's word, kept across Plain);
  the privacy rows' look (a design-scene wrapper, not a screen people see); the ban link's
  wording (unchanged existing copy).

## The profile belongs to the account, not the device (2026-12-05, account-profile lane)

The owner, after a reinstall lost the name: "we should have saved it for them. what kind of
design is this, user data isn't per device." The name lived only in the device's session file
(`StoredSession.profileName`), and the photo nowhere: the engine dropped it.

- **The server keeps the profile sealed** (protocol §9A, api §4A). One opaque blob per account,
  ChaChaPoly under a key HKDF-derived from the account key with its own label, salt the account
  id. The server sees a revision, a time and a size, never the name or the photo. Rejected: the
  name in the clear on the account row (the protocol's promise is that names never reach the
  server in the clear); the name inside device lists (signed, public to every contact, and
  rewritten only by the account key); a `sync` self copy (needs another live device, and a fresh
  install has none).
- **Revisions are compare-and-set; the person's save wins.** A write names the revision it read.
  A stale background write (a name kept from before this rule) loses to the server's; the
  person's own save is written again on top. A retried write that already landed answers 200.
- **Ready means restored.** The account reads its profile during enrollment, before it shows as
  ready, so the Passport, Messages and every `profile` body see the name at once. One request on
  enrollment; nothing on an ordinary launch (phase 1 has one device per person), except a save
  that has not reached the server yet, which is written at each start.
- **No account key on this device** (iCloud Keychain off) already means a replaced key (protocol
  §6, `enroll`). The old blob is then sealed under a key this device cannot hold, so the person
  is asked for the name once, a name-only step in the sign-in (`PassportFlow.Stage.name`), and
  the answer, empty included, is the new blob. Not Now does not ask again on this device. No key
  transport was added: the old key is unrecoverable by design (§6 rule 5).
- **The name from sign-up waits in the engine**, not in Passport's defaults. Apple's name travels
  with the sign-in call and the engine keeps it with the session, which is where the account is
  known; the handle step saves what the person typed the same way, and the engine writes it to
  the account once the keys are made. `AppleNameMemory` shrinks to its one job no account can
  do: Apple's name for an Apple ID whose sign-in failed before any account existed. The pending
  slot and the per-account store are gone.
- **A returning account's sign-in waits for ready.** The Apple or email button stays busy while
  the device enrolls and reads the profile (at most `passportSessionWait` more), so the Passport
  never flashes its home before the name step, and `onSignedIn` fires once the account is ready
  (it may still turn out to need the name). Past the wait the home shows and the step follows.
- **The handle step is the profile's answer.** A new account's name field is optional; the device
  that sets the username writes the profile (empty name included), so a person who skipped the
  name is never asked again.
- **The photo is kept now**, in the blob and in a file beside the session, at most 160 KiB
  sealed (a 320-pixel JPEG is far under). It is not yet sent to friends: `profile.avatar` needs
  an attachment upload per conversation, left for the avatar lane.

## Messages accounts and the device lifecycle: review fixes (2026-12-05, fix-accounts lane)

Closes B3, M9, M10, M12, M13, M14, M15 and the account and sign-in minors of
`research/messages-review-2026-12-05.md` (the "+tag" email ban is the server lane's).

- **A phone without the account key waits, then asks; it never replaces the key by itself**
  (B3; protocol §6 "Asking first"). Setup waits up to 60 s for iCloud Keychain ("Waiting for
  iCloud Keychain"), then the Passport offers Check Again or Set Up on This iPhone, which
  confirms in one plain sentence first. This replaces the account-profile entry's "no account key
  on this device already means a replaced key": the replacement now happens only on that choice,
  and the profile's ask-once rule still follows it. Why a minute: iCloud usually syncs within
  seconds; longer leaves a first-time user on a spinner, and each start waits again.
- **A sign-in carries its own 5-minute re-authentication** (auth §5.5). Asking a person who just
  signed in to sign in again before Set Up on This iPhone (an email code twice inside the 30 s
  resend wait) is a dead end for a first-time user; the sign-in is the same proof a reauth is.
  Later, `reauth_required` runs the account's reauth and retries. Delete Account right after a
  sign-in also needs no second step.
- **The new key reaches iCloud only after the server takes it.** It waits as a device-only
  Keychain item (`pending-account-key.<id>`), so a refused replacement can't overwrite the real
  key on the person's other devices.
- **Sessions ended by another device or a deletion say why** (auth §7.7): `ended_sessions` keeps
  the token hash and reason for 90 days. A phone whose account was deleted elsewhere erases
  everything, the account key included (M14); a replaced or removed phone keeps its data and
  says why on "Sign in again". The 401 keeps `session_invalid` and adds `reason`, so older apps
  behave as before.
- **"Sign in again" never makes an account and never erases without asking** (M10). With a
  session still on the phone, Apple and email sign-ins send `allow_create: false` (email gained
  the flag; no account answers 404 `no_account`, "No account uses that. Sign in the way you did
  before."). An email account's "Sign in again" opens on the email step. A sign-in that reaches
  another account is held: "This is a different account. Messages on this device from your other
  account will be deleted." Use This Account erases; Cancel ends the new session.
- **One enrollment at a time, and nothing written after a Sign Out** (minors). A second resume
  waits for the running enrollment; a session epoch moves on every sign-in and erase, and an
  enrollment that sees it move stops before it writes (and removes a store it made).
- **Dead list entries are removed, and only dormant ones are evicted** (M12, protocol §5
  "Dormant entries"). The server marks signed-out entries (`signed_out`); every enrollment drops
  them; at the cap the oldest dormant entry goes, and with none dormant setup says "Messages is
  on too many devices". Sign Out with the account key, not on the last device, removes itself
  from the list first.
- **Prekeys are pending before upload and retried byte for byte** (M13, protocol §7 rule 1),
  with the enrollment's prekeys kept beside the session until its answer is known; orphaned
  private prekeys are deleted. Engine migration `m4.pending_prekeys`.
- **Sign Out works offline** (M15). The data goes at once; the token is kept alone
  (`sign-out-token`) and each start or background wake removes the push token, then ends the
  session, until the server confirms.
- **An update is not a fresh install** (M9). Messages' own files in Application Support (the
  session file or the store) mean this install signed in before: the fresh-install mark is set
  and nothing is deleted.
- **Background refresh** (minor). A daily `BGAppRefreshTask` (`<bundle id>.messages-refresh`,
  the `fetch` background mode) keeps prekeys ahead and finishes a pending sign-out, so a phone
  not opened for weeks stays reachable. iOS decides when it runs; an app never opened gets few
  wakes, which is the accepted limit.
- **Account-state minors.** A ban that reaches the open stream is checked with
  `GET /v1/account/status` instead of being shown as "Sign in again"; a banned phone asks again
  at each activation, so an unban is noticed. "Update required" is kept for the process's life,
  so later events can't flip the screen back. An error for a token the phone no longer holds
  never ends the current session. A Delete Account whose answer was lost counts as done once the
  phone learns `account_deleted`.
- **Design round (Codex, captures).** Taken: Cancel on every destructive confirmation; "Check
  Again" instead of "Keep Waiting"; the wait's line says iCloud is bringing the key; the friend
  rows (scan, share, add, requests) hide while setup waits, since they need this phone's keys.
  Not taken: naming both accounts in "This is a different account" (a signed-out phone no longer
  shows the old handle; left for the profile lane), and moving the session-end line above the
  sign-in buttons (the shared sign-in form's layout, owned by signup-reveal).

## Messages trust and delivery: what a key change leaves behind (2026-12-05, fix-trust lane)

Review package 3 (docs/research/messages-review-2026-12-05.md): B4, M1, M2, M3, M6 and the six
trust and groups minors.

- **The pin is stored whole and read back as it was** (`contact.trust_record`, migration
  `m4.trust`). A relaunch used to rebuild a pin by replaying its stored chain through the list
  rules from the first list, so an accepted key replacement became a candidate again: the friend
  was `changed` once more, with no banner, and messages both ways stopped (B4). The record keeps
  the accepted chain, the history, every removal with its queue place or time, the retired keys,
  the candidate with its positions, and the deleted mark. Reading it checks each list's signature
  and the chain's links and that the pinned key is the head's; a record that fails falls back to
  the stored chain, now taken as accepted as it stands (never replayed). `contact_device` also
  gets `removed_at_q` and `removal_learned_at`, the spec's columns, which were never written. Any
  change to a pin is saved, also an `unchanged` outcome: a `device_list` row that settles a
  removal first learned out of band (minor). Rejected: filling the spec's columns alone (the
  candidate chain, its per-version positions and the retired keys have no columns).
- **Accept releases what waited** (M1). `acceptCandidate` applies waiting commits, then checks
  held envelopes again, each at its own place: its queue number for the sender's device and its
  `seq` for the membership version (`Opening.Place`), as protocol §10 rule 3 says. Before, a
  re-check ran against the current list and the current receive state, so in a group that had
  moved on every held message failed `not_member` and was deleted. A held envelope is deleted only
  when a check at its own place fails; one whose conversation cannot be read now stays.
- **A commit row's actor key is only the queue-relative one** (M2). The fallback to "any device
  this account ever had" let a removed (or stolen) device's key move a group, add a reader
  included. When no trusted key is found after a list fetch, the row is not applied and not
  dropped either (it used to be consumed and skipped, losing the group's later messages): it is
  stored in `held_commit` at its place in the queue and acknowledged, so the rest of the queue goes
  on. Later commits of that conversation wait behind it, and every envelope after it waits in
  `held_envelope` (reason 2), whatever version it names, so nothing is checked against the chain
  as it stood before the commit. A `device_list` row, an Accept or the next start applies them in
  order (`MembershipChain.applyCommitRow(admitted:)` takes the row's own `seq`). Only what can
  still become valid waits: a commit whose signature no known key of the device verifies, or that
  a device removed before the row's place signed (a revoked key), is refused and the
  conversation says "Can't verify this group." Waiting is bounded: 64 commits per conversation
  and 30 days (`FixedChoices.messagesHeldCommitsPerConversation`, `messagesHeldCommitMaxAge`),
  past which the conversation can't be verified. Rejected: leaving the row unacknowledged, which
  would stop every conversation's queue behind one friend's unaccepted key change. Gap fills
  (rule 4) keep the chain rule, as the protocol says.
- **"Not delivered to Ana"** (M3, and the restore minor). The accounts a send leaves out are saved
  with the message (`message_exclusion`) and shown under the bubble, in the failed color, on every
  such message, with no action: it goes by itself. A DM whose other side waits for Accept keeps the
  message whole in the outbox (nothing goes to only this account's own devices); Accept sends it
  under its own id. A message that reached everyone else (a group, or a DM sent while the server
  showed an older list) gets a copy for that account alone after Accept, or when the account
  publishes a list again, inside the 7-day resend window; an unsend or edit of the original
  follows to its copies. A copy is a whole `message` bundle as the server requires (api §5 check
  7): this account's own devices get a self copy (known here by its id, so no second bubble) and
  every other member is named excluded. The kept text is erased with the message, and once the
  copy lands or the window ends. Wording: the protocol's "Not delivered to Ana" stays (Codex's
  design round offered "Delivery to Ana paused"; the spec's words were kept so the line reads the
  same wherever the protocol shows it). Known limit: a reaction or reply to a copy does not link back to the
  original on the sender's side. A 409 `devices_changed` that carries a list this device refuses
  (a server restored to an older list), or a key change, leaves that account out of the send
  instead of resealing to it four times and then failing for everyone (api §14).
- **A new chat survives a network blip** (M6). The first row of a conversation needs every
  member's pin and their list history; a fetch that fails for want of the network (no answer,
  5xx, 401, 429) makes the row wait and come again. Before, the failure was swallowed, the chain
  could not verify, and the row was dropped for good.
- **A group name names the state it is sealed at** (minor). A `group_meta` queued before a
  membership change, or resealed after a 409, named the old commit, so every device refused it.
  The outbox rebinds it at seal time (`MessagesEngine.sealedContent`).
- **The server's unsigned `conversation_state` never erases history** (minor). Api §8: the server
  deletes nothing but a request still pending, and an accepted conversation never becomes a
  request again. So `deleted` clears only a request, and neither `request` nor `deleted` moves an
  accepted conversation (two rows in a row cannot either); deleting a whole conversation travels
  signed, as a `sync` self copy.
- **"Verified" is the key that was scanned** (minor). A Passport check stages the pinned key (or
  the candidate's exact head list) it matched; Add acts only while it is still that one and ends
  the attempt otherwise. `verified_at` is cleared whenever a pin leaves `verified`.
- **The notification extension's copy follows device lists** (minor): a queue batch that changed
  trust without touching a conversation writes the trust snapshot at once.
- **Not built here**: the conversation row "Ana's identity changed." with Accept and the composer's
  "Accept to send" (placement §5). Built since: "Messages: the Accept row" (2026-12-06).
- **Codex rounds 2 and 3** (security): an envelope's bindings to its row are checked before it
  waits; held envelopes are deduplicated and capped at 1000 per conversation
  (`messagesHeldEnvelopesPerConversation`; past it, "couldn't be opened"); a conversation stored
  unverifiable is never rebuilt by a later row; what waited goes with its conversation; recovery
  fills a membership gap and runs again on each connect while commits wait; an existing replay
  record stops every effect (storage R1), and every re-check runs in line with the queue. Known
  limit: a copy's self copy shows a second bubble on this account's other devices (phase 1 has
  one device per person).

## Messages delivery: what is sent, what retries, what the counts say (2026-12-05, fix-delivery lane)

Review package 5 (`docs/research/messages-review-2026-12-05.md`: M4, M5, M7, M8, M22, M23, M24,
M29 and the sending and interface minors).

- **A link that is not https goes as text.** A card carries only an https page (protocol §9
  `card`), and every device refuses any other card, so the engine turns such a card into its
  address in the text (`linkAsTextUnlessHTTPS`, every path: composer, Send in Plain, the Share
  extension's records). The composer and Send in Plain build no card for an http page.
- **An inline reply sends from the background.** The send loop runs only while Plain is active, so
  a reply from a notification runs the outbox itself (`sendDueNow`) under a background task
  (`UIApplication.beginBackgroundTask`) for up to `NotificationChoices.replyWait`. One drain runs
  at a time; a second asks the first to look again; the wait's deadline cancels the drain. Boot is
  one shared task, so a background launch's first call waits for the store instead of being
  dropped, and a reply to a conversation the queue has not brought yet (the push showed its first
  message) reads the queue first.
- **"Not Delivered" needs real tries, and comes back by itself.** An item gives up for want of an
  answer only after a full run of the backoff ladder past `messagesOutboxGiveUpAfter`, so a
  message written before Plain was closed gets its tries. When the stream connects, unanswered
  failures from the last `messagesOutboxAutoRetryWithin` (a day) go again with their stored
  bundle; older ones wait for Retry.
- **A send the store did not take shows "Not Delivered".** The service keeps what it carried, so
  Retry stores it again and Delete takes the bubble away; nothing sits on "Sending" with nothing
  behind it.
- **What a connect repairs** (`didConnect`): the unanswered sends above, the push token when the
  server has not confirmed it (`pushSentKey`, cleared on failure), read positions the server has
  not confirmed (a refusal is final, no answer is tried again), and the unread summary.
- **The unread summary moves read positions up, never down** (storage S6.12, a subset). The
  summary now also carries `reads`, the account's read position in each of its conversations
  (api §7), because a conversation with nothing unread is left out of the counts and a device
  that was away would never learn it was read. Rejected: reading "left out" as "read" (a message
  that came while muted, or whose count expired after 30 days, is not counted and would be marked
  read without anyone reading it; Codex round 1). An older server without `reads` still moves the
  listed conversations. The list keeps its own counts (S6.11's server-count caption is not built:
  one number is less confusing). A message at or below the read position never counts as unread.
- **A muted conversation raises no badge.** Its row keeps its count (notifications §5); the
  service's `unreadCount`, the chip and the app badge leave it out. Mentions in a muted group are
  not counted either (simpler; noted for the notifications lane).
- **Group notices.** Joins, removals, leaves and the group's creation come from the stored,
  verified membership changes (`membership_change`, each at its conversation `seq`), placed
  among the messages when a window is read: nothing new is stored, and history from before this
  account joined is not shown. A new name is a `system` row (storage kind 3) written when its
  `group_meta` applies, so it has its place too; `system` rows are never unread, never the list's
  preview, never given read receipts. Admin changes are not shown (quiet by design).
- **A read-only composer says why**: "You were removed from this group.", "You left this group."
  (left from another device: the last change is this account's own), "Can't verify this group."
- **The composer counts down** from `messagesComposerCountdownFrom` (200) characters left of the
  4,000, as "120 / left" stacked in Send's own column (a bare number made a first-time user guess;
  words beside it would cover the text); past the limit it reads "23 / over" in red and Send dims
  and stays off. The read-only reason keeps the secondary text's contrast (the field is no longer
  dimmed) and shrinks, then truncates, in a narrow column (Codex design round). Send's target is a
  44-point square around its 30-point circle, routed by the composer (the field clipped it).
- **Drafts follow the conversation across screens.** The interface's model keeps the draft as
  this process last wrote it, and a conversation reloads its field from it each time it comes on
  screen, so the Duo's other screen never puts older text back after a fold. A refused edit comes
  back into the field (never lost); a reply started during an edit brings the waiting draft back.
- **A notification's tap lands.** On a cold launch the open waits (up to
  `NotificationChoices.openWait`) for the window, the account and the conversation, then any
  presented sheet closes first and the chat opens; signed out, Messages' chip path (the Passport)
  takes it.
- **Send in Plain** lists only conversations that can be sent to, and says "Sent to Ana" only
  once the messages left (else "Waiting to send" after `messagesSendConfirmWait`, or "Not sent to
  Ana").
- **Smaller ones.** The connection line says "Messages can't be reached right now." when the
  phone has a network (a path monitor tells offline from unreachable); Add People stops at the
  group's room (32 people) and says so; the member list reloads when the group's size changes; a
  quote of an older message reads back up to `messagesQuoteSearchPages` pages to find it; the
  list re-lays every row when the text size changes; a group's new name counts when the info
  sheet is swiped away.
- **Not built: Unsend removing the other person's notification.** It needs Apple's notification
  filtering entitlement (`com.apple.developer.usernotifications.filtering`), which Plain does not
  have; devices register with `filtering: false` and the server sends no clear pushes. Request the
  entitlement first.

## Messages: production server (2026-12-05, fix-prod-server lane)

Package 1 of `docs/research/messages-review-2026-12-05.md`, server code only. The lead makes the
Railway service, database, bucket, domains and DNS by `docs/messages-prod-deploy.md`.

- **Prod refuses to start half-configured (M32).** `PLAIN_ENV` is required everywhere (no silent
  dev default). In prod, Load also requires the Sign in with Apple key, the APNs key, the bucket,
  the Resend key (mail `off` refused), `PLAIN_TRUST_PROXY=1`, a valid `PLAIN_SUPPORT_EMAIL` (so
  `/support` and the ban notice's appeal link never 404 there: the server half of M16),
  `PLAIN_DB_VOLUME_BYTES` and host routing; the error names what is missing, never a value.
  `apns_off` in `/readyz` is the second line. `GET_PLAIN_URL` stays optional by share-plain's
  rule (an unset link never stops the service).
- **`/startz` is the deploy check (M33).** 200 only once the API opened, which happens after the
  migrations, the database check and any restore step. It reads no other check, so a bucket or
  APNs outage never fails a deploy. `/healthz` stays the liveness answer for the monitor. Runbook:
  fix forward; a rollback past a migration cannot start (operations 9.6).
- **Disk and archive checks (M34)** as operations 9.2 wrote them: `pg_database_size` over 85 % of
  the volume; `pg_stat_archiver` failing more recently than archiving, 60 evaluations in a row. A
  database that never archived reports nothing.
- **`expire_history` (M19)**, daily, `devices/history.go`. "Ever a member" is the member list
  (deleted accounts stay there) plus `former_members`; the commit signer is read from the commit
  bytes, and an unreadable commit keeps the history. Candidates are walked in pages, so ones that
  must stay never hold later ones back; each deletion takes `reports` in SHARE mode and checks
  again, so a report committing at that moment keeps the keys. The account's device rows go with its list
  history (the migration's own rule: kept while the history is). Attachment rows stay for their
  own 30-day life.
- **The sign-up cap counts accounts with a handle (M20).** Creation counts `state = 'active'`
  accounts under the counter row's lock (which still serializes creations and still counts every
  account). No counter rewrite, so a build still serving during the deploy cannot skew it. Chosen
  over expiring pending accounts in hours: a person who signs in and comes back tomorrow keeps
  their account. Setting a handle is never refused for the cap, so it can be passed by the
  accounts waiting at the handle step (≤ 50 a day). `accounts_cap` at 90 % is the alert. Residual, accepted for the alpha: someone who completes handles can still fill the cap in
  days; the alert gives the owner time to raise the cap or turn the gate on.
- **Email abuse (M21).** One code row per address and purpose (a new table,
  `email_purpose_codes`, so the build still serving during the deploy keeps its own
  `email_codes`; a later migration drops that), so a sign-in never replaces a Delete Account
  code. The 30-second wait is checked first and counts nothing, not even the source's 20 starts
  an hour or the account's re-check limit; 5 codes an hour and
  10 a day per address and purpose, counted only when sent. Wrong codes count per address, purpose
  and source, so a stranger's guesses never lock the owner out (guessing stays ≤ 5 tries per code,
  ≤ 50 a day in 10^6). A daily send budget for the whole service (`PLAIN_MAIL_DAILY_BUDGET`, 90:
  under Resend's free 100) answers `email_unavailable` past it; `email_budget` at 80 %. Residual:
  someone who knows an address can still use up its 10 codes for a day, and five wrong guesses
  from anyone still end the code the owner holds (they ask for a new one). Closing that needs a
  per-start secret the app sends back at finish: a client change, deferred to the account lane.
- **A ban covers an address's other forms.** Tags for the address as typed and its canonical form
  (no `+tag`; Gmail without dots, googlemail as gmail). The sign-in identity stays as typed.
- **`account_deleted` leaves the delete transaction.** `finish_deletes` runs the reconcile, then
  the fan-out, which sets `notified_at` (operations 5.1 as written; the delete transaction now
  locks only its own queues). Its audience includes conversations the account was removed from
  meanwhile (`former_members`). `deletes` in `/readyz` after an hour unnotified.
- **A global attachment storage budget**, `PLAIN_STORAGE_BUDGET_BYTES`, default 50 GiB (about
  $0.75 a month, far under the $20 cap): past it reserve answers the existing `429 quota` with an
  hour's wait (no new client code); `storage` at 90 %. Soft: two reserves at once may both pass.
- **`/c`** is one static page (site-comments §9): Open in Plain hands the fragment to the app as
  `<scheme>://open?url=https://plainbrowser.com/c#<host>/<id>`, after a shape check; the app's own
  `SiteCommentLink` rules decide.
- **Client address behind Cloudflare.** `CF-Connecting-IP` is read only with
  `PLAIN_TRUST_CLOUDFLARE=1` and only when the edge address Railway saw is in Cloudflare's
  published ranges (embedded, 2026-12-05). Both conditions, never the header alone.
- **Routing (B2).** The Worker on `plainbrowser.com/*` passes every path but `/` and `/a/*` to
  Railway with the Host kept; the apex `CNAME` is proxied (SSL mode Full, Railway's rule);
  `api.` stays DNS-only for the stream. Steps in the deploy checklist.
- **Codex code round (security focus), taken:** the new code table instead of a new key on the
  old one (deploy overlap); the cap counted in the gate instead of a counter rewrite (same
  reason); paging in `expire_history`; the `reports` lock before deleting keys; former groups in
  the deletion fan-out; source and re-check limits counted only after the wait. **Deferred:** a
  per-start secret so a stranger's wrong guesses cannot end the owner's code (needs the app).

## Account data follows the account: settings record and history log (2026-12-05, fix-history lane)

Review package 6; design in `docs/messages-account-data.md`, bytes in protocol §9B and §9C, wire
in api §4B and §4C. Owner: "for the chat history accounts need to sync across devices and ensure
it doesn't break apart and make conversations incoherent."

- **Two stores, both sealed under keys the account key derives.** A settings record by revision
  (like the profile) for what a person chooses, and an append-only history log for what the
  account received. A record answers "what is the value now" for a new phone; a log answers "what
  happened" without replaying settings history. Messages travel as before; the log only fills
  what a device's queue missed, so one idempotent apply path makes backfill and live sync the
  same thing (no seam at enrollment).
- **The log keeps envelopes as opened, not rebuilt messages.** Every own device that accepted a
  row makes the same record id (HMAC over conversation, `seq`, sender, device, client id), so the
  server keeps one copy and dedupes with `ON CONFLICT DO NOTHING`. Applying a record runs the
  existing rules (`seq` order, newest reaction, text edits by `seq`, parked effects, `cleared_seq`
  and replay keys), so the order the records come in does not change the result.
- **Older history goes up once as snapshots.** Messages stored before this build become one
  snapshot record each (marked at migration time, `history_seed`), so the first new phone gets
  the old chats too. A snapshot only fills a missing message; an edit at or below its last edit
  `seq` is not applied twice.
- **Unsend and Delete forget.** The erased messages' record ids go to `POST /v1/history/forget`;
  the server never stores those ids again. Each message row now keeps its author device for this.
- **Settings are operations merged on the server's revision**, never a snapshot overwrite: two
  phones that pin at once both keep their pin. `cleared` takes the maximum.
- **Read Receipts are Off until a phone has read the account's choice** (M18). Others' Read
  shows only while the switch is On; Off drops `read` receipts still queued. A device that held Off
  before this build writes Off when the record has none.
- **Pins and "marked unread" moved into the engine**, out of `UserDefaults` and memory. Pins a
  phone kept move to the account once it is ready.
- **Trust follows the account.** A verified mark made on one phone marks the same key verified on
  the others; an identity change accepted on one is accepted on the others when the candidate key
  matches. A device change on the same key (a fork) is never accepted this way: it stays each
  phone's own question.
- **Names reach friends' new devices (M25).** A `device_list` row that grows a friend's list, and
  an accepted key change, send this account's `profile` again to every conversation with them, and
  the group's name from each admin of a named group they share. Adding people sends the name at the
  new version.
- **The profile photo picker is hidden** (`FixedChoices.profilePhotoToFriends`, M26): friends do
  not receive the photo yet, and a photo only one's own devices show would mislead. A photo
  already set can be removed. (Closed 2026-12-07: friends receive it, see "Messages: profile
  photos".)
- **Costs.** 64 MiB of log per account (oldest trimmed, `floor` reported), 8 GiB per server
  (507 `history_full`, sends unaffected), settings ≤ 64 KiB. About $2 a month at the worst case of
  the server cap; a tester base costs cents.
- **Deferred:** keeping card pictures past the server's 30 days for history (a per-account keep
  budget, design §5); the group-name and verified-mark paths have no fake-server test (the fake
  server is DM-only and has no scanner).

## Forms with the keyboard up, and the Return key (2026-12-05, fix-keyboard-layouts lane)

- **Chosen:** one rule for every Messages and sign-in form (docs/ui-reference.md, "Forms with the
  keyboard up"): the open field and its line stay above the keyboard; where the whole form fits
  over the keyboard it all stays in view (the intro's Not Now with it); what gives way first is
  decoration, then the heading. On a phone the intro's dawn window closes to a band while a
  Messages field is open (`IntroLayout.windowHeight(typing:)`), and the heading steps aside where
  it can't fit with the form (the sheet and the intro), instead of being cut in half at the scroll
  view's edge. List notes (both reports) scroll themselves clear (`revealsAboveKeyboard`).
- **Why:** the owner saw the fields "collapse weird" on the Duo's outer screen, where the keyboard
  takes most of the height; captures with the keyboard up (`KeyboardCaptureTests`, every matrix
  row) found Not Now under the keys on the intro, "Your Profile" cut under the dawn window, the
  sheet's heading cut under its header, and both reports' notes under the keyboard. One shared
  rule from the scroll view's own room, never a per-device size.
- **Why not hide Not Now or move it to the top row:** the top row holds Skip (the whole intro);
  two ways out side by side read as the same thing. Not Now stays the form's last control, kept in
  view when the form fits and a scroll away when it doesn't (AX sizes, phones on their side).
- **Return key (owner):** Next moves on, the last field's Return performs the action, and when the
  action can't run the keyboard stays and the line says why. The username's Return during its
  availability check continues once it is free (`PassportFlow.submitHandle`). A hardware Return
  sends in both composers, Shift-Return makes a new line; the on-screen Return makes a new line,
  as in Messages. Marked text (Japanese input) keeps Return to confirm it in the chat composer.
- **Matrix:** two rows added, `17-ax3` and `duo-outer-ax3`, for an accessibility text size with
  the keyboard up on the standard phone and the outer screen.
- **The room over the keyboard comes from the scroll view** (`visibleRoom`, its container less its
  insets), not a GeometryReader around it: in the Passport sheet the reader kept its full height
  with the keyboard up, so the heading stayed and was cut. The form scrolls again whenever that
  room changes (the keyboard rising or settling) and whenever it grows (a line, the spam line);
  each newer scroll cancels the one waiting.
- **The hidden bar's Messages glyph and dots change without animation** (2026-12-07,
  fix-composer-return). On a phone Messages is a full-screen surface over the bar (alpha 0).
  Reading a conversation there changed the unread count, and the pill's glyph fade and More's dot
  (`AddressPill.updateLeadingGlyphs`, `UnreadBadge.setShown`) animated out of sight: UIKit never
  closed their animation states, so XCUITest waited 60 s before each later step and
  `KeyboardReturnTests.testComposerReturn` ran past its 2 minutes on the iPhone 17 (the Duo shows
  Messages beside the bar and was fine). Found with `-PlainIdleProbe`; the same on `perf-baseline`,
  so not from the send fix. `applyMessagesEntry` now runs under `performWithoutAnimation` while
  the surface is shown, and both fades honor `UIView.areAnimationsEnabled`. Nothing a user could
  see changed.
- **Hardware Return is a key command** (`ComposerTextView.keyCommands`, priority over the text
  system, refused while text is being composed) and, in SwiftUI, `onKeyPress` with the first
  responder asked about marked text (`KeyboardComposition`). Known gap: the test Macs' simulator
  hands a typed hardware key to the window and to no text view while the on-screen keyboard is up,
  so `KeyboardReturnTests` skips its hardware half there; the device pass checks it on the Duo or
  an iPad with a keyboard.
- **The report sheet ends at the keyboard** (`KeyboardFittingSheet`: the hosting view's bottom on
  `keyboardLayoutGuide`): presented as a plain `UIHostingController` form sheet, its list kept no
  room for the keyboard and the note stayed under it on every phone.
- **Messages sheets with a medium detent open to the large one** when their own field takes the
  keyboard (`KeyboardExpandingSheet`): at AX3 on the Duo's outer screen the group's name sat
  under the keyboard in the half sheet.
- **Codex rounds:** code round 1 (four findings, all fixed: composed text and a hardware Return in
  Site Comments, stale delayed scrolls, the spam line's growth, the heading check's padding); code
  round 2 on the follow-ups (the sheet's observer across deinit isolation, Command/Control-Return
  left to the system; both fixed); design on
  the contact sheets (no blocking issues; Not Now is a scroll away, peeking over the keyboard, where
  the form doesn't fit; Site Comments' "−12" over-limit count is left to that screen's lane).

## Messages test flakes: one test race, three engine races (2026-12-05, fix-history-flake lane)

- **`aNewPhoneGetsTheHistory` was a test race, not a sync bug.** Ben's reply and Ana's next
  message were in flight at once; the server gave Ana's the earlier `seq` about 1 run in 10. Every
  phone, and a new phone reading the log, showed that same order; the test expected the other one.
  Ana now answers once she has Ben's reply. `messagesInFlightTogetherTakeTheServersOrder` holds
  Ben's bundles so the reversed order is checked on every phone.
- **An outbox item is named by its row number and its client id.** `outbox.id` and `message.id`
  are rowids, and SQLite gives a deleted row's number to the next insert. A message unsent while
  it was being sealed, then another message: the seal wrote the first one's bundle into the second
  one's row, so the unsent message reached the friend and the new one never left, though it showed
  Sent. Every write on an item's row now also matches its `client_id` (never reused), and its
  message writes check the message's `client_id` read with the item.
- **A reply that races its conversation's arrival is not dropped.** The stream could store the
  conversation between the reply's first try and the check for it; the reply was then refused. It
  now reads the queue and tries once more whenever the first try fails.
- **A stopped stream takes no more rows.** A row that reached the stream while it was busy with
  another was still taken after Plain went to the background. It now waits for the queue.
- **The convergence test waits for the end state** (Ben's Read on every phone), not the first
  moment Ana's phones agree, when Delivered could still be on its way.

## Messages: the Accept row (2026-12-06, fix-accept-row lane)

A friend's key change (a new phone without the account key, a reset, a reinstall) held their
messages until the user scanned or opened their code. Owner: build the in-chat row now; "make it
fit into our style … as seamless as possible; if not, ensure it is elegant and makes sense to the
user." Research: `docs/research/messages-key-change.md`.

- **One row where it happened, in every conversation shared with them.** The moment a contact
  moves to `changed`, each active DM or group with them gets a `key_notice` row (`m5.key-notice`)
  at the conversation's `ingest_seq`: after the last message this device has, before its own that
  wait. A second list from the same change adds nothing. The row is this device's own line: never
  sent, never in the history log, never unread or the list's preview.
- **While it waits:** a quiet card in the middle of the column (paper card, a key mark): "Ana's
  identity changed." and one plain line, "Usually a new phone or a reinstall. Accept, and waiting
  messages go through." **Accept** (filled) and **Check Code** (plain). Calm on purpose: every other
  messenger shows a key change as one quiet line, and the usual cause is harmless. A device change
  on the same key (a server fork) reads "Ana's devices changed." with Accept only: no code settles
  it.
- **Accept** is protocol §6's plain Accept (`acceptCandidate`, unverified): held messages show at
  their place in the queue, what waited for them goes, and the trust choice goes to the account's
  settings record. **Check Code** opens the Passport's scanner; a code that matches the new key
  offers Accept there, which pins it verified.
- **Settled on every device:** any path out of `changed` (Accept here, a scan, the trust choice
  from another phone) sets `accepted_at`, and the card folds into one line, "You accepted Ana's new
  key.", with a check. Pending is read, not stored: a row waits only while it is its person's
  newest and the contact is still `changed`.
- **The DM's composer** keeps working and says what sending waits for: "Waiting for you to accept
  Ana's new key" in place of "Message". A group sends to everyone else meanwhile, as before ("Not
  delivered to Ana" under the bubble).
- **The list** shows a key mark (`person.badge.key.fill`, the accent) in the row's state slot,
  after a failed send and before waiting, muted and pinned; VoiceOver reads "Ana's identity
  changed."
- **Delete** drops settled rows with the messages and moves a waiting one to where the history now
  starts, so Accept is there when the conversation comes back.
- **Accessibility:** the card's words read as one element with Accept and Check Code as its
  actions; the buttons are their own elements too (Voice Control). Dynamic Type: the buttons stack
  when side by side would not fit; the card caps at `FixedChoices.messagesKeyChangeMaxWidth` on
  the Duo's wide screen.
- **Signposts:** `messages.acceptKey`, `messages.checkCode`.
- **Codex code round (security focus), taken:** Accept carries what the row said, and the engine
  accepts only while the candidate is still that kind (a device change that became a new key is
  reworded and asks again, never accepted under "devices changed"); a contact still `changed` gets
  its waiting row in any active conversation that lacks one (stored before rows existed, a request
  accepted later), found by the list read and written only then. Accepted limit: a second new key
  that replaces the first before Accept is accepted by the same tap, as protocol §6's Accept
  always did (same words, unverified either way; Check Code is the verified path).
- **Codex design round, taken:** the composer's line never ends in an ellipsis: where "Waiting for
  you to accept Ana's new key" does not fit (the Duo's side pane, accessibility text sizes) it
  reads "Accept to send" (placement §5's words), and VoiceOver reads the whole line. **Not
  taken:** "security code" for "identity" and "key" (placement and protocol name it "identity
  changed", and the lead's brief fixed the three lines); a quieter "Not delivered to Ana" (fix-
  delivery's line, used for every left-out send); preview text in the list row (the owner asked
  for a symbol, not words); renaming Check Code (the brief's name).

## Messages: key changes, hold only verified friends (2026-12-06, r2-trust-policy lane)

- **Owner (2026-12-06):** "Hold only verified friends." A friend's new key (a new phone without
  the account key, a reset, a reinstall) waits for the user only when someone on the account
  verified that friend (scanned or matched their code). Everyone else's goes on by itself, as in
  Signal and WhatsApp (`docs/research/messages-key-change.md`). Protocol §6 "Who waits".
- **Verified friend:** as before ("Messages: the Accept row"): the card with Accept and Check
  Code, held messages, "Not delivered to …", the DM composer's waiting line, the list's key mark.
- **Unverified friend:** the new key is taken at once as an unverified Accept. Held and left-out
  messages go. Each shared conversation gets one **quiet notice**, no card: a centered line with a
  key, "Leo's key changed.", under it "Usually a new phone. Check their code if you want to be
  sure.", and **Check Code** as a plain link (a 44 pt target). VoiceOver reads the two lines as one
  with Check Code as its action. A device change on the same key reads "Leo's devices changed." /
  "Usually a restored phone." with no Check Code (no code settles it).
- **No list mark for the quiet notice (decided):** the list's key mark means "something here
  waits for you". Nothing waits, and a mark that asks nothing would teach people to ignore the one
  that does. Signal and WhatsApp show nothing in the list either. The composer stays "Message".
- **Verified, where:** this device's pin (`verified`), or the account's settings record marking any
  key of theirs verified. A mark for an earlier key still counts, so a phone that missed a step
  never lets a later key through.
- **Verifying later:** Check Code on the quiet notice opens the scanner; a match marks the friend
  verified on the account, and their next change waits.
- **Every device the same:** the choice goes in the settings record's `trust` entry. An automatic
  one is written `{key, verified: false, auto: true}` and never replaces an entry someone verified
  (`SettingsOp.trustAuto`). A key the record already names is taken with that choice on the other
  devices (the quiet notice when it was automatic, "You accepted Leo's new key." when a person
  accepted). A device that took a key while another verified the friend holds it again when it
  reads the record. At start, a change held before this policy (or held while the record said
  verified) is looked at again with the record.
- **Accepted trade-off (owner):** a dishonest server can swap an unverified friend's key and this
  device follows it without asking; the quiet notice is the only sign. Verified friends are
  protected as before. Recorded in protocol §6.
- **N13 (new phone, reinstall):** a first contact compares the key with the record. A verified
  earlier key: the pin goes back to that key's last list and the new one waits (`changed`); an
  unverified one: it goes on with the quiet notice (once a shared conversation is on the phone).
  The server's chain from version 1 decides which key is earlier (`GET .../devices/history`),
  only when it verifies link by link; without it, a verified friend's pin waits for the person.
- **N14 (hostile server, 409 and gap):** commits fetched outside the queue that move a chain this
  device holds are checked against the actor's current list only, never while the actor is
  `changed`. Historic keys stay for bootstrap. A 409 whose commits fail that waits for the queue,
  which judges each at its place, then sends again. A gap whose commit comes from a removed device
  makes the group "Can't verify this group."; one whose actor is `changed` waits for the Accept.
  Accepted limit: a phone offline past 30 days whose gap holds a commit from a device removed
  since shows "Can't verify this group.".
- **N12:** a held group change never ages out while any held change of its conversation waits on
  a `changed` actor; the Accept restarts its 30 days.
- **Codex code round (hostile server), taken:** a first contact whose account verified another
  key is decided before the pin is saved (the new key is never usable, not even while the chain
  is fetched); the server's chain is read only when it verifies link by link from version 1, and
  a verified friend's pin is held for review when there is none (refused, broken, reordered);
  each comparison is cached with its verified mark; a held change remembers the friend was
  verified (`Candidate.wasVerified`, in the stored pin), so a relaunch without the record keeps it
  held; a pin held for review signs nothing for a conversation's bootstrap; N12 keeps every held
  change of a conversation whose current member waits on an Accept, and the Accept restarts the
  clock of all of them. **Refuted:** findings 7 to 13 (unsend after no answer, notification
  replies, Read for live messages, the stream handle, the last ack, the visible signal, muted
  mentions) were package 2's code, read as reverted because `origin/messages` moved during the
  review; r2-not-lost owns and landed them.
- **Codex design round (captures: iPhone 17 and the Duo's inner pane, light and dark), no
  blocking finding.** Kept: the quiet notice is calmer than the card, legible in both themes,
  and no list mark is right when nothing waits. **Not taken:** "security code" for "key" (the
  owner's own words for this notice, and the card keeps placement's "identity", as decided in "the
  Accept row"); tighter spacing (the 44 pt Check Code target sets it); a narrower text column on
  the Duo (the pane is already under `messagesKeyChangeMaxWidth`).
- **Security minors:** the notification extension removes rows by the unsend's signed
  `target_seq`, not the push's plain `s`. A card picture is read no further than the sealed size
  its card states (`MessagesTransport.data(for:limit:)`: the length header, then the byte past it).

## Messages: when Plain asks for notifications (2026-12-06, notif-permission lane)

- **Owner (2026-12-06):** "the notifications permission is kind of hidden." Research:
  `docs/research/notification-permission.md`.
- **Chosen:** a Turn On card in the one-page sign-in flow, right after the sign-up's print, and
  after a sign-in to an existing account too (a new device is where the permission is new). It
  shows a friend's message as the notification will look, "Know when friends message you.",
  **Turn On** (then iOS's question) and **Not Now**. Same card on the Passport sheet and on the
  intro's Messages step, so onboarding and the update intro follow one rule. Never before sign-in,
  never on another intro step. The sheet closed on the card counts as no answer.
- **The second chance:** one line over the composer, "Know when Ana replies." ("…the group
  replies." in a group) with Turn On and ×, after a message the person sent has left. It replaces
  the old direct iOS prompt after the first send (no warning, an alert over the conversation).
- **After a no:** the Passport's row says "Off" (was "Off in Settings") and opens Plain's
  notification settings (`openNotificationSettingsURLString`). Nothing asks again.
- **Per device, not the account:** the counts (`Passport.notifications.stepAnswers`,
  `.lineShows`, in `TestIsolation.defaults`) live on the device. The permission and iOS's one-time
  question belong to this install: a no on the iPhone says nothing about the iPad, and an account
  setting would keep a new device from ever being asked. They are not user data, so the account
  rule does not apply; they survive sign-out, so a second sign-up on the same phone is not asked
  again.
- **State:** iOS's answer is read when the app makes Messages (launch, or the intro's step), each
  time Plain becomes active, as a sign-in flow opens, and after every Turn On
  (`PassportNotificationsAsk`). Unknown counts as "don't ask".
- **Provisional: not used** (`FixedChoices.notificationsProvisional`): quiet delivery hides a
  friend's message.
- **Turn On, not Continue:** the HIG's single-button pre-alert rule names camera, microphone,
  location, contacts, calendar and tracking, not notifications. Push can't be required (4.5.4), so
  a way past the card is right. iOS's alert follows at once and is where the choice is made.
- **Registration:** a grant runs the existing path (`PassportNotifications.onAuthorized`, which is
  `MessagesPush.registerIfAuthorized`).
- **Signpost:** `passport.notifications` (turnOn, notNow, line, lineTurnOn, lineClose).
- **Codex code round, taken (3 minor, none blocking):** iOS's answer still unread when the print
  ends or a sign-in lands is read first, then the card decides; the conversation's line shows only
  while that conversation is on screen; the line goes when iOS answers elsewhere (the Passport's
  row, Settings).
- **Codex design round, taken:** no Done beside Not Now on the sheet's card (a swipe down still
  closes it, counting nothing). **Not taken:** an "Example" label on the preview banner (the
  intro's conversation picture uses the same made-up Ana with no label, and the heading frames
  it); tighter spacing (the buttons stay low in one hand's reach, as on every sign-in part); a
  "Change in Settings" line under the Off row (the brief fixes the row as "Off", and its sheet
  says Open Settings).

## Messages: a new phone, New Message and the chat's edges (2026-12-06, r2-new-phone-ui lane)

Round 2's package 4 (docs/research/messages-review-2026-12-06.md §7) and the owner's New Message
routing.

- **A new phone says where setup stands everywhere (N4).** One set of words
  (`MessagesWording.setupTitle`/`setupDetail`, by `ChatSetup`) on the Passport's setup rows, the
  intro's Messages step and the Messages list: what is happening and what to do, never an empty
  silence. Publishing counts as setup too: Scan, Share My Link and Add a Friend wait for all of it,
  not only for the choice. The intro shows the status over Continue, with Check Again (or Try
  Again) for a choice; Set Up on This iPhone stays on the Passport, behind its confirmation and
  fresh sign-in. The list shows a setup line over what was restored, or the setup in the empty
  list's place, with Open Passport for a choice. Add a Friend asked for from Messages while setting
  up opens the Passport on its setup rows (`PassportCoordinator.open`).
- **New Message opens at once (owner, 2026-12-06).** A tap on a person opens the conversation with
  them, as in iMessage; there is no Start step. A group is its own step: New Group (the first row,
  with two or more friends) turns the rows into checkmarks under the optional name, titled New
  Group with Back and Create; Create needs two people. The routing is one pure type
  (`PeoplePicking`), tested without a screen. The sheet stays up while the conversation is made:
  a failure keeps the picks and the name (review §4), and its line shows on the sheet.
- **A failure line shows on top (review §4).** `MessagesViewController.say` puts the line on the
  sheet that is up (Info, New Message), not behind it. Back in the group name field is a new try,
  so a rename that failed can be sent again with the same name.
- **The way to a held key change (N6).** "Not delivered to Leo" carries Review (and a VoiceOver
  action). It goes to the key change row with Accept, reading earlier pages until the row is in,
  at most `FixedChoices.messagesKeyChangeSearchPages` (100 pages, about 6,000 messages); further
  back, one line says to scroll up. Chosen over pinning the row: the row's content belongs to the
  r2-trust-policy lane, and the footer is where a person sees that something waits.
- **A read-only chat keeps no draft (N11).** The composer drops its text and card when it turns
  read-only and refuses text and Send while it is; the conversation clears the saved draft, and the
  list never says "Draft" on a read-only row (the adapter clears it once).
- **A long note never cuts the link (M7).** `MessagesNote` joins a note and what it goes with,
  keeping the link (or a shared text) whole and cutting the note at a character's end. Send in
  Plain and the share extension cut the note as it is typed or pasted and say "Your note was
  shortened to fit."
- **Pinned tiles carry the row's marks (review §4):** Not sent, else a key change waiting for
  Accept, on the avatar's lower corner over the paper's color.
- **"Can't verify this group. Start a new one."** The next step (protocol §10 rule 9: nothing
  brings such a group back; a new group does).
- **Update Plain (review §4)** under "Update Plain to use Messages." opens TestFlight
  (`itms-beta://`), where every build comes from until the App Store release changes
  `FixedChoices.passportUpdateURL`; without TestFlight, its App Store page.
- **The Name screen (M26 leftover):** "Name" while `profilePhotoToFriends` is off; "Name and
  Photo" again since 2026-12-07.
- **Site Comments on a phone setting up (review §4):** `SiteCommentsAccount.settingUp`, one line
  in the composer's place ("Messages is still setting up on this iPhone. You can comment once it's
  ready."), no Reply, Like or Report until then. A failed next page says so at the foot with Try
  Again; the counter past the limit is spoken as "n characters over the limit".
- **Send in Plain to 5 or more chats (review §4):** the confirmation holds each chat's thread while
  it watches (`MessagesServiceModel.holdThreads`); the adapter kept 4, so every read of a fifth
  made a thread that had not loaded yet, and the line always ended on "Waiting to send".
- **Codex code round, taken:** Review goes to the named person's row (another person's waiting
  row only as a fallback); a New Message sheet closed while its conversation is made moves
  nothing; held threads go back to the few kept, never the one on screen.
- **Codex design round, taken:** the missing key in plain words ("Your messages haven't come
  from your other device", with what to check); no Not Now beside Continue while a signed-in
  phone sets up; New Group's line stays in place ("Pick 2 or more people.", then "3 people").
  **Not taken:** Set Up on This iPhone on the intro (it signs the other device out and needs a
  confirmation and a fresh sign-in, which the Passport has; the list's line leads there); a route
  from the wait (the wait is bounded and ends in the choice); a caption under the pinned mark (the
  row's own mark, and the tile opens the chat with the row); the key change card's words (the
  r2-trust-policy lane's); "Search People" for "To" (the convention of every messages app);
  placeholder contrast (the shared sheet search row, not this lane's).
- **The member list follows swaps (review §4):** it is read again whenever the group's row changes
  (size, admin, title, activity) or a new join or leave line shows in the history on screen, and a
  change during a read reads once more after it.

## Messages: abuse limits and privacy text (2026-12-06, r2-abuse-privacy lane, review round 2 package 8)

- **Email sends reserve atomically (N18).** Each allowance of a send (the source's hour and day,
  the account's re-checks, the address's hour and day, the service's day) is taken in one
  conditional upsert (`ratelimit.Reserve`) and given back when no code goes out. Before, the
  source and address limits were looked at, then counted after the send, so concurrent starts
  passed together.
- **A source sends 5 codes an hour and 10 a day** (was 20 an hour, no day cap: one source could
  use the whole 90). Shared addresses (offices, carrier NAT) are the cost; IPv6 phones get a /64
  each, and a person needs one or two codes a day.
- **The last 20 of the day's budget are for re-checks.** A re-check is `reauth` (Delete Account)
  or a sign-in to an address that already has an account ("Sign in again", a new phone): the
  person has an account to lose access to. The server tells them apart from the address, so the
  app needs no change. New addresses stop at 70 (of 90) with `email_unavailable`; re-checks go on
  to 90. Accepted: once the new-address part is used up, whether an address has an account shows
  in the answer (204 or 503). That window is the alert's case, and each source still has only 10
  sends a day. `email_budget` now alerts at 80 % of the new-address part, which fills first.
- **A failed send keeps every allowance counted** (Codex round): the provider may have counted it,
  and a source retrying through an outage must still stop at its 5 an hour. Only the code row goes,
  so the 30-second wait does not hold the retry back.
- **The 50 a day counts accounts that get a handle (N19).** The limit is checked when an account
  is made and counted at its first handle, in the handle's transaction; it never refuses there, so
  an account made just before the limit still finishes (the overshoot is bounded by the source's
  5 a day). Sign-ups that stop at the handle step no longer close sign-up. A dev sign-in's account
  is not counted, as before. Past the limit the answer is `429 signups_paused` with the seconds to
  the UTC day's end, and the Passport says "New accounts are paused for now. Try again tomorrow."
  (`PassportFailure.signUpsPausedToday`); older builds read the code as "Couldn't sign in."
  `accounts_day` alerts at 80 %.
- **Report evidence checks class against kind (N20).** An `edit` is a `control` envelope, so its
  item verifies with class control; `text`, `card` and `media` need class message. A ban can rest
  on an edit alone.
- **Group requests stop after 3 deletions from one account** (M17's group leftover). A leave
  while still a request counts in `group_declines(account_id, requester)`; at 3, that requester's
  create or add naming the account answers `not_allowed`, the same "Couldn't add @ana." as a
  block. Refusing, rather than adding silently as the DM rule does, because a group's member list
  is signed and shown to everyone: there is no hidden way to add someone. Accepting the requester
  ends it, as for DMs. The table has no foreign keys, like `accepted` (Codex round): a key check
  would lock an `accounts` row after the commit's identity locks, the reverse of Delete Account's
  order, and a requester deleted since would make the leave fail. A requester that is gone is not
  counted; Delete Account removes an account's rows both ways, and the daily `expire_reports` job
  sweeps rows an older build left during a deploy and hashes any case handle such a build wrote.
- **A pending case keeps the handle only as a keyed hash.** `pending_cases.handle_tag` =
  HMAC-SHA256(`TOMBSTONE_KEY`, "plain-case-handle-v1\0" || handle); `handle` stays only for a row
  the previous build writes during a deploy, and a ban hashes that one. A ban after deletion puts
  `handle_tag` in the `banned/` object instead of the handle.
- **Used invites forget deleted accounts.** Delete Account removes every invite the account made,
  used or not, and clears `used_by` where it was the invitee. Migration 0019 does the same for
  accounts deleted before.
- **`email_codes` is dropped** (0019). No build since 0015 reads or writes it (production's
  `e7990a79` included), so the drop is safe during the deploy overlap. The plan stays additive:
  a build first stops using a table, a later migration drops it.
- **Readiness checks have deadlines.** Each check gets 10 seconds, and `/readyz` reports
  `checks_stalled` when no evaluation finished in 3 minutes, so a database network stall can no
  longer leave the last green answer standing.
- **Migration 0019** adds a table and a nullable column, drops an unused table and clears links,
  under `lock_timeout = 5s` (db.Migrate tries a timed-out migration again, as for 0018). It is
  numbered after r2-prod-promote's 0018 (the account-data cascade and the `history_space` alert
  are that lane's, so this lane adds neither).
- **`privacy.md`** names the server's encrypted copies of the account's history, settings and
  profile, and that invites no longer link a deleted account.

## Messages: nothing lost without notice (2026-12-06, r2-not-lost lane)

Review round 2 (`docs/research/messages-review-2026-12-06.md`), package 2: N2, N3, N5 and four
minors.

- **N2, Read for what lands on screen.** A message that arrives in the conversation on screen
  now gets a `read` receipt. Receipts wait for the end of the queue batch, like `delivered`: one
  `read` per sender, and a message read as it landed gets no separate `delivered` (`read` sets
  both on the sender's side). The read position moves in that same transaction, not when the
  message is stored (Codex round 1): a quit in between leaves the message unread, and the next
  read of the chat sends its receipt, so it is never read without one. Only while Plain is active: a
  message a background reply's queue read takes is not read by anyone yet. The switch and the
  request rule are the same as `markRead`'s.
- **N3, generic notification rows.** A row the extension could not open carries no conversation
  id, only its push ref (thread). The app used to look it up in the loaded list, which is empty at
  a cold launch, and computed the refs on the main thread. Now the engine finds it: it waits for
  its boot, computes the refs off the main thread, and reads the queue once when the conversation
  is not stored yet (a group whose first message came by push). A tap opens it; no match leaves
  Plain where it opens. An inline reply is stored and sent as before. If it cannot be stored, it
  becomes the chat's draft, appended after any draft there in one transaction, and one row says
  "Reply not sent" / "It's saved as a draft in the chat." (a tap opens the chat). A reply whose
  chat is not found yet (offline at a cold launch, the chat's first message only seen by push)
  waits in the store (`engine_value` `notification.replies`, erased with the store) and becomes
  the chat's draft on the next connect, after the queue is read; it goes after 30 days, like the
  queue row that would bring the chat (`FixedChoices.messagesWaitingReplyKeep`). Only with no
  store at all (not set up on this phone) is the row's body the reply itself. No optimistic bubble
  for a notification reply: the store's change reloads an open thread, and nothing can sit on
  "Sending" with nothing behind it. Codex round 1 asked for the waiting store and the atomic
  append; both taken.
- **N5, unsend after no answer.** A sealed bundle that got no answer may be on the server. It is
  never dropped: an unsend before the message has its `seq` keeps the bundle, including one that
  gave up ("Not Delivered" for `no_answer`), which goes again at once. A send that gives up after
  it was unsent keeps its bundle too, and goes again on the next connect
  (`requeueUnanswered`). The resend gets the `seq` (or the self copy brings it), and the unsend
  follows. Only a refusal, which the server answered, still removes it.
- **Stream handle.** Each stream run has a number; a cancelled run that ends after the next one
  started leaves its handle and the connection state alone.
- **Last acknowledgement.** `didConnect` acknowledges the committed cursor when the last ack's
  answer was lost. The stored mark only grows (the connect's and a batch's can cross).
- **"Visible" after the background.** `setActive(true)` reads what came meanwhile in the
  conversation still on screen and starts its signal again; before the stream is up it retries
  every second (`FixedChoices.messagesVisibleRetry`), so the first push back is held.
- **Muted mention.** A muted group still alerts for a mention of you or a reply to you
  (notifications §5), so those unread messages count in the badge (`unreadMentions`, read only for
  a muted group). A muted DM still counts nothing. This replaces "mentions in a muted group are not
  counted either" in the delivery entry above.

## Messages: promoting the server to production (2026-12-06, r2-prod-promote lane)

Round 2's package 1 (`docs/research/messages-review-2026-12-06.md`: B1, N1, N17, two deploy
minors). B1 closes when the lead promotes `server-prod` (`docs/messages-prod-deploy.md` §9).

- **Keys parsed in `config.Load` (N1).** Both `.p8` keys and the Apple team and key ids are
  checked before the database is opened, so a bad variable stops the start with nothing
  migrated and the old build untouched. Before, the key failed in `app.Start` after the
  migrations, and the old build could not restart on the newer schema. `app.Start` also refuses
  unparsed keys and a prod start with no bucket before touching the database.
  `cmd/plain-server`'s test reproduces production's 12-06 log line and checks the database
  stays empty. `plain-server check-config` runs the check alone, with no database.
- **Forms a key variable may take:** the PEM as downloaded, with literal `\n` for line breaks,
  base64 of the whole file, or the bare base64 body. Railway's single-line variables lose line
  breaks; accepting the common forms costs nothing and an error names the variable, never the
  value. Not accepted: a PEM whose breaks became spaces (rare, and ambiguous to repair).
- **History read budgets (N17).** Per UTC day, counted in KiB in `rate_counters` (per account,
  and under the nil account id for the service): 256 MiB per account (four full restores of the
  64 MiB log), 4 GiB for the service (about $6 a month of egress at $0.05/GB, inside the $20
  cap). A read charges its page's largest size to both counters atomically before it runs (an
  upsert that passes only while under the budget) and gets the unused part back after (Codex
  round: checking first and counting after let concurrent reads all pass). Concurrent reads pass
  a budget by at most one page, and a read whose charge fails is never sent. Past either budget,
  429 `quota` until the UTC day ends. The app needs no change: a failed read keeps its cursor
  and reads on at the next catch-up or `history` event, signed in (engine test
  `historyWaitsOutTheDailyBudget`). Alerts: `history_reads` at 80 % of the service's budget, and
  `history_space` at 90 % of the 8 GiB stored-history cap (round 2's minor "no alert when the
  8 GiB history total fills"). A failed refund is logged; the reader keeps the full charge.
- **0018 cascades account data (deploy minor).** A new migration, not an edit of 0017: dev has
  applied 0017, and an edited migration fails its checksum. `ON DELETE CASCADE` on the four
  0017 tables lets the old build's Delete Account work during the deploy overlap; the current
  build still deletes them itself first. Adding a foreign key locks `accounts` against writes,
  so 0018 sets `lock_timeout = 3s` and `db.Migrate` retries a migration that hits it (8 tries,
  under a minute), instead of stalling the old build's sign-ups or failing the deploy half-way.
  The dry run's 0001-0015 are pinned to production's checksums (`productionSums`).
- **`server-prod` moves only by fast-forward from `origin/messages`** after the checklist
  (`docs/messages-prod-deploy.md` §9): server first, then the client; fix forward, never restart
  or roll back to a build older than the schema. The dry run is `TestUpgradeFromProduction`:
  migrations 1-15 (production's state, same files, checksums enforced), then the rest, the old
  build refused, its Delete Account checked. `prodVersion` moves with each promotion.

## People Nearby: add people around you over Bluetooth (2026-12-06, nearby-add lane)

**Transport superseded the same day:** Bonjour over Wi-Fi, not CoreBluetooth ("People Nearby:
Wi-Fi with Bonjour, not Bluetooth", below). The token, card, server and row stand.

The owner asked for Bluetooth adding at close range, seamless and on the Passport, never pushy.
This reverses "No radio methods" (2026-12-02, Passport). Research and design:
`docs/research/nearby.md`; wire §8A.

- **CoreBluetooth, not MultipeerConnectivity or Nearby Interaction.** LE advertising and scanning
  answer "who is here" on every supported device with one prompt and speak to Android later;
  Multipeer adds a Local Network prompt and plaintext discovery info; Nearby Interaction needs a
  token exchanged first and UWB on both ends.
- **One quiet row, "People Nearby", that opens in place** under Share My Link and Add a Friend.
  No banner, badge or prompt: it waits to be tapped. iOS is asked for Bluetooth only after the
  row's one-line explanation and Continue; a no shows one line and Open Settings.
- **Runs only while open, on screen and in front.** No background mode. The drop-down, the
  Passport's home being visible (a pushed screen stops it) and Plain being active must all hold;
  closing ends the token at the server. Scan continuous 20 s, then 4 s on and 4 s off; advertising
  stays on. Values in `FixedChoices+Nearby.swift`.
- **A random token on the radio, a sealed card at the server.** The phone publishes the token's
  hash and a card sealed under a key only the token gives (name, handle, key fingerprint), then
  advertises the token as the local name. The server resolves a hash only for a caller that is on
  the view itself, never across a block, 600 ids and 60 publishes an hour, and only for 10
  minutes; the token rotates every 4. Chosen over GATT-only cards (anyone with a BLE tool reads
  every card; no sign-in, block or limit can apply) and over server-only tokens (the server would
  hold the name). The server sees who resolved whom and stores none of it. An id stays reserved
  for an hour after it ends, so nobody who heard a token can publish it as theirs.
- **Add is the existing flow:** the same check as a typed handle, with the fingerprint from the
  person's own card, so a key the server swapped shows as a mismatch on the found card. A new
  person or a friend opens the conversation; any other state opens the found card, which says
  why. Never "verified": a radio can be relayed, a QR on a screen in front of you can't.
  Not built: a `met` notice to the other phone (the scan's "@ana scanned your code" row); the
  first message makes the request as it does for a typed handle.
- **Breaker's ideas, not its code** (the owner's own app; its licence is the owner's). No code was
  copied, so no licence entry is needed: one serial queue for CoreBluetooth, no system power
  alert, an advertisement that names nobody, a GATT read when the name did not arrive, a scan
  duty cycle, an RSSI floor, no background mode.
- **A new `Nearby` module** (engine layer, no UIKit): the transport protocol and its Bluetooth
  implementation, the server directory over Messages' session, and the session's rules, tested on
  macOS against a scripted radio and server. FeatureUI's `PassportNearby` and `NearbySection` are
  the Passport's part. The crypto (`NearbyCard`) is in MessagesCore.
- **Migration 0021** adds `nearby_presence` without foreign keys (as `group_declines`): Delete
  Account ends and anonymizes the account's rows, and `expire_nearby` sweeps every 10 minutes.

## Messages history: complete, whatever happens to a phone or the server (2026-12-06, r2-history lane)

Review round 2, package 3 (`docs/research/messages-review-2026-12-06.md` N7, N8 and the history
minors). Owner's rule: chat history syncs across all of an account's devices and never breaks
apart. Design detail in `docs/messages-account-data.md` §4.4, wire in protocol §9C and api §4C.

- **Unknown sender device (N7):** a history record from a device this phone never learned is no
  longer marked seen and dropped. Once per pass per sender the phone fetches the sender's current
  list, then every earlier list page by page (was: the first 100 only, and only lists older than
  the pin). A record whose sender's new key or list waits for Accept is parked in `history_wait`
  and tried again when that sender's pin changes (`saveTrust` marks it ready: a list, Accept).
- **Final refusals (N8):** 404 (an account deleted more than 90 days ago, keys removed) or a device
  no list of the chain names skips the record and the log reads on. Only an unknown outcome (no
  answer, 5xx, 401, 429) stops the pass. Before, the first record of a purged account stopped the
  restore for good, in every chat.
- **`ingest_seq`:** a record from the log no longer moves it (a chain read back from the store
  admits rows up to it, so later queue rows looked old). The list's `latestSeq` and the key-change
  row's place use `max(ingest_seq, last_seq)`, as before for what the screen shows.
- **Restored unread (rule):** others' messages from the log count as unread past the account's
  read position, the same on every device. The pass reads `GET /v1/unread` `reads` before it
  recounts, so old history never flashes a badge. Rejected: "never unread before enrollment" (a
  chat unread on the old phone looked read on the new one: the account's state split by device).
  Snapshots follow the same rule. The fake server now keeps `account_read` and answers `reads`.
- **Snapshots on a message that is here** add what is newer (receipts, an edit past the last
  applied `seq`, newer reactions): after a restore the edit's own record may be gone. A receipt
  from an account gone with its keys still applies from the log (no words; the record is the
  account's own).
- **Server restore:** a `head` below the cursor resets it to 0. A device that signs in again under
  a new device id (every phone after a restore) also reads from 0 and sends its last 35 days
  (`FixedChoices.messagesHistoryReseedWindow`, over the 34-day `restore_too_old`) as snapshots.
  Unsent messages go as a new record kind 3, an **unsent place** (no words, its own id label
  `plain.historyunsent.v1`): the unsend forgot the snapshot id, which the server never stores
  again. Older readers skip kind 3.
- **Parked effects** expire 61 days after they were parked (storage S13.3), via a new
  `pending_effect.parked_at` (store migration `m6.history-wait`).
- **Upload debounce:** 3 s (`FixedChoices.messagesHistoryUploadDelay`), so a burst of stream rows
  is one request. Start and forget still flush at once.
- **Server caps (migration 0020):** each record is charged blob + 256 bytes for its row; caps count
  only what a write adds after duplicates (a retry at the cap is never 507); the forget cap counts
  only new ids. The whole-server total is a running sum in 16 shards (`history_space`, kept by a
  trigger on `history_logs`), so uploads take no global lock and scan nothing. The migration locks
  `history_logs` against writes while it backfills; the previous build's uploads during the deploy
  overlap count blob bytes only (256 bytes a record of drift for minutes: accepted). Concurrent uploads
  can pass the 8 GiB cap together by their own batches: accepted for a safety cap. The read byte
  budget in the same file is the prod-promote lane's.
- **Not changed:** `MessagesEngine+Receive.swift`'s commit path still reads only the first page of
  an actor's list history (package 6 owns group trust).

## Messages: account lifecycle edges (2026-12-06, r2-lifecycle lane, review round 2 package 7)

Closes N15, N16 and the account minors of `docs/research/messages-review-2026-12-06.md` that no
other lane owns.

- **N15, a deletion reaches a phone at "Sign in again":** `ended_sessions` gains `account_id`
  (migration 0022, nullable, safe in the deploy overlap: the old build writes rows without it,
  which a deletion then cannot reach, for those minutes only; a trigger on the account row's
  delete turns rows over for a deletion the old build makes). Rows a device-list change writes
  carry the id; Delete Account turns them into `account_deleted` from its own time and clears the
  id. The phone keeps the ended token as a check credential (`SecretItem.endedSession`, app group
  only, never sent for anything else) and asks `GET /v1/account/status` with it at each start
  while it shows "Sign in again". Chosen over a new random credential: the token's hash is already
  the row's key, and a dead token authorizes nothing. Rejected: keeping rows longer than 90 days
  to cover a phone ended earlier than that (more retained linkage for a rare case).
- **N16, the Delete limit:** checked first, then reserved atomically (`ratelimit.Reserve`, its
  own statement, once per request) only by an attempt that passed the re-check, before the
  bucket write; a rollback keeps the reservation, so a reused grant or concurrent attempts stay
  within 3. Counting the committed deletion itself would count
  nothing: the account is gone. Refused and cancelled re-checks never count. `PassportFailure.rateLimited`
  now carries `retry_after_s`, and every Passport limit line names the real wait with
  `MessagesLimit.when` ("in 11 hours"), never "a few minutes".
- **Sign Out erases first:** the token is kept as a pending sign-out (Keychain item plus
  `signouts.json`, now in `PendingSignOuts`), then the erase, then the server side in the
  background: device removal, push off, sign-out. A session whose token is pending at launch was
  cut short by a crash, so boot finishes the erase. Pending passes run one after another, and the
  first pass of a Sign Out does the device removal before any other pass can end that session.
  `leavingTask` lets tests wait for the background part. Coordination: the r2-account-data lane
  owns flushing unsynced settings and history before this erase (offline Sign Out).
- **Confirmed only on 2xx or 401:** 426 (and 404 or anything else on the sign-out call) keeps
  the token pending. On the push-off call, 403 (unbound session) and 404 go on to the sign-out.
- **Reinstall ghosts:** `FreshInstallSecrets` keeps the deleted install's session token as a
  pending sign-out before it deletes the device items, and drops a leftover check credential.
  Every enrollment waits for pending sign-outs first, so the old entry reads as signed out and
  the new enrollment removes it instead of counting it toward "too many devices".
- **Dev name:** verified fixed by r2-abuse-privacy ("tester", lowercase).
- **Codex should-fix declined:** enrollment waits for one pass over pending sign-outs, not for
  their confirmation. Waiting for confirmation could block setup for good on a token the server
  never confirms (a dead end); a failed pass leaves the old entry dormant, as before.
- **Not covered:** sign-out tokens kept by an install that is then deleted before they are
  confirmed stay as orphaned Keychain items (the list went with the app; the Keychain has no
  listing call here). The server keeps the device as dormant and drops it after 35 days.

## Messages: a pin that lands during a scan (2026-12-06, fix-trust-flake lane)

- **`aChangeHeldForAnAcceptNeverAgesOut` failed about 1 run in 3 on a loaded test Mac:** `add`
  threw `.notAllowed`. Ben's check of Ana's code ran before her DM's create commit reached his
  stream, so it was a "not a contact" check. The stream then pinned Ana (`requirePins`, `tofu`)
  before Add, and Add's first-contact path refused any pin that existed. Not from the r2-history /
  r2-trust-policy merge; the window was there before.
- **The same happens to a person:** Ana's message request lands while Ben's found card is up. Add
  failed with "Couldn't check @ana's code." though nothing about her key had changed.
- **Decided:** Add on a "not a contact" check goes on when a pin appeared since the check and holds
  the very key that was checked (not `changed`): the pin becomes `verified` for a scan with a
  code, as for a contact. A pin of another key, or a `changed` one, still ends the attempt, so the
  seal is only ever for the scanned key (share-profile §5.2 step 6). The stored pin is read into
  the cache first, so nothing awaits between that test and the save.
- **Test:** `aPinThatLandsDuringTheScanKeepsTheAdd` puts the pin between check and Add on every
  run, with the scanned key (Add goes on, verified on the account) and with another key (refused,
  nothing verified).
- **Other intermittent failures found while looping the suite (20 runs required clean):**
  - **A deleted chat stayed in another phone's list (engine).** Delete reaches the account's other
    phones two ways: the deleting phone's `sync` message and the settings record's `cleared`. The
    record hid the chat; the `sync` message only cleared it. When the `sync` message came first,
    the record then found the chat already cleared and skipped it, so an empty chat stayed listed.
    The `sync` path now hides it the same way (`hideCleared`, used by both). Either path keeps the
    chat listed while a message of this phone is still on its way there (no `seq` yet), so its
    send stays visible (Codex). `aDeleteThatArrivesBeforeTheRecordHidesTheChat` holds the record
    back so the `sync` message always comes first.
  - **`lostPrekeyAnswerRetriesTheSameKeys` (test race):** sign-up starts both phones' loops even
    with `activate: false`, and each loop's start-up prekey upkeep runs before its stream opens.
    Ben's ran late, after the test moved the clock 8 days, and counted as a third upload. The test
    now waits for both streams before moving the clock.
  - **`cryptoRoundTripThroughTheStore` (test race):** a relaunched engine publishes its account
    state before its conversation list (`addContinuation`), so the test waits for the list.
  - **`historyFromBeforeTheLogComesAlong` (test race):** the test wrote the snapshot seeds, then
    dropped the server's log. A flush already running could take the seeds and send the snapshot
    before the drop, which then erased it, and nothing was left to send. The log now goes first.
  - **The new-phone trust tests (test race):** Ana's new phone could send before it learned Ben's
    new phone. The real server refuses a message that leaves out a current device (api §5 rule 7)
    and the sender reseals; the scripted server does not check. The tests wait until Ana's phone
    knows Ben's new device.

## Messages: account data the same on every device (2026-12-06, r2-account-data lane)

Round-2 package 5 (review N9, N10, the sync and late-error minors). The owner's rule: user data
belongs to the account, and every device stays coherent.

- **The profile (N9).** Every activation and reconnect reads it again, at most every 30 s
  (`FixedChoices.messagesProfileRecheck`, inside the server's 120 reads an hour). The server sends
  `profile` `{"revision"}` to the account's other streams on a stored write (auth `ProfileStep`,
  wired to `devices.ProfileChanged`; no event for a repeat or a conflict). A `profile` body from
  another phone of the account that names another name is also a cue, for a server without the
  event. The phone that learns the name re-announces it, so it never sends the old one.
- **Deletion (N10).** `fix-trust-flake` gave both paths one hide rule (`hideCleared`). Here both
  paths call one step, `applyClear`. The reinstall half needed no other change; a test proves it
  with the history log refilling the chat before the record is read.
- **Names and group names.** A friend's name keeps the newest by the envelope's server time `at`
  (`contact.name_at`); `seq` does not compare across conversations. A group name keeps the newest
  by `seq` (`conversation.title_seq`). Store migration `m7.name-versions`. Every group name is
  kept as a line; a line shows only where its name differs from the one before it in `seq` order
  (`StoredNotice.repeated`; the message window's query leaves repeats out, so they never take its
  place). So a name sent again to someone added, or to a member's new device,
  adds no line, and the lines end the same whatever order the names came in.
- **Own reactions and edits from two phones at once.** The server's order decides, on every
  phone. A self copy whose reaction another phone of the account replaced takes the newest-wins
  rule. An own edit with a higher `seq` than one another phone applied meanwhile sets its words
  again. Neither applies while a later edit or reaction of this phone is still being sent. Settle
  gives an own reaction its `seq`, and never restores the words of a message already unsent.
- **Outbox wake (found by the test).** The next wake time ignored any item that was due but
  queued behind an earlier item of its conversation. So when the earlier item failed, its retry
  was never woken until something else woke the outbox. Now only future waits count.
- **Blocks.** The server's list is the account's. It is read after every enrollment and when the
  queue lost rows to its expiry, and the phone takes it, unblocks included. `GET /v1/blocks` now
  answers `restores` (the restore count `k`). A phone puts back the blocks it holds only when
  `restores` went up since its last read (operations 7.5), or when the server is older and sends
  no `restores`. If a Block or Unblock runs, or the blocks change, while the list is being
  fetched, the phone fetches it again and never puts a block back from the older copy.
- **Retries.** Activation starts the settings, profile and history sync as before (settings
  first, so a new phone knows the account's trust before its queue meets a contact). Every
  reconnect starts them again, so a failed write or a missed event is settled. Settings sync is
  now one reusable round, `settingsRound`.
- **Offline sign-out.** On r2-lifecycle's order (keep the token, erase, then the server in the
  background), Sign Out first sends what the account lacks, for at most 3 s
  (`FixedChoices.messagesSignOutFlushWait`), so the erase never hangs. Whatever cannot go is kept
  beside the pending sign-out token in `signout-<id>.json`: settings operations, sealed history
  records, forget ids, and a sealed saved profile. No plaintext is kept besides conversation ids.
  The retry sends these with that session before it ends it. While anything is left, the server
  sign-out and the removal from the device list wait, so the session stays usable. A missing
  answer, or three conflicts in a row, keeps them for the next try.
- **Restored unread.** The conversations the history log touched wait in `history.recount` until
  `GET /v1/unread` answers, now or at a later connect. A failed read never counts old history as
  unread.
- **Read Receipts row.** It shows the value in force: Off on a new phone until the record is read,
  or until the person chooses on that phone (`settings.receipts-chosen`).
- **Late errors.** Every listed call passes the token it used. `handleSessionError` drops an
  answer for another session, except `upgrade_required`, which covers the whole build.
- **Fake server.** It now has blocks with `block` rows and a restore count, the `profile` event
  (with a switch to turn it off), per-account transport failures, and later group commits (until
  now it answered "exists"; round 2 §8).
- **Tests:** `aRenameReachesTheAccountsOtherPhones`, `namesAndGroupNamesKeepTheNewest`,
  `twoPhonesReactingAndEditingAtOnceAgree`, `blocksFollowTheServersList`,
  `failedWritesGoAgainOnReconnect`, `anOfflineSignOutKeepsWhatWasNotSent`,
  `restoredUnreadWaitsForTheReadPosition`, `theReadReceiptsRowShowsWhatIsInForce`,
  `aLateErrorFromAnOldSessionLeavesTheNewOne`, `aDeletedChatStaysGoneAfterAReinstall`. Each
  failed with its fix taken out. Go: `TestAccountProfileEvent`, and `restores` in the blocks
  flow.
- **Deploy overlap:** no migration. An older client ignores the `profile` event and the
  `restores` member. A newer client against an older server takes the union of blocks and reads
  the profile at each connect.

## People Nearby: hidden until it needs no Bluetooth usage string (2026-12-06)

The final iOS batch found that `NSBluetoothAlwaysUsageDescription` in `Plain/Info.plist` makes
WebKit turn off Plain's page scripts ("[In-App Browser Privacy] … used prohibited usage string").
Dark Pages, Reader, Hide Items, Translate, Summaries and Messages' post frames all stop. A bisect
over `messages` landed on the nearby-add merge, and the key alone causes it. The key is removed and
People Nearby is wired only when the key is present, so the row stays hidden and nothing calls
CoreBluetooth without its usage string. The code, server routes and tests stay. Next step is the
owner's call: move the transport to one with no prohibited string, or leave People Nearby out.

## Messages UI polish from the final iOS batch (2026-12-06, ui-polish lane)

- **The keyboard was counted twice in the sign-in.** A scroll trace on the iPhone 17 (17 and
  17-dark alike) showed the Passport sheet's scroll view shortened for the number pad (716 to 448
  pt) and also inset by the pad's whole height (302 pt). The form read 84 pt of room, judged that
  it did not fit, and SwiftUI's own scroll to the focused field put the code at the top of that
  phantom strip, so Continue with Apple went under the header. Timing decided whether that scroll
  landed, which is why it showed in dark on one run and light on another. The intro's Messages
  step had the same double count on the iPhone SE (104 pt read, about 350 real), which left Not
  Now half over the keys. Fix: the Passport sheet is a `KeyboardFittingSheet` (its content ends at
  the keyboard's top, and SwiftUI makes no room of its own), and the intro's steps view ends at the
  keyboard's top the same way (`keyboardLayoutGuide`, `safeAreaRegions = .container`). No other
  intro step has a field; a floating keyboard moves nothing.
- **Not Now is whole or under the keys; nothing is half under the header.** Where the whole form
  doesn't fit over the keyboard but the open field and everything under it do
  (`PassportFormFit.tailFits`), the field sits at the top of the room with all under it in view,
  Not Now included, and the controls over it go wholly out of view: the form makes the room for
  that scroll under itself (a whole room since ui-polish-2), since Continue with Apple was left half under the
  intro's dawn window (Codex design round). Otherwise (the accessibility sizes) the field sits at
  the top with its line and controls, and Not Now steps out of sight while the keyboard is up
  (its room kept, so nothing moves; Skip is the way out meanwhile).
- **The address on the code step wraps.** It is no longer a text field in that step: it is the
  address as text, a tap on it or Change goes back to the email, and at the accessibility sizes
  Change moves under it, so the whole address reads ("ana@exa…" at AX3).
- **Info opens tall in a short window.** Below 800 pt of window height (the iPhone SE, the Duo's
  two screens) Info opens at full height, and so it does at the accessibility text sizes (as Send in Plain); half held only the avatar
  (`FixedChoices.messagesInfoTallBelowHeight`).
- **New Group's Return creates.** With two or more people picked, Return on the name is Create;
  with fewer it closes the keyboard (owner's Return rule).
- **A row's swipe in the side pane is the row's.** On the Duo's inner screen a swipe toward the
  edge on a Messages row closed the whole pane instead of showing Pin and Read. The pane's swipe
  now ignores touches on a list's row. This was the "list goes missing" in capture 1 on duo-inner:
  an app bug, not a test fault. The later failure (a trailing swipe, a tap, then a leading swipe
  still closed the pane) was a test fault, found and closed by the ui-polish-2 lane (below).
- **Tests:** `KeyboardLayoutTests` (the sheet's top and field, the intro's Not Now),
  `KeyboardReturnTests.testNewGroupNameReturn`, `SidePaneTests.testARowsSwipeTowardTheEdgeKeepsThePane`,
  unit tests `returnOnTheGroupNameCreatesWithTwoPeople`, `infoOpensTallInAShortWindow` and
  `SidePaneSwipeTests`. The captures' message menu press is shared (`openOwnMessageMenu`): on a
  plain own message, clear of Jump to Latest, which had caught the press on the iPhone SE.
  `testComposerReturn` finds Ana as a tile or a row (rows at the accessibility sizes).
- **The Passport's privacy rows never wait for the blocked list.** Read Receipts and Notifications
  showed no value on the Duo's inner screen in dark (People Nearby captures) while light showed
  "Off" and "Not set up". Their values waited for `isLoaded`, which is set only after the blocked
  list, a server call, comes back; a slow call left both rows blank, and which capture hit it was
  timing. Each value now shows once its own read lands (`readReceiptsLoaded`,
  `notificationsLoaded`), and the Read Receipts switch waits only for its own value. Test:
  `privacyValuesNeverWaitForTheBlockedList`.

## Messages UI polish, round 2 (2026-12-06, ui-polish-2 lane)

- **The side pane closing in capture 1 was the test, and the seam closes over a row on purpose.**
  A diagnostic (every close path noted on the window) showed the divider closing the pane, not
  the pane's swipe. The capture's `list.tap()` landed on the swiped row's own Mute (the first row
  sits at the list's middle on the Duo's inner screen), so the row stayed swiped, its frame read
  150 pt to the leading side, and XCUITest's `swipeRight` from that frame began 5 pt inside the
  pane: on the divider's 44 pt strip, whose drag toward the edge closes the pane. The tests now
  put actions away with a tap on the row's own content, placed from the list's own corner
  (an offset from the app's corner missed the screen in landscape), and wait for the row to be
  back in place before the next swipe (`putRowActionsAway`; capture 1 asserts it). Past that step capture 1
  also needed Info's list scrolled on itself (a swipe on the app went sideways in landscape). Decision on the Codex minor (the pane's own swipe does
  nothing on a row): kept. On iPadOS a list row's sideways swipe is the row's (Mail, Messages),
  and a column closes from its divider, grabbed anywhere along it. Plain's seam strip runs the
  pane's whole height, rows included, so a drag from the row's leading edge toward the edge still
  closes the pane, as in Mail; the close button and More's Hide Side Pane remain. Tests:
  `SidePaneTests.testARowsSwipeTowardTheEdgeKeepsThePane` (the capture's order restored); the
  divider's drag to close is `SidePaneDividerTests`', and the diagnostic run showed the strip
  taking a drag over a row.
- **The composer is never wider than the conversation.** Past the menu in capture 1, Send sat at
  x 979 on the 950 pt inner screen: the composer's width matched the conversation only at
  priority 750, which a reply's quote or a card's caption on one long line (compression
  resistance 750) could beat, so the whole composer grew past the side pane's edge. A required
  cap at the conversation's width keeps it inside; the long line truncates.
- **Continue with Apple is never half under the header.** A scroll trace (Duo inner, SE at AX3)
  showed two causes: the room made under the form for the field-at-top scroll came from the
  field's measured top, which lags a part still arriving (the code), so the scroll stopped short
  (Apple 11 pt under the Duo's header); and at AX3 the scroll to the field's top landed short of
  it with the form taller than the room. Fixes: the room under the form is a whole room, so the
  field always reaches the top; and while a field is open and the form can't all be in view,
  Continue with Apple steps out of sight (opacity 0, no touches, out of VoiceOver; its room kept
  so nothing moves), as Not Now does, back with the keyboard down. Where the whole form fits
  (tall phones, the Duo's email step) it stays in view. The SE's code step, terms line included,
  scrolls Apple wholly away; the test now types digits and checks again.
- **The keyboard steps aside for a message's menu**, as in Messages: a press on a message while
  typing puts the keyboard down for the menu and brings it back when the menu closes, unless the
  action takes the field (Reply, Edit), opens something over the conversation, or leaves it
  (Open, Open on). On the Duo's inner screen the field no longer read as first responder once
  the menu showed, so the step is decided by the focus at the press; the return tries a few
  times while the menu's window may still hold the focus. Test: `MessageMenuKeyboardTests` (it
  fails without the change: "the keyboard goes down for the menu").
- **People Nearby's capture on the Duo's inner sheet**: a test fault. Asking whether the row was
  hittable while it had no frame yet failed the test ("Activation point invalid"), and a whole
  `swipeDown` passed the row to the Passport's top, so the collapse tap never came. The test reads
  the row's frame first, brings it back by short drags (down when it is out of the list's tree),
  taps it for certain and checks it collapsed.
- **New Group's capture** swiped a people row that could be out of the list's tree (iPhone SE):
  it swipes a row in view, else the sheet's middle.
- **Sign-in's code step keeps the address** it went to over the code where both and all under them
  fit (the iPhone SE); elsewhere the code goes to the top.
- **The Edit shot has a message that offers Edit**: Run club's last message is the user's and ten
  minutes old in the made-up data (`MessagesFixtures`), and `testKeyboard5Chat` takes Edit there.
- **Test faults from the ui-polish lane's last commits**: the intro's Not Now test waited for Not
  Now, which is out of the accessibility tree at the accessibility sizes; it waits for the code.

## People Nearby: Wi-Fi with Bonjour, not Bluetooth (2026-12-06, nearby-mpc lane)

The owner chose to rebuild the transport without Bluetooth rather than leave People Nearby out
(entry above). Research: `docs/research/nearby.md`.

- **Network.framework Bonjour, not Multipeer Connectivity.** The iOS 27 SDK deprecates every
  Multipeer class ("Use Network Framework instead"), and TN3151 says to avoid it in new code.
  `NWListener` advertises `_plain-nearby._tcp` under the token, and `NWBrowser` finds it. Both use
  `includePeerToPeer`, so two phones meet on a shared Wi-Fi network or on Apple's peer-to-peer
  Wi-Fi. Wi-Fi Aware needs pairing first; Nearby Interaction needs a token exchanged first.
- **Info.plist:** `NSBonjourServices` lists `_plain-nearby._tcp`. The Local Network string now
  names People Nearby, since its prompt shows that string. Neither is on WebKit's prohibited
  list (`DefaultWebBrowserChecks.mm`, main c489f044eb). The Bluetooth key stays out for good.
  Proven on iPhone 17 (simulator, m6desk) before building: with the new keys, Dark Pages tests
  and the post-frame captures (frame-*) passed and the log had no "prohibited usage string" line
  among 42,062 WebKit lines. The same app with the Bluetooth key added logged it at once.
- **Wired on the transport, not a key:** the row shows when `BonjourNearbyTransport.isAvailable`
  (the Local Network string and the service listed), so Release ships it visible and working,
  never dormant (guideline 2.5.19, store-ready B7). CoreBluetooth and its transport are deleted.
  A Release build for iOS (macdesk, 2026-12-06) links no CoreBluetooth in the app or any
  extension, with no `CBCentralManager`, `CBPeripheralManager` or `CBUUID` symbol (`otool -L`,
  `nm -m`), so upload validation can't ask for a Bluetooth string (ITMS-90683, store-ready B4).
- **Privacy manifest:** the transport's required-reason APIs are UserDefaults (the "asked" mark,
  CA92.1) and `systemUptime` (check timing, 35F9.1). store-ready's `Plain/PrivacyInfo.xcprivacy`
  already declares both.
- **Permission:** iOS can't say whether Local Network is allowed (TN3179). The explanation shows
  until the person has continued once (a UserDefaults mark). A refusal comes from the browser
  (`kDNSServiceErr_PolicyDenied`) as "Local Network is off for Plain." with Open Settings. The
  Bluetooth-only "restricted" state is gone.
- **Presence by answer, not signal.** Bonjour has no RSSI and keeps a phone that walked off for
  minutes, so a found phone counts as heard only when it answers a bare TCP handshake, every
  10 s, at most 4 at once, 5 s timeout, at most 64 phones followed. Its listener closes every
  connection unread. The −82 dBm floor, the scan duty cycle and the GATT read are gone. Advertising
  keeps peer-to-peer Wi-Fi up anyway, so pausing the browser would save little.
- **"Nearby" widens to one network.** On a shared Wi-Fi network anyone with the view open shows,
  even across a big office. Mutual presence, sign-in, blocks and rate limits still hold. The
  device test plan checks range.
- **Privacy on the air:** the instance name is the token; no TXT record and no Multipeer display
  name. Each token gets a fresh listener, so a fresh port. The phone's Bonjour host record and
  addresses still tie successive tokens together for someone listening while the view is open.
  Rotation limits what the server will name, not on-air linking; the Bluetooth build had the same
  limit. The device plan records what the host record shows.
- **Bounded against a flood** (Codex privacy round): the browser's list is read at most once a
  second, at most 128 new names per read. Phones that answered lately are checked first, then
  newcomers; one that missed 3 checks in a row is checked every 60 s and gives up its place first
  when 64 are followed. The listener takes 16 connections a second (`newConnectionLimit`, topped
  up each second). Values in `FixedChoices+Nearby.swift`.
- **Own names are never heard:** the browser also finds this phone's service, and a rotated name
  can linger, so the transport skips its last 8 names, kept across sessions. Without that, a
  phone could resolve its own old token (the server excludes the caller, so it would not list
  itself, but it would spend a request).

## App Store readiness: privacy manifests, the policy and terms pages, terms at sign-in (2026-12-06, store-ready lane)

An audit of `messages` against Apple's current rules (`docs/app-store-readiness.md` has every
item, its status and its source). What changed in code:

- **Privacy manifests.** No target had a `PrivacyInfo.xcprivacy`, and App Store Connect has
  refused uploads that use required-reason APIs without one since 2024-05-01. The app and each
  extension now have one (each extension is its own executable, so the app's does not cover it).
  Reasons, from what the linked code calls: UserDefaults `CA92.1` everywhere; file timestamps
  `C617.1` (app, Notifications, Share) and `3B52.1` (the app's import reads a picked file's size);
  system boot time `35F9.1` (the app: the intro music's clock, Nearby's timers). No disk space or
  keyboard APIs. `PrivacyManifestTests` reads each target's sources and fails when a call has no
  reason. The app's manifest also lists the collected data types, the same table as the App
  Store privacy answers.
- **`/privacy` and `/terms`.** Both 404'd, so the App Store privacy policy URL had nothing behind
  it and moderation §3's "published at plainbrowser.com/terms" was not true. The server's web
  host now serves `docs/privacy.md` and the new `docs/terms.md`, rendered from a small Markdown
  subset at start (`server/internal/web/legal.go`). The server keeps copies next to the code
  (`go:embed` cannot reach `docs/`); `TestLegalCopies` fails when a copy drifts. They go live
  with the next server deploy (the Cloudflare Worker already passes every path but `/` and
  `/a/*` to Railway).
- **The policy** now names who else handles data (Railway, Cloudflare, Resend, Apple), says Plain
  is not for children under 13, how to ask about or delete your data, and where to write
  (guideline 5.1.1(i) asks for the third parties and the deletion path). The contact is the
  support page's address, not GitHub issues.
- **Terms of use** (`docs/terms.md`): moderation §3's ten rules, "Plain does not tolerate
  objectionable content or abusive users", report and block, the 24-hour promise, the license,
  the minimum age (13) and contact. A draft for the lawyer's read (moderation §14).
- **Agreeing to the terms (guideline 1.2).** Under the sign-in buttons, on the Passport's sheet
  and in the intro's Messages step: "By continuing, you agree to the Terms of Use and Privacy
  Policy.", the two names links to the build's own web host. Every account is made through that
  form, so nobody posts in Messages or Site Comments without having seen it. Chosen over a
  checkbox: one line, no extra step, and the standard wording App Review accepts.
- **Settings > About** links Privacy Policy, Terms of Use and Support (5.1.1(i): the policy
  inside the app; 1.2: contact one tap away).
- **Export compliance.** `ITSAppUsesNonExemptEncryption` stays `NO`: Messages and iCloud sync
  encrypt only with Apple's operating system (CryptoKit, Security), which Apple's table lists as
  "No documentation required in App Store Connect". A crypto library of our own would change it.
- **Review round (Codex, 1 round).** Accepted: Photos or Videos and Product Interaction are
  declared (a report carries a card's picture; likes, read positions and limit counters are
  kept), Contacts is a plain Yes, the policy says reported messages are readable on the server,
  the permissions line names the code scanner and dictation, the terms bar explicit content in
  public comments (rule 11), and dormant People Nearby is a blocker under 2.5.19, not a watch
  item. Left: the terms line's links are found by their English names (Plain ships English only).

## Site Comments: the word filter seeded, and matched by whole words (2026-12-06, word-filter lane)

Closes App Store readiness B5 (guideline 1.2 asks for "a method for filtering objectionable
material from being posted"); the owner chose a standard open list, trimmed (2026-12-06). This
replaces "The word filter ships empty." above.

- **Source:** "List of Dirty, Naughty, Obscene, and Otherwise Bad Words" (LDNOOBW,
  github.com/LDNOOBW), the `en` and `es` files at commit 5faf2ba4, fetched 2026-12-06.
  (c) 2012-2020 Shutterstock, Inc., CC-BY-4.0, which is compatible with AGPL-3.0-only. The
  attribution is in `server/internal/comments/NOTICE.txt` and the list's header. It is data
  embedded in the server binary; nothing from the source runs.
- **Trimmed, 467 distinct entries to 249.** Kept: slurs, hate terms, sexually explicit terms and
  strong profanity. Dropped: every entry with a common innocent meaning or use (anatomy and
  medical terms, names, places, brands and titles, everyday English and Spanish words, mild
  profanity, crime and news vocabulary people discuss, phrases that occur in ordinary
  sentences). Where a slur also has a common innocent use (a cat breed, a Latin phrase, a
  surname), the innocent use won; reports do the rest. Kept sorted and deduplicated; a test
  checks both.
- **Whole words, not substrings.** The old matcher looked for an entry anywhere in the body with
  spaces and punctuation removed, so a seeded list would have refused "Scunthorpe", "classic",
  "assistant" and the Spanish "computadora". Now body and entries are folded the same way
  (NFKD, lowercase, accents dropped; marks, invisible format characters such as a zero-width
  space, and the other default-ignorable characters such as the Hangul fillers, which count as
  letters, removed without splitting a word) and split at every other non-letter, non-digit. A
  one-word entry matches an equal word or its plural (+s; +es only after n, r, l, d, z, s, x, ch,
  sh, so "spices" passes); a phrase matches its words in a row or run together as one word. A run
  of 2 or more one-character words is joined, so dotted or spaced letters read as the word they
  spell, and any stretch inside such a run counts too, so a stray "a" before them cannot hide them
  (stretches capped at the longest entry, so the work stays linear). A refusal is still `422 blocked_text` ("This comment can't be posted.").
- **Not matched, on purpose:** digits or symbols for letters ("sh1t") and repeated letters
  ("fuuuck"). Both refuse ordinary text when folded (numbers, "book", "llama"); reports, holds and
  bans cover them. The filter is a floor, not a judge.
- **Review:** one Codex round on the matcher found two evasions, both fixed with tests: a
  one-letter word next to dotted letters, and a Hangul filler appended to a word.
- **Changing the list:** edit `blocked-words.txt` and deploy; `TestBlockedWordsFileLoads` pins
  the count, so update it with the list.

## Messages' intro steps ship in TestFlight (2026-12-06, release-verify)

The owner approved the Messages TestFlight release on 2026-12-06. `FixedChoices.updateIntroMessagesShips`
had kept the update intro and onboarding's Messages step to Plain Dev, "and the flag flips with" the
owner's approval of the chat design (lead, 2026-12-05). Left as it was, the TestFlight build would
show updaters no Messages intro and new users no Messages step. Now `true` in every build.
- An isolated test run still gets onboarding's Messages step only with `-PlainIntroMessages`
  (Debug), so the intro's walk-throughs (`IntroTests`) keep their fixed steps, as the
  default-browser step needs its own argument there.
- Test: `UpdateIntrosHistoryTests.messagesShipsInEveryBuild` (fails under the old value: `swift
  test` runs without the `.dev` id) and `onboardingOffersMessagesOutsideTestRuns` (iOS).

## Passport from the browser plays no music (2026-12-06, release-verify)

The owner's rule (2026-12-05, "keep to intros, not any other screen"; decisions, "Remove lobby
music") gives Passport's sign-up music only when an intro leads there. `PassportHost` still started
a sign-up run once per launch for any signed-out sheet: from the page sheet's Messages chip, the
Messages list, a link. Since the intros run Passport's flow in place on their Messages step, no
intro opens that sheet, so the sheet now has no music and no glyph (`PassportFlow.hasMusic`).
`PassportSoundtrack` and `FixedChoices.passportMusicOncePerLaunch` went with it. Found by the
release check: the update path's Messages entry showed the music glyph in Passport's header.

## Add Friends: one screen for every way to add someone (2026-12-07, add-friends-ux lane)

- **Owner (2026-12-07), after the TestFlight build:** "the adding friends is a bit cumbersome…
  that whole adding friends part is a bit confusing", and People Nearby "more present". Audit,
  research and proposal: `docs/research/add-friends-redesign.md`; mockups
  `docs/research/add-friends-mockups.html`. Approved as proposed, with three choices: Add stays in
  place ("Requested" with Message, no jump into the chat); the word is "Username" on screen
  (`handle` in code); the Messages header has Add Friends and New Message leading and the user's
  own picture (the Passport) trailing.
- **One screen, opened the same way from everywhere** (`FeatureUI/AddFriends/`): the Username
  field, its result row, Friend Requests, Nearby, In Person, Requested. It is the Passport sheet's
  first screen when a Messages control opens it (`PassportCoordinator.root`), pushed from the
  Passport's single Add Friends row. Folded into it: the Passport's Scan a Code, Share My Link, Add
  a Friend, Requests and People Nearby rows, the Add a Friend screen, the Requests screen and the
  typed-handle found card. Invite a Friend went: the link's page already offers Get Plain.
- **Answered in the row, kept until the screen closes:** no timed removal, which would race a tap
  and move VoiceOver's focus (Codex design round 1).
- **Search budget:** exact usernames only (no directory of people). Automatic lookups after a 1 s
  pause on 3+ characters, at most 10 per screen (`FixedChoices.addFriendsAutoLookups`); Return
  always looks up; answers are cached for the screen. The server's 60-an-hour limit stays.
- **The person card replaces the found card** for scans and links: no title, no seal. A scan still
  pins `verified`. A code that doesn't match offers Scan Again, never Add. A key change shows only
  in the conversation, except a scan that matched the new key (Check Code's path), which keeps
  Accept.
- **An Add sends one hidden message.** The server makes a DM a request only with its first message
  bundle (api §8), so an Add with nothing sent reached no one (proved by the live test
  `anAddWithNoMessageIsARequest`, which failed before). The Add now sends a `met` with a fresh
  number no phone shows (protocol §9: renders as nothing, never notifies, grants no trust; a scan
  sends its code's number as before), and a DM the Add created fresh lists at once as a request this
  account sent (`createDM(asksFirst:)`; every way to accept needs that DM, whose id is fixed).
  The request's one message is spent, so a typed "hi" waits for the accept, as after a scan.
- **An online phone saw an Add as an empty conversation.** The server lists a DM's members as
  accepted until the first message (api §8); a phone that read the DM's commit before the `met`
  listed it as accepted, and a later request row never makes an accepted conversation a request.
  Now a request row does move a DM the other side made that this account never answered (no
  message of its own, its contact not accepted): nothing of the account's own is hidden by it
  (`neverAnswered`). The same race hit any first message to an online phone (the live test
  `twoAccountsTalk` failed on `messages` before). Replying in a DM request accepts it on the
  device too, as the server does with that bundle.
- **The server makes a new DM a request at its creation** (lead, 2026-12-07: "Add with no message,
  or the DM's arrival, must always surface as a request until accepted"). A phone that read the
  DM before the first message listed the creator as a friend, and the engine never turns a stored
  conversation back into a request; the engine alone could not tell "accepted" from "no message
  yet" (a second device of an account that accepted reads the same state). So
  `POST …/commits` for a DM create puts the other member in `request` (generation 1, counted
  against the creator's new-request limit, refused with `rate_limited` at the 21st of a day) unless
  it accepted the creator before; the first message is the request's one message. Flow tests:
  `TestDMRequests`, `TestRequestAndGroupLimits`. The engine's request-row rule stays as a backstop
  for a server without this change. Needs the server deployed with the app.
- **People Nearby moves into Add Friends** as a section, driven straight by `NearbySession`: off
  until Turn On (once; kept in `plain.addFriends.nearbyOff`), then on whenever Add Friends is on top
  and Plain in front, paused under a sheet over it (a person card, the scanner). The transport,
  server and session are the nearby-v2 lane's; its live adds and accepts plug into the rows.
- **Requested people can be invited to a group** (`MessagesUIModel.requested`): the group invite
  reaches them as a request (api §8), and the engine already holds their pin from the Add.
- **Site Comments:** "Add @leo" (Add Friends with Leo found) or "Message @leo" for a friend, in the
  comment's menu, signed in.
- **The `/@username` page** says "Message @abe on Plain." and "Have Plain? Open it. New here? Get
  it, then come back to this page." It never claims the person "wants" anything: a link can be
  forwarded.
## Messages: profile photos (2026-12-07, profile-photo lane)

The owner asked for profile pictures ("there isn't a way to add a picture now"). The photo was
hidden (M26) because friends never received it. Now they do, end to end encrypted, and the picker
is back (`FixedChoices.profilePhotoToFriends` on; the screen is "Name and Photo" again).

- **Setting it.** The profile screen's avatar and its "Add Photo" / "Change Photo" button open one
  menu: Choose Photo (the system's out-of-process picker: no permission, and no Photos usage
  string, which WebKit would treat as prohibited and turn page scripts off), Take Photo (the
  system camera, front first; `NSCameraUsageDescription` is not on WebKit's list, checked against
  `DefaultWebBrowserChecks.mm` on main, 2026-12-07; its string now names the profile photo), and
  Remove Photo. A photo opens in a crop circle (move and pinch, as Contacts does; the circle is
  always covered, zoom up to 4x). The kept square is 320 px JPEG within 64 KiB (the quality steps
  down until it fits). Decoding, cropping and encoding run off the main thread. The square is
  drawn anew and written with no metadata, so the location and camera data a picked photo carries
  (the picker says "Location Included") never leave the phone.
- **Wording (Codex design round):** "Change Photo" once there is one (the menu replaces or
  removes; it does not adjust), and the footer "Friends see your name and photo." The crop keeps
  iOS's own "Move and Scale".
- **Your own phones** get it through the account's sealed profile (ProfileSeal, protocol §9A),
  which already carried the photo. Only the phone where the person saved it tells conversations;
  the account's other phones show it (one upload per conversation, not one per phone).
- **Friends** get it with the `profile` message (protocol §9): the photo is a sealed attachment
  of that conversation (fresh key, ChaCha20-Poly1305 chunks, the card-picture path and bucket,
  kind `image`); the body carries its ref. `no_avatar: true` says the photo was removed; a profile
  without either says nothing about it (one sent before its photo could go, or by an older build),
  and friends keep what they show. The newest word wins by the envelope's server time, as names do.
- **Simplest design that outlives the server's 30 days: friends keep it, senders re-upload.** A
  friend fetches the photo once, keeps it (an attachment row of kind 3, `contact.avatar_attachment_id`;
  the shown photo stays until a newer one has arrived) and never needs the server's copy again.
  A sender keeps, per conversation, the ref it sent, the photo's hash and the server's deletion
  time. A profile sent again (a new member, a friend's new phone, M25) reuses that ref while it
  has 7 days left (`messagesProfilePhotoMargin`) and uploads a fresh copy otherwise. A connect, at
  most every 6 hours (`messagesProfilePhotoCheck`), sends the photo again to conversations whose
  ref is inside the margin, so a ref read later (a friend's phone back from weeks away, the history
  log) still finds a file. No server change and no per-account budget: the server's lifetime and
  quotas stay as they are. Rejected: a per-account photo the server keeps (a new endpoint and
  table, an authorization model for "who may read my photo" that conversations already give).
- **A request** refuses attachments (`request_pending`): the name goes alone (`profile_sent` 2,
  "photo owed"), and the photo follows the first message from the other side, or the next check.
  So a stranger's request shows an initial, never an unsolicited picture.
- **New members** of a group get every member's name and photo: a commit that adds people makes
  each member's phones send their profile to the group again (the ref already sent, when it is
  still good).
- **Shown everywhere from one place.** `ProfilePhotos` (Messages) holds the photo file per
  account, the user's own included; the engine publishes it with the lists. `ChatAvatarView` (the
  list, the chat header, members, the people picker) and `PassportAvatar` (the Passport, requests,
  People Nearby, Add Friends, scanned codes) look there by account, so a row that knows only an
  account shows the photo. Their APIs did not change (the add-friends lane uses them). Pictures
  decode off the main thread once per photo and size (`AvatarImages`, 120 kept), and a photo that
  arrives while an avatar shows fades in. Without a photo: the initial on the person's wash, as
  before. People not yet friends (Nearby, a found handle) have no photo here: none was sent.
- **Notifications** show the friend's photo as the sender's picture: a copy of at most 64 KiB in
  the App Group named by its SHA-256 (protocol §14), named in the trust snapshot; it leaves when
  the photo is removed, and Sign Out deletes the folder.
- **Privacy.** The server sees an attachment's size (to the byte) and when it was uploaded, as for
  card pictures; never the photo or which profile it belongs to.
- **Tests:** `ProfilePhotoTests` (fake server with attachments): a photo reaches a friend, the
  friend's later phone and the sender's own second phone; change and remove; a member added after
  the server's copy is gone; the re-upload before expiry; a request's refusal; the snapshot and
  App Group copy. The fake server gained attachments (reserve, upload, finalize, download, expiry).

## People Nearby, second build: why it found nobody, and finding people without Local Network (2026-12-07, nearby-v2 lane)

The owner's first real test (two iPhones, TestFlight 2612062316, one home Wi-Fi) stayed on
"Looking…" forever. Evidence and design: `docs/research/nearby.md`, "The owner's test" and the
sections after it; wire §8A.

- **Cause.** Production's log shows both phones published (`PUT /v1/nearby` 200, 43 s together
  on the view, both fresh installs) and **never asked `resolve`**, so neither heard the other.
  Two simulators on the same code found each other in a second. The difference is Local Network
  privacy, which the simulator lacks: iOS may refuse Bonjour while its first alert is still up
  (TN3179), and the first build never made a refused browser or listener again. The most likely
  cause, not seen on a phone yet: the device plan's step 1 checks it on a fresh install.
- **Fixes.** Advertise only after the browser is ready (Local Network proven allowed); remake a
  refused browser every 2 s and a failed, refused or unregistered listener; after 20 s with
  nobody, say "No one nearby yet." with what to try instead of a pulse that never ends. The
  transport now runs on small protocols over Network.framework (`BonjourStack`), so these rules
  are tested against scripted parts; each test fails without its fix.
- **Matched by network, no permission.** On Wi-Fi or wired (never cellular), the app asks
  `POST /v1/nearby/around` with its live id; the server answers the other live rows that asked
  from the same network (IPv4 address or IPv6 /64) in the last 15 s. The row keeps an HMAC of the
  network under the rate key, never the address, and forgets it when the row ends or expires.
  Those people show by handle (their card needs their token). Chosen over doing nothing on a
  refusal: it costs no prompt and no data the server did not already see. Migration 0023 adds
  two nullable columns, safe during the deploy overlap; an older server's 404 stops the asks.
- **Location: evaluated, not built.** A server match on coarse location would cover people on
  different networks whose phones can't reach each other over peer-to-peer Wi-Fi, a small gap.
  It costs a second prompt, the account's whereabouts at the server while the view is open, and
  strangers in a dense city; Telegram removed its People Nearby in 2024 after abuse. Revisit only
  if the device plan shows two phones on different networks don't meet.
- **Live adds.** Add sends `met` with the person's meet code (from their published id); their
  phone shows "Wants to add you" with Accept while People Nearby is shown. Add on someone who
  already added you accepts, so two people who both tap Add are friends. The adder sees Friends
  when `request_accepted` arrives (`MessagesService.accepts`). Never "verified".
- **One API for any screen** (`PassportNearby`: `setShown`, `relation`, `incoming`, `add`,
  `accept`, `open`; `NearbySession`: `phase`, `people`, `isQuiet`, `onLocalNetwork`), so the
  add-friends redesign (`add-friends-ux` lane) can put People Nearby on Add a Friend and a
  presence line on the Passport without touching the transport. The Passport's drop-down stays
  as it was, with the new row states.
- **Codex privacy round** (all taken): one public address is not one network (CGNAT, VPN exits),
  so `around` also needs the phone's hash of its local subnet; a trigger forgets the network
  whenever any build ends a row; `met` counts only in the DM between the two; live adds show
  only while shown and only from someone found nearby (the server can compute a meet code);
  "Friends" only once the server says they accepted; the browser's list is read once a second,
  not on every change.
- **A Messages race found on the way:** a DM reaches the other phone before its first message
  makes it a request at the server, and a stored conversation never turns back into a request,
  so the other phone lists the person as a friend and never shows a request. People Nearby asks
  the server before offering Accept; the Messages list itself is not changed here (reported to
  the lead).
- **Two-simulator test**, `scripts/nearby-pair.sh`: two fresh dev accounts find each other, add
  and accept. Debug only (the test sign-in is Debug only).

## The update intro shows on the first cold launch after an update (owner, 2026-12-07)

The owner updated TestFlight build 2612062316 and never saw the Messages update intro: the "calm
startup" rule deferred it whenever the launch reopened the last tab (away under 4 hours), and on
any touch, typing or late splash. Owner: it must show on the first cold launch after an update,
even when Plain reopens the last tab. Now (`docs/research/update-intro.md` §3.1, §3.4):
- **Every opening.** `UpdateIntroRules.mightShow` no longer reads the opening screen: `.search`,
  `.searchOverLastTab` and `.lastTab` all take the hold. Over the last tab the restored page
  waits behind the intro; closing it gives the page back exactly as it was, the bar resting and no
  keyboard (focus is restored only to an untouched launch search).
- **Still never:** over a link, widget, shortcut, Spotlight, Handoff, import or new-window launch;
  after onboarding in the same launch; when the check says `notNeeded`; a second time. A launch
  where it can't show (a link, offline, the Keychain locked, the app left during the splash)
  defers it to the next cold launch, whatever that one opens to.
- **The splash's endings.** Every ending shows it but `.left` (the app left the foreground).
  `.skipped`: the splash keeps the touch that ends it, so that touch acts on nothing and never
  stops the intro. `.missed` (pictures late, no splash): it shows once the check answers.
- **What stops it: something the person started.** Typing or any hardware key during the
  splash (a typed search, a key command: `BrowserWindow.hasBeenPressed`); a tapped link or form
  (`WebViewPool.tappedNavigations`); a changed launch screen (the search closed or typed into, the
  bar opened, another tab than the restore showed, a sheet, the gallery:
  `BrowserViewController.isOnUntouchedLaunchScreen`). A second touch during the splash's 0.12 s
  fade (a double tap) is judged once every finger is up and 0.3 s later
  (`FixedChoices.updateIntroTouchSettle`, time for a tapped link's load to start), so a tap on
  nothing or a scroll still shows it. Codex's review rejected a first draft that deferred on any
  touch that reached the app: stricter than the owner's "unless the touch started something".
- **Leaving ends it.** The owner scene resigning active or going to the background while the
  attempt is pending (also after its splash, while it waits for the check or a lifted finger)
  defers it to the next cold launch (`UpdateIntroAttempt.sceneLeft`). A missed splash's ending
  reaches the attempt only once the scene is active.
- **A late check is waited for**, at most `FixedChoices.updateIntroCheckWait` (1 s): a `missed`
  splash always ends before the check starts. Past it: `late`, next cold launch.
- **Accepted limit, narrower:** someone whose every cold launch comes from a link never sees it.

## Messages: photos, videos and files; Undo Send for 2 minutes (media-send, owner 2026-12-07)

Owner: "there's no way to send images or files or videos right? we should have this as well as
reactions, reply, unsend within a certain amount of time, and edit sent messages within the same
unsent available time frame or however iMessage does this."

- **Windows, as in iMessage.** Undo Send for 2 minutes (was 24 hours); Edit for 15 minutes, up to 5
  times, with "Edited" opening the earlier versions (unchanged rules, made visible). The sender's
  window and the recipient's are separate rules (protocol §9 `unsend`): a sender offers and sends
  an unsend only within 2 minutes (`MessagesRules.unsendWindowMs`); a recipient still applies one
  within 24 hours (`unsendAcceptWindowMs`). Why not 2 minutes on both sides: builds before this one
  offer Unsend for 24 hours, and a recipient that dropped their unsends would leave the words on
  the friend's phone while the sender's phone says they are gone. A modified client could unsend
  its own message for up to a day, as every build could before. The interface reads the same values
  from `FixedChoices.messagesUnsendWindow`/`messagesEditWindow`, which a test keeps equal.
  One exception: a message the server never confirmed (still going up, or "Not Delivered"
  though it may have arrived, review N5) can be taken back for the recipient's 24 hours, so a
  send that may have reached someone is never stuck there.
- **Captions are editable** (a `media` or `file` message's `text`, protocol §9 `edit`), only where
  one was sent: the edit body cannot clear text, and adding text later is a new message.
- **Files are a new kind, `file`, not a new `media` type.** An older build refuses a `media` body
  whose item has a type it doesn't know (the whole message `malformed`, "Couldn't be verified");
  an unknown kind is stored and shown as "This message needs a newer version of Plain." So a file
  degrades to the update line, never to an error. One file a message, as iMessage does.
- **The server learns no types.** Photos reserve in the `image` size class, videos and files in
  `video` (100 MiB). No server change and no migration: the Go service is untouched.
- **What is sent.** Photos: downscaled to 2,048 px on the long side, re-encoded as JPEG at 0.82
  (PNG only for a PNG with transparency), which drops the location and every other tag. Videos:
  H.264 MP4 at 720p, then 540p and 480p until under 100 MiB, metadata filtered for sharing; one that
  can't fit fails with "Not Delivered". Files: as they are, up to 100 MiB, refused at the pick past it.
- **Received files are stored under an extension from their type, never their name**, and types a
  viewer would run as a page (HTML, XML, SVG, scripts) are stored as text, so a name or type can't
  make Quick Look render active content.
- **Loading.** Photos and videos up to 25 MiB load on arrival after their batch commits; larger
  videos and files on a tap (storage S12.3, built note). Not before the acknowledgement: a message
  is never held back by its picture. Safe because the commit writes each attachment's ref as a
  `remote` row first (storage S6.4, 2026-12-08 below).
- **Permissions.** Photos come from the system picker, which needs no photo library access;
  `NSPhotoLibraryUsageDescription` stays out for good (WebKit's prohibited list). Save to Photos is
  add-only (`NSPhotoLibraryAddUsageDescription`, not on the list, checked against WebKit main
  2026-12-07). The camera and microphone strings, which websites already use, now also name
  Messages' photos and videos.
- **Codex security round (2026-12-07), 4 blocking and 4 should-fix, all fixed:** downloads stream
  through a bounded writer (a byte past the ref's sealed size is never written; a longer length
  header is refused before the body); upload and download writes name their row by its file name
  or server id too, since SQLite reuses a deleted row's number; a send's rows are written before
  the picked files are copied, so Undo Send or a delete during the copy finds it and the order
  holds; files of rows that go are queued by a trigger (`file_removal`) and removed right after
  the commit, whatever their age, and again after a crash (S12.5); a message whose items are all
  up but whose body was never written is picked up again; rows left mid-transfer by a dead process
  reset at the next start; a message's items share one retry time; an edit that reaches a copy
  still on its way keeps the copy's photos and changes only its caption. Round 2 checked those fixes and
  found 2 blocking and 1 should-fix, fixed the same day: copies of a send deleted during its copy
  are removed at once; every failure write names its message by client id too; a load that used
  up its retries waits for a tap instead of retrying on every reconnect. Reviewed again on
  2026-12-07 (media-polish, round 3, below).

## Messages media: the real path, notification pictures, the lifted menu (media-polish, 2026-12-07)

- **Live round trip on the real bucket.** `LiveMediaTests` sends between two fresh accounts on the
  dev server (its R2 bucket): 1 photo and 10 photos, a real 1080p video made with AVAssetWriter
  and prepared as the app does (720p H.264), a file, a caption edit, a reaction and a reply on a
  photo, and an Undo Send of a photo; every attachment opens on the receiver to the sender's
  prepared bytes, byte for byte, and the unsent photo's files go on both phones. It also fetches
  the photo as the notification extension does. The local server can't run it: its in-memory
  bucket hands out `memory://` URLs, so the test needs `PLAIN_MESSAGES_TEST_BUCKET=1` beside the
  URL and secret. Run it on a test Mac with the dev secret from the Keychain, never printed.
  Nothing broke on the real path.
- **The lifted message's neighbours blur.** The system moves a lifted message to make room for its
  menu, often over the message below (a photo's caption over a file bubble). Behind the lift the
  conversation now blurs (`systemUltraThinMaterial`, inside the system's own lift and drop
  animations), as in Messages. No new motion value: the system's menu keeps its own motion
  (ui-motion: system controls).
- **The single photo's menu: the test, not the app.** After the grid and the viewer the
  capture's list stops at a different place each run; in the missed run the photo's row was half
  under the header, and the press at the row's middle landed on the header (a diagnosis run: the
  same press failed with the row at y = -90 and opened the menu once the row was in view; every
  press on the picture opened it). The capture now presses the visible part of the picture once
  the list is still, and fails if Save is missing from the menu.
- **Notifications for photos and files.** Bodies: "Photo", "3 Photos", "Video", "2 Photos, 1
  Video", a file's name (it was "📎 name", against §8's no-emoji rule), or the caption's first
  line. The first photo of a `media` message becomes the row's picture: the extension fetches it
  as the app does, checks length and SHA-256, opens it chunk by chunk to a file and gives iOS a
  JPEG of at most 1,024 px from ImageIO's thumbnail path. Only up to 4 MiB sealed, a picture
  header of at most 4,096 px, 8 s, not on Low Data Mode and not with Show Previews: Never; else
  text only. Videos and files are text only: a video's frame needs the whole file. Values in
  `NotificationChoices`.
- **Codex security round 3 (the round-2 fixes and this lane), 1 blocking and 3 should-fix, all
  fixed:** the extension judges the plan again after the picture's wait (a sign-out, a block or a
  chat that went meanwhile shows the generic row and drops the picture); only pictures whose header
  is a JPEG, PNG or HEIC of at most 4,096 px reach the decoder; picture files that fail to attach
  are removed, and a killed extension's files go at the next push (`plain-pictures`, older than
  2 minutes); a `file_removal` record stays until its file is really gone and no send's copy can
  still write it, so a delete during a copy followed by a crash leaves nothing behind. A second
  look (round 3b) tightened three: the picture's wait is judged against the session the push was
  opened under (account, device, generation), the extension sweeps its leftovers on every push,
  and a send counts as copying from before its rows exist; a record goes only on a removal or
  ENOENT.
- **Capture fixes.** The strip walk can wait (`-PlainMediaWalkLead`) and slows the window only once
  it starts, so a slow runner (an open Duo under Device Hub took 90 s to its first query) never
  misses it; the grid strip now records the stack opening. On an open Duo the strips are the app's
  window (the main screen is the dark outer one). The grid strip showed the pile's tiles blank for
  the first frames of the opening: a tile made for the grid had no layout yet, so its picture grew
  from a zero frame inside the spring; the tile is laid out at the pile first. The bottom-right
  tile's colour change in that strip is the fixtures' stand-in (drawn from another seed than its
  photo), not the app.
- **Media scroll test, no budget.** `perf/budgets.json` holds device budgets; with no device this
  lane, the number is noted in `MessagesMediaPerfTests` (simulator: 2.573 s for the two flicks,
  RSD 0.5%; the hitch metric reports nothing on a simulator). It gets a budget at the device pass.

## The App Store listing (2026-12-07, store-listing lane)

The listing for 1.0 is set through the App Store Connect API; `docs/app-store-submission.md` has
every value and the owner's checklist.

- **Name "Plain: Web Browser".** "Plain" and "Plain Browser" belong to other accounts. The Home
  Screen name stays "Plain". Owner may pick "Plain Web Browser" or "Plain – Web Browser" instead.
- **Utilities, then Productivity:** where the other browsers sit; Messages is a part of Plain, not
  its category.
- **Manual release:** an approval never publishes by itself; the owner presses Release.
- **Every storefront but China mainland**, which needs an ICP filing number Plain doesn't have.
- **Screenshots are real captures, framed:** `scripts/store-shots.sh` (StoreShotsTests on
  `plain-store-*` simulators, then `scripts/store-frame.swift`: Paper, a New York headline with one
  word on the Coral underline, the capture with the display's corners). The pages are made-up
  sites of our own (`scripts/store-site`, `*.example`, own text and drawn pictures) served through
  a Debug-only HTTP CONNECT proxy (`-PlainDemoProxy`, isolated runs only) with a root certificate
  trusted by the capture simulator alone, so the field shows a host on a secure page; never
  third-party sites. Not plainbrowser.com: its home page names another platform (App Review
  2.3.10). Messages shows the `store` world (made-up friends, no link cards, which show other
  companies' names).
- **Copy says only what the code does:** "known" ads and trackers, private site data cleared with
  the last private tab, the lock only with a passcode, a report shares messages with Plain.
## Send in Plain: a grid of people (owner, 2026-12-07)

Owner: "for share in plain the list of friends under should be more like instagram a bubble and
the name under in a grid style". Send in Plain (`SendPageView`) and the Share extension
(`PlainShare`) now show who to send to as one grid, in Plain's paper and ink, not Instagram's
look (docs/state-rules.md, the share sheet and Send in Plain rows):
- **The grid.** Round faces, 64 pt, with the name under each: one line cut with "…", two at the
  accessibility sizes. Three to a phone's row (every iPhone is 343 to 408 pt inside the
  margins), two at the accessibility sizes, up to six on a wide sheet, from the grid's own width
  (`ShareGrid` in DesignSystem, shared by both, since the extension has no `FixedChoices`). Most
  recently active first; in Send in Plain a pinned chat is not moved up: here the order is who
  the user talks to now. The two lists before it (recents as avatars over a list of rows in Send
  in Plain, rows with circles in the extension) are gone.
- **Faces.** Messages' own avatar (`ChatAvatarView`) in Send in Plain, so a friend's photo shows
  as soon as the profile-photo work puts it on the phone, with the initial on the person's wash
  until then. The extension cannot link FeatureUI (memory, and UIKit views it never shows), so it
  draws the same face from the trust snapshot (`ShareTarget.faces`: account, initial, avatar
  file) with the same wash (`ShareGrid.wash`, checked equal to `MessagesDesign.avatarTint` by a
  test). A group with no picture of its own is two of its people overlapping, the front one cut
  out of the back one by a paper ring.
- **Picked:** the accent ring around the face and a white check on the accent at its edge, which
  spring in (a crossfade under Reduce Motion). No haptic: the result is on screen. Picks keep their
  tap order and stay picked while a search hides them (`SharePicks`); several picks are still
  separate sends, all or nothing per chat as before.
- **The note and Send rise from the bottom** once someone is picked and go when nobody is, above
  the keyboard; while the search field has the keyboard only Send shows, so the faces keep the
  room. Send left the header: one main button where the thumb is, titled with the outcome as before.
- **Search** is live, by name or username, without case or accents ("lucia" finds Lucía), a group
  by its name or its people's; never the last message's text (Send in Plain matched it before).
  "No one matches “zz”." while it finds nobody. Its keyboard grows Send in Plain to full height
  and scrolls the card away (the extension's sheet is already full): at 72% with the keyboard up,
  one row of faces was left on an iPhone 17.
- **The sheet's height.** Send in Plain opens at 72% of the screen
  (`FixedChoices.sendInPlainSheetShare`), up from half, which held one row of faces on an SE.
- **No row of actions under the grid** (Instagram's Copy Link, Share, other apps). Send in Plain
  opens from the page sheet and Site Comments, which already have Copy Link and Share beside it;
  the extension is itself inside the system's share sheet. A row there would repeat them.
- **Motion** (docs/ui-motion.md tokens): a pick is a selection mark, the ring and check fading
  on `Motion.quick`, no bounce on a tap; a press gives `Motion.pressScale` on `quick`; the note and
  Send rise on `Motion.content`; Reduce Motion crossfades. The group glyph on a face is
  `GlyphSize.plate`. The same in SwiftUI and UIKit (`UIView.animate` with the SwiftUI animation).
- **No people button beside the search** (Instagram's "new group"): a share never makes a group.
- **Memory:** the extension keeps decoded faces in an `NSCache` capped at 16 MB
  (`ShareChoices.avatarCacheBytes`), decoded off the main thread at the grid's pixel size; a face
  scrolled away is decoded again. `ShareSheetTests.testACrowdOfPhotosStaysLight` scrolls 300
  faces with photos.
## Glyphs and motion: one reference, `Glyph` and motion by kind (owner, 2026-12-07, design-system-motion)

- **Chosen:** `docs/ui-motion.md` is the one reference for symbols and motion. `Glyph` (DesignSystem)
  names one SF Symbol per meaning, as a `String`-backed enum, so Swift refuses a symbol with two
  meanings; `GlyphSize` sizes a glyph by its place, following the text it sits in. `MotionKinds.swift`
  adds motion by kind of change to `Motion` (`content`, `surfaceArrive`/`surfaceLeave`, `zoom`,
  `zoomReturn`, `celebrate`, `pressScale`, `pulseScale`, `orCrossfade`), reusing `quick`, `reflow`,
  `galleryZoom` and `cardReturn` rather than adding parallel springs.
- **Why:** the owner asked that all UI fit the glyph design, with meaningful, performant motion.
  The audit found the private-browsing hand also meaning Block, its slash meaning three things,
  two symbols each for Requests, Open, Group, Send and Block, and a dozen spring literals.
- **Block is `nosign`:** `hand.raised` is Plain's private mark across the shell, so Messages and
  the Passport give it up; Site Comments already used `nosign`.
- **One bounce without a flick:** `Motion.celebrate` (0.5 s, bounce 0.15), at most once per flow,
  for a moment the user earned. Everything else a tap or the app drives has no bounce.

## Messages, easy to find (2026-12-07)

- **Asked:** TestFlight friends said "messages are too hidden"; the owner asked for a more
  accessible, still elegant design and picked three entry points beside the page sheet's chip and
  the pane's segment: a glyph in the pill, a start screen shortcut, and a red dot on More.
- **Chosen:**
  - **The pill's glyph** (`ControlRules.pillMessages`): `bubble.left.and.bubble.right` at the
    resting pill's leading end, opposite Reload, sized and weighted as Reload. It shows to
    everyone wherever the app has Messages, signed in or not (a tap signed out opens the
    Passport: the owner wanted it visible to all), in private tabs, the reader and on the start
    screen. Messages is a place, not a page, and the pill keeps one shape across states. It goes
    with the open field and while Hide Items picks; the collapse fades it with Reload and keeps
    its room, so a scroll changes alpha only. Page Appearance moves beside it toward the host,
    and on the phone bar's narrow pill still yields first. On a pill too narrow for the host's
    shortest form beside the glyph and Reload (the inner screen upright with the side pane open,
    where it read "l…ost"), the glyph yields too, by measured width. Where Messages is the side pane's
    section the glyph is selected and its tap hides the pane, as Safari's sidebar button does.
  - **The start screen's shortcut,** second under the mark, in every mode, with the unread count
    as an app icon's badge (red, white digits, "99+" past 99). The empty tabs' card pictures are
    keyed by the count too, so a card never shows a stale badge.
  - **More's dot,** the system's red indicator (8 pt). On the Duo's vertical bar it is the bar
    item's own `UIBarButtonItem.Badge.indicator()`.
  - **One count everywhere:** the app icon's (`MessagesService.unreadCount`, muted conversations
    excluded), the chip's "2 new" included. `MessagesUnreadWatch` reads it through Observation;
    the service sets it only when the number changes, so each window updates once per change,
    off every scroll and layout path.
  - **No pop-in at launch:** the app sets `MessagesEntry.isOffered` before any window, so the
    glyph and the shortcut are there from the first frame; the service still comes after it, and
    a tap in that moment makes it (`MessagesEntry.makeService`).
- **Not chosen:** a glyph only when signed in or only with unread (it would come and go, and the
  owner wants it found); a count on the pill (a dot reads at a glance and keeps the pill quiet).
- **Concern noted:** with unread, the phone bar shows two red dots, the glyph's and More's. Both
  are the owner's picks; dropping More's dot where the glyph shows is a one-line change if he
  finds it noisy.

## A link from a thread makes way for the page (2026-12-07)

- **Asked:** "on the duo when I click a link on the thread it opens the page but if I'm full
  screen chat I don't even realize it went. have the chat side lane collapse a bit so it's
  obvious it navigated".
- **Chosen:** a link or card opened from Messages in the side pane, with the pane wider than
  Narrow or at the whole width, steps the pane down to Narrow on the divider's own spring
  (`SidePaneDividerController.move(to:)`, so the saved width follows and the user's resize is the
  undo). Already Narrow (or a split's single rest), the page arrives: it comes out from under the
  pane, 28 pt and from 60 % opacity, on `Motion.surfaceArrive` (was `pageArrival`; 0.38 s, no bounce; Reduce Motion:
  the fade alone). Signpost `messages.linkBeside` ("narrowed", "arrival").
- **Not chosen:** closing the pane (the thread is what the user came from), or a toast saying a
  tab opened (motion says it).

## The side pane's picker (2026-12-07)

- **Asked:** "in the duo the right side pane the tab switcher titles looks squished in portrait"
  and "the animation in that tab switcher to transition is pretty messed up".
- **Cause:** a `UISegmentedControl` with image segments and
  `apportionsSegmentWidthsByContent`, stretched to the header's width: short of room it squeezed
  the selected segment's word-and-glyph image into a glyph-sized slot and drew its thumb around
  the glyph. Four segments at 44 pt don't fit the pane at its narrowest (157 pt beside Expand and
  Close), so this happened at every Narrow pane in portrait. Swapping the selected segment's image
  also snapped widths with no motion of its own.
- **Chosen:** Plain's own control (`SidePanePicker`), its frames from a plain-value layout
  (`SidePanePickerLayout`, tested on macOS). The selected segment wraps its glyph and word with
  even padding; the others keep the glyph in a 44 pt segment. The word shows only where it fits
  whole; otherwise it is left out, and at the narrowest the glyphs share the room equally,
  about 37 pt each, never narrower than the glyph (the system's control packs the same way). A change runs one spring
  (`Motion.selection`, was `segmentChange`; 0.32 s, no bounce) for the pill's slide and resize and every segment's
  width and glyph position; the old word fades in 0.06 s, the new one fades in 0.18 s from 0.1 s in,
  once the pill is most of the way there (riding the spring, it showed on the track ahead of the
  pill); segments clip, so a word is cut by its shrinking segment, never narrowed. A tap
  mid-flight retargets from where everything is, and the words' fades still running stop where
  they are (a delayed fade-in never brings back a word whose segment is shrinking). The content crossfades 0.2 s with it. Reduce
  Motion: a crossfade. Signpost `sidePane.picker` (tap to rest). The Messages segment wears the
  unread dot while it is not the section on screen.
- **Design review (Codex, 2026-12-07), not taken:** a second header row so the narrowest pane's
  segments reach 44 pt wide (the segments keep the header's 44 pt height and share 157 pt at
  37 pt each, as the system's segmented control packs; a second row costs every pane height);
  the section's name in the content when the word can't show (VoiceOver names every segment, and
  a long press shows it large); dropping More's dot where the pill's glyph shows (the owner's
  pick; one line to change).

## The live group test, and group requests on the scripted server (2026-12-07, fix-live-groups)

- **Cause.** `LiveRoundTripTests.groupLifecycle` failed at "Ben reads it" against the local Go
  server, on `messages` before the add-friends-ux lane too. Ben had the message. The test compared
  the whole thread with `["Who is in?"]`, and a group's thread starts with its own lines
  ("created", the rename) since the group notices landed (32ac55f5). A test bug: the client and
  the server were right, and production users never saw it. The rest of the lifecycle (add,
  promote, rename, remove, leave) passes on the real server.
- **Fix.** `TestDevice.said(in:)` is what people wrote, without notice lines; the group scenario
  reads that and pins the two notice lines once.
- **Why only the live run caught it.** The scenario ran only there, and that run is skipped
  normally. The scenario is now one function the live test and a scripted-server test
  (`groupLifecycleOnTheFakeServer`) both run, so normal runs cover it.
- **Fake gap closed (round 2 §8, "pending requests").** `FakeServer` keeps `accepted(a, b)` and
  group requests (api §8): an add by someone the member has not accepted makes that member's
  state `request`, `POST …/accept` ends it, and `GET /v1/conversations/{id}` answers the true kind,
  roles and states. A DM's two members accept each other there, unless a test turns on
  `dmRequestsAtCreate` (add-friends-ux), which shares the same request model.
- `twoAccountsTalk` waited for "Hi Ben" to read exactly "sent"; against a local server it is
  delivered within one 20 ms poll, so the check now takes sent, delivered or read.
- `server/scripts/with-local-server.sh` makes a fresh random dev sign-in secret each run.

## The pill's lead word gives way to its symbol, never to a cut (2026-12-07, pill-fit)

- **Chosen:** where "Reader — host", "Translated — host" or "Not Secure — host" does not fit the
  resting pill, the word becomes the lead's symbol (`Glyph.reader`, `.translate`, `.insecure`, the
  ones its menu items show) and the host stays whole. Measured everywhere, not only on the top
  bar's narrow pill. Not Secure already did this on the top bar.
- **Why:** with the Messages glyph in the pill, the phone's head cut read "…ader —
  longwalk.example" (store screenshots). Dropping the word would hide the mode; a cut word says
  nothing. The symbol keeps the mode said in the room there is.

## App Review: the review accounts (2026-12-07, review-ready)

App Review must reach Messages, Site Comments and Delete Account without our help (Guideline
2.1(a): "include demo account info (and turn on your back-end service!)"; the demo account "must
not expire"). Plain signs in with Apple or an emailed 6-digit code, and a reviewer reads no inbox
of ours. Guide: `docs/app-review-guide.md`.

- **Chosen: a fixed code for two allowlisted addresses** (`auth/review.go`, migration 0024).
  `PLAIN_REVIEW_EMAIL`/`PLAIN_REVIEW_CODE` (the reviewer) and `PLAIN_REVIEW_TEAM_EMAIL`/
  `PLAIN_REVIEW_TEAM_CODE` (the bot) are production variables. The address goes in App Store
  Connect's user name, the code in its password, and the notes say no email arrives.
- **Why this is safe on production:**
  - The code works only on an account `plain-server review setup` made and marked
    (`email_identities.review`). A review code never creates an account. An address that belongs
    to a person is never marked: setup refuses it, and the code refuses it, even when the setting
    names that address by mistake.
  - Config takes only an address at the web host's domain (plainbrowser.com), so a typo can never
    point the code at a stranger's mailbox. It refuses a repeated or sequential code and two equal
    codes.
  - Nothing is ever emailed to a review address, and its starts don't spend the email budget.
  - Guessing is bounded by the email flow's limits (5 tries a code, 5 starts an hour and 10 a day
    per address, 15 failures an hour per source) plus one budget of 10 wrong codes a day per
    review address across every source. That is at most 10 guesses a day in 10^6.
  - Every issue, sign-in, wrong code and lockout is logged as `kind: review_sign_in`, without the
    address or code.
  - The wrong-code budget is checked again and counted inside the finish's transaction, under the
    code row's lock, so concurrent finishes can't all pass it (Codex security round).
  - Removing the four variables turns it off. `scripts/review-account.sh rotate` replaces both
    codes and keeps the addresses, because the accounts belong to them. `plain-server review
    unlock` then clears a lockout.
  - The variables are set only once the build with migration 0024 runs everywhere. An older
    build would take a stored fixed code without the review checks.
- **The cost, accepted:** someone who learns the reviewer's address can spend its 10 wrong codes
  a day and lock App Review out for that day. So the address is random
  (`review-<8 random>@plainbrowser.com`), lives only in the Keychain, Railway and App Store
  Connect, and is never committed. The repo is public under the AGPL.
- **Rejected:**
  - *A test Apple Account:* Apple's two-factor prompt goes to the owner's phone.
  - *A real inbox the reviewer reads:* we'd have to share an inbox's password.
  - *A password field:* the app has none, and adding one is a new sign-in method for one user.
  - *A code that also creates accounts:* it would let anyone holding the code mint accounts.
- **Someone to talk to: Plain Team, a real client** (`tools/plain-friends -review`, a LaunchAgent
  on macdesk). Messages are end-to-end encrypted to devices, so a canned server reply is
  impossible. The existing test-friend bot already speaks the protocol (keys, prekeys, envelopes,
  receipts). In review mode it:
  - signs in with the team's code;
  - says hello in a DM once @plain.review has keys;
  - answers only that account, with plain, true lines (no cards, edits, unsends or groups);
  - never accepts a request, so it can't become a public chatbot;
  - seeds three comments on plainbrowser.com once.

  The lighter alternative, the owner's phone signed in as the friend, depends on the owner being
  awake during review. It was kept as the fallback.
- **"Already friends", honestly.** `review setup` writes `accepted` both ways, so the bot's DM is
  a conversation, not a request. It does not publish keys for the reviewer. A key made by a script
  would sit in no reviewer's iCloud Keychain, and their phone would stop at "Your Messages key
  hasn't arrived" (protocol §6). So the reviewer's phone publishes the first identity, as any new
  account's does, and the hello follows within about 15 seconds.
- **Repeatable:** `scripts/review-account.sh reset` deletes the reviewer through the API's Delete
  Account, so the running service's devices layer cleans up. `railway ssh -- plain-server review
  setup` then makes a fresh, key-less account with the same handle. Reset before each submission:
  a second reviewer on another Apple Account would otherwise meet the first reviewer's key.
- **Handles:** `plain.review` and `plain.team` are reserved words (handles rule 6). Only this
  command assigns them, so setup takes a held one back after a deletion.
## Haptics under Reduce Motion: what reports stays, what is scored to motion goes (2026-12-07)

- **Ruling (UI and motion lead):** under Reduce Motion, haptics that report something (an
  outcome, a threshold, a touch: `success`, `failed`, `close`, `nothingThere`, `threshold`) still
  play, timed with the crossfade. Haptics scored to a motion (the splash's fold and dive taps,
  `SplashHaptics`) go with the motion: no fold, no taps. splash-fold-all's "no taps" stands.
- **Why:** a reporting haptic carries meaning the crossfade no longer shows, so it matters more
  with motion reduced. A scored haptic is the motion's own felt figure (the haptic music's
  territory): with nothing moving it describes nothing, which is decoration (ui-motion §4.5), and
  someone who asked for less movement should not feel the movement instead. Test: if the haptic
  would still make sense with the screen off, it stays.
- **Docs and code agree:** ui-motion §1.5 and §4.4, research/haptics.md "Accessibility";
  `LaunchSplash` makes no `HapticCuePlayer` under Reduce Motion (`SplashPlan`), the only scored
  haptics Plain has. No code change.

## Splash polish: the status bar and the keyboard arrive with the app (2026-12-07, splash-polish)

- **Status bar.** The splash's window holds the icon field's status bar (dark text over Dawn's
  mint). It now hands over to the app's style as the opening clears the top of the screen
  (`FixedChoices.splashStatusBarAt`, 0.45 s into the dive), with the crossfade on the Reduce
  Motion and no-art paths, on a skip, and before the window goes on every path. Before, iOS kept
  the dark text over a dark app for ~0.3 s after the splash (captures, 17 dark mode).
- **Keyboard.** `FixedChoices.splashKeyboardAt` 0.6 to 0.45 s: the keyboard shows its first rows
  ~0.1 s (device) to ~0.25 s (simulator) after it is asked for, so at 0.6 it rose a beat after
  the dive had cleared. Simulator captures: first rows ~0.15 s after the clear, from ~0.3 s.
  The device pass confirms the device timing.
- **The crease sliver** in splash-fold-all's strip did not reproduce at 6x slow, before or after
  (the fold already renders with 4x MSAA); the dark stair-step in that frame reads as the video's
  compression on a hard diagonal. No change.

## App Store header and search results assets (2026-12-07, store-assets lane)

iOS 27's App Store shows an optional creative asset in the product page header and in search
results (specs and ids in `docs/app-store-submission.md`, "Header and search results").

- **Two dedicated assets, not one universal.** Apple asks different things of them: the header
  carries the brand, the search asset shows the app at a glance. A universal 16:9 asset would
  have to do both inside a 1402x962 safe area.
- **Header: the mark's dawn, full bleed.** The view inside the icon's ring and the view the splash
  dives into: night violet to peach, the sun just risen over the planet's mint rim, the headline
  "The web, plainly." on Paper. The dark planet below gives the App Store's own title and button
  room to read, in Light and Dark Mode alike. The sun's corona is held back at this size (Codex:
  the full corona reads as a blur). No icon or mark: the App Store shows the icon beside it.
- **Search: Plain itself.** Paper and the screenshots' headline style, "Browse without the
  clutter.", and the Duo's inner screen on the long read: the landscape capture stays legible in
  a card about 360 pt wide, where a portrait phone would be a sliver. It dissolves into the paper
  below the safe area rather than ending in an edge.
- **No toolbar row in the search asset** (lead, 2026-12-07, the safer path): the field showed the
  made-up site's host, which App Review could read as a website URL (Codex flagged it too), and
  the Duo inner screen's status time and Wi-Fi ring sit in that row and read as noise in a
  marketing image. Cropping the row is cleaner and more honest than writing a title into the
  field: the tab strip below already carries the page title, and the tab, the page and its
  sunrise still say "browser". `captureTop` in `scripts/store-creative.json` sets the cut.
- **Rendered, not drawn by hand:** `scripts/store-creative.swift` (SunArt's stops and the brand
  colors, ±1 level of dither against banding), so a new capture or headline regenerates them.


## Friends get each other's name when a request is accepted (owner, 2026-12-07, friend-names)

Owner: "when I add some one by user name I should get their name once they accept or we both
accept and in the profile show the persons name always".

- **Cause.** Names travel only in `profile` bodies (protocol §9), and a device sent its profile to
  a DM only when it wrote there (`send`, media) or when it accepted. Add sends no message, so the
  person who asked never sent theirs: after Ben accepted Ana's Add, Ana showed "Ben Ortiz" and
  Ben showed "ana" until Ana wrote something. Group members had the same gap: someone put in a
  group showed others only by handle until they wrote.
- **Both sides send on accept.** The accepter's phone sends its profile with the accept, as
  before; the asker's phones send theirs on the `request_accepted` row (api §8), again even where
  a message request carried it (a request deleted unread voids it, and a restarted request would
  otherwise never hear the name). Every phone of the asking account gets that row and sends once
  (a `profile` is idempotent, the newest wins; the photo goes under the ref already sent while the
  server keeps it, and an upload already done for the conversation is not repeated). Add also
  sends it at once where the other side had already accepted this account (they asked first).
- **A DM adopted from the server is checked too.** `createDM` reads the other member's state
  whether it made the DM or found it there (another phone of the account made it), so an Add on
  a second phone marks the unanswered request as sent and holds the name like the first phone.
- **Groups.** A phone that joins a group someone else made, as a member (not a request), sends its
  profile there; a group request sends it at Accept, as before.
- **Before the answer: the handle only, except with a message.** A DM this account asked for and
  the other side has not answered (`outgoing_request`) hears this account's name only with a
  message (a message request says who wrote, as before, "Messages: profile photos"); a bare Add, a
  rename, or a new phone of theirs tells a stranger nothing until they accept, and what changed
  meanwhile goes on the accept. The recipient never sends its name before it accepts (its DM is a
  request, never `active`). A DM a server lists as accepted before its first message (api §8,
  before 2026-12-07) is not treated as joined, so that path cannot tell an asker the name either.
- **One rule for the name.** `ShownName` (MessagesCore) stays the only rule: the name the person
  set, else their handle. Add Friends' "@username" fallback now asks `ShownName.given`, so every
  screen agrees on who has a name. Info shows the name large (the Passport's serif title) with
  "@username" under it; with no name the username is the title already, so it is not said twice
  (`ChatPerson.handleLine`, also for group members). A name that arrives crossfades in place.
- **Tests:** `FriendNamesTests` (fake server with requests at create): names both ways after
  accept, the asker sees the handle until then, renames after accept, a name set while waiting is
  held until the accept, a message request still carries the name, group members get each
  other's names. `LiveRoundTripTests/anAcceptedAddShowsNamesBothWays` on the dev server.
## Friend-request notifications (owner, 2026-12-07, request-push lane)

Owner, answering the lead's proposal: "yes build the request notification". Until now requests
never pushed (the "No 'who can add me'" entry counted that as anti-spam), so a friend request
waited unseen until Plain was opened. Now a request gets one quiet notification.

- **What it says:** "Ana wants to add you" when this phone already knows Ana's name (the trust
  snapshot), else "@ana wants to add you". Never the request's message: it stays hidden until
  accepted. Passive and silent (interruption level passive, no sound), in one "requests" thread,
  category `req` with no actions. A tap opens Messages and Add Friends over it, where Friend
  Requests are answered, cold or warm.
- **What starts one:** a DM created by someone the recipient has not accepted, a new DM request
  generation (asked again after a delete), and a group create or add by someone not accepted. The
  request's own envelopes still never push (`pushKind`).
- **Never:** when either blocked the other, or the recipient ever reported the sender (checked when
  the request starts and again when the job is claimed, with a request still pending from that
  sender, and the sender not banned). A block also deletes the pending job (`dropPushBetween`). A
  report also marks the pair in `request_pushes` (at the epoch, outside every day's count), so it
  stays quiet after the report's evidence expires at 90 days; migration 0025 marks the reports
  already stored.
- **Once per person:** one push per (recipient, sender) pair, ever (`request_pushes`). A second
  message, a request asked again after a delete, or a later group add stays quiet.
- **Caps:** at most 10 request pushes a day per recipient (`requestPushDay`): more people asking
  in a day is a pile-on, and the requests still wait in Add Friends. The count and its reservation
  run under a per-recipient transaction lock (taken last, after lock 5), so racing requests never
  make an 11th. Delete Account replaces a sender's id in its pairs with a random one instead of
  deleting them, so deleting the asking account never frees the cap; the sweep removes those rows
  after their day. Each sender is already held by
  moderation's new-request limit (20 a day under 7 days old, 50 after), which refuses the request
  itself; no second counter.
- **Privacy: nobody in the clear.** The alert APNs carries is the fixed "New friend request". Who
  asks travels in `p.h`, sealed to the device: AES-256-GCM under HMAC-SHA256(push_secret,
  label("plain.pushreq.v1")), the label as additional data, holding the asker's account id, the
  conversation and the handle. The server knows only the handle (names are in sealed profiles),
  and Apple sees neither. The extension shows a name only from the phone's own snapshot.
- **No retract push.** The filtering entitlement is not granted (every device registers
  `filtering: false`), so an `x`-style removal is impossible. The app removes a request row once its
  request no longer waits (answered here or on another device), judged after the engine catches up
  and again on every return to Plain. Answered while Plain is closed, the row stays until Plain
  opens.
- **Old builds: no version gate.** A TestFlight build's extension (checked at `tf/2612070846`)
  fails to decode kind `r` and shows the push as sent: "New friend request", passive. Its app
  ignores the tap of an unknown category, so Plain opens where it was. Nothing garbled, no crash,
  so every build gets the push.
- **Deploy order: none.** Migration 0025 is additive (kind `r` in the check, the new table); a
  `r` job the old server build claims during the overlap is dropped by its recheck. The app works
  with either server.
- **Not done:** a UI test of the tap (the app has no fake Messages server to sign in to, and a
  simulator grants notifications only through the Passport's prompt after a first send); the tap
  is covered by the delegate test and the opening by the shell's existing notification path.

## An address that can't be found: correct, suggest or search (owner, 2026-12-07, did-you-mean)

Owner: "when a website isn't available like for example I typed in developer.apple.clm have the
engine search it or maybe we can use the browse for me to search it and give us something like
did you mean with a properly styled screen and navigation to the actual page. this needs to work
only when needed … fix it we just can't open or something like that. which is wrong". Until now
a typed address whose name doesn't resolve (`NSURLErrorCannotFindHost`, `DNSLookupFailed`:
`LoadFailure.notFound`) ended on "Plain can't find this site." with Try Again.

- **Only when needed.** Only an address the person typed or pasted in the address bar
  (`TypedAddress`, set by `load(_:kind:typed:)`: Return on an address, the copied-link row), only
  when that load itself fails with `notFound` at the address typed (same host, path and query).
  Never a link, a redirect, a page's own navigation that replaced it, a subresource (those never
  set `loadError`), a picked suggestion (history already knew it) or a search. A load that ends
  well drops the mark; the check's answer is used only if the tab's failure count is unchanged
  and the network is still up (else the offline page, and a retry once back online).
- **Offline: the offline page, then a retry.** When the network path is unsatisfied
  (`SystemAccessMonitor.isOnline`, the path monitor Plain already runs) nothing is guessed: the
  page says "You're offline." (also for a `notFound` that arrives offline, where the network is
  the cause), and when the path comes back (`onReconnect`, only when no cellular switch changed:
  that path already reloads) the page that failed offline loads again, once, if it is still on
  screen and still failed. A typed address stays typed for that retry, so a typo found only
  after reconnecting is still corrected.
- **Local first, no model, no network for the guess** (`HostCorrection`, BrowserCore, tested
  on macOS). Candidates, best first: the ending fixed (`FixedChoices.mistypedEndings`: `.clm`,
  `.con`, `.cmo`, `.ocm`, `.comm`, `.ogr`, `.nte` and the like, none of them a real top-level
  domain), a real ending that is often a typo (`.co`, `.cm`, `.om`, `.ne`), a dot left out
  (`www.applecom`), a host in the profile's history or favorites one edit away (Damerau distance 1,
  compared without `www.`, but the candidate is the host exactly as visited, never one made from
  it; `AppDatabase.knownHosts`: the hosts of the 3,000 most used pages through the frecency index,
  parsed from each stored URL, plus every favorite), and a big site one edit away (`FixedChoices.wellKnownSites`, by the end of the
  host: `developer.aple.com` gives `developer.apple.com`). Names under four letters before the
  ending are not compared. Then each candidate is looked up (`HostLookup`: `getaddrinfo` per name
  on a utility queue, in parallel, 1.5 s at most); one that doesn't resolve is dropped.
- **Never the wrong site.** Only two kinds of candidate open by themselves: the ending fixed when
  the typed ending can't exist (every other label kept exactly as typed: the same name), and a
  site the person has visited or saved. Everything else is a row the person taps: a real ending
  (`.co` can exist), a missing dot (`www.intercom` is not `inter.com`), and every well-known site
  (most typos of big names are registered by someone else, so Plain never decides between two
  names on its own). Two sure candidates that differ are both only offered. A sure one opens only
  when it is the only candidate that resolves. Plain has no public suffix list (the brief assumed
  one; there is none in the code), so the rule is stated on labels: an ending fix changes the last
  label only. Unit tests: `HostCorrectionTests` (lookalikes never go, two sure answers are offered).
- **High confidence: go, with a note.** The corrected address (same path and query) loads at once,
  counted as typed, and a toast says "Went to developer.apple.com instead." (no
  button: Back is the way out, and the typo has no page to go back to). Chrome and Safari correct
  the same way. The brief's "Went to developer.apple.com, not developer.apple.clm." was cut to
  "not d…" in the toast's two lines on an iPhone 17 (capture): the pill already shows the new
  address, so the note names only where Plain went. A toast is never cut (lead, 2026-12-07: the
  SE cut even that to "… in…"): where a message would take more than two lines, the toast shows
  its shorter form (`ShellToast.show(_:orShorter:)`): "Went to developer.apple.com", and for the
  search "Searched instead." Either wraps as far as it needs; VoiceOver reads the whole message.
- **Otherwise: the "Did you mean" page** (`DidYouMeanView`, over the page like the error page):
  paper, "Plain can't find “developer.apple.co”." in the ink's secondary step, "Did you mean" in New
  York (title 2, semibold, as the sheets' titles), up to three sites as large rows on a paper card
  (the host semibold, the characters Plain changed in the accent, the disclosure chevron), then a
  second card with Search for "developer.apple.co" (`Glyph.search`) and Try Again
  (`Glyph.retry`), their glyphs in the accent and titles in the ink, as a sheet's rows, so the
  site offered stays the first thing seen. It crossfades in (`Motion.crossfadeDuration`); rows press with `Palette.pressed`
  on `Motion.quick`. A 440 pt column, centered a little above the middle, scrolling at large text.
  Try Again keeps the address typed, so the page comes back if it still can't be found.
- **Nothing likely: search at once, not a page with a Search button.** What was typed goes to the
  person's engine, as Safari does and as the owner saw there, with a toast: "Can't find
  plaintest.com. Searched instead." Why not a page: with no good guess, the next step is always
  the search, so a page would be one more tap to the same place; the results page also finds the
  right site when the name is far from it (two or more edits), which no local rule can. The toast
  keeps the person told why the address became a search.
- **Private and local names keep the error page.** Only a name under a public ending is corrected
  or searched (`HostCorrection.isPublicName`): a country's two letters, the common generic endings
  (`FixedChoices.publicEndings`) or a known mistyping of one. Never `FixedChoices.privateNameEndings`
  (`.local`, `.lan`, `.home.arpa`, `.internal`, `ts.net` and the like), an unknown ending (an
  intranet's `build.team`), an IP address, `localhost`, an explicit port, or an address with a user
  or password (it would go into the search, or to another host): a search can't find a printer
  and would send the name to the engine.
- **Private tabs** never read history: only the ending rules and the well-known sites. The search
  fallback still searches, as a typed search there would.
- **Browse for Me: not now.** It loads a results page in a hidden view, then up to five pages,
  then runs the on-device model: several seconds at best, slower than the search fallback's one
  page, only on phones with Apple Intelligence on, and its answer is a summary, not the site.
  The results page already puts the site first for a misspelled name. Revisit only if a
  "find the page you meant" needs the page's content, not its name.
- **Codex design round (1), taken:** the action titles in the ink, not the accent (Search drew
  the eye from the site offered); the address in the caption quoted, so its period never reads as
  part of it. Not taken: "Search for this address" in place of the typed text (the row says
  exactly what goes to the engine; a long one wraps).
- **Every retry goes one way** (`reloadFailedPage`: Try Again, back online, cellular data back
  on), so a typed address stays typed across it, and a reconnect that also changed a cellular
  switch reloads once (the monitor reports one or the other).
- **Codex review (code and security, 1 round), taken:** the check tied to the typed load (exact
  address, failure count) instead of the host; visited hosts exactly as visited and read from the
  stored URL (the searchable address decodes `%2F`, so `a.com%2F@b.com` read as `a.com`); public
  endings only, so an intranet's own ending is never searched; no user or password; one retry
  path; the network checked again before the answer is used.
- **Main thread.** The history read is the store's own queue, the candidates are made in a
  detached task, the lookups on `HostLookup`'s queue. While the check runs (tens of
  milliseconds typically, 1.5 s at most) the page the load left stays, as during the load, and the
  error page is held back. Signposts: `address.correction` (interval, ends with the outcome),
  `address.didYouMean` (a row tapped), `page.reconnectRetry`.
## The default-browser card trusts a web link, waits for a real "not the default" (2026-12-07, fix-default-card)

TestFlight: the empty tab offered Set as Default Browser on a phone where Plain already was the
default; the card left only after the button's trip to Settings, whose return asks the system
again (docs/feedback.md). The system answers `isDefault(_:)` four times a year (Apple's page,
rechecked today), so Plain keeps the answer, and two kept states showed the card: a "not the
default" from before the user picked Plain in Settings themselves (the next scheduled ask was 180
days out), and a read that failed with no answer before it.

- **A web link from another app is the answer, for free.** Apple: "The system invokes the default
  web browser in iOS whenever the user opens an HTTP or HTTPS link." So an http or https URL in a
  cold launch's `urlContexts` or in `scene(_:openURLContexts:)` records "is the default" and
  retires the card (`DefaultBrowserStatus.recordLinkFromAnotherApp`), without spending an answer.
  Not Plain's own scheme (widgets, App Intents, Passport links, the Debug `from=app` test link).
  Not Handoff (`continue userActivity` with a web page), although the brief suggested it: Plain
  advertises its own pages for Handoff, and those reach Plain on another device whatever its
  default is. Not on a Mac, where any app can be handed a link. Only while the prompts are on, so
  isolated test runs write nothing; with `-PlainForceDefaultBrowserPrompts` a link still retires the
  card, which is how `EmptyTabCardTests` proves it.
- **No card without a "not the default".** The card used to wait only for the first answer, and a
  failed read (rate-limited, or any error) counted as one. Now only a cached "not the default"
  shows it; a failure waits for its retry date and shows nothing meanwhile. A missed offer costs
  little; a wrong one is the bug.
- **A stale "not the default" is asked again after 30 days, within a budget.** The scheduled asks
  (the first, and the recheck at `defaultBrowserRecheckInterval`, now 30 days, was 180) run only
  while fewer than `defaultBrowserScheduledAnswers` (2) answers came in the last 365 days, counted
  in the defaults (`answerDatesKey`). The return from Settings is never held back by the count, so
  it keeps at least two of the system's four. Rejected: a recheck tied to the card being on
  screen; the card can show at any launch, so "about to show" is every foreground, the same
  trigger with more code.
## Logins survive the app being ended (2026-12-07, keep-logins)

Owner (TestFlight): "I am using App Store Connect in this app but when I leave it in the
background for a while and come back I'm not logged in anymore."

- **Cause.** WebKit keeps session cookies (cookies with no expiry, which most sign-ins use,
  Apple's among them) in the memory of its network process only, never on disk. When iOS ends a
  suspended Plain, or ends the network process alone, they are gone, and the site signs the user
  out. Reproduced on an iPhone 17 simulator with a local page holding all five kinds of site data
  (a session cookie, a persistent cookie, localStorage, sessionStorage, an IndexedDB record): after
  the app was ended and launched again, only the session cookie was lost. The rest already came
  back (one persistent default store, `interactionState` plus sessionStorage per tab). Safari loses
  the session cookie the same way, and its tab's sessionStorage too. Killing each process of a
  backgrounded Plain (by PID, in the simulator) split the cause: the page's WebContent process
  alone lost nothing (the page reloads with all five); the network process lost the session
  cookie and the page's sessionStorage, which WebKit also keeps there. Ruled out: a non-persistent or
  per-tab store (Personal's is `.default()`, each profile's `forIdentifier:`), the process pool
  (one, WebKit's), content blocking (no `block-cookies` rule in the lists), the fresh search after
  4 hours and the archive (both restore the saved tab, never a new one).
- **A second, smaller cause: cookies with an expiry are written late.** The network process
  writes them to disk only now and then, so one set seconds before the app was ended was lost
  too. `StaySignedInTests` caught it once in two runs ("Persistent cookie lost") after the fix for
  session cookies; Apple's DTS confirms there is no API to flush or observe it.
- **Fix: Plain keeps the cookies itself** (`SessionCookieKeeper`, one per persistent store,
  owned by `AppWebsiteData`; never a private tab's store, a hidden page's or a link preview's own).
  When the app enters the background, the store's cookies (session ones and those with an expiry
  that has not passed) are written to a file of its own (`SessionCookieVault`, in a background
  task). At launch and on every return from the
  background, a marker session cookie of Plain's (on `session.plain.invalid`, a reserved name that
  never resolves, so it is never sent anywhere) tells whether the network process still has them:
  it goes with them. When it is missing, the saved cookies the store does not have and that have not expired are
  put back, then the marker. A cookie the store has is never replaced (one WebKit read back from
  its own file keeps its older value), and while the process lives (the
  marker is there) nothing is put back, so a site's sign-out is never undone. Chrome on iOS
  restores session cookies across restarts too (`CookieStoreConfig::RESTORED_SESSION_COOKIES`,
  ios/components/cookie_util); desktop browsers do on "continue where you left off". Apple's DTS:
  "the application is responsible for any cookie state that needs to survive a NetworkProcess
  restart."
- **Pages wait for them, the screen does not.** `WebViewPool` holds every page load of the store
  until the check has settled: a new tab's loads (`whenRestored`), a restore (after its
  sessionStorage, before `interactionState`), and the reload of a page whose process was ended.
  The first frame (the saved picture) never waits. The wait is capped at
  `EngineChoices.sessionCookiesWait` (2 s), as is each reply of the network process: a frozen
  process never leaves a page blank. The check runs off the main thread except WebKit's own
  replies (`sessionCookies.check` signpost); reading and writing the file run on the vault's actor.
- **sessionStorage after the network process ended.** When the check found the marker gone,
  a visible page whose process ended too gets the sessionStorage saved as the app left
  (`willResignActive`) back before its reload. Hidden pages that kept their web view are not
  reloaded and do without it; discarded and saved tabs restore theirs as before.
- **At rest.** One binary plist per store (the whole cookie jar: a few hundred KB at most) in Application Support/Plain/SessionCookies (an
  isolated run's own folder in tests), written with `NSFileProtectionCompleteUnlessOpen`: it can be
  written as the app leaves after the device locked, is unreadable while the device is locked and
  by a backup restored elsewhere, and is excluded from backups. Only name, value, domain, path,
  expiry, Secure, HttpOnly and SameSite are kept. A launch while the device is locked (in the background)
  loads without them and checks again on `protectedDataDidBecomeAvailable`; nothing is saved over
  the file before a check has run.
- **Clear History and Data and deleting a profile** hold the keeper from before the file goes
  until the store's own data is gone (for ever for a deleted profile): a check under way finishes
  first, no save or restore runs meanwhile, a save already on its way is dropped
  (`SessionCookieVault.epoch`), and the file is removed again at the end. A file that can't be
  deleted is emptied. A file whose backup exclusion can't be set is deleted, never left.
- **Codex review (security), one round.** Taken: the clear race (blocking), the sign-out undone
  after a process loss, a late restore after the gate opened, a failed restore setting the marker,
  deletion and backup-exclusion failures. Not taken: moving the cookie mapping off the main thread.
  WebKit delivers the jar to the main thread as `HTTPCookie` objects anyway; Plain's own work is a
  pass over them reading six properties, once per leave, return or 5 s of cookie changes, and the
  file work is already off the main thread.
- **Saved when cookies change too** (`EngineChoices.cookieSaveDelay`, 5 s after the last change,
  as well as when the app leaves): a sign-out (a cookie deleted) reaches the file before WebKit's
  process can end, so a later restore never brings it back.
- **A restore that can't finish puts nothing back half-way.** No reply from WebKit, a clear under
  way, or loads that already stopped waiting (the 2 s cap) end it without the marker, so the next
  return checks again and no save writes the file over meanwhile. A page whose process ended while
  Plain was active checks the cookies before its reload too.
- **Private tabs never persist**: their store has no keeper, and nothing of theirs is written.
- **Tests.** `SessionCookieTests` (WebEngineTests, iPhone simulator): a launch after the app
  ended, the network and page processes ended in the background (the page's process
  killed with WebKit's `_killWebContentProcessAndResetState`, tests only; the network process's
  loss as a kill leaves the store, since one process serves every test's store), a discarded
  tab restored after the network process ended, an archived (saved) tab reopened in a new launch,
  a sign-out and a clear never undone, private tabs never saved, and the vault's format and late
  saves. `StaySignedInTests` (UI, launch): the five kinds of site data after the app left and was
  ended; on dev it came back "Kept 4 of 5", the session cookie lost.

## The pill: Messages only while unread, Site Comments always (2026-12-07, pill-comments)

- **Asked:** build 2612070846, owner: "the message in the address bubble is weird. seems like the
  messages relate to the page I am on so to make it make more sense only show the message bubble
  there when there's unread messages and add a site comments on there too that will always be
  there". A hotfix from `dev` (not `messages`, which carries unreleased media work).
- **Chosen:**
  - **Messages** (`ControlRules.pillMessages(_:)`, now given the unread count): in the pill only
    while something is unread, with its red dot, in every mode as before (a page, the start
    screen, private, the reader). Nothing unread, the start screen's shortcut, the page sheet's
    chip, the pane's segment and More's dot are unchanged. Supersedes "Messages, easy to find"'s
    "not chosen: a glyph only with unread" (the always-there glyph read as the page's).
  - **Site Comments** (`ControlRules.pillComments`, `Glyph.siteComments`, `text.bubble`): on every
    page whose address has a thread (`CommentHost.key`), loading or loaded, and in the reader. A
    tap opens the thread, as the page sheet's row (kept) does. Hidden on the start screen and a new
    tab (no page), on pages without a key (not http or https, a file, a local, private or IP host),
    on failed and crashed pages, while editing (like Messages) and while Hide Items picks.
  - **Private:** Site Comments has no thread in a private tab (the row is hidden there and
    `CommentHost.key` answers nil for a private page: its address never leaves the phone), so the
    pill shows no Site Comments glyph in private. Messages' glyph keeps its rule there.
  - **No count** on Site Comments' glyph: it has no count or "new" state anywhere to show.
  - **Loading keeps it:** the page sheet's row waits for a loaded page, but the glyph stays through
    a navigation between two sites, so it never leaves and comes back on every link.
  - **Order, from the pill's leading end:** Messages, Site Comments, Page Appearance, the host;
    Reload at the trailing end. The page's own two (Site Comments, Page Appearance) sit together
    beside the address; Messages, about the app, stands at the edge apart from them, and its
    coming and going slides them one place without changing their order. The owner's earlier
    placement holds: opposite Reload, Page Appearance toward the host.
  - **Motion:** a glyph arriving is laid out in place, then fades in; one leaving fades where it is;
    the glyphs that stay slide one place on `Motion.content`. The host is centred on the pill, so
    a short one never moves; a long one is pushed with the glyphs on the same spring. Reduce
    Motion: a crossfade (`Motion.animate(_:crossfading:)`). Editing swaps at once, as before.
  - **Fit, measured** (`AddressPill.leadingYields`), against the host's shortest form (cut at its
    head to `privatePillKeepsHostCharacters`, or a lead word as its symbol, pill-fit) beside the
    glyphs and Reload. Page Appearance yields first on the phone bar, as before; where it never
    yields (the top bar's pill beside a side pane) its room counts. With room for one of the two
    only (the SE's phone bar), Site Comments keeps it and Messages gives way: More's dot says the
    unread there. With room for none, both yield.
- **Why Site Comments keeps the one spot:** the first build let the unread Messages glyph take it.
  In the captures a bubble turning into another bubble in the same spot read as "this site has new
  comments", the confusion the owner raised (Codex design review). Site Comments is the one the
  owner said "will always be there"; More's red dot already carries the unread on the phone bar.
  The other way is one line in `leadingYields`.
- **Not changed:** More's dot beside the pill's dot (two red dots with unread where both fit) is
  the earlier owner pick; the start screen's shortcut and More's dot are as they were.
- **pill-fit included:** dev's pill had the "…ader — host" cut (the lead word fit only handled Not
  Secure on dev), so pill-fit's commits are cherry-picked onto this branch.
- **Nothing before the tap, still:** the pill works out `CommentHost.key` from the address alone,
  once per address (`SiteCommentsUIState.pillKey`); no client, read or network before the tap.

## Share sheet: the extensions' snapshot is always this run's (hotfix, 2026-12-07)

TestFlight 2612070846, owner: sharing a Reel from Instagram, Plain's sheet said "No conversations
yet. Start one in Plain, then share this again." He is signed in, with friends and chats.
- **What the screen proves.** That line shows only when the sheet read the session file, read the
  snapshot key from the shared Keychain and verified the snapshot's MAC, and then found nobody to
  list (`ShareSession.State.ready([])`). So the App Group and the Keychain group work in the
  TestFlight build (the App Store profiles of the app and `.share` both hold
  `group.dev.abrahamgonzalez.plainbrowser`); the file it read listed no one.
- **Why the file could be older than the friends.** The app wrote it again only when the trust
  generation moved (pins, lists, members, conversation rows), and it kept the last generation it
  wrote in memory. Three gaps: a write that awaited (pins, chains, a device-list fetch for a new
  friend) could land after a newer one and leave the older file on disk until the next trust
  change; a block changes no trust row, so a blocked person stayed in the file (and in the
  notification extension's trust); a new message is not a trust change, so the order (most
  recent first) froze. With the app in the background, the sheet reads whatever the last write
  left. In tests, a stale file is never replaced on the old code
  (`ShareSnapshotTests.aReturnToPlainReplacesAnOlderFile`, `aBlockReachesTheExtensionsAtOnce`,
  `aNewMessageMovesItsChatFirst` fail before the fix).
- **Chosen:** the snapshot is written when its inputs change: the trust generation, the
  conversations' order and the blocks (`SnapshotInputs`). It is written again, whatever, at each
  return to Plain and in the background refresh wake (one database read and one small file, on the
  engine's actor, never the main thread). One write at a time: a request during a write runs once
  it ends, so an older read never replaces a newer one. A write that finds the account signed out
  or changed since its read puts nothing back.
- **The empty sheet says what to do:** "Open Plain to load your friends, then share this again."
  The extension cannot tell an account with no friends from a list Plain has not written yet, and
  opening Plain fixes both. The sheet's title is the app's own name, so a screenshot says whether
  it was Plain or Plain Dev.
- **Friends with no chat yet are already there.** A friend is an accepted DM (Add and Accept make
  the DM), so every friend is a conversation in the snapshot, with or without messages; no
  separate "start a DM" path is needed. Key-changed and blocked people stay out (fail closed,
  protocol §14).
- **Review (Codex, security round, 2026-12-07): no blocking findings.** The extension reads the
  App Group and the shared Keychain items it already could (device keys, prekeys, session token,
  push secret, snapshot key); the account key stays app-only, and the snapshot holds public keys
  and names, `0600`, until-first-unlock. The post-read check means no snapshot of an old session
  is written after a sign-out. The distribution-signed export of the app, `.share` and
  `.notifications` carries `group.dev.abrahamgonzalez.plainbrowser` and the `.shared` Keychain
  group, matching their Info.plists.

## The side pane offers Messages from the first frame (2026-12-07, fix-pane-messages)

- **Problem:** TestFlight 2612070846, the Duo's inner screen, signed in: no Messages segment in
  the side pane's picker. `SidePaneSection.shown` asked whether Messages' model existed, once, when
  the picker was built. The model needs the app's service, made after the first frame; a pane left
  open is restored with the window before that, so it was built with Reader, Find and History only
  and kept them for the whole run (the controller lives as long as its window). The pill's glyph,
  the start screen's shortcut and More's dot already read `MessagesEntry.isOffered` (set before any
  window) and had no such race. Captures and UI tests missed it: the design fixtures make the model
  on first ask.
- **Chosen:** the picker offers Messages wherever the app does (`isOffered`, or a model already
  here), so the segment is in place from the first frame and nothing pops in. Picking it in the
  moment before the service exists makes the service, as the pill's tap does. A Messages section
  shown before the service (the pane restored on Messages) is empty for that moment and fills with
  a crossfade when the service arrives. Where a picker was still built without Messages (a host
  that does not offer it up front), `SidePaneController.messagesDidArrive` adds the segment when
  the service comes: the others and the pill move on `Motion.selection` while the new segment
  fades in where it lands (Reduce Motion: a crossfade). Every window is told on each connection
  (`startMessagesIfNeeded`); with nothing new it does nothing. Launch waits for nothing.

- **Review (Codex, 2026-12-07): no blocking findings.** P2 (the tests never checked that Messages'
  content fills) fixed: `SidePaneMessagesLaunchTests` now relaunches on Messages and waits for its
  list. P3 left: in right-to-left, a segment added by `messagesDidArrive` while the track also
  changes width moves with the track during its fade. The app never takes that path (the segment
  is there from the first frame wherever Messages is offered).

## Swipe back everywhere Back is (2026-12-07, swipe-back)

- **Problem:** owner, 2026-12-07: "ensure gestures like swiping right going back work in the whole
  app ... look at how iMessage does this and fix it". Measured on `messages` (36c325aa,
  `SwipeBackTests`, iPhone 17): no swipe back on any pushed screen of Plain's sheets (Settings'
  pages, the Passport's Add Friends and Name and Photo), none from a conversation to Messages'
  list, none in Reader. Plain's sheets hide the navigation bar for their pinned header
  (`sheetTitle`), and UIKit turns a stack's swipe back off with its bar. Messages set its own
  delegate on the pop gesture, but before the navigation controller had made it, so it never
  took. Reader is a web view over the page with no swipe of its own, and the opener swipe stood
  down there. Audit: docs/research/gestures-audit.md.
- **Chosen:** iMessage's rules. Every stack keeps both pops, the edge swipe and iOS 26's
  full-width swipe (`interactiveContentPopGestureRecognizer`), through one delegate (`SwipeBack`):
  they begin wherever there is a screen to go back to and no transition runs, both follow the
  finger and a short release stays. In a conversation the swipe right is a reply only when it
  starts on the message itself; elsewhere, and always from the edge, it is Back. In Reader the
  leading edge closes Reader first, as the Back button does, with the opener swipe's motion
  (`Motion.backToOpener` on commit, `Motion.tabSwitch` on a short release, its commit line and
  flick speed). Under the full-screen Messages the browser's own edge swipes stand down. In the
  Duo's side pane Back comes before the pane's swipe toward its edge (history first, as on the
  page's edges); from the list that swipe still closes the pane.
- **Unchanged on purpose:** sheets with no Back close with the system's swipe down; the media
  viewer's own swipe down; full-screen steps that must finish or be cancelled (the scanner, the
  photo crop, onboarding) have no back gesture; Info is a sheet (no member screen to push).
- **Rejected:** a SwiftUI navigation bar kept visible for the swipe (the pinned header exists
  because a compact sheet hides its bar while scrolling, 2026-11-27); a custom pan per screen
  (the system's pop already tracks, cancels, mirrors in right-to-left and works with VoiceOver's
  escape).
- **Review (Codex, 2026-12-07):** code round, no blocking findings in the app code; two test
  findings fixed (swipes start at the sheet's or the pane's own edge, not the window's; Reader is
  checked back in place after a short swipe). Design round on the frame strips: no blank frame,
  shadow break or reversed parallax. Left for the design lead, none from this change: during a
  pop the outgoing screen's pinned header (Back) and the incoming one's (Done) both show, as each
  screen carries its own header; the conversation's composer returns at the end of Info's
  dismissal rather than being uncovered; the system sheet's dimming clears late.
- **Follow-ups (lead, 2026-12-07):**
  - **Messages' headers crossfade with a push or pop**, as the system's bar does: the leaving
    screen's controls and title fade out as the arriving one's fade in (alongside the transition,
    so an interactive pop drives them with the finger and a cancel plays them back), so Back and
    Done never show side by side. Only the controls fade; each screen's paper moves with it.
  - **Reader answers a slow swipe.** The screen-edge recognizer let a slow, deliberate swipe from
    the edge go to the reader page (its text loupe), measured on the iPhone 17 and the Duo's inner
    screen. Reader now has its own pan that starts within `FixedChoices.readerSwipeEdgeZone`
    (24 pt) of the leading edge; the reader page's gestures, taps aside, wait for it there, and it
    fails at once unless the finger goes sideways.
  - **The reply reads where the finger came down** (`shouldReceive`), not the pan's location less
    its translation, which could still be zero when the pan asked: a swipe beside my own message
    became a reply, and one on theirs could miss it (seen as flaky tests).
  - **Left as they are:** the composer at the end of Info's dismissal is uncovered by the sheet,
    not swapped in (read frame by frame); the dimming is the system sheet's own. SwiftUI's pushed
    sheet screens keep both headers during a pop (SwiftUI owns that transition): for the design lead.
  - **Reader's swipe steps aside for a press:** a finger held still at the edge for
    `FixedChoices.readerSwipeHoldLimit` (0.3 s) lets the page's long press (text selection, a
    link's menu) come; the reply pan takes one finger and decides by its touch-down point both
    as it begins and as it starts (Codex round 2: three findings, all fixed).
  - **On the Duo's inner screen** (Device Hub): the side pane's Back, the Passport's pops on its
    centered sheet, Reader and the reply all pass. The pane's leading edge stays the divider's;
    Back in the pane is the swipe across.
## Messages is a button of Plain's own bar (2026-12-07, messages-bar)

- **Owner:** "the side button in the duo outer screen should change when in messages also I want
  to add the messages button to the side bar and equivalent in other screens and take messages out
  from in the three dots menu. this will make it more accessible and that other navigation will be
  pointless at that point. really ensure it fits in well in all screens and phones we support".
- **Chosen:** `PageButton.messages` (`Glyph.messages`) in every bar: the phone bar's trailing
  capsule by the pill (Messages, Tabs, More), the start screen's capsule beside the pill, the top
  bar's trailing group (Messages, Tabs, New Tab, More), the skinny bar, the Duo's vertical bar
  after Back and Forward. Red dot with unread; selected (`messagesShown`, accent) while Messages is
  on screen, where a tap goes back to the page. Beside the Duo's vertical bar (the outer screen,
  where Messages fills the window and the system's bar stays), the page's buttons rest and the
  selected Messages button is the way back.
- **Removed:** the pill's Messages glyph (Site Comments stays), More's dot and the page sheet's
  Messages chip, and the start screen's Messages shortcut. One way in, always in the same place:
  a second way that is sometimes there taught the user nothing (the pill's glyph came and went
  with unread). The start screen's bar has the button, so the shortcut under the mark would only
  repeat it.
- **Private tabs keep it:** Messages is a place, not a page; nothing of the private tab reaches it.
- **Fit:** the phone bar's pill gives the button its 44 pt (the SE's pill is the tightest; captures
  in the lane). Every target stays 44 pt.

## The SE's phone bar: Forward leaves the row, a private pill may drop Not Secure's symbol (2026-12-07)

The lead's call, open to the owner's veto. With the bar's Messages button the SE's pill gave up
44 pt: about 119 pt with Forward showing, and a private page that is not secure read "…lhost".

- **Forward on a narrow phone:** below `FixedChoices.phoneBarForwardMinWidth` (390 pt: the SE and
  the mini, upright) the phone bar has one place for history. Back has it while it can act; then
  Back's long press lists the pages forward in a section of their own after the pages back, and
  the page sheet's address row keeps Forward. With nowhere back (one Back from a tab's second
  page) Forward takes Back's place, so going forward again is still one tap.
  Landscape and every wider phone keep it in the row. Forward is the least used of the bar's
  buttons (Safari 26 hides it until Back is used); the address is used on every page.
- **Not Secure on a private narrow pill:** only on a private page, only when keeping the warning's
  symbol would leave the host fewer than `FixedChoices.privatePillKeepsHostCharacters` (10)
  characters, the symbol goes and the host keeps that room. Acceptable because the warning
  protects the user from typing into an unprotected page they think is someone else's; a host cut
  to five letters is itself the bigger risk (the user can no longer tell where they are). Not
  Secure is still in the page sheet's address row (VoiceOver hears the address itself, http://),
  and the private glass and mark stay. A pill that is not private never drops it: there the symbol stays
  and the host is cut, as before.

## Held sends ask again at each connect (2026-12-07, fix-pending-outbox, hotfix)

- **Why:** owner, TestFlight 2612071607: messages to a friend who had not accepted his request
  stopped going, and kept not going. A DM request lets its sender one `message` bundle until the
  other side accepts (api §8); further sends answer 403 `request_pending`, wait in the outbox
  (state 0) and hold every later send of that conversation behind them, so its order holds. Only
  a `request_accepted` row let them go. Two ways it never came: the accept landed while a send was
  on its way, so that send's `request_pending` (given before the accept) put it back on hold after
  the release had run; or the phone never got the row. Either way the conversation's outbox
  stopped for good, with no POST leaving the phone.
- **Choice:** the server decides, again, at each connect. `requeueUnanswered` (run on every
  connect) moves held sends back to ready: items marked `last_error = 'request_pending'` and, for
  outboxes held by builds before the mark, state-0 items of conversations that still say they wait
  for an accept (`outgoing_request`). One still pending costs one refused POST (the head; the rest
  wait behind it) and is held again. An accept that comes while a send is on its way
  (`acceptsWhileSending`) sends that item again at once instead of holding it. A held send that
  then goes ends the conversation's "Waiting to accept" (`outgoing_request`), since the server
  took it; a request the other side deleted takes it as its new message, and the next held send
  marks the wait again.
- **Not chosen:** letting later sends pass a held one (the server refuses them too while the
  request stands, and order matters after the accept); a timer while connected (a connect comes at
  every return to Plain, and an accept normally arrives as its row).
- **Kept:** a failed message (state 3) never held the ones after it; `HeldSendTests` guards that
  too. An identity change's hold (`waitForKey`, also state 0) in a conversation that waits for an
  accept is resealed at the connect and held again without a POST.

## What waits for an accept says so, and goes by itself (2026-12-07, pending-ux)

- **Why:** owner, TestFlight 2612071607: "cant send messages they aren't going through to
  Gabriela". The hotfix above made held sends go. What was left is what the person sees. A DM
  request takes one message and no attachment until the other side accepts (api §8, §9). A photo
  or a file sent into one was refused at its reserve and shown as "Not sent" with Retry, which
  could only fail again. A link's card kept the room of a picture that never came. A held text
  said "Waiting for them to accept" under the last message only, and nothing in the conversation
  said the request was pending.
- **Photos and files wait, whole.** A reserve refused `request_pending` holds the message: its
  outbox item stays `uploading` (6) with the mark `upload_request_pending`, so the messages sent
  after it wait behind it and the order holds. No upload starts while the mark stands. The
  `request_accepted` row lets it go; so does a connect, after one `GET /v1/conversations/{id}`
  per conversation that holds some shows the other side is no longer `request` (an accept this
  phone missed). The conversation is asked first so a video is not sealed again at every connect
  only to be refused. An accept that lands while a reserve is on its way makes the refusal older
  than it (`acceptCounts`): the item asks again at once. A photo an earlier build failed this way
  (`request_pending` on a failed item, within a day) waits now, with no tap.
- **A link's card into a request goes without its picture, and stays that way.** Its title, host
  and text are the request's message; the recipient sees the request with the link. The picture
  does not follow after the accept. An edit can't add one (an edit carries text only, protocol
  §9), and a second bundle would be a second message, or a new body kind that every earlier build
  shows as "Update Plain". The card opens the page with one tap either way. The sender's own
  bubble drops the picture's room when the upload did not happen (`card_data` loses the aspect and
  the stand-in), so both sides see the same card. This also covers a card whose picture failed for
  want of a network.
- **Not chosen:** keeping the picture on the phone to upload after the accept for a card that was
  itself held (a second link before the accept). It needs the picture stored across launches and
  the body rewritten at release; a link sent while a request is pending is text-only, whichever
  place it has.
- **On the bubble:** a held message shows the clock (`Glyph.waiting`: in Messages the clock means
  waiting to send) under it, and the last held one the words, "Sends when Gabriela accepts". Never
  "Not sent", never Coral, no Retry: nothing failed and nothing is for the person to do. One line,
  not one per bubble (every string earns its place); the clock alone carries the earlier ones, and
  VoiceOver reads the words on each.
- **In the conversation:** "Hasn't accepted yet" under the person's name in the header, where a
  group has its member count. Once, no banner, no button, nothing to dismiss. Not in the
  composer's field: the bubble's line sits right above it and would say the same thing twice.
- **At the accept:** the header's line folds away and the rows close up on `Motion.content`; each
  footer crossfades to its new state (`Motion.crossfadeDuration`). Reduce Motion: a crossfade,
  nothing moves. No haptic: the person did nothing, and the change is on screen.
- **A failed message's tap:** a tap anywhere on a message that did not go (its text, card or
  photo) opens a menu on it with Retry and Delete (`UIEditMenuInteraction`; "Try Again" after a
  Retry that failed, the footer's own word). Before, only the footer's Retry and a long press
  answered, and a tap on a failed card opened its page. The footer's Retry stays one tap.
- **Recommendation, not built: should the server take one card picture with a request?** No, for
  now. A request is the one message a stranger can put in front of someone; today it can only be
  text, so it can't carry an image the recipient did not ask for (the reason attachments wait for
  the accept). A card's picture is whatever the sender's phone uploads, not what the page shows:
  the server can't check it, it is sealed. If the owner wants request cards with pictures later,
  the safe form is: the server takes one `card_image` reserve per request generation (the size
  class it already has), and the recipient's phone does not fetch or show it until the accept.
  That is a server rule, a client rule and a fake-server rule; nothing here blocks it.

## A reinstalled phone keeps the old phone's lists (2026-12-07, fix-pending-outbox, hotfix)

- **Why:** owner, TestFlight 2612071607: after Plain was installed again, every message to a
  friend he had talked with before failed on the phone ("Not sent"), and Retry did nothing. The
  server saw no send. The DM's create commit was signed by the old install's device, which the new
  enrollment removed from the account's list. A new phone's own pin starts at its own enrollment
  list, so to check that commit it fetched the account's earlier lists (api §4
  `devices/history`) at the DM's bootstrap, but kept them in memory only. After a relaunch,
  `chain(of:)` rebuilt the DM from stored commits, found no key for that device and gave up:
  `no_conversation`, a local refusal, on every send and every Retry.
- **Choice:** the earlier lists a bootstrap fetches are saved with the pin (the trust record
  already holds them). `chain(of:)` fetches them itself, once a run per account, when a stored
  commit's actor device is unknown, so a phone already in that state rebuilds the chain at its
  next send. Items that failed with `no_conversation` in the last day go again at each connect,
  like those that had no answer, so the owner's failed message goes after the update without a
  tap.
- **Kept:** the lists are checked as before (`addHistory`: each walks back from the first held
  list by `prev_hash`, signed by its own key); nothing is trusted that was not before. The fetch
  reads the pin again after it answers, so a pin that moved meanwhile is not overwritten.

## Retry answers at once (2026-12-07, fix-pending-outbox, hotfix)

- **Why:** owner: "the ui for retry needs to feel more responsive. feels stuck to me now like it
  does nothing". Retry handed the message back to the engine and waited for its next published
  state; a send refused on the phone itself came back "Not sent" within milliseconds, so the
  line never changed and the tap looked dead.
- **Choice:** the tap is answered by the conversation itself: a light tap haptic and "Sending…"
  with a small spinner in place of "Not sent · Retry", at once, before the engine answers. It stays
  until the send settles: Sent/Delivered as usual, or, when it fails again, "Couldn't send · Try
  Again" (red, Try Again tappable) with the failure haptic. "Sending…" shows at least
  `messagesRetrySettle` (1.2 s), so a refusal that comes back at once never flickers; a message
  still "Not sent" then counts as failed again, also when "Sending" was never published, so a
  tap is never left without an answer. A send that goes shows Sent at once. A second tap while it goes again does nothing more.
- **Kept:** the words stay short (docs/ui-reference.md): no error codes; the reason a send failed
  stays in the log. "Sending…" shows on the retried message wherever it is in the conversation,
  not only the last one.

## No tabs in either list; the mode changes in one crossfade (2026-12-07, private-polish)

Owner feedback, 2026-12-07 (docs/feedback.md). Two changes to private mode, both kept small.

- **A list holding only its fallback has no tabs, whatever the other list holds.** Closing the
  last tab of a list, regular or private, still ends on that list's fallback (a window always
  shows a tab, "Always a tab", 2026-12-01; D3 = A: private stays private), and the model keeps
  that tab, so nothing assumes a list can be empty with a window on screen. What changed is how
  it counts: `TabStore.loneFallback` and `userTabCount` name the case, and the bar
  (`ControlRules.standsForNoTab` now asks "alone in its list", not "alone in the window"), the
  switcher (no card, 0 on its side, its empty state with New Tab / New Private Tab), the
  sidebar (no row), the strip (gone) and `others` all read it. Before, a tab in the other list
  made the fallback a tab like any other: closing the last private tab with regular tabs open
  showed Close Tab, a "+", a New Tab card and "Private 1 tab", which read as a New Private Tab
  ("it just opens a new one"). The Tabs slot stays while the other list has tabs, and the
  switcher still opens on the mode on screen (owner, 2026-11-29), here on its empty list, with the
  other side one tap away. Rejected: hiding Tabs there too (the other list's tabs, locked private
  ones included, would be reachable only through More); opening on the other list (it would
  change what the switcher shows by mode, against the 2026-11-29 rule).
- **A New Tab of a list with no tabs takes its fallback**, also while another list is on screen
  (`offscreenLoneFallback`: New Tab, New Private Tab, the switcher's empty-list button, a link
  arriving), so an empty tab nobody opened never appears beside the new one. Content arriving
  ends the fallback it fills at once, not when the load commits: until then its list counted no
  tabs (TabCloseTests caught it as a flake).
- **The last close rests, keyboard down** (lead, for the owner's "go to the no tabs state",
  2026-12-07): closing a list's last tab, Close All, and the switcher's last card end on the
  fallback's start screen with no field, in both modes. Until then the search field opened there
  (2026-12-01, "the search field still opens after the last close"), which read as a New Tab.
- **The mode changes as one crossfade, 0.35 s ease in and out** (`Motion.modeChangeDuration`,
  `Motion.modeChange`; docs/ui-motion.md §3). `show(_:)` lays a render-server picture of the
  page area (`snapshotView(afterScreenUpdates: false)`) over the panes and fades it out once the
  new tab is on screen; the chrome's material and the ground ease on the same curve
  (`setPrivateChrome`, until now `quick`), and the strip's and sidebar's rows swap in the same
  crossfade (until now 0.18 s). Only the page area is a picture: the pill and the field rising from
  it stay live, so nothing shows twice. The search sheet takes the new mode at once (it is closed
  at the change) and the pill turns in `quick`, as before: on the long ease their glass and blur
  held the old mode's dark through the change and switched in one frame, and the pill's glass set
  at once vanished while it rose (frame strips). The clock's color turns once, halfway, with a
  fade (Codex design round: it flipped three times). Never under the private shield (its panes are private; Codex round 1),
  and dropped before the app switcher's snapshot and on a size change. Entering private is the same motion, so the pair is
  symmetric. Skipped under the switcher (its zoom owns the screen; a crossfade still running ends
  when it opens) and before the launch is done. Reduce Motion keeps it: nothing moves. Rejected:
  a slide of the tab sets (on a phone there is no tab set on screen to slide, and a mode change
  keeps its place, docs/ui-motion.md §4.2); a window-wide `transitionCrossDissolve` (the pill
  rising into the field would show twice). Signpost `tab.privateModeSwitch`.
## Wallet passes from pages (2026-12-07, wallet-passes)

Owner (TestFlight): "I pressed the add to wallet button on a page and it just downloaded the file
and didn't add it to my wallet at all."

- **Cause.** A page's "Add to Apple Wallet" serves a pass (`application/vnd.apple.pkpass`,
  `.pkpass`) or a bundle (`application/vnd.apple.pkpasses`, `.pkpasses`, a zip of passes).
  WebKit can't show either, so `NavigationRules.responseDecision` made it a download like any
  other file, and nothing offered it to Wallet. Safari offers the system's Add sheet.
- **Detection (`WalletPassRules`).** A pass by its type; behind a type that says only "a file"
  (`application/octet-stream`, `binary/octet-stream`, zip types, none), by the `.pkpass` or
  `.pkpasses` name: `Content-Disposition`'s (RFC 6266, `filename*` first) or a link's `download`
  name, else the address's. A page of another type at a pass's address (an HTML error page) stays
  a page. Checked on the navigation's response and again on every `WKDownload` (a `download`
  link, `blob:` and `data:` links, Download File), and on the blob fallback.
- **The pass still downloads, then goes to Wallet.** A main-frame pass becomes a `WKDownload`
  (even where WebKit could show it), so it is fetched in the page's own session: its cookies and a
  POST's answer, which a separate fetch would lose. The navigation stops there, so the page stays
  where it was. The download writes to the staging folder (never Files) and has no Downloads row.
  When it ends, its bytes are read and decoded off the main thread (`WalletPassReader`, at most
  `FixedChoices.walletMaxBytes`; a bundle is unzipped with `ZipReader`, moved from BrowserImport
  to BrowserCore for this, at most `walletMaxPassesPerBundle` passes, and every pass must read).
  Only the sheet runs on the main thread: `PKAddPassesViewController(passes:)`, presented over
  whatever is on screen; the staging file is deleted. iOS 27's `PKAddPassesViewController(
  passesArchiveData:)` reads a bundle itself, but on the main thread, so it is not used.
- **When Wallet can't take it** (PassKit can't read it, it is too big, or the sheet can't show):
  it is saved as a normal download, and its toast says so: "ticket.pkpass is in Downloads. Wallet
  couldn't read it." with Show. A device that can't add passes (`canAddPasses()` false) gets
  the normal download from the start.
- **A tab opened only for the pass** (`target=_blank`, `window.open`) never shows a page: it
  closes after the sheet (or the fallback's download), and its opener shows again, as after a
  page's `window.close()` (`WebViewPool.closeIfBlankPopup`; no Reopen toast).
- **Private tabs:** the same; nothing is kept (no row, no file).
- **No entitlement.** Adding passes through `PKAddPassesViewController` needs none; the Pass
  Type ID entitlement is only for reading the app's own passes from `PKPassLibrary`.
- **Testing.** PassKit refuses any pass not signed through Apple: in the iOS 27.2 simulator an
  unsigned pass and one signed with a throwaway self-signed certificate both fail with
  PKPassKitError 1 ("isn't valid"), and Apple's sample passes are not ours to ship. So the tests
  read the test passes (`tools/wallet-test-passes/make.py`) with a stand-in reader that checks
  their structure only (`WalletPassReader.standIn`; `-PlainTestWalletPasses` in UI tests, Debug
  only), and the UI tests see a stand-in sheet where the system's would be. Detection, the
  download, the fallback with the real reader, the blank tab and private tabs are tested for
  real (`WalletPassTests` in WebEngineTests and PlainUITests). The system sheet itself is
  checked on the device.
- **Signposts:** `wallet.read` (interval, off main), `wallet.show` (event).

## Every reply accepts a DM request, whatever it carries (2026-12-08, messages-audit)

Owner question OQ-55, decided by the lead: fix the media path, do not keep the quirk.

- **The gap.** A text or card reply in a DM request accepted it on this phone and, through its
  bundle, on the server (api §8). A reply with photos, a video or a file did neither. Worse, its
  reserve was refused (`request_pending`, the server's rule for a request's own member too), so
  the reply waited for "Ana to accept" a request Ana had sent: it never went.
- **One path.** `MessagesEngine.replyAccepts` makes the DM active and its peer accepted in the
  transaction that stores any reply (`store` for text and cards, `storeMedia` for photos, videos
  and files). `reserveAttachment` is the one reserve for a reply's photos, files and card
  picture: on `request_pending` in a DM this phone has not asked (`outgoing_request = 0`) and
  that is now active, it calls `POST …/accept` (safe to repeat) and reserves once more. Still
  refused: the other side has not accepted, and the item waits as before. A kill anywhere repeats
  the accept at the next try. A profile photo is not a reply and never accepts.
- **Groups** are unchanged: a group request is accepted with Accept, as before.
- **Wire:** none. Tests: `ReplyAcceptsTests` (text, card with picture, photo, video, file; a
  profile photo never accepts). The fake server now ends the sender's own request on a `message`
  bundle, as the server does.

## Attachment bytes never hold the queue acknowledgement (2026-12-08, messages-audit)

MS-052/MS-058: storage S6.4 and S6.8 said photos up to 2 MB and card pictures are fetched before
their queue row is acknowledged (`queue_hold`); the code acknowledged after the commit without
waiting. The code's design is the right one, with one fix:

- **Why no hold.** The acknowledgement deletes the queue row only. The sealed object stays on the
  server until its own `expires_at` whatever the acknowledgement, so what a kill could lose is the
  ref (id, key, hash), not the object. Photos, videos and files already wrote their ref as a
  `remote` row in the message's transaction, and the next run's transfer loop fetches it.
- **The fix.** A card's picture kept its ref in memory until the fetch ended: a kill after the
  acknowledgement lost the picture for good. Its row (`recordCardImage`) is now written `remote`
  in the message's transaction too, and each run fetches the card pictures still waiting
  (`resumeCardImages`), which also retries one a network failure left (it used to wait forever).
- `queue_hold` stays in the schema, unused. Storage S6.4, S6.7, S6.8 and S12 say so. Test:
  `AckDurabilityTests` (kill after the acknowledgement with the fetch in flight: the card picture
  and a photo both arrive on the next run).

## The app maps Unicode hosts as the server does (2026-12-08, messages-audit)

The server-audit lane pinned the Site Comments host mapping (messages-api.md §16a, "Host
mapping": the URL Standard's domain to ASCII) and the shared vectors
`messages-fixtures/comment-host-idna.json`. The app's side:

- **`CommentHost.ascii(forHost:)`** maps a name with a character outside ASCII through
  Foundation's `URL` host on NFC input (ICU UTS 46, as WebKit maps the page's own address), keeps
  trailing dots as they are, and checks every `xn--` label: it must be valid Punycode
  (`Punycode.decode`, RFC 3492; Foundation has no public decoder) of a label the mapping gives
  back unchanged. An ASCII name is only lowercased. `key(forHost:)` now takes Unicode too (a link
  typed in a comment) and adds the key's label rules: 1 to 63 bytes, no hyphen at either end,
  `--` in places 3 and 4 only in an `xn--` label.
- **Cost.** String work only. A page's address from WebKit is already ASCII, so the Foundation
  step runs only for a Unicode name or an `xn--` label, a few microseconds, once per address.
- **Not taken:** linking ICU's `uidna_*` directly (not public API on iOS) or a bundled UTS 46
  table (a second source of truth to keep current). Foundation passes 63 of the 65 vectors on its
  own; the two others (`xn--a.com`, two trailing dots) are the checks above.
- **Known difference.** The server also accepts `xn--` labels its earlier NFKC rule accepted; the
  app checks the browser rule only, so a link to such a host (none a browser loads) opens no thread.
- Test: `SiteCommentsRulesTests/unicodeHostsMapAsTheServerDoes` (ascii, key, and through a URL).
## Reaction notifications: iMessage-style words, no quote source yet (2026-12-07, reaction-quote)

Owner: "make reactions quote the message like iMessage does".

- **Words:** `Reacted ❤️ to “see you at 8”`; "your photo", "your photos", "your video", "your
  videos", "your photos and videos", "your link"; a caption's or a link's text quoted; a file by
  its caption, else its name. The quote is the first line, sanitized, at most
  `NotificationChoices.reactionQuoteScalars` (80) scalars with "…". Nothing readable: "your
  message". Table and iMessage's words: notifications spec §8, "Reaction quotes".
- **No source in the extension yet.** The reaction body names its target by id; the extension
  never opens the database (storage S3.1, S4.5) and the snapshot holds no messages. The words are
  built and tested behind `reactionText(_:me:target:)`; the extension passes no target, so rows
  say "your message" as before. Two sources are proposed in the spec (a sealed
  `target_preview` in the reaction body, recommended; or a local quote file). Either needs the
  lead's decision: one changes the protocol, the other the storage contract.
- **Owner decision (2026-12-08): keep "your message".** Neither source is built. No quote of the
  message text in a reaction row, so nothing unsent can ever show. Both proposals stay in the spec
  as not chosen.
- **Never "your" for someone else's message.** The server's `quiet` is the sender's claim; the
  row now checks the signed `target_author` and says "Reacted ❤️ to a message" otherwise.
- **A removal pushes nothing.** The sender now sends a reaction removal with `notify: none`
  (the matrix allows both values for a reaction, so the wire is unchanged; protocol §8's sender
  rule now says `quiet` only for an add). Before, a removal went
  `quiet`, and the extension, which cannot show nothing without the filtering entitlement, showed
  "New message".
- **Rejected:** quoting from a copy of the database in the App Group (S3.1 forbids it: a second
  reader of the message store, outside its `secure_delete`).

## Server audit fixes (2026-12-08, server-audit)

An audit for the Android plan (`~/plainbrowserAndroid/docs/inventory/07-server.md` SV-022, SV-023,
plan 05 §2.10) found five server gaps on `dev`. Each was checked against the code first.

- **A report of a `file` message verifies.** The verifier knew `text`, `card`, `media` and `edit`,
  so a file item always printed "Could not be verified" and could never support a ban. It now
  checks the file ref with the app's `FileRef` rules (lowercase RFC 6838 type of 3 to 127 bytes,
  a name of 1 to 255 scalars after the text rules with no `/`, `\`, `:`, line feed, leading dot
  or edge space) under class `message`, and `reports show` prints the type, the name and the
  caption. A flow test reports each kind a client sends.
- **Invite links are minted as `/join#<code>`.** `POST /v1/invites` answered `/join/<code>`, a
  path the web host never served. The `/join` page and the app read the code from the fragment,
  which no server or edge log sees, so the minted link moved to that form, not the page to the
  path. Dormant while the invite gate is off.
- **The Site Comments host mapping is pinned** to the URL Standard's domain to ASCII (UTS #46,
  nontransitional, CheckBidi and CheckJoiners on, CheckHyphens and STD3 off), the mapping a
  browser applies to the host it loads (`messages-api.md` §16a). The server's own NFKC, lowercase
  and Punycode differed from ICU on dotted capital I (`İstanbul.com` gave `istanbul.com`), soft
  hyphen, zero width space, a ZWJ after a virama and a leading combining mark. Only the Unicode
  step changed: an ASCII host is never remapped, and every `xn--` label accepted before is still
  accepted, so no stored key, author tag or `/c#` link changes (plan 05 §2.10's rule). The shared
  vectors `docs/messages-fixtures/comment-host-idna.json` were checked against Foundation's `URL`
  (ICU) on NFC input and agree on every Unicode case.
- **New dependency: `golang.org/x/net` (BSD-3-Clause), for `idna` only**, pinned at v0.58.0, the
  last release that keeps `golang.org/x/text` at the server's v0.41.0. Why: UTS #46 needs the
  Unicode IDNA mapping table; writing it by hand is what drifted. The same authors as
  `golang.org/x/text`, already the server's.
- **Likes follow the account.** The server already kept one row per account and comment;
  `GET /v1/comments/liked` returns the account's liked ids (1,000 a page, newest like first, only
  visible comments). It takes no host, so the read routes stay without an account. No migration.
- **CI runs the server's checks:** a `server` job in `.github/workflows/ci.yml` (Ubuntu) runs
  `go vet ./...` and `server/scripts/test.sh -race ./...` against a throwaway Postgres from the
  runner's own install, on every push to `dev` and nightly.
- **The app's side is another lane** (not changed here): `CommentHost.key(forHost:)` maps a
  Unicode host (NFC, then Foundation's `URL` host) and applies the server's ASCII label rules;
  the app reads `GET /v1/comments/liked`; `MessagesPreview`'s sample invite URL uses `/join#`.
## The pill shows the site (2026-12-07, url-fit)

Owner: "in regular devices like the 14 pro the url gets truncated weird, see if you have a more
elegant way to make it fit". With Back, Forward, the glyphs, Reload, Messages, Tabs and More in
the bar, a 393 pt phone's pill read "…loper.apple.com". The survey is
`docs/research/url-display.md`.

- **Chosen: the whole host while it fits, else the site alone.** The site is the registrable
  domain (the public suffix plus one label): "developer.apple.com" becomes "apple.com",
  "news.bbc.co.uk" becomes "bbc.co.uk". No ellipsis, no half a subdomain. The whole address is one
  tap away, as before. Chromium's guidelines allow exactly this in a narrow bar, and Safari shows
  "just the domain name" by default.
- **The subdomain is dimmed** (`Palette.textSecondary`; the site in the ink) where the whole host
  shows, as Firefox does. The site is the part that says whose page this is, so it is the part
  that stands out.
- **Phishing is the hard rule.** A subdomain is the attacker's to fill: "apple.com.evil.example"
  shows dimmed "apple.com." before "evil.example" where it fits and "evil.example" alone where it
  does not. The pill never shows part of a subdomain, so a trusted name can never sit beside a
  cut. A site's own name is never cut while anything else can give way: Messages, Site Comments
  and Page Appearance yield first (they measured against the host's last ten characters before;
  now against the whole site), and a private page's word "Private" goes first (its mark stays),
  on every pill, not only the phone bar's.
- **A site still too long is drawn smaller, then fades; never an ellipsis** (the lead, after the
  SE's captures: its pill held about eight characters at full size). Once the glyphs have given
  way the host is drawn down to 90% of its size (`FixedChoices.pillHostMinimumScale`: enough for
  "wikipedia.org" on a 375 pt phone, and still the same text to the eye). If it is still wider,
  the text stays whole in the label, keeps its end, and its head fades over 18 pt
  (`pillHostFadeWidth`) behind the lead, which stays whole (`HostLabel`: the private mark and
  word, a lead's symbol). The fade says the name goes on; nothing is cut silently, and no "…"
  stands where letters were. Chrome on Android, Firefox and Brave mark the cut the same way. The
  same label draws hosts with no known site (an IP address), so the pill has one cut mark.
  The scale is the last step before the fade, never used to keep a glyph or a subdomain.
- **The ladder, in order:** lead in words and the whole host; the lead as its symbol and the
  whole host (pill-fit's rule: a word gives way before anything is cut); the site alone, the lead
  in words again if they fit ("Reader — apple.com"), else its symbol; the glyphs yield
  (Messages, Site Comments, Page Appearance); a private page's word goes; the site is drawn
  smaller, to 90%; its head fades. The collapsed bar keeps the form the resting bar chose, so a scroll never
  changes the host. A host sliding in on a bar swipe is in the form it will rest in.
- **`www.` still goes, but never when it is the site itself.** "www.co.uk" and "www.github.io"
  are registrable names; the old rule showed them as "co.uk" and "github.io", a suffix anyone can
  register under. `m.` is a subdomain like any other (dimmed, first to go): Chrome keeps it in
  the address bar on every platform.
- **Hosts with no known site are as before:** IP addresses, localhost, one-label names, names
  whose ending the list does not know (printer.lan) and a public suffix itself (github.io) show
  whole and are cut at the head when they must be. The list's fallback rule (an unknown ending is
  a suffix) is not used: Plain does not vouch for a site it cannot name.
- **The Public Suffix List is in the binary, whole.** A hand-kept set of common endings (co.uk,
  com.au) would be wrong for the rest, and a wrong site is a spoofing risk ("evil.co.uk" as
  "co.uk"). Both sections are used: under a private suffix each name is someone else's site
  ("alice.github.io" is not GitHub's; the top band's `baseDomain` note of 2026-11 hit exactly
  this without a list). `tools/public-suffix/generate.py` writes
  `BrowserCore/PublicSuffixRules.swift`: 10,563 rules as one sorted text (international names in
  their ASCII form, as `URL.host()` gives them), about 150 KB. `PublicSuffixList` does a binary
  search over that text: nothing is loaded, parsed or kept in memory, no file is read, nothing
  runs at launch. A lookup is a few dozen byte comparisons, and `HostDisplay` keeps the answer
  per host (`FixedChoices.hostDisplayCacheLimit`). Layout never asks: the texts are built once per
  `display`, and the form is measured once per text, room and font.
- **Licence:** the list is MPL-2.0. The generated file keeps the MPL header and stays MPL-2.0 (a
  modified copy of the list is still Covered Software). MPL 2.0 §3.3 allows it in a Larger Work
  under other terms, and the AGPL-3.0 is a named Secondary License (§1.12); the FSF lists MPL 2.0
  as compatible with the AGPL 3. The source is named in the file's header. Update: run the
  script and commit; do it with each release, like the cookie banner rules.
- **International names** show in their ASCII form (xn--…), as before: no lookalike letters.
  Only a name in plain ASCII is split at all: a percent-encoded label ("alice.%67ithub.io") or
  raw Unicode would miss its rule, so such a host is shown whole (Codex's security round).
- **Not done, and why:**
  - *Shrinking the font before anything else gives way:* no browser does, and a host whose size
    changes from site to site reads as a fault. It is only the step before the fade.
  - *Reload giving its room on the SE:* it would free 34 pt (four characters), but a control
    that comes and goes by the site's length is worse than a faded head. Open to the lead.
  - *A private page that is not secure dropping its warning triangle for the site* (Codex's
    security round asked for it): the triangle stays while ten characters of the host show, as
    before. A warning is worth more than the faded head of a name, and the fade is not silent.
  - *One history button on 390 to 430 pt phones:* not needed. With the site alone every common
    host fits beside Forward on a 393 pt phone (captures), and Forward in the row is worth more
    than a subdomain. The narrow-phone rule (`phoneBarForwardMinWidth`) is unchanged. Open to
    the owner's veto.
  - *The title instead of the address* (Arc): the title is the page's to write.
- **Known rough, for a follow-up (captures, 2026-12-08):** the SE's pill holds a site of up to
  13 characters whole ("wikipedia.org", drawn smaller); longer ones fade at the head
  ("overflow.com"), and in a private tab the mark costs room, so the fade starts at about ten
  ("ample.com"). On a 393 pt phone a 17-character site fades by a letter or two. The
  owner-approved list of well-known site names (keyed by the exact registrable domain) is not
  built: the lane was handed back under "ship fast", and several of the names are no shorter
  than the room ("Stack Overflow"). Reload giving its room on the SE is the other lever.
- **Tests:** `HostDisplayTests` (multi-part and wildcard suffixes, exceptions, private suffixes,
  international names, IPs, localhost, attack hosts, percent-encoded and over-long names, the
  list's order), `AddressPillSiteFitTests` (every width from 110 to 430 pt in six states: only
  the whole host or the site ever shows, never an ellipsis; the glyphs yield before the scale;
  the scale never goes under 90%; the lead is whole). Captures: `UrlFitCaptureTests`.

- **Signposts:** `wallet.load` (interval, off main, once per process: see "PassKit loads on the
  first pass"), `wallet.read` (interval, off main), `wallet.show` (event).

## PassKit loads on the first pass (2026-12-07, perf-launch)

TestFlight build 2612071923 launched slower and held more memory: the batch A/B against
`perf-baseline` failed on first frame (+14%), search field (+10%), last-tab launch (+15%) and
memory (+4 MB), with every other metric the same.

- **Culprit.** The `wallet-passes` merge (cf6c4a38), alone. Measured against its parent
  (d924df0a) on m6desk, launch tests only, 3 rounds: first frame 512.8 to 572.2 ms (+60.9),
  search field 246.6 to 272.2 ms (+26.2), last-tab launch 357.6 to 406.1 ms (+42.6), memory
  66.5 to 69.9 MB (+3.5). That is the whole regression. The send fix, the bar's Messages
  button, `pending-ux` and the re-download changes cost nothing that the A/B can see.
- **Cause.** `import PassKit` in WebEngine and ShellUI. An import links the framework into the
  app (`otool -L`: `PassKit.framework/PassKit` and `libswiftPassKit.dylib`), so every launch
  loads PassKit and what it needs, and pays for it after `main` too (the intervals start at
  `main`), though only a page's "Add to Apple Wallet" ever uses it. No Wallet code ran at
  launch; the link alone was the cost.
- **Fix.** No app source imports PassKit. `WalletPassKit` (WebEngine) loads it with `dlopen`
  the first time a page serves a pass, off the main thread, once per process, and makes its
  three public calls through the Objective-C runtime: `PKPass(data:)`,
  `PKAddPassesViewController.canAddPasses()` and `PKAddPassesViewController(passes:)`. A pass
  is held as `NSObject`. The sheet's delegate answers `addPassesViewControllerDidFinish:` by
  its selector. `WalletPassReader.canAddPasses` became async (it is the first ask, so it
  loads), and a download cancelled while it waits stays a cancelled download. The feature is
  unchanged for the person.
- **Result.** `scripts/perf-ab.sh perf-baseline --host m6desk` on e14d36f5 (the fix with dev
  c61c2a06 merged in), 5 rounds: every metric the same. First frame 498.6 to 500.8 ms, search
  field 246.8 to 244.5 ms, last-tab launch 348.4 to 351.9 ms, memory 66.5 to 66.5 MB. The
  built app no longer lists PassKit among its libraries (`otool -L`).
- **Why not a weak link or a lazy link.** A weak link still loads the framework at launch when
  it is there. The linker's lazy loading (`-lazy_framework`) is for C functions, not for a framework's
  Objective-C classes, which is all PassKit is to us. A framework of
  our own around PassKit, loaded on demand, would need a new embedded target for three calls.
- **Guards.** `scripts/check.sh --lint` refuses an import of PassKit in app code, in any form
  (the list is `lazy_frameworks`: add a framework there when it is used rarely and costs a
  launch). `WalletPassTests.passKitLoadsOnAskAndAnswersThroughTheRuntime` checks the load, that
  `PKPass(data:)` is reached (PassKit's own error comes back) and that the names used are
  PassKit's. `aPassCancelledWhileWalletIsAskedStaysACancelledDownload` covers the new wait.
  The system sheet with a real, Apple-signed pass is checked on the device, as before.
- **Rule from this.** A system framework that most launches never use is not imported in app
  code. Before a new `import` of one, measure the launch A/B, or load it on first use.
## Messages: typing indicators (2026-12-07, typing lane)

Owner: "can you add typing indicators for single chats and for group chats. note how iMessage
does it to show who is typing in a group chat". And: "ensure the ui is smooth and elegant like
the rest of the app".

- **What shows.** In a conversation, a bubble on the other side's edge under the last message,
  with three dots, in the other side's bubble color and shape. In a group the faces of who is
  typing stand beside it where a message's avatar would, overlapping, up to three
  (`messagesTypingFaces`), the first to start in front. No names in the thread: the faces say
  who, as in iMessage. In the list, the row says it in place of the last message: "Typing…" in
  a DM (the row is the person), "Ana is typing…", "Ana and Leo are typing…" or "3 people are
  typing…" in a group; a pinned person's name line says "Typing…". Words in the list, not dots:
  a list of loops would move all the time, and a row must be readable by VoiceOver.
- **Transport: the protocol's `ephemeral` class, which was specified and built on the server
  from the start but never used by the app** (protocol §8, §9 `typing`; api §10). One
  end-to-end encrypted envelope per device of the other members, body `{"t":"typing","on":bool}`,
  signed and sealed like a message, padded to one size (528 bytes), posted to
  `POST /v1/conversations/{id}/typing`. The server relays it to open streams only: it is never
  queued, never pushed, never counted, and nothing about it is stored on either phone (memory
  only, gone with the stream). Chosen over a `control` bundle like receipts: a control bundle is
  queued for 30 days, takes a `seq`, wakes the outbox and reaches closed apps hours later, all
  wrong for a signal that is stale in seconds. The server sees that an account is typing in a
  conversation, as it sees that it sends; it cannot read the body, and "typing" and "stopped"
  are the same size. The account's own other devices are not told.
- **When a signal goes** (`TypingRules`, values in `FixedChoices`): the first keystroke sends
  "typing"; while typing continues one more goes at most every 5 s (`messagesTypingRefresh`),
  never one per keystroke; "stopped" goes when the field is cleared, the conversation leaves the
  screen or Plain leaves the foreground. Sending a message sends no "stopped": the message
  itself ends the bubble on the other side, one request fewer. Two signals of a conversation are
  never closer than 3.5 s (`messagesTypingMinGap`; the server takes one per 3 s), so a "stopped"
  inside the gap waits for its end and nothing is ever refused. The receiver drops a bubble 10 s
  after its last "typing" (`messagesTypingTimeout`: two refreshes, so one lost signal changes
  nothing). A "stopped" the other side no longer needs (10 s passed) is not sent. A signal is
  never retried. The service tells the engine about keystrokes at most once a second, so a
  keystroke costs the main thread a dictionary lookup.
- **Who never gets one, and whose never shows.** Checked on both phones, so neither relies on
  the other or on the server: only an accepted conversation, never a request in either
  direction (a request must not learn that its target is there); never to or from a blocked
  person (in a group the blocked member is left out of the audience, and theirs is dropped);
  never to someone whose key change waits for Accept (as a message leaves them out); never in a
  group this account left. The server drops typing between blocked accounts already; it now
  also drops it to and from a member whose conversation is a request (`typing.go`, flow test
  `TestTypingInRequests`; the answer is the same 202). That is defense in depth: the app's rules
  hold without it, so the app does not wait for the deploy.
- **No new setting: typing follows Read Receipts.** Off means this account neither sends nor
  shows typing. Why not always on, as iMessage: a typing bubble says "I have your message open
  right now", which is more than a read receipt says, so someone who turned Read Receipts off
  would be telling what they chose not to tell. Why not its own switch: Plain adds a setting
  only when no single default can be right, and one privacy choice ("tell others what I am
  doing in a conversation") covers both. It is reciprocal like receipts (others' Read shows
  only while this account sends its own), and like them it is off on a new phone until the
  account's choice has been read. The row keeps its name and gains no words.
- **Checks on a signal received.** The full opening of protocol §8 (steps 4 to 10) against the
  current device list and the receive state, plus: what the stream said about it (conversation,
  sender account and device) must be what the sender signed; it must be newer than the last
  signal from that device in that conversation (typing has no replay record, so this is what
  keeps a replayed "typing" from bringing a bubble back); the gates above. A device this phone
  does not know yet has its list read once, at most once an hour per person. Every failure
  drops the signal silently: nothing is stored, shown or answered.
- **Old builds ignore it.** Every build since Messages shipped reads the stream's `typing`
  event and drops it before opening it (`readStream`: `case .heartbeat, .typing, .unknown,
  .malformed: break`, checked at the released tag and on `dev`), and `typing` has been a known
  body kind since protocol v1. So no version or capability gate: an old build shows nothing and
  sends nothing, and a new one simply never sees a bubble from it.
- **Motion** (docs/ui-motion.md §3). The bubble is not a row: it sits in room the layout keeps
  under the rows (`ChatCollectionLayout.footer`), so a signal never measures a message again.
  Arriving: it grows from the corner by the avatar's side (0.6 to 1) and fades in while the
  history rises by its height, all on `Motion.content`; reading further up, it takes its room
  below and nothing on screen moves. A message from the person typing takes the bubble's place:
  the engine ends the bubble as the message is published, the bubble holds its place up to 0.3 s
  (`messagesTypingHandoff`) for it, and then the message fades in where the bubble is while the
  bubble fades out, with no rise from the composer. Leaving with no message: the ink goes and
  the bubble folds back toward its corner (`stepFadeOut`), then its room closes on
  `Motion.content`. A second person joining: their face fades in and the bubble makes room on
  `Motion.content`. The dots: `Motion.typingDot…`, one wave every 1.2 s, each dot rising 3 pt
  and coming to full ink 0.16 s after the one before, at rest between; one Core Animation loop
  capped at 60 frames a second, running only while the bubble is in a window. Reduce Motion:
  the dots stand still, and every move is the crossfade.
- **Signposts:** `messages.typingSend` (interval, off main), `messages.typingReceive` (event),
  `messages.typingBubble` (interval: "in", "out", "message").
- **Tests.** `TypingTests` (engine, fake server): start, refresh, stop, the stop inside the gap,
  the timeout, a message in the bubble's place with no "stopped", backgrounding and a lost
  stream, a group with two typers in order, nothing to or from a request or a blocked person
  (also when a client or a server sends anyway), Read Receipts off, and that a signal, a replay
  and an unreadable one store nothing. `LiveRoundTripTests/typingReachesTheOtherPhone` (dev
  server). `TestTypingInRequests`, `TestTyping`, `TestBlocks` (server). Captures and strips:
  `MessagesTypingCaptureTests` on the `typing` fixture.

## Site Comment hearts follow the account (2026-12-08, messages-audit; FE-136)

The server's `GET /v1/comments/liked` (api §16a, server-audit lane) gives the account's liked
ids. The app's side:

- **`CommentLikes` is a cache of it.** `refresh` fetches the pages (1,000 each, newest like
  first, up to the cache's 5,000) and replaces the stored list. A tap answered while the pages
  came is kept as answered (each answer carries a generation newer than the refresh's start), so
  no like is lost to a refresh that began before it. A failed refresh changes nothing. A sign-out
  or Clear History and Data while it ran keeps nothing. The old per-phone file is the cache's
  first contents and is replaced at the first refresh: every id in it was a server answer, so the
  server's list already holds the ones still visible.
- **When.** 5 s after launch (`commentsLikesLaunchDelay`), at every sign-in, and when Plain comes
  to the front if the last refresh is an hour old (`commentsLikesRefresh`). Never when a sheet
  opens, so the call's timing says nothing about which site is read; the reads stay without an
  account. Off the main thread (actors).
- The open sheet keeps the hearts it drew; the next page or opening reads the refreshed cache.
- Tests: `SiteCommentsClientTests` (`theLikedListGoesSignedInAndPages`,
  `aRefreshReplacesThePhonesHeartsWithTheAccounts`, `aRefreshNeverLosesATapAnsweredMeanwhile`).
## People Nearby lives in Add Friends only; the Passport's drop-down code is gone (2026-12-08, small-fixes)

- **What was there:** since Add Friends (fa807475, 2026-12-07) the Passport's home no longer showed
  the People Nearby drop-down, but its view (`NearbySection`), its lifecycle modifier and the
  state behind it in `PassportNearby` (`isExpanded`, `toggle()`, `setVisible`, `setActive`,
  `adds`/`AddState`) stayed, along with a capture test that always skipped. Nothing on screen used
  them; only the failure wording was read, by Add Friends.
- **Removed, not rebuilt on the Passport:** the Passport's home is the account and your card; Add
  Friends already holds every way to add someone, People Nearby included. A second live Nearby
  section there would show the same people, ask for Local Network from two places and need two
  owners of when the radio runs. docs/state-rules.md: a control earns its place in the current
  state, and Add Friends is one tap away from the Passport.
- **One owner:** `PassportNearby` keeps the shared state (the session, each person's relation,
  live adds); it runs while a screen says `setShown(true)`. Add Friends says so while it is on
  screen, uncovered and Plain is in front, and is the only caller. The failure line moved to
  `AddFriendsWording.nearbyFailed`.
