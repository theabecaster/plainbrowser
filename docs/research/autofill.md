# AutoFill: addresses and cards (2026-12-07)

What iOS 27 gives a `WKWebView` browser for filling forms, what other browsers do, and what Plain
builds. **SDK** means read in the iOS 27.2 SDK headers on a test Mac. **Source** means read in the
project's public source. **Reported** means a forum or press report, not Apple documentation.
The design is in docs/decisions.md, "AutoFill".

## Bottom line

- **Cards: the system gives a third-party browser nothing.** WebKit maps no `cc-*` token to a
  text content type, and no public API returns Safari's, iCloud Keychain's or Wallet's cards. So
  Plain keeps its own cards, in the Keychain behind Face ID.
- **Contact details: the system gets the hint for free.** WebKit maps the contact tokens to
  `UITextContentType`, so the keyboard can suggest one value for one field. It never fills a whole
  form in a third-party browser. Plain fills the form, and leaves the keyboard's own suggestions
  alone.
- **Two new public WebKit APIs (iOS 27.0) are made for this** and Plain uses the first:
  `WKContentWorld.Configuration` with `autofillScriptingEnabled` and
  `allowAccessingClosedShadowRoots`, and `WKNavigationDelegate.webView(_:willSubmitForm:submissionHandler:)`.
- **No blocker.**

## 1. What iOS gives a WKWebView browser

