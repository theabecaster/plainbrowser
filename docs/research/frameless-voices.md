# Frameless mode: what people say (2026-12-24)

Companion to `frameless.md` and `frameless-plan.md`. It leaves out what `frameless.md` already cites.

**How to read it.** Every link was opened unless marked [excerpt] (seen only in search results). "+5" is thumbs-up
on that post. A "source" is one thread or one review. App Store reviews link to Apple's public feed: search the page for
the date, because reviews move to later pages. The feed was read on 2026-12-24; at a re-check
later that day Apple refused it (error 403), so those links may not open. Hacker News posts were read through its public search service.

**Where the data comes from.** GitHub, Orion's and Brave's forums, Hacker News, Mozilla's and WebKit's bug trackers, and
21,862 App Store reviews of 17 browsers and reading apps (US, UK, Canada, Australia), searched by keyword. Reviews lean
towards complaints. **Not readable:** Reddit, Apple's communities, MacRumors, Mozilla Connect, Vivaldi's forum and AppleVis
refuse automated reading, so their voices are missing. The owner has decided the feature itself, so question 1 is short.

## 1. Do people want it, and for what?

**Yes: 13 sources ask (2 of them in section 8); 4 want the opposite.**

- Reading: "I often read on the phone and would like the reading screen estate to be as large as possible" ([Orion, 5 posts](https://orionfeedback.org/d/9382-add-hide-tool-address-bar-command-to-gestures-and-toolbar-icons-on-mobile), read 2026-12-24).
- "It's just nicer to have distractions hidden away when I'm reading things" ([Firefox Android](https://github.com/mozilla-mobile/fenix/issues/1984), 2021-09-08, +6/-2; the request has +42, 30 comments).
- Also comics (same thread, +2), web apps ([Brave](https://community.brave.app/t/432360), 2022-09-15), maps ([Kiwix](https://github.com/kiwix/kiwix-android/issues/4987), 2026-07-16), video ([Brave](https://community.brave.app/t/657466), 2026-08-28).
- They ask for "hide toolbar", "full screen", "keep hidden". More: Brave [662874](https://community.brave.app/t/662874), [504331](https://community.brave.app/t/504331), [528611](https://community.brave.app/t/528611), [460468](https://community.brave.app/t/460468); [Via](https://github.com/tuyafeng/Via/issues/637); [Obsidian](https://forum.obsidian.md/t/full-screen-immersive-mode-to-hide-the-status-bar/22952) (14 likes, 29 posts).
- **Opposite:** "The tiny amount of space it saves me on an iPad screen is not worth the annoyance at all" ([Firefox iPad](https://github.com/mozilla-mobile/firefox-ios/issues/10114), 2024-05-01, +5; the thread has +14). Also [Firefox Android](https://github.com/mozilla-mobile/fenix/issues/9302) (+2), [DuckDuckGo Android](https://github.com/duckduckgo/Android/issues/856), [Vivaldi review](https://itunes.apple.com/au/rss/customerreviews/page=1/id=1633234600/sortby=mostrecent/json) 2026-11-22.

## 2. Floating buttons over pages

**Mostly disliked while reading: 11 sources against, 6 in favour.** The reason is nearly always covered content.

- **The closest match.** Firefox for Android put a floating button at the bottom right of Reader View: "consistently blocks off the last word(s)" and "maddeningly distracting while reading" ([bug 1278704](https://bugzilla.mozilla.org/show_bug.cgi?id=1278704), 2016-06-11, 6 votes, 4 people complaining). Another: "a permanent ghost of it on my screen" (2017-06-20). The fix **hid it when scrolling down**.
- "It floats over the actual content, which means that the user can neither see nor interact with the content under it" ([HN](https://news.ycombinator.com/item?id=44007867), 2025-05-16).
- "I cant stand floating/sticky elements" ([KDE](https://discuss.kde.org/t/return-to-top-button/25503), 2024-11-13).
- Under the hand: "it hides behind my right index finger while entering text" ([FreeBSD forum](https://forums.freebsd.org/threads/new-goto-top-button.90517/), 2023-10-06; the reply finds the button "useful").
- DuckDuckGo's floating bar, 3 reviews: "blocks content, most importantly buttons needed to submit a form" ([2026-11-11](https://itunes.apple.com/us/rss/customerreviews/page=5/id=663592361/sortby=mostrecent/json)); also [11-22](https://itunes.apple.com/us/rss/customerreviews/page=4/id=663592361/sortby=mostrecent/json), [11-25](https://itunes.apple.com/us/rss/customerreviews/page=3/id=663592361/sortby=mostrecent/json).
- Appearing by itself: "the annoying accessibility pop-up button when opening weppages" ([Samsung](https://r1.community.samsung.com/t5/discussion/remove-accessibility-button/td-p/16361909/highlight/true), 2022-04-12, 11 comments). Also "at least let me move them out of my way" ([Samsung](https://us.community.samsung.com/t5/Samsung-Apps-and-Services/Floating-command-bars/m-p/3627908), about 5 months ago; one reply: "i love them").
- **Fading, both sides, one thread.** Kiwix's full-screen button: "The button may be distracting", fade it. The reply: a faded button "will be more confusing for the users" ([Kiwix](https://github.com/kiwix/kiwix-android/issues/4349), 2025-07 and 08). An earlier report says it hid the text behind it ([#490](https://github.com/kiwix/kiwix-android/issues/490), 2018).
- **In favour:** "makes a lot of sense on small screens" ([HN](https://news.ycombinator.com/item?id=14087387), 2017-04-11); "nice full screen mode with floating buttons" ([HN](https://news.ycombinator.com/item?id=16827528), 2018-04-13, iCab on iPad); a home-made one ([Obsidian](https://forum.obsidian.md/t/61388), 10 likes); Organic Maps users who ask for a corner button to leave its hidden mode (section 3); FreeBSD and Samsung replies above.
- Wrong taps on a new button at the bottom, 5 Chrome reviews: "I keep accidentally clicking" ([2026-12-10](https://itunes.apple.com/us/rss/customerreviews/page=4/id=535886823/sortby=mostrecent/json)); also [12-14](https://itunes.apple.com/us/rss/customerreviews/page=3/id=535886823/sortby=mostrecent/json), [11-22](https://itunes.apple.com/ca/rss/customerreviews/page=1/id=535886823/sortby=mostrecent/json), [09-11](https://itunes.apple.com/ca/rss/customerreviews/page=5/id=535886823/sortby=mostrecent/json), [07-14](https://itunes.apple.com/gb/rss/customerreviews/page=9/id=535886823/sortby=mostrecent/json).

## 3. Getting stuck

**The most serious complaint: 23 sources.** Most are bars that hid by themselves on scroll, so many are bugs, not a mode
someone chose. Two are chosen modes: Organic Maps and Orion.

- **Organic Maps, "Some users get trapped"** ([#9344](https://github.com/organicmaps/organicmaps/issues/9344), 2024-09-21, +6, 16 comments): people entered "inadvertently and had to restart" the app. **It shows a one-time message with the way back; "Obviously its not enough."** Another: "How is someone supposed to know how to get out of it if one doesn't even know how one fell into this trap?" One defends it as "intuitive enough to discover" (0/-2). More in [#5583](https://github.com/organicmaps/organicmaps/issues/5583).
- **Orion iPad:** "How do I quit that mode when I need to? So far I tap randomly and somehow get the toolbar back" ([thread](https://orionfeedback.org/d/11991-focus-mode-does-not-work-hide-toolbar-does); an excerpt in `frameless.md`, now read).
- **Pages that block scrolling:** "You are trapped: there is no visible way to switch tabs" ([Firefox](https://github.com/mozilla-mobile/firefox-ios/issues/23111), 2024-11-14, +1). A reply: on "every single website that triggers a cookie or subscription overlay" (2025-06-06). Similar: [Firefox and Reddit](https://github.com/mozilla-mobile/firefox-ios/issues/10187), [WebKit 207458](https://bugs.webkit.org/show_bug.cgi?id=207458).
- **While a page fails to load:** "The only option is to go into multitasking and go back to the browser" ([Firefox](https://github.com/mozilla-mobile/firefox-ios/issues/10114), 2024-01-19, +6; a second person there, 2024-05-01).
- **15 reviews of 6 browsers** say the bar vanished or was hard to get back: Firefox 4, DuckDuckGo 3, Brave 3, Orion 3, Vivaldi 1, Aloha 1. "I'm left tapping the screen trying to force the navbar to re-appear" ([Firefox](https://itunes.apple.com/au/rss/customerreviews/page=7/id=989804926/sortby=mostrecent/json), 2022-03-21). "Makes me re-start the app" ([DuckDuckGo](https://itunes.apple.com/au/rss/customerreviews/page=1/id=663592361/sortby=mostrecent/json), 2026-11-25). Also [Brave's forum](https://community.brave.app/t/650763), 2026-03-18, 2 likes.

| What people tried | Sources that name it |
|---|---|
| Restart or force-quit the app | 10 |
| Scroll up, or up and down | 6 |
| Leave the app and come back | 3 |
| Tap the screen | 4 (at random in Orion; the empty place where the bar had been in [Brave](https://community.brave.app/t/650763), which did not work) |
| Rotate the phone | 3 |
| Tap the status bar | 1 ([Firefox](https://github.com/mozilla-mobile/firefox-ios/issues/10187); it did not work) |
| Shake, two fingers | no data found |

**What they expect:** "any tap" (Organic Maps, +2) or tapping a place (+3); swipe down, then tap a thin bar at the bottom ([Brave](https://community.brave.app/t/504331), 2023-09-03); "until I intentionally tap the screen" ([Brave](https://community.brave.app/t/657466), 2026-08-28).

## 4. Edge taps and swipes

**Bottom-edge swipes misfire (3 sources). Little is said about taps there.**

- Brave's swipe at the bottom: "always accidentally swapping tabs just by swiping home or switching apps" ([#47631](https://github.com/brave/brave-browser/issues/47631), 2026-09-14; +18, 11 comments). "I'm uninstalling" (+8). One user has no problem with it, and 2 objected when it moved (+7, +3). Same in a [review](https://itunes.apple.com/us/rss/customerreviews/page=10/id=1052879175/sortby=mostrecent/json), 2026-11-17, and Chrome's button "interferes with the home indicator" ([review](https://itunes.apple.com/gb/rss/customerreviews/page=8/id=535886823/sortby=mostrecent/json), 2026-08-10).
- **Page buttons at the bottom:** in Safari "if you tap on the bottom 20 or so pixels, it doesn't interact with your page"; the writer moved a button from 10 to 30 pixels up ([Discourse](https://meta.discourse.org/t/random-ios-observation-on-page-navigation/55803), 2017-01-15). Firefox's bottom bar hid page buttons on pages that cannot scroll: "Then I'm stuck" ([#13797](https://github.com/mozilla-mobile/fenix/issues/13797), 2020-09-02, +3; the issue has +12, 83 comments).
- **Disliked: tapping near the bottom to get the bar.** "You have to tap near the bottom to bring up the address bar" ([HN](https://news.ycombinator.com/item?id=47921647), 2026-04-27). One voice.
- **Top edge:** tabs near the clock are hard to use "because iOS thinks I'm going to swipe down" ([Firefox review](https://itunes.apple.com/gb/rss/customerreviews/page=4/id=989804926/sortby=mostrecent/json), 2025-09-21). One voice.
- **Having to swipe twice for the system is disliked, 2 sources (Android):** "having to swipe from the edge *every time*" is "irritating" ([KOReader](https://github.com/koreader/koreader/issues/8532), 2025-01-16; the issue has +13). Also [Readest](https://github.com/readest/readest/issues/6795), 2026-10, 3 people.
- Accidental Notification Center while reading: [excerpt] only, no count.

## 5. Hints and tips

**Disliked when repeated or blocking: 9 sources. Too weak when shown once: 1.** All but two are the "To exit full screen..." message on Android.

- "It is useful the first time or two, but why would you implement it every time?" ([Brave](https://github.com/brave/brave-browser/issues/58540), 2026-09-06, +5; the issue has +23, 15 comments).
- "The popup should just appear once after the installation and that's it" ([Brave forum](https://community.brave.app/t/657475), 2026-08-28, 6 likes).
- It covers subtitles and controls at the bottom (#58540, +4 and +3). Brave then moved it to the top for 4 s; the next complaint: "The new 4s unskippable pop up" ([forum](https://community.brave.app/t/663207), 2026-12-14, 1 like).
- **Wrong wording:** it names a Back button that people with gestures do not have (#58540, 2026-09-27, +2).
- Same complaint: [Brave #62932](https://github.com/brave/brave-browser/issues/62932) (+3), [Titanium](https://github.com/jqssun/android-titanium-browser/issues/364) (+6), [Helium](https://github.com/imputnet/helium/issues/970) (+1, desktop), Brave [660584](https://community.brave.app/t/660584), [659591](https://community.brave.app/t/659591).
- A tour that blocks: "I can't get past its 'press this button'" ([DuckDuckGo](https://itunes.apple.com/us/rss/customerreviews/page=2/id=663592361/sortby=mostrecent/json), 2026-12-12).
- **The other side:** Organic Maps' single message was not enough; one user is "sure, I've not seen it" (2024-09-24).

## 6. Losing the clock, battery or address

**The clock splits people: 13 sources miss it; 4 threads, 2 reviews and many of the 53 Kindle reviews in section 8 want it gone.**

- Miss it, 7 reviews: "you can't see the time when you're using the app" ([Kindle](https://itunes.apple.com/au/rss/customerreviews/page=7/id=302584613/sortby=mostrecent/json), 2025-10-07); "am watchful of time so always had the clock up" ([Books](https://itunes.apple.com/au/rss/customerreviews/page=10/id=364709193/sortby=mostrecent/json), 2023-01-26); also Books [2023-06](https://itunes.apple.com/au/rss/customerreviews/page=8/id=364709193/sortby=mostrecent/json) and [2024-07](https://itunes.apple.com/ca/rss/customerreviews/page=8/id=364709193/sortby=mostrecent/json), [Google Books](https://itunes.apple.com/gb/rss/customerreviews/page=1/id=400989007/sortby=mostrecent/json), Libby [12-19](https://itunes.apple.com/us/rss/customerreviews/page=3/id=1076402606/sortby=mostrecent/json) and [12-11](https://itunes.apple.com/us/rss/customerreviews/page=9/id=1076402606/sortby=mostrecent/json).
- Miss it, 6 threads: "need to check the clock constantly to ease my paranoia" ([TachiyomiSY](https://github.com/jobobby04/TachiyomiSY/issues/1464), 2025-05-29, +2); Mihon [861](https://github.com/mihonapp/mihon/issues/861), [1556](https://github.com/mihonapp/mihon/issues/1556), [3629](https://github.com/mihonapp/mihon/issues/3629); [Infuse](https://community.firecore.com/t/option-to-hide-show-the-status-bar-on-ios/18869), 4 people; KOReader (section 9).
- **One tap is enough for some:** "very useful to see the hour / battery charge with only a touch" (Infuse, 2019-11-16). For the Books readers of 2023-01 and 2024-07, a tap is what annoys.
- Want it gone: section 8, and Firefox, Via, Obsidian and Brave 504331 in section 1. Google Books on iPad: [2025-04-15](https://itunes.apple.com/us/rss/customerreviews/page=2/id=400989007/sortby=mostrecent/json), [2024-05-03](https://itunes.apple.com/ca/rss/customerreviews/page=1/id=400989007/sortby=mostrecent/json).
- **Home indicator,** 3 reviews, all against: "Every time I scroll the home bar shows up distractingly" ([Books](https://itunes.apple.com/ca/rss/customerreviews/page=10/id=364709193/sortby=mostrecent/json), 2023-11-21); [Kindle](https://itunes.apple.com/gb/rss/customerreviews/page=7/id=302584613/sortby=mostrecent/json); [Google Books](https://itunes.apple.com/ca/rss/customerreviews/page=1/id=400989007/sortby=mostrecent/json).
- **Address:** 3 do not miss it: "I don't need to see the webisite I'm on constantly" (DuckDuckGo, 2026-11-22; Brave 504331 and 528611 agree). Safety is raised by a reply to 528611 ("The website can replace the url without you knowing", 2024-01-29), a [Firefox developer](https://bugzilla.mozilla.org/show_bug.cgi?id=1894316), and [HN on fake address bars](https://news.ycombinator.com/item?id=19768072) (2019, 1,046 points, 230 comments). No one reports feeling unsafe in a full-screen mode they chose.

## 7. Bars that come back by themselves

**Annoying: 16 sources. This is the best supported finding for the plan.**

- "If a user has chosen to hide the toolbar it should not appear again on every screen touch" ([Orion](https://itunes.apple.com/us/rss/customerreviews/page=4/id=1484498200/sortby=mostrecent/json), 2025-10-28).
- "Until I decide I want to see them, not when brave decides" ([Brave](https://itunes.apple.com/ca/rss/customerreviews/page=5/id=1052879175/sortby=mostrecent/json), 2026-06-18).
- "It comes back too easily when you just want the extra screen space to stay" ([Brave](https://community.brave.app/t/662874), 2026-12-11).
- It moves the text: "makes you lose your place" ([Vivaldi](https://itunes.apple.com/au/rss/customerreviews/page=1/id=1633234600/sortby=mostrecent/json), 2023-10-01); [Firefox #27721](https://github.com/mozilla-mobile/firefox-ios/issues/27721), 3 people; [HN](https://news.ycombinator.com/item?id=22440034); [HN](https://news.ycombinator.com/item?id=31015483).
- Also Orion 9382, Brave [644310](https://community.brave.app/t/644310), 657466 and [#58929](https://github.com/brave/brave-browser/issues/58929), [Firefox Android](https://github.com/mozilla-mobile/fenix/issues/19341) (+5), Firefox 10114 (+4), and maps, puzzles and canvases: Kiwix 4987, DuckDuckGo 856, [WebKit 228338](https://bugs.webkit.org/show_bug.cgi?id=228338).
- **New page:** one person accepts the bar on every new page, "for a few seconds and then vanish again" (Brave 528611, 2024-02-01). An Orion user dislikes that full screen "switches back to normal and I want to go back to full screen fast" (11991).
- **Slow or failed page:** here people do want the bar back (section 3, +6).
- **Typing:** no data found for browsers. In a notes app people want the **opposite**, bars hidden while the keyboard is up ([Obsidian](https://forum.obsidian.md/t/69610), 2023-10-18, 8 likes, 26 posts).

## 8. iPhone Duo, foldables, iPad

**Strong and recent. 53 Kindle reviews (2026-11-11 to 12-21) name the full screen or a black bar on the Duo; 4 are thanks, nearly all the rest complain.**

- An update brought back a bar with the clock: "no one likes the big blank bar with the clock in it" ([Kindle](https://itunes.apple.com/gb/rss/customerreviews/page=2/id=302584613/sortby=mostrecent/json), 2026-11-12). "Annoying to see status bar and unable to hide it" (same page, 11-16). "Ruins the immersion into the book, which is the entire point" ([US](https://itunes.apple.com/us/rss/customerreviews/page=8/id=302584613/sortby=mostrecent/json), 11-22).
- **Browsers on the closed Duo,** 3 reviews: "this awful side bar making the screen way too narrow" ([Safari](https://itunes.apple.com/us/rss/customerreviews/page=7/id=1146562112/sortby=mostrecent/json), 2026-10-30); "get rid of the vertical side bar" ([Firefox](https://itunes.apple.com/us/rss/customerreviews/page=3/id=989804926/sortby=mostrecent/json), 11-16); "Give us FULLSCREEN For the outer screen" ([Brave](https://itunes.apple.com/us/rss/customerreviews/page=9/id=1052879175/sortby=mostrecent/json), 11-18). The [9to5Mac reviewer](https://9to5mac.com/2026/10/23/apple-exploring-fix-for-safaris-cramped-layout-on-the-iphone-duos-outer-display/) agrees it takes space but sees why Apple did it.
- Open Duo: a Firefox user asks for "a full screen toggle to get rid of the address bar and tabs" ([review](https://itunes.apple.com/us/rss/customerreviews/page=4/id=989804926/sortby=mostrecent/json), 11-05).
- **Folding must keep the place,** 3 reports from 2 projects: "Unfolding a foldable iPhone loses your place" ([Deck 306](https://github.com/Moravec-Pty-Ltd/deck/issues/306), [308](https://github.com/Moravec-Pty-Ltd/deck/issues/308), 2026-10-23); [a web app in Safari](https://github.com/nesquena/hermes-webui/issues/8531), 10-26. Whether folding should end full screen: no data found.
- **iPad:** wanted in Orion 11991 and [NetNewsWire](https://github.com/Ranchero-Software/NetNewsWire/issues/5431) (2026-09-12, 2 people, "as long as state is persistent"). Firefox's iPad users mostly want bars to stay (section 1).

## 9. Messages and notifications in full screen

**Thin: 1 for, 1 against. Messages from a browser itself: no data found.**

- For: "when I'm inside the app, I'm unable to know if I got any notifications" ([KOReader](https://github.com/koreader/koreader/issues/14006), 2025-07-01, +4).
- Against: "The notifications and icons in the status bar are annoying" ([Obsidian](https://forum.obsidian.md/t/full-screen-immersive-mode-to-hide-the-status-bar/22952), 2021-08-21, 14 likes). Kindle readers with VoiceOver say banners pull them out of the book [excerpt, AppleVis].
- The app's own prompts while reading are disliked, 5 reviews: "Interrupts reading with prompts to rate app" ([Kindle](https://itunes.apple.com/ca/rss/customerreviews/page=3/id=302584613/sortby=mostrecent/json), 2026-08-06; a second there); [gb](https://itunes.apple.com/gb/rss/customerreviews/page=7/id=302584613/sortby=mostrecent/json); [au](https://itunes.apple.com/au/rss/customerreviews/page=7/id=302584613/sortby=mostrecent/json); [Safari](https://itunes.apple.com/us/rss/customerreviews/page=1/id=1146562112/sortby=mostrecent/json).

## The plan against these voices

| Choice in `frameless-plan.md` | Voices | Why |
|---|---|---|
| Icon returns on each scroll **down**, bottom corner | **Contradict** | Readers had Firefox's button hidden on scrolling down; it covered last words (2) |
| Icon fades 4 s after the last scroll | Mixed | Fading asked for once, called confusing once (2) |
| Scrolling, top and end bring nothing back | **Support** | 16 sources (7); but scrolling up is also what lost people try (3) |
| Another site ends it for good | Partly contradict | One wants the bar only briefly, one wants to be back fast (7) |
| Typing ends it | Nothing for browsers | The one thread, about notes, says the opposite (7); the reason stays safety |
| Failed page ends it; the strip works during a load | **Support** | People were stuck on pages that did not load (3) |
| Bottom-edge tap as the way back | Mixed | Expected by some; one lost person tapped where the bar had been; page buttons there suffer (3, 4) |
| Way back never depends on the page | **Support** | Overlays and fixed pages trapped people (3) |
| Pull from the top as a second way | Mixed | Asked for once (3); if it costs a second system swipe, disliked (4) |
| Hint at first use, at most 3 times, × closes | **Support** | "The first time or two"; never every time (5) |
| Hint ends after 3 showings even if never learned | Partly contradict | One showing left people trapped in Organic Maps (3, 5) |
| Clock, battery and home indicator go | Mixed, mostly support | Duo and home-bar reviews for; 13 sources miss the clock (6, 8) |
| Duo's vertical bar goes | **Support** | 3 browser reviews, 53 Kindle reviews (8) |
| Reading place kept at a fold | **Support** | 3 reports (8) |
| Folding ends it; not kept across a launch | Nothing | No data found (8) |
| Plain's own tips and stickers wait | Support, thin | Prompts while reading are disliked (9); messages: no data |
| No setting | Partly contradict | Several ask for a lasting option (1, 7), to keep bars hidden or always shown |
| Thin progress line, haptics, bracket motion, sidebar | Nothing | No data found |

## Suggested improvements, best first

1. **Help someone who is lost.** Show the hint again, beyond the 3 times, when a person who has never used the strip scrolls up hard or taps in vain. Backing: 23 stuck sources; Organic Maps (+6), where one message failed; 6 tried scrolling up, 4 tapped the screen.
2. **Let the icon give up.** Keep its first showing as planned. If it fades unused, do not bring it back on that page at each scroll down. Backing: bug 1278704 (6 votes, 4 people) and 10 more sources against floating buttons.
3. **One tap back in after Plain ended it.** After a new site or typing, show the icon as soon as the page is ready, without a scroll. Backing: Orion 11991, Brave 528611, the Orion and Brave reviews in section 7, NetNewsWire 5431.
4. **Count only a clean tap on the strip.** A swipe up or sideways that starts there must do nothing in Plain. Backing: Brave #47631 (+18, and +8 on one comment) and 2 reviews.
5. **Do not take the top edge from the system.** Drop the top pull if it makes people swipe twice for notifications or the clock. Backing: KOReader (+13), Readest (3 people); 13 sources miss the clock.
