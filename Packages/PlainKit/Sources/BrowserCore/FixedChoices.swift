import Foundation

/// Every value Plain decides instead of asking the user, in one place, each with the reason.
/// See AGENTS.md ("Opinionated and simple") and docs/ui-reference.md ("Fixed choices").
/// Changing one of these is a product decision; a new user-facing setting is not the fix.
public enum FixedChoices {
    // MARK: Setting defaults

    /// Most people already search with Google; it is the first-launch default (plan, section 11).
    public static let defaultSearchEngine = SearchEngine.google
    /// Tabs above the page, as Safari does on the Duo's inner screen: the strip sits under the
    /// top bar, shows only with two or more tabs, costs 34 pt and leaves the page its full width.
    /// It hides with the bar while reading. Left and Right show a rail of site icons instead, in
    /// both orientations (`sidebarRailMinimumPageWidth`).
    public static let defaultTabLayout = TabLayout.above
    /// A week keeps the tabs you come back to across a few days at hand and still clears the
    /// clutter without asking (owner's choice, 2026-11-27; a day archived tabs people still wanted).
    public static let defaultArchiveAfter = ArchiveAfter.oneWeek
    /// Follow iOS: people set light or dark once for every app, often on a schedule, and Safari,
    /// Chrome and Firefox all start there. Light and Dark are for someone who wants the browser
    /// different from the rest of the phone.
    public static let defaultAppearance = Appearance.system

    // MARK: Decided for the user, no setting

    /// Ads, trackers and cookie banners are blocked everywhere, with no global switch: almost
    /// nobody wants them, and a page that breaks gets "Turn Off Blocking on This Site" in its page
    /// menu, which is remembered for that site.
    public static let contentBlockingAlwaysOn = true
    /// The content-blocking list compiled first on first launch (and after an update changes it):
    /// the highest-value network rules, third-party ad and tracker domains plus EasyPrivacy,
    /// filled to the rule limit by tools/blocklists. Trackers leak data on every page, so they
    /// are blocked after the first compile (about 2 s), not after all of them (about 8 s).
    public static let priorityBlocklist = "blocklist-01"
    /// Every cosmetic (element-hiding) rule lives in this one list, compiled second: ads still
    /// show until it lands, but hiding is visible polish next to stopping the requests. One list
    /// means one `display: none` stylesheet per frame, and cosmetic churn recompiles one list.
    public static let cosmeticBlocklist = "blocklist-02"
    /// HTTPS is always tried first; nobody wants plain HTTP when HTTPS works.
    public static let httpsUpgradeAlwaysOn = true
    /// Haptics follow the iOS system setting, so there is no second switch to find.
    public static let hapticsFollowSystem = true
    /// Text size follows Dynamic Type, which people already set once for every app.
    public static let textFollowsDynamicType = true
    /// Reduce Motion swaps zooms and slides for a short crossfade.
    public static let motionFollowsReduceMotion = true
    /// Page zoom and desktop/mobile site are remembered per site, automatically.
    public static let perSiteChoicesRemembered = true

    // MARK: Haptics (docs/ui-reference.md, "Haptics"; docs/research/haptics.md)

    /// Two haptics closer than this are one event: the first, synced to the visual, wins. 60 ms is
    /// under one tap's duration and over the gap between two calls for the same moment (a profile
    /// create's success and the list's tick).
    public static let hapticMinimumGap: TimeInterval = 0.06
    /// A refusal repeated faster than this stays silent, so a held or repeated press never buzzes.
    public static let hapticNothingThereGap: TimeInterval = 1
    /// Hysteresis on a gesture threshold, in points, so a finger resting on the line never chatters.
    public static let hapticThresholdHysteresis: CGFloat = 10
    /// The same hysteresis for a threshold measured in progress (0 to 1), such as the swipe up
    /// into the switcher: about 10 pt of a bar's travel.
    public static let hapticProgressHysteresis: CGFloat = 0.03
    /// A download's start plays its tap this long after it starts, and only while it still runs:
    /// most small files are done sooner, and then their success is the one haptic. The start has
    /// nothing on screen to keep in sync with, so the wait costs nothing.
    public static let hapticDownloadStartDelay: Duration = .milliseconds(150)

    // MARK: Launch and return (docs/research/launch.md)

    /// Away this long or longer, Plain opens to a fresh search over the last tab instead of the
    /// tab itself. Chrome and Firefox both switch to a start page at 4 hours: a short break (a
    /// call, lunch, a meeting) comes back to the page being read, while the next morning is a new
    /// errand. It sits well inside the shortest auto-archive interval (12 hours), so the last tab
    /// is still there behind the search.
    public static let freshSearchAfter: TimeInterval = 4 * 3600
    /// The longest the first frame waits for the last tab's picture to finish decoding off the
    /// main thread (it starts as the scene connects and usually finishes first). A frame of bare
    /// paper where the page should be reads as "empty"; 40 ms is under three frames, and the
    /// launch screen is still up meanwhile.
    public static let launchPictureWait: Duration = .milliseconds(40)
    /// The live page takes over from the picture once it has finished loading, or after this long
    /// at most, so a slow network never leaves a frozen picture on screen.
    public static let launchPictureMaxHold: Duration = .seconds(3)

    // MARK: Launch splash (docs/decisions.md, "Launch splash: through the P")

    /// A cold launch opens with the chosen icon's world and a dive through the P's counter (the
    /// owner's choice, 2026-11-27). The app is built and interactive underneath from its first
    /// frame; the splash only covers it.
    public static let launchSplashEnabled = true
    /// The mark's width on the splash, in points: a little under half the narrowest phone, so
    /// the P reads as the subject with the icon's field around it on every screen.
    public static let splashMarkWidth: Double = 152
    /// The dive starts no sooner than this after the process started, so the mark is seen for a
    /// moment on a fast launch and never lingers on a slow one.
    public static let splashMinimumTime: TimeInterval = 0.55
    /// ...and no sooner than this after the app's first frame: iOS crossfades from the launch
    /// screen to that frame, and a dive begun inside the fade would show both at once.
    public static let splashHandoff: TimeInterval = 0.3
    /// The whole dive, from the first movement to the app filling the screen. Short: the app is
    /// already there, and the dive is the way in, not a show.
    public static let splashDive: TimeInterval = 0.66
    /// The GPU renderer must be ready this long before the dive starts, or Core Animation plays
    /// the plain iris instead. The dive never waits for a shader.
    public static let splashRendererLead: TimeInterval = 0.08
    /// A touch (or a link from another app) ends the splash with this fade: gone at once, without
    /// a hard cut. The touch itself already went to the app underneath.
    public static let splashSkipFade: TimeInterval = 0.12
    /// A search-first launch has the field focused under the splash from the first frame, but
    /// its keyboard stays down until this far into the dive: iOS draws the keyboard above every
    /// window of the app, so it would lie over the splash. It rises as the dive lands, when the
    /// opening has cleared the screen: a keyboard coming up through the moving sheet was a third
    /// motion over the other two (design review). A touch brings it at once.
    public static let splashKeyboardAt: TimeInterval = 0.6
    /// The app starts this much larger under the hole and settles to its size as the hole opens,
    /// so the page comes up toward the viewer instead of sitting flat behind a growing circle.
    public static let splashContentZoom: Double = 1.08

    // MARK: First run

    /// A short intro on first launch only (the owner's choice, docs/ui-reference.md, "First run"),
    /// never again after it is finished or skipped. No permission prompts in it: those wait until
    /// a site needs them.
    public static let introShownOnce = true
    /// The intro's default-browser step and the empty-tab "Set as Default Browser" card. Off until
    /// Apple grants Plain the default-browser entitlement (`com.apple.developer.web-browser`):
    /// without it Plain cannot be chosen as the default, so the prompts would point at a choice
    /// that is not there. Both are built and tested; turn this on when the entitlement lands.
    public static let defaultBrowserPromptsEnabled = false

    // MARK: Sign-in (docs/research/sign-in.md)

    /// Passkeys (WebAuthn) in web pages. Off until Apple grants Plain the
    /// `com.apple.developer.web-browser` entitlement and the build signs with
    /// `Plain/Plain-WebBrowser.entitlements`: without it WebKit refuses every passkey request for
    /// sites other than the app's own. With it `WKWebView` handles passkeys for every site itself
    /// (on iOS no second key is needed; `...web-browser.public-key-credential` is macOS only).
    /// While off, pages are told this browser has no passkey authenticator, so sites offer their
    /// password sign-in instead of a passkey button that can only fail, and a request a site makes
    /// anyway gets one short toast that says why. Turn it on in the same change as the
    /// entitlement.
    public static let passkeysEnabled = false
    /// Passwords come from iOS AutoFill (the Passwords app and every password manager the user
    /// turned on in Settings), in the keyboard's suggestion bar, as in Safari. On web fields the
    /// system shows it only to apps with the web-browser entitlement (docs/research/sign-in.md),
    /// so it arrives with the grant. Plain keeps no
    /// password store of its own: a second place for passwords is one more to keep in sync, and
    /// the system's already holds the user's passwords and passkeys.
    public static let passwordsFromSystemAutoFill = true

    // MARK: Page

