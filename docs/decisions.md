# Decisions

What Plain chose, why, and the trap to avoid. Only decisions that hold in today's code are here; git has the history. Code and other docs cite a section by its title.

A new decision goes under its area, in a few sentences. When it replaces an older one, change that section instead of adding a second.

## Contents

- [Foundations: shell, storage, build and tests](#foundations-shell-storage-build-and-tests)
  - [UIKit shell, SwiftUI for leaf screens, no TCA](#uikit-shell-swiftui-for-leaf-screens-no-tca)
  - [XcodeGen and one local package](#xcodegen-and-one-local-package)
  - [Deployment target iOS 27.2](#deployment-target-ios-272)
  - [Signpost names in their own module](#signpost-names-in-their-own-module)
  - [PlainSQLite replaces GRDB](#plainsqlite-replaces-grdb)
  - [PlainSQLite, Plain's own SQLite layer](#plainsqlite-plains-own-sqlite-layer)
  - [One history writer](#one-history-writer)
  - [Launch screen is a plain color, not the brand gradient](#launch-screen-is-a-plain-color-not-the-brand-gradient)
  - [Launch: the last tab first](#launch-the-last-tab-first)
  - [Launch: what the first frame doesn't need](#launch-what-the-first-frame-doesnt-need)
  - [PassKit loads on the first pass](#passkit-loads-on-the-first-pass)
  - [The launch cookie check asks for every cookie](#the-launch-cookie-check-asks-for-every-cookie)
  - [Launch: the first-frame trims, and a ratchet per OS build](#launch-the-first-frame-trims-and-a-ratchet-per-os-build)
  - [Return, and the start screen's card: what the main thread does](#return-and-the-start-screens-card-what-the-main-thread-does)
  - [Speed choices that hold](#speed-choices-that-hold)
  - [A control never stores the state it shows](#a-control-never-stores-the-state-it-shows)
  - [Bridged completions: required work never waits on the bridge](#bridged-completions-required-work-never-waits-on-the-bridge)
  - [No file lock across a suspension](#no-file-lock-across-a-suspension)
  - [UI test idle stalls: UIKit's, not Plain's](#ui-test-idle-stalls-uikits-not-plains)
  - [⌘-key UI tests on the Duo simulator](#-key-ui-tests-on-the-duo-simulator)
  - [Writing UI tests that hold](#writing-ui-tests-that-hold)
  - [A turn keeps the reader's place](#a-turn-keeps-the-readers-place)
  - [Stop always stops](#stop-always-stops)
  - [Server time reads the `Date` header with Foundation's HTTP format style](#server-time-reads-the-date-header-with-foundations-http-format-style)
  - [Simulators: one set per test slot](#simulators-one-set-per-test-slot)
  - [GitHub's Macs are one more test machine](#githubs-macs-are-one-more-test-machine)
  - [TestFlight and App Store builds come from GitHub's Macs](#testflight-and-app-store-builds-come-from-githubs-macs)
  - [Swipe back everywhere Back is](#swipe-back-everywhere-back-is)
- [Web engine and content blocking](#web-engine-and-content-blocking)
  - [Content blocking lists](#content-blocking-lists)
  - [Open Anyway on a page Plain blocked](#open-anyway-on-a-page-plain-blocked)
  - [Cookie banners: DuckDuckGo autoconsent, reject first](#cookie-banners-duckduckgo-autoconsent-reject-first)
  - [Cookie banners: the engine only where a banner is](#cookie-banners-the-engine-only-where-a-banner-is)
  - [Privacy Report](#privacy-report)
  - [Web engine: tab tiers, handlers and seams](#web-engine-tab-tiers-handlers-and-seams)
  - [Tab model and persistence](#tab-model-and-persistence)
  - [How the shell and the engine meet](#how-the-shell-and-the-engine-meet)
  - [A permission answer and Clear History and Data](#a-permission-answer-and-clear-history-and-data)
  - [One permission question at a time for a site](#one-permission-question-at-a-time-for-a-site)
  - [A question nobody answered](#a-question-nobody-answered)
  - [Sign-in: passkeys, passwords and the web-browser entitlement](#sign-in-passkeys-passwords-and-the-web-browser-entitlement)
  - [Logins survive the app being ended](#logins-survive-the-app-being-ended)
  - [Links that belong to an app](#links-that-belong-to-an-app)
  - [A link from outside never exposes Messages](#a-link-from-outside-never-exposes-messages)
  - [A chat's link opens one new tab](#a-chats-link-opens-one-new-tab)
  - [An address that can't be found: correct, suggest or search](#an-address-that-cant-be-found-correct-suggest-or-search)
  - [Pop-ups: held back without a tap, said once, allowed per site](#pop-ups-held-back-without-a-tap-said-once-allowed-per-site)
  - [Fullscreen video: the native player, as Safari on iPhone](#fullscreen-video-the-native-player-as-safari-on-iphone)
  - [Duo inner screen: the site Safari gets, so video fullscreen is the native player](#duo-inner-screen-the-site-safari-gets-so-video-fullscreen-is-the-native-player)
  - [Desktop or mobile across the fold](#desktop-or-mobile-across-the-fold)
  - [Screen Time website limits: WebKit's own controller](#screen-time-website-limits-webkits-own-controller)
  - [A tab shows its own ground until its page paints](#a-tab-shows-its-own-ground-until-its-page-paints)
- [What Plain does with a page](#what-plain-does-with-a-page)
  - [Reader: Mozilla Readability 0.6.0, own content world, no reader settings](#reader-mozilla-readability-060-own-content-world-no-reader-settings)
  - [Listen to Page](#listen-to-page)
  - [Translate Page: Apple Translation, text nodes in place](#translate-page-apple-translation-text-nodes-in-place)
  - [Print and Save as PDF: the print formatter, paginated](#print-and-save-as-pdf-the-print-formatter-paginated)
  - [Hide Distracting Items and Full Page screenshots](#hide-distracting-items-and-full-page-screenshots)
  - [Wallet passes from pages](#wallet-passes-from-pages)
  - [Calendar, contact and AR files](#calendar-contact-and-ar-files)
  - [AutoFill for addresses and cards](#autofill-for-addresses-and-cards)
  - [AutoFill's capsule leaves the page's next control clear](#autofills-capsule-leaves-the-pages-next-control-clear)
  - [AutoFill's capsule at its first show](#autofills-capsule-at-its-first-show)
  - [The pill shows the site](#the-pill-shows-the-site)
  - [International hosts in the pill](#international-hosts-in-the-pill)
  - [Short tab titles](#short-tab-titles)
  - [Default page zoom: left as it is, 100% unless the site has its own](#default-page-zoom-left-as-it-is-100-unless-the-site-has-its-own)
  - [Phone numbers and addresses in pages](#phone-numbers-and-addresses-in-pages)
  - [The image menu](#the-image-menu)
  - [Link tracking parameters](#link-tracking-parameters)
  - [Downloads and names](#downloads-and-names)
- [Appearance, paper and shared surfaces](#appearance-paper-and-shared-surfaces)
  - [Page appearance: Dark, Light or Off for websites, learned from the first pick](#page-appearance-dark-light-or-off-for-websites-learned-from-the-first-pick)
  - [Page appearance works both ways: Light lightens dark-only sites](#page-appearance-works-both-ways-light-lightens-dark-only-sites)
  - [Page appearance: polish bucket B7](#page-appearance-polish-bucket-b7)
  - [Dark pages: known limits](#dark-pages-known-limits)
  - [The status area over a page darkened in place](#the-status-area-over-a-page-darkened-in-place)
  - [Appearance is applied to windows](#appearance-is-applied-to-windows)
  - [The page's obscured top follows the band](#the-pages-obscured-top-follows-the-band)
  - [The page's top inset never follows the bar](#the-pages-top-inset-never-follows-the-bar)
  - [Paper texture](#paper-texture)
  - [Sheets on paper](#sheets-on-paper)
  - [The page sheet's popover is one paper surface](#the-page-sheets-popover-is-one-paper-surface)
  - [What floats over the page centers on the page, not on the pill](#what-floats-over-the-page-centers-on-the-page-not-on-the-pill)
  - [One toast](#one-toast)
  - [A message while Plain is in front shows as a sticker](#a-message-while-plain-is-in-front-shows-as-a-sticker)
  - [The clock over a private window is the color for what covers it](#the-clock-over-a-private-window-is-the-color-for-what-covers-it)
  - [Second layout pass: one text size per sheet, and bars that fit](#second-layout-pass-one-text-size-per-sheet-and-bars-that-fit)
  - [Glyphs and motion: one reference, `Glyph` and motion by kind](#glyphs-and-motion-one-reference-glyph-and-motion-by-kind)
  - [Haptics under Reduce Motion: what reports stays, what is scored to motion goes](#haptics-under-reduce-motion-what-reports-stays-what-is-scored-to-motion-goes)
  - [The brand's sun: a real low sun, one recipe everywhere](#the-brands-sun-a-real-low-sun-one-recipe-everywhere)
- [The bars, on every screen](#the-bars-on-every-screen)
  - [Shell chrome: bottom pill, vertical bar, no-relayout collapse](#shell-chrome-bottom-pill-vertical-bar-no-relayout-collapse)
  - [Toolbar snap, page inset and glass container](#toolbar-snap-page-inset-and-glass-container)
  - [Scroll chrome: expanded, pill, hidden](#scroll-chrome-expanded-pill-hidden)
  - [The bar's collapse follows the finger](#the-bars-collapse-follows-the-finger)
  - [The phone bar is one row](#the-phone-bar-is-one-row)
  - [The phone bar's grabber: Tabs leaves the row](#the-phone-bars-grabber-tabs-leaves-the-row)
  - [The SE's phone bar: Forward leaves the row, a private pill may drop Not Secure's symbol](#the-ses-phone-bar-forward-leaves-the-row-a-private-pill-may-drop-not-secures-symbol)
  - [The pill's lead word gives way to its symbol, never to a cut](#the-pills-lead-word-gives-way-to-its-symbol-never-to-a-cut)
  - [Reload in the pill](#reload-in-the-pill)
  - [Reload yields when the name does not fit](#reload-yields-when-the-name-does-not-fit)
  - [A pull to refresh lands at the top](#a-pull-to-refresh-lands-at-the-top)
  - [More looks like More](#more-looks-like-more)
  - [Haptic-free commands and VoiceOver order](#haptic-free-commands-and-voiceover-order)
  - [Large Content Viewer: every fixed-size glyph in the chrome](#large-content-viewer-every-fixed-size-glyph-in-the-chrome)
  - [The side bar on the Duo's outer screen](#the-side-bar-on-the-duos-outer-screen)
  - [The top bar](#the-top-bar)
  - [Tabs on the bar](#tabs-on-the-bar)
  - [The tab strip collapses with the address field](#the-tab-strip-collapses-with-the-address-field)
  - [The tabs come back on a move up](#the-tabs-come-back-on-a-move-up)
  - [Tabs on the bar: the bar coming back mid-page pushes the page](#tabs-on-the-bar-the-bar-coming-back-mid-page-pushes-the-page)
  - [A smooth scroll to the top](#a-smooth-scroll-to-the-top)
  - [Search sheet and field motion](#search-sheet-and-field-motion)
  - [A page covered by Messages: the bar belongs to the page](#a-page-covered-by-messages-the-bar-belongs-to-the-page)
  - [Sheets and popovers from the bar](#sheets-and-popovers-from-the-bar)
  - [iPad: the Duo's inner screen](#ipad-the-duos-inner-screen)
  - [The line stays under the bar through a fold](#the-line-stays-under-the-bar-through-a-fold)
  - [Frameless: only the page](#frameless-only-the-page)
  - [Frameless: the frame opens](#frameless-the-frame-opens)
  - [A phone on its side](#a-phone-on-its-side)
  - [Post View runs behind the address bar](#post-view-runs-behind-the-address-bar)
- [Tabs and the switcher](#tabs-and-the-switcher)
  - [An empty tab is a tab](#an-empty-tab-is-a-tab)
  - [New Tab stays; the strip's fade lifts when tabs fit; each split half closes; every list close is ⌘W's](#new-tab-stays-the-strips-fade-lifts-when-tabs-fit-each-split-half-closes-every-list-close-is-ws)
  - [Always a tab: the fallback empty tab](#always-a-tab-the-fallback-empty-tab)
  - [No New Tabs nobody opened](#no-new-tabs-nobody-opened)
  - [No tabs in either list; the mode changes in one crossfade](#no-tabs-in-either-list-the-mode-changes-in-one-crossfade)
  - [New Tab with no tabs, and a start screen that never loses its buttons](#new-tab-with-no-tabs-and-a-start-screen-that-never-loses-its-buttons)
  - [Switch to Tab closes the empty tab it started from](#switch-to-tab-closes-the-empty-tab-it-started-from)
  - [One close for every surface; tab undo off in private](#one-close-for-every-surface-tab-undo-off-in-private)
  - [Close Other Tabs](#close-other-tabs)
  - [Archive after a week, for everyone](#archive-after-a-week-for-everyone)
  - [The archive clears itself after 30 days](#the-archive-clears-itself-after-30-days)
  - [An archived tab leaves the archive once](#an-archived-tab-leaves-the-archive-once)
  - [Find an open tab](#find-an-open-tab)
  - [Tab gallery: the app-switcher cascade on a plain scroll view](#tab-gallery-the-app-switcher-cascade-on-a-plain-scroll-view)
  - [Duo inner: bigger cards](#duo-inner-bigger-cards)
  - [Tab cards follow the finger](#tab-cards-follow-the-finger)
  - [A close button on every tab card](#a-close-button-on-every-tab-card)
  - [The switcher has no New Tab card](#the-switcher-has-no-new-tab-card)
  - [Switcher open and close keep one stacking order](#switcher-open-and-close-keep-one-stacking-order)
  - [Motion that answers at once: the switcher's zoom, its flick, the rest of the springs](#motion-that-answers-at-once-the-switchers-zoom-its-flick-the-rest-of-the-springs)
  - [Under a finger the switcher's page is set, not animated; its release is sampled each frame](#under-a-finger-the-switchers-page-is-set-not-animated-its-release-is-sampled-each-frame)
  - [The switcher opens on the mode on screen](#the-switcher-opens-on-the-mode-on-screen)
  - [The switcher's bar stands still](#the-switchers-bar-stands-still)
  - [The switcher's backlog pass](#the-switchers-backlog-pass)
  - [Empty-tab cards are drawn at rest](#empty-tab-cards-are-drawn-at-rest)
  - [A tab never shown draws its site; the switcher says when tabs were archived](#a-tab-never-shown-draws-its-site-the-switcher-says-when-tabs-were-archived)
  - [A tab opens with its card's own face](#a-tab-opens-with-its-cards-own-face)
  - [Site icons](#site-icons)
  - [Site icons in their own shape](#site-icons-in-their-own-shape)
- [Tab strip, sidebar and private mode's place](#tab-strip-sidebar-and-private-modes-place)
  - [Tab Layout](#tab-layout)
  - [The skinny bar and the full sidebar](#the-skinny-bar-and-the-full-sidebar)
  - [Duo inner screen: the sidebar, in both orientations](#duo-inner-screen-the-sidebar-in-both-orientations)
  - [The lifted tab](#the-lifted-tab)
  - [Tab strip polish: one reload per action, "+N" at its edges, tabs as wide as their titles](#tab-strip-polish-one-reload-per-action-n-at-its-edges-tabs-as-wide-as-their-titles)
  - [The strip and sidebar's last polish: ink, leaving, the cut edge, the landing](#the-strip-and-sidebars-last-polish-ink-leaving-the-cut-edge-the-landing)
  - [No mode switch on the strip or in the sidebar](#no-mode-switch-on-the-strip-or-in-the-sidebar)
  - [Sidebar rows: right-to-left, accessibility sizes, the split's gestures](#sidebar-rows-right-to-left-accessibility-sizes-the-splits-gestures)
- [Splits, panes and the side pane](#splits-panes-and-the-side-pane)
  - [M3 Duo layouts: panes, side tabs, folds](#m3-duo-layouts-panes-side-tabs-folds)
  - [A split is one tab entry; closing a half ends it; the tab list stays once shown](#a-split-is-one-tab-entry-closing-a-half-ends-it-the-tab-list-stays-once-shown)
  - [Splits are list entries; one card in the wide switcher; an empty pane never closes its partner](#splits-are-list-entries-one-card-in-the-wide-switcher-an-empty-pane-never-closes-its-partner)
  - [A split takes one entry's space everywhere](#a-split-takes-one-entrys-space-everywhere)
  - [Sidebar: drag a tab onto another to split, pinch apart to separate](#sidebar-drag-a-tab-onto-another-to-split-pinch-apart-to-separate)
  - [A reopened split keeps its focus](#a-reopened-split-keeps-its-focus)
  - [Split focus: the other pane dims, no border](#split-focus-the-other-pane-dims-no-border)
  - [Duo inner screen: the side pane](#duo-inner-screen-the-side-pane)
  - [The side pane's divider: resize, rests, take-over](#the-side-panes-divider-resize-rests-take-over)
  - [The side pane's picker](#the-side-panes-picker)
  - [The side pane offers Messages from the first frame](#the-side-pane-offers-messages-from-the-first-frame)
  - [The side pane's header on the status line](#the-side-panes-header-on-the-status-line)
  - [The tab switcher has the window to itself: the side pane is put away](#the-tab-switcher-has-the-window-to-itself-the-side-pane-is-put-away)
- [Windows and profiles](#windows-and-profiles)
  - [Open in New Window: one tab store, a scene per window](#open-in-new-window-one-tab-store-a-scene-per-window)
  - [Profiles, no tab groups](#profiles-no-tab-groups)
  - [The window's profile changes only by an explicit pick](#the-windows-profile-changes-only-by-an-explicit-pick)
  - [Tabs, windows and the bar: audit fixes](#tabs-windows-and-the-bar-audit-fixes)
  - [Offers wait for menus](#offers-wait-for-menus)
- [The address field and search](#the-address-field-and-search)
  - [Typing loads in the same tab](#typing-loads-in-the-same-tab)
  - [The page's address in the field](#the-pages-address-in-the-field)
  - [Search sheet: the pill grows into it](#search-sheet-the-pill-grows-into-it)
  - [Search sheet: rows scroll, Messages beside the field on an empty tab](#search-sheet-rows-scroll-messages-beside-the-field-on-an-empty-tab)
  - [Search field](#search-field)
  - [The search field's options](#the-search-fields-options)
  - [Inline completion in the address field](#inline-completion-in-the-address-field)
  - [Frecency-ordered history index](#frecency-ordered-history-index)
  - [Open Copied Link's Paste button is whole](#open-copied-links-paste-button-is-whole)
  - [Safari's gestures and keys](#safaris-gestures-and-keys)
- [Private browsing](#private-browsing)
  - [Private mode you can't miss](#private-mode-you-cant-miss)
  - [Private as a clear mode on wide screens, in Night and Horizon](#private-as-a-clear-mode-on-wide-screens-in-night-and-horizon)
  - [A dismissal never changes the mode](#a-dismissal-never-changes-the-mode)
  - [Private rules: Leave Private in More, closing stays private, one Close All question](#private-rules-leave-private-in-more-closing-stays-private-one-close-all-question)
  - [Private tabs lock when you leave](#private-tabs-lock-when-you-leave)
  - [Private tabs come back, locked](#private-tabs-come-back-locked)
  - [Private pours in as ink](#private-pours-in-as-ink)
  - [Private folds, profiles turn](#private-folds-profiles-turn)
  - [Private in black paper](#private-in-black-paper)
  - [Private in Pine, with its own mark](#private-in-pine-with-its-own-mark)
  - [The private phone bar: one glyph colour, the word kept on pages that are not secure](#the-private-phone-bar-one-glyph-colour-the-word-kept-on-pages-that-are-not-secure)
- [App icon and brand](#app-icon-and-brand)
  - [App icon: the Coin mark](#app-icon-the-coin-mark)
  - [App icons: the Home Screen shows the picker's art](#app-icons-the-home-screen-shows-the-pickers-art)
  - [The countdown card wears the app icon's colors](#the-countdown-card-wears-the-app-icons-colors)
- [Splash, intro and the first days](#splash-intro-and-the-first-days)
  - [The launch splash](#the-launch-splash)
  - [First-run intro](#first-run-intro)
  - [Update intros, and Messages in the intro](#update-intros-and-messages-in-the-intro)
  - [The default browser](#the-default-browser)
  - [The start screen, pressed into the paper](#the-start-screen-pressed-into-the-paper)
  - [Music in the intros](#music-in-the-intros)
  - [Haptics: abundant yet purposeful](#haptics-abundant-yet-purposeful)
  - [Haptics, phases 3 to 5](#haptics-phases-3-to-5)
  - [One circle for every button that turns on](#one-circle-for-every-button-that-turns-on)
- [Summaries, dictation and the page sheet](#summaries-dictation-and-the-page-sheet)
  - [On-device AI: Browse for Me and Summarize Page](#on-device-ai-browse-for-me-and-summarize-page)
  - [Browse for Me result source](#browse-for-me-result-source)
  - [Summaries: text answers so news isn't refused; every failure avoided or recovered first](#summaries-text-answers-so-news-isnt-refused-every-failure-avoided-or-recovered-first)
  - [Summaries: the model declines with Plain's mark, not in its own words](#summaries-the-model-declines-with-plains-mark-not-in-its-own-words)
  - [Summaries: every failure in Plain's words, pinch to summarize, tips for updaters](#summaries-every-failure-in-plains-words-pinch-to-summarize-tips-for-updaters)
  - [Reporting a summary](#reporting-a-summary)
  - [Dictate waits for the person](#dictate-waits-for-the-person)
  - [Dictate answers every tap](#dictate-answers-every-tap)
  - [Dictate asks again after a no](#dictate-asks-again-after-a-no)
  - [The page sheet, simplified](#the-page-sheet-simplified)
  - [Address focus and the page sheet: Arc's two intents](#address-focus-and-the-page-sheet-arcs-two-intents)
  - [Switched-off features: one quiet line at the moment of need](#switched-off-features-one-quiet-line-at-the-moment-of-need)
  - [Settings: no explanatory footers](#settings-no-explanatory-footers)
  - [Settings, simplified: the person first, rows in cards](#settings-simplified-the-person-first-rows-in-cards)
- [Things people keep](#things-people-keep)
  - [Bookmarks and the reading list](#bookmarks-and-the-reading-list)
  - [Downloads list: kept, findable, files only when finished](#downloads-list-kept-findable-files-only-when-finished)
  - [Import from another browser](#import-from-another-browser)
  - [iCloud sync](#icloud-sync)
  - [iCloud tabs: other devices are hidden, never deleted](#icloud-tabs-other-devices-are-hidden-never-deleted)
  - [System integration: intents, Spotlight, widgets, controls, Handoff](#system-integration-intents-spotlight-widgets-controls-handoff)
  - [Spotlight: no pages](#spotlight-no-pages)
  - [Share sheet: Read Later and Add to Favorites](#share-sheet-read-later-and-add-to-favorites)
  - [Share sheet: a card sized to its content](#share-sheet-a-card-sized-to-its-content)
  - [Add to Home Screen: the system's action in the share sheet](#add-to-home-screen-the-systems-action-in-the-share-sheet)
  - [Package tracking codes](#package-tracking-codes)
  - [Packages, polished](#packages-polished)
  - [Packages from a carrier's page](#packages-from-a-carriers-page)
  - [Packages' update intro](#packages-update-intro)
- [Posts from other sites](#posts-from-other-sites)
  - [Post View](#post-view)
  - [Post View, more sites](#post-view-more-sites)
  - [Post View: a link from outside loads its page](#post-view-a-link-from-outside-loads-its-page)
  - [The post viewer](#the-post-viewer)
  - [A post over a chat ends at the closed Duo's column](#a-post-over-a-chat-ends-at-the-closed-duos-column)
  - [Post previews: every shared link gets its card](#post-previews-every-shared-link-gets-its-card)
- [Language](#language)
  - [Localization: one String Catalog, Spanish first](#localization-one-string-catalog-spanish-first)
  - [Spanish brought up to 1.0.1](#spanish-brought-up-to-101)
- [Small things](#small-things)
  - [UX audit leftovers: legibility, landscape, Back to the opener, errors](#ux-audit-leftovers-legibility-landscape-back-to-the-opener-errors)
  - [UX audit fixes](#ux-audit-fixes)
  - [Update Plain](#update-plain)
  - [The lost page](#the-lost-page)
- [Messages: accounts and the Passport](#messages-accounts-and-the-passport)
  - [Messages sign-in, from the user's side](#messages-sign-in-from-the-users-side)
  - [Messages: Apple only, open sign-up](#messages-apple-only-open-sign-up)
  - [Sign-in on one page that reveals itself, everywhere](#sign-in-on-one-page-that-reveals-itself-everywhere)
  - [Sign-in: every route lands, and the name Apple sends is never lost](#sign-in-every-route-lands-and-the-name-apple-sends-is-never-lost)
  - [Passport: sign-up, the card, friends and links](#passport-sign-up-the-card-friends-and-links)
  - [Passport from the browser plays no music](#passport-from-the-browser-plays-no-music)
  - [The profile belongs to the account, not the device](#the-profile-belongs-to-the-account-not-the-device)
  - [Account data follows the account: settings record and history log](#account-data-follows-the-account-settings-record-and-history-log)
  - [Messages: account data the same on every device](#messages-account-data-the-same-on-every-device)
  - [Messages history: complete, whatever happens to a phone or the server](#messages-history-complete-whatever-happens-to-a-phone-or-the-server)
  - [Messages accounts and the device lifecycle](#messages-accounts-and-the-device-lifecycle)
  - [Messages: account lifecycle edges](#messages-account-lifecycle-edges)
  - [Messages: when Plain asks for notifications](#messages-when-plain-asks-for-notifications)
  - [Messages: a new phone, New Message and the chat's edges](#messages-a-new-phone-new-message-and-the-chats-edges)
  - [Messages: dev sign-in](#messages-dev-sign-in)
  - [Messages: test friends on the dev server](#messages-test-friends-on-the-dev-server)
  - [Phone smoke sender](#phone-smoke-sender)
  - [A new device without the account key: the ask, Start Fresh, and a phone that keeps looking](#a-new-device-without-the-account-key-the-ask-start-fresh-and-a-phone-that-keeps-looking)
  - [A new device's journey: Use Another Device, the Start Fresh limit and notice](#a-new-devices-journey-use-another-device-the-start-fresh-limit-and-notice)
  - [Sign Out leaves nothing of the account](#sign-out-leaves-nothing-of-the-account)
  - [Pending sign-outs: Keychain item is the durable record, `signouts.json` is an index](#pending-sign-outs-keychain-item-is-the-durable-record-signoutsjson-is-an-index)
  - [Sign Out carries unseeded history in its leftovers](#sign-out-carries-unseeded-history-in-its-leftovers)
  - [An erase never runs before unsent history is saved; a missing key never blocks forever](#an-erase-never-runs-before-unsent-history-is-saved-a-missing-key-never-blocks-forever)
  - [Damaged account ledgers: strict readers and 3-boot recovery](#damaged-account-ledgers-strict-readers-and-3-boot-recovery)
  - [A damaged database is repaired, and made again only on sure evidence](#a-damaged-database-is-repaired-and-made-again-only-on-sure-evidence)
  - [A damaged session file is written again from the store, or the folder is erased](#a-damaged-session-file-is-written-again-from-the-store-or-the-folder-is-erased)
  - [Damaged-ledger recovery erases a store it cannot attribute](#damaged-ledger-recovery-erases-a-store-it-cannot-attribute)
  - [A confirmation hangs on its control, outside its `.disabled`](#a-confirmation-hangs-on-its-control-outside-its-disabled)
  - [The keyboard sheet holds still while it is dragged](#the-keyboard-sheet-holds-still-while-it-is-dragged)
  - [Passport: the card turns as paper](#passport-the-card-turns-as-paper)
- [Messages: the engine](#messages-the-engine)
  - [Messages engine: storage choices](#messages-engine-storage-choices)
  - [Messages in the app: the wiring](#messages-in-the-app-the-wiring)
  - [Messages delivery: what is sent, what retries, what the counts say](#messages-delivery-what-is-sent-what-retries-what-the-counts-say)
  - [Messages: nothing lost without notice](#messages-nothing-lost-without-notice)
  - [Messages trust: the stored pin](#messages-trust-the-stored-pin)
  - [Messages trust and delivery: what a key change leaves behind](#messages-trust-and-delivery-what-a-key-change-leaves-behind)
  - [Messages: a pin that lands during a scan](#messages-a-pin-that-lands-during-a-scan)
  - [Messages: push environments](#messages-push-environments)
  - [Messages: extensions](#messages-extensions)
  - [Unsend and a delivered notification](#unsend-and-a-delivered-notification)
  - [Messages: test races worth knowing](#messages-test-races-worth-knowing)
  - [Held sends ask again at each connect](#held-sends-ask-again-at-each-connect)
  - [What waits for an accept says so, and goes by itself](#what-waits-for-an-accept-says-so-and-goes-by-itself)
  - [Every reply accepts a DM request, whatever it carries](#every-reply-accepts-a-dm-request-whatever-it-carries)
  - [An accept is proved by the friend's phone](#an-accept-is-proved-by-the-friends-phone)
  - [Friends get each other's name when a request is accepted](#friends-get-each-others-name-when-a-request-is-accepted)
  - [A reinstalled phone keeps the old phone's lists](#a-reinstalled-phone-keeps-the-old-phones-lists)
  - [Attachment bytes never hold the queue acknowledgement](#attachment-bytes-never-hold-the-queue-acknowledgement)
  - [Delete for me follows the account](#delete-for-me-follows-the-account)
  - [Messages: photos, videos and files; Undo Send for 2 minutes](#messages-photos-videos-and-files-undo-send-for-2-minutes)
  - [Messages media: the notification's picture](#messages-media-the-notifications-picture)
  - [Messages: typing indicators](#messages-typing-indicators)
  - [Messages: group photos](#messages-group-photos)
  - [Messages: who has read a group message](#messages-who-has-read-a-group-message)
  - [Messages: group mentions](#messages-group-mentions)
  - [Friend-request notifications](#friend-request-notifications)
  - [Reaction notifications](#reaction-notifications)
  - [Share sheet: Send sends](#share-sheet-send-sends)
  - [A shared post is one card, whoever sends it](#a-shared-post-is-one-card-whoever-sends-it)
  - [Share sheet: one outcome per pick; Site Comments' wait counts down](#share-sheet-one-outcome-per-pick-site-comments-wait-counts-down)
  - [Share sheet: the extensions' snapshot is always this run's](#share-sheet-the-extensions-snapshot-is-always-this-runs)
  - [Share sheet: the session's end and its memory](#share-sheet-the-sessions-end-and-its-memory)
- [Messages: the interface](#messages-the-interface)
  - [Messages: the interface](#messages-the-interface-1)
  - [Messages design pass: one look across every surface](#messages-design-pass-one-look-across-every-surface)
  - [Messages, easy to find](#messages-easy-to-find)
  - [Messages: the Accept row](#messages-the-accept-row)
  - [Messages: key changes, hold only verified friends](#messages-key-changes-hold-only-verified-friends)
  - [Forms with the keyboard up, and the Return key](#forms-with-the-keyboard-up-and-the-return-key)
  - [The keyboard steps aside for a message's menu](#the-keyboard-steps-aside-for-a-messages-menu)
  - [Swipes in the side pane belong to the row](#swipes-in-the-side-pane-belong-to-the-row)
  - [Phase 0 proofs](#phase-0-proofs)
  - [The post frame](#the-post-frame)
  - [Send in Plain: a grid of people](#send-in-plain-a-grid-of-people)
  - [Retry answers at once](#retry-answers-at-once)
  - [Messages: pasting photos into the composer](#messages-pasting-photos-into-the-composer)
  - [A page that takes the screen closes Messages over it](#a-page-that-takes-the-screen-closes-messages-over-it)
  - [A link's page beside the chat](#a-links-page-beside-the-chat)
  - [Messages: the list's order and time](#messages-the-lists-order-and-time)
  - [Messages: pinned chats in the person's order](#messages-pinned-chats-in-the-persons-order)
  - [Messages: a chat's gallery in Info](#messages-a-chats-gallery-in-info)
  - [Hidden messages](#hidden-messages)
  - [Hidden messages: delivered notifications](#hidden-messages-delivered-notifications)
  - [Hidden messages, reworked: one rule, a reveal that opens in place](#hidden-messages-reworked-one-rule-a-reveal-that-opens-in-place)
  - [A held message lifts by itself](#a-held-message-lifts-by-itself)
  - [A held countdown lifts whole](#a-held-countdown-lifts-whole)
  - [Delete for Me in the menus](#delete-for-me-in-the-menus)
  - [Composer: Send concentric with the field](#composer-send-concentric-with-the-field)
  - [Messages: one owner of the history's scroll position; a change costs what it changed](#messages-one-owner-of-the-historys-scroll-position-a-change-costs-what-it-changed)
  - [A chat on screen is read every time it opens](#a-chat-on-screen-is-read-every-time-it-opens)
  - [Messages: refused for good means gone; the share sheet only promises what it holds](#messages-refused-for-good-means-gone-the-share-sheet-only-promises-what-it-holds)
  - [Friends from the server; delete ids per chat; a block withdraws Plain Team's queued bodies](#friends-from-the-server-delete-ids-per-chat-a-block-withdraws-plain-teams-queued-bodies)
  - [Messages: one path for a friend's key](#messages-one-path-for-a-friends-key)
  - [Messages: react with any emoji; the quick row learns](#messages-react-with-any-emoji-the-quick-row-learns)
  - [Messages: the reactions' card filters by emoji; a tap shows, never votes](#messages-the-reactions-card-filters-by-emoji-a-tap-shows-never-votes)
  - [Report and Block wherever someone else's content shows](#report-and-block-wherever-someone-elses-content-shows)
  - [Touches whose end never comes](#touches-whose-end-never-comes)
  - [A video in a chat plays, from the first moment](#a-video-in-a-chat-plays-from-the-first-moment)
  - [What is picked opens before it is sent](#what-is-picked-opens-before-it-is-sent)
  - [Picking a photo or a video, and long videos](#picking-a-photo-or-a-video-and-long-videos)
  - [Sending a photo or a video, smooth from Send to Delivered](#sending-a-photo-or-a-video-smooth-from-send-to-delivered)
  - [Receiving photos and videos, and leaving Plain while one goes](#receiving-photos-and-videos-and-leaving-plain-while-one-goes)
  - [The joins around the viewer and the keyboard](#the-joins-around-the-viewer-and-the-keyboard)
  - [A card's picture is tried again in the run](#a-cards-picture-is-tried-again-in-the-run)
  - [Messages, Site Comments and Packages screens](#messages-site-comments-and-packages-screens)
- [Messages: countdowns](#messages-countdowns)
  - [Messages: countdowns](#messages-countdowns-1)
  - [Countdowns: replace your own; no caps](#countdowns-replace-your-own-no-caps)
  - [Countdowns: a replace changes the Live Activity in place](#countdowns-a-replace-changes-the-live-activity-in-place)
  - [Countdowns: a new countdown after zero takes the old card](#countdowns-a-new-countdown-after-zero-takes-the-old-card)
  - [Answers are reactions](#answers-are-reactions)
  - [Countdown answers you can see](#countdown-answers-you-can-see)
  - [A countdown answer waits visibly](#a-countdown-answer-waits-visibly)
  - [A countdown card shows the answer tapped on it](#a-countdown-card-shows-the-answer-tapped-on-it)
  - [Countdown Live Activity: tap, words, look](#countdown-live-activity-tap-words-look)
  - [Narrow islands](#narrow-islands)
  - [Countdown card: who sent it](#countdown-card-who-sent-it)
  - [Countdown card in the icon's colors](#countdown-card-in-the-icons-colors)
  - [Countdown card while Plain is closed](#countdown-card-while-plain-is-closed)
  - [The notification service removes a countdown reminder only for a cancel](#the-notification-service-removes-a-countdown-reminder-only-for-a-cancel)
  - [Countdown notification buttons need the account's tag](#countdown-notification-buttons-need-the-accounts-tag)
- [Messages: friends, people nearby and safety](#messages-friends-people-nearby-and-safety)
  - [Add Friends: one screen for every way to add someone](#add-friends-one-screen-for-every-way-to-add-someone)
  - [People Nearby: Wi-Fi with Bonjour, not Bluetooth](#people-nearby-wi-fi-with-bonjour-not-bluetooth)
  - [People Nearby without Local Network](#people-nearby-without-local-network)
  - [Messages: profile photos](#messages-profile-photos)
  - [Messages: safety in the app](#messages-safety-in-the-app)
  - [Messages safety and the App Store gates](#messages-safety-and-the-app-store-gates)
  - [A request's link card shows its picture](#a-requests-link-card-shows-its-picture)
  - [People Nearby lives in Add Friends only; the Passport's drop-down code is gone](#people-nearby-lives-in-add-friends-only-the-passports-drop-down-code-is-gone)
  - [The Nearby mark in chats is dropped](#the-nearby-mark-in-chats-is-dropped)
  - [Delete Account: the code step could not be answered](#delete-account-the-code-step-could-not-be-answered)
  - [Delete Account as quiet red words](#delete-account-as-quiet-red-words)
- [Plain's server](#plains-server)
  - [Messages: production server](#messages-production-server)
  - [Messages: promoting the server to production](#messages-promoting-the-server-to-production)
  - [Messages: abuse limits and privacy text](#messages-abuse-limits-and-privacy-text)
  - [App Store readiness: privacy manifests, the policy and terms pages, terms at sign-in](#app-store-readiness-privacy-manifests-the-policy-and-terms-pages-terms-at-sign-in)
  - [Server dependencies](#server-dependencies)
  - [The word list is private configuration; refusals are limited](#the-word-list-is-private-configuration-refusals-are-limited)
  - [Sign-up caps for the App Store launch: 500 a day, 5,000 in total](#sign-up-caps-for-the-app-store-launch-500-a-day-5000-in-total)
  - [Server push and alert fixes](#server-push-and-alert-fixes)
  - [plain-dev: agents write to the owner](#plain-dev-agents-write-to-the-owner)
- [Site Comments and moderation](#site-comments-and-moderation)
  - [Site Comments: the shipping feature](#site-comments-the-shipping-feature)
  - [The app maps Unicode hosts as the server does](#the-app-maps-unicode-hosts-as-the-server-does)
  - [Site Comment hearts follow the account](#site-comment-hearts-follow-the-account)
  - [Site Comments: a tap on a person](#site-comments-a-tap-on-a-person)
  - [Site Comments: mentions of friends](#site-comments-mentions-of-friends)
  - [Site claims: a site's owner manages its comments, by a DNS record](#site-claims-a-sites-owner-manages-its-comments-by-a-dns-record)
  - [Site claims in the app](#site-claims-in-the-app)
  - [Site Comments: the word filter seeded, and matched by whole words](#site-comments-the-word-filter-seeded-and-matched-by-whole-words)
  - [Reports: email alerts, a daily digest, an automatic hold, rule 11](#reports-email-alerts-a-daily-digest-an-automatic-hold-rule-11)
  - [Moderation notices and appeals: the server](#moderation-notices-and-appeals-the-server)
  - [Moderation notices in the app](#moderation-notices-in-the-app)
  - [Constraints to the keyboard guide exist only while they are needed](#constraints-to-the-keyboard-guide-exist-only-while-they-are-needed)
  - [App Review: the review accounts](#app-review-the-review-accounts)
  - [App Review server fixes: handles, the request gate, team_dms, one provider](#app-review-server-fixes-handles-the-request-gate-team_dms-one-provider)
  - [The App Store listing](#the-app-store-listing)
  - [App Store header and search results assets](#app-store-header-and-search-results-assets)
- [Plain Team](#plain-team)
  - [Every account has the Plain Team chat](#every-account-has-the-plain-team-chat)
  - [Plain Team asks before its AI reads](#plain-team-asks-before-its-ai-reads)
  - [Plain's AI can be turned off again](#plains-ai-can-be-turned-off-again)
  - [No AI provider's name in the app; the consent card links the Privacy Policy](#no-ai-providers-name-in-the-app-the-consent-card-links-the-privacy-policy)
  - [Plain's AI, never "AI provider"](#plains-ai-never-ai-provider)
  - [Plain Team's voice: casual, short, honest](#plain-teams-voice-casual-short-honest)
  - [Plain Team's phone answers the question an article names](#plain-teams-phone-answers-the-question-an-article-names)
  - [Plain Team's retrieval: embeddings beside BM25, on dev first](#plain-teams-retrieval-embeddings-beside-bm25-on-dev-first)
  - [Plain Team troubleshooting flows and known problems](#plain-team-troubleshooting-flows-and-known-problems)
  - [Plain Team answers a build newer than its help](#plain-team-answers-a-build-newer-than-its-help)
  - [The production AI gate splits the help: the answer hash, and a record per release note](#the-production-ai-gate-splits-the-help-the-answer-hash-and-a-record-per-release-note)
  - [Moderation flags: the line for the danger they show](#moderation-flags-the-line-for-the-danger-they-show)
  - [Off topic needs an impersonal message](#off-topic-needs-an-impersonal-message)
  - [The question is always moderated, however short its deadline](#the-question-is-always-moderated-however-short-its-deadline)
  - [Personal data is masked before a provider call](#personal-data-is-masked-before-a-provider-call)
  - [Hidden characters never reach a provider](#hidden-characters-never-reach-a-provider)
  - [The flag log](#the-flag-log)
  - [The reading log keeps the answer shown](#the-reading-log-keeps-the-answer-shown)
  - [Deleting the Plain Team chat deletes Plain Team's copy](#deleting-the-plain-team-chat-deletes-plain-teams-copy)
  - [Plain Team's answers can be reported](#plain-teams-answers-can-be-reported)
  - [The device card is part of Plain Team's chat; Share sends the card's rows alone](#the-device-card-is-part-of-plain-teams-chat-share-sends-the-cards-rows-alone)
  - [Plain Team's places: the routes and the arrival mark](#plain-teams-places-the-routes-and-the-arrival-mark)
  - [Plain Team's bot: its own binary, SQLite state, derived keys, Resend mail](#plain-teams-bot-its-own-binary-sqlite-state-derived-keys-resend-mail)
  - [Plain Team listens on the event stream](#plain-team-listens-on-the-event-stream)
  - [Plain Team: 20 questions a minute, 100 a day, and a line for each limit](#plain-team-20-questions-a-minute-100-a-day-and-a-line-for-each-limit)
  - [The eval's graders](#the-evals-graders)
  - [Plain Team has no off switch](#plain-team-has-no-off-switch)

## Foundations: shell, storage, build and tests

### UIKit shell, SwiftUI for leaf screens, no TCA

The shell (address bar, web views, tab gallery, gestures, transitions) is UIKit. Screens people open rarely (Settings, History, Bookmarks) are SwiftUI in `FeatureUI`, hosted by the shell. SwiftUI's own web view lacks pop-ups, downloads, saved interaction state, snapshots and scroll view access, and it hitches on the paths Plain budgets most tightly. An architecture library would send every scroll event through a store, so Plain uses plain types, `@Observable` and async/await.

`ShellUI` imports `FeatureUI`, because the shell builds those screens' models. `FeatureUI` never imports `ShellUI`.

### XcodeGen and one local package

`project.yml` generates `Plain.xcodeproj`, which is not committed. All code is in `Packages/PlainKit`, one target per module, so the compiler enforces the one-way layers. The core targets test on macOS with `swift test`, so UIKit files are wrapped in `#if canImport(UIKit)`.

### Deployment target iOS 27.2

`UIView.LayoutRegion.bar(onEdge:)`, which the Duo's vertical bar needs, starts at 27.2.

### Signpost names in their own module

`PerfSignposts` holds the subsystem, category and names, and both the app and the UI tests link it. A signpost metric with a misspelled name measures nothing and still passes.

### PlainSQLite replaces GRDB

Storage reaches SQLite only through `PlainSQLite`, Plain's own layer over the system's SQLite C API. There is no third-party package in PlainKit. Owning the layer means Plain decides connection setup, statement caches, cancellation, the reader pool, observation and memory release. Everything in the module is `package` access, so nothing reaches Storage's public API.

- SQLite was chosen over SwiftData and Core Data because history needs full-text search (FTS5) at 100,000 rows and more.
- Databases written by GRDB builds open as they are. That is why the migration table is still named `grdb_migrations`: do not rename it.
- Results and errors recorded from GRDB 7.12 stay checked in and gate `swift test`.
- An observation of the in-memory database gives one value per commit. A pool may repeat a value, but never loses a commit.

### PlainSQLite, Plain's own SQLite layer

Licence record: the date writer and parser (`DateCoding.swift`), the binding algorithm (`StatementArguments.swift`), the value conversions and the migrator's statement sequence are copied from GRDB.swift 7.12, MIT. MIT is compatible with AGPL-3.0-only, and each file carries GRDB's notice.

### One history writer

`AppDatabase` owns the one `HistoryRecorder`. Deletes go through it, so a delete also drops visits still waiting in its buffer. A second writer would bring deleted visits back.

### Launch screen is a plain color, not the brand gradient

`UILaunchScreen` shows `LaunchBackground`, the color of the first frame, with the splash's imprint on it. A launch screen cannot follow the chosen app icon, so a gradient would flash into a different first frame.

### Launch: the last tab first

With a last tab, Plain opens on it, as it was, with no keyboard. After 4 hours away (`FixedChoices.freshSearchAfter`) it opens a fresh search over that tab instead. With no tabs it opens on search. A return from the background follows the same rule. One time limit covers both "where was I" and "a new errand", so there is no setting. Rules: `docs/state-rules.md`, "Launch and return".

- **The first frame is a picture of the page.** The database and the web view come back after that frame. When the app resigns active, the shell saves a full-width snapshot and then a `LaunchHint` that names it, per window. The hint is written only after the picture is, so a hint never names another page's picture. A generation counter stops a late snapshot from undoing a newer save or a clear.
- **The wait for the picture is bounded.** It is decoded in the background, and the first frame waits at most `FixedChoices.launchPictureWait` (40 ms). This is the one deliberate exception to "the main thread is for UI only".
- **The picture stays until the page has painted**, at most `launchPictureMaxHold` (3 s) by its own timer. Any drag, tab change or navigation removes it at once. Until the session is read, the bar draws from the hint, so nothing moves.
- **An HTTPS page that has not committed has no security verdict.** Showing "Not Secure" there flashes it in the bar at every launch.
- **A search from the fresh search opens a new tab**, private if the page was, so the page underneath stays as it was.
- **The veil over the page is 70% paper with no blur** (`FrostView`), because blur makes the page unrecognizable.
- Private pages, splits and the reader leave no picture, and launch into search.

### Launch: what the first frame doesn't need

Work that the first frame does not show waits for it. The parts that look harmless and are not:

- The field's option buttons are made when they first show. One made inside an animation must stand whole in its place, with only its ink arriving.
- Nothing may build the browser's view before its window does. Questions asked as the scene connects use `viewIfLoaded`, or the view is laid out twice.
- `GameController`, the pasteboard, the web view pool's configuration, the language model's handle and the page state view are all made on first use or after the first frame.
- ActivityKit and the share folder are asked off the main thread.
- Names in signposts and key commands are written out. `String(describing:)` reflects on each type the first time.
- Compare launch times on a phone only between launches the system starts. Under `xcodebuild` the loader stops at every framework, which makes a build with more frameworks look slower than it is.

### PassKit loads on the first pass

No app source imports PassKit. `import` alone links the framework, and every launch then loads it, which cost about 12% of the first frame and 3.5 MB. `WalletPassKit` loads it with `dlopen` the first time a page serves a pass, off the main thread, and calls it through the Objective-C runtime. A weak link still loads at launch, and lazy linking does not cover Objective-C classes.

The rule: a system framework that most launches never use is not imported in app code. `scripts/check.sh --lint` refuses the ones in `lazy_frameworks`; add to that list.

### The launch cookie check asks for every cookie

`SessionCookieKeeper` asks for all cookies and looks for its marker (`isMarker`). WebKit crashes when a process's first cookie request names a URL, because it keeps a reference to a URL that is gone by the time it reads the app-bound domains. Never call `cookies(for:)` before a page has loaded.

### Launch: the first-frame trims, and a ratchet per OS build

`scripts/perf-gate.sh` compares a run only with rows of `docs/perf-log.md` from the same OS build. An iOS update can move launch by tens of milliseconds with the same code. A wider tolerance would hide real regressions, and resetting by hand is easy to forget. The absolute `fail` budgets hold on every OS and apply only with `--device`, because simulator numbers cannot be compared with device budgets.

`-PlainPerfReference` launches a bare UIKit screen measured by the same signposts. A budget below that reference is not reachable.

### Return, and the start screen's card: what the main thread does

- The field gets the page's address after the keyboard has let go. Given earlier, the keyboard works the new text over first.
- `AddressPill.setEditing` ends the editing before the sheet moves. Moving first shows sooner but leaves selection handles on the moving pill and lets the keyboard's layout reach into the motion.
- The start screen's card is drawn off the main thread (`StartPictureDrawing`); only the resting copy's layout and `render(in:)` run on it. A caller that cannot wait draws on the spot.

### Speed choices that hold

- A keystroke's database read starts inside the keystroke (`Task.immediate`), but still off the main thread.
- The launch focuses the field before the first frame. Focusing later makes the first frame faster and the usable field slower.
- After a tab takes the warm web view, the next one is made `EngineChoices.rewarmDelay` later, never during a scroll or a keyboard move and never after a memory warning.
- The address field keeps its prediction traits; turning them off saved nothing.

### A control never stores the state it shows

A button reads its state from the owner and asks for the opposite; it never keeps a copy. "Messages is open" is one fact: `isMessagesOpen`, derived from `SidePaneUIState` and changed only through `set(requested:section:)`, which redraws the surface and the bar in the same turn. Copies kept by buttons, views and animation completions drift apart under fast taps.

- **Form follows layout, state does not.** Messages is the side pane where the pane can show, and a full-screen surface elsewhere. A fold changes the form only.
- **Motion turns around.** The surface moves on one `SpringDriver` value, so a new target starts from the current place and speed. The end of a run reads the state as it is then. No completion writes state.
- **The surface rests in place and only its layer moves.** Moved by its transform it lays out with no safe area. Because touches then land at the resting place, `MessagesSurfaceShield` takes them during the rise and fires Done where it is drawn.
- **The spring's clock starts at the first drawn frame** (`fromFirstFrame`), or making the surface eats the start of the rise.
- **The Duo's system bar keeps the outline glyph for Messages.** It rebuilds a button whose `image` changes and loses the next fast tap; `isSelected` and the badge are safe.
- The switcher does not open from under full-screen Messages, and Messages does not open over the switcher or a sheet.
- `present` and `dismiss` drop or queue a tap that comes mid-way, so they are not used here.

### Bridged completions: required work never waits on the bridge

UIKit's bridge for SwiftUI animations (`UIView.animate` with an `Animation`, and `Motion.animate` with one) sometimes never calls its completion. A completion that does required work (closes, removes, saves, calls back, gives input back) is wrapped in `Motion.ensured`, which also runs it at the curve's settling time plus `ensuredMargin`, once either way. Purely visual completions are marked `// cosmetic completion: <reason>`. `scripts/lib/bridged_completion_lint.py` fails on anything else.

### No file lock across a suspension

iOS kills an app that is suspended while it holds a `flock` on a file in the App Group (`0xdead10cc`). Every such lock, in the app and the extensions, goes through `SharedFileLock`, and a source test fails on a `flock` call anywhere else.

- The helper takes a `performExpiringActivity` assertion before the lock and ends it after. No assertion means no lock: the caller sees a lock timeout, and the work stays owed for the next wake.
- One assertion is shared by all holds (`AssertionHub`). One per hold parks a thread each and starves the pool.
- When time runs out, a holder has `CountdownChoices.sharedLockExpiryGraceMs` to let go, then loses the lock. Protected writes check that they still hold it, and write nothing if not.
- Decode and encode pictures before taking the lock, not while holding it.
- The kill happens on a phone only; the simulator is not known to enforce it.

### UI test idle stalls: UIKit's, not Plain's

XCUITest waits up to 60 s before each step while any `UIViewAnimationState` is open, even if nothing moves. `-PlainIdleProbe` logs the states still open and the stacks that made them. Known causes, and what holds now:

- **A long-press menu on something that can be dragged** keeps UIKit's paused drag lift open. Tests that only need the menu pass `-PlainUITestNoMenuDrag`. People keep the drag, because dragging a tab out of its menu is a feature.
- **The keyboard minimizing** when typing attaches a hardware keyboard. `Plain/TestKeyboard.swift` stops this in isolated Debug runs.
- **A state that UIKit frees without its stop.** `Plain/TestAnimationIdle.swift` reports the missing stop, but only when no animation is live. Reporting too many would let a test act mid-animation; too few only costs a wait.
- **Plain's own animations started where they cannot finish:** on a view outside a window, on a hidden view, or while the scene is not active. Set the value without animating there; `Motion.animate(_:crossfading:)` does this for a view it is given. End a sheet's fades before hiding it.
- **An animation started while a collection view reconfigures a cell.** Use a layer animation (`Motion.fade`).

Longer test allowances were rejected: the wait stays.

### ⌘-key UI tests on the Duo simulator

After the first app launch of an `xcodebuild` run, a simulator may deliver no key events at all while no text field is focused. Typing into a field still works. The app's key path is right. `typeKeyReachingPlain` types a key and skips the test when no key event reaches the window; a key that arrives and does nothing still fails.

### Writing UI tests that hold

- Tap through window coordinates (`tapInWindow`, `windowPoint`), never the app's frame. On the Duo's inner screen XCUITest gives the frame in portrait axes.
- Close things by intent (`closeSearchSheet()`, `tapOutsideOverlay()`), not by a place on the screen. Never the search sheet by a typed Escape: with the field in focus the simulator gives Plain no key event for it (Command-period arrives), the sheet stays, and the page behind it is out of XCUITest's reach.
- Use an identifier where two controls share a label.
- A test of a loading page uses `/held`, which `TestServer` answers only on `releaseHeld()`.
- `#expect(processExitsWith:)` does not exist on iOS, so exit tests sit in `#if os(macOS)`.
- Engine captures draw the page's PDF. Snapshots are empty in the package's test host.

### A turn keeps the reader's place

When a phone turns, each pane's insets are set in the layout pass that resizes its web view (`applyInsetsDuringResize`), never on a timer; otherwise WebKit lays the page out at a width that belongs to neither side. WebKit still keeps the place only roughly, so `PageTurnAnchor` remembers it and puts the page back when the same size returns. A scroll by the reader ends the anchor. A frame or two at an in-between width can remain, because public API hands WebKit the frame and the insets separately.

On its side, the scroll view gets the obscured sides as its own insets (`followObscuredSides`), because `obscuredContentInsets` sets only the layout's width.

### Stop always stops

WebKit can report a page as loading for good: when the new process for another site dies before the page begins, `stopLoading()` does nothing. `WebViewPool.stopAsked` ends the bar and restores the shown address in the same turn, for every Stop.

If WebKit still says it is loading after `EngineChoices.stopSettle`, Plain starts a load of the shown address and stops it at once. That keeps typed text and the scroll place, which a reload loses. A form's result never gets this load, and neither does a private tab while private tabs are locked.

### Server time reads the `Date` header with Foundation's HTTP format style

`ServerClock.parseDateHeader` uses `Date.HTTPFormatStyle`. The header is read on every response, and a `DateFormatter`, even a shared one, is a hundred times slower. The style accepts a wrong weekday and rolls 30 February over; a server sends neither, and a test records it.

### Simulators: one set per test slot

Each Mac has one plainly named set of simulators per test slot, pinned in `~/Library/Developer/plain-sim-set.json` and reset between jobs by restoring an APFS clone of a primed state. Nothing creates or deletes simulators per lane. Restoring beats erasing because an erase repeats the first-boot setup and loses the quiet daemon settings; erase is the fallback. A claim holds a kernel file lock for the life of the shell, so a killed job never keeps a set.

### GitHub's Macs are one more test machine

The job queue has a host `actions` with 4 slots, and nothing is sent before a slot is held. `auto:` never picks it, because the first build of a branch is slow there and its log is public. Runs start by `workflow_dispatch`, which returns the run's id. A job that gets no Mac in 15 minutes ends with 75.

### TestFlight and App Store builds come from GitHub's Macs

A push to `dev` that changes the app becomes a TestFlight build (`.github/workflows/testflight.yml`). A run started by hand on `release/<version>` makes the App Store build. Setup and access: `docs/development.md`, "TestFlight".

- **The archive runs without the key; Apple's cloud signs at the export.** No signing key exists outside Apple, and the compile never sees the App Store Connect key. The job with the key cannot write to the repository, and the job that writes has no key.
- **The newest waiting push wins.** A build for every push would take 23 minutes each, and testers want the newest.
- **The build number is the time,** or one above the highest Apple has. A counter in the repository could be wrong.
- **A build waits when both the server and an app part that talks to it changed** since production's commit. A commit trailer clears it.
- **The phone check comes after the upload,** as a status on the commit, because the test iPhone answers our own Macs only. A runner of our own on a public repository could run a stranger's code.

`scripts/testflight.sh` still builds from a Mac by hand, and `--cloud` uses Xcode Cloud within its free hours. That workflow has no triggers, so it never spends hours by itself.

### Swipe back everywhere Back is

Every navigation stack keeps both of the system's pops, from the edge and across the full width, through one delegate (`SwipeBack`). UIKit turns them off when a stack hides its bar, as Plain's sheets do.

- In a conversation a swipe right replies only when it starts on the message itself, judged by where the finger came down. Elsewhere it goes back.
- In Reader the leading edge closes Reader first. The swipe starts in `FixedChoices.readerSwipeEdgeZone` and steps aside for a finger held still, so text can be selected there.
- Screens that must be finished or cancelled have no swipe back.

## Web engine and content blocking

### Content blocking lists

The rules are generated WebKit JSON, bundled with the app. Sources, versions and attribution are in `ContentBlocking/Resources/BlockLists/NOTICE.txt`, with the GPL's text beside it (`GPL-3.0.txt`).

| List | Licence | Why it may ship |
|---|---|---|
| EasyList | GPL-3.0-or-later or CC BY-SA 3.0+ | Plain uses the GPL option; GPLv3 §13 allows combining with AGPL-3.0. |
| EasyPrivacy | the same | the same |
| EasyList Cookie List (`fanboy-cookiemonster.txt`) | CC BY 3.0 | Permissive with attribution. |

Not bundled: DuckDuckGo's tracker data and entity map (CC BY-NC-SA 4.0). The non-commercial term is not compatible with the AGPL.

The converter is AdGuard's SafariConverterLib 4.3.1 (GPL-3.0), pinned, in `tools/blocklists`. It runs when the lists are generated and is never linked into the app. Its own dependencies (swift-argument-parser, Apache-2.0; PunycodeSwift, MIT; swift-psl, MIT with MPL-2.0 data) are build-time only too. The same downloads give the same bytes, so an unchanged list keeps its hash and is not compiled again.

- **Lists hold at most 35,000 rules.** Larger ones were reported to fail on devices. `blocklist-01` has the rules that block the most and compiles first; `blocklist-02` has every hiding rule.
- **Every list carries all the exception lines.** WebKit's `ignore-previous-rules` reaches only rules in the same compiled list.
- **Compile only what is missing.** Each list is looked up by name and hash. While new ones compile, the old compiled ones stand in, unless they are of an older manifest format.
- **WebKit parses a list on the main thread before compiling it.** Every compile after the priority list waits for a quiet moment (`ContentBlocker.compileGate`, `MainThreadQuiet`).
- **Per-site off detaches the lists** from that web view's own content controller. A separate allow-list has no effect on other lists, and recompiling on every toggle is slow.
- **The page a person opens is never blocked, unless a rule says `$document`.** WebKit applies a rule without a type to the page itself, so each list has an exception for the top document. The tool and `BundledListTests` fail on a list without it.
- WebKit's error 104 is Plain's own blocker. Screen Time is 105 and 106.

### Open Anyway on a page Plain blocked

A page blocked by a `$document` rule offers Go Back and Open Anyway. Open Anyway remembers the site, and Site Settings can forget it. All page-only block rules are in one list, `blocklist-pages`, which is detached for such a site. The other lists stay, so the page's ads and trackers are still blocked. Detaching needs no compile and keeps private choices out of the rule store.

### Cookie banners: DuckDuckGo autoconsent, reject first

Plain answers cookie banners with DuckDuckGo's autoconsent 19.4.0, unmodified, built by `tools/autoconsent`. It clicks through to "reject all", second-layer screens included. It is on by default and can be turned off per site.

- **Licence:** MPL-2.0. It names the AGPL-3.0 as a Secondary License (§1.12) and allows the combination (§3.3). The files stay MPL-2.0 and unmodified; `MPL-2.0.txt` and `NOTICE.txt` ship beside them.
- **Rejected:** a script of our own (constant upkeep), "I don't care about cookies" (accepts on some sites), and hiding alone (a hidden banner never says no, and the scroll lock stays). The EasyList Cookie List still hides banners autoconsent has no rule for.
- **Heuristic detection is off.** A wrong click is worse than a visible banner. A site whose banner keeps coming back is left alone until the next launch.
- **Rules run in batches of 100** (`FixedChoices.cookieBannerDetectionBatchSize`). The engine's own 25 pauses too often and keeps a locked page locked longer.
- `rules.json` is an index and `rulesets.txt` is mapped. Only the rules a frame needs become strings.

### Cookie banners: the engine only where a banner is

The engine costs about 20 ms on every page, so main frames get a small probe instead. It watches for a known consent manager's host or container, and asks for the engine at the first sign. A site with a rule of its own gets the engine at once. Subframes only report their address, and get the engine only when a rule targets them.

Until the engine has answered, the probe hides the containers of the consent managers it has rules for: transparent and untouchable, so the engine can still find and click them. Generic names such as `.cookie-banner` are never hidden ahead, because the engine may have no rule for them.

### Privacy Report

Plain counts blocked trackers per page and for 30 days. WebKit tells apps nothing about blocked loads, so a listener in Plain's content world reports loads that failed, and `TrackerIndex` counts one only when Plain's own lists blocked it for certain. The count is therefore too low rather than too high. The work one address may cost is counted, not timed (`FixedChoices.blockedLoadMatchCalls`), and an address that needs more is left out.

A tracker is a domain, not a load or a company. The index is made from the compiled lists by `tools/blocklists`, and tests fail when the two drift apart. Private tabs count in memory only. Host names wrap anywhere without a hyphen (`HostWrapping`), because a hyphen makes another host.

The page sends its failed loads in batches, and a batch counts from its first failed load (`Slot.blockedAt`), so a clear made before it arrives covers it. The last 30 days on screen follow the stored rows, so a clear in another window shows at once.

### Web engine: tab tiers, handlers and seams

The pool (`WebViewPool`) owns every web view. `TabStore` owns the list of tabs, and a tab never holds a web view. The shell attaches a tab to a container.

- **One content controller per web view,** sharing one data store. A pop-up must use the configuration WebKit passes in, or `window.opener` breaks.
- **Up to 8 web views** (`EngineChoices.maxWebViews`). Older tabs are discarded to their `interactionState` and session storage. Tabs that play, record, are in fullscreen, download, or have commands waiting are never discarded.
- **`inactiveSchedulingPolicy` cannot be set per tab.** Copied configurations share one `WKPreferences`.
- **Nothing is saved while a navigation has not committed.** `interactionState` already holds the address in flight, and a restore would load that instead of the page. The pool keeps the last committed state and address together per slot, and every writer uses that. A `pushState` schedules one save a second after the last change.
- **Every reply from WebKit has a 400 ms limit** (`webKitReplyTimeout`). A frozen process may never answer.
- **A restore checks itself.** If the saved state does not decode, the address loads.
- **A form's result is never sent again without the user.** WebKit loads a restored history entry by itself when the process starts, so Plain starts the process first, holds that load, and lets only a load the user asked for go.
- **A killed process is not always a crash.** A hidden tab is discarded and restored; a visible one reloads, and only those reloads count toward the crash limit. A process that dies before the first commit needs a load, because `reload()` does nothing there.
- **A tab state file that cannot be read is not overwritten** by what stands in for it, until a navigation the user asked for commits.
- `loadHTMLString("")` warms a web view without a history entry. Stop that load before applying saved state, or it leaves a blank page over the history.
- **Certificate errors:** "visit anyway" trusts that exact certificate for that host until the app quits.
- The limits on pop-ups, dialogs and app launches (`EngineChoices`) follow Firefox iOS's numbers. The split of navigation handlers follows an idea from DuckDuckGo. No code was copied from either.

### Tab model and persistence

`TabStore` (in `BrowserCore`) holds plain values, so its rules are tested on macOS. The engine's tabs are kept in step by id. A tab is never in two panes.

Changes go through `TabPersistence`: `enqueue` is synchronous and keeps the order, and writes run off the main thread, 500 ms after the first change, touching only rows that changed. Archived tabs are rows with `isArchived`, searched with full-text search and not loaded at launch. Recently closed is a stack of batches, so Reopen brings back what one action closed.

All saved tabs come back at launch and none loads. A tab reads its state file when it is first shown, and until then nothing may overwrite that file. Closing or archiving keeps the state file and thumbnail.

### How the shell and the engine meet

- `BrowserSession` wires the engine once. Adapters between Storage and the engine live in `ShellUI`, the one layer that sees both.
- The reader is not a tab. The pool makes it with `auxiliaryWebView(in:pageURL:)`, with the lists that stop loads on the article's page and none that hides elements, and it goes when it closes.
- Questions from pages are system alerts, one at a time (`PromptQueue`). If one cannot show, its safe answer returns.
- Private tabs share one data store that is never written to disk and goes with the last private tab.
- `UserContentRules.apply` carries `isPrivate`, because only the pool knows what kind of web view it has.

### A permission answer and Clear History and Data

The write of a permission answer carries a mark read when the prompt went up (`SitePermissionStore.clearMark`). If a clear committed since, the write is dropped: the page gets the answer once and the site asks again next time. Without this, an answer given during a clear survives it.

### One permission question at a time for a site

A site has one open permission question per session (`WebViewPool.decide`). What else it asks for meanwhile waits, reads the stored answers again and asks only for what is still open, so every stored answer was given to a question that named it. A private question whose session ended is answered no.

### A question nobody answered

Only a tap is an answer. A page's question that ends without one (a link from another app closed it, its window went, it could not be shown) is a no for that once: the page gets the refusal, and so does what the site asked for meanwhile, so no second question opens at once. A question still in line when its page leaves the screen ends the same way. Nothing is remembered, in private tabs too, so Site Settings has no row for it, and "Open this link in another app?" does not count it as a Cancel. WebKit keeps a refusal of its own that Plain cannot take back: location until the page loads again, motion for as long as the site's data store is in use.

### Sign-in: passkeys, passwords and the web-browser entitlement

`com.apple.developer.web-browser` gives `WKWebView` passkeys for every site and the system's Passwords button on login fields. Plain has no password store of its own (`FixedChoices.passwordsFromSystemAutoFill`), because a second store is one more to secure, sync and export.

Plain Dev signs without the entitlement. There WebKit still reports passkeys as available and then refuses them, so a script answers "no" to the feature checks and sites show their password sign-in.

### Logins survive the app being ended

WebKit keeps session cookies only in the memory of its network process, so they are lost when iOS ends the app or that process. `SessionCookieKeeper` saves the cookies of each persistent store to a protected file that is not backed up, when the app leaves and 5 s after a cookie changes.

- A marker cookie on `session.plain.invalid` tells whether the network process still has them. Only when it is missing are saved cookies put back, and never over one the store has. A sign-out is therefore never undone.
- Page loads wait for that check, at most `EngineChoices.sessionCookiesWait` (2 s). The first frame does not wait.
- A clear or a deleted profile holds the keeper first, so no late save brings anything back. Private tabs have no keeper.

### Links that belong to an app

Taps in a page are WebKit's: `.allow` already hands a tapped link to its app. WebKit never tries an app for a load the app starts, so Plain asks iOS first (`universalLinksOnly`) for links from other apps, chats, comments and post frames.

- Typed links, saved links, widgets, Siri and Shortcuts are never checked. Open in New Tab is the way to keep a claimed link in Plain.
- Redirects of such a load are checked until the page commits, at most `appLinkRedirectChecks`. Any touch or navigation ends that.
- A host Plain handed to an app is kept for `appLinkReturnWindow` (60 s), so a link that comes back loads in Plain instead of bouncing.
- Links from other apps open in the order they arrived (`ArrivalQueue`).
- **A tap is a real touch** (`RealTapRecognizer`), because WebKit reports a script's `click()` as a link activation. One tap opens one link. With VoiceOver or Switch Control, a link that would open directly asks instead.
- Custom schemes ask one question that names no app, because any app may register a scheme.

### A link from outside never exposes Messages

A page link that brings Plain forward closes Messages, as a full-screen chat or as a side pane, before the page shows. It does so only once no app has taken the link. Messages keeps its chat, scroll place and draft.

### A chat's link opens one new tab

A link in a chat opens one new tab after the current one and closes Messages, also beside a page. If the window has only its empty tab, that tab is used. Only what Post View can show (`FramedPost`) opens in the post viewer, and that keeps the chat open. All of a chat's links leave through `messagesOpenLink`.

### An address that can't be found: correct, suggest or search

This applies only to an address the person typed or pasted, when that load fails because the name does not resolve. `HostCorrection` makes candidates on the phone, with no model, and `HostLookup` drops those that do not resolve.

- **Plain opens a candidate by itself in two cases only:** the typed ending cannot exist and one correction does, or it is a site the person has visited or saved. Everything else is a row to tap ("Did you mean"). Many misspellings of big names are registered by someone else.
- **With no good guess, Plain searches at once** and says so in a toast.
- **Private and local names are never corrected or searched:** unknown endings, IP addresses, explicit ports, and addresses with a user name or password. A search would send the name to the search engine.
- Private tabs do not use history for the guess.
- Offline, Plain says so and loads the page again when the network returns.

### Pop-ups: held back without a tap, said once, allowed per site

WebKit decides whether a window opens (`javaScriptCanOpenWindowsAutomatically` is off), because its judgement of a gesture is better than any timer. `PopupWatch` hears of a refused `window.open` in the page's world.

- One toast per page load offers Open, and a long press offers Allow Pop-ups. Later refusals are silent, unless they come within 5 s of a real tap.
- Open runs `window.open` in the frame that asked, so a sign-in keeps its `window.opener`. If the page's window features contain `noopener` or `noreferrer` anywhere, the opener is dropped. Do not parse them more finely: a parser can miss a protection the page asked for.
- An allowed site opens at most 3 per page and 10 per tab. A frame of another site never rides on the permission.

### Fullscreen video: the native player, as Safari on iPhone

The Fullscreen API is off on iPhone, on both Duo screens, and on elsewhere (`allowsElementFullscreen(on:)`), by device kind and not by window size: a page must not see the API come and go on a fold. Sites then fall back to the system player, which gives picture in picture, AirPlay and rotation. The `audio` background mode is needed for sound in the background and automatic picture in picture.

### Duo inner screen: the site Safari gets, so video fullscreen is the native player

An iPhone, open or closed, gets the mobile site unless the user chose Desktop Site, as in Safari. Desktop sites there show players that need the Fullscreen API. On iPad a pane whose shorter side is at least 600 pt gets the desktop site.

### Desktop or mobile across the fold

On iPad, a split or the side pane can move a pane across the 600 pt line, and the page then follows. On an iPhone a fold changes and reloads nothing. A choice equal to what the pane picks anyway is stored as no choice. Desktop mode also sets a Mac Safari user agent, because WebKit adds its mobile name even in desktop mode.

### Screen Time website limits: WebKit's own controller

Every `WKWebView` runs Screen Time's controller and shows the system's cover itself. Adding one of our own would count visits twice. The cover is only a view: snapshots and scripts still reach the page beneath, so every reader of a page must ask `WebViewPool.isBlockedByScreenTime(_:)` first.

### A tab shows its own ground until its page paints

WebKit paints a new web view white until the first page draws, which flashes on Plain's paper and on private black. `PageGround`, in the tab's own color, covers the web view until then. It goes in the same transaction in which WebKit swaps in the page's root view. A PDF's cover goes only at the end of its load. `underPageBackgroundColor` colors only the area past the document's edges, so it cannot do this.

A window opened by a script is covered too, and its document is asked to say when something has been written into it.

## What Plain does with a page

### Reader: Mozilla Readability 0.6.0, own content world, no reader settings

Reader uses `mozilla/readability` 0.6.0, unmodified. Licence: Apache-2.0, which is compatible with GPLv3 and AGPL-3.0; the licence and `NOTICE.txt` ship beside it.

- It runs only in Plain's own content world. Every page gets the small `Readability-readerable.js` check; the full script is injected when the user opens the reader.
- **Readability is not a sanitizer.** Plain cleans the article in an inert template, and the reader page has JavaScript off and a policy that allows no scripts. Keep both.
- There are no reader settings. Text follows Dynamic Type, and colors follow light and dark.
- A kept article is dropped at the page's first change.

### Listen to Page

Reads the article that Reader extracts, with the system's voices, on the phone. The row shows wherever Reader would work. While it reads, the control is a glyph in the pill that never gives way to the host, because it is the only way to the voice. A player bar would cover small screens.

- Skips move by paragraph. The language is the text's own, and the voice is the system's for that language. Personal Voices are never picked.
- It pauses other audio, pauses when a page plays sound, and resumes only when the system says so. It stops when its tab closes or leaves the page.
- A private tab shows "Private Page" on the lock screen, and its place is not kept.
- No synthesizer, audio session or voice list exists before the first Listen.

### Translate Page: Apple Translation, text nodes in place

Apple's Translation framework runs on the device, so no server sees the page. The engine owns the page side, and the shell owns the framework. It does not run in the simulator; tests use `-PlainTestTranslator`.

- Translations are written into the same text nodes, never as new nodes or HTML. Replacing nodes breaks pages built with React.
- Text near the screen goes first; the rest is translated as it scrolls near.
- A tab keeps translating its next pages in the same language until Show Original.
- Translating always ends, also when a start script throws or there is nothing to translate.

### Print and Save as PDF: the print formatter, paginated

Both use the web view's print formatter, so the page's print styles apply. `createPDF` draws the screen as one tall page, which reads badly. Lazy pictures are told to load first, or WebKit prints them blank. An export is dropped if the page changed meanwhile. Both actions are in the share sheet, so the page menu fits the Duo's outer screen.

### Hide Distracting Items and Full Page screenshots

**Hide Items.** One tap hides an item, and Cancel undoes the whole session. Choices are CSS selectors per site, applied before the first paint. The body, `main`, open dialogs and anything over 80% of the screen are refused. A selector that would match the page itself is dropped for that page, so a rule for an ad never hides an article. Private tabs keep theirs in memory.

**Full Page.** The screenshot editor gets a PDF of the page through `UIScreenshotService`. None is offered for a loading or failed page, a PDF, or under a sheet or the private lock.

### Wallet passes from pages

A pass is detected by its type, or by its file name behind a generic type. It downloads in the page's own session, which keeps cookies and form answers, and then the system's Add sheet opens. If Wallet cannot read it, it becomes a normal download and a toast says so. PassKit refuses any pass not signed through Apple, so tests use a stand-in reader (`-PlainTestWalletPasses`).

### Calendar, contact and AR files

These take the same path as Wallet passes, and end in the system's own sheet, so no permission prompt is needed.

- **Calendar files that Plain cannot show faithfully are saved as downloads:** more than one event, unknown time zones, broken dates, repeat rules the sheet cannot hold. An event that is wrong is worse than a file.
- One contact per file; more are saved as a download.
- EventKit and Contacts are loaded on first use, as PassKit is, and `scripts/check.sh` refuses to import them.
- A server's file name is made safe before use: no slashes, no control characters, no leading dots.

### AutoFill for addresses and cards

A recognized field shows a glass capsule over the keyboard with one suggestion per saved address or card. One tap fills the form.

- **Cards are Keychain items behind Face ID or the passcode, on this device only.** The Keychain can guard an item or sync it, never both. Asking for Face ID in the app and syncing the card was rejected, because any code in Plain could then read it. iOS gives other apps no access to Safari's or Wallet's cards.
- **Addresses sync** through iCloud Keychain.
- **The security code is never stored and never filled.** `PaymentCard` has no place for it.
- **Nothing fills without a tap,** and there is no off switch: with nothing saved, nothing is offered.
- **The script describes and fills; Swift decides.** `AutoFillClassifier` reads `autocomplete` first, then words in the common European languages. The word lists are Plain's own, written after Chromium's and Firefox's approach with none of their code or text.
- **Every safety rule is decided in Swift and checked again as the script fills:** only the focused block; only fields a person can see and edit; cards only over HTTPS; a payment provider's frame gets a card, never an address, and is named before the tap; a field that changed since the offer gets nothing. A fill belongs to one document and one form.
- **Saving** asks once per set of details per launch, only for what the person typed. After three ignored offers Plain stops asking until the next Save. Private tabs fill and never save.
- The capsule is not an input accessory, because that is where the system's password AutoFill lives.
- `willSubmitForm` is not used: it holds the submission back, and misses checkouts sent by a script.

### AutoFill's capsule leaves the page's next control clear

While the capsule shows, the page gets extra scroll room, and the engine scrolls the focused field, the next control and the form's submit button clear of it. If they do not all fit, the focused field wins. The script only measures; the engine scrolls, because a script's scroll stops at the document's end.

### AutoFill's capsule at its first show

The page is measured once the keyboard rests, and then page and capsule move together. Measured at focus, the keyboard is not there yet and nothing seems covered. A change of the keyboard's frame measures again. The move is limited to one screen, and a pinned field moves nothing, so a page cannot steer it.

### The pill shows the site

The pill shows the whole host while it fits, else the registrable site alone ("apple.com"). It never shows part of a subdomain, because a subdomain is the attacker's to fill. The subdomain is dimmed. The title is never shown there, because the page writes it.

- **The order in which things give way:** the lead's word becomes its symbol; the subdomain goes; the glyphs yield; a private page's word goes; the site is drawn smaller, to 90% (`pillHostMinimumScale`); its head fades. There is never an ellipsis.
- `www.` goes, except where it is the site itself (`www.co.uk`). `m.` is a subdomain like any other.
- Hosts with an ending the list does not know show whole.
- **The Public Suffix List is compiled in** (`PublicSuffixRules.swift`, made by `tools/public-suffix/generate.py`; run it with each release). A short list of our own would name wrong sites. Licence: MPL-2.0; the generated file keeps its header and stays MPL-2.0 (§3.3, and the AGPL is a Secondary License under §1.12).

### International hosts in the pill

The pill shows international names in their ASCII form and never decodes them, so no look-alike letter can show. Site Comments keys accept old-style labels as the server does (`CommentHost.key(forHost:)`), so app and server key the same names. Raise `CommentHost.legacyUnicodeVersion` with the server's Go version.

### Short tab titles

Rows that would cut a title show a shorter one. `TitleShortener` works by rules. Apple's on-device model is asked only when the rules leave a title cut, and `ShortTitleGuard` accepts only the title's own words in order. The full title stays everywhere else, VoiceOver included. Private pages get the rules only, and nothing is written to disk.

The tab strip uses the same `ShortTitles` cache. It fits against the widest the title can be, not the label's current width. A shorter title that arrives late crossfades in, and never under a finger.

### Default page zoom: left as it is, 100% unless the site has its own

`pageZoom` scales the whole layout. At accessibility text sizes a phone would lay pages out far narrower than sites are made for, and pages that follow Dynamic Type would be scaled twice. WebKit has no public zoom for text only.

### Phone numbers and addresses in pages

Phone numbers, addresses, dates and flight numbers are tappable (`EngineChoices.dataDetectorTypes`). Shipment numbers are not, because their all-digit forms look like order and account numbers. A page can turn detection off itself.

### The image menu

A picture that is not a link gets WebKit's own menu, which Plain cannot change without private API. That is why there is no Open Image in New Tab. A linked picture has Plain's menu, with WebKit's Copy Subject and Look Up added where the device found something.

### Link tracking parameters

One list, `FixedChoices+LinkTracking.swift`, after Brave's and Firefox's lists. Copy and Share remove ad click, reader, campaign and share identifiers. Loads that Plain starts from another app's link or a pasted address lose ad click identifiers only, because unsubscribe pages and deep links need the others.

Names must match exactly, and a signed address is never changed. Links and redirects inside a page load as the page wrote them; changing them breaks sign-ins and handoffs.

### Downloads and names

A download never takes a name that another row holds. Delete File removes only the file the row was made for, checked by its file number, so a different file at that path is safe. A navigation that ends without a page (stopped, failed, a download, an answer with no page, taken by an app) leaves the page on screen its own content rules and user agent. A page WebKit kept gets its own user agent again when Back or Forward shows it.

## Appearance, paper and shared surfaces

### Page appearance: Dark, Light or Off for websites, learned from the first pick

Two features with two names. **Appearance** (System, Light, Dark) colors Plain itself. **Page Appearance** (Dark, Light, Off) is how websites look. Neither reads nor writes the other.

- **Off is the default:** every site as it was made (`FixedChoices.defaultPageAppearance` is nil).
- **A pick on a page is for that site only,** the first one too. The default changes only with Use for All Sites, in Settings, or through the one-time suggestion. A site's own choice survives a change of the default.
- The control is a menu, not a cycle, because a cycle flashes a state nobody asked for. Three glyphs (moon, sun, slashed circle) mean a state never depends on color alone.
- A private tab's picks last for its session and never set the default.
- The strip under the status bar belongs to the page, so a dark page has a dark strip in a light Plain.
- The site list is baked into the page script, because a page must know its choice at document start and cannot ask the app then.

### Page appearance works both ways: Light lightens dark-only sites

Dark uses the site's dark design, else Plain darkens the page. Light uses the site's light design, else Plain lightens it. One engine, `DarkPagesEngine.swift`, does both, with the direction as one value.

- **Colors change by role, not with a filter.** An inverted root turns dark sections light, flips emoji and gradients, and costs a pass over every frame. Pictures, video, canvases, colored logos and text over pictures are never touched.
- **Styling goes through adopted style sheets,** never DOM nodes, so frameworks that hydrate a page never see it.
- **A page that is dark because of what it shows stays as made:** a player, a map, a game, a photo viewer.
- The engine is Plain's own. Dark Reader (MIT) was not used: it remaps colors Safari leaves alone, adds nodes to the page and is about 300 KB per page. No code is copied from it, so there is nothing to credit.

### Page appearance: polish bucket B7

- Text on a dark surface the site made keeps its color when the pair reaches 3:1 (`FixedChoices.darkPagesAsMadeContrast`); under that it is fixed to 4.5:1.
- A border held whole in one variable gets a second variable with its color alone. Repeating the shorthand would reset a width that a later rule sets.
- When a picture's `src` changes, an inversion made for the old one comes off before the next frame.

### Dark pages: known limits

These stay, each for a reason: anonymous `@layer` rules (CSS cannot add to one); style sheets edited in place (no event says so); one very large late sheet (slicing it leaves content unconverted for longer); a grey CSS `fill` in a colored SVG logo; a theme class on a large subtree; closed shadow roots, `about:` frames and pictures without CORS (out of a script's reach).

### The status area over a page darkened in place

A page whose appearance changes while it shows, or that comes back from the back-forward cache with a changed choice, keeps WebKit's old fill in the status area. The tab then carries `statusGround`, and the shell draws that area itself, also in the preview of a bar swipe.

### Appearance is applied to windows

`AppAppearance` sets the style on every window, so sheets, alerts and the keyboard follow. The last choice is also kept in user defaults, because the database opens after the first frame. A web view outside a window ignores the window's style, so the pool sets each web view's own trait.

### The page's obscured top follows the band

Under a top bar, `obscuredContentInsets.top` is the band's visible bottom at every frame (`TopChromeGeometry.pageObscuredTop`), as in Safari. A site's fixed header then sits just under the bar, and the color WebKit extends above it stays behind the glass. Only the obscured top moves: the viewport insets and scroll range stay, so the page never lays out again. Set it last in `applyTopBand`, because setting it can lay the view out at once and run the same code again.

### The page's top inset never follows the bar

On phones and the Duo's outer screen the page runs under the status bar, and its top inset is the status bar's height in every state. With nothing changing, nothing can jump. WebKit's own "top" is minus the obscured inset, so `keepPageTopUnderBar` moves a load, a restore or `scrollTo(0, 0)` to the range's start before the frame is drawn, and leaves a finger's or a coast's movement alone.

### Paper texture

Paper surfaces carry one seamless tile, generated in code (`DesignSystem/PaperTexture`) and drawn as a pattern color. It adds no layer, no blending and no work per frame, and it averages to `Palette.background`, so it matches the launch screen. Use `Paper.apply(to:)` or `PaperBackground()`.

- Night paper is weaker, because the same step is a far larger contrast on navy.
- The reader uses the same pixels as a PNG. SVG noise re-runs its filter on every repaint.
- Increase Contrast and Reduce Transparency drop it to the flat color.
- It is not on web content or glass, and it never moves by itself.

### Sheets on paper

Sheets are system `List`s on the paper ground, with rows on flat paper cards a little lighter than it. Plain rows without cards run together and leave swipe actions no edge. Text is ink, actions are `Palette.accentOnPaper`, titles are New York. Every `List` on paper takes `paperList()`.

- **The header is Plain's own** (`SheetHeader`). At a compact height the system hides a sheet's bar, and Done with it, as the list scrolls.
- A title keeps 12 pt from Done and Back. It leaves the center before it shrinks or is cut (`SheetHeaderLayout`).
- Done, Back and Edit are plain accent text. Glass is for controls that float over a page.
- Search is the list's first row and scrolls with it.
- Settings' menu rows are a `Menu` whose label is the whole row (`ChoiceRow`). A menu-style `Picker` takes taps only on its words.
- A failed read shows one sentence and Try Again, never the empty state.

### The page sheet's popover is one paper surface

On wide screens the page sheet is a popover with a paper background of its own (`PaperPopoverBackground`), so card and arrow are one shape. The system's glass drew a grey outline around the paper.

### What floats over the page centers on the page, not on the pill

Under a top bar the pill is off the middle, so toasts and cards use one guide, `TopBarLayout.overlayCenter`: the page beside a side pane or sidebar. A width that follows the pill has the priority `TopBarLayout.followsPill`, under every priority that sizes the pill, and a card that has gone has no constraints left. Otherwise a card can narrow the address bar.

### One toast

`ToastView` in `DesignSystem` is the only toast. It is paper, not glass, because glass has nothing to show over a sheet and loses contrast over a busy page. Waiting toasts queue (`WaitingToasts`), so none is lost behind a sheet. A toast that stays gives way to a passing one and comes back. Over the open search it sits above the keyboard.

### A message while Plain is in front shows as a sticker

Plain shows its own card, not the system's banner, which would cover the chrome and open nothing in place. The system still decides; `InAppNoticeRules` can only take away.

- It uses the chat's header, so holding it grows into the chat.
- Its words leave at once when private tabs show, the screen is recorded, or Plain leaves the front.
- It is drawn in Metal only while something moves. Its fall is a small simulation, solved once and read per frame.
- The held chat is a child of the browser. Presenting it makes iOS lay out the Duo's status items again.
- There is no setting: mute, Show Previews, Focus and Plain's notifications already say it.

### The clock over a private window is the color for what covers it

Messages filling a private window takes the status bar's style while it covers the clock (`setMessagesHoldsClock`). On iPad the private color runs across the top of the side pane, because the status bar has one color for both ends. The search field that opens with a change of mode is covered with the new color first (`AddressPill.coverWithMode`), since glass keeps its old tint while it moves.

### Second layout pass: one text size per sheet, and bars that fit

Every row of the page sheet keeps to one text limit (`PageSheet.gridLimit`); a row that grows alone takes three lines beside small tiles. Long words in values break at a syllable with a hyphen (`Hyphenation.softened`).

### Glyphs and motion: one reference, `Glyph` and motion by kind

`docs/ui-motion.md` is the reference. `Glyph` names one symbol per meaning, so the compiler refuses a symbol with two meanings. `Motion` has one entry per kind of change. Block is `nosign`, because `hand.raised` is the private mark.

### Haptics under Reduce Motion: what reports stays, what is scored to motion goes

A haptic that reports an outcome, a threshold or a touch still plays. A haptic scored to a motion goes with the motion. The test: if it still makes sense with the screen off, it stays.

### The brand's sun: a real low sun, one recipe everywhere

`DesignSystem/SunArt.swift` computes the sun, and `Brand/tools/gen_icon.py` computes the same stops for the icons. `SunArtTests` checks that the two match. It is a warm disc with a soft rim and a low haze. A hard edge with an off-center highlight looks like a glossy ball.

## The bars, on every screen

Which bar a window has comes from its size classes and bounds, never from the device. Which control shows in which state: `docs/state-rules.md`.

### Shell chrome: bottom pill, vertical bar, no-relayout collapse

The root is a `UINavigationController`, because only bars owned by a navigation or tab bar controller move into the Duo's vertical bar. Everywhere else the bar is Plain's own glass, which moves by transform and alpha. Hiding a system toolbar changes the safe area and lays the page out on every collapse.

### Toolbar snap, page inset and glass container

- `SpringDriver` runs the snap frame by frame, so a finger can take it over mid-way with no jump.
- The page's bottom inset follows the bar's resting state and changes once per motion: at rest when hiding, at the start when revealing. That way a fixed footer never sits under a bar on screen.
- One glass container holds the chrome. Its merge spacing (4 pt) is under the gap between the shapes (6 pt), so they stay separate.

### Scroll chrome: expanded, pill, hidden

Scrolling down takes the phone bar to a small pill, and reading on hides it. A clear move up, a tap on the bottom edge, the page's end or a new page brings it back. It never hides while loading, editing, finding, on an error page, with VoiceOver or Switch Control, or on a short page. Under a top bar the slim band stays instead.

`obscuredContentInsets` does not move the scroll range, so `followObscuredBottom` sets the scroll view's own inset in the same step.

### The bar's collapse follows the finger

Everything in the collapse is a function of one progress value, set per frame. No part has an animation of its own; one that did kept the pill still for ten frames and then made it jump.

- The capsules fade over the first third. Then the glass widens past the pill's frame (`AddressPill.setCollapseOutset`), so no layout runs.
- The resting host and the small pill's host are the same letters. What they share is drawn once (`HostReveal`, `HostLabel.snapshot`), because two drawings on top of each other read as bold. One rasterizer draws every host label, at rest and in motion.
- Motion a finger starts stays tied to the finger. A spring is for the release.

### The phone bar is one row

Back, the pill, Messages and More, on every iPhone without the Duo's bars. Forward joins Back only while there is somewhere forward; a change waits while a finger is on the bar. New Tab is one tap away on the pill, in the page sheet and in More's hold. Two rows cost the page 54 pt.

### The phone bar's grabber: Tabs leaves the row

On the phone bar a sheet grabber inside the pill stands for Tabs. The bar's swipe up opens the switcher. Hidden navigation is used less, so three things make up for it: the grabber itself, Show All Tabs in the page sheet, and the swipe shown a few times by the bar itself (`tab.switcherHint`). That hint starts only right after the person opened a tab, on a quiet screen, and any touch ends it.

- The grabber takes no touch. VoiceOver hears the tab count on the address. More's hold is the tabs menu.
- A compact iPad window has the phone bar too. Wide windows and the Duo's bars keep the Tabs button.

### The SE's phone bar: Forward leaves the row, a private pill may drop Not Secure's symbol

Below 390 pt (`FixedChoices.phoneBarForwardMinWidth`) the bar has one place for history: Back, with the pages forward in its long press. With nowhere back, Forward takes the place. On a private page the warning's symbol goes only when the host would otherwise have fewer than 10 characters. The page sheet still says Not Secure.

### The pill's lead word gives way to its symbol, never to a cut

At most one word stands before the host (`PillLead`): Private, then Reader, Post View or Translated, then Not Secure. Where the word does not fit, its symbol takes its place and the host stays whole. A cut word says nothing, and no word at all would hide the mode.

### Reload in the pill

Reload sits at the resting pill's end on every layout, and becomes Stop (an X) while loading. It shows by the same rule as pull to refresh (`ControlRules.pillReload`). Holding it offers Reload Without Cache as a menu, because a hold that acts by itself is invisible and easy to trigger. That is `reloadFromOrigin()`.

### Reload yields when the name does not fit

Reload gives up its room exactly when the site's name would not fit whole beside it. The answer depends only on the text, the font and the resting width, never on anything it changes, so it cannot flicker. After Reload, the other glyphs yield in the order of "The pill shows the site".

### A pull to refresh lands at the top

The pull loads the shown address again (`Tab.reloadAtTop`) instead of reloading, because WebKit's reload puts the page back at the place its history entry kept. A form's result reloads as usual, since a load would lose the form.

### More looks like More

More is an ellipsis everywhere. A gear would promise Settings and hide the page's tools behind it.

### Haptic-free commands and VoiceOver order

The pill and buttons sit in `ChromeRowView`, whose `accessibilityElements` give the reading order. The glass container ignores an order set on itself.

### Large Content Viewer: every fixed-size glyph in the chrome

Every glyph that keeps its size shows its name large on a long press at accessibility text sizes (`DesignSystem/LargeContent.swift`). A bar button with a hold menu has none, neither on it nor above it, because the viewer holds the menu back. A close button has none either: a hold there belongs to the tab's menu. The Duo's vertical bar has the system's own, which cannot be removed.

### The side bar on the Duo's outer screen

The system draws the vertical bar; Plain draws the ground behind it (`VerticalBarGround`).

#### Duo outer screen: the side bar's own ground, translucent in the theme's color

The column is a veil of the theme's color over the page's edge color, with a short ramp beside the page. The page never runs under it. There is no glass, because nothing moves behind it and the system's buttons are glass already. Increase Contrast and Reduce Transparency make it solid.

#### The side buttons rest beside Messages

While Messages fills the outer screen, every other button in the column is dim and Messages goes back to the page.

#### A button that does not show is not in the Duo's side bar

The system's bar gets only the buttons that show (`shownBarItems`). An item unhidden with `isHidden` while the bar first draws keeps the toolbar's blue tint. The bar also ranks its items only as they are put in, so a changed priority means taking them out and putting them in again.

#### The Duo's side capsule is dark in private

The dark style is set on the bar's own view, found above Plain's Messages button (`updateVerticalBarStyle`). The toolbar's own style does nothing there. Look at this with each new iOS.

### The top bar

A window that is regular in both size classes and at least 640 pt wide has one row at the top: the Duo's inner screen and iPad.

#### Duo inner screen: Safari's top bar

The page gets the whole width and the vertical bar is off. A swipe up from a top bar does nothing. Back and Forward always stay in the row, dimmed when they cannot act.

#### Duo inner screen: the bar in the status row

The row sits beside the Duo's status items, not under them. `StatusCorner` finds them without any device geometry: from the system's occlusion region, else from the camera, else from an assumed region of the same size while the system has reported none. It is read again on every layout pass, since a call widens the region.

#### Duo inner screen: the strip runs under the status items, the buttons sit beside them

The tab strip has its own lane under the status items and spans the whole width. The row ends 8 pt before them.

#### Duo inner screen: a glass band with the host while reading

One band of glass (`TopBand`) lies behind the row. While reading it shrinks to a slim band with the host, and a tap on it brings the bar back. A page always scrolls under the controls, and only glass makes that read as an edge.

#### The top bar's small address is the pill's own drawing

The slim band draws what the resting pill draws (`AddressPill.hostDrawing`). Two texts chosen separately show through each other during the collapse. The capsule is drawn at its real size at every step, never scaled, so its ends stay round. In a top bar the Not Secure warning is never dropped.

#### Duo inner screen: the status items go with the collapse

The clock and battery fade as the bar collapses there. Layout keeps the safe area it had while they showed (`statusLatch`). Giving the difference back as an additional safe area fights with the window controls' inset and loops for ever.

#### Wide top bar: bare glyphs, Back and Forward always there

The buttons are glyphs on the band, with no capsule, since glass on glass adds nothing. The address keeps its glass.

#### Duo inner screen: even pairs around an address in the middle

Beside the status items the order is Back, Forward, Messages, Tabs, the pill in the middle of the screen, New Tab, More. Every place in the row always holds a button, so there is never a hole. Beside the side pane the pill takes the room between its neighbours instead of the middle. At accessibility text sizes the open field takes its full width before the middle.

#### Back and Forward never swap on the top bar

A button that comes back inside an animation is first placed, without animation, in the slot it lands in (`ButtonBar.placeInLandingSlot`). A hidden arranged view keeps an old frame and would animate from there.

### Tabs on the bar

The tab strip has no container: tabs sit on the band and share its width equally, down to 140 pt, and then the row scrolls. It shows with one tab too, so nothing appears or moves when a second opens. After a close by ×, widths hold for 1.5 s, so the next tab slides under the finger. Titles stop growing at the largest standard text size.

The strip's cells must change width in the collection view's own update animation. Inside a `Motion` spring the update sticks and later widths are never laid out.

### The tab strip collapses with the address field

The strip rides under the row's band on the same progress and is clipped at its edge, then hidden. It is not faded away, because glass does not follow a superview's alpha reliably.

### The tabs come back on a move up

A move up brings the strip back with the bar, once the finger has come 8 pt (`FixedChoices.stripRevealDragTravel`), exactly at the finger's pace. A page that moves by itself leaves it tucked.

### Tabs on the bar: the bar coming back mid-page pushes the page

When the bar's spring grows the band with no finger down, the page moves down by the same amount in the same frame (`pushPagesUnderGrowingBand`). The line being read stays under the bar.

### A smooth scroll to the top

WebKit's own top is higher than Plain's, because the page rests under the bar. A page's smooth scroll to its top ends with Plain easing the last step (`FixedChoices.pageTopEaseReach`). A load, a restore and a jump land at once.

### Search sheet and field motion

#### The address bar's stutter

The render server plays the search sheet's opening. `RenderedMotion` samples the spring once and hands over keyframes, because the keyboard blocks the main thread right after the tap. `SpringDriver` stays the clock, so a finger can take over. Views stand at their final places from the first frame, so touches ask where things are drawn (`hitAsDrawn`). The sheet starts with the keyboard's own notice or 12 ms after the first frame, whichever is first.

#### The search field's border comes in from the finger

The border blooms from the place touched, in its own time (0.58 s) after the field starts. Tied to the sheet it was over before the eye found it. The glass has its real size at every step; scaling it squeezes its round ends.

#### A replayed close leaves the host in its place

When a label's text color changes, UIKit may wrap its layer in a second one, and a stopped animation then leaves the label off its place. `endMorph` puts it back whichever way the layers are built, and the next step lays out everything on the glass.

#### The address field keeps one height

The field is 44 pt tall in every pill, centered in the glass. If it gets shorter while the safe area changes, as in a fold, UIKit scrolls the text inside it and never scrolls it back.

#### The address field stays out under a surface that covers the bar

While something covers the bar, the field never takes the keyboard (`addressBarIsCovered`), and presenting such a thing ends the editing first. A late launch step could otherwise open a field out of sight.

### A page covered by Messages: the bar belongs to the page

On wide screens, while Messages fills the window, the bar belongs to the page behind it. A page control first brings the page forward and then acts. No control acts on something the person cannot see. The switcher opens over Messages.

### Sheets and popovers from the bar

#### The page sheet's popover grows out of its button

On wide screens the page sheet is the system popover, shown without its fade, with Plain's spring on its container (`PagePopoverMotion`). The container carries the shadow; scaling the popover alone leaves a grey box. Reduce Motion keeps the system's fade.

#### A top bar's sheet has no swipe

Under a top bar the search sheet has no handle, and a swipe down leaves it open. Cancel or a tap on the dimmed page closes it.

#### Content-sized sheets stay on the bottom edge on a phone on its side

Every UIKit sheet sized to its content goes through `fitContent` (`FittedSheet.swift`). UIKit otherwise fills the window with it in compact height. On its side it takes at most 80% of the height, so the page stays visible to tap. Upright it stops 28 pt short of the most UIKit allows, or iOS takes the drag on its handle for Notification Center. On the folded Duo it starts below the clock and battery.

#### A popover in a window that turns compact becomes the bottom sheet

The popover needs regular width and regular height; every other window gets the sheet, a Pro Max on its side included. `PageSheetController` is the popover's delegate, because UIKit otherwise turns it into a full cover when the Duo folds.

#### Save Package under a top bar points at a More that is on screen

`moreSource` returns only a button that is on screen. UIKit ends the app when a popover points at a hidden toolbar's item.

#### A page menu taller than its room closes its gaps

The gaps close evenly, down to 4 pt (`PageSheetSpacing`), but only if the last row then shows whole. Text, icons and targets keep their size.

#### The swipe back from the glass edge in a sheet

A sheet's card stands a little in from the closed Duo's edge. In compact width the full-width pop therefore listens on the sheet's container (`SwipeBack.placeContentPop`). UIKit covers that strip only when the presented controller is itself a navigation controller, which SwiftUI's is not.

### iPad: the Duo's inner screen

Plain is a universal app with no layout code of its own for iPad. A regular window gets the Duo's inner layout and a compact one the phone's. Feature sheets are centered cards in a regular window. Menu bar commands are the same key commands (`BrowserCommands`), so a key has one rule. A tab dragged out carries its link; a private tab carries nothing.

#### Window controls on iPad

- `WindowControls.topInset` reads the window's own safe area and corner. Read from a view it had already moved, it answered 0 and then not 0, and froze the app in layout.
- An occlusion region as wide as the pages moves no lane.
- With the iPad on its side, UIKit reports the status bar as a tall strip at the window's side, and after a turn it may report the controls where they were. `UIView.occlusions` drops the first and turns the second back.
- iPadOS takes drags that start within about 28 pt of a window's bottom edge. That is not Plain's.

### The line stays under the bar through a fold

Before a pane changes size, the page remembers the first letter of its first whole line (`ContentModeScripts.place`), and scrolls by the difference in the frame of each new layout. WebKit keeps only the block, not the line. A touch, a key or the page's own scroll ends it. A page at its top, zoomed or being typed in is left alone. The app cannot do this from outside, because it hears of the new layout after it is drawn.

### Frameless: only the page

A push of the address toward its own edge hides everything but the page. A tap on the bottom edge brings the bars back. There is no floating button, because it is always in the way of what is read.

- **Only the person ends it.** It is a mode of the window and goes along to the next site and tab. What needs the bars (typing, a failed page, the reader, a question with something to type) has them for a while, and then they go again.
- A question that names its site shows over the page alone. One that does not brings the address back first (`showAddressForQuestion`), and with no address to bring back it counts as Cancel.
- The bar teaches the push at most three times, and never again once a push has worked.
- A sheet over the page changes nothing.
- The update intro id `frameless-2026-12` was never shipped to everyone and must not be used again.

### Frameless: the frame opens

A paper frame folds away at the window's edges as the bars leave. One number, 0 to 1, drives the paper, the bars and the taps.

- It is drawn in Metal on its own thread, so a busy main thread delays the bars, not the paper. The page itself never moves.
- The paper is made ahead of the push, once the page rests (`FramelessPaperMoment`). If a push is faster, the bars go alone and the paper joins from outside the window.
- Only one paper figure is on screen at a time (`PaperStage`). Reduce Motion, Low Power Mode or a hot phone gets a crossfade (`Motion.playsPaper`).
- On the closed Duo the system switches its bar in one step, so pictures cover the page and the column until the page is laid out (`FramelessCovers`).

### A phone on its side

The page is laid out between the sides of the safe area, with its own background beside it, so nothing stands under the camera.

### Post View runs behind the address bar

A post scrolls, so its web view reaches the bottom edge with a page's insets. A player does not scroll, so it ends above the bar on black. Instagram's embed is always white, so the ground under it is white too (`EmbedHostPage.isAlwaysWhite`).

## Tabs and the switcher

### An empty tab is a tab

Every tab is listed and counted, an empty one too. It is saved and restored like the others. Three things set it apart, because it holds nothing: its close leaves nothing to reopen, the archive never takes it, and a link or search arriving from outside may load into the one on screen.

### New Tab stays; the strip's fade lifts when tabs fit; each split half closes; every list close is ⌘W's

- A New Tab stays when its field is closed. An untouched New Tab costs one close, as in Safari. Treating that close as a cancel made New Tab three times in a row leave one tab.
- The strip checks its faded edges again after an animated change ends. A check during the animation still sees the closing tab.

### Always a tab: the fallback empty tab

A window always shows a tab. Closing a list's last tab makes a fallback: an empty tab Plain made, of the same mode and profile (`TabStore.openFallback`). It is marked in memory only. Alone, it looks like "nothing open" (`ControlRules.standsForNoTab`). A reopened tab, New Tab and arriving content take it over instead of adding another.

### No New Tabs nobody opened

Empty tabs used to pile up from three sources, so each has a rule:

- A fallback goes without a trace as soon as another tab of its list shows, whatever way that tab was reached.
- A window merged into another leaves its fallbacks out.
- Each archive pass also closes empty tabs not opened for the archive's interval (`closeIdleEmptyTabs`).

### No tabs in either list; the mode changes in one crossfade

The list without tabs still holds its fallback tab, and `TabStore.loneFallback` tells the interface not to count it. A change between the open tabs and private ones is one crossfade (`Motion.modeChange`) of the page area, the chrome and the ground, so nothing flashes in between.

### New Tab with no tabs, and a start screen that never loses its buttons

New Tab stays available with no tabs; the first one makes the fallback the person's own. The tab row leaves with the last tab and comes back with the first. The start screen reads the keyboard's place from its layout guide, never from a record of show and hide notifications: one missed hide left the buttons invisible.

### Switch to Tab closes the empty tab it started from

Choosing an open tab from the address rows closes the untouched empty tab it was chosen from. An empty half of a split stays.

### One close for every surface; tab undo off in private

`closeTab(_:offer:)` is the only way to close one tab, from every surface. `offer` says only how the close offers itself back. Two functions drifted apart before. A private close keeps nothing, so tab undo is off in private (`ControlRules.offersTabUndo`).

### Close Other Tabs

It closes the rest of the tab's own list: its mode, its profile, its window. Pinned tabs and the tab's split partner stay. The item names its count, asks once when there is more than one to close, and is undone as one batch (`TabStore.tabsKept(byCloseOthersOn:)`).

### Archive after a week, for everyone

Tabs not opened for a week move to the archive (`FixedChoices.defaultArchiveAfter`). The migration `v21.archiveOneWeek` set everyone to that once, whatever they had chosen. It must never be copied, renamed or renumbered, or choices made since would be lost.

### The archive clears itself after 30 days

Archived tabs are deleted after 30 days; their pages stay in History. The archive holds at most 1,000 tabs, and a pass moves only what fits, so nothing is dropped without a word. The prune runs in the tab writer's chain, in order with every other change. The switcher says once how many tabs a pass archived.

### An archived tab leaves the archive once

`TabStore.restoreArchived` brings a tab back only the first time, because two windows can both list it. The window that holds the tab shows it. Any change to the archive reloads every open list of it (`archiveRevision`).

### Find an open tab

- **In the address bar,** up to two matching open tabs lead the rows. The matching rules are history's own, in memory (`OpenTabSearch`); `OpenTabParityTests` holds the two together. Words are folded off the main thread, never on a keystroke.
- **In the switcher,** Search Tabs is a sheet from More and ⌘F. A pull-down would fight the cards' own drags.
- A regular field finds tabs of its profile in every window. A private field finds only this window's private tabs. Return always loads what was typed.

### Tab gallery: the app-switcher cascade on a plain scroll view

The switcher is a row of page-shaped cards, like the system's app switcher. A swipe up closes a card. Wide windows show a grid that pages sideways, with its middle gap on the fold. It is a `UIScrollView` that places a few pooled cards itself, because every card's place depends on the offset and a collection layout would be invalidated on each frame.

A window with the switcher open keeps the page under it, blurred. One gallery is built at idle and kept hidden, so the tap has nothing to build.

### Duo inner: bigger cards

The switcher shows two columns on the inner screen, one each side of the fold. Cards are never narrower than `FixedChoices.tabGalleryMinGridCardWidth`.

### Tab cards follow the finger

`LiftGestureRecognizer` measures from the first touch and chooses the axis after 6 pt. A `UIPanGestureRecognizer` starts late and counts from there, so the card trails the finger. Release runs on a `SpringDriver`, so a card can be caught in flight.

### A close button on every tab card

Each card has a × besides the swipe. It is drawn without a glass view, since one per card would cost every scroll frame.

### The switcher has no New Tab card

New Tab is the "+" in the bar under the cards.

### Switcher open and close keep one stacking order

Cards later than the page's are held above the moving page during the zoom, so nothing changes order when it lands.

### Motion that answers at once: the switcher's zoom, its flick, the rest of the springs

- A zoom from a tap is a Core Animation spring (`Motion.galleryZoomSpring`), so the first frame after the tap already moves. A SwiftUI `Animation` given to `UIView.animate` is stepped on the main thread, a frame or two late.
- The page's bar and the switcher's bar fade one after the other, never both at once.
- The cascade decelerates at UIKit's `.fast`. UIKit knows only its two rates; a value in between acts like `.normal`.

### Under a finger the switcher's page is set, not animated; its release is sampled each frame

Under a finger the page takes one pose per touch (`SwitcherSwipe.pose`) with no animation. The release is `SwitcherSettle`: springs on one clock, starting at the finger's speed, set once per frame. The page's bar follows the same progress. UIKit steps a SwiftUI spring at 60 Hz, which showed on a 120 Hz phone.

### The switcher opens on the mode on screen

Private opens on the private list and regular on the regular one, even when that list is empty. Looking at the tabs never changes the mode.

### The switcher's bar stands still

More, the Private | Tabs switch, and "+" with Done each have one place in every state. A control that is left out takes its glass with it. When room is short the counts go first, then the words get smaller. The bar is drawn from the page's first moved frame on, or its glass delays the opening (`setControlsHeld`).

### The switcher's backlog pass

- A zoom turned around mid-way hands the bars over at the turn (`TabGalleryTransition.onReverse`).
- A grid with more than one page has dots, not a peek of the next page, which would move the middle gap off the fold.
- Four tabs or fewer on a very wide window show as two columns.
- A camera below the safe area's top lowers the cascade. The status bar down the side of an iPhone on its side does not (`TabGalleryMetrics.occludedTop`).

### Empty-tab cards are drawn at rest

Every empty tab of a mode and profile shares one picture, keyed by all it shows (`startPictureKey`): appearance, text size, contrast, shortcuts and more. A new look is a new key, so there is nothing to invalidate. It is drawn at idle from a resting copy of the start screen, never from one with the keyboard up.

### A tab never shown draws its site; the switcher says when tabs were archived

A tab with no picture shows its site's icon, title and host on paper. A snapshot of one flat color counts as no picture (`ThumbnailService.isFlat`), because WebKit may be asked before it has drawn.

### A tab opens with its card's own face

`SiteFaceView` draws that card and the zoom from it. Over a page that was asleep it stays until the page's first paint, at most 3 s, or until the first touch. The page loads under it from the start.

### Site icons

Icons are fetched by the app itself, once per site: from the page's own icon links, then `/favicon.ico`. A favicon service would learn every site visited.

- The request carries no cookies and no cache. An https page's icon must be https.
- They are stored in the profile's own database, and a private tab's only in memory.
- Decoding and scaling run off the main thread, at the size shown.

### Site icons in their own shape

An icon is drawn bare. Only a one-tone mark that would vanish on its ground gets a small plate in the opposite tone (`SiteIconBacking`). It is decided once from the icon's pixels, because the bar's glass has no fixed color to compare with.

## Tab strip, sidebar and private mode's place

### Tab Layout

Above is the default: a tab strip under the wide top bar. Left and Right give a sidebar. It applies where the window has the wide bar and the page keeps enough width; elsewhere the choice is kept and the switcher is the list.

### The skinny bar and the full sidebar

With a sidebar, the bar keeps the sidebar's toggle, Back, Forward, the pill with Reload, and Messages. New Tab, the Private switch, All Tabs and More live in the sidebar, which is there from the first tab. The screen's edge goes back or forward first, and shows a hidden sidebar only when there is no history that way.

### Duo inner screen: the sidebar, in both orientations

A 52 pt rail of icons and a 260 pt list are one column: rows are laid out once at the full width and clipped. Resizing moves only the edge, and the page gets its new frame once. In portrait the wide list opens as a drawer over the page.

A row reaches under the page, so its `accessibilityActivationPoint` is set to its tile.

### The lifted tab

A tab dragged from a list keeps its plate's shape (`TabDragPreview`) and loses its ×. The lifted view belongs to UIKit; a transform of our own would fight its lift and drop.

### Tab strip polish: one reload per action, "+N" at its edges, tabs as wide as their titles

`reloadTabs` compares with what it last showed and applies nothing when all match, since an action and the shell's own pass both ask. "+N" at a faded edge says how many entries are out of sight. It takes no touches.

Never apply a snapshot inside a collection view's reorder handler: it crashes. The reload runs once the reorder is committed.

### The strip and sidebar's last polish: ink, leaving, the cut edge, the landing

A closing tab keeps its frame, shrinks a little and fades behind its neighbours while they slide over its place, all on one spring.

### No mode switch on the strip or in the sidebar

The switcher's Private | Tabs is the visible mode control on every screen. The sidebar's footer has a Private switch too, because it holds everything else about tabs. The strip has none. Night colors and the word in the pill say which mode it is.

### Sidebar rows: right-to-left, accessibility sizes, the split's gestures

Rows are laid out from the left and each frame is then placed for the writing direction (`SideTabMetrics.placed`). ⇧⌘Z is a browser key like ⌘Z: the system asks only the undo manager of whatever holds the keys, and that is usually the page.

## Splits, panes and the side pane

### M3 Duo layouts: panes, side tabs, folds

- `DuoLayout` decides everything from bounds, size classes and `reservedRegions`, as plain values that are tested on macOS. It runs before every layout pass.
- A flat split is two plain frames that meet on the crease. `UIArrangementViewController` holds only a partly folded split. In a portrait-shaped area it hides the second view.
- `PaneSlot` controllers never trade panes, and a web view stays in its slot through a fold, so it is laid out once.
- There is one address bar. It acts on the focused pane.

### A split is one tab entry; closing a half ends it; the tab list stays once shown

`TabStore` owns which tabs belong together (`splits`) and what is on screen (`panes`), and keeps them in step in one function (`settleSplits`). Choosing another tab leaves the split as one entry. Closing a half leaves the other as a single page, never beside an empty pane.

A page resting at its top stays there when its pane changes width: WebKit lays it out again and leaves it a little off. `PageScrollMark` holds it until the page fits its new width. The hold is tied to that event and not to a timer.

### Splits are list entries; one card in the wide switcher; an empty pane never closes its partner

`TabStore.entries` reads the flat order as entries. The halves of a split always sit together, and nothing goes between them. A split pairs two tabs of one mode and one profile. An empty pane holds an empty tab, which a chosen tab replaces.

### A split takes one entry's space everywhere

One card, one strip tab, one sidebar row, with one ×, which closes both. A wide window counts it as one. The phone shows two tabs, since it has no split.

### Sidebar: drag a tab onto another to split, pinch apart to separate

Resting a dragged tab on the middle half of another for 0.2 s arms a split; between tabs the drag reorders. Two fingers moving apart on the entry separate it. The menus and ⌘Z do the same. The strip follows the same rule with the same values (`SidebarCombine`, `TabStripCombine`).

### A reopened split keeps its focus

A closed tab records whether it was the focused half, so a reopened split keeps its focus. The switcher drags a split as one card.

### Split focus: the other pane dims, no border

A light veil over the page that does not have the focus. Dimming the web view itself would let the ground show through. Increase Contrast and Reduce Transparency get a stronger veil and a thin line around the focused pane.

### Duo inner screen: the side pane

A column beside the page for the reader, find results, history and Messages. It exists only under the wide top bar. The page narrows once as it opens. In a split it takes the second pane's place. It is Plain's own column, because `UIArrangementViewController` must not sit inside a split view controller.

Find walks the visible text in the page's process (`PageFind`), stops at 300 matches, gives the page its thread back in between, and marks matches with the CSS Custom Highlight API, which changes nothing in the page.

### The side pane's divider: resize, rests, take-over

The pane rests at Narrow, Half or Two Thirds, never at a free width. Pulled past the page's minimum it takes the whole width, and pushed past its own it closes. No web view lays out while the divider moves: each side takes its new width once, at the end. The width is remembered per window, not set in Settings.

### The side pane's picker

Plain's own control (`SidePanePicker`). `UISegmentedControl` squeezes a segment's image when room is short. The chosen section's word shows whole or not at all.

### The side pane offers Messages from the first frame

The picker asks whether the app offers Messages (`isOffered`), not whether its model exists yet. A pane restored at launch is built before the model.

### The side pane's header on the status line

The header stands on the bar's row beside the status items when all of it fits there, else under them. It moves as one piece. While the divider moves it changes rows at most once.

### The tab switcher has the window to itself: the side pane is put away

The switcher slides the pane out (`SidePaneStage`) without closing it. State and layout do not change, so no web view lays out. Whether it is put away is read from the switcher and never stored.

## Windows and profiles

### Open in New Window: one tab store, a scene per window

Each window is a scene with its own web view pool. The app has one `TabStore`, one content blocker and one set of per-site choices (`AppStores`), so two windows never write over each other. A tab never moves between windows.

- Nothing is written before the saved session has loaded, and a read that fails writes nothing. A write then would replace the saved tabs.
- A window closed for good gives its tabs to Reopen Closed Tab. When no window would remain, its tabs stay for the next scene.
- A test run marks the scenes it makes, and the next normal launch removes them. Only `SceneState` reads and destroys sessions.

### Profiles, no tab groups

A profile has its own tabs, archive, history, favorites and website data store. Settings, per-site choices, downloads and private tabs belong to the app. Two logins to one site is the need people have. Groups are where tabs get lost.

- Personal is the first profile. It uses the default data store and the main database, and it cannot be deleted.
- Every other profile's history and favorites are in a database of their own, so deleting the folder deletes everything.
- Each of those databases gets its daily maintenance after it opens, never opened for it alone: a profile not opened that day is due the next time. Removing the profile ends a maintenance still waiting.
- WebKit will not remove a data store still in use, so the removal is tried again, and once more at the next launch.

### The window's profile changes only by an explicit pick

Only opening something in the switcher's list of another profile changes the window's profile, plus deleting the profile itself. `TabStore.select(_:pane:pickingProfile:)` refuses anything else, so no path needs its own check. A popup or a reopen of another profile stays in its own list.

### Tabs, windows and the bar: audit fixes

- A bar swipe the system cancels never switches tabs. Only a finger let go does.
- A reopen that lands on another window's screen asks that window to show the tab (`AppTabs.requestShow`).
- A context menu's lift begins with the system cancelling the press, so the bar waits 0.5 s (`FixedChoices.barMenuLiftGrace`) before it takes the press as over.

### Offers wait for menus

UIKit has no public way to ask whether a menu is open. Plain's menus report their start and end to `MenuPresence`, and an offer such as Page Appearance waits for the end.

## The address field and search

### Typing loads in the same tab

Whatever is typed, pasted, dictated or chosen in the field loads in the tab on screen, as in Safari and Chrome. A new tab per search piled up tabs, and Back closed them without a word. The one exception is the fresh search after four hours away (`FixedChoices.freshSearchAfter`), which opens a tab of its own so the last page stays.

### The page's address in the field

Over a page the field opens with the address selected and Copy inside it. How the first change is made decides what it means (`AddressFieldIntent`): a change over the whole text is a new query, a change to a part is an edit. It reads only the span the change replaces, never the content.

The selection is drawn once the sheet rests, or its handles ride along with the field. A key pressed before that still replaces everything (`pendingSelection`). With an input method that composes, the text is selected at once.

### Search sheet: the pill grows into it

On phones the pill rides up and becomes the field at the top of a card; under a top bar it widens in its row. One progress value drives it, and the open layout is made once, before the first frame. Transforms and opacity do the rest. Ways out: the handle, a swipe down, a tap on the dimmed page, and Cancel under a top bar.

Dictation runs on the phone or is not offered.

### Search sheet: rows scroll, Messages beside the field on an empty tab

Every suggestion is laid out in a scroll view that keeps the keyboard up while it scrolls. A pull down closes the sheet only from the top of the list. Messages has no button of its own beside the field.

### Search field

A list's search field is its first row, under the pinned header, and scrolls away with the rows (`SheetSearchRow`).

### The search field's options

The microphone and Browse for Me live in one view (`FieldOptions`) that stays the field's right view for good. Swapping whole views would rule out moving from one state to the next. It brings Plain's own Clear button, which clears as an edit so undo works.

### Inline completion in the address field

- The completion is drawn after the text, never typed into it. Setting text while the keyboard types loses letters.
- It comes from the rows shown (`InlineCompletion`), so what Return opens is the row under the field.
- It completes hosts first, never a search, and in private never from open tabs.
- It appears only after one character typed at the end, so not after a paste, dictation or a deletion.

### Frecency-ordered history index

The full-text tables use the frecency order as their row id (`historyRanked`, `historyLead`). A keystroke therefore stops after the rows it needs, whatever the size of the history. Triggers keep the order, so no write path knows about it. A large history moves into the index in the background, a batch at a time, and survives a quit in between.

### Open Copied Link's Paste button is whole

`UIPasteControl` reports no size until the system has drawn its label. Its slot therefore wraps it with Auto Layout and never clips it. The system refuses a Paste button that is cut or covered.

### Safari's gestures and keys

- Keyboard shortcuts are one table (`KeyShortcut`), and each asks the rule of the control it stands for.
- `claimKeyFocusIfFree` gives the keys to the page when nothing holds them, and never takes them from a field or a sheet.
- The trailing edge goes forward first. The side pane's swipe acts only where there is nowhere forward.
- The refresh arrow is drawn as a shape, because the system symbol is not centered on its circle and wobbles when it turns.

## Private browsing

### Private mode you can't miss

Private is told by at least two cues that are not color: the mark and the word "Private" in the pill, plus its own dark ground. The glass is told it is dark, or Liquid Glass picks dark text over a white page. The keyboard is dark, and the field predicts nothing. iOS has no flag against learning, so Plain claims nothing about it.

### Private as a clear mode on wide screens, in Night and Horizon

One window has one mode. The strip and the sidebar list only that mode's tabs, and a split holds one mode. The mode is that of the focused pane's tab. Each window has its own. The colors in the title are gone; see "Private in black paper".

### A dismissal never changes the mode

Closing a sheet, a field or the switcher never leaves private. Only a choice does: Leave Private, the Tabs side, a regular tab. Losing the mode unnoticed is the one failure a private mode cannot have. New Tab and ⌘T follow the window's mode.

### Private rules: Leave Private in More, closing stays private, one Close All question

- Leave Private is More's first item on every private tab.
- Closing the last private tab ends the private session and shows a new empty private tab.
- Close All closes only the mode and profile on screen, and always asks with the count.
- A link from another app opens in private when the window is private.

### Private tabs lock when you leave

Private tabs lock when the app goes to the background or no window shows private any more, as in Safari. There is no setting, and a device without a passcode never locks.

- Audible media holds the lock open. A muted video does not (`Tab.isPlayingAudibly`).
- A cover goes over private windows before the app switcher takes its picture, locked or not.
- A cold start is never private. The one exception is the New Private Tab shortcut.

### Private tabs come back, locked

Addresses, titles and back lists of private tabs are kept in one file with complete file protection, which can be read only while the device is unlocked. It is not in the database, which background work must read. A launch on a locked device reads it later and never writes over it unread. Site data is never kept, so pages come back signed out.

Face ID asks once each time the locked screen appears. It never asks again by itself after a cancel, because the system's own sheet makes the app inactive and active and would loop.

### Private pours in as ink

The change of mode is one motion: a picture of the old screen over the live new one, with black ink between.

- The new screen is live at once and takes touches.
- Metal draws only a narrow band at the surface. Everything that must meet it is on Core Animation keyframes read from one clock (`InkFill`), so a busy main thread holds nothing up.
- Its animations ask for 120 Hz and nothing less. With a lower minimum the system slows the whole display.
- From inside the app a locked private asks first and pours after a yes (`unlocksFirst`). Nothing private is drawn before that.
- Where leaving locks private, no picture of the private page is taken.
- Reduce Motion, Low Power Mode and a hot phone get a crossfade.

### Private folds, profiles turn

Changing profile in the switcher turns both lists a step sideways (`CardsTurn`). Private's own motion is the ink above.

### Private in black paper

The ground is a neutral black (`#121212`) with the paper's grain (`coal` in code). Every step has equal channels, so nothing reads as navy or brown. Steps go up in brightness, since a deeper step cannot be seen on black, and floating glass has an edge line (`Glass.setPrivateEdge`). It differs from a dark page by the grain, the edges, the mark and the word. `InkContrastTests` holds the contrast.

### Private in Pine, with its own mark

Private's mark is Plain's P with a closed eye in its window. It is one symbol asset, drawn by `Brand/tools/gen_private_symbol.swift`, so it follows text size and works in menus. An App Shortcut takes only a system symbol, so there it is `sunglasses`. A view that resolves `Palette.accent` for a layer must watch the private trait (`setPrivateLook`) as well as light and dark. The green of the title is gone.

### The private phone bar: one glyph colour, the word kept on pages that are not secure

Every live glyph on private glass is `Palette.privateGlyph`. On a narrow pill Not Secure shrinks to its symbol before the word "Private" is cut.

## App icon and brand

### App icon: the Coin mark

A cream paper ring around the dawn with one corner folded in, and a P you find second. All icons are generated (`Brand/tools/gen_icon.py`), so every change can be repeated. See `Brand/identity.md`.

### App icons: the Home Screen shows the picker's art

Each icon document has the same art for light and dark. Without a dark fill iOS makes up its own near-black version. The splash and the intro wear the chosen icon's colors (`SplashTheme`), and `AppIconDocumentTests` holds the three together.

### The countdown card wears the app icon's colors

The Lock Screen card takes its outline and ring from the chosen icon (`CountdownCardTheme`). The app writes the icon's name to the App Group for the widget. A card the server started keeps its old colors until its next push, because only the server may move its time stamp.

A timer text styled with a gradient stops ticking on iOS. The gradient is therefore laid under it and masked by the text (`CountdownGradientTime`), and `CountdownCardThemeTests` fails on any other way.

## Splash, intro and the first days

### The launch splash

It plays on a cold launch from the Home Screen or the switcher (`SplashGate`). It does not play for a link, a widget, a shortcut or a second window: there the page comes first. The app is built under it exactly as without it, and nothing waits for it.

#### Launch splash: through the P

The splash is the chosen icon's own field and mark (`SplashTheme`), and the dive goes through the hole in the P into the app.

- iOS cannot vary the launch screen by icon, so the launch screen is plain paper and iOS's own fade brings the splash in.
- A Metal renderer on its own thread draws the dive, so a busy main thread does not stall it. If it is not ready in time, Core Animation plays the same motion. The splash never waits for a shader.
- If the pictures are not drawn by the first frame, that launch has no splash.
- The first touch ends the splash and does nothing else. A tap on something out of sight must not act.
- The keyboard waits for the dive, because iOS draws it above every window. The field has focus from the start.
- Never commit Core Animation changes off the main thread. A commit lays out every window of the app on the thread it runs on. Off the main thread the renderer only draws (`SplashOffMainTests`).

#### Launch splash: the fold first

Before the dive the mark's corner folds over, with a tap as it lands. The taps are scheduled on the animation's own clock, and one whose moment has passed is dropped, never played late.

#### Launch splash: the fold on every splash

Every splash folds, not only the first. Under Reduce Motion there is no fold, no taps and no wait: a still mark and a crossfade. The taps are the motion's own, so they go with it.

#### Launch splash: out of the paper

The mark is first pressed into the icon-colored paper, then bursts out, folds, and the dive follows. The launch screen shows the same imprint in the same place. The relief ships as ready-made maps (`scripts/make-splash-imprint.sh`) and is only colored at launch. The colored pictures are kept between starts (`SplashDiskCache`). A test fails when the files and the code drift apart.

#### Launch splash: one sheet of paper

One shape describes the fold everywhere (`SplashFoldShape`): one continuous sheet that bends, with one light and one shadow. The renderer, Core Animation's strips (`SplashFoldStrips`) and the intro's mark all draw it. A grid cannot draw the crease, because the crease is a line and any grid is coarser.

The technique comes from Pteron, another app of Plain's owner (AGPL-3.0, the same licence as Plain). It was adapted, not linked.

#### Launch splash: the still splash stays under the renderer

The renderer's layer can be empty for some frames after it comes in. The still splash therefore stays under it until the dive starts, and the renderer is chosen only once it has a finished picture.

#### Splash polish: the status bar and the keyboard arrive with the app

The status bar takes the app's style, and the keyboard is asked for, just before the opening clears the screen.

#### The opening is felt whatever is heard, and stronger

The splash's taps play even while other audio plays: they use no audio session. A haptic engine lost to a call is replaced once. iOS mutes haptics while an app records, and Plain cannot tell.

### First-run intro

It shows once, in a window of its own above the browser. After that the launch reads one stored value and makes nothing of it (`IntroGate.shouldShow`). The steps are SwiftUI; the mark and the dawn are Core Animation, so nothing in them needs the main thread. The demo page takes its clutter away piece by piece, which shows what blocking does.

#### First run: one logo

On a first run there is no dive. The intro takes over the splash's own mark, so there is one logo from the tap on, and the icon's paper opens behind it.

#### First run: what opens behind the logo

The opening is a circle from its first frame to its last. It starts hidden behind the mark. The dawn comes out of the mark's own window (`DawnOpening`). The crease, the flap and the shadows are in `MarkGeometry`, which the splash, the intro and the start screen all read.

#### Setup steps in the intro: Browse for Me, shown

A step shows the feature working, and asks for something only when that is the one thing missing. It can always be passed, and nothing reminds of it later. Password managers and widgets have no step, since there is nothing to press. No public URL opens Apple Intelligence's settings, so the words name the place.

#### Apple Intelligence availability, shared

`OnDeviceAI.availabilityCheck()` is the one check for screens outside a summary. An isolated test run is told "not eligible" unless `-PlainAIAvailability` says otherwise, so no test depends on the Mac it runs on.

#### The intro ends in setup

Skip ends the tour, not the setup: two pages follow, for the default browser and the account. Not Now means "go on" on both. No account is ever needed. The default page says "Plain is your default" only when the system says so. Plain Dev, which has no entitlement, plays that page as a rehearsal, and only for its exact bundle id.

#### Intro on wide screens

`IntroLayout.Mode` comes from size classes, bounds and text size: the phone's column, two columns, or one wide column. A folded screen gets one column on each side of the crease. A fold in the middle of a step rebuilds its parts in place and does not play them again.

#### Intro on wide screens: one composed spread

The picture leads and the words with their buttons follow, on one center line and within a fixed greatest size, so a large iPad shows one composition and not scattered parts. Two columns are used only where the window is wider than tall.

### Update intros, and Messages in the intro

Plain has no "what's new" screen. The owner may order an update intro for a feature that needs the person to do something, and it uses the intro's own parts.

- Each has an id and shows once, ever. A new install marks them all as seen.
- At most one shows per launch.
- Every other feature reaches people through its own place and at most one tip.

#### The update intro shows on the first cold launch after an update

It shows whatever screen the launch opens to, but not over a link or a widget's launch. Typing, a tapped link or leaving the app moves it to the next cold launch. A touch that starts nothing does not.

#### Update intros fall through a "not needed"

When a check says an intro does not apply to this person, it is marked seen and the same launch tries the next one. "Not now" keeps its place in the queue.

### The default browser

#### The default-browser reminder really shows

While Plain is not the default, a quiet row in the empty search field and a card on the start screen ask again: the day after the intro, 14 days later, then every 30 days. Closing it ends it for that wait. There is never an alert, a badge or a notification, and never one in private.

The system answers `isDefault` at most four times a year, so Plain spends the answers carefully (`DefaultBrowserStatus`). Silence is not proof: with a check owed and no answer to be had, Plain stops claiming to know. The system log says in one line why the ask shows or does not (category `default-browser`).

#### The default-browser card trusts a web link, waits for a real "not the default"

A web link from another app proves Plain is the default, at no cost. A Handoff page does not, because Plain advertises its own pages there. The card needs a real "not the default" or an unprovable state, never just a failed read.

#### Two later asks for the default browser

`DefaultBrowserAsks` turns dates into "is an ask due"; the shell only places it. The row is decided before the sheet's first frame, so nothing arrives under a finger. A trip to Settings ends an ask only once Settings opened.

#### Noticing that another browser was picked

A proof lasts 5 days (`FixedChoices.defaultBrowserProofLasts`). After that the next launch asks the system, or 30 days once it said "still the default". No path ever asks a fifth time in a year.

#### The default-browser card on the start screen

The start screen draws the card itself in UIKit. An empty tab's picture is drawn off screen, which leaves SwiftUI's drawing out.

### The start screen, pressed into the paper

When search opens by a tap, the start screen's parts sink into the paper as blank imprints, and come back when it closes. A new tab is made the same way.

- `StartReliefArt` draws the pictures once, off the main thread. `StartRelief` moves only opacity.
- Under a finger there is no imprint. A person can hold the sheet anywhere, and blank outlines that stand still look like a screen that has not loaded.
- Every layer already holds the value of its end, so whatever stops the motion leaves the screen whole.
- Tabs opened within 10 s of each other come without it (`StartMaking`).

### Music in the intros

A quiet recorded piece plays in the onboarding intro and the update intros, and nowhere else.

#### Intro soundtrack

Five stems play in sample sync through `AVAudioEngine`, and a slide is a mix of them. The interface never waits for the music. Everything runs off the main thread, and the engine is released when the music ends. Each stem file carries some of the loop's neighbours at both ends, so AAC decodes the seam without a click.

#### Intro music: one glyph, on at every launch, never saved; the ringer does not matter

One button turns the music and its haptics on and off for this launch (`MusicToggle`). Nothing is saved. The session is `.playback` with `.mixWithOthers`, so it never stops another app's audio.

#### Intro music: always recoverable, one saved choice, fades, timing

Whatever silenced the music, a way back stays: Plain looks again every 2 s, and the button never hides for a choice. Sound fades and is never cut, except for a call or unplugged headphones. A call is over when CallKit's `CXCallObserver` says so. Haptics are timed to when the sound leaves the device. There is no saved choice any more.

#### An intro's sound, feel and button come from one answer

`IntroSound.decide` is one pure function for what is heard, felt and shown. Under other audio the button shows Off, and a tap plays over it. No public API tells a stream of silence from sound. The log says why an intro is silent (category `soundtrack`).

#### Intro haptics: the music, felt

Haptics are made at run time from the same `score.json` as the music, so the two cannot drift apart. They play only while the music is heard: at volume zero they would be taps with nothing to follow. Zero volume also shows the button as Off, and its tap opens the system's volume slider.

The symbol is `apple.haptics.and.music.note` wherever haptics are named with music. Apple allows it only for that and only unmodified.

#### Intro music, redone as a played quartet

Rendered by `scripts/make-soundtrack.sh` from multisampled recordings. Only the rendered audio ships; none of the sources below is in the app or the repository. The same credits are in Settings > About > Intro Music and in the soundtrack's `NOTICE.txt`, and a test keeps the two the same.

| Source | Licence |
|---|---|
| FreePats Spanish Classical Guitar (guitar) | CC0 1.0 |
| Karoryfer Shinyguitar (hand noises) | CC0 1.0 |
| Karoryfer Sneakybass (upright bass) | CC0 1.0 |
| Karoryfer Swirly Drums (brushes) | CC0 1.0 |
| Versilian VCSL (shaker, vibraphone) | CC0 1.0 |
| jRhodes3d, Jeff Learman (Rhodes) | Samples CC BY 4.0; music made with them CC0 |
| Voxengo IM Reverbs, "Small Drum Room" (the room) | Free for any use, not redistributed |
| GuitarSet, Xi et al. (timing measurements) | CC BY 4.0 |
| sfizz (the sampler, a render tool) | BSD 2-Clause; not linked or shipped |

### Haptics: abundant yet purposeful

`Haptic` names the kinds of feedback, and everything goes through it, so there is no `.sensoryFeedback` in SwiftUI. Rules for use: `docs/ui-reference.md`, "Haptics".

- Two calls within 60 ms are one event and the first wins.
- A failure is a warning, never the error pattern. Error's three hits read as an alarm.
- Generators belong to a window. They are silent without a Taptic Engine, so there is no check for one.
- Only the splash and the intro's music use Core Haptics.

### Haptics, phases 3 to 5

- A toast carries its cause's haptic and plays it when it is seen.
- A retry that fails again is found by counting failures (`RetryWatch`), because an instant refusal can start and end within one update.
- `ThresholdLatch` holds the both-ways rule for every gesture with a line to cross.

### One circle for every button that turns on

`OnCircle` is the one component for round buttons that toggle in place. A bar button whose image is swapped is rebuilt by the system and loses fast taps, so the circle lies over the outline instead. Messages in the Duo's vertical bar is Plain's own view, because UIKit offers no size for its own disc.

## Summaries, dictation and the page sheet

### On-device AI: Browse for Me and Summarize Page

Both run on the device with `SystemLanguageModel`, never on a server. `Intelligence` holds the pipeline, and the rules without a model are in BrowserCore. Where the model cannot run, the entries are left out with no explanation.

- A summary is a sheet, not a tab: nothing about it enters the tabs, history or the saved session.
- Pages for Browse for Me load in hidden views with a fresh, empty data store and JavaScript off, so the person's cookies never reach a page they did not open.
- Each point cites its sources by number, checked against the sources that were read.
- Dictation is over before the model starts. The two overlapped once and the run failed.

### Browse for Me result source

Results come from a search page read in a hidden view, so no key and no server are needed. The person's engine is used where its page can be read (Bing), and DuckDuckGo's light page everywhere else. A redesign can break the reading, so the parser is tested against saved pages.

### Summaries: text answers so news isn't refused; every failure avoided or recovered first

The model answers in text with a fixed line layout, read by `SummaryText`. Apple's guardrails for transforming content apply only to text answers. With a generated type (`@Generable`) the model refused ordinary news.

A run is retried once at most, and only before a point has shown. Every failure has one line of Plain's own words (`SummaryFailure.message(for:)`), and Try Again shows only where it can help.

### Summaries: the model declines with Plain's mark, not in its own words

The instructions define a mark for "will not summarize" (`FixedChoices.summaryDeclineMark`). A refusal in prose cannot be told from a summary without judging its wording, and that would work in one language only.

### Summaries: every failure in Plain's words, pinch to summarize, tips for updaters

A pinch in on a page at its smallest zoom summarizes it. The recognizer cancels no touches and begins only at the smallest zoom, so WebKit's own zoom is untouched. It is taught once in the intro, and by one tip to people who used the menu twice. At most one tip shows per launch.

### Reporting a summary

The summary sheet has one Report row, because App Review 1.2 asks for a way to flag generated content. Its route is anonymous: no account and no device id. It sends what the sheet shows and the address without its query, never the page's text.

### Dictate waits for the person

Dictation ends after 30 s without a new word, or at once when the person does something else or the app leaves the screen. Ending there is explicit, because Plain may play audio in the background and iOS would let it go on listening. Words before a pause are kept (`DictationTranscript`), since the recognizer may start over after one.

### Dictate answers every tap

A tap that cannot listen says why, every time, except right after a no in iOS's own question. Dictation switched off in iOS is error 201 of `kLSRErrorDomain`; the note points to the keyboard's own microphone, which offers to turn it on. An Allow in the first question starts listening even if the field closed under it.

### Dictate asks again after a no

Whether the phone can recognize speech is asked again after a no, as the field closes and as Plain comes back. A cold start can answer no by mistake. A microphone that arrives in an open field waits until the field is at rest.

### The page sheet, simplified

More opens one sheet with one order on every screen, and a block shows only where something in it applies. Everything Plain remembers for a site is in Site Settings, zoom and hidden items included. Reopen Closed Tab, Archived Tabs and New Private Tab are with the tabs they act on. The order and the rules: `docs/state-rules.md`.

### Address focus and the page sheet: Arc's two intents

Going somewhere starts at the pill, and acting on the page starts at More or a long press on the pill. What the open field shows comes from memory (`AddressBarData.focusContent()`), so it is there in the first frame and nothing is fetched on focus.

A copied link is noticed by the pasteboard's change count and its patterns, which raise no paste alert. Another app's link is never read before a tap.

### Switched-off features: one quiet line at the moment of need

Plain speaks only when a switch in Settings blocks what was just wanted, with one line in that place. It says nothing at launch, nothing before iOS's own question and nothing right after a no.

WebKit refuses camera, microphone and location by itself when Plain has no permission, without telling Plain. While such a switch is off, `AccessRequestWatch` therefore wraps those calls in the page's own world. It is the one engine script that has to be there, and with everything allowed pages get nothing.

### Settings: no explanatory footers

A settings screen is its title, its controls and its field labels. A line shows only for an error or a blocked state. How things work belongs in the privacy policy. See `docs/ui-reference.md`.

### Settings, simplified: the person first, rows in cards

The account leads, then cards by how often they are needed, and the one destructive button is alone at the end. The Passport is the only account screen, and Settings opens it without copying any of its rows.

## Things people keep

### Bookmarks and the reading list

Favorites are one flat list; there are no folders. The reading list keeps pages to read once, with the reader's article saved for offline. The copy opens only when the live page fails for want of a network, never over a certificate warning. Clearing history keeps both lists.

### Downloads list: kept, findable, files only when finished

- One `DownloadCoordinator` serves every window.
- WebKit writes into a cache folder and a finished file moves to Downloads, so Files never shows a partial one.
- The list survives a relaunch for regular tabs only. Clearing history empties the list and leaves the files.
- Retry starts again and does not resume; resuming depends on the server.
- Plain never deletes a file it cannot prove is the row's own. The file's number is stored for that (`DownloadEntry.fileNumber`).

### Import from another browser

One screen in Settings holds the whole flow, and nothing is written before Import.

- The system's own browser import comes first where Plain has the entitlement.
- Files are recognized by content, because Safari's file names are localized. The zip is read with Apple's Compression and the system's zlib, with size limits; there is no third-party library.
- Everything goes to the window's regular profile. Private is never written.
- A clear or a delete stops an import under way, so cleared history does not come back.

### iCloud sync

`CKSyncEngine` syncs open tabs, favorites, the reading list, history and packages from the databases Plain already has (`CloudSync`). The system's iCloud switch is the only off switch. Private tabs are never sent.

- **Tracking:** SQLite triggers mark every change in `syncOutbox`, so no writer has to know about sync.
- **Zones:** one for the profile list and open tabs, one per profile for the rest. Only a deleted profile record deletes a profile; a missing zone deletes nothing.
- **Fields:** addresses, titles and names are in `encryptedValues`. Record names are random, because a hash of an address can be guessed.
- **Merging:** the newer change wins. History is the union of visits, and a month of it syncs.
- **Accounts:** signing out keeps what is on the device. A different Apple Account gets only changes made from then on, never data from before.
- **Deletes:** a history delete not yet sent is held for its own account. A delete whose address cannot be read is dropped, or it would delete everything.
- **Schema:** `docs/cloudkit-schema.ckdb` is the schema. A new record type or field must be deployed to Production before a build sends it, or iCloud refuses the change for good. `SyncSchemaFileTests` compares it with the code.

### iCloud tabs: other devices are hidden, never deleted

No device deletes another device's record. A silent device is hidden after 14 days. Clocks and caches are too unreliable to decide that a device is gone.

### System integration: intents, Spotlight, widgets, controls, Handoff

- App Intents, widget links and Handoff all become one `PlainCommand`, which the browser performs as a tap would.
- Intents live in the app target, because App Intents reads its metadata from the target that declares them.
- The widget extension reads only a file in the App Group, never the database.
- Plain Dev has its own App Group, link scheme and widget id, so the two apps never touch each other's data.
- Handoff sends the page on screen, never a private one.

### Spotlight: no pages

No page reaches Spotlight or Siri suggestions, by title, address or text (`FixedChoices.spotlightGetsNoPages`). `scripts/lib/check-isolation.zsh` fails on any indexing in app code. Older builds did index favorites, so each new build clears the index once.

### Share sheet: Read Later and Add to Favorites

The share extension never opens the database. iOS may suspend it while it holds a file lock, and that ends the app and can tear the file. It writes one small file per page in the App Group (`ShareSaveInbox`) and the app imports it.

- A record is deleted only after the save has reached the disk (`AppDatabase.makeDurable`), and importing twice changes nothing.
- Pages go to the Personal profile. The extension cannot know which one is meant.
- An extension cannot open its own app, so there is no Open in Plain.

### Share sheet: a card sized to its content

iOS gives a share extension only the large sheet, so the extension asks for the full screen and draws a card over the dimmed app itself. Sending comes first; Read Later and Add to Favorites sit at the card's foot and give way to the note and Send once someone is picked.

### Add to Home Screen: the system's action in the share sheet

`SFAddToHomeScreenActivityItem` stands beside the page's own item. The tab's web view is not handed to the sheet, because the pool owns every web view. It is never offered in a private tab, since an icon would be a lasting trace.

### Package tracking codes

Plain recognizes tracking codes in chats and opens the carrier's own page. It calls no tracking service and shows no status.

- Codes with a check digit are recognized anywhere. Codes that are only digits also need Apple's detector and a word such as "package" nearby, or phone numbers would match.
- Plain builds the carrier's address itself (`PackageCarrier.trackingURL`). Apple's goes through a redirect.
- Saved packages are browser data: they live in the profile's database and sync.
- **Licence:** the check-digit rules follow jkeen/tracking_number_data (MIT). They were written again in Swift and no file was copied.

### Packages, polished

A message that is only a code is drawn as the package strip itself. A code among other words is a chip where it stands, up to eight in a message. A code typed by hand is taken at the person's word, and an unknown one is saved without a carrier.

### Packages from a carrier's page

A carrier's tracking page shows a package glyph in the pill. The code is read from the address only (`PackagePages.code(in:)`), never from the page, and it belongs to that carrier whatever its form. It is never shown in a private tab.

### Packages' update intro

One informational slide with the id `packages-2026-12`. It is not needed by someone who already saved a package.

## Posts from other sites

### Post View

A post from another site shows in that platform's own official embed, under a header with Show Website. It is for people who do not have the platform's app.

- App links come first. Post View is decided only when the page's answer arrives, after iOS had its chance to open the app.
- A post the platform will not show falls back to its real page by itself.
- Show Website is remembered for that post in that tab.
- The embed runs in a non-persistent data store with none of the person's cookies.
- Plain never plays a scraped media file: the addresses expire, and the platforms' terms forbid it.

### Post View, more sites

Reddit, Facebook videos, Threads and Spotify have embeds too. The platform is read from the address (`SocialLink`) and never sent in a message, so older builds keep working. Facebook and Threads send the same signals for a refusal as for a post, so the embed's document is read once to tell them apart (`EmbedDocumentCheck`). A visit is recorded when the post shows, once per open.

### Post View: a link from outside loads its page

A link another app hands to Plain always loads its real page. Apple requires that of a default browser. The tab is marked (`Tab.markArrivedFromOutside`), and the mark covers redirects. A link tapped inside Plain still gets Post View.

### The post viewer

A card tapped in a chat opens over the chat and not as a tab.

- Its page is a tab in no list (`EngineTabs.makeDetachedTab`), so the switcher, history, sync and the saved session never see it.
- Open as Tab moves the same web view into the tabs, so nothing loads again.
- Nothing loads before the tap: loading early would tell the platform which posts a friend sent.
- A closed post stays ready for one minute.

### A post over a chat ends at the closed Duo's column

The viewer over a chat takes its sides from the page area (`postViewerFrame`), like a tab's page.

### Post previews: every shared link gets its card

The sender's device builds the card, so the receiver's never asks the site.

- A share link becomes the post it leads to. A page's own claim about its address is trusted only for its own site.
- A sign-in, consent or check page is never read into a card.
- Send waits at most 1.5 s for a card, and a card never changes after it is sent.
- Sites are marked with SF Symbols. Plain ships no one else's logo.

## Language

### Localization: one String Catalog, Spanish first

One catalog in the main bundle serves the app, its extensions and the UI tests. SwiftUI's literals look only there, so a catalog per module would leave every new `Button("x")` in English without a sign. Package tests have no catalog and see the English keys.

The key is the English text. No sentence is put together from pieces. `scripts/l10n.py lint` fails on shown text that is not in the catalog or has no Spanish. How to work with it: `docs/localization.md`.

### Spanish brought up to 1.0.1

- The Spanish app has the English layout. A line that does not fit gets a shorter wording.
- Text that a hot view sets again and again is a `static let`, so scrolling and animation never look anything up. iOS relaunches the app when its language changes.
- Plain Team's cards speak the question's language and keep both in code (`TeamWording`).

## Small things

### UX audit leftovers: legibility, landscape, Back to the opener, errors

- Each floating glass shape has a paper ground of its own shape (`ChromeScrim`), because Liquid Glass lets body text through almost sharp.
- A phone on its side has one bottom row.
- Back from a link's tab slides the closing page off its live opener.
- Addresses that https cannot help, such as an IP address or a local name, load as asked (`NavigationRules.keepsHTTPAsRequested`).
- Error sentences come from the error's domain and code (`LoadFailure`).

### UX audit fixes

Copying a `WKWebViewConfiguration` shares its default page preferences. A helper that changes them must assign a new object, or it changes every later page.

### Update Plain

It always opens the App Store page. Nothing tells a TestFlight install from the one App Review uses.

### The lost page

A page that cannot be reached offers a small game with a paper plane, started only by Play Instead. It is offered only where waiting is all there is to do (`LoadFailure.isUnreachable`), never beside a warning or a choice. Nothing is stored. It is made of Core Animation layers and one display link, because a game engine cost far more on the first frame. The world has the same height in units on every screen, so it plays the same everywhere.

## Messages: accounts and the Passport

The specs are the contract: `docs/messages-protocol.md`, `docs/messages-api.md`, `docs/messages-auth.md`, `docs/messages-storage.md` and `docs/messages-account-data.md`. The sections here say why, and what the specs leave open.

### Messages sign-in, from the user's side

Continue with Apple is the main way in, with a quieter Email beside it. Email takes a six-digit code and no password: nothing to forget, reuse or leak. The code's mail names the web host it is for, so iOS offers it only there. A new account then gets one profile step, with an optional name and a username. The screen says "username"; the code says `handle`.

### Messages: Apple only, open sign-up

Passkeys are not offered: a second way in beside Apple only confused people. The engine and the server keep their passkey calls, and no screen uses them. Sign-up needs no invite. The gate's code stays behind one row in the server's `settings` table, and an account cap stands whatever that row says.

### Sign-in on one page that reveals itself, everywhere

`PassportSignInForm` is the one form for the Passport and the intro. Each answer reveals the next part on the same page. Two places that offer the same account look the same.

### Sign-in: every route lands, and the name Apple sends is never lost

Apple gives a person's name only once, at the first sign-in ever. `AppleNameMemory` keeps it on the device until an account has taken it, so a sign-in that fails halfway does not lose it.

### Passport: sign-up, the card, friends and links

One card stays on screen from the offer to the finished Passport: blank, then filled in as the person types, then printed.

- The scanner follows the app's active state from `UIApplication` notifications. In a cover shown from a hosting controller `scenePhase` never became active and the camera never started.
- Links from outside (`/@username`, `/join`) are taken where links arrive (`PassportLinkCenter`), also at a cold launch.
- The Passport's server follows the engine's server (`FixedChoices.MessagesServer`), never the link scheme.

### Passport from the browser plays no music

The sheet is a tool there. Music belongs to the intro.

### The profile belongs to the account, not the device

The name and photo are kept at the server in one sealed blob, under a key derived from the account key. The server sees a size and a revision, never the content. An account is "ready" only after its profile is read, so a reinstall never shows an empty name. A write names the revision it read, and the person's own save wins.

### Account data follows the account: settings record and history log

Two sealed stores, both under keys the account key derives:

- A **settings record** by revision, for what the person chose: pins, mutes, trust, read receipts, hidden messages. Changes are operations merged on the server's revision, never a whole copy, so two phones that pin at once both keep their pin.
- An append-only **history log**, for what the account received. Every device makes the same id for the same message, so the server keeps one copy. A new phone applies the log through the same code as live messages, so there is no seam and the order does not matter.

Unsend and Delete erase the message's records, and the server never stores those ids again. A trust choice made on one phone counts on the others only for the same key. Design: `docs/messages-account-data.md`.

### Messages: account data the same on every device

- Every activation and reconnect starts the settings, profile and history sync, so a missed event is made good.
- A friend's name is the newest by server time; a group's name is the newest by `seq`.
- The server's block list is the account's. A phone puts its own blocks back only after a server restore.
- Sign Out first sends what the account lacks, for at most 3 s (`FixedChoices.messagesSignOutFlushWait`). What could not go is kept, sealed, beside the pending sign-out and goes before the session ends.
- An answer for a session the phone no longer holds changes nothing.

### Messages history: complete, whatever happens to a phone or the server

- A history record whose sender's key is not known yet waits (`history_wait`) and is tried again when that sender's list or trust changes. Only an unknown outcome, such as no answer, stops a pass; a final refusal skips one record.
- Restored messages are unread past the account's read position, the same on every phone. The positions are read before anything is counted.
- After a server restore, every phone sends its last 35 days again (`FixedChoices.messagesHistoryReseedWindow`). An unsent message goes as an empty place, so it does not come back.

### Messages accounts and the device lifecycle

- A phone without the account key waits for iCloud Keychain and then asks. It never replaces the key by itself.
- A new key reaches iCloud Keychain only after the server has taken it, so a refused replacement cannot overwrite the real one.
- "Sign in again" never makes an account, and never erases another account's data without asking.
- One enrollment runs at a time, and it stops before it writes if a Sign Out came meanwhile.
- Prekeys are saved before they are uploaded, and a retry sends the same bytes.
- Sign Out works offline. The data goes at once, and the token is kept alone until the server confirms (`PendingSignOuts`).
- A daily background refresh keeps prekeys ahead, so a phone that is not opened for weeks stays reachable.
- A phone asks the server to keep its messages for 26 weeks and then holds keys for as many. Keys for weeks far ahead are made after the connect and replaced every week, so they never hold up a text and a copied phone does not hold them for long.
- What the server promised once is kept for, also when it takes the promise back or its answer was lost: a key deleted too early loses a message for good, one kept too long costs nothing that matters.

### Messages: account lifecycle edges

- A phone whose account was deleted elsewhere learns it even while it shows "Sign in again": its ended token is kept only to ask for the account's status.
- iOS keeps Keychain items when an app is deleted. `FreshInstallSecrets` turns the old install's token into a pending sign-out, so the old device leaves the list and does not count toward the limit.

### Messages: when Plain asks for notifications

Plain asks on a card right after sign-in, and once more with a line over the composer after the first message has left. Each comes before iOS's question, which can be asked only once. A no is not asked again. The answers are kept per device, because iOS's permission is per install. Quiet (provisional) delivery is not used, since it would hide a friend's message.

### Messages: a new phone, New Message and the chat's edges

- Every screen says in the same words where setup stands (`MessagesWording`), and gives the next step.
- In New Message a tap on a person opens the chat. A group is its own step.
- A failure shows on the sheet that is up, never behind it.
- A note that is too long is cut, never the link it goes with (`MessagesNote`).

### Messages: dev sign-in

`POST /v1/auth/dev` makes or opens a test account from a name, for the simulator and the engine's live tests. The route exists only when the server runs as dev and has its secret, and the production configuration refuses that secret. A Release build never carries it.

### Messages: test friends on the dev server

`tools/plain-friends` runs friends that answer on the dev server. It is a separate Go client written from the protocol's text, so it also proves that the spec is enough to build from. Its keys are made on its own machine. It checks itself against `protocol-vectors.json`.

**Dependencies:** `golang.org/x/crypto` (BSD-3-Clause), because Go's standard library has no public ChaCha20-Poly1305, and `golang.org/x/text` (BSD-3-Clause) for Unicode normalization.

### Phone smoke sender

`scripts/phone-smoke.sh` sends with a `smoke` mode of `tools/plain-friends`, under its own dev account and state. The running bot is not used, because one account state may be served by one process only.

### A new device without the account key: the ask, Start Fresh, and a phone that keeps looking

A phone waits ten seconds for iCloud Keychain (`FixedChoices.messagesAccountKeyWait`), then asks, and keeps looking while it asks. A key that comes late finishes setup without a tap. The action has one name everywhere, Start Fresh, and one line says what it costs. The Passport runs it, because it owns the fresh sign-in.

### A new device's journey: Use Another Device, the Start Fresh limit and notice

An account's key comes back in one of three ways: iCloud Keychain, a scan from another signed-in device, or Start Fresh. There is never a recovery code, a PIN or a key held by the server.

- **Use Another Device:** the new phone shows a code, the old one scans it and asks for its owner, and the key travels sealed through a relay the server cannot open (`docs/messages-protocol.md` §6A). The code is plain text and not a link, because any app can claim a link scheme.
- It is offered only when a device that can scan is signed in. The key it brings stays on that phone, never in another Apple Account's iCloud Keychain.
- **Start Fresh** ends every other session of the account and is limited per day. The account's owner always gets one more, proved by an ended session's token.
- One type, `ResetProofVault`, owns every ended token. Handled path by path, the proof was lost on one more path each time.
- Every failure after a scan offers its one way on.

### Sign Out leaves nothing of the account

Nothing about the account stays on the phone after Sign Out, not even hashed: messages, countdown records, cards, reminders and App Group files all go. Only the pending sign-out itself stays until the server has confirmed it.

### Pending sign-outs: Keychain item is the durable record, `signouts.json` is an index

The token is saved in the Keychain first, and items the index misses are still found and ended. If that one write fails, Sign Out fails visibly and erases nothing.

### Sign Out carries unseeded history in its leftovers

Messages that had not reached the history log yet are sealed into the sign-out's leftovers and sent with that account's own token before the session ends. Another account on the phone can neither read nor send them.

### An erase never runs before unsent history is saved; a missing key never blocks forever

Sign Out, an account switch and a recovery first write the sealed leftovers to disk; if that fails, the step stops. A key that may still arrive makes a switch wait. A key that cannot arrive does not block it, because those rows could never be sent from this phone.

### Damaged account ledgers: strict readers and 3-boot recovery

`pending-deletes.json` and `forget-joined-key` are read strictly: one bad entry marks the whole file damaged, and it is not rewritten in silence. After three launches in a row (`FixedChoices.damagedLedgerRecoveryAttempts`) the file is kept aside as `.damaged`, the worst case is assumed for the unknown entries, and the session stays, so the data loads again from the server. A read error is not damage and counts for nothing. A marker on disk lets a recovery that was cut short go on.

### A damaged database is repaired, and made again only on sure evidence

What does not open with SQLite's two codes for damage, twice, is deleted in the same launch: nothing is received or sent meanwhile, and what waits for the phone on the server expires. A database that opens is never deleted because a check finds a fault: Plain still works then, and a reset takes what the account cannot give back. Only a queue, an outbox or a new device's setup that stays blocked after a repair leads there, in the launch after it: a chat is read with its outbox rows, so until then the chats may look empty. The damaged file is not kept aside: it holds words that Unsend, Delete and Sign Out promise to remove, and nothing could read it.

### A damaged session file is written again from the store, or the folder is erased

Which account the files belong to is read from the store, and believed only when its row is bound to the device key in the Keychain, which a Sign Out and an account switch both delete. The person signs in again: the token in the Keychain names no account by itself, so it goes to the vault of ended tokens and is never used. Where that proof is missing, or a Sign Out was asked for, the folder is erased: nobody may see chats whose owner is not known. It takes three launches in a row, like the ledgers, because one of the two ends erases. A damaged remembered Sign Out is finished for the session that is surely here: the file exists only because someone tapped Sign Out.

### Damaged-ledger recovery erases a store it cannot attribute

A store that does not match the signed-in session is erased without saving its unsent rows, because no token on this phone may send them.

### A confirmation hangs on its control, outside its `.disabled`

SwiftUI draws a `confirmationDialog` as a popover from the view it hangs on, so it belongs on the button. It comes after the button's own `.disabled`, or its buttons are disabled too. At the accessibility text sizes these questions are Plain's own sheet (`PlainQuestionSheet`), since the system's popover and alert cut their text there.

### The keyboard sheet holds still while it is dragged

A sheet's content is fitted when the keyboard moves, never while the sheet moves. Pinned to `keyboardLayoutGuide`, the page got a new height in every frame of a drag. SwiftUI's own keyboard room is off on each screen in the sheet (`keyboardFittedPage()`), because every `NavigationStack` screen takes it by itself. `SheetDragTests` guards it.

### Passport: the card turns as paper

The card is drawn by the splash's Metal parts from pictures made once. The live SwiftUI card stays under it, for VoiceOver and until the pictures for exactly this card are ready (`PassportCardArtKey`), so an old username or code never shows.

- The mark has one source, `SplashArt`, on the live card, in the pictures and in the turn.
- The code is not in the pictures, because it is renewed while the card is open.
- The card's light uses only the chosen icon's own colors, at most two neighbouring hues. It never looks like a rainbow.
- Without Metal and under Reduce Motion the live card turns or fades as before.
- Motion stops with the Passport closed, in the background, under Reduce Motion and in Low Power Mode.

## Messages: the engine

### Messages engine: storage choices

- `MessagesService` is the only seam: plain values out, actions in. Under it is `MessagesBackend`, with the live `MessagesEngine` and an in-memory one for previews and fixtures.
- The database belongs to the `Messages` target, not to `Storage`. The engine owns the one instance and nothing else reads it.
- Sending is synchronous and optimistic. A message and its outbox row are committed in one transaction, under an id the caller gives, so a retry or an import can never send twice.
- Own edits and reactions apply when they are sent. Their echo only gives them their `seq`.
- Queue rows are processed one at a time, in arrival order.
- A row that must be found again is matched by its `client_id` too. SQLite gives a deleted row's number to the next insert, and a seal once landed on the wrong message that way.

### Messages in the app: the wiring

One `MessagesService` per process, made after the first frame (`AppServices.startMessages`). Making it touches no disk, Keychain or network. `MessagesEntry` tells the shell that Messages exists.

iOS hands a launch from a notification only to a delegate that is set before the launch ends, so `MessagesLaunchReceiver` holds that place until the engine is there.

### Messages delivery: what is sent, what retries, what the counts say

- A card carries only an https page. Any other link goes as text (`linkAsTextUnlessHTTPS`).
- "Not Delivered" comes only after a full run of tries, and unanswered sends of the last day go again at the next connect with the same sealed bundle.
- A sealed bundle that got no answer may be at the server. It is never dropped, also when its message is unsent meanwhile: it goes again, and the unsend follows it.
- Read positions only move up. "Not in the unread summary" never means "read".
- A muted chat raises no badge, except for a mention of the person or a reply to them.
- Group notices come from the verified membership changes. They are never unread and never the list's preview.
- A reply from a notification sends under a background task, because the send loop starts only while Plain is active.
- After Plain is left, its send loop goes on for the short time iOS gives, held while anything the person sent is due or on its way (`sendsEnd`). A message held for an accept, or whose next try is far off, gives that time back at once.

### Messages: nothing lost without notice

- A message that lands in the chat on screen is read in the same transaction that sends its receipt, and only while Plain is active.
- A notification that could not be opened carries only the chat's push reference. The engine finds the chat for it, also at a cold launch.
- A reply from a notification that cannot be stored becomes the chat's draft, and one notification says so.

### Messages trust: the stored pin

A contact's pin is stored whole (`trust_record`) and read back as it was. Rebuilding it by replaying the device lists turned an accepted key change into a new question at each launch. Reading it checks the signatures and the chain's links.

### Messages trust and delivery: what a key change leaves behind

- Accept checks what waited, each message at its own place in the queue and in the group's membership.
- A group commit counts only if its signer was a valid device at that place in the queue. One that cannot be checked yet waits in `held_commit`, with everything of that chat after it, and the rest of the queue goes on. The waiting is bounded in number and age.
- A send says whom it did not reach, under the bubble. The copy for that person goes by itself after an Accept.
- The first row of a new chat needs every member's keys. A network failure there makes the row wait; it never drops it.
- The server's unsigned state never erases an accepted chat. Deleting travels signed.

### Messages: a pin that lands during a scan

A message can pin a person between a scan and Add. Add then goes on only if that pin holds the very key that was scanned.

### Messages: push environments

A device token belongs to the APNs host that matches how the build was **signed**, not its configuration. The app reads it from its provisioning profile (`PushEnvironment`) and sends it with the token; no profile means Apple signed the build, so production.

| Build | Server | Token |
|---|---|---|
| Simulator | dev | sandbox |
| Plain Dev, signed for development | dev | sandbox |
| Plain Dev, ad hoc | dev | production |
| TestFlight and the App Store | production | production |

The entitlement files keep `aps-environment` at `development`, and Xcode's export rewrites it. With `production` in the file, a Release build for a phone does not sign. `#if DEBUG` would be wrong: a Release build signed for development would register its token at the wrong host.

### Messages: extensions

`PlainNotifications` and `PlainShare` are thin wrappers over `Messages/Notifications/`.

- They share an App Group (the trust snapshot, avatars, the session file, handoff records) and one Keychain group with the app. The account key is never in that group.
- The notification extension may make a push quieter and never louder. What it cannot verify is shown as "New message", passive and silent.
- Once the notification is handed to iOS, the extension tells the sender that the message arrived (owner). It is the app's sealed `delivered` receipt, so the server cannot read it and every released app understands it. It goes after the notification, never beside it: on a slow link a notification must not wait for a check on someone else's phone. Read Receipts does not turn it off; they are about reading.
- Mute is enforced at the server and again in the extension, for a push already on its way.
- Each pick in the Share sheet carries the session it was listed under, and Send refuses it after a sign-out.

### Unsend and a delivered notification

Plain has no notification filtering entitlement (`com.apple.developer.usernotifications.filtering`): Apple refused it, and Plain does not ask again. The extension must therefore always show something. Devices register with `filtering: false`, so the server sends no pushes that only clear a row; the app removes those rows itself.

### Messages: test races worth knowing

The engine's tests meet the same races as phones do. Wait for the end state, not for the first moment two phones agree. Hold back a message in the fake server to fix an order. Two messages in flight at once take the server's order, which may be either one.

### Held sends ask again at each connect

A request takes one message until the other side accepts. Later sends wait in order. The server decides again at each connect (`requeueUnanswered`), because the row that says "accepted" can cross a send on its way, or be missed, and the chat then stood still for good.

### What waits for an accept says so, and goes by itself

A held message shows a clock and, on the last one, "Sends when … accepts". It is never "Not sent" and offers no Retry, since nothing failed. Photos and files wait whole, and nothing uploads before the accept. At the accept everything goes in order without a tap.

### Every reply accepts a DM request, whatever it carries

Text, a card, a photo or a file: `replyAccepts` makes the chat accepted in the transaction that stores the reply. A profile photo is not a reply. A group request is accepted only with Accept.

### An accept is proved by the friend's phone

That someone accepted is shown by their own signature and not only by the server's word: the statement their device signs at Accept, or a message they wrote in the chat. Bytes and rules: `docs/messages-protocol.md` §10A.

- A device signs only where the person acted on it.
- Whether a chat still waits is worked out when it is read, from `accept_proven`. A stored "waiting" flag needed a sweep, and the sweep raced every send.
- One gate, just before any outbox item is posted, keeps the profile back from a chat that waits.
- From `FixedChoices.messagesAcceptProofRequiredFrom` on, only a proof counts. Before it, older builds that sign nothing are accepted too.

### Friends get each other's name when a request is accepted

Both sides send their profile at the accept. Before the answer a stranger learns only the username, unless the request carried a message.

### A reinstalled phone keeps the old phone's lists

A chat made by an old install can be checked only with the account's earlier device lists. They are saved with the pin and fetched again when a signer is unknown; kept in memory only, every send failed after the next launch.

### Attachment bytes never hold the queue acknowledgement

A message is acknowledged without waiting for its pictures. The reference to each attachment is written with the message as `remote`, and each run fetches what is still waiting. The server keeps the object whatever is acknowledged.

### Delete for me follows the account

A deletion is a record in the history log and a list on the phone (`message_deleted`) that every insert checks. The settings record was the wrong place: it is one small blob, so the list would have needed a limit. Older builds skip a record kind they do not know.

### Messages: photos, videos and files; Undo Send for 2 minutes

- Undo Send works for 2 minutes and Edit for 15, as in iMessage (`FixedChoices.messagesUnsendWindow`, `messagesEditWindow`). A receiver still applies a later unsend, because older builds send them.
- A file is its own message kind. An older build then says "needs a newer version" and not "couldn't be verified".
- The server learns no types, only a size class.
- Photos are drawn again as JPEG, and videos are encoded again, so location and other tags stay on the phone.
- A received file is stored under an extension that follows from its type, never from its name, and types that could run as a page are stored as text.
- Picking needs no photo permission. `NSPhotoLibraryUsageDescription` stays out for good, because WebKit then switches off page scripts; saving uses the add-only string.
- Files whose rows go are queued by a trigger (`file_removal`) and removed after the commit, also after a crash.

### Messages media: the notification's picture

The notification extension fetches the first photo of a message only when it is small, within a few seconds, and not under Low Data Mode or Show Previews: Never. Otherwise the notification is text (`NotificationChoices`). `LiveMediaTests` checks the real upload path and needs a server with a real bucket.

### Messages: typing indicators

- They use the protocol's `ephemeral` class: encrypted, relayed only to open connections, and never queued, pushed or stored. A receipt-like message would arrive hours later.
- Refreshes are at most one in 5 s, and a bubble goes 10 s after its last sign (`TypingRules`).
- They follow Read Receipts, in both directions, and have no switch of their own.
- Nothing is sent to or shown from a request, a blocked person or a changed key.
- The bubble is room under the rows and not a row, so a signal never measures a message again.

### Messages: group photos

- Any member may change a group's name and photo. The change travels in `group_meta`, an existing kind, because older builds show an unknown kind as a message.
- One order for every phone: a change stands at its `seq`, and a repeat names the change it repeats. Special cases for repeats split the phones each time.
- Members keep the photo they fetched. Before the server's copy ends, one member's phone uploads a fresh one, each phone having a day of its own.
- No phone asks for a missing photo. Every form of asking could be turned into traffic.
- A request shows no group photo and fetches none.
- What a group leaves behind is removed in one place (`forgetGroupWords`).
- `publishAll` runs one round at a time, or an older read could be published last.

### Messages: who has read a group message

Each member's small face stands under the last message they read, as in Instagram. What is stored is one position per member, not a row per message. The position rides in `seq` on the existing receipt, so older builds go on. With Read Receipts off, a person neither sends nor sees faces.

### Messages: group mentions

- `@` opens the suggestions; a bare name never does. A pick is one unit in the field.
- The body carries ranges in UTF-16 units, inside the encryption, and the text always holds the words, so older builds read the same sentence.
- One function decides the ping, the notification and the bubble. A mention alerts only when its words are the reader's own name, so what alerts also shows.
- A tap on a name asks the server nothing.
- There is no `@everyone`: it would break everybody's mute with one tap.

### Friend-request notifications

A request gives one alert, like a message, once per pair of people and at most ten a day. It never shows the request's text. Apple sees only "New friend request"; who asks is sealed to the device. It never comes from someone blocked or reported.

### Reaction notifications

A reaction's notification says "your message" and never quotes it, because the extension has no message store and a quote could show words that were unsent. "Your" is used only when the signed author is the reader. Removing a reaction pushes nothing.

### Share sheet: Send sends

The Share extension seals and posts the message itself (`ShareSender`). An extension cannot open or wake its app, so anything else would mean "open Plain to send".

- **Never two sends.** The message's id is made once, in a record on disk, and the sealed bytes are saved in it before the first post. Whoever posts next posts the same bytes.
- **One sender at a time.** The record is held with a file lock, which the kernel frees if the extension dies. The app then takes over.
- **The extension never opens the database and never writes trust.** Anything that needs the person's decision, such as a new key, goes to the app.
- When it cannot send, the sheet says why and offers Try Again or Send Later from Plain. Cancel never sends later.

### A shared post is one card, whoever sends it

The sheet builds the card before anything is sealed and keeps it in the record. A sealed record is never changed: the app imports exactly what was sent. Only a record that was never sealed gets its card in the app.

### Share sheet: one outcome per pick; Site Comments' wait counts down

Each picked chat is sent or not on its own, and the sheet says which. What failed stays picked; what went is not sent again. In Site Comments a limit's wait counts down in place.

### Share sheet: the extensions' snapshot is always this run's

The extensions list chats from the trust snapshot. It is written again when trust, the chats' order or the blocks change (`SnapshotInputs`), at each return to Plain and in the background refresh. One write runs at a time, so an older one never lands last.

### Share sheet: the session's end and its memory

The session file says when a signed-in phone cannot use Messages, so the sheet stops before it seals. What the extension hears from the server is only a mark; the app asks the server itself before it believes it.

ImageIO decodes a GIF or WebP whole to make a thumbnail. The extension therefore refuses such pictures past 2048 × 2048 (`FixedChoices.shareExtensionWholeDecodePixels`).

## Messages: the interface

### Messages: the interface

- **One seam for data.** Screens read and write through `MessagesUIModel`; `MessagesService+UI.swift` joins it to the engine and `MessagesFixtureModel` is the made-up world for tests. `FeatureUI` importing the engine would put it under every feature screen.
- **Own bubbles are ink, not the accent.** Other people's are a paper card with a hairline. The accent stays for what can be tapped.
- **Rows are measured off the main thread** (`ChatMeasurer`) and laid out by a plain column (`ChatCollectionLayout`). Self-sizing cells would measure text while scrolling.
- **On a phone Messages is a child of the browser,** not a modal sheet, so a page can grow out of a card inside one view. On a wide screen it is a section of the side pane.
- **A message's menu is one list,** and VoiceOver's actions are built from it, only when VoiceOver asks.
- A message on its way says nothing. "Sent" and "Read" stand under the last own message, and a failure under every message it concerns. That it reached the other phone is a check beside "Sent", not a third word (owner): Sent says only that it left.

### Messages design pass: one look across every surface

`MessagesDesign` holds the title type, the avatar and the bubble's shape for the list, the chat, the Passport, the intro's sample and notifications. Destructive rows are red on paper. Send has a target of 44 pt around its smaller circle.

A person's shown name comes from one rule (`ShownName`): the profile's name, else the username without Plain's own `plain.` prefix.

### Messages, easy to find

Messages is a button in every bar Plain draws, on pages, the start screen and in private tabs (`ControlRules.messagesButton`). It carries the red dot while something is unread, and it is selected while Messages is on screen, where a tap goes back to the page. The pill, More and the start screen carry no second way in: a glyph that came and went with unread messages read as something about the page. One count feeds every window (`MessagesUnreadWatch`).

Site Comments keeps its glyph in the pill, because it does belong to the page (`ControlRules.pillComments`).

### Messages: the Accept row

A friend's key change shows as one row where it happened, in each chat with them, and folds into one line once it is accepted. It is calm on purpose: the usual cause is a new phone. The row is this device's own line: never sent, never unread, never the list's preview.

- Accept carries what the row said. If the change became another kind meanwhile, the row is reworded and asks again.
- Check Code opens the scanner. A code that matches makes the friend verified.
- "Not delivered to …" under a bubble carries Review, which goes to the row.

### Messages: key changes, hold only verified friends

A verified friend's new key waits for the person's Accept. For everyone else the chat goes on, with a quiet notice in it. The choice is part of the account's settings record, so every phone of the account shows the same. The rule is in `docs/messages-protocol.md` §6.

### Forms with the keyboard up, and the Return key

One rule for every Messages and sign-in form: the open field and its line stay above the keyboard, and decoration gives way first, then the heading. The rule and Return's behavior: `docs/ui-reference.md`.

- The room comes from the scroll view itself. A `GeometryReader` around it kept its full height with the keyboard up.
- A sheet ends at the keyboard through `KeyboardFittingSheet`. A plain hosting controller's list keeps no room for the keyboard, and SwiftUI can count the keyboard twice.
- A half sheet grows to the large one when its own field takes the keyboard (`KeyboardExpandingSheet`).
- A button is whole or out of view, never half under a header or the keys.
- Glyphs hidden behind Messages change without animation. UIKit never closes an animation out of sight, and UI tests then wait for it.

### The keyboard steps aside for a message's menu

The keyboard goes down for the menu and comes back when it closes, but only when it was up at the press and the action does not take the field or leave the chat.

### Swipes in the side pane belong to the row

A sideways swipe on a chat's row is the row's own (Pin, Read), as in Mail. The pane closes from its divider, its close button or More.

### Phase 0 proofs

`-PlainProofs` in an isolated Debug run opens the harness for platform embeds, and `scripts/proofs-duo.sh run-all` walks it without a person. TikTok's player starts its sound after the tap has ended, so its embed is not held for a touch by WebKit (`EmbedHostPage.holdsMediaForTap`); nothing plays before the tap all the same.

### The post frame

The embed of a post is state on the tab (`Tab.postFrame`), not a page. The tab's own web view stays empty under it, so none of the person's cookies, rules or page scripts meet the embed.

- The embed loads when the tab is on screen and is released when it is not, and at most two exist.
- X's embed is loaded directly, so no script of X's runs in Plain's host page.
- A post that does not show itself in time falls back to the site.
- Page tools (Reader, Find, Translate and the like) are absent there, since they would act on the empty page.

### Send in Plain: a grid of people

Send in Plain and the Share extension show people as one grid, the most recently active first (`ShareGrid`). The extension does not link `FeatureUI`, for its memory's sake, and draws the same face from the snapshot. The note and Send appear once someone is picked. Search finds names, never message text.

### Retry answers at once

A tap on Retry shows "Sending…" in the chat before the engine answers, for at least `FixedChoices.messagesRetrySettle`. A send that is refused at once looked like a dead button.

### Messages: pasting photos into the composer

Paste takes photos and videos and goes the picker's own way. Whether Paste shows is judged by the pasteboard's kinds, which raises no paste alert; the content is read only at the paste. Files are left out, because a copied page comes in several forms at once and a guess would attach the wrong one.

### A page that takes the screen closes Messages over it

Every way a page can be asked for goes through `givePageItsRoom(for:)`, which decides from the state. Messages over the page closes; beside the page it stays; Full Width ends. Rules per entry point left one more case open each time. Only a page someone asked to see does this, never a tab that changes by itself. Opening Messages again shows the same chat where it was.

### A link's page beside the chat

A post opened from a chat in a wide side pane steps the pane down to Narrow, so the page is seen to arrive. A plain link closes Messages: see "A chat's link opens one new tab".

### Messages: the list's order and time

A chat's time is the server's time of its latest message, sent or received. The phone's own clock and the time a row was written are never used: after a restore they put every chat at the same time. Reactions, edits, receipts and drafts move nothing. An empty chat takes the time it was made. The value is stored and indexed (`last_activity_at`), so nothing is computed while scrolling, and rows never move under a finger.

### Messages: pinned chats in the person's order

A hold opens the tile's menu, and moving the finger turns it into a drag. The tile itself moves and the system's drag picture is clear, since that picture blinked at every drop. The order is stored as a whole (`pinOrder`), because a list of moves does not survive being applied twice. The record never cuts a pin; two phones may pass nine (`FixedChoices.messagesMaxPinned`), and the rest lead the rows.

### Messages: a chat's gallery in Info

Info is one UIKit list, because a SwiftUI `List` cannot hold a reused grid of thousands of tiles. Photos, links and files are read in pages from partial indexes, and the links from a table that triggers fill (`gallery_link`). Pins are in the account's sealed settings. The gallery follows the chat's hidden messages: what is covered there is not decoded or named here.

### Hidden messages

Hide covers one message, and Hide Media covers a chat's photos, videos and cards. A cover has one fixed look and no blur of the content, so nothing can be read through it, and a covered row holds no content at all. The marks are part of the account's sealed settings (at most `FixedChoices.messagesHiddenSyncedMarks`). Anything that cannot be judged stays covered.

### Hidden messages: delivered notifications

The notification extension judges a row from its own snapshot (`NotificationRows`), so a hidden message or a chat with Hide Media shows neither words nor picture in a notification.

### Hidden messages, reworked: one rule, a reveal that opens in place

A tap shows that one message, Show All shows all, and everything is covered again when the person leaves the chat. The first show of a visit asks for the device's owner. Hide Again ends the visit's unlock, so a cover put back by hand stays shut. The message acted on keeps its place on screen, and what is below makes room.

### A held message lifts by itself

The menu's preview is `ChatMessageCell.liftView`, which holds the message's own parts and nothing of the row around it. The name, the face and the footer stay in the row. New rows wait while a menu is up, because the system keeps the lifted view until well after the menu looks closed, and a reload would give its cell to another message.

### A held countdown lifts whole

The ring and the time are part of the message, so they sit in `liftView` and go on counting under the menu. The answers under the bubble stay in the row.

### Delete for Me in the menus

It is the last item and red, on every message that left and every gallery item. It stands beside Undo Send, and the names say the difference. There is no confirmation, since it acts on one message. It acts only for the account that was signed in at the tap.

### Composer: Send concentric with the field

The field's radius is Send's radius plus the inset, with circular corners. A `.continuous` corner is never concentric with a circle.

### Messages: one owner of the history's scroll position; a change costs what it changed

- **The position is state, not geometry.** The screen keeps whether it follows the newest message, and every change asks that. Working it out again from where the view stood left sends under the composer.
- **A finger on the history owns it.** While it is held or gliding (`mayMove` is false) nothing moves it. Moves asked for meanwhile wait in one queue (`runWaiting`).
- **An arrival costs the main thread the same in a chat of 60 or 3,000 messages.** Measuring, comparing and freeing a long history happen off the main thread (`ChatRowsPlan`, `ChatMeasureCache`), and `ConversationStateCostTests` checks it. The first rows of a chat are measured at once, so it never opens blank.
- **What may show has one version.** A change to what is hidden voids every measure under way, so a measure begun earlier can never show a covered message.
- **Pages are leased.** Each screen on a chat names the oldest message it needs, and earlier pages go only when no screen needs them, up to `FixedChoices.messagesThreadCap`.
- `messages.followBroken` is a signpost that should never appear.

### A chat on screen is read every time it opens

What counts as on screen is worked out from the window, not from UIKit's callbacks: a screen that was never told it left kept every later opening unread. Whether a message is read is decided once it is stored, by what shows then. A chat covered by a post reads nothing, but its visit goes on. A reply from a notification reads up to the message it answers, found in the phone's own store.

### Messages: refused for good means gone; the share sheet only promises what it holds

A reaction or an edit the server refuses for good is taken back on the phone, and the earlier state returns. A retry's day counts from the tap. The share sheet offers Send Later only for records it holds, and a cancelled record that cannot be removed is marked, so the app never sends it. Delete or Undo that arrives before its own send leaves an early cancel (`PendingAdmissions`).

### Friends from the server; delete ids per chat; a block withdraws Plain Team's queued bodies

The friends list is the server's friendships (`GET /v1/friends`), joined with the phone's chats. Built from chats alone, a friend whose chat was deleted became a stranger. Each delete of a chat has its own id, so a second delete at the same place is not taken for the first.

### Messages: one path for a friend's key

Only `settleTrust` changes a pin. It takes events and never whole pins, one at a time, and one transaction reads, asks `TrustRule` and writes. About twenty places that read a pin, waited and wrote it back had each lost what changed meanwhile. An Accept the disk refuses says so and is not kept for later. Accept takes only the change its card showed.

### Messages: react with any emoji; the quick row learns

The quick row starts with six defaults, and what the person uses takes their places one at a time, from the right (`FixedChoices.messagesReactionHalfLife`). The last button opens the system's emoji keyboard, which already has search and skin tones. Uses follow the account in its settings record. One emoji is a reaction, checked by its sequence (`ReactionEmoji`). `activeInputModes` needs its reason in the privacy manifest.

### Messages: the reactions' card filters by emoji; a tap shows, never votes

A tap on a message's reactions always shows who reacted, on a countdown too. With two kinds or more, a strip filters by emoji.

### Report and Block wherever someone else's content shows

Every place that shows another person's words, name, picture or reaction offers Report and Block there, or it does not ship.

- A report sends what that place showed, as signed envelopes the server can check. Reactions and changes of a group's name or photo keep theirs for 30 days.
- People Nearby reports the profile as it was shown. That is only the reporter's word, so it supports no ban by itself.
- Launch arguments that make up data or trust a page's presses exist in Debug builds only.

### Touches whose end never comes

A gesture that never hears its finger lift blocks every scroll and tap of the page, also after a return to Plain. `StaleTouches` turns such recognizers off and on when the window leaves the screen and when it returns. While Plain is on screen it does so only when every finger iOS knows of has just come down, because a resting thumb looks the same. The log (category `gestures`) names a gesture that holds an old touch.

### A video in a chat plays, from the first moment

The viewer asks the chat where a file is at each use, because a picked video's first copy is deleted once the smaller one is made. The viewer plays on a bare layer with Plain's own controls: the system's player brings a second close button and cannot grow out of the bubble.

### What is picked opens before it is sent

A photo or video in the tray opens in the same viewer. A video plays from the picked file. Its × keeps a 44 pt target while the tile gets smaller for want of room. Opening a pick ends a Send that was waiting for it.

### Picking a photo or a video, and long videos

Each item has its place in the tray at the pick and is read on its own. Send tapped meanwhile counts, and any change ends that wait. A long video's size and bitrate follow from its length (`VideoFit`), because the system's exporter does not keep to a size limit; one that cannot fit is refused at the pick.

### Sending a photo or a video, smooth from Send to Delivered

Making a video smaller, sealing and uploading are shares of one progress that never goes back (`UploadProgress`). The bar stands in the row that "Sent" takes over, so nothing moves at the end. Pictures are kept by item and not by file name, or the smaller copy fades in over the same picture.

### Receiving photos and videos, and leaving Plain while one goes

The loading bar is the sending bar. Large videos load by themselves only in the open chat and on a free network. After Plain is left, iOS gives it about 30 seconds; a transfer cut short starts again on return and takes no step of the retries. An upload may hear nothing for as long as its size needs on a slow link (`FixedChoices.messagesUploadTimeout`), since the system reports it as sent while it still drains. A bundle, a saved profile and a report sent from its sheet have the same for their own size (`FixedChoices.messagesRequestTimeout(bytes:)`), up to the 60 s the server allows. The accepted cost: on a dead link a bundle over 7,200 bytes holds the later messages of every chat for up to 60 s instead of 20. History, prekeys and all else keep 20 s. Uploads that go on longer would need a background session, long-lived upload addresses and a server change.

### The joins around the viewer and the keyboard

UIKit takes the keyboard away in one frame with a presentation that is not animated, so the viewer is presented by a transition that does nothing but last. On closing, the surface that played flies back, never a copy.

### A card's picture is tried again in the run

A card picture that failed is tried again after a few growing waits (`FixedChoices.messagesCardPictureRetryDelays`) while the chat runs. A final refusal, such as a picture that is gone, is not tried again. The server's `Retry-After` is honoured.

### Messages, Site Comments and Packages screens

- Info renames a group only when its field was changed.
- A swipe holds its message by id, because rows move under the finger.
- An empty list says "No comments yet." only when no page is left.
- A first read that failed says so with Try Again, never a blank sheet.

## Messages: countdowns

### Messages: countdowns

A countdown is something attached to any message: hold Send, or + and Countdown. The design, its state machines and the edge cases: `docs/research/chat-timer-plan.md`.

- **One truth, folded the same everywhere.** The start, +5, Cancel and the answers are encrypted events. Every phone runs `CountdownTimeline` over them in `seq` order against the server's time (`ServerClock`), so a wrong clock moves nothing. Without a server sample no reminder is armed.
- **At zero, only who asked is told:** those who are in or late, and the sender. A mute does not take that away; Can't does.
- **Facts flow one way to a Live Activity.** Only the server writes the time of a card it started, only Plain the time of a local card, and only Plain the words and buttons. Two writers of one card caused most early faults.
- **Every card content has one stamp.** The server allocates a rising stamp per content, and Plain redraws a card at the stamp it shows. ActivityKit applies that, and an update of the server's that Plain has not seen always wins.
- **The server learns** which message is a countdown and when it ends, never words or answers.
- `CountdownModelTests` compares the app with the model. A failed system call is tried again a few times in a pass, never without an end.

### Countdowns: replace your own; no caps

One countdown runs per chat. A sender's new one replaces their own. While someone else's runs, Countdown is dimmed with their name and the time left; hiding it looked like a missing feature. A start that comes in while another person's runs is an ordinary message on every phone and at the server. A limit on the cards started per receiving device replaces any limit on the sender.

### Countdowns: a replace changes the Live Activity in place

A card carries the key of the countdown it shows now, so the sender's next countdown takes over the same card and no second one appears. The server hands a card over only when every phone that holds it can follow; otherwise the old card ends and a new one starts.

### Countdowns: a new countdown after zero takes the old card

A chat shows at most one card per sender. A card past zero is handed on like a running one. The old card goes only when the new one is there, so there is never none. A cancelled or unsent countdown hands nothing on. The chat's own words do not change.

### Answers are reactions

👍 is in, ⏳ is late, 👎 is can't. Answering a running countdown is reacting to its message, one reaction per person, shown as the usual chips. The small faces under a message mean only "seen".

### Countdown answers you can see

The buttons say the whole answer ("👍 I'm in"), with a firm edge, because pale capsules were not seen as buttons. The first countdown an account can answer has one line that explains it, and never again: that is kept in the account's settings record, not on the phone.

### A countdown answer waits visibly

The first thing Plain does with a tap on the card is to redraw it with the answer waiting; the work comes after. The answers are toggles, because iOS draws a toggle's new state at the tap, before Plain hears of it. A bar shows the wait, since a Live Activity runs no other animation between updates. A second tap while one waits does nothing.

### A countdown card shows the answer tapped on it

iOS may not draw an update whose content is the same as before. Each update from Plain therefore carries the revision of the record it draws (`ContentState.d`), so an answer always changes the content.

### Countdown Live Activity: tap, words, look

- A tap opens the chat at the message, under the account the card belongs to.
- A long message is shortened by Apple's model in the app, never in the widget or on a server. Without the model it is cut at a word.
- The time is the system's timer text, which ticks without an update. Any time Plain draws itself would stand still while Plain is suspended.

### Narrow islands

Where the system says the island is limited in width (`isDynamicIslandLimitedInWidth`), the ring stands above minutes and seconds. The layout never asks for the device.

### Countdown card: who sent it

The card shows the sender's picture in the ring, their name and the message. The words follow Show Previews: shown with Always, marked private with When Unlocked, absent with Never. A hidden message has neither words, name nor picture. Lines are counted by characters and not measured, because a measuring layout drew blank cards on a device.

### Countdown card in the icon's colors

The card takes its colors from the chosen app icon (`CountdownCardTheme`). A test holds the values, so a change there is a design change.

### Countdown card while Plain is closed

- The notification extension writes the card's record from the push it opens, under Plain's own rules. It only adds: a record Plain wrote wins.
- What can change meanwhile is checked again with the record's lock held.
- A record is deleted once its countdown is over, the next time Plain or the extension runs. The files are excluded from backups.

### The notification service removes a countdown reminder only for a cancel

It also does so when the sender replaces their own countdown. It acts only when a record that Plain wrote agrees, and leaves a mark so Plain does not add the reminder again. It never adds or moves one.

### Countdown notification buttons need the account's tag

The buttons act without opening Plain, so they exist only when the row carries the tag of the signed-in account. The tag is keyed per install (`CountdownTagKey`), because it travels in plain sight in a push and must not link a person's devices.

## Messages: friends, people nearby and safety

### Add Friends: one screen for every way to add someone

One screen, opened the same way from everywhere: the username field, friend requests, people nearby, in person, and who was asked already.

- Add stays in place and says "Requested". It never jumps into a chat.
- Usernames are matched exactly; there is no directory of people. Lookups while typing are few (`FixedChoices.addFriendsAutoLookups`), and Return always looks up.
- An Add sends one hidden message, because a chat with no message reached no one. It shows nothing, notifies no one and grants no trust.
- The server makes a new chat a request when it is created. A phone that read the chat before its first message took the sender for a friend.

### People Nearby: Wi-Fi with Bonjour, not Bluetooth

- **No Bluetooth, for good.** `NSBluetoothAlwaysUsageDescription` in the Info.plist makes WebKit switch off Plain's page scripts ("used prohibited usage string"), and Reader, Dark Pages, Translate and more stop. Check any new usage string against WebKit's list first.
- **Network.framework, not Multipeer Connectivity,** which Apple has deprecated. Both ends use `includePeerToPeer`, so phones also meet without a shared network.
- **A random token on the air, a sealed card at the server.** The token changes every few minutes. The server gives out a card only to someone who is on the same screen, and never across a block.
- **Heard means answered.** Bonjour keeps a phone that left for minutes, so a phone counts only while it answers a handshake.
- It runs only while its section is on screen and Plain is in front. It never marks a friend verified, because a radio can be relayed.
- The browser's list is read at a bounded rate, so a flood of names costs little (`FixedChoices+Nearby.swift`).

### People Nearby without Local Network

iOS may refuse Bonjour while its first question is still up. Plain advertises only once its browser is ready and makes a refused browser or listener again. The server also matches phones that ask from the same network. It keeps a keyed hash of the network, never the address. Matching by location was not built: it needs another permission and would tell the server where people are.

`scripts/nearby-pair.sh` checks the whole path with two simulators.

### Messages: profile photos

A photo is a sealed attachment in each chat, like a card's picture. Friends keep it, so it outlives the server's 30 days. A sender uploads it again when the server's copy nears its end (`FixedChoices.messagesProfilePhotoMargin`).

- The picker is the system's own and needs no permission. The square is drawn anew, so no location or camera data leaves the phone.
- A request carries the name alone. A stranger never sends an unasked picture.
- Every screen finds a photo by account in one place (`ProfilePhotos`).

### Messages: safety in the app

- There is no "who can add me" setting (`FixedChoices.messagesRequestsFromAnyone`). Anyone with the username can send one request, and Block is final.
- The report sheet shows exactly what goes before it asks why. Only received messages can be reported, with a few around them for context.
- The block runs after the report is stored, so the evidence is not lost to it.
- A ban names the rule in words, never by number, and leaves Sign Out, Delete Account and asking for a review.

### Messages safety and the App Store gates

Report and Block are on a request too, without accepting it. Rows open what they name. Notifications read "Not set up" until iOS has asked. The support link follows the build's own server.

### A request's link card shows its picture

A request may carry one card picture, beside its one message. The server counts it per request; it cannot see what the picture shows, since that is sealed. Every other attachment waits for the accept. A group invite stays text.

### People Nearby lives in Add Friends only; the Passport's drop-down code is gone

One screen says when the radio runs (`setShown`), and it is Add Friends. A second place would ask for Local Network twice.

### The Nearby mark in chats is dropped

People Nearby runs only while Add Friends is on screen, so a mark in chats could almost never show. Do not add it again without a reason to run the radio during a chat.

### Delete Account: the code step could not be answered

An alert takes the enabled state of the view it hangs on. The code alert hung on a row inside a `.disabled` section, so its field and buttons were dead. It belongs on the screen, outside anything disabled. Every step of Delete Account can be cancelled until the server has been asked to delete.

### Delete Account as quiet red words

Delete Account is red text under Sign Out's card, centered and well apart from it. A list row takes taps across its whole width, so it is not a row. App Review asks that it stays easy to find: never in a menu. See `docs/ui-reference.md`, "Quiet destructive actions".

## Plain's server

### Messages: production server

- Production refuses to start half configured, and the error names what is missing, never a value. Keys are parsed before the database is opened, so a bad variable leaves the running build and the schema as they were. `plain-server check-config` runs that check alone.
- `/startz` is the deploy check: 200 once the API has opened. It reads nothing else, so an outage at Apple or the bucket never fails a deploy. `/healthz` is for the monitor and `/readyz` for alerts.
- The client's address is read from Cloudflare's header only when the connection comes from Cloudflare.
- Storage, mail and history each have a budget with an alert below it. How to run it: `docs/messages-operations.md`.

### Messages: promoting the server to production

The server goes first, then the app. `server-prod` moves only by fast-forward (`docs/messages-prod-deploy.md`). Fix forward: a build older than the schema cannot start.

- During a deploy the old and the new build run together. A migration therefore only adds; a build first stops using a table and a later migration drops it.
- A migration that was applied is never edited, because its checksum is enforced.
- A migration that locks a busy table sets a `lock_timeout`, and `db.Migrate` tries it again.
- `TestUpgradeFromProduction` runs the new migrations over production's state.

### Messages: abuse limits and privacy text

Limits are reserved in one conditional statement (`ratelimit.Reserve`), not read first and counted later. What the server keeps about a deleted account is a keyed hash, never a username. What is kept and for how long is in `docs/privacy.md`, and has to stay true.

### App Store readiness: privacy manifests, the policy and terms pages, terms at sign-in

- The app and each extension have their own privacy manifest. `PrivacyManifestTests` reads the sources and fails when a call has no declared reason.
- The server serves `docs/privacy.md` and `docs/terms.md` from copies beside its code, and `TestLegalCopies` fails when one drifts.
- One line under the sign-in buttons says that going on agrees to the terms. It needs no checkbox.
- `ITSAppUsesNonExemptEncryption` is `NO`, because Plain encrypts only with Apple's system libraries. A crypto library of our own would change that.

### Server dependencies

- `github.com/jackc/pgx/v5` (MIT): the PostgreSQL driver.
- `golang.org/x/text` (BSD-3-Clause): Unicode normalization.
- `golang.org/x/net` (BSD-3-Clause), for `idna` only: mapping an international host needs the Unicode table, and a mapping written by hand had drifted from the browsers'. It is pinned to a release that fits the server's `golang.org/x/text`.

### The word list is private configuration; refusals are limited

`PLAIN_BLOCKED_WORDS` replaces the built-in word list, so the code can be public while the tuning is not. Production does not start without it, and a malformed value never falls back to the built-in list. Logs show only the list's count and a hash. The limit on refused posts is part of the same decision. The built-in list's source and licence are in `server/internal/wordlist`.

### Sign-up caps for the App Store launch: 500 a day, 5,000 in total

The daily number is in `server/internal/auth/limits.go`. The total is a database setting, changed with `plain-server accounts cap`. Alerts follow both at 80 % and 90 %. Before raising them, look at the storage and mail budgets, which were sized for fewer people.

### Server push and alert fixes

- A push job that has already failed a send is never folded into: a later message gets its own job.
- When the newest message of a folded job is unsent, the job is made again for the newest one left.
- Only the first attempt of a push makes a sound, since a retry may follow one that arrived.
- A mail that cannot be sent does not stop the health check.

### plain-dev: agents write to the owner

`plain-dev` (`tools/plain-friends`, built with `-tags plaindev`) lets agents on the owner's Mac text the owner through Messages, from their own account and to that one recipient only.

- It is not the app's sign-in: agents never sign in to the app.
- It sends text only, refuses anything that looks like a credential, and has limits per sender name and in all.
- A sender's name is `<project>/<task>`. The project is read from the git repository and never typed, so one session cannot speak for another project.
- How to run it: `docs/messages-operations.md`.

## Site Comments and moderation

### Site Comments: the shipping feature

- **Reading is a session of its own.** `CommentsClient` reads without an account, cookies or cache, so no signed-in request ever says which site someone reads. Only writing uses the account. A test holds both.
- **Nothing before the tap.** The pill works out a page's thread key (`CommentHost`) from the address alone.
- **The list of top-level domains is a Swift literal** made from the server's copy, because `BrowserCore` has no resource bundle. A test compares the two.
- `FeatureUI` does not depend on `Messages`: an adapter in `ShellUI/SiteComments` joins them, and tests use a scripted client.
- A post still on its way when the sheet closes stays as that site's draft.
- One like request runs per comment at a time, and the last state is the one sent.
- The thread is flat text on paper, with one quiet line of actions per comment, because a thread is for reading.

The wire: `docs/messages-api.md` §16a.

### The app maps Unicode hosts as the server does

A Unicode host becomes ASCII as browsers do it, through Foundation's `URL`, and each `xn--` label is checked. The server uses the same rules, and `docs/messages-fixtures/comment-host-idna.json` holds shared examples both sides test. Old-style labels the server once accepted still open their thread.

### Site Comment hearts follow the account

The server's list of liked comments is the truth and `CommentLikes` is a cache of it. It is refreshed after launch, at sign-in and now and then, never when a sheet opens, so its timing says nothing about which site is read. A tap made during a refresh wins.

### Site Comments: a tap on a person

The username opens the same person card a scan or a link opens. The card is built from the phone's own lists, so the tap tells the server nothing; only the card's button does. The lookup before an Add must find the commenter's own account, or nothing is added. Report on that card reports the comment.

### Site Comments: mentions of friends

- Only friends can be mentioned, and the server checks it. The body keeps `@username` as plain words, and the server stores who is meant and the name shown.
- Anyone mentioned can remove their name from a comment for good, and a list in the Passport shows every comment that carries it. A block or Delete Account removes the mentions too.
- The friend is told by an encrypted card in the chat, never by the server.

### Site claims: a site's owner manages its comments, by a DNS record

- A site is proved with a DNS record only. A file on the site could be served by whoever took over a subdomain, and with DNS the server never connects to an address a stranger picks.
- The owner may hide, pin, slow or turn off a thread. Only Plain removes a comment, and a hidden one stays readable, so a wrong claim does little harm.
- The powers are a lease that each check renews. They stop when the record is gone, and the settings wait a while for it to return.
- **Nobody ever learns which account manages a site:** no mark, no name in any answer, record or push.

### Site claims in the app

- The first look at the DNS waits two minutes, because resolvers remember "no such record" for a long time.
- The phone keeps the account's own claims in a small file and asks only on those sites. Asking on every claimed thread would tell the server what people read.
- The owner's acts go one after another, and no read is shown while one is on its way.
- A link to a hidden comment opens the hidden list.

### Site Comments: the word filter seeded, and matched by whole words

Posts and usernames pass a word list, matched as whole words after folding, so ordinary words that contain one pass. The filter is a floor; reports and people do the rest.

**Licence:** the list is adapted from "List of Dirty, Naughty, Obscene, and Otherwise Bad Words" (LDNOOBW), files `en` and `es`, © 2012-2020 Shutterstock, Inc., CC-BY-4.0, which is compatible with AGPL-3.0-only. The attribution is in `server/internal/wordlist/NOTICE.txt`.

### Reports: email alerts, a daily digest, an automatic hold, rule 11

- Reports are read in the moderation terminal app; email is a second way. A mail holds ids, kinds and public comment text, never a message or a reporter.
- Enough reporters hold a comment until a person decides. A hold can be undone, so it is the only automatic action. Nothing is removed and nobody is banned by a machine.

How it works: `docs/messages-moderation.md` and `docs/moderation-cli.md`.

### Moderation notices and appeals: the server

- Every hold, removal, ban and its reversal is recorded in the same transaction that does it.
- **Only a person bans**, and `ops/invariant_test.go` fails on any other path to a ban.
- A command acts only on what its operator just read: it carries a token that changes with every change of its target. The tokens come from one database sequence, which never gives a value twice, so no single path needs its own argument.
- Reporters learn that a report was reviewed, never what was done.

### Moderation notices in the app

- Notices are a row in the Passport, only while there is one.
- An entry is drawn only after the server has agreed it was shown, because the time to appeal starts there.
- One toast shows per open, the gravest. A toast that is owed is kept across a quit until it shows, its row is drawn or its entry is gone.
- `NoticeLedger` keeps the newest fact per entry, and the list is derived from it. Guards spread over the screen each missed one more order of answers.
- An appeal's text lives in memory only.

### Constraints to the keyboard guide exist only while they are needed

A toast or bar that rides the keyboard is tied to `keyboardLayoutGuide` only while it shows. A tie that was always active moved the address field's text on the Duo's inner screen.

### App Review: the review accounts

A reviewer reads none of our mail, so two accounts made and marked by `plain-server review setup` sign in with a fixed code set in production's configuration. The code works on no other account and never creates one, nothing is mailed to those addresses, and removing the setting turns it off. The addresses and codes are never committed. Plain Team is the reviewer's friend, and it is a real client, because messages are encrypted to devices and the server could not answer. Guide: `docs/app-review-guide.md`.

### App Review server fixes: handles, the request gate, team_dms, one provider

- A username passes the comment word list too, because it is public.
- A request's sender may send only a few control messages before the accept, as with the one message. The count is per request and has no day window.
- Delete Account also removes the record of Plain Team's chat.
- The bot and the server must name the same AI provider. The bot checks that with the server.

### The App Store listing

The name is "Plain: Web Browser", since "Plain" was taken; on the Home Screen it is "Plain". Releases are manual. China mainland is left out, because it needs a filing number. Screenshots are real captures of sites we made ourselves (`scripts/store-site`), never of other people's, through a proxy that only isolated Debug runs know (`-PlainDemoProxy`).

### App Store header and search results assets

Two pictures and not one for all: the header carries the brand and the search picture shows the app. `scripts/store-creative.swift` draws both, so a new capture or headline makes them again. The search picture leaves out the address row, which could read as an advertised website.

## Plain Team

Plain Team is the help chat inside Messages. Its bot is a real Messages client (`tools/plain-friends`, built as `plain-team`); how to run it: `docs/messages-operations.md` and `docs/messages-prod-deploy.md`.

### Every account has the Plain Team chat

- An account made while Plain Team is active starts as its friend; `team backfill` does it for earlier accounts.
- The greeting is sent once. Any row of it means "never again", so Start Fresh, a new device or an unblock never brings a second.
- A chat that Start Fresh left without its row gets the row again, with no greeting.

### Plain Team asks before its AI reads

App Review 5.1.2(i) asks for clear permission before personal data goes to someone else's AI.

- The first question brings a card: Allow or Not Now, with a link to the Privacy Policy. Nothing goes to the AI before Allow.
- After Not Now the help on the phone answers, so the chat is never a dead end, and a tap on the line under the name opens the card again.
- The choice belongs to the account. The bot keeps it, and every device hears of a change.
- A yes given on a card older than `assist.MinConsentCardV` does not count. The card's version and the bot's minimum are held together by `docs/research/team-consent-card.json`. Raise both when the card changes in a way a yes must have seen.

### Plain's AI can be turned off again

After Allow, the same line under the name opens the card, and Not Now there turns the AI off for the account. The bot decides, and a yes that was made before that no never counts, however late it arrives.

### No AI provider's name in the app; the consent card links the Privacy Policy

The provider may change, and a name in the app would need a release. The served policy fills in the name from the server's configuration, and the server does not start without it. `scripts/provider-name-lint.py` fails on a name in anything the app shows.

### Plain's AI, never "AI provider"

The app says "Plain's AI" and never "AI provider". It must not suggest that a question stays inside Plain, so the card links the policy, which says who processes it.

### Plain Team's voice: casual, short, honest

First person, one or two short sentences, the answer first. No corporate phrases, never a claim to be a person or to have feelings, and honest when it does not know. The fixed lines are in `docs/help/lines.json`, in English and Spanish. The evals fail on a robotic phrase.

### Plain Team's phone answers the question an article names

The answers on the phone come from the help bundled with the build (`BrowserCore/TeamHelp`), so they fit the version the person has. An article ranks higher the closer the question is to one of its titles, keys or asks, or to a sentence of its answer. Words alone could not tell "open a private tab" from "leave private browsing". A bubble never shows two cards that read the same.

What the phone answers stays in a help log on the phone, not among the messages.

### Plain Team's retrieval: embeddings beside BM25, on dev first

`PLAIN_TEAM_RETRIEVAL` chooses how the bot finds articles: `bm25` (keywords, and the fallback for any unknown value), `embed`, or `hybrid`, which joins both rankings. Embeddings find questions that share no word with their article. They run only for someone who allowed the AI, after the question's moderation, and a timeout or an error goes on with keywords. More search keys were tried instead and fitted only the questions they were written from.

### Plain Team troubleshooting flows and known problems

- A flow is a help article of `kind: fix`: a few numbered steps, each one check. `scripts/help-lint.py` checks the shape.
- The best flow rides beside the three best articles, and flows stay out of the keyword statistics, where they pushed how-to articles down.
- The server counts a flow's questions, not the model's label, and ends it with an offer to send the matter to the team.
- Titles of confirmed problems reach the model without reporter or words.

### Plain Team answers a build newer than its help

The help of the closest earlier build stands in, never a newer one's, so nobody hears of a feature their build lacks. Release notes are placed by the person's own build.

### The production AI gate splits the help: the answer hash, and a record per release note

Production's AI answers only while the recorded evals match what is built: the prompt, the help's answer hash, the model, the retrieval mode and the code that decides an answer (`assist.BotHash()`).

- The answer hash covers the help without its release notes, or each note would ask for every eval again. Each note has its own record in `last-notes.json`, and each known problem's title in `last-known.json`; one without a record is left out.
- Every file of the package is listed as answer code or as harmless, and a test fails on one in neither list.
- A changed article shuts the gate until the evals are recorded again.

### Moderation flags: the line for the danger they show

Someone in trouble is never told "I only know Plain". A flag for self-harm, threats, violence or a child at risk gets the safety line. Plain harassment gets the line on Report and Block. Only what puts nobody in danger gets the off-topic line.

"Pestañas" means tabs and eyelashes, so "perdí mis pestañas" is flagged as violence. The safety line still goes first, and a sentence on Reopen Closed Tab may follow.

### Off topic needs an impersonal message

The off-topic line needs evidence that the message is not about the person: every clause must be a listed request, with nothing else in it. Anything unknown gets the "not sure" line with an offer to send it to the team, because being wrong toward someone in distress is the worse mistake.

- The bot alone has this rule. The phone never says the off-topic line.
- `scripts/help-eval.py` builds a large set of distress messages. A phrasing that gets through is added to its templates, never patched alone.

### The question is always moderated, however short its deadline

The model is called only when enough time is left for its answer and for the moderation of that answer. Otherwise nothing is sent and the app shows its own line. A question expires (`FixedChoices.teamQuestionLifetime`) shortly before the app stops waiting (`teamCloudAnswerWait`), and the bot takes its deadline from the question.

### Personal data is masked before a provider call

Email addresses, phone numbers and long numbers are replaced before the moderation, the search, the model and the stored thread (`assist/mask.go`). Versions, builds and dates stay, because they help answer.

### Hidden characters never reach a provider

The text is normalized first and masked after: an invisible character inside an address would hide it from the mask. Tag letters and variation selectors go too, since they can spell an instruction nobody sees.

### The flag log

The bot flags AI answers that went wrong, for the owner to read and turn into eval cases. The flag sits on the reading log's row and goes with it, or holds no words at all. A draft eval case never carries a person's words, because the repository is public. Commands: `docs/moderation-cli.md`.

### The reading log keeps the answer shown

The phone sends the answer it showed, and only that is kept. An answer that never showed is never in the log. The log, and the record of who read it, last as long as the privacy policy says.

### Deleting the Plain Team chat deletes Plain Team's copy

- The phone tells the bot with an encrypted `team_forget` body, so the server learns nothing. The notice is recorded in the delete's own transaction and sent until it is taken, also after an unblock.
- The delete moves the chat's generation on. Work under way at the bot checks it before each write and each provider call, so nothing comes back.
- `TeamLogStore` alone owns the help log on a phone. A chat writes through a lease, and a delete ends every lease. Each delete has its own id, so two are never taken for one.
- The AI choice goes with the chat: a chat started again asks again.

### Plain Team's answers can be reported

An AI answer goes as the signed envelope it came in. An answer the app wrote itself goes as what the app showed, signed by the reporter's own device and marked as not proven. The person's own question is never sent with it.

### The device card is part of Plain Team's chat; Share sends the card's rows alone

The bot may ask for the versions, the model and the language. Share sends exactly the rows the card shows.

### Plain Team's places: the routes and the arrival mark

An answer can carry a card that opens a place in the app (`HelpPlace`).

- There is one route per id, and whether it applies is checked again at the tap.
- Places about pages close Messages first on a phone; on wide screens Messages stays beside them.
- The target gets one pulse and a tint once the screen is at rest (`PlaceMark`). Under Reduce Motion it is the tint alone.
- UIKit draws menus, so an item in one is marked by opening the menu with that item's symbol in the accent.

### Plain Team's bot: its own binary, SQLite state, derived keys, Resend mail

- Its keys come from sealed seeds, and its sign-in takes up its existing device, so a lost volume comes back as the same device with the same keys.
- Every message it sends is a stored row with a fixed id, saved before the first try, so a retry sends the same bytes.
- It acknowledges only what the replica already holds.
- The receive loop never waits on the AI, the mail or the outbox.
- No emailed code signs in to its account, only the bot's own secret.

#### Plain Team: SQLite

`modernc.org/sqlite` (BSD-3-Clause) through `database/sql`. It is pure Go, so the container needs no cgo, and the bot needs transactions for its queues and limits.

#### Plain Team: Litestream

Litestream 0.3.13 (Apache-2.0) runs in the container and is not linked. It keeps a copy of the one SQLite file. Stay on 0.3: version 0.5 dropped `age` encryption. A stop that was asked for ends 0, even when Litestream's last sync ends 1 (`deploy/start.sh`), or every deploy looks like a crash.

#### Plain Team: the other Go modules

`github.com/anthropics/anthropic-sdk-go/v2` (MIT) for one of the providers the bot can use, and `golang.org/x/crypto` and `golang.org/x/text` (BSD-3-Clause).

### Plain Team listens on the event stream

It reads its queue when the stream says something came, with a slow poll for safety. The bot warms up its provider before it connects, or the first question after a start runs out of time.

### Plain Team: 20 questions a minute, 100 a day, and a line for each limit

Each limit has its own line, so a quick run of questions is not told that the day is over. There are caps for everyone together too, in number and in cost.

### The eval's graders

Spanish rubrics, and the faithfulness of answers from the team or a release note, always go to the stronger grader (`eval/gates.json`), because the small one failed right answers there. Rows with a known verdict check the graders themselves.

### Plain Team has no off switch

There is no flag that turns the AI off; the only choices are the person's own. The server and the bot do not start without a provider in their configuration. In an outage the app says it cannot answer and offers to send the question to the team.