| What | Answer | Source |
|---|---|---|
| Contact hints on web fields | WebKit sets the focused field's `textContentType` from its `autocomplete` token: `name`, `given-name`, `additional-name`, `family-name`, `organization`, `street-address`, `address-line1`, `address-line2`, `address-level2` (city), `address-level1` (state), `country-name`, `postal-code`, `tel`, `email`, `one-time-code`, `username` | Source: WebKit `WKContentViewInteraction.mm`, `contentTypeFromFieldName` |
| Tokens with no hint | every `cc-*`, `country`, `address-line3`, the `tel-*` parts, `bday*` | Same function: they return nil |
| What the hint does | The keyboard's bar may suggest the Me card's value for that one field. Whether it shows in a third-party `WKWebView` is the system's closed decision: not verified here (the simulator shows no AutoFill bar at all, docs/research/sign-in.md) | Device pass |
| Whole-form contact fill | Safari only | No public API |
| Saved cards (Safari, iCloud Keychain, Wallet) | Not offered to other apps' web views. `ASCredentialProviderViewController` covers passwords, passkeys and one-time codes only. iOS 26 added AutoFill > Credit Card to the edit menu (a long press in a field), reported to work in other browsers; it pastes into one field and is the user's own gesture, so it keeps working in Plain | Apple: [ASCredentialProviderViewController](https://developer.apple.com/documentation/authenticationservices/ascredentialproviderviewcontroller). Reported: [9to5mac](https://9to5mac.com/2025/08/21/ios-26-adds-the-fix-ive-always-wanted-for-accessing-credit-cards/), forum [850869](https://developer.apple.com/forums/thread/850869), [815973](https://developer.apple.com/forums/thread/815973) |
| Card fields in another site's iframe | "No supported way" from the system | Reported: forum [763885](https://developer.apple.com/forums/thread/763885). Plain's own script runs in every frame, so it can (section 5) |
| One-time codes, passwords, passkeys | Already covered: docs/research/sign-in.md | |
| A system card scanner | None public. Safari's "Scan Credit Card" is private. Public pieces: VisionKit `DataScannerViewController` (live text), Vision `VNRecognizeTextRequest` | Apple: [DataScannerViewController](https://developer.apple.com/documentation/visionkit/datascannerviewcontroller) |

### New in the iOS 27 SDK (SDK, `WKContentWorldConfiguration.h`, `WKFormInfo.h`, `WKNavigationDelegate.h`)

- `WKContentWorld(configuration:)` with `WKContentWorld.Configuration`. The header: "allows
  applications to create WKContentWorld instances which have extra JavaScript capabilities exposed
  to script in their environment. It does not change any default WebKit behaviors, nor change
  anything that web page JavaScript can do… If your scripts help provide autofill capabilities,
  you would want to set autofillEnabled to YES."
  - `autofillScriptingEnabled`: scripts in that world get WebKit's autofill attributes on inputs
    (Source, `HTMLInputElement.idl`, `EnabledForWorld=allowAutofill`): `autofilled` (the field
    takes the system's filled tint, and loses it when the user edits), `lastChangeWasUserEdit`,
    `autofillAvailable` and others. Plain sets `autofilled` on what it fills. It does not
    use `lastChangeWasUserEdit`: a site that formats a number as it is typed writes the value
    itself, so the attribute would say no to what the user typed. Plain keeps its own digest of
    what each field held at the user's last keystroke instead.
  - `allowAccessingClosedShadowRoots`: closed shadow roots read as open in that world, so fields
    inside web components are found.
- `webView(_:willSubmitForm:submissionHandler:)` with `WKFormInfo` (`formValues`, `sourceFrame`,
  `submissionURL`). It holds the submission until the handler runs, and covers only real form
  navigations, not checkouts sent by script. Plain's script already sees both, so Plain doesn't
  use it: one path, and nothing that can delay a submit.

### A bar above the keyboard

- `_WKInputDelegate` and `_WKFormInputSession` (custom accessory, suggestions) are private.
- Public: a `WKWebView` subclass may override `inputAccessoryView` (Firefox and Chrome do). It
  replaces WebKit's Previous, Next and Done, which the browser must then rebuild, and Firefox
  returns nil on iPad with a hardware keyboard as a crash workaround (Source:
  [firefox-ios TabWebView.swift](https://github.com/mozilla-mobile/firefox-ios/blob/main/firefox-ios/Client/TabManagement/TabWebView.swift)).
- Plain keeps WebKit's bar as it is (docs/research/sign-in.md: no input accessory, so the system's
  password AutoFill is never disturbed) and floats its own glass capsule over the keyboard's top
  edge with `keyboardLayoutGuide`, as the Hide Items bar does.

## 2. What other browsers do on iOS

| Browser | Addresses | Cards | How |
|---|---|---|---|
| Chrome | Yes, in the Google Account | Yes: Google Wallet, or the device | Chromium's heuristics; keyboard accessory; re-auth with biometrics or passcode on by default; card scan with Vision `VNRecognizeTextRequest` ([support](https://support.google.com/chrome/answer/142893?co=GENIE.Platform%3DiOS), [source](https://github.com/chromium/chromium/tree/main/ios/chrome/browser/autofill)) |
| Firefox | Yes | Yes | Desktop's heuristics in an all-frames user script; `message.frameInfo` kept and the same frame filled; `AppAuthenticator` (`.deviceOwnerAuthentication`) before a card; aborts if the tab's origin changed; cards in its Rust store with the key in the Keychain ([source](https://github.com/mozilla-mobile/firefox-ios)) |
| DuckDuckGo | Not found in the iOS source | Yes | Its own store and keyboard accessory ([source](https://github.com/duckduckgo/apple-browsers/tree/main/iOS/DuckDuckGo/Autofill)) |
| Brave | No | No | "Should come this year" ([community](https://community.brave.app/t/save-and-autofill-addresses-payment-methods-in-brave-for-ios/648739)) |
| Edge | Not verified | Yes (policy lists iOS) | [policy](https://learn.microsoft.com/deployedge/microsoft-edge-policies/autofillcreditcardenabled) |

### Detection, as Chromium and Firefox do it

- **The `autocomplete` attribute first** ([HTML standard, autofill](https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#autofill)):
  optional `section-*`, optional `shipping` or `billing`, then the field name. Both browsers treat
  a valid token as final. `off` is ignored for addresses and cards by Chromium and Safari.
- **Then words**: the field's label, name, id and placeholder against per-type word lists in many
  languages ([Chromium patterns](https://github.com/chromium/chromium/blob/main/components/autofill/core/browser/form_parsing/resources/legacy_regex_patterns.json),
  [Firefox HeuristicsRegExp](https://github.com/mozilla-firefox/firefox/blob/main/toolkit/components/formautofill/shared/HeuristicsRegExp.sys.mjs)),
  each with negative words ("gift" for a card number, "united state" for a state).
- **The form must back a guess.** Chromium drops heuristic results with fewer than 3 distinct
  types (`kMinRequiredFieldsForHeuristics`), email excepted. Firefox: an address needs 3 fields or
  an `autocomplete`; a card needs a number or name plus one more card field.
- **Card details**: a run of short number fields is one split number; a list of 12 or 13 options
  is a month, one holding the current year a year; the expiry's shape (MM/YY, MM/YYYY, MMYY) comes
  from the placeholder, the label and `maxlength`.
- **Visibility**: Chromium skips fields that are disabled, read-only or under `display:none` or
  `visibility:hidden`; Firefox uses `checkVisibility({checkOpacity, checkVisibilityCSS})` and
  `aria-hidden`.

**Licenses.** Chromium is BSD-3-Clause and Firefox MPL-2.0 (which names AGPL-3.0 a Secondary
License); Firefox's list also merges Bitwarden's (GPL-3.0). Plain copies none of their code or
pattern text: its classifier and word lists are written here, from the approach above. Nothing to
record beyond docs/decisions.md.

### Filling so the page accepts it

- React, Vue and Angular keep their own copy of a field's value. They take a new one when the
  value is set through the element's native setter and a bubbling `input` event follows
  ([React 10135](https://github.com/facebook/react/issues/10135)). Chrome on iOS also sends
  `keydown`, `keyup` and `change` ([fill_util.ts](https://github.com/chromium/chromium/blob/main/components/autofill/ios/form_util/resources/fill_util.ts)).
- A script in its own content world has its own JavaScript wrapper of each element, so setting
  `value` there is the native setter, whatever the page did to its wrapper.

## 3. Security practice

| Rule | Why | Source |
|---|---|---|
| Never store the security code | PCI DSS 3.3.1: not kept after authorization, even encrypted. A phone's own wallet is not clearly in PCI's scope (no FAQ found), but the rule's reason holds: a stolen number without its code is worth far less | [PCI FAQ 1154](https://www.pcisecuritystandards.org/faqs/1154/) |
| Cards behind Face ID, Touch ID or the passcode, enforced by the Keychain | `SecAccessControl` with `.userPresence` is checked in the Secure Enclave, so no code path reads the number without it. `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly`: nothing stored without a passcode, removed with the passcode, never in a backup | Apple: [userPresence](https://developer.apple.com/documentation/security/secaccesscontrolcreateflags/userpresence), [accessibility](https://developer.apple.com/documentation/security/restricting-keychain-item-accessibility), [Keychain data protection](https://support.apple.com/guide/security/keychain-data-protection-secb0694df1a/web) |
| Guarded or synced, not both | An access-controlled item can't be `kSecAttrSynchronizable` (Reported: Apple DTS, forum [794851](https://developer.apple.com/forums/thread/794851)); synchronizable items can't be `ThisDeviceOnly` (Apple). iCloud Keychain itself is end-to-end encrypted | [kSecAttrSynchronizable](https://developer.apple.com/documentation/security/ksecattrsynchronizable), [Keychain syncing](https://support.apple.com/guide/security/secure-keychain-syncing-sec0a319b35f/web) |
| Fill only on the user's tap | Nothing fills when a page loads or a field is focused | All browsers |
| Never fill what the user can't see | The hidden-field attack: a page shows a name field and harvests address and card from fields off screen | [browser-autofill-phishing](https://github.com/anttiviljami/browser-autofill-phishing) |
| Cards on HTTPS only | On HTTP the network reads the number. Chromium and Firefox both refuse | [Firefox 1371149](https://bugzilla.mozilla.org/show_bug.cgi?id=1371149) |
| Frames of another site | Chromium fills a field only if its origin is the focused field's or the top page's, and never sends a card number across origins from an unrelated frame | [Chromium: autofill across iframes](https://chromium.googlesource.com/chromium/src/+/lkgr/docs/security/autofill-across-iframes.md) |
| The simulator proves nothing about the guard | Its Keychain skips access control ("Simulator fakes security") | Source: Apple's Security `SecDbKeychainItem.m` |

## 4. Recommendation on sync

- **Cards stay on the device.** The Keychain's own guard and sync exclude each other, and for a
  card the guard matters more. The alternative (a synced item, with Face ID asked by the app and
  not enforced by the Keychain) would follow the account, but any code running as Plain could read
  it without the ask. Chrome's device cards and Firefox's cards are device-only too. Adding a card
  again on a new phone is one camera scan.
- **Addresses follow the account** through iCloud Keychain (`kSecAttrSynchronizable`, end-to-end
  encrypted, no server of Plain's, no CloudKit schema). They need no guard, and they survive a
  reinstall and a new phone.
- Neither is in a backup of Plain's files or in CloudKit. Clear History and Data leaves both, as
  Safari's does.

## 5. Payment providers' frames

About 20% of payment forms span more than one origin (Chromium's doc above). The card fields sit
in frames served by the provider, so the shop's page never touches the number.

| Provider | Layout | What Plain can do |
|---|---|---|
| Stripe (Card Element, Payment Element) | One frame from `js.stripe.com` holds number, expiry, code (and postal code) | Plain's script runs in that frame. Focus the number: the bar names the frame's site, one tap fills number and expiry, the keyboard moves to the code |
| Stripe split fields, Braintree Hosted Fields, Adyen secured fields | One frame per field, all from the provider's origin; Braintree's inputs carry `cc-number`, `cc-exp`, `cc-csc` ([constants.js](https://github.com/braintree/braintree-web/blob/main/src/hosted-fields/shared/constants.js)) | A tap fills every frame of the page that has the focused frame's origin: Chromium's rule |
| Name on card in the shop's own page, card in the provider's frame | Two origins | The name is not filled from the provider's frame, nor the card from the shop's page: a fill never crosses to another origin than the one the user tapped in |
| Shopify, Adyen details | Not verified against the live products | Same mechanism; checked on real sites in the device pass |

Limits that stay: a provider that blocks scripted values (none known), a frame WebKit never
reported, and an offer to save from inside a provider's frame (the frame never sees the submit;
Plain reads it as the frame goes away, which WebKit does not always deliver).

## 6. Measured (2026-12-08, branch autofill)

- **Classifier accuracy:** 121 of 121 fields right across the 16 checkout and address forms in
  `Tests/WebEngineTests/Fixtures/AutoFill/` (`AutoFillCorpusTests`), no field wrongly called a
  card or address field. The forms are Plain's own, written after common checkout shapes; live
  sites will be lower, and the first real misses belong in the corpus.
- **Cost:** focus to offer on a 201-field form (80 read): 15 to 45 ms median on a simulator on a
  busy test Mac, the classifier off the main thread.
- **The Keychain's guard on hardware** (`AutoFillDeviceTests`, the test iPhone, a passcode set):
  a card saves, is listed (brand, last four) without an ask, and its number is refused without
  one, both through the store and by a raw `SecItemCopyMatching` with interaction not allowed.
  The probe's card and address are removed afterwards. Since 2026-12-09 it also checks the
  access group: new items and a replaced card are in the app's own group (`<team>.<bundle id>`),
  and an address and a card written the old way (no group: the shared one) are listed where they
  are and move only when saved (docs/decisions.md, "AutoFill: the app's own Keychain group").
  A person checks the ask itself: launch Plain Dev with `-PlainAutoFillKeychainProbe`, tap "Fill
  test card", approve; the button must read "old card: read with ask ok, now in app". The report
  also says whether the phone lists guarded items by attributes with the ask switched off
  (`guarded listing:`); on the owner's Touch ID phone the fill path showed it refuses.
- **Not checked on hardware, needs a person holding the phone:** the Face ID sheet itself between
  the tap and the fill (whether the page keeps its focused frame while the sheet is up; the
  engine holds the form either way), Scan Card on a real card (test numbers only), and the
  keyboard's own contact suggestions beside Plain's bar.

## 7. Not verified here

- The keyboard's contact suggestions on web fields in Plain, on a device.
- Shopify's and Adyen's current frame layout; Stripe's inner `autocomplete` attributes.
- Whether PCI DSS applies to a user's own device at all.
- `willSubmitForm` for script-sent checkouts (Plain doesn't use it).
