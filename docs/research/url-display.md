# How browsers show the address at rest, and what Plain does

Owner, 2026-12-07: "in regular devices like the 14 pro the url gets truncated weird, see if you
have a more elegant way to make it fit, see what's out there and what people do in these scenarios
for something like a url string in a browser". This is the survey behind the answer
(docs/decisions.md, "The pill shows the site").

## What Plain takes from it

- **Everyone cuts the front, and no one may hide the registrable domain.** Chromium's rule: "elide
  labels starting from the front" and "ensure that at least the registrable domain can be shown".
  Mozilla treated the opposite as two vulnerabilities (CVE-2025-8041, CVE-2025-23109).
- **A narrow bar may show the registrable domain alone.** Chromium: "If in a space-constrained
  environment, it's acceptable to use registrable domain instead of the full origin." Safari shows
  "just the domain name" by default. Plain does this only when the whole host does not fit.
- **The registrable domain is the part to make stand out.** Firefox bolds it on Android and gives
  the subdomain a secondary colour on iOS; Chromium's guidelines suggest it. Plain dims the
  subdomain.
- **`www.` goes, unless it is the registrable domain itself** (Chromium's `StripWWW`). `m.` stays a
  subdomain: Chrome's address bar keeps it on every platform, and only Firefox iOS drops it.
- **No browser shrinks the font or cuts the middle of a host.** Plain does neither.
- **The cut mark is split:** Chrome iOS uses UIKit's leading ellipsis; Chrome Android, Firefox and
  Brave fade the edge. Plain keeps the ellipsis for the rare cut that is left (a site's own name
  longer than the whole pill, an IP address): on glass over a page a fade is easy to miss, and the
  mark must say that something is missing.
- **Private registries count** (`github.io`): Chromium is mixed here; for a display the safe
  reading is that `alice.github.io` is alice's site, not GitHub's.
- **No study shows a shorter address stops phishing by itself.** The firm rule is only that the
  registrable domain is never hidden, which is the rule Plain's fit is built on.

Not verified from a primary source, and left for a device check: what Safari on iOS does with a
host longer than its bar (which end, which mark), and Arc Search, Edge and Samsung Internet.

## The survey

Researched 2026-12-07. "At rest" means the address bar is not focused for editing.
"Registrable domain" means public suffix plus one label (eTLD+1), for example `bbc.co.uk`.
Each claim has its source next to it. "Not verified" means no primary source was found. Source-code claims were read from the main branch on the research date.

### 1. Safari (iOS and macOS)

Safari's interface is closed source, so most iOS details could not be confirmed from a primary source.

- macOS default shows only the domain. Apple's setting "Show full website address" is described as: "Have the Smart Search field show the full address of the website you're viewing instead of just the domain name." Example given: "www.apple.com/safari/ instead of apple.com". So the default drops `www.` and the path. https://support.apple.com/guide/safari/ibrw1075/mac
- The macOS setting is stored as `ShowFullURLInSmartSearchField` (per the CIS benchmark audit, which recommends turning it on). https://www.tenable.com/audits/items/CIS_Apple_macOS_10.15_Catalina_v3.0.0_L1.audit:7774f5bd8fc1217cf54d456a8d23952d
- iOS Safari shows only the domain and has no setting for the full address; tapping the field shows the full URL (secondary sources, 2014 to 2020). https://www.csoonline.com/article/547424/data-protection-safari-chrome-push-to-mask-urls.html and https://www.laptopmag.com/au/articles/safari-view-full-url
- "Not Secure": Apple documents that Safari shows "Not Secure" / "Website Not Secure" warnings for sites that are not encrypted. https://support.apple.com/102279
- Old iPhone Safari (2008) cut the middle of long URLs with an ellipsis in thumbnail and link-hover views, and the paper called the URL display "a fundamental flaw". See section 6. https://www.usenix.org/legacy/events/upsec08/tech/full_papers/niu/niu.pdf
- Not verified: whether iOS Safari shows the full host or only the registrable domain when a subdomain is present; which end it cuts when the host does not fit; ellipsis or fade; any difference between the iOS 15-18 bottom tab bar and the iOS 26 compact, bottom and top layouts. Needs a device test with a long-subdomain URL.
- Brave's iOS source has a comment implying Safari does not reorder a URL for right-to-left characters: "We must not flip the URL around based on RTL characters (Safari does not)." https://github.com/brave/brave-core/blob/master/ios/brave-ios/Sources/Brave/Frontend/Browser/Toolbars/UrlBar/DisplayURLLabel.swift

### 2. Chrome (Android and iOS)

Shared formatting, `LocationBarModelImpl::GetURLForDisplay`:
https://chromium.googlesource.com/chromium/src/+/main/components/omnibox/browser/location_bar_model_impl.cc

- All platforms add `kFormatUrlOmitHTTPS` and `kFormatUrlOmitTrivialSubdomains`. `https://` and `www.` are hidden at rest.
- iOS always adds `kFormatUrlTrimAfterHost`, so Chrome iOS shows the host only (full host with subdomains, minus `www.`), not just the registrable domain.
- Android keeps the path by default. It trims after the host only when `ShouldTrimDisplayUrlAfterHostName()` is true, which needs the `AndroidBottomBar` feature with its "show domain only" param plus the toolbar UI refactor flag (experimental). https://chromium.googlesource.com/chromium/src/+/main/chrome/browser/ui/android/toolbar/location_bar_model_android.cc
- `www.` is only removed when it is not part of the registrable domain, and never for hosts with no registrable domain: "we may be looking at an intranet or otherwise non-standard host. Leave those alone." This check uses `INCLUDE_PRIVATE_REGISTRIES`. https://chromium.googlesource.com/chromium/src/+/main/components/url_formatter/url_formatter.cc
- `m.` removal is a separate flag, `kFormatUrlOmitMobilePrefix` ("Omits the mobile prefix \"m\". Not in kFormatUrlOmitDefaults."). The location bar model does not set it on any platform. It is used by an iOS-only helper, `FormatUrlForDisplayOmitSchemePathTrivialSubdomainsAndMobilePrefix`, whose callers are lists (history, bookmarks, reading list), not the address bar. https://chromium.googlesource.com/chromium/src/+/main/components/url_formatter/url_formatter.h and https://chromium.googlesource.com/chromium/src/+/main/components/url_formatter/elide_url.cc

Chrome Android cut behaviour, `UrlBar.java`:
https://chromium.googlesource.com/chromium/src/+/main/chrome/browser/ui/android/omnibox/java/src/org/chromium/chrome/browser/omnibox/UrlBar.java

- The unfocused URL is scrolled, not truncated. `scrollToTLD()` ("Scrolls the omnibox text to bring the TLD into view") scrolls so the end of the origin, without the port, sits at the right edge. The start of a long host goes off the left side.
- The cut mark is a fade, not an ellipsis. Fading edges are on only when unfocused (`setHorizontalFadingEdgeEnabled(!focused)`). Left fade strength is 1 when scrolled (`getScrollX() > 0`), right fade strength is always 0.
- A newer flagged path adds a trailing ellipsis, but only after the origin: "The span never starts before the end of the origin."
- Right-to-left hosts are handled so "the end of the origin stays visible, matching the LTR behavior." The unfocused URL is always laid out as a left-to-right paragraph.
- Font: the text is scaled down only to fit the bar height (`enforceMaxTextHeight`), never to fit the width.

Chrome iOS cut behaviour, `location_bar_steady_view.mm`:
https://chromium.googlesource.com/chromium/src/+/main/ios/chrome/browser/location_bar/ui_bundled/location_bar_steady_view.mm

- The label uses `NSLineBreakByTruncatingHead` with `NSWritingDirectionLeftToRight`. The front of the host is cut (UIKit head truncation, which draws a leading ellipsis). Tail truncation is used only for placeholder text or when the caller asks for `clipTail`.

Simplified domain experiment:

- Announced 2020-08-12 for Chrome 86 on desktop: "An experiment in Chrome 86 shows the domain name by default and full URL on hover". Flags: `#omnibox-ui-reveal-steady-state-url-path-query-and-ref-on-hover`, `#omnibox-ui-sometimes-elide-to-registrable-domain`. Opt out through "Always show full URLs" in the context menu. https://blog.chromium.org/2020/08/helping-people-spot-spoofs-url.html
- Deleted 2021-06-07 by Emily Stark: "This experiment didn't move relevant security metrics, so we're not going to launch it." (Bug 1090393) https://chromium.googlesource.com/chromium/src/+/180e57971

### 3. Chromium "Guidelines for URL Display"

Source: https://chromium.googlesource.com/chromium/src/+/main/docs/security/url_display_guidelines/url_display_guidelines.md

- What matters: "Usually, the security context that the user cares about is the registrable domain of the top-level page's URL's origin".
- Subdomains can spoof: subdomain, userinfo, path, query and fragment "are completely under the control of the website and may be crafted in an attempt to spoof the user by misrepresenting the registrable domain."
- Show the origin, not the URL: "Where possible, avoid displaying URLs, especially when the user is likely to be making a trust decision. Instead, display only the origin."
- Narrow space: "If in a space-constrained environment, it's acceptable to use registrable domain instead of the full origin."
- Scheme: "Do not display the scheme if it will always be https://." For other schemes, "prefer to show a security indicator icon (dangerous triangle icon + \"Not Secure\" string on http://) rather than the scheme itself."
- Trivial subdomains: "In Chrome, we often remove subdomains \"www\" and \"m\" as a special case to simplify the origin, except when they are part of the registrable domain."
- Which end to cut: "When the full hostname cannot be displayed, elide labels starting from the front."
- Never lose the registrable domain: "Ensure that at least the registrable domain can be shown, to avoid showing ...paypal.com when loading https://not-really-paypal.com."
- Cutting the end of a full URL is fine: "Origin information appears at the start of the URL, so truncating the end is typically harmless."
- Highlighting: "consider highlighting only the registrable domain component". The doc notes Chrome's omnibox does not do this.
- Bidirectional text: the front "may not appear at the left". "Ensure that URLs are sanitized to prevent abuse by Right-to-Left override characters." Wrap the URL in U+202A ... U+202C "so that it is forced to appear in a LTR paragraph."
- IDN: Chrome follows rules that decide whether a name "is shown in Unicode characters or degrades to show the ASCII Punycode string". Policy doc: https://chromium.googlesource.com/chromium/src/+/main/docs/idn.md
- IP hosts: "IPv4 literals should be converted to canonical form for display." IPv6 literals also. Do not be "fooled by undotted IP literals."
- Intranet hosts: the doc only defines a "plain hostname" ("an unqualified, single-label hostname like \"payroll\""). It gives no display rule for them.
- Font: pick one with "Visual distinctiveness for visually-similar characters". A missing glyph can render blank and enable spoofing.
- Private registries (PSL PRIVATE section, for example `github.io`): the doc does not say whether they count. Chromium code is mixed. `SplitHost`, used by `ElideHost`, uses `EXCLUDE_PRIVATE_REGISTRIES` (ICANN section only); `StripWWW` uses `INCLUDE_PRIVATE_REGISTRIES`. https://chromium.googlesource.com/chromium/src/+/main/components/url_formatter/elide_url.cc
- Desktop helper `ElideHost`: "The function will never elide past the TLD+1 point, but after that, will leading-elide the domain name to fit the width." Example: `http://sub.domain.com` becomes `...domain.com`. https://chromium.googlesource.com/chromium/src/+/main/components/url_formatter/elide_url.h

### 4. Firefox

Desktop:

- `browser.urlbar.formatting.enabled` (default true): "Applies URL highlighting and other styling to the text in the urlbar input field. This should usually be enabled for security reasons." `browser.urlbar.trimURLs` (default true): "Clean-up URLs when showing them in the Address Bar." https://firefox-source-docs.mozilla.org/browser/urlbar/preferences.html
- Bug 1986161 "Add domain alignment" (fixed in 153): "The feature consists of scrolling the urlbar to the end of the hostname if it doesn't fit on the screen." Shipped behind a pref; pref name not verified. https://bugzilla.mozilla.org/show_bug.cgi?id=1986161
- Not verified from a primary source: the exact colours used to dim non-domain parts.

Android (Fenix):

- 2024: the toolbar redesign briefly showed only the domain (bug 1891525 "Update the url in the toolbar to remove sub directories"). Users filed bug 1907373 and Firefox 130 fixed it with "Add back subdomain and subdirectories to the address bar URL." https://bugzilla.mozilla.org/show_bug.cgi?id=1907373
- 2025: bug 1812898 "Domain highlighting and alignment", fixed in Firefox 141. Problem: "long subdomains can push the base domain off the screen." Release note: "We enabled domain highlighting in the URL bar". https://bugzilla.mozilla.org/show_bug.cgi?id=1812898
- CVE-2025-8041, fixed in 141: "In the address bar, Firefox for Android truncated the display of URLs from the end instead of prioritizing the origin." https://www.mozilla.org/en-US/security/advisories/mfsa2025-56/
- Current code: the display URL strips `http(s)://`, a leading `www.` and the trailing slash (`URLStringUtils.toDisplayUrl`). The path stays. https://github.com/mozilla-firefox/firefox/blob/main/mobile/android/android-components/components/support/utils/src/main/java/mozilla/components/support/ktx/util/URLStringUtils.kt
- The registrable domain is found with the Public Suffix List and marked (`applyRegistrableDomainSpan`), then shown bold while the rest is faded. The view scrolls so the end of the registrable domain plus one character is visible. Overflow is marked with a 20 px gradient fade on the overflowing sides, no ellipsis. An LTR mark forces left-to-right order. https://github.com/mozilla-firefox/firefox/blob/main/mobile/android/android-components/components/compose/browser-toolbar/src/main/java/mozilla/components/compose/browser/toolbar/ui/HighlightedDomainUrl.kt
- The toolbar component also offers a domain-only style, `RenderStyle.RegistrableDomain`: "Display only the eTLD+1 (direct subdomain of the public suffix), uncolored." A Custom Tab report (bug 1984370) says only the registrable domain is shown there. https://github.com/mozilla-firefox/firefox/blob/main/mobile/android/android-components/components/feature/toolbar/src/main/java/mozilla/components/feature/toolbar/ToolbarFeature.kt and https://bugzilla.mozilla.org/show_bug.cgi?id=1984370

iOS:

- At rest it shows the host only, no path. It removes a leading `www.`, `mobile.` or `m.` (regex `^(www|mobile|m)\.`). https://github.com/mozilla-mobile/firefox-ios/blob/main/BrowserKit/Sources/Common/Extensions/URLExtension.swift
- Subdomain labels get a secondary colour and the rest a primary colour. Long hosts use `.byTruncatingHead` plus a 40 pt gradient at the leading edge. Search terms truncate at the tail. https://github.com/mozilla-mobile/firefox-ios/blob/main/BrowserKit/Sources/ToolbarKit/AddressToolbar/LocationView/LocationView.swift
- This came from CVE-2025-23109, "Address bar spoofing on iOS using long hostnames" (bug 1419275, Firefox iOS 134, new toolbar). https://bugzilla.mozilla.org/show_bug.cgi?id=1419275
- Users noticed the host-only display around the iOS 26 release and asked for a setting. https://support.mozilla.org/en-US/questions/1543082

### 5. Other browsers

- DuckDuckGo iOS: setting "Show Full Site Address", default off (`defaultValue: false`). At rest it shows "URL's host without `www` component" (full host, subdomains kept). Search pages show the query instead. https://github.com/duckduckgo/apple-browsers/blob/main/iOS/DuckDuckGo/OmniBar/AddressDisplayHelper.swift and https://github.com/duckduckgo/apple-browsers/blob/main/iOS/DuckDuckGo/Application/AppUserDefaults.swift
- DuckDuckGo Android: same setting name (`settingsShowFullUrlTitle`, in Appearance). When off it shows `baseHost`. Cut end and cut mark not verified. https://github.com/duckduckgo/Android/blob/main/app/src/main/java/com/duckduckgo/app/browser/AddressDisplayHelper.kt
- Brave iOS: formats the origin with Chromium's formatter and flags `.omitDefaults, .trimAfterHost, .omitHTTPS, .omitTrivialSubdomains`. Result: host only, `www.` dropped, subdomains kept. Overflow: the label uses `.byClipping`, draws the text right-aligned ("show right aligned and truncate left") and puts a 20 pt gradient fade on the clipped side. No ellipsis. Mixed-direction hosts are forced left-to-right so the clip lands on the subdomain. https://github.com/brave/brave-core/blob/master/ios/brave-ios/Sources/Brave/Frontend/Browser/Toolbars/UrlBar/TabLocationView.swift and https://github.com/brave/brave-core/blob/master/ios/brave-ios/Sources/Brave/Frontend/Browser/Toolbars/UrlBar/DisplayURLLabel.swift
- Brave Android: not verified (Chromium based; a full-URL setting was not confirmed).
- Arc Search iOS: the collapsed bar shows no address at all, only buttons; the address appears after a tap (MacStories review). Whether it shows a title or a host there: not verified. https://www.macstories.net/reviews/arc-search-for-iphone/
- Microsoft Edge mobile: not verified. Only desktop reports were found (Canary once tested domain-only, then reverted). https://www.ghacks.net/?p=163239
- Samsung Internet: not verified for mobile. Samsung documents a "show full URLs in address bar" policy for its Chromium desktop build. https://developer.samsung.com/browser/policy/show-full-urls-in-address-bar.html

### 6. Font shrinking and middle truncation

- No browser checked shrinks the font to fit a long host. Chrome Android scales only for bar height. Chrome iOS, Firefox iOS and DuckDuckGo iOS have no `adjustsFontSizeToFitWidth` on the URL view. Brave iOS uses it (minimum scale 0.5) only on the placeholder label. (Source files as in sections 2, 4, 5.)
- No current browser checked cuts the middle of a host. All verified ones cut or scroll away the front.
- Cutting anywhere that hides the registrable domain is the known attack. Chromium: elide "starting from the front" and keep "at least the registrable domain". Mozilla treated end truncation as a vulnerability (CVE-2025-8041, CVE-2025-23109).
- Middle cut specifically: the 2008 iPhish study found old iPhone Safari replaced "a substantial middle portion of the URL" with an ellipsis "with no way to expand the truncated portion", and showed that a legitimate name used as a long subdomain hides the real domain. https://www.usenix.org/legacy/events/upsec08/tech/full_papers/niu/niu.pdf
- Font choice still matters for lookalike characters (Chromium guidelines, "Display Font").

### 7. Public Suffix List (PSL)

- Definition: "A public suffix is a set of DNS names or wildcards concatenated with dots. It represents the part of a domain name which is not under the control of the individual registrant." https://publicsuffix.org/list/
- Licence: MPL 2.0. The file header says "This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0." It carries no "Incompatible With Secondary Licenses" notice. https://publicsuffix.org/list/public_suffix_list.dat
- Two sections. ICANN entries "are those delegated by ICANN or part of the IANA root zone database". "PRIVATE domains are amendments submitted by the domain holder" (for example `github.io`). https://github.com/publicsuffix/list/wiki/Format
- Rules: a wildcard `*` "matches any valid sequence of characters in a hostname part". "An exclamation mark (!) at the start of a rule marks an exception to a previous wildcard rule."
- Algorithm: "If no rules match, the prevailing rule is \"*\"". "If more than one rule matches, the prevailing rule is the one which is an exception rule." Otherwise "the prevailing rule is the one with the most labels." "The registered or registrable domain is the public suffix plus one additional label."
- Size, measured from the file dated 2026-12-07: about 350 KB, 10,563 rules (6,953 ICANN, 3,610 PRIVATE), 326 wildcard rules, 8 exception rules.
- Browser use: Chromium defines the registrable domain through the PSL (section 3). Firefox Android and iOS call a PSL lookup for the toolbar (section 4).

Shipping the PSL inside an AGPL-3.0-only app:

- MPL 2.0 section 1.7: a Larger Work "means a work that combines Covered Software with other material, in a separate file or files, that is not Covered Software." Section 3.3: "You may create and distribute a Larger Work under terms of Your choice", provided the MPL is still followed for the covered file. So an unmodified PSL file can ship inside an app under other terms; the file stays MPL and its notice must stay. https://www.mozilla.org/en-US/MPL/2.0/
- MPL 2.0 section 1.12 lists the "GNU Affero General Public License, Version 3.0" as a Secondary License. Section 3.3 lets the covered file also be distributed under it unless the file is marked Incompatible With Secondary Licenses. The PSL is not so marked.
- FSF licence list, MPL 2.0 entry: "Section 3.3 provides indirect compatibility between this license and the GNU GPL version 2.0", the GNU LGPL 2.1, "the GNU AGPL version 3, and all later versions of those licenses." https://www.gnu.org/licenses/license-list.html#MPL-2.0
- Practical duties: keep the MPL header in the file, say that the file is under MPL 2.0, and say where its source is. This is a reading of the licence text, not legal advice.

### 8. Research on URL display and phishing

- Reynolds et al., CHI 2020, "Measuring Identity Confusion with Uniform Resource Locators": users were confident but identified "an average of 58% of URLs in our sample set". Only the fully qualified domain name gives unfalsifiable identity. https://research.google/pubs/measuring-identity-confusion-with-uniform-resource-locators/
- Chrome security team, 2020: "In one study, more than 60% of users were fooled when a misleading brand name appeared in a URL's path." https://blog.chromium.org/2020/08/helping-people-spot-spoofs-url.html
- Thompson et al., USENIX Security 2019, "The Web's Identity Crisis": across 14 identity-indicator variants, including URL formatting, no intervention significantly changed users' understanding of the identity of login pages. Removing the EV indicator left most behaviour metrics unchanged. https://www.usenix.org/conference/usenixsecurity19/presentation/thompson
- Chrome's 2020-2021 field experiment with registrable-domain-only display "didn't move relevant security metrics" and was removed. https://chromium.googlesource.com/chromium/src/+/180e57971
- Niu, Hsu, Chen, UPSEC 2008, "iPhish": truncated URLs on phones make long-subdomain phishing easy. https://www.usenix.org/legacy/events/upsec08/tech/full_papers/niu/niu.pdf
- Takeaway: shortening to the host or registrable domain removes spoofable parts, but no study shows it stops phishing by itself. The firm rule is that the registrable domain must never be hidden.

### Summary table

| Browser | Shows at rest | `www.` dropped | Subdomains | Cut end | Cut mark |
|---|---|---|---|---|---|
| Safari macOS | Domain only (setting for full address) | Yes | Not verified | Not verified | Not verified |
| Safari iOS | Domain only (secondary sources) | Not verified | Not verified | Not verified | Not verified |
| Chrome Android | URL without `https://`, path kept (host-only mode is experimental) | Yes | Kept | Front scrolls off the left | Fade on left; flagged trailing ellipsis after origin |
| Chrome iOS | Host only | Yes | Kept | Front (head truncation) | Leading ellipsis (UIKit) |
| Firefox desktop | Full URL, domain highlighted | Not verified | Kept | Scrolls to end of hostname (153, behind pref) | Not verified |
| Firefox Android | URL without scheme, path kept, registrable domain bold | Yes | Kept, faded | Scrolls to end of registrable domain | Gradient fade |
| Firefox iOS | Host only | Yes, also `m.` and `mobile.` | Kept, secondary colour | Front | Head truncation plus leading gradient |
| DuckDuckGo iOS | Host only (setting for full address, default off) | Yes | Kept | Not verified | Not verified |
| DuckDuckGo Android | Base host (same setting) | Not verified | Not verified | Not verified | Not verified |
| Brave iOS | Host only | Yes | Kept | Front (right-aligned clip) | Gradient fade |
| Arc Search iOS | Nothing while collapsed | Not verified | Not verified | Not verified | Not verified |
| Edge mobile | Not verified | Not verified | Not verified | Not verified | Not verified |
| Samsung Internet | Not verified | Not verified | Not verified | Not verified | Not verified |