    /// Page zoom steps, Safari's set: fine steps near 100% where people adjust, bigger ones past
    /// 150% where they only want "much larger". Every zoom lands on one of these, so a site's
    /// remembered zoom always matches a step.
    public static let pageZoomSteps: [Double] = [0.5, 0.75, 0.85, 1.0, 1.15, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    // MARK: Desktop or mobile across the fold (docs/research/content-mode.md)

    /// The page on screen follows the fold: open, it switches to the desktop site; closed, to the
    /// mobile site, by reloading in place when nothing would be lost (no typed text, form result,
    /// media, download, Find or translation). Otherwise it keeps its mode until the next
    /// navigation, without asking. A per-site choice from Desktop Site always wins. No setting:
    /// a phone page stretched over the inner screen and a desktop page squeezed onto the outer
    /// one both look broken, and nobody wants to pick per fold.
    public static let contentModeFollowsFold = true
    /// The check waits this long after a fold, unfold or pane change settles, so a fold then a
    /// quick unfold (or a rotation's several passes) reloads nothing, and the reload never
    /// competes with the fold's own animation. Longer feels like the page ignored the fold.
    public static let contentModeSettleDelay: Duration = .milliseconds(450)
    /// A tab coming on screen in the other mode (a background tab after a fold) is checked this
    /// long after it is attached: after the layout pass that sizes its pane.
    public static let contentModeAttachDelay: Duration = .milliseconds(150)
    /// The page's picture stays over it for at most this long while it reloads in the new mode,
    /// then fades: a slow network must not leave a frozen page. Its place is still put back when
    /// the page finishes, unless the user has scrolled since.
    public static let contentModeCoverLimit: Duration = .milliseconds(2500)
    /// The page's answer before a switch (does it hold typed text, a focused field?) may take
    /// this long. Nothing waits on it (the fold has settled), and a page that misses it keeps its
    /// mode, so it is longer than the engine's usual 400 ms reply limit.
    public static let contentModeProbeTimeout: Duration = .seconds(1)
    /// The picture's crossfade to the reloaded page: short enough to read as the same page, long
    /// enough that the change of layout is not a jump cut.
    public static let contentModeCrossfade: Double = 0.2
    /// No skipping the reload for pages that look responsive: many big sites (shops, search,
    /// social) serve another page to a desktop user agent at the same address, and a page with a
    /// device-width viewport can still sniff it. A needless reload costs a second behind the
    /// picture; a missed one leaves the phone site on the big screen, which is the complaint.
    public static let contentModeSkipsResponsivePages = false

    // MARK: Dark pages (docs/research/dark-mode.md)

    /// Page appearance starts unchosen, which shows every site as it was made (owner, 2026-11-27;
    /// docs/decisions.md, "Page appearance"). Every converting engine, Safari's included, gets some
    /// pages wrong, and a user who chose Dark or Light forgives a broken page and knows where the
    /// control is. The first page that could use it suggests it once (`DarkPagesSuggestion`: Dark
    /// on a light page in dark colors, Light on a dark page in light colors); the first pick from
    /// the page's control becomes the default (`PageAppearanceChoices.choose`).
    public static let defaultPageAppearance: PageAppearance? = nil
    /// The light check on a page dark pages doesn't apply to waits this long after the page's
    /// load event (ms), so it never competes with the page's own first work.
    public static let darkPagesCheckDelay = 250
    /// The light check's slices (ms of script each): the rule scan resumes in the next task, so a
    /// page with tens of thousands of rules never holds a frame for it.
    public static let darkPagesCheckSlice = 4.0
    /// Points of the viewport the light check samples (each the first opaque background up its
    /// ancestors): the center and the four quarter points. A picture, video or canvas is neither
    /// light nor dark and leaves the vote. A page counts as mostly light when at least this many of
    /// the other points show a light background (all of them when fewer are left, and at least
    /// two), so a white root under a dark app shell, or a page that is all pictures, is not
    /// offered, while a full-width picture on a wide screen (the Duo's inner screen) is. The
    /// darkening's own judgement reads only the root, so anything this check passes is darkened
    /// when turned on.
    public static let darkPagesLightSamplesNeeded = 3
    /// The suggestion waits this long after the page was checked, so it never shows during a
    /// load, and the page has a moment to be read first.
    public static let darkPagesSuggestionDelay = Duration.seconds(2)
    /// How long the suggestion stays: twice the toast's 4 s, since it asks a question with two
    /// answers. While VoiceOver runs it stays until answered or the page changes.
    public static let darkPagesSuggestionDuration = Duration.seconds(8)
    /// The crossfade between a page's light and dark rendering when the user switches it: long
    /// enough to read as one change, as short as the app's theme crossfade allows (0.3 s).
    public static let darkPagesCrossfade: TimeInterval = 0.25
    /// The longest the crossfade waits for the page to say it changed before fading anyway.
    public static let darkPagesCrossfadeTimeout = Duration.milliseconds(600)
    /// A page counts as light, and is darkened, when its background's relative luminance (0 for
    /// black, 1 for white) is at least this: about #BCBCBC. Mid greys and every dark or colored
    /// background a site chose stay as they are; a page with no background of its own shows on
    /// the browser's white canvas and counts as white.
    public static let darkPagesLightBackground = 0.5
    /// Style rules read per page when looking for `prefers-color-scheme: dark`. Large sites have
    /// 10–30 thousand; a dark design's rules sit in any of them, but reading more than this costs
    /// more than a frame on a slow phone, and the background check catches the rest.
    public static let darkPagesMaxRulesRead = 20_000
    /// Darkening works per color, by the role the color plays, in OKLab lightness (L, 0 black to
    /// 1 white), keeping hue and as much chroma as fits. Backgrounds lighter than
    /// `darkPagesBackgroundThreshold` turn dark, white landing on `darkPagesBackgroundLightness`;
    /// darker backgrounds (a black hero, a dark card, a saturated brand button) stay exactly as
    /// the site made them. 0.21 is about #181818: Dark Reader's and Chrome's page dark, a step off
    /// black so cards and shadows still read. 0.62 keeps mid-tone brand colors (Apple's blue
    /// button is 0.57) and catches every light grey section, card and tint.
    public static let darkPagesBackgroundLightness = 0.21
    public static let darkPagesBackgroundThreshold = 0.62
    /// Text darker than `darkPagesTextThreshold` turns light, black landing on
    /// `darkPagesTextLightness`; lighter text (white on a dark hero, light links) stays. The line
    /// between them is continuous (0.66 maps to itself), so greys keep their order: body text
    /// becomes near white, secondary grey a softer light grey. 0.94 is Dark Reader's text
    /// (#e8e6e3): bright, short of glaring white.
    public static let darkPagesTextLightness = 0.94
    public static let darkPagesTextThreshold = 0.66
    /// Borders and rules: light ones turn into a grey that still shows on the dark page (white
    /// becomes 0.30, a typical #d2d2d7 hairline 0.37); dark ones stay.
    public static let darkPagesBorderLightness = 0.30
    public static let darkPagesBorderThreshold = 0.55
    /// A dark box (a card, a panel) on a light section that dark pages darkened would melt into
    /// it: when the two differ by less than this contrast ratio, the box is lifted to the
    /// section's lightness plus `darkPagesLift` (OKLab L), as raised surfaces are lighter in dark
    /// designs. 1.15 lifts a #1d1d1f card on a #f5f5f7 section (1.03 once darkened) and leaves a
    /// black hero on a white page (1.19) black.
    public static let darkPagesLiftBelowContrast = 1.15
    public static let darkPagesLift = 0.05
    /// Text whose contrast with what is behind it falls under this (WCAG AA for body text, the
    /// target Safari's Adaptive Dark Mode states) is made lighter or darker until it passes.
    public static let darkPagesMinimumContrast = 4.5
    /// Script time spent in the first frame on elements the style sheets can't reach (inline
    /// styles, legacy color attributes, sheets from another origin, icons, contrast fixes). The
    /// page's top is first in the document, so this covers the visible area; the rest is done in
    /// idle slices of `darkPagesSliceBudget`, which never hold a frame.
    public static let darkPagesFirstFrameBudget = 4.0
    public static let darkPagesSliceBudget = 5.0
    /// An inline SVG with a fill or stroke at least this colorful (0 grey, 1 a pure hue) is a
    /// logo or an illustration and keeps its colors; one in greys is an icon that flips with the
    /// text so it stays visible. 0.25 keeps brand colors and leaves near-greys to flip.
    public static let darkPagesColoredSVGChroma = 0.25
    /// Shapes read per inline SVG for that check: a logo shows its colors in its first few shapes.
    public static let darkPagesSVGShapesChecked = 24
    /// A black-and-white logo picture (a dark mark on a transparent ground) is inverted on a
    /// darkened page, as Safari does, when it is at most this big on the page (CSS pixels): a
    /// wordmark or an icon, never a photo or an illustration.
    public static let darkPagesLogoMaxWidth = 640
    public static let darkPagesLogoMaxHeight = 240
    /// Pictures read per page for that check, each from a copy this many pixels across: a page
    /// has a few logos, and 64 pixels show whether a mark is grey on clear in well under 1 ms.
    public static let darkPagesLogosRead = 16
    public static let darkPagesLogoSample = 64
    /// How far the mark is inverted: black lands near the darkened text's light grey, not on
    /// pure white, which would glare next to it.
    public static let darkPagesLogoInvert = 0.92
    /// What counts as such a mark: at least this share of the picture see-through, of the rest
    /// at most these shares colored or white (a two-tone or colored picture is a design, not a
    /// wordmark), and showing under this contrast against what is behind it (it would vanish).
    public static let darkPagesLogoClearShare = 0.15
    public static let darkPagesLogoColoredShare = 0.04
    public static let darkPagesLogoWhiteShare = 0.15
    public static let darkPagesLogoVanishingContrast = 3.0
    /// Custom elements defined after the page's walk met them attach their shadow roots late;
    /// they are looked for again this many milliseconds after load (and on every batch and
    /// scroll), covering components that load with the page and the slow ones after.
    public static let darkPagesLateComponentChecks = [300, 1_500, 4_000]
    /// Content and style sheets a page adds after load are darkened in batches at most this many
    /// milliseconds apart, so an infinite-scroll page costs one pass per burst, not one per node.
    /// While the page is still loading, batches run every frame instead.
    public static let darkPagesWatchDelay = 100
    /// A page that drops Plain's style sheets without touching its DOM gets them back on the next
    /// scroll or touch, checked at most this many milliseconds apart (and once more after a
    /// burst): a few microseconds of work twice a second at most, back before a line is read.
    public static let darkPagesSheetCheckInterval = 500

    // MARK: Page appearance, toward light (docs/research/notes.md, "Page appearance, both ways")

    /// Light lightens a page made only in dark with the same engine, mirrored. A page counts as
    /// dark, and is lightened, when its background's relative luminance is under this: about
    /// #505050. Mid greys and colored backgrounds (a red or a blue brand page) are a design, not
    /// a dark theme, and stay; the gap up to `darkPagesLightBackground` is neither light nor dark.
    public static let lightPagesDarkBackground = 0.08
    /// Backgrounds darker than `lightPagesBackgroundThreshold` (OKLab L) turn light, black landing
    /// on `lightPagesBackgroundLightness`: about #F0F0F0, a soft paper, as far off white as
    /// Dark's #181818 is off black. 0.5 keeps mid-tone brand colors (as Dark's 0.62 does from the
    /// other side) and catches every dark surface.
    public static let lightPagesBackgroundLightness = 0.955
    public static let lightPagesBackgroundThreshold = 0.5
    /// Dark surfaces keep their order: a dark design raises a card by making it lighter than the
    /// page, and so does a light one. From black's soft paper they rise to
    /// `lightPagesRaisedLightness` (nearly white) at `lightPagesRaisedAt` (about #353535, the
    /// lightest surface dark designs use), so #000, #121212, #1e1e1e and #2d2d2d land on 0.955,
    /// 0.976, 0.983 and 0.99: a soft page with whiter cards on it, as light designs are made.
    /// (Mirrored instead, the page came out lightest and every raised card greyer than it:
    /// design review, 2026-11-28.)
    public static let lightPagesRaisedLightness = 0.995
    public static let lightPagesRaisedAt = 0.34
    /// The ease of the curves' far ends: backgrounds between `lightPagesRaisedAt` and the
    /// threshold (mid greys) come back down to meet it, and dark borders spread up from it, both
    /// by this power, so the usual values land near the light end.
    public static let lightPagesCurvePower = 4.0
    /// A dark shadow keeps its color toward light and this share of its opacity: one drawn to
    /// show on a dark page (black at 50%) is a heavy grey smear on a light one; at 15% it is the
    /// soft elevation light designs use.
    public static let lightPagesShadowAlpha = 0.3
    /// Text lighter than `lightPagesTextThreshold` turns dark, white landing on
    /// `lightPagesTextLightness`: about #1B1B1B, Dark Reader's light-scheme text, short of pure
    /// black. Greys keep their order: body text near black, secondary grey a softer dark grey.
    public static let lightPagesTextLightness = 0.22
    public static let lightPagesTextThreshold = 0.5
    /// Borders and rules: dark ones turn into a grey that still shows on the light page (black
    /// becomes 0.90, a typical #30363d hairline 0.87); light ones stay.
    public static let lightPagesBorderLightness = 0.90
    public static let lightPagesBorderThreshold = 0.6
    /// A dark background this see-through or more is a scrim over a picture or the dimmer behind
    /// a dialog, not a surface: it stays dark. Lightened, a scrim would
    /// wash out the photo and the white caption on it.
    public static let lightPagesScrimAlpha = 0.75
    /// A page is dark for what it shows, not by design, and is left as made, when one video,
    /// canvas, embedded object or code editor covers this share of the screen (a player, a map, a
    /// game, a WebGL app, an editor with its own theme), or pictures show at
    /// `lightPagesPicturePoints` of the five points the checks look at (a photo viewer, a
    /// gallery). Four, not three: a hero across the Duo's inner screen covers the center and the
    /// top two points of an ordinary article (by area it filled over half of that screen, and
    /// Light was never offered there). One picture alone at those points is a viewer only on a
    /// page that doesn't scroll (under one and a half screens); a gallery shows three or more
    /// different pictures, or two on a page with a third picture of their size (within a
    /// tenth; an article can open on two illustrations, a gallery goes on in rows). A picture or player that shows
    /// nothing has no vote. The first `lightPagesContentRead` such elements are measured
    /// (layout reads only).
    public static let lightPagesContentShare = 1.0 / 3.0
    public static let lightPagesPicturePoints = 4
    public static let lightPagesContentRead = 300

    // MARK: Translate Page (docs/research/translate.md)

    /// Pages are translated on the device with Apple's Translation framework, never on a server:
    /// the page's text stays on the phone, and it works offline once a language is downloaded.
    public static let translationOnDevice = true
    /// "Translate Page" shows in the page menu only on a page in a language the user doesn't read
    /// (their preferred languages in iOS Settings); there is no setting for "always translate".
    /// Once a tab is translated, its next pages in the same language translate by themselves,
    /// until Show Original: someone reading a site in another language wants all of it.
    public static let translationFollowsTab = true
    /// A foreign page gets one quiet hint, once ever: a toast naming the page's language with a
    /// Translate button. After that, the page menu is the only way (no banners, ui-reference).
    public static let translateHintShownOnce = true
    /// Characters of the page's text the language check reads: enough for the recognizer to be
    /// sure (it is reliable from a few hundred), small enough to cost nothing per page.
    public static let translateSampleLength = 2_000
    /// The recognizer's answer is used at this confidence or more; below it the page's own
    /// `<html lang>` decides, and with neither the page isn't offered for translation.
    public static let translateDetectionConfidence = 0.6
    /// One request to the translator holds at most this many characters and text pieces: a
    /// screenful of text comes back in one or two answers, and the first lands quickly.
    public static let translateBatchCharacters = 1_500
    public static let translateBatchCount = 40
    /// Requests waiting on the translator at once: enough to keep it busy, few enough that text
    /// near the screen is never stuck behind text far below it.
    public static let translateBatchesInFlight = 2
    /// Text a translated page adds (infinite scroll, a chat, a live score) is translated in
    /// batches at most this many milliseconds apart, not once per change.
    public static let translateMutationDelay = 250
    /// Text is translated once it is within this distance of the screen (a CSS margin): one and a
    /// half screens ahead, so scrolling at reading speed never shows the original.
    public static let translateLookahead = "150%"

    // MARK: Print and Save as PDF (docs/research/print-pdf.md)

    /// Regions whose standard paper is US Letter (ISO 3166 codes); everywhere else gets A4. A
    /// saved PDF should print on the paper in the drawer, and nobody wants to pick a size.
    public static let letterPaperRegions: Set<String> = ["US", "CA", "MX", "PH", "CL", "CO", "VE", "GT", "CR", "PR"]
    /// Half an inch: what Safari and most printers leave, enough that no printer clips text.
    public static let exportMargin: Double = 36
    /// How long Print and Save as PDF wait for lazily loaded pictures before going ahead without
    /// the stragglers: long enough for a page's pictures on a normal connection, short enough
    /// that the sheet still feels immediate.
    public static let exportImageWait = Duration.milliseconds(800)
    /// A saved PDF's name is the page title cut to this many characters: long titles stay
    /// recognizable in Files without becoming a paragraph.
    public static let exportFileNameLength = 100
    /// A PDF longer than this many pages says "Saving as PDF…" while it is made: the first page
    /// waits for the page's process to lay out the whole document (about 0.3 s for 121 pages on
    /// the simulator), and a short document is done before a message could be read. About 20
    /// pages is where the whole export passes ~150 ms, the wait a person starts to notice.
    ///
    /// No delay before the cue: the page count is known about 10 ms in, before the long hold, and
    /// a timer could not fire during the hold anyway (it is on the main thread). The cue is
    /// committed to the screen before the hold instead, so it shows through it (`PageExport.pdf`).
    public static let exportProgressPages = 20

    // MARK: Cookie banners (docs/research/cookie-banners.md)

    /// Cookie consent banners are answered automatically, rejecting wherever the banner offers it,
    /// as DuckDuckGo and Brave do: nobody reads them, "reject" is what a privacy-first browser
    /// should say, and a banner covering the page is the opposite of "the page gets the screen". A
    /// site that breaks gets "Turn Off Cookie Banner Blocking" in Site Settings, remembered for it.
    public static let cookieBannersHandled = true
    /// How many times the engine looks for a banner on a page (autoconsent's default): banners
    /// that load late are still found, and a page without one stops costing anything after it.
    public static let cookieBannerDetectRetries = 20
    /// Known banners are hidden from the first frame while they are judged, so they never flash;
    /// after this many milliseconds a banner the engine could not answer shows again.
    public static let cookieBannerPrehideTimeout = 2_000
    /// A page is watched for signs of a consent manager until this many milliseconds after it
    /// loads; only then does the engine go into it. Consent managers load with the page or soon
    /// after, and the EasyList Cookie List still hides a banner that comes later.
    public static let cookieBannerWatchMilliseconds = 5_000
    /// A banner answered this many times on one site within `cookieBannerLoopWindow` (a page that
    /// reloads itself after each answer) means the answer doesn't stick: the site is left alone
    /// for the rest of the launch instead of reloading forever.
    public static let cookieBannerLoopLimit = 3
    public static let cookieBannerLoopWindow = Duration.seconds(60)

    // MARK: Address bar

    /// Suggestions older than this are useless while typing; give up and show what we have.
    public static let suggestionTimeout = Duration.milliseconds(1_000)
    /// When no cached answer fits a keystroke, the previous keystroke's engine rows stay this long
    /// while the new answer is on its way, so they change into the new rows in one step instead of
    /// leaving and coming back a moment later. Long enough for a warm connection's answer (about
    /// 90 ms), short enough that rows for the old text never linger where anyone reads them.
    public static let suggestionHoldWindow = Duration.milliseconds(120)
    /// Engine suggestions kept per keystroke: enough to choose from, few enough to scan at a glance.
    public static let maxSearchSuggestions = 6
    /// History and favorite rows per keystroke, so pages never push search suggestions off screen.
    public static let maxPageSuggestions = 4
    /// One typed character means a site ("g" for github.com), not a word in a page title, so
    /// shorter input matches only addresses that start with it.
    public static let minTitleSearchLength = 2
    /// Total rows in the suggestion list; fits above the keyboard on the Duo's outer screen.
    public static let maxAddressBarSuggestions = 8

    /// Recently visited pages the focused address bar shows before typing (Arc shows one, Safari
    /// a row of Frequently Visited). Four read at a glance and leave room for favorites, the page
    /// itself and a copied link above the keyboard on the Duo's outer screen.
    public static let focusRecentPages = 4
    /// How many of the newest visits `recentPages` reads to find that many distinct pages: enough
    /// for a few reloads and back-and-forth, bounded so the read stays an index scan.
    public static let recentPagesScan = 64
    /// Recently closed tabs the focused address bar offers to reopen: the last two batches, the
    /// ones people still remember closing.
    public static let focusClosedTabs = 2
    /// Unread Reading List pages the focused address bar offers: the two saved last, the ones
    /// still meant for "later today".
    public static let focusReadingList = 2
    /// How long the copy button in the address bar shows its check mark: long enough to read,
    /// short enough to copy again.
    public static let copiedConfirmation: TimeInterval = 1.2
    /// The open search sheet's top edge, as a share of the screen's height: Arc Search's place
    /// (127 of 678 pt), high enough for rows over the keyboard, low enough that the page above
    /// stays a place to tap back to (docs/research/arc-address-expand.md).
    public static let searchSheetTopShare = 0.187
    /// Under this height in points (a phone on its side) the search sheet starts right under the
    /// safe area: the keyboard takes more than half the screen there, and the rows need the rest.
    public static let searchSheetShortScreen = 560.0
    /// A drag released with the search sheet less open than this collapses it; more springs back.
    /// A little over a quarter of the way down: a deliberate pull, not a brush.
    public static let searchSheetCollapseProgress = 0.72
    /// A flick down this fast (points per second) collapses the search sheet from anywhere, and a
    /// flick up this fast keeps it: the tab cards' flick, so one hand speed means "throw" everywhere.
    public static let searchSheetFlickVelocity = 500.0
    /// Dictation in the search field stops after this long without a new word, as the keyboard's
    /// own dictation does: long enough for a breath, short enough that the field is not left
    /// listening.
    public static let dictationQuietEnd = Duration.seconds(2)
    /// A web address on the pasteboard is offered ("Open Copied Link") only this long after Plain
    /// first sees it, as Chrome does: an old copy is no longer an intention.
    public static let copiedLinkFreshness: TimeInterval = 10 * 60
    /// Private tabs never send what is typed to the search engine: a private tab should leave no
    /// trace anywhere, and Firefox makes the same call (`browser.search.suggest.enabled.private`
    /// is false). History and favorites still suggest, from the device only.
    public static let remoteSuggestionsInPrivateTabs = false
    /// Engine answers kept in memory, newest used first. Enough for the keystrokes of a few
    /// queries, so backspacing and retyping never wait on the network; small enough to ignore.
    public static let suggestionCacheSize = 64
    /// A cached answer older than this is asked for again: suggestions follow the news.
    public static let suggestionCacheLifetime = Duration.seconds(600)
    /// Focusing the address bar warms the connection to the suggestion host at most this often.
    /// iOS keeps an idle HTTP/2 connection for about a minute, so a shorter wait would only add
    /// requests, and a longer one would let the connection go cold between focuses.
    public static let suggestionPreconnectInterval = Duration.seconds(45)

    // MARK: History

    /// Frecency halves every 30 days: last month's habits still count, last year's fade out.
    public static let frecencyHalfLife: TimeInterval = 30 * 24 * 3600
    /// Visits are buffered and written in one transaction at most this often, so page loads never
    /// wait on the database and SQLite does one write instead of many.
    public static let historyFlushInterval = Duration.seconds(2)
    /// A buffer this full is written right away, so a burst of loads stays bounded.
    public static let historyFlushBatchSize = 64
    /// Visits the History screen loads at a time; more load as the list scrolls to the end. A few
    /// days of browsing for most people, and cheap to group and show.
    public static let historyPageSize = 300
    /// Pause after the last keystroke before History searches, so fast typing runs one query.
    public static let historySearchDelay = Duration.milliseconds(150)
    /// A visit to an address the user typed (or picked in the address bar) counts this many link
    /// clicks in frecency. Typing an address is intent; following a link is often incidental.
    /// Firefox weighs typed visits 20x a link, but its score also folds in bookmarks and visit
    /// counts; in Plain's plain decayed sum, 4x lets a site typed weekly outrank pages clicked
    /// through daily without letting one typed visit bury a month of habit.
    public static let typedVisitWeight: Double = 4
    /// Address-bar picks remembered per typed prefix decay by this factor every day, and a pick
    /// whose weight drops under `inputHistoryMinimumUse` is forgotten (about six months unused).
    /// Firefox's values for `moz_inputhistory`.
    public static let inputHistoryDailyDecay = 0.975
    public static let inputHistoryMinimumUse = 0.01
    /// Each new pick keeps this share of a page's earlier picks, then adds one (Firefox's
    /// update), so repeated picks approach 10 and a new habit overtakes an old one in a few picks.
    public static let inputHistoryPickRetention = 0.9
    /// Remembered picks offered per keystroke: the strongest becomes the top hit, and a second
    /// keeps a close runner-up in the list.
    public static let inputHistoryMatches = 2

    // MARK: Reading list (docs/research/bookmarks.md)

    /// No bookmark folders: Favorites are the one list of kept pages, History and the archive
    /// find the rest, and the reading list holds pages saved to read once. Folder use was never
    /// shown to be common, and Arc proved a browser works without bookmarks.
    public static let bookmarkFolders = false
    /// Saving for later keeps a reader copy of the article (Readability), as Chrome does, not a
    /// web archive: it is small, opens instantly in Plain's reader, and an article is what people
    /// save to read later. A page with no article is saved as its link only.
    public static let readingListKeepsReaderCopy = true
    /// A saved page opens live; when the network fails it (offline, the site gone or slow to
    /// answer), its saved copy opens in the reader on its own, with no setting or extra tap.
    public static let readingListOpensCopyWhenOffline = true
    /// Opening a page from the reading list marks it read, as in Safari and Chrome; a swipe
    /// marks it unread again.
    public static let readingListMarksReadOnOpen = true
    /// Reading speed for the "6 min" estimate: about 230 words a minute of about 5.5 characters
    /// with the space (adult silent reading, Brysbaert 2019).
    public static let readingCharactersPerMinute = 1_250
    /// Unread saved pages that match the typed text rank right after favorites in the address
    /// bar: the user saved them to come back to.
    public static let readingListRanksInSuggestions = true
    /// Rows the Reading List screen reads at most: years of saving for most people, and one cheap
    /// indexed read.
    public static let readingListLimit = 1_000

    // MARK: Storage maintenance

    /// Pages kept in history; the least frecent go first beyond this. Firefox's expiration
    /// targets a page cap derived from the device (tens of thousands to about 150k on desktop);
    /// 100k is the size the address bar's 16 ms p95 budget is tested on, so it holds for everyone.
    public static let historyMaxPlaces = 100_000
    /// Visits older than this are deleted. Safari's default is one year too, and with a 30-day
    /// frecency half-life a year-old visit weighs 1/4096 of a fresh one, so ranking never misses it.
    public static let historyMaxAge: TimeInterval = 365 * 24 * 3600
    /// Site icons not refreshed in this long belong to sites no longer visited; a visit fetches
    /// the icon again.
    public static let faviconMaxAge: TimeInterval = 90 * 24 * 3600
    /// A stored icon is fetched again on a visit once it is this old, so a site's new icon shows
    /// within two weeks and a site still visited never reaches `faviconMaxAge`.
    public static let faviconRefreshAge: TimeInterval = 14 * 24 * 3600
    /// A site that gave no icon is asked again after this long (kept in memory only, so also on
    /// the next launch).
    public static let faviconRetryAge: TimeInterval = 24 * 3600
    /// The side, in pixels, a tab's tile shows a site icon at: 20 pt at 3x. Icons are picked for
    /// it (`FaviconRules.ranked`) and decoded at exactly the size a view shows.
    public static let faviconPixelSize = 60
    /// Icons are stored no larger than this, as PNG: the largest tile (28 pt at 3x) with room to
    /// spare, a few kilobytes a site.
    public static let faviconStoredPixelSize = 96
    /// An icon download stops past this size: real icons are a few kilobytes, a multi-size .ico
    /// a few hundred.
    public static let faviconMaxBytes = 768 * 1024
    /// How many of a page's icons are tried before giving up (`/favicon.ico` is always the last).
    public static let faviconAttempts = 4
    /// An icon request gives up after this long; the tile keeps the site's letter.
    public static let faviconTimeout: TimeInterval = 8
    /// Decoded icons kept in memory: about 300 at 60 px. The rest decode again from the database,
    /// off the main thread.
    public static let faviconMemoryBytes = 4 * 1024 * 1024
    /// Private tabs' icons live in memory only, for this many sites at most.
    public static let faviconPrivateSites = 64
    /// Daily maintenance (pruning, FTS and SQLite `optimize`) runs at most this often.
    public static let maintenanceInterval: TimeInterval = 24 * 3600
    /// After a clear, compaction (VACUUM) waits this long, so Clear History and Data (history,
    /// then icons, then website data) compacts once at the end instead of after each step.
    public static let compactionDelay = Duration.milliseconds(500)
    /// Maintenance waits this long after launch, so it never competes with the first page load.
    public static let maintenanceLaunchDelay = Duration.seconds(20)
    /// A history this small moves into the frecency-ordered index inside its migration, at
    /// launch: a few tens of milliseconds off the main thread. A larger one moves in the
    /// background after launch, so opening the database never waits on it.
    public static let searchIndexInlineLimit = 2_000
    /// Pages moved into the frecency-ordered index per write when it happens in the background:
    /// each write stays short, so a visit or a tab change never waits long behind one.
    public static let searchIndexBatch = 500
    /// The address bar's walk for addresses that start with the typed text reads at most this
    /// many matches per row it wants (8 rows: 64 matches) before it reads those addresses from
    /// the address index instead. Real typing keeps nearly every match; only punctuation the
    /// full-text index ignores ("github.com/a-") makes it skip many.
    public static let addressWalkScan = 8
    /// A walk that fills its window reads at most this many more rows from its last row's
    /// frecency quantum (pages within about 0.06 s of visit time of each other), so a page a
    /// hair more frecent that reached the quantum later still makes the list. Past this many,
    /// the pages are as good as tied, and reading them all would grow with history.
    public static let quantumTailScan = 64

    // MARK: Tabs

    /// Tabs kept fully live besides the visible ones (plan, section 4, tab tiers).
    public static let extraLiveTabs = 3
    /// Tab thumbnails are this wide in points: a phone's switcher card (two-thirds of a 393 pt
    /// page), so the card shows them at their own size, never upscaled and blurred. Full-size
    /// snapshots cost 70+ MiB (research notes).
    public static let thumbnailWidth: Double = 260
    /// Panes per window: one, or two side by side on the Duo's inner screen. A third would leave
    /// each page narrower than the outer screen.
    public static let maxPanesPerWindow = 2
    /// Close actions Reopen Closed Tab can undo, newest first. Chrome keeps 25 entries
    /// (`TabRestoreService`); more is never reached by hand, fewer loses a Close All Tabs.
    public static let recentlyClosedLimit = 25
    /// A page's links and popups open right after it, after the tabs it already opened, so a
    /// reading session stays together (Chrome and Firefox do the same).
    public static let childTabsOpenNextToOpener = true
    /// Closing a tab another tab opened goes back to that opener when it is still open, so a
    /// quick look at a link returns where it started.
    public static let closingChildSelectsOpener = true
    /// New tabs without an opener go at the end of the list, like Safari, so the order reads as
    /// the order they were opened.
    public static let newTabsOpenAtEnd = true
    /// An untouched New Tab's way back (closing its field with nothing typed shows the page it was
    /// opened over) never crosses between regular and private: closing the search sheet must
    /// never change the mode (owner, 2026-11-28: "you could think you are in private mode and not
    /// be"). New Private Tab over a regular page, closed untouched, stays on the private start
    /// screen. docs/research/private-mode-edges.md.
    public static let newTabWayBackCrossesModes = false
    /// Pinned means kept: Close All Tabs leaves pinned tabs open.
    public static let closeAllKeepsPinnedTabs = true
    /// A closed private tab leaves no trace, not even in Reopen Closed Tab.
    public static let privateTabsSkipRecentlyClosed = true
    /// Tab changes are written this long after the last one, so a drag or a page's title changes
    /// cost one write. A crash loses at most this much; the app also writes on going to the
    /// background.
    public static let tabSaveDelay = Duration.milliseconds(500)
    /// A tab write that fails (disk full, a locked file) is tried this many times, a short pause
    /// apart, before it is dropped; later writes wait behind it so they never land first. Three
    /// rides out a passing lock without holding later saves for long.
    public static let tabWriteAttempts = 3
    public static let tabWriteRetryDelay = Duration.milliseconds(100)
    /// How long a tab stays in the archive before it clears itself, with its state file; the page
    /// stays in History. One archive that tidies itself, not a second place for stale tabs to
    /// learn (docs/decisions.md, "The archive clears itself after 30 days"). With the week
    /// default a tab is gone about five weeks after it was last opened, past Safari's longest
    /// Close Tabs choice (a month, and its tabs close outright); Arc's archive kept everything
    /// until it was cleared by hand, which is the pile this avoids.
    public static let archivedTabLifetime: TimeInterval = 30 * 24 * 3600
    /// The archive's safety net beside its 30 days: past this many tabs the oldest go, with their
    /// state files (a few KB each). Far more than 30 days of ordinary browsing, the size the
    /// archive search and the Archive screen are tested on, and what bounds every pruning pass.
    public static let archivedTabLimit = 1_000
    /// Archive search results shown per query: more than fits on screen, cheap to fetch.
    public static let archiveSearchLimit = 200

    // MARK: Profiles (docs/decisions.md, "Profiles, no tab groups")

    /// Profiles a person can have, Personal included. Each is a row in the switcher's menu and a
    /// website data store on the phone; six fit the menu on the Duo's outer screen without
    /// scrolling, and work, personal and a few side projects fit with room to spare.
    public static let maxProfiles = 6
    /// A profile's name is a menu row and the switcher's title: about two short words.
    public static let profileNameLimit = 24

    // MARK: Tab gallery

    /// Tab gallery width, in points, from which it shows the wide grid. Below it the gallery is
    /// a phone-sized card list; above it there is room for twice the columns.
    public static let tabGalleryWideWidth: Double = 640
    /// Tab gallery columns below and above `tabGalleryWideWidth`. Always even, so on the Duo's
    /// inner screen no card straddles the fold (docs/plan.md, section 6).
    public static let tabGalleryColumns = (narrow: 2, wide: 4)
    /// A grid card is never narrower than this, in points: smaller, a page is hard to recognise
    /// and a title shows a word or two (UX audit, 2026-11-27: four 217 pt columns on the Duo's
    /// inner screen read as a quarter of it each). Where the wide count would go under it, the
    /// grid keeps the narrow count: the inner screen gets two columns, one each side of the fold.
    public static let tabGalleryMinGridCardWidth: Double = 300
    /// A grid card's height over its width stays inside these bounds, whatever the page's shape
    /// (about 0.6 on the Duo's inner screen in landscape). Wider than 0.55 a card is a strip;
    /// taller than 1.1 a portrait grid fits only one row.
    public static let tabGalleryGridAspect = (min: 0.55, max: 1.1)
    /// A wide grid with this few tabs or fewer shows them as the narrow grid does, larger and
    /// centered: four small cards in the top left corner of a 13-inch screen read as a nearly
    /// empty page. Four is what the narrow grid's two rows hold, so nothing scrolls either way.
    public static let tabGallerySparseCount = 4
    /// The widest card of that sparse grid, in points: one and a half thumbnails
    /// (`thumbnailWidth`, captured at 3x), which a 2x screen still shows pixel for pixel, never
    /// upscaled and soft. A bound, so two cards do not grow to fill a 13-inch screen.
    public static let tabGallerySparseCardWidth: Double = 390
    /// Decoded card previews kept in memory, in bytes. 100 phone-size previews at 3x are about
    /// 60 MB; the cache evicts under pressure, and the rest decode again in about a frame each.
    public static let tabGalleryPreviewCacheBytes = 64 * 1024 * 1024

    // MARK: Duo layouts (docs/plan.md, section 6)

    /// The narrowest page side tabs may leave: a sidebar is docked only when the page beside it
    /// keeps at least this width, measured in layout after the sidebar and the system's bars, not
    /// on the window. Below it a phone-width page beside a sidebar reads as cramped, and sites
    /// switch to their mobile layout anyway.
    public static let sideTabsMinimumPageWidth: Double = 640
    /// The narrowest page the sidebar's rail may leave. Lower than `sideTabsMinimumPageWidth`, so
    /// the rail stays in the inner screen's portrait (669 pt: a 617 pt page beside it, still a
    /// desktop-width page) and Left or Right means the same thing in both orientations. Only the
    /// rail docks there; Expanded floats.
    public static let sidebarRailMinimumPageWidth: Double = 600
    /// A drag on the sidebar ticks once when the titles come in and once when they go: in past
    /// 0.6 of the way from the rail to the titled width (the titles are readable from about
    /// there, `SideTabMetrics.titleAlpha`), out under 0.4. The band between keeps a finger
    /// resting at the edge from ticking again and again.
    public static let sidebarTitlesTick: (on: Double, off: Double) = (0.6, 0.4)
    /// The narrowest lane the top bar keeps beside a floating expanded sidebar. With less (the
    /// inner screen's portrait would leave 409 pt, and the status corner takes more) the sidebar
    /// opens over the bar's leading end instead, as a drawer does, until a tab is picked.
    public static let topBarMinimumLane: Double = 520
    /// The sidebar's rail: site tiles only, one 44 pt target plus a 4 pt margin each side, close
    /// to Safari's vertical-tab strip. It is forced while a split shows or the screen is partly
    /// folded, where a wider sidebar would squeeze the pages.
    public static let sidebarRailWidth: Double = 52
    /// The expanded sidebar: favicon and title. Wide enough for about 25 characters of a title;
    /// where the page would drop under `sideTabsMinimumPageWidth` it floats over the page instead.
    public static let sidebarExpandedWidth: Double = 260
    /// The tab strip under the top bar (Tab Layout: Above): 30 pt tabs, Safari's compact tab
    /// height on iPad, with 2 pt above and below. Each tab still takes a 44 pt touch.
    public static let tabStripHeight: Double = 34
    /// Tabs in the strip share its width, as Safari's tab bar does, between these widths: at the
    /// narrowest about 14 characters of a title show, and past it the strip scrolls; the widest
    /// keeps two tabs from stretching across the whole screen.
    public static let tabStripItemWidth: (minimum: Double, maximum: Double) = (140, 280)
    /// A tab's width while the strip is narrower than its lane: the strip is as wide as its tabs
    /// (owner, on the Duo: "The whole bar should grow with the number of tabs it has"), so two
    /// tabs make a compact bar and each new tab widens it, to the full lane at five on the inner
    /// screen's landscape. About 18 characters of a title; past the lane the tabs narrow to the
    /// minimum above, then scroll.
    public static let tabStripRestingItemWidth: Double = 180
    /// Between the status items' bottom and the strip under them (owner, on the Duo: "The tabs
    /// bar should be below the status indicators; right now it's slightly under them"). The
    /// items' backing reaches about 6 pt below the region the system reports for them, so the
    /// 4 pt used between the row and the strip let the strip's edge slide under it.
    public static let tabStripStatusGap: Double = 10
    /// The glass panel behind the Duo outer screen's vertical bar: this far in from the page and
    /// the screen's edges, so it floats as a panel (Apple's sidebars) rather than a slab cut
    /// against the page (owner, 2026-11-28: "more like Apple glass, so the change from the page to
    /// it is less abrupt"). Small enough that the bar's own capsule keeps its room.
    public static let verticalBarPanelInset: Double = 6
    /// Its corners: concentric with the display's corners (UIKit's `.containerConcentric`, the
    /// display's radius less the inset, resolved per device), never under this. Owner, on the
    /// Duo, 2026-11-28: the fixed 28 pt corners were cut off by the screen's round corners, "only
    /// the corner area on the right side". The corners facing the page, far from any display
    /// corner, take this minimum.
    public static let verticalBarPanelRadius: Double = 28
    /// The most the panel's ends may move in from the top and bottom of the screen. A panel as
    /// narrow as the column can't round its outer corners to the display's radius less the inset
    /// (a corner is at most half the panel's width: 36 pt on the Duo's outer screen against 53),
    /// so its ends move in until the rounder corner sits inside the display's corner, the way
    /// the system's own capsule in that bar sits 24 pt above the bottom (Apple: "use a capsule
    /// with extra margin" near a phone's screen edge). At most 18 pt, which keeps 6 pt of glass
    /// below the system's capsule. On the Duo the gap at the corner is then about 5 pt against
    /// 6 along the edges.
    public static let verticalBarPanelEndInsetLimit: Double = 18
    /// The panel's shadow: lifts it off the paper so the page meets a raised glass edge rather
    /// than a flat change of colour, strongest over a dark page (design review). Blur radius, then
    /// opacity in light mode and in dark mode or a private tab, where a faint one vanishes.
    public static let verticalBarPanelShadow: (radius: Double, light: Double, dark: Double) = (10, 0.14, 0.45)
    /// The top bar on a wide screen (the Duo's inner screen, iPad-size windows): one row of 44 pt
    /// controls under the status bar, as Safari puts it there. The page gets the full width and
    /// height under it, and the bar shrinks to the address while reading.
    public static let topBarHeight: Double = 44
    /// The top bar's address pill at its widest: about Safari's address field there. Wider, an
    /// address reads as a sentence across the screen and the buttons drift from it.
    public static let topBarPillMaxWidth: Double = 560
    /// The top bar's address while reading, relative to its resting size: the pill's text
    /// (Body, 17 pt by default) shrinks into the collapsed band's host (13 pt, Footnote's size),
    /// about Safari's host on the Duo's inner screen (12 to 13 pt in the owner's recording). The
    /// host's font is the pill's times this, so the two match at every text size.
    public static let topBarCollapsedScale: Double = 13.0 / 17.0
    /// The collapsed top band's height under a status bar that spans the width (iPad-size windows,
    /// the simulator's window): the host's row. Safari's collapsed band on the inner screen is
    /// 45 pt with the status bar hidden, its host 23 pt high at 15 to 38 (owner's recording).
    public static let topBandHostRow: Double = 30
    /// The room Plain leaves for the status bar's time beside a camera the status items wrap, used
    /// only where the system reports the camera (an occlusion region inside the top safe area) but
    /// no corner-adaptive guide says how far the items reach. It is an allowance for the time's
    /// text, not a screen measurement: the camera's place still comes from the system. Calibrated
    /// on the owner's screenshot of the Duo's inner screen (landscape, 3x): the time "11:08"
    /// starts at x 831.7 pt, 53 pt before the camera (884.7), the battery ring wraps the camera
    /// (883–924) and the indicators above the time start further right (845.7). Plus 4 pt for a
    /// wider time ("10:58", "12:00": the 1s are the narrow digits). The top bar's trailing capsule
    /// then ends `statusItemsGap` (8 pt) before that: 12 pt before "11:08", at least
    /// 8 before any 12-hour time. Was 64 (with a 12 pt gap: 23 pt short of the clock, which the
    /// owner saw as the buttons stopping too far from the status items).
    public static let statusItemsReach: Double = 57
    /// How far inside the status items' own occlusion region their left edge is taken to be,
    /// where the region's margins don't say more. The region pads the items for interactive
    /// content: on the Duo's inner screen it starts at x 807 and the time at 831 (Device Hub's
    /// simulator, landscape, matching the owner's device screenshot). 24 less 4 pt for a wider
    /// time. Taking the region's edge itself left Tabs, Share and More 32 pt from the clock;
    /// treating the region as a camera (and reaching 64 pt past it, the build the owner tried)
    /// left them about 100 pt away, with the strip cut there too.
    public static let statusRegionPadding: Double = 20
    /// How far above the bottom of the status items' own region the top bar's row ends, where
    /// the region's margins don't place the items: they sit low in it (Duo inner screen: region
    /// 0–82, items 27–69), so a 44 pt row ending 12 pt above the bottom (26–70) is centered on
    /// them. Centered on the region instead, the row sat 7 pt above the clock (design review).
    public static let statusRegionBottomPadding: Double = 12
    /// How far past the safe area's top a status-zone region may end and still count as inside
    /// it: rounding, since the Duo's inner screen reports a safe area of 81 or 82 pt against a
    /// region ending at 82. Used where the corner is read and where the lanes skip its regions,
    /// so both agree.
    public static let statusZoneRounding: Double = 2
    /// The most the page's top may move down to clear an iPad window's controls in the phone's
    /// layout (`BrowserViewController.updateWindowControlsInset`): the controls are a 44 pt row
    /// at most, so anything past this is a reading gone wrong, not a corner to clear.
    public static let windowControlsInsetLimit: Double = 60
    /// Between the top bar's end (Tabs, Share and More) and the status items' left edge (the
    /// clock) on the Duo's inner screen: the glass sits snug beside them without touching, at the
    /// bar's own spacing (its capsules sit 6 pt from the address). Was 12 on top of a 64 pt
    /// reach past the status region, which left the capsule about 100 pt short of the clock on
    /// the device (owner: "spaced properly next to the status bar Wi-Fi and all the other
    /// indicators").
    public static let statusItemsGap: Double = 8
    /// The narrowest pane of a split: the narrowest current iPhone. Narrower panes get cramped
    /// mobile layouts, so the Duo's inner portrait (669 pt) shows one pane.
    public static let splitMinimumPaneWidth: Double = 375
    /// The side pane (Reader, Find, History next to the page) takes this share of the pages' width
    /// (docs/plan.md, section 6: about 30%): 285 pt in the Duo's inner landscape leaves the page
    /// 666 pt, still a desktop-width page.
    public static let sidePaneFraction: Double = 0.3
    /// The side pane's narrowest width: a history row's title and address, or a reader line of
    /// about 30 characters, still read at the system's text size. In the Duo's inner portrait
    /// (669 pt) 30% would be 200 pt, so it takes 250 and leaves the page 419, wider than the outer
    /// screen's 382.
    public static let sidePaneMinimumWidth: Double = 250
    /// Find in the side pane lists at most this many matches (the count says how many there are):
    /// past a few hundred a list stops helping, and each match keeps a DOM range in the page.
    public static let findResultLimit = 300
    /// Characters of context before a match in the side pane's Find (twice this after it): about
    /// a line of the pane either side, enough to tell matches apart.
    public static let findResultContext = 40
    /// Find in the side pane waits this long after a keystroke before it searches, so typing a
    /// word searches once, not per letter.
    public static let findDebounce: Duration = .milliseconds(150)
    /// Find in the side pane walks this many text nodes between pauses that hand the page's main
    /// thread back (a few milliseconds of walking on a phone), so a huge page keeps scrolling and a
    /// newer query stops the older one at the next pause.
    public static let findChunkNodes = 2000
    /// The edge swipe opens the side pane past this share of its width, as the sidebar's drag
    /// settles past a third: less is a touch that strayed in from the edge.
    public static let sidePaneOpenFraction = 1.0 / 3
    /// A swipe this fast (pt/s) opens the side pane however short it was; a swipe back half as
    /// fast cancels it. The sidebar's flick speed, so both edges feel the same.
    public static let sidePaneFlickVelocity = 500.0
    /// Past the pane's width the edge swipe moves it at this share of the finger's travel: it
    /// gives, so the end of the pane reads as an end.
    public static let sidePaneOverdragFactor = 0.25

    // MARK: The side pane's divider (docs/research/resizable-pane.md)

    /// The widths the divider rests at, as a share of the pages' width: Narrow (the opening width,
    /// `sidePaneFraction`), Half and Two Thirds, the thirds and the half that iPadOS, Android's
    /// split screen and Windows Snap all offer. A rest shows only where it leaves the page
    /// `sidePanePageMinimumWidth` and sits `sidePaneSnapSpacing` past the one before it, so the
    /// inner screen gets Narrow and Half and a wide iPad window all three. No free widths: the
    /// divider always rests where a page and a pane both read, and a width survives a rotation.
    public static let sidePaneHalfFraction = 0.5
    public static let sidePaneWideFraction = 2.0 / 3
    /// The narrowest page beside the pane: a split pane's minimum (the narrowest current iPhone).
    /// Narrower, pages get cramped mobile layouts, so the divider offers no rest there and a drag
    /// on toward the edge hands the screen to the pane.
    public static let sidePanePageMinimumWidth: Double = splitMinimumPaneWidth
    /// Two rests closer than this are one: a rest that moves the page by less than a thumb's
    /// width is not worth a stop.
    public static let sidePaneSnapSpacing: Double = 64
    /// Dragged until the pane is this share of its minimum width, letting go closes it; dragged
    /// until the page is this share of its minimum, the pane takes the whole width. AppKit's split
    /// view collapses a pane halfway between its minimum and zero, and so does Plain, both ways.
    public static let sidePaneDismissShare = 0.5
    /// A release faster than this (pt/s) goes on to the next rest in its direction, as Android's
    /// split screen does past 400 dp/s; slower, the divider settles on the rest nearest its
    /// projected stop. The edge swipe's flick speed, so the pane's two drags feel the same.
    public static let sidePaneDividerFlick = sidePaneFlickVelocity
    /// A release this fast (pt/s) past the last rest, moving outward, closes the pane or hands it
    /// the width without reaching the line (Android's 600 dp/s).
    public static let sidePaneDividerDismissFlick = 600.0
    /// How far ahead (seconds of the release velocity) a slow release is carried before the
    /// nearest rest is picked (WWDC18, "Designing Fluid Interfaces": the projected stop, not the
    /// finger): the sidebar's drag beside it projects the same 0.18 s, so both edges agree.
    public static let sidePaneProjection = 0.18
    /// A finger still for this long (seconds) before it lifts throws nothing: the divider settles on
    /// the nearest rest, however fast it last moved (UIKit's pan reports the last move's speed).
    public static let sidePaneReleaseStillness = 0.06
    /// The divider takes touches this wide, centered on the seam (Apple's 44 pt target; Android's
    /// split divider takes 48 dp). The seam itself stays a hairline.
    public static let sidePaneDividerTarget: Double = 44
    /// A drag on the divider starts after this much sideways travel, and only when it is more
    /// sideways than up or down, so a page or list scrolled near the seam still scrolls.
    public static let sidePaneDividerSlop: Double = 6
    /// The divider ticks when it passes a rest, not again until it has moved this far from it, so a
    /// finger resting on a rest never chatters.
    public static let sidePaneSnapTickHysteresis: Double = 4

    // MARK: Tab switching and toasts

    /// A bar swipe past the last tab shows a New Tab card; pulled this far, letting go opens a
    /// new tab (docs/plan.md, motion table). Far enough not to happen by accident.
    public static let newTabSwipeThreshold: Double = 80
    /// A swipe up from the address bar opens the gallery once it has covered this share of the
    /// screen's height, or at any speed upward past `galleryFlickSpeed` points per second.
    public static let gallerySwipeCommit: Double = 0.3
    public static let galleryFlickSpeed: Double = 600
    /// How fast a flick through the switcher's cascade slows down, per millisecond: the scroll
    /// view's own `.fast` (0.99; `.normal` is 0.998). A ~100 ms time constant: a medium flick
    /// moves one card, a hard one two or three, and the stack is still within about half a
    /// second, as in the iOS app switcher (frames: docs/research/motion-audit.md). `.normal`
    /// carried a medium flick three cards and then crawled for ~1.5 s, which read as fabricated
    /// (owner, 2026-11-28). A rate between the two (0.995) was tried first and measured exactly
    /// as `.normal`: UIKit honors only its two rates. The grid keeps `.normal`: its pages move
    /// one at a time and a short projection would fight that.
    public static let galleryCascadeDeceleration: Double = 0.99
    /// A short toast (Reopen Tab after a close, a finished download) stays this long: time to
    /// read a few words and reach the button, gone before it is in the way. The gallery's Reopen
    /// toast uses it too.
    public static let toastDuration = Duration.seconds(4)
    /// A bar gesture with nothing to do (a sideways swipe with one tab, a swipe up with nothing to
    /// switch to) moves the page at most this far, rubber-banded, then springs back with the
    /// "nothing there" haptic: enough to read as an answer to the finger, never as a page moving.
    public static let nothingThereBumpTravel: Double = 24
    /// The edge swipe back to a link-opened tab's opener commits past this share of the page's
    /// width, or at `openerSwipeFlickSpeed` points per second toward the edge: a third, like the
    /// side pane's edge swipe (`sidePaneOpenFraction`), so the screen's two edges feel the same;
    /// the flick speed is the gallery's.
    public static let openerSwipeCommit = 1.0 / 3
    public static let openerSwipeFlickSpeed = galleryFlickSpeed

    // MARK: Chrome while reading (docs/state-rules.md, "Chrome while reading")

    /// Page scroll that takes the bottom bar from expanded to the pill, 1:1 with the finger: about
    /// the pill's height plus the gap, so the bar shrinks as fast as the page moves under it.
    public static let chromeCollapseDistance: Double = 56
    /// Further downward travel past the pill, in one drag or several, before the bar hides: about
    /// five lines of body text more, so a reader who keeps going gets the whole screen and a short
    /// scroll to look something up keeps the pill.
    public static let chromeHideDistance: Double = 120
    /// Upward travel in one drag that brings a hidden bar back: a deliberate move, not a nudge to
    /// reread a line or a finger's jitter (Firefox uses 20 pt, Chrome 10 pt).
    public static let chromeRevealDistance: Double = 24
    /// An upward drag at least this fast (points per millisecond) brings it back sooner, after
    /// `chromeRevealMinimumTravel` points: a flick up means "show me the bar".
    public static let chromeRevealVelocity: Double = 0.3
    public static let chromeRevealMinimumTravel: Double = 8
    /// The collapsed pill's size against the expanded one: Safari's compact bar, small enough to
    /// get out of the reading, large enough that its host still reads.
    public static let compactPillScale: Double = 0.75
    /// A release faster than this (points per millisecond) picks the snap's direction (pill or
    /// expanded); slower, the bar settles toward the nearer rest. About a slow, deliberate flick.
    public static let chromeSnapClearVelocity: Double = 0.2
    /// The fastest the snap starts (progress per second): a hard flick still eases into place
    /// instead of slamming into the end.
    public static let chromeSnapMaxVelocity: Double = 8
    /// How close the pill and button bar glass come before they merge: under the 6 pt gap, so at
    /// rest they stay two shapes and only flow together while they pass each other in a collapse.
    public static let chromeGlassMergeSpacing: Double = 4
    /// Pull to refresh arms at this pull (docs/plan.md, motion table), with the selection haptic;
    /// it disarms `hapticThresholdHysteresis` back. Far enough not to happen while scrolling up to
    /// the top, short enough for one thumb movement.
    public static let pullToRefreshThreshold: Double = 80
    /// The paper glow under the floating controls' glass (`ChromeScrim`): softened over this many
    /// points at the glass edge, drawn this far inside it. Two design review rounds: any wider glow
    /// read as a cream halo joining the capsules over a colored page.
    public static let chromeGlowFeather: Double = 2
    public static let chromeGlowInset: Double = 1
    /// The glow's opacity, light and dark: at 82% body text still ghosted under the host, worst in
    /// the collapsed pill's smaller text (clarity audit 13); 92% leaves the glass its light and the
    /// page a hint, no words. Denser in dark mode, where light text under the dark ground showed
    /// through more than dark text on paper.
    public static let chromeGlowOpacity: (light: Double, dark: Double) = (0.92, 0.95)
    /// The progress bar moves on its own while the engine reports nothing, so a page waiting on
    /// its server never looks stuck, as Safari's does: checked every `interval` seconds, after the
    /// engine has been quiet `quiet` seconds, each step `step` of the way to `ceiling`. A third of
    /// the bar at most, eased, so real progress always has room.
    public static let progressCreep: (interval: Double, quiet: Double, ceiling: Double, step: Double) = (0.25, 0.5, 0.35, 0.12)
    /// Between the bar's lane and an active fold (book pose), on top of the lane's own 12 pt
    /// margin: shifted off the crease, the pill and toasts would otherwise keep a phone-width
    /// lane's 12 pt there, and the crease's slope makes the pill's end read as running into it.
    /// 24 pt in all, twice a lane's margin, so the pill clearly keeps to its own half.
    public static let chromeCreaseClearance: Double = 12

    // MARK: Frames

    /// The longest image address (UTF-16 units) an iframe sends with a press, so its link menu
    /// offers Save Image and Copy Image: any web address, and a small inline picture (64 KB). A
    /// larger `data:` picture would copy its bytes to the app on every finger down in the frame,
    /// so its menu has no image items.
    public static let subframeImageSourceLimit = 65_536
    /// The iframes Plain remembers per document, to run a script in the ones already loaded when
    /// a system switch changes: the most recent 32; past it the oldest go first (an ad-heavy page
    /// makes and drops dozens of frames, and a real page's own frames are a handful).
    public static let subframesKept = 32

    // MARK: Search sheet, find bar and tips

    /// The favorites strip fades its edge over this width where more favorites wait, so a cut tile
    /// reads as "scrolls": about half a tile, enough to see the cut without losing the tile.
    public static let favoritesEdgeFade: Double = 28
    /// UIKit tells no one when the system find bar closes, so while it is open Plain checks this
    /// often: under a quarter second reads as the bar coming back with the find bar's going, and
    /// one check is a property read.
    public static let findBarCloseCheck = Duration.milliseconds(250)
    /// The find bar rides in with the keyboard and can take a moment to show: the chrome stays
    /// hidden for it this long at most, then comes back if it never showed.
    public static let findBarShowWait = Duration.seconds(2)
    /// The tabs button's long-press tip shows once someone has opened the switcher by tapping Tabs
    /// this many times: they use the button, so the shortcut on it is worth a sentence. Once is
    /// too soon (a first look around); later, the habit is set. TipKit's event rule takes only a
    /// literal, so `TabsMenuTip.rules` repeats this number.
    public static let tabsTipOpens = 2
    /// The tip shows this many times at most: it teaches one gesture, and every item in that menu
    /// is also in More, so nobody is stuck without it.
    public static let tabsTipDisplays = 1
    /// The link preview beside or above the link menu: kept this far from the screen's edges and
    /// the menu, never shorter than this (less is a sliver, and the menu needs the room more), and
    /// never taller than this times its width (about a page's shape; Safari keeps its preview
    /// smaller than UIKit's default, which pushed the menu's last item off an iPhone's screen).
    public static let linkPreviewMargin: Double = 16
    public static let linkPreviewMinimumHeight: Double = 120
    public static let linkPreviewMaximumAspect: Double = 1.3

    // MARK: On-device AI (docs/research/browse-for-me.md)

    /// Summaries are written by Apple's on-device model only, never Private Cloud Compute or any
    /// server: the pages read stay on the phone. Where the model can't run, the entries are not
    /// there at all (docs/state-rules.md §4, §6), and they appear by themselves once it is ready.
    public static let summariesOnDeviceOnly = true
    /// While Apple's model is still downloading or preparing (`modelNotReady`, which Apple says
    /// resolves by itself), Plain looks again this often while it is on screen, besides each
    /// return to the app, so Browse for Me and Summarize Page appear soon after the model is
    /// ready. The check is one cheap read off the main thread.
    public static let aiNotReadyRecheck = Duration.seconds(30)
    /// A line saying a feature is off for Plain (a site's camera, microphone or location request
    /// while iOS has it off) shows once per site until the switch changes, in memory only
    /// (`SystemAccessNoticeMemory`): a site that asks on every page gets one line, and Plain keeps
    /// no record of which sites asked. Its button reads "Settings", short enough for the
    /// narrowest toast; the error page, which has room, says "Open Settings".
    public static let switchedOffToastButton = "Settings"
    /// Browse for Me reads this many results, as Arc Search does: enough points of view to
    /// cross-check, few enough to read in a few seconds and to fit the model's context.
    public static let browseSources = 5
    /// Results kept beyond those five: a page that fails or is too slow early is replaced by the
    /// next result while the time budget lasts.
    public static let browseCandidates = 8
    /// The results page gets this long to load and show its results before Plain tries the next
    /// one (DuckDuckGo's lite page) or gives up. Results pages answer in well under a second on a
    /// good connection; four seconds covers a slow one without a long wait on a broken engine.
    public static let browseResultsTimeout = Duration.seconds(4)
    /// The sources are read in parallel within this budget, from the results arriving. Whatever
    /// was read by then is summarized; slower pages are skipped, and the screen says so.
    public static let browseReadBudget = Duration.seconds(7)
    /// Past the budget with nothing read, Plain waits this much longer for the first page before
    /// saying none could be read.
    public static let browseFirstSourceGrace = Duration.seconds(3)
    /// No replacement for a skipped source starts this close to the end of the read budget: it
    /// would not finish in time, and would only cost a page load.
    public static let browseReplacementCutoff = Duration.seconds(1)
    /// A results page whose list comes from script and is still empty when its HTML has parsed
    /// gets this long more, until its load event, before Plain reads it again.
    public static let browseResultsScriptWait = Duration.seconds(2)
    /// How often a hidden page is asked whether its HTML has parsed. Each answer is immediate (no
    /// promise a navigation could leave hanging); 50 ms is under the time a parse takes.
    public static let hiddenPageReadyPoll = Duration.milliseconds(50)
    /// Links read from a results page at most: far more than the eight results kept, enough to
    /// get past ads and the engine's own links.
    public static let browseResultsLinksRead = 40
    /// Summarize Page reads the page's text within this time; a page that takes longer (a script
    /// stuck in WebKit) says it has no text instead of leaving "Writing…" up.
    public static let summaryPageReadTimeout = Duration.seconds(5)
    /// A source with less readable text than this (characters) is a page without an article:
    /// a login wall, a video, an app shell. It is skipped.
    public static let browseMinimumText = 400
    /// Text read from one page at most (characters), before fitting: bounds memory and the work of
    /// the fit, and is more than any page's share of the context.
    public static let summaryMaxPageText = 24_000
    /// Sites whose result pages hold no article text, or only behind a login: videos and social
    /// posts. Skipped, so a source slot goes to a page that can be read.
    public static let browseSkippedSites: [String] = [
        "youtube.com", "youtu.be", "tiktok.com", "instagram.com", "facebook.com", "x.com", "twitter.com",
        "pinterest.com", "linkedin.com", "maps.google.com",
    ]
    /// Source pages load with their JavaScript off: an article's text is in its HTML, the page's
    /// own scripts (ads, analytics, trackers) never run, nothing they would send leaves the phone,
    /// and each hidden page costs a fraction of the memory. Reader runs in its own world either
    /// way. A results page that may build its list with script (Bing) keeps it on.
    public static let browseSourcesWithoutJavaScript = true
    /// Tokens kept for the instructions, the answer's schema and a margin (measured: about 520
    /// for both with the schema in the prompt).
    public static let summaryReservedTokens = 700
    /// The answer's room in tokens: a title and up to four sections of up to four points, with
    /// citations, is about 600.
    public static let summaryResponseTokens = 800
    /// Characters per token for the first fit, before the model counts the real prompt: English
    /// runs about 4, other languages less; 3 leaves room for both.
    public static let summaryCharactersPerToken = 3.0
    /// A prompt the model counts over its room is cut to this share of the room it would need:
    /// a tenth below the count, since cutting at paragraph ends removes less than asked.
    public static let summaryRefitMargin = 0.9
    /// A result's title read from a results page at most (characters): a long headline, never a
    /// whole snippet.
    public static let browseResultTitleLength = 300
    /// Summarize Page on a page longer than the context: this share of the room goes to the
    /// page's opening, the rest to paragraphs spread over the remainder.
    public static let summaryOpeningShare = 0.6
    /// The summary screen redraws the streaming text at most this often: smooth to the eye at
    /// a fraction of the layout work of a redraw per token.
    public static let summaryRedrawInterval = Duration.milliseconds(66)
    /// Browse for Me and Summarize Page write nothing to disk: no history, no tab, no website
    /// data. Hidden pages load in a non-persistent store made for each run and dropped after it,
    /// for regular and private tabs alike, so the user's cookies and logins are never sent to
    /// pages they didn't choose to open.
    public static let summariesLeaveNoTrace = true

    // MARK: System integration (docs/research/system-integration.md)

    /// Spotlight gets favorites only. Favorites are pages the user chose to keep at hand, so
    /// finding them from the Home Screen is expected; history is everything they read, which
    /// nobody expects in system search (Safari keeps it out too), and Clear History would have
    /// to chase it. Private tabs reach nothing outside the app.
    public static let spotlightIndexesHistory = false
    /// The page on screen is offered to the user's other devices (Handoff), except in a private
    /// tab: a private page leaves no trace, on this phone or another.
    public static let handoffInPrivateTabs = false
    /// Search from Shortcuts, Siri and the widget uses the engine chosen in Settings, with no
    /// per-shortcut engine: one choice, made once.
    public static let intentsUseSettingsEngine = true
    /// The Spotlight and widget sync starts this long after launch, at background priority, so it
    /// never competes with the first frame or the first page load. Favorites rarely change; a
    /// few seconds late costs nothing.
    public static let systemSyncLaunchDelay = Duration.seconds(5)

    // MARK: Gestures and keys (docs/research/gestures.md)

    /// A long press on Back or Forward lists this many pages of the tab's history, nearest first,
    /// as Safari's does. More scrolls off a phone's menu and is never reached by hand.
    public static let historyMenuLimit = 15
    /// On a wide screen a pinch in on a page already at its smallest zoom opens the tab overview,
    /// as on Safari for iPad: the fingers must close to this share of their start. Less is
    /// WebKit's own zoom bounce, which a reader makes all the time.
    public static let pinchToOverviewScale = 0.7
    /// The trailing edge swipe on the Duo's inner screen goes forward while the page has somewhere
    /// forward, as every browser's does, and opens the side pane only where forward has nothing
    /// to do. Back's edge already works this way (the opener swipe takes over only without
    /// history), so each edge keeps one meaning: the page's own history first.
    public static let forwardSwipeBeforeSidePane = true
    /// A tab closed by hand can be undone the system's way too: shake, three-finger swipe or ⌘Z
    /// ("Undo Close Tab"), as in Safari. One step, the last close, as the Reopen toast.
    public static let undoReopensClosedTab = true
    /// Pull to refresh's arrow runs through the brand's colors as the pull nears the threshold,
    /// faster the closer it gets, then rests on Lagoon once armed. Two turns of the cycle over
    /// the full pull: enough to read as alive, not a strobe.
    public static let pullTintTurns = 2.0
    /// After an armed release the arrow spins until the page's load ends, at most this long (s):
    /// the progress bar in the pill carries a slow load from there.
    public static let pullSpinnerLongest = 1.5
    /// Opening or leaving the tab switcher, the cards later than the page's (on top of it in the
    /// cascade) stand aside past the full-size page's right edge by this much of a card's width:
    /// they and the page move on one spring, so the margin is what clears them off the page well
    /// before it is full size, with no sliver left at its edge for the spring's tail
    /// (docs/research/switcher-open-motion.md). With a third, no sliver shows in the 60 fps
    /// captures.
    public static let switcherStandAsideClearance: CGFloat = 1.0 / 3

    // MARK: B4: split panes (the focus cue)

    /// A split's focus cue: the pane that is not focused dims under a black veil at this alpha
    /// (owner, 2026-11-29: "just dim a little bit, too much will defeat the purpose of the
    /// feature"; Ghostty's unfocused split). 0.10 leaves a white page 90% of its brightness:
    /// seen at a glance beside the focused pane, and the page stays as readable as it was.
    public static let paneUnfocusedDim = 0.10
    /// The veil in dark mode. A dark page moves less under the same veil, so it is a step
    /// stronger, yet a site that stays white at night still keeps 86%.
    public static let paneUnfocusedDimDark = 0.14
    /// Under Increase Contrast or Reduce Transparency the veil is a clearer step (80%), and the
    /// focused pane also keeps a hairline in the accent (`PaneSlot`).
    public static let paneUnfocusedDimHighContrast = 0.20
    /// The focused pane's accent hairline under Increase Contrast or Reduce Transparency (pt): the
    /// thinnest line that reads on every display, since there it backs the dim up, not replaces it.
    public static let paneFocusHairline = 1.0
    /// A change of focus eases the veil from one pane to the other over this long (s). Short: it
    /// answers the tap, and the page tapped is already the one being read.
    public static let paneFocusFade = 0.15

    // MARK: Chat (docs/research/site-chat.md, section 6; docs/research/site-chat-api.md, "Keys")
    //
    // These rules are a filter for the obvious, not permission to publish: before a page thread
    // starts, the sheet shows the exact address that becomes public, and the user decides. They
    // lean to "site thread only", but not so far that articles and documentation lose their
    // threads. The site key is sent as soon as chat opens, so anything that could make it
    // private means no chat at all.

    /// A page key longer than this (UTF-8 bytes) gets no page thread, only the site's: the
    /// server's limit, and a key that long is a generated address, not a page people share.
    public static let chatMaxPathKeyBytes = 2_048
    /// An address longer than this (UTF-8 bytes) is not read past its host: site thread only. Four
    /// page keys' worth is past every address people share, and it bounds the work a hostile
    /// address can cost (about 1.8 ms off the main thread at the cap, M-series Mac, release).
    public static let chatMaxAddressBytes = 8_192
    /// Past `chatMaxAddressBytes`, the host is read only when the address's authority (between
    /// `//` and the path) is at most this long; otherwise no chat. A real host is at most 253
    /// bytes; the rest is room for a port. Longer means a hostile address.
    public static let chatMaxAuthorityBytes = 300
    /// Leading labels above a site's own host that serve the same pages: the mobile and AMP
    /// copies of an article share its thread. Only labels above the registrable domain or the
    /// hosted tenant are stripped, so `m.github.io` and `mobile.wordpress.com` stay sites of their own.
    public static let chatSameSiteHostLabels: Set<String> = ["www", "m", "mobile", "amp"]
    /// Hosts that show exactly the pages of another host under the same paths: one thread for a
    /// post however it was reached. Old and new Reddit are skins over the same threads; Twitter's
    /// addresses redirect to X's. Each target is a site's own host.
    public static let chatHostAliases: [String: String] = [
        "old.reddit.com": "reddit.com", "new.reddit.com": "reddit.com", "twitter.com": "x.com",
    ]
    /// Hosts the Public Suffix List does not split where each subdomain is its own site
    /// (`alice.substack.com`), plus Hacker News, which is a community of its own and not Y
    /// Combinator's site.
    public static let chatSubdomainSites: Set<String> = [
        "substack.com", "medium.com", "wordpress.com", "tumblr.com", "news.ycombinator.com",
    ]
    /// Labels directly above a hosted platform that are the platform's own host, not a tenant:
    /// `www.substack.com` is Substack. `m.` and `mobile.` there can be someone's blog.
    public static let chatPlatformOwnLabels: Set<String> = ["www"]
    /// Host endings that never name a public website: the machine itself, the local network,
    /// private DNS zones, the tailnet and the names reserved for testing (RFC 6761, RFC 8375).
    /// A thread there would publish the name of someone's own machine.
    public static let chatLocalHostSuffixes = ["localhost", "local", "lan", "internal", "home.arpa", "ts.net", "test", "invalid"]
    /// Hosts that tunnel to someone's own machine or serve a development workspace or preview
    /// under a machine-made name: the name itself is the way in, and sending it as a site key
    /// would publish it. No chat at all there.
    public static let chatTunnelHostSuffixes: Set<String> = [
        // Tunnels to a local server.
        "ngrok.io", "ngrok.app", "ngrok.dev", "ngrok-free.app", "ngrok-free.dev", "trycloudflare.com", "loca.lt",
        "localtunnel.me", "serveo.net", "localhost.run", "lhr.life", "devtunnels.ms",
        // Cloud workspaces and sandbox previews with generated names.
        "github.dev", "app.github.dev", "gitpod.io", "csb.app", "webcontainer.io", "replit.dev",
    ]
    /// Hosting platforms that serve production sites and generated previews under one suffix,
    /// with the text that marks a preview's tenant label: Vercel's `<app>-git-<branch>-<team>`
    /// and Netlify's `deploy-preview-<n>--<site>` name a branch or change, so no chat there.
    public static let chatPreviewTenantMarkers: [String: [String]] = ["vercel.app": ["-git-"], "netlify.app": ["--"]]
    /// Hosts (with their subdomains) and path prefixes whose pages are capability links: whoever
    /// has the address can open the document, file or meeting. Always the site's thread only,
    /// however ordinary the address looks. Small: the share links people most often paste.
    public static let chatShareLinkRoutes: [String: [String]] = [
        // Google Docs, Sheets, Slides, Forms and Drive files: every page is a document.
        "docs.google.com": ["/"], "drive.google.com": ["/"],
        // Dropbox shared files and folders, and its transfer links.
        "dropbox.com": ["/s/", "/scl/", "/sh/", "/t/", "/l/"],
        // OneDrive and SharePoint shares; 1drv.ms is OneDrive's short link.
        "onedrive.live.com": ["/"], "1drv.ms": ["/"], "sharepoint.com": ["/"],
        // iCloud: Drive, Photos and the iWork apps share by link.
        "icloud.com": ["/"],
        // Notion pages are private unless shared, and a shared page is a link.
        "notion.so": ["/"], "notion.site": ["/"],
        // Figma files, boards and prototypes (community pages stay public).
        "figma.com": ["/file/", "/design/", "/board/", "/proto/", "/slides/", "/deck/"],
        // Meetings: the link is the way in, often with its passcode.
        "zoom.us": ["/j/", "/s/", "/w/", "/my/", "/rec/"], "meet.google.com": ["/"],
        "teams.microsoft.com": ["/"], "teams.live.com": ["/"],
        // Box and WeTransfer downloads.
        "box.com": ["/s/"], "wetransfer.com": ["/downloads/"], "we.tl": ["/"],
        // Chat invitations: the link lets anyone join the server or group.
        "discord.gg": ["/"], "chat.whatsapp.com": ["/"],
    ]
    /// First path segments (lowercased, letters and digits only, after an optional locale such as
    /// `/en-US/`) of pages that belong to one person: signing in, accounts, mail, carts, payment,
    /// admin, and personal lists such as a feed or history. Only the first segment: deeper down
    /// these words are subjects (`/wiki/Password`, `/topics/auth/`), not routes.
    public static let chatPrivateFirstSegments: Set<String> = [
        "login", "logon", "signin", "signup", "register", "logout", "signout", "account", "accounts", "my",
        "myaccount", "me", "settings", "preferences", "inbox", "messages", "message", "mail",
        "checkout", "cart", "basket", "billing", "payment", "payments", "orders", "order", "admin",
        "administrator", "wpadmin", "wplogin", "dashboard", "auth", "oauth", "oauth2", "sso", "password",
        "passwordreset", "resetpassword", "forgotpassword", "reset", "2fa", "mfa", "twofactor", "callback",
        "feed", "history", "library", "notifications", "wishlist", "subscriptions", "saved", "favorites",
        "favourites", "bookmarks", "watchlist", "purchases", "wallet",
    ]
    /// Words that make a compound first segment private too (`reset-your-account-password`,
    /// `account-settings`, `signIn`), however many words it has.
    public static let chatPrivateFirstSegmentWords: Set<String> = [
        "login", "logon", "signin", "signup", "logout", "signout", "account", "accounts", "settings", "inbox",
        "checkout", "cart", "billing", "payment", "admin", "dashboard", "auth", "oauth", "sso", "password",
        "reset", "2fa", "mfa", "orders",
    ]
    /// First path segments of a share, invitation, download or confirmation route on any site:
    /// whatever follows is usually the capability (`/s/<id>`, `/invite/<code>`). Site only, even
    /// when what follows looks like words or a number. Matched whole, and as a word of three
    /// letters or more in a compound segment (`share-link`).
    public static let chatShareFirstSegments: Set<String> = [
        "share", "shared", "sharing", "s", "invite", "invitation", "invites", "join", "download", "downloads",
        "dl", "verify", "verification", "confirm", "confirmation", "unsubscribe", "magic", "magiclink",
        "activate", "activation", "claim", "redeem",
    ]
    /// The shortest word of a compound first segment matched against those lists: one- and
    /// two-letter words (`s`, `my`) would match too much inside ordinary slugs (`s-and-p-500`).
    public static let chatRouteWordMinLength = 3
    /// Sites where one of those first segments is a public section: Lobsters' stories live under `/s/`.
    public static let chatShareFirstSegmentExemptions: [String: Set<String>] = ["lobste.rs": ["s"]]
    /// Search results get the site's thread only: a results page is what one person typed, not a
    /// page others land on, and its address carries the query. Path segments that mean results,
    /// in any position.
    public static let chatSearchPathSegments: Set<String> = ["search", "results"]
    /// The query parameters that carry a typed search (compared lowercased, separators removed):
    /// `k` is Amazon's, `s` WordPress's and Amazon's. A site where one of them means something
    /// else lists it in `chatIgnoredParameters`.
    public static let chatSearchParameters: Set<String> = [
        "q", "query", "search", "searchquery", "k", "keyword", "keywords", "term", "s",
    ]
    /// Query and matrix parameter names that mean the address holds a secret: a sign-in code, a
    /// signed link, a key, a password reset, an invitation. Matched against the whole name with
    /// separators removed (`access_token` as `accesstoken`, `APIKey` as `apikey`) and against
    /// each word of it (`X-Amz-Signature`, `apiKey`, `sessionid` as `session` + `id`).
    public static let chatSecretParameterWords: Set<String> = [
        "token", "accesstoken", "idtoken", "refreshtoken", "code", "state", "sig", "signature", "key", "apikey",
        "auth", "authorization", "authkey", "session", "sessionid", "sid", "reset", "secret", "password",
        "passwd", "pwd", "pass", "passcode", "otp", "jwt", "bearer", "credential", "credentials", "nonce", "hmac",
        "invite", "invitecode", "ticket", "magic",
    ]
    /// Endings of a parameter name written as one word that mean a secret (`csrftoken`,
    /// `clientsecret`, `userpassword`).
    public static let chatSecretParameterEndings = ["token", "secret", "signature", "password", "apikey", "sessionid", "jwt"]
    /// Parameters that carry an ad click or campaign id, by name (lowercased) or prefix: tracking,
    /// not access to anything, and never part of a page key. Every other opaque value is treated
    /// as a secret.
    public static let chatTrackingParameters: Set<String> = [
        "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "yclid", "twclid", "ttclid", "igshid", "si",
        "mc_eid", "mc_cid", "_ga", "_gl", "ref_src", "ref_url", "ref",
    ]
    public static let chatTrackingParameterPrefixes = ["utm_"]
    /// Parameter names that name the page on most sites that identify pages by query: ids of
    /// posts, items, threads and topics (forums: phpBB's `t`, vBulletin's `p`, WordPress's `p`),
    /// wiki titles (MediaWiki's `title`, `page_id`), video ids (`v`). They stay in the page key,
    /// sorted, so `index.php?title=Earth` and `?title=Mars` are two pages. Short: every name here
    /// is kept on every site without its own entry below.
    public static let chatIdentityParameters: Set<String> = [
        "id", "p", "t", "v", "title", "article", "story", "item", "post", "thread", "topic", "tid", "pid", "page_id",
    ]
    /// Sites, or one route of a site (`host/path`, matched on the whole path before the host's
    /// own entry), whose page names are a different set of parameters: this list replaces
    /// `chatIdentityParameters` there. YouTube's watch page is its video `v` (its `t` is a start
    /// time); its playlist page is the playlist `list`. X has none.
    public static let chatSiteIdentityParameters: [String: Set<String>] = [
        "youtube.com/playlist": ["list"], "youtube.com": ["v"], "x.com": [], "news.ycombinator.com": ["id"],
        "play.google.com": ["id"],
    ]
    /// Parameters a site (or one of its routes, as above) uses for something public that is not
    /// the page's identity: not kept, not read as a search or a secret, not counted against a
    /// script-like page. On YouTube's watch page the playlist, position, start time and share
    /// ids are context for the video; X's share-source `s` and tracking `t`.
    public static let chatIgnoredParameters: [String: Set<String>] = [
        "youtube.com/playlist": ["index", "si", "pp", "feature"],
        "youtube.com": ["list", "index", "t", "si", "pp", "feature", "ab_channel", "start"],
        "x.com": ["s", "t"],
    ]
    /// Identity parameters whose values are public ids that look like tokens, per route, with
    /// the prefixes that mark the public kinds: YouTube playlists (`PL`), albums (`OL`) and
    /// uploads (`UU`). Their values skip the opaque-value check; other prefixes (`LL` liked,
    /// `WL` watch later) are personal and stay checked.
    public static let chatPublicIDParameters: [String: [String: [String]]] = [
        "youtube.com/playlist": ["list": ["PL", "OL", "UU"]],
    ]
    /// The longest public id `chatPublicIDParameters` accepts, in letters, digits, `-` and `_`:
    /// YouTube playlist ids are 18 to 34 characters.
    public static let chatPublicIDMaxLength = 64
    /// The last path segment of a script page whose identity is in its query (`viewtopic.php`,
    /// `index.aspx`), and `index.*` of any kind. Such a page with parameters beyond identity and
    /// tracking ones is site only: which of them name the page cannot be told.
    public static let chatScriptExtensions: Set<String> = ["php", "aspx", "asp", "jsp", "cgi", "do", "pl", "cfm"]
    /// Other addresses of one page, per site: `{name}` matches one path segment, `{name#}` one
    /// made of digits, and the first pattern that matches the whole path gives the page's own
    /// address. YouTube's embed, Shorts and live players show the watch page's video; a Reddit
    /// post with or without its title slug is one post, and a comment keeps its own id; an Amazon
    /// product is its ASIN whatever slug or referral segment surrounds it; a Stack Exchange
    /// question is its number without the slug, its short `/q/` link the same, and an answer is
    /// its own number (`/a/<id>`) in every form.
    public static let chatPageAliases: [String: [(pattern: String, page: String)]] = amazonAliases.merging(stackExchangeAliases) { $1 }.merging([
        "youtube.com": [
            ("/embed/{id}", "/watch?v={id}"), ("/shorts/{id}", "/watch?v={id}"), ("/live/{id}", "/watch?v={id}"),
        ],
        "reddit.com": [
            ("/r/{sub}/comments/{id}/comment/{comment}", "/r/{sub}/comments/{id}/comment/{comment}"),
            ("/r/{sub}/comments/{id}/{slug}/{comment}", "/r/{sub}/comments/{id}/comment/{comment}"),
            ("/r/{sub}/comments/{id}/{slug}", "/r/{sub}/comments/{id}"),
        ],
    ]) { $1 }
    private static let amazonAliases: [String: [(pattern: String, page: String)]] = Dictionary(
        uniqueKeysWithValues: ["amazon.com", "amazon.co.uk", "amazon.de", "amazon.fr", "amazon.ca", "amazon.co.jp", "amazon.in"].map { host in
            (host, [
                ("/{slug}/dp/{asin}", "/dp/{asin}"), ("/{slug}/dp/{asin}/{ref}", "/dp/{asin}"), ("/dp/{asin}/{ref}", "/dp/{asin}"),
                ("/gp/product/{asin}", "/dp/{asin}"), ("/gp/product/{asin}/{ref}", "/dp/{asin}"),
            ])
        }
    )
    private static let stackExchangeAliases: [String: [(pattern: String, page: String)]] = Dictionary(
        uniqueKeysWithValues: ["stackoverflow.com", "stackexchange.com", "superuser.com", "serverfault.com", "askubuntu.com", "mathoverflow.net"].map { host in
            (host, [
                ("/questions/{id#}/{slug}", "/questions/{id#}"), ("/questions/{id#}/{slug}/{answer#}", "/a/{answer#}"),
                ("/q/{id#}", "/questions/{id#}"), ("/q/{id#}/{user#}", "/questions/{id#}"), ("/a/{answer#}/{user#}", "/a/{answer#}"),
            ])
        }
    )
    /// Short-link hosts whose first path segment is a page id, and the address it stands for:
    /// one thread for a video however it was shared.
    public static let chatShortLinks: [String: String] = ["youtu.be": "https://www.youtube.com/watch?v="]
    /// The longest id a short link's path may hold to be rewritten: video ids are 11, so anything
    /// past this is not a short link's id and the address is keyed as it is.
    public static let chatShortLinkMaxIDLength = 64
    /// AMP caches that serve a copy of another site's article under a path prefix, by host (a key
    /// starting with `.` matches every host ending with it). After the prefix, `s/` means https.
    /// The article's own thread is the right one; the cache is only how it was reached. A site's
    /// own `/amp` path endings are left alone: `/topics/amp` is a page, and `rel=canonical` maps
    /// real AMP pages back.
    public static let chatAMPCaches: [String: String] = [
        "google.com": "/amp/", "www.google.com": "/amp/", ".cdn.ampproject.org": "/c/",
    ]

    // Opaque tokens. A path segment, host label or parameter value is judged on each run of a
    // token's characters (letters, digits, `-`, `_`, `.`, `~`, `+`, `=`, `/`) in it, so a stray
    // `!` does not hide a token. A run at least `chatSecretTokenLength` long is a token unless it
    // reads as a slug: separated parts that are word-like letters, numbers, a few short mixed parts
    // and at most one trailing id. UUIDs, hex and runs mixing letters and digits are tokens.
    // Accepted residual risk: a secret made of real words (`correct-horse-battery-staple`) or
    // shorter than the threshold passes, which the address shown before a page thread covers.

    /// The shortest run judged as a possible token: past YouTube (11), Amazon (10) and BBC (12) ids.
    public static let chatSecretTokenLength = 16
    /// The longest run of digits that still reads as a public id: post and status ids (X's are
    /// 19 digits) are numbers, not keys.
    public static let chatSlugNumberMaxDigits = 20
    /// Parts mixing letters and digits that a slug may hold when they are this short or shorter
    /// (`v2`, `mp3`, `h264`, `128GB`, `1080p`), and how many: model numbers and versions, not a
    /// token's groups.
    public static let chatSlugShortMixedLength = 6
    public static let chatSlugMaxShortMixed = 2
    /// The longest id (letters and digits mixed) a slug may end with after `chatSlugTrailingIDMinWords`
    /// words, as Medium's `my-post-title-3f9a8b7c6d5e` does.
    public static let chatSlugTrailingIDLength = 12
    /// The words (of `chatSlugMinWordLength` letters or more) a slug needs before a trailing id:
    /// one word and an id is the shape of a share link (`/doc/report-a1b2c3d4e5f6`).
    public static let chatSlugTrailingIDMinWords = 2
    /// A slug's letter part counts as a word that can excuse mixed parts (`128GB`, a trailing id)
    /// only from this length: one- to three-letter chunks are what a token split by hyphens
    /// leaves (`a3f9-bec-d2c8-efa`, `Qm-Zp-Rt`), so they never vouch for anything. A short
    /// chunk still counts toward a slug's word share when it has a vowel (`how-to-do-it`).
    public static let chatSlugMinWordLength = 4
    /// A run of hex digits (with a letter) at least this long is a token, word-like or not: no
    /// word is made of a to f alone past ten letters (`feedbacked`), and 64-bit ids are 16.
    public static let chatSecretHexLength = 16
    /// A host label that names the site is checked more strictly than a path segment, because
    /// a wrong answer is sent before any confirmation: from this length, hex with a digit or a
    /// part mixing letters and digits that no word vouches for makes it a token
    /// (`a3f9c0e1.github.io`, `a3f9-bec-d2c8-efa.github.io`), where `my-blog-2024` and
    /// `rust-lang` are names.
    public static let chatHostLabelTokenLength = 8
    /// The share of a slug's letters that must sit in word-like humps: an article title with an odd
    /// word (`strengths`) passes, random letters do not.
    public static let chatSlugWordShare = 0.6
    /// A word's humps (`encode`, `URI`, `Component`) average at least this many letters; random
    /// mixed case flips case every one or two (`QmZpRtWx`).
    public static let chatWordMinHumpLength = 3.0
    /// An all-capitals hump this short is an acronym (`URI`, `HTML`, `NASA`) and counts as a word.
    public static let chatAcronymMaxLength = 5
    /// Humps shorter than this count as words without the letter tests below.
    public static let chatWordMinCheckedLength = 4
    /// From this length a hump must also look like language over its whole length: enough vowels
    /// and few consonant pairs (`chatWordLongMinVowelShare`, `chatWordLongMaxConsonantPairs`).
    public static let chatWordLongLength = 8
    /// A hump of four letters or more has at least this share of vowels (`y` counts): `rhythm` has 0.17.
    public static let chatWordMinVowelShare = 0.15
    /// A long hump has at least this share of vowels: `urlsessionconfiguration` has 0.43, random
    /// letters about 0.23.
    public static let chatWordLongMinVowelShare = 0.25
    /// A long hump has at most this share of neighbouring consonant pairs: English about 0.3,
    /// random letters about 0.6.
    public static let chatWordLongMaxConsonantPairs = 0.5
    /// A word has no run of more consonants than this: English stops at five (`strengths`).
    public static let chatWordMaxConsonantRun = 5
    /// The letters counted as vowels by the word tests. `y` is one: `rhythm`, `my`, `by`.
    public static let chatWordVowels: Set<UInt8> = Set("aeiouy".utf8)
    /// A file extension dropped before a run is judged (`.html`, `.jpg`): at most this long.
    public static let chatFileExtensionMaxLength = 5
||||||| ebd90041

    // MARK: Chat network (docs/research/site-chat.md, docs/research/site-chat-api.md)

    /// The chat server's API base (contract: `https://<CHAT_HOST>/v1`). The host is not chosen
    /// yet, so this is a name under `.invalid`, which by RFC 2606 never resolves: a build made
    /// before the host is set fails closed, with no request leaving the phone.
    public static let chatBaseURL = URL(string: "https://chat.invalid/v1")!
    /// A chat read (the site's room, a page of messages, the live connection's handshake) gives up
    /// after this long and the sheet says so, with Try Again. Long enough for a cold connection on
    /// a slow cellular link plus the server waking a sleeping room; URLSession's own 60 s is far
    /// longer than anyone waits looking at an empty sheet.
    public static let chatRequestTimeout = Duration.seconds(10)
    /// A site's room is fresh for this long, so reopening the sheet shows it at once with no
    /// request. The server's own `Cache-Control: max-age=60` (contract), so the app never shows
    /// a room older than any cache in front of the server would.
    public static let chatRoomFreshness = Duration.seconds(60)
    /// Rooms kept in memory: the sites of the last few chats opened. A room is a few kilobytes,
    /// and the cache empties on a memory warning.
    public static let chatRoomCacheSize = 16
    /// Messages per page of a thread: the server's default and maximum (contract), a sheet or
    /// two of reading before "older" is needed.
    public static let chatPageSize = 50
    /// An open thread's live connection sends a protocol ping this often (contract), which keeps
    /// mobile networks and proxies from dropping an idle socket and finds a dead one.
    public static let chatPingInterval = Duration.seconds(30)
    /// After a dropped live connection the app waits these steps before each try, then the last
    /// one for every try after (contract: 1, 2, 5, 15, then every 30 s). Quick for a blip, gentle
    /// on the server and the battery when the network is gone for a while.
    public static let chatReconnectBackoff: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(15), .seconds(30)]
    /// Private tabs never reach the chat server: no row, no request, no cache (plan, section 5).
    /// The client refuses them as well, in case a caller forgets.
    public static let chatInPrivateTabs = false
    /// A live connection's ping gives up after this long without its pong, and the connection
    /// counts as dropped: a dead socket is found within one ping interval plus this, never later.
    public static let chatPingTimeout = Duration.seconds(10)
    /// The largest chat answer read (bytes). The contract's largest answer, a room with 50
    /// threads and 2,000 page hashes, or a page of 50 messages of 500 characters each written as
    /// JSON escapes, is under 400 KB; past this the download stops and the answer is unreadable.
    public static let chatMaxResponseBytes = 1_048_576
    /// The largest live frame read (bytes): one message of 500 characters as JSON escapes with
    /// its fields is under 8 KB. The socket refuses larger frames, which drops the connection.
    public static let chatMaxFrameBytes = 65_536
    /// Live events held for a screen that hasn't read them yet. A screen busy reloading falls this
    /// far behind at most; past it the waiting events are dropped and the screen is told to
    /// reload (`ChatLiveEvent.resync`), so nothing is lost silently and memory stays bounded.
    public static let chatLiveBufferSize = 256
    /// The contract's caps on a site's room: listed threads and page hashes. A room past either
    /// is not the contract's and is refused whole.
    public static let chatMaxListedThreads = 50
    public static let chatMaxPageHashes = 2_000
    /// The contract's longest message body, in Unicode scalars (`unicodeScalars.count`, as the
    /// server counts). A longer body is not the contract's and is refused.
    public static let chatMaxBodyScalars = 500
}
