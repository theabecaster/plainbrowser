# Passwords: design (2026-12-09, passwords lane)

Phase 1 of the save-password work (docs/research/feature-gap-audit.md, row 12). Owner, 2026-12-09:
"Build Plain's own store" for the save-password offer, and it must not get in the way of native
iOS Passwords. This is the design, its review, and the build plan. Facts marked **SDK** were read
in the iOS 27.2 SDK on this Mac; **Source** in a project's public source; **Apple** in Apple's
documentation; **to measure** means nobody has run it on a phone yet. The API facts are also in
docs/research/notes.md, "Passwords".

## 0. The finding that changes the question

The owner chose "own store" because the audit said iOS gives a browser no way to write a password
into the Passwords app. That was true until iOS 26.2. It is not true on iOS 27.2, Plain's floor:

- `ASCredentialDataManager().save(password:for:title:anchor:)` (iOS 26.2+, **SDK**, **Apple**):
  "Save or update a password credential to the user's preferred password manager in the system.
  This functionality is equivalent to the saving behavior that occurs when submitting a form with
  a password field." Its note: "The scope's URL must be listed as an associated domain for Web
  Credentials for the current app *or* the app must have the `com.apple.developer.web-browser`
  entitlement." Plain's TestFlight and App Store id holds that entitlement (granted 2026-12-02).
- The scope is `ASAutoFillURLScope(scheme:host:port:path:)`: any https host.
- **Apple:** "`ASCredentialDataManager` does not indicate whether the operation succeeded. A
  successful call only indicates that the parameters passed were well formed." Plain never learns
  whether the user saved, or whether a manager is turned on.
- In production: Signal-iOS saves its recovery key this way (**Source**,
  `Signal/Backups/RecoveryKey/PasswordManagerManager.swift`).
- **To measure** (one device check on the TestFlight id; the simulator has no AutoFill): what the
  system shows after the call (its own "Save Password?" sheet, or nothing), what it does with
  AutoFill turned off, and whether iOS 27.2 already asks by itself when a form is sent in an
  entitled browser's `WKWebView`.

So there are two ways to give the user "Save password?":

| | **S: hand it to iOS** | **P: Plain's own store** (the 2026-12-09 decision) |
|---|---|---|
| Where the password lives | The user's own manager: Passwords, or 1Password and the like | Plain's Keychain items, synced by iCloud Keychain |
| Fill | The keyboard's bar, as today. Plain draws nothing | Plain's capsule over the keyboard, plus the keyboard's bar |
| Works in Safari and other apps | Yes | Only with a Credential Provider extension the user turns on in Settings |
| What Plain builds | Detect a hand-typed sign-in that worked; one call | Store, lock, fill UI, Passwords screen, import, export, an extension |
| Can it get in the way of iOS Passwords | No: it is iOS Passwords | Yes, unless every rule in §1 holds |
| Secrets Plain holds at rest | None | Every saved password |

**Recommendation: S, if the device check passes.** It is what the owner asked for in spirit ("he
likes native iOS passwords"), it is the 2026-11-26 reasoning ("a second store is one more to keep
in sync, to secure and to export") with its one blocker removed, and it leaves Plain with nothing
to leak. P stays the answer if the check fails, or if the owner wants passwords that belong to
Plain whatever iOS can do (for example to carry them to Android later; then see D3).

The rest of this document designs both, P in full, because P is the standing decision and the
part with risk. Sections 1 and 3 (when to offer, how the page is read) are the same for both.

## 1. What the user gets

For a first-time user who has never heard of a password manager. Words follow
docs/ui-reference.md; every value named here goes in `FixedChoices` with its reason.

### 1.1 The one rule that keeps Plain out of iOS's way

1. **Plain never touches a login field's keyboard.** No input accessory, no change to the
   field's `autocomplete` hints, focus or keyboard type, no script in the page's own world. The
   keyboard's bar (Passwords, other managers, passkeys, one-time codes) works exactly as today.
2. **Plain offers to save only a password the user typed by hand,** after a sign-in that worked.
   A password the keyboard's bar filled, a pasted one, and one Plain filled are never offered: a
   person who has a manager is never asked.
3. **(P only) Plain's own suggestion shows only on a site Plain holds a login for,** in the
   capsule card AutoFill already uses, never as a sheet, never on load. It steps aside for a login
   the moment iOS fills that site.

Why this is provable, not hoped for:

- Rule 1 is the state of the engine today (docs/research/sign-in.md, `SignInTests`) and stays a
  test: the password script only listens and, on a tap, writes two values.
- Rule 2 needs "typed by hand" to be something the page side can tell. It can: typing fires
  `beforeinput` and an `InputEvent` whose `inputType` is `insertText` (or a delete); the system's
  fill goes through WebKit's `AutofillElements::autofill`, which calls `setValueForUser`, a plain
  `input` event with no `inputType` and no `beforeinput` (**Source**, WebKit
  `WebCore/editing/cocoa/AutofillElements.cpp`, `HTMLInputElement::setValueForUser`); a paste is
  `insertFromPaste`. Plain keeps a per-field record: the field counts as hand-typed only if every
  change to it since it was empty was a trusted `insertText`, `insertCompositionText` or delete,
  and its value at the send equals the value after the last such event. Anything else (one fill,
  one paste, one write by the page) makes it not hand-typed until the field is emptied again.
  WebKit's `lastChangeWasUserEdit` (readable in an `autofillScriptingEnabled` world, **SDK**) is a
  second check, not the only one: a site that formats as you type clears it.
  **To measure:** that the keyboard bar's fill really arrives without `inputType` on iOS 27.2
  (step 3's device check). If it does not, rule 2 falls back to "no offer when the field was ever
  written without a key event", which is stricter, never looser.
- Rule 3: a login is in Plain's store only because the user typed it by hand in Plain and tapped
  Save, or imported it. A user whose passwords are in iOS never gets one in, so never sees the
  capsule. The overlap that remains is one person saving the same site in both places; then both
  show until iOS fills once (Plain sees a fill it did not make on a site it holds, and marks its
  login "iOS fills this": no capsule from then on; the login stays in the Passwords screen). The
  first overlap is two unlike things in two places (a capsule above the keyboard, a key in its
  bar), not two sheets. Under S there is no rule 3: Plain shows nothing on a login field.

### 1.2 Offer to save

- **When:** a sign-in form was sent with a hand-typed password, and the sign-in worked (§3.4).
  Never on a failed one: nothing is asked until the next page settles without a login form.
- **Where:** the toast AutoFill's save offer uses, above the pill, 8 seconds, one button.
  "Save password for example.com?" **Save**. With a username: "Save ada@example.com's password
  for example.com?" The host is the registrable site as shown in the pill.
- **Then:** S: Plain calls the system's save; iOS shows whatever it shows, in its own words, and
  Plain says nothing more (it cannot know the outcome). P: saved, toast "Saved. Passwords are in
  Settings.", once, the first time only.
- **Never:** in a private tab (same rule as cards: private tabs fill and never save; proposed, see
  D4); on an `http:` page; for a field that was filled or pasted; for a login already saved with
  that password (P); twice for the same site and username in one launch; when the device has no
  passcode (P: nothing can be kept).
- **Stops by itself:** three offers let pass in a row and Plain stops offering
  (`autoFillSaveOffersBeforeQuiet`, shared with AutoFill); a Save starts them again. No switch.

### 1.3 Update a changed password

Same trigger, on a site where a login with that username exists and the typed password differs:
"Update ada@example.com's password for example.com?" **Update**. S: the same system call ("save
or update"); Plain cannot know there was an old one, so the wording under S is always "Save".
A change-password form (current, new, confirm) offers the new one, only after the page settled
without an error (§3.4). A sync conflict that kept an older password heals the same way: the next
hand-typed sign-in offers Update.

### 1.4 Fill on a login form (P only)

- Focus on a username or password field of a site Plain holds a login for: the capsule rises
  over the keyboard's top edge with one row per login: the key glyph and the username
  ("ada@example.com"; "Password" when there is none). At most three rows, then "More" opens the
  Passwords screen filtered to the site.
- Tap: Face ID (or the passcode), every time, then username and password go into that form.
  Nothing fills on load or on focus. Nothing submits.
- A page with only the username step (Google's, Microsoft's) fills the username; the password
  step, on its own page, offers again and asks again.
- Under S this section does not exist.

### 1.5 The Passwords screen (P only)

Settings > Passwords. Face ID to open (no passcode on the device: the row says "Set a passcode
to keep passwords." and opens nothing).

- List by site, search by site or username. A row: site icon, site, username.
- A login: site, username, password as dots. Tap the dots to show; **Copy Password**; Edit
  (username, password); Delete (confirmed: "Delete this password? It is deleted on all your
  devices."). The website row opens the site.
- Locks when Plain leaves the screen (background, or resign active for more than
  `passwordsLockGrace`, 30 seconds: a notification banner or Face ID's own sheet does not lock
  it) and when the screen closes. A shown password hides when the app resigns active.
- **+** adds one by hand. The menu: Import Passwords, Export Passwords.
- Under S: no screen. Settings > AutoFill gains nothing; passwords are in the Passwords app.

### 1.6 Import and export (P only)

- **Import:** the import flow (`BrowserImport`) starts reading `Passwords.csv` in Safari's export
  zip and a lone Chrome or Safari CSV (columns by header name: `url`/`URL`, `username`/`Username`,
  `password`/`Password`; title, notes and one-time-code columns are dropped). Each row with an
  `https` address, a non-empty password and sizes within the limits becomes a login; a row that
  matches a saved login (same site and username) is skipped, never overwritten. The summary
  counts them: "214 passwords". The file's copy is deleted afterwards, as today.
- **Export:** Face ID, then a sheet: "Anyone who opens this file can read your passwords."
  **Export**. A CSV in Chrome's column order, written with complete file protection to the
  app's temporary folder, handed to the share sheet, deleted when the sheet closes, whatever the
  outcome, and at the next launch if Plain died first.
- Under S: neither. The Passwords app imports and exports itself.

### 1.7 Out

- **Strong-password suggestion: out of v1.** iOS gives a third-party `WKWebView` none (the
  provider-side `ASGeneratePasswordsRequest`, iOS 26.2, is for password manager extensions). Under
  P Plain could offer one on `new-password` fields, but a generated password the user never saw
  is lost if the save or the sign-up fails; that needs its own design (pending saves, site
  password rules from `apple/password-manager-resources`). Backlog.
- **Passkeys: out.** They already work through the entitlement and live in the user's manager.
  Keeping passkeys is a different product (a Credential Provider with `ProvidesPasskeys`, private
  keys, attestation). Not trivial.
- **HTTP Basic auth, one-time codes, notes, sharing, breach checks, password-strength warnings.**

## 2. Storage and crypto (P)

### 2.1 Where a password lives

One Keychain item per login. No database, no file, no CloudKit record, no cipher of Plain's own.

| Attribute | Value | Why |
|---|---|---|
| class | `kSecClassGenericPassword`, `kSecUseDataProtectionKeychain` | As AutoFill's and Messages' items |
| `kSecAttrService` | `plain.passwords.v1` | One query lists them; a new format is a new service |
| `kSecAttrAccount` | site key, U+001F, username | The item's identity. The same login saved on two devices is one item, with no merge code |
| `kSecAttrAccessGroup` | the app's own group (`<team>.<bundle id>`), named explicitly | Never the group shared with the share and notification extensions, which is the *default* group today (first in `keychain-access-groups`) |
| `kSecAttrSynchronizable` | true | iCloud Keychain carries it, end to end, to the user's other devices and back after a reinstall |
| `kSecAttrAccessible` | `WhenUnlocked` | The strictest class a synced item can have (**SDK**, `SecItem.h`: a synchronizable item may not be `ThisDeviceOnly`) |
| `kSecValueData` | JSON `{"v":1,"p":"<password>"}` | The only place the password is. Lists never ask for it |
| dates | the Keychain's own creation and modification dates | No write on use, so no sync churn |

- **Site key:** `https://` + host (lowercase, ASCII as the engine gives it, no trailing dot) +
  `:port` when it is not 443. Only `https`. Built by one function (`PasswordSite`), used to save
  and to match.
- **Which key protects them:** the Keychain's. On the device, each item's value is encrypted
  under a per-item key wrapped by the `WhenUnlocked` class key, which exists only while the phone
  is unlocked; attributes (site, username) are encrypted under the Keychain's metadata key
  (**Apple**, Platform Security, "Keychain data protection"). In transit and in iCloud, iCloud
  Keychain is end-to-end encrypted with keys only the user's trusted devices hold, with or
  without Advanced Data Protection (**Apple**, "iCloud data security overview").
- **Why not Plain's own encrypted store** (SQLite rows sealed with a key in the Keychain, synced
  by CloudKit or Plain's server): it would add a key whose loss loses everything, a merge
  protocol, and a place where the server sees sizes and times, to gain one thing the Keychain
  can't give, an OS-enforced Face ID on a synced item (§2.3). Chrome, Firefox and Safari all
  accept the same trade for synced passwords.

### 2.2 Following the account

- "Account" is the Apple Account, as for favorites, history and AutoFill addresses. Browsing
  needs no Plain account and passwords do not either.
- **New device, same Apple Account, iCloud Keychain on** (the default): the items arrive by
  themselves. **Reinstall:** they are there (Keychain items outlive the app, and sync restores
  them). **iCloud Keychain off:** they stay on this device, survive a reinstall, and move with an
  encrypted backup or device-to-device transfer. Plain shows no sync UI.
- **Signed out of Messages, or never signed in:** nothing changes. Passwords never touch the
  Messages account, its keys or Plain's server.
- **What others can see:** Plain's server, nothing, ever (no request is made). Apple: encrypted
  blobs. A different Apple Account on the same phone: iCloud Keychain's own rules; Plain adds none.
- **Plain Dev and TestFlight** have different access groups and never see each other's items.

### 2.3 The lock

- A synced Keychain item cannot carry `SecAccessControl(.userPresence)`: that control uses a
  this-device-only class (**SDK** `SecItem.h`; Apple DTS, forum 794851). Cards chose the guard
  over sync. Passwords must sync, so the ask is Plain's: `LAContext.evaluatePolicy(
  .deviceOwnerAuthentication)` (Face ID, Touch ID, Optic ID, or the passcode), a fresh context
  each time.
- **It is enforced by the store's types, not by each caller.** A password leaves the store only
  for a `PasswordUnlock`, a value only the store's gate can make, after the system said yes:
  - `.fill(login)`: for one named login, used once, dead after `passwordsFillUnlockLifetime`
    (60 seconds, the time a passcode sheet can take the keyboard).
  - `.manage`: for the Passwords screen: lists everything, reads, edits, deletes, imports,
    exports. Dead when the screen locks (§1.5) or after `passwordsManageUnlockLifetime`
    (5 minutes without a call).
  - Listing a site's usernames for the capsule needs none (iOS shows usernames in its bar
    without an ask too). Saving needs none: writing is not reading.
- **No passcode, no passwords.** `canEvaluatePolicy` false: nothing is saved, offered or filled,
  and items already synced to this phone are not read.
- **What the lock is for:** a person holding the unlocked phone. It does not stop code running
  as Plain; nothing can for a synced item, and web content does not run as Plain (§5).

### 2.4 Hygiene

- **Memory:** a password is a `SecretText`: bytes in a class that zeroes them on deinit, that
  prints as `<secret>` to `print`, `dump`, string interpolation and reflection, and is not
  `Codable`. It becomes a `String` in exactly two places: the argument of the one fill call, and
  the revealed field in the Passwords screen. The store keeps none after it returns one; only
  sites and usernames are cached (in memory, never on disk).
- **Logs, signposts, crashes:** signposts carry a fixed operation name only (`passwords.store`,
  message `list`, `save`, `read`, `delete`), never a site, username or count. Errors carry an
  `OSStatus`, never an item. No `os_log` of a site. A test greps the module for interpolation of
  the login types into log calls.
- **Clipboard:** Copy Password only, from the Passwords screen:
  `UIPasteboard.general.setItems(_:options:)` with `.localOnly: true` (never Universal Clipboard)
  and `.expirationDate` 60 seconds out (`passwordsClipboardLifetime`). Fills never use the
  pasteboard. Username copy is a plain copy.
- **Screens:** a shown password hides on resign active; the Passwords screen is covered in the
  app switcher (the private-tab shield's view). Hidden, the password is a secure text entry
  field (left out of screen recordings by iOS); shown, it is plain text until it hides again.
- **Defaults, files, Spotlight, Handoff, widgets, backups of Plain's container:** nothing of a
  login is ever written to any of them. Export is the one file (§1.6).
- **Limits:** 2,000 logins (`passwordsLimit`), username 512 bytes, password 1,024 bytes
  (import and save refuse beyond; nothing is truncated).

## 3. The page side (S and P)

### 3.1 The script

One more part of the AutoFill script, same world: all frames, document start, the engine's
configured content world (`autofillScriptingEnabled`, `allowAccessingClosedShadowRoots`). The
page's own world gets nothing: no global, no handler, no event, no attribute, no style. The
world's message handler is not visible to the page. Private tabs get the script without its
reporting part.

- **Describe on focus:** what the site wrote about the form's fields (type, `autocomplete`, name,
  id, label, placeholder, visibility), never a value. `PasswordFormClassifier` (BrowserCore, off
  main) decides: sign-in (username? + one password), sign-up (new + confirm), change (current +
  new), or not a login form. `autocomplete` tokens first (`username`, `current-password`,
  `new-password`), then `type=password` and position.
- **Record how each field's value came to be** (§1.1 rule 2): per field, in the isolated world.
- **Report a sent form:** on `submit`, on a click or Enter that removes or hides the password
  field (a sign-in sent by script), or the page leaving. It posts the username and password only
  when the password is hand-typed, the page is `https`, the frame rule (§3.3) holds and the tab is
  not private. This is the one moment a password crosses from the page to Plain's process.

### 3.2 Matching (P): exact site, no guessing

- A saved login is offered only where the page's site key equals the login's: scheme `https`,
  host and port exactly. `accounts.example.com` and `www.example.com` are different sites.
- Why not the registrable domain (eTLD+1), which iOS and most managers use: it needs a current
  public suffix list (Plain ships none; a stale one makes `evil.github.io` a match for
  `good.github.io`), and it is how a compromised or user-content subdomain gets a parent site's
  password. Exact match fails closed: the cost is typing the password once more on a second host
  of the same site, which then offers to save it there. Chrome's default is the same (exact
  origin, with suffix matches as a lesser, separate suggestion).
- **Lookalikes** (`examp1e.com`, a punycode twin): never equal, so no capsule. The missing
  suggestion is the warning, as with iOS's bar. Plain shows punycode in ASCII already.
- Later, if exact match proves too strict: a second-tier row that names its host
  ("ada · accounts.example.com"), same tap and ask, with a bundled suffix list. Not v1.

### 3.3 Frames, hidden fields, HTTPS

Every rule is decided natively (`WebViewPool`), from WebKit's own `WKFrameInfo`, and checked
again by the script as it fills. The AutoFill rules (docs/decisions.md, "AutoFill") apply
unchanged; these are the ones that differ or matter most:

- **HTTPS only**, page and frame. No save offer and no fill on `http:`, on a page with a
  certificate the user clicked through, or on `about:`, `blob:`, `data:` documents.
- **Main frame, or a frame of the same origin as the main frame.** A frame of another origin
  gets no fill and reports no sent form, even a same-site one (v1 has no suffix list to say what
  same-site is). The login widget in a third-party frame is typed by hand, as today. The site
  key is always the *frame's own* origin, checked against the main frame's: a page can never
  receive a password saved for the origin of a frame it embeds, nor the reverse.
- **Only on the user's tap, and only the focused form:** one username field and one password
  field (two when new and confirm), nothing else on the page.
- **Only fields a person can see and edit:** AutoFill's visibility test (display, visibility,
  opacity under 10% with ancestors, under 8 px, off page, clipped, covered, `aria-hidden`,
  disabled, read-only). The password goes only into `type=password`; never into a text field,
  whatever its name says (a page can't ask for the password in a field that shows it or that a
  script reads as a "search" box).
- **The snapshot can't be swapped:** the offer's form is remembered by key; a field whose words
  or type changed since, a form that moved, a document that navigated, or an origin that changed
  gets nothing (AutoFill's rule, including the re-check after the fill's `keydown`).
- **The capsule names the site key's host** when it is not the host in the pill (never the case
  under the same-origin rule; the check is there for when the rule relaxes).

### 3.4 "The sign-in worked"

Plain holds the sent username and password in memory, in the tab (never on disk; dropped after
`passwordsPendingSaveLifetime`, 30 seconds, when the tab closes, or when the app goes to the
background), and offers only when all hold:

1. The form was sent (§3.1) by a trusted event.
2. The main frame's next response is not an HTTP 4xx or 5xx.
3. After the page settles (load finished, or for a script-sent form the password field gone,
   plus `passwordsSettleWait`, 1.5 seconds): no visible `type=password` field of the same kind is
   on the page. A sign-in that failed shows its form again; that is the whole test. Chromium's
   rule is the same ("the form is no longer present").
4. The tab is still on screen, on the same site (registrable site unknown, so: same host, or the
   redirect chain from the form's action ended there).

When unsure, no offer. A wrong password saved anyway (a site that hides its form behind an error
banner) heals with §1.3 the next time. Two-step sign-ins (username page, then password page): the
username is kept from step one for the same host and time window.

## 4. A Credential Provider extension

What it would do: Plain's passwords appear in the iOS keyboard's bar in every app and browser
(`ASCredentialProviderViewController`, identities in `ASCredentialIdentityStore`), and since
iOS 26.2 iOS can hand Plain passwords to save (`SupportsSavePasswordCredentials`, **SDK**).
Firefox, DuckDuckGo and Brave each ship one (**Source**: `firefox-ios/CredentialProvider`,
`apple-browsers/iOS/AutofillCredentialProvider`, `brave-ios/App/AutoFillProvider`).

- **Cost:** a fifth extension target with its own UI (list, search, Face ID, empty and locked
  states) inside a tight memory limit; the capability `AutoFill Credential Provider`
  (self-serve); a Keychain group shared by the app and that extension only; keeping the identity
  store in step with every save, delete and sync arrival (iCloud Keychain gives no change
  notice, so on each foreground); the user must turn Plain on in Settings > General > AutoFill &
  Passwords (iOS 18's `ASSettingsHelper.requestToTurnOnCredentialProviderExtension` shows a
  system prompt, at most one request per 10 seconds, **SDK**).
- **Risk:** it makes Plain a system password manager: its fills go into other apps, matched by
  iOS's own domain rules (registrable domain and app associations), not Plain's exact-site rule.
  Review treats it as a password manager (clear lock, deletion, privacy answers).
- **Recommendation:** not in v1, and only under P. Under S it has no purpose. Under P it is the
  only cure for "my password is in Plain but not in Safari", so it is step 7, decided after the
  in-app store has shipped and been used. When it is on (`ASCredentialIdentityStore.state.
  isEnabled`), Plain's own capsule stops showing: its logins are in the keyboard's bar, one place.

## 5. Threat model

| Threat | S | P |
|---|---|---|
| **Malicious page** reads or steals a saved password | Holds none | Never receives one without a tap and Face ID on that exact https site; no globals or handlers in its world; nothing fills on load, so the invisible-login-form harvest (Princeton, "No boundaries", 2017) has nothing to take; only visible `type=password` fields are written |
| **Malicious page** tricks Plain into saving junk | Offer names the site; the user taps Save; iOS's own sheet | Same toast; a save never overwrites without "Update"; limits on size and count |
| **Malicious page** learns that a login exists | No | The capsule is native UI; the script returns nothing to the page; fill timing is the tap's |
| **Malicious iframe** (ad, embedded widget) | Its sent forms are ignored | No fill, no capture, in any cross-origin frame; a same-origin frame must be visible, direct and user-activated (AutoFill's `frameShown`) |
| **Page embeds the real site in a frame** to borrow its fill | n/a | The real site is cross-origin to the page: no fill |
| **Lookalike domain** | iOS's bar shows nothing for it | Exact site key: no capsule. No "did you mean" fill |
| **Subdomain takeover / user-content host** | iOS's rule | Exact host: a sibling host gets nothing |
| **Downgrade to http** | iOS's rule | No fill, no save on http |
| **Shoulder surfing** | n/a | Dots until tapped; hides on resign active; app-switcher cover; the toast never shows a password |
| **Phone taken while unlocked** | iOS's Face ID per fill | Face ID per fill and to open Passwords; `.manage` dies on background; clipboard expires in 60 s, local only. The thief with the passcode has everything, as with iOS Passwords |
| **Phone taken while locked** | n/a | `WhenUnlocked`: the class key is not in memory; items unreadable |
| **Backup extraction** | n/a | Unencrypted backup: Keychain items stay wrapped by the device key, useless elsewhere. Encrypted backup: protected by the backup password. Plain's container holds no password, ever |
| **Compromised Plain server** | Sees nothing | Sees nothing: no password, site or count is ever sent to it; the feature makes no request |
| **Compromised iCloud** | Apple's E2EE | iCloud Keychain E2EE: blobs only |
| **Code running as Plain** (a WebKit escape into the app process, a malicious dependency) | Can see a password in the moment between the page and the system call | Can read every saved password while unlocked: the lock is not a boundary against it. Mitigations: no third-party code in the app, web content in WebKit's own processes, app-only Keychain group so the share and notification extensions (which parse outside input) cannot read them |
| **Sync conflict** (two devices edit one login offline) | iOS's | One item per site and username; iCloud Keychain keeps one version, the later write. The lost one is offered again as "Update" at the next hand-typed sign-in. Delete on one device, edit on another: whichever iCloud keeps; never a crash, never a half item (one item, one write) |
| **Newer Plain wrote a format this build can't read** | n/a | `v` in the value: an unknown version is listed, never filled, never overwritten by this build |
| **Export file left behind** | n/a | Complete file protection, deleted when the share sheet closes and at next launch; the sheet says what the file is |
| **The offer itself leaks** (a toast naming a site in a screenshot or recording) | Site and username only, 8 s | Same |

## 6. App Review, privacy, settings

- **Entitlements:** S and P need none beyond what Plain has. P's Keychain use is covered by the
  existing `keychain-access-groups`. The extension (later) needs the AutoFill Credential Provider
  capability.
- **Review notes:** S: "Save Password uses `ASCredentialDataManager` (iOS 26.2) with the
  web-browser entitlement; Plain stores no passwords." P: "Passwords are stored only in the
  user's iCloud Keychain. Plain's server receives nothing."
- **Export compliance:** unchanged (`ITSAppUsesNonExemptEncryption` stays `NO`): no cipher of
  Plain's own; the Keychain is the OS's.
- **Privacy label:** unchanged, "Data Not Collected" for this feature: nothing reaches Plain.
- **Privacy policy (docs/privacy.md), sentences to add.**
  - S: "**Passwords:** when you sign in to a site with a password you typed, Plain may offer to
    save it. If you tap Save, Plain hands it to iOS, which saves it in the password manager you
    chose in the Settings app (Passwords, unless you picked another). Plain keeps no copy and
    sends it nowhere else. Until you answer, the password is held in memory only, for at most 30
    seconds. Plain never offers in a private tab."
  - P: "**Passwords:** passwords you save in Plain are kept in your iCloud Keychain, which
    carries them to your other devices end-to-end encrypted; Plain's server never receives a
    password, a site or a username, and Plain cannot read your iCloud Keychain from anywhere but
    your own devices. Plain offers to save a password only after you typed it and the sign-in
    worked, never in a private tab, and keeps nothing if you don't tap Save. A saved password
    goes to a website only when you tap its suggestion and iOS has checked Face ID, Touch ID,
    Optic ID or your passcode, and only on the exact secure (HTTPS) site it was saved for.
    Copy Password puts it on this phone's clipboard for one minute. Export writes a file anyone
    can read; Plain deletes its copy when you are done. Delete a password in Settings >
    Passwords; it is deleted on all your devices. Clear History and Data leaves passwords alone."
  - P also changes the import sentence: "Passwords in Safari's export are added to your
    passwords in Plain; payment cards are set aside unread."
- **No setting.** Nothing to turn on. With nothing saved, nothing shows. The offer goes quiet
  after three passes. There is no "never for this site" list (it would be a list of sites the
  user signs in to, kept forever). P adds one Settings row, Passwords, which is a screen, not a
  switch. No switch is unavoidable.

## 7. Build plan

Each step lands on `dev` alone, behind nothing the user sees until step 4 (P) or step 3 (S).
Every step: engine or package tests failing first where practical, `scripts/check.sh`, lint, one
adversarial Codex round and, for steps that touch secrets or the page, Neon in parallel.

| # | Step | Tests and gates |
|---|---|---|
| 1 | **P storage layer** (this run): `PasswordSite`, `SecretText`, `SavedLogin`, `PasswordStore` over a Keychain seam, `PasswordUnlock` and the gate, `FixedChoices`, signpost. No UI, no script, not wired into the app | StorageTests and BrowserCoreTests on macOS: site keys, identity, limits, unlock rules, lock, no-passcode, format versions, secrets never print. Codex + Neon |
| 2 | **Device probe of the system save** (decides S or P): a Debug-only action on the TestFlight id that calls `ASCredentialDataManager.save` for a test site; the lead reads what iOS shows, with AutoFill on, off, and with a third-party manager; and whether iOS asks by itself on a sent form | The lead's device pass; result in docs/research/notes.md. **Owner decision D1 after this** |
| 3 | **Page side:** classifier, the hand-typed record, sent-form report, success test, the pending save in the tab. Ends in the save toast. Under S the toast's Save calls the system and the feature is done; under P it writes the store | WebEngineTests fixtures (real login pages' shapes; filled vs typed vs pasted; failed sign-in; script-sent; two-step; frames; http; private). UI test of the toast. Matrix for the toast. Device check of rule 2's `inputType` fact. Codex + Neon |
| 4 | **P fill:** capsule rows for logins, Face ID, fill, the "iOS fills this" flag | Engine tests for every §3.3 rule, each with its attack page; UI tests; matrix; Codex + Neon + design round |
| 5 | **P Passwords screen:** list, search, view, copy, edit, delete, add, lock and cover | FeatureUITests, UI tests, matrix keyboard-up on every row, design round, Debug Keychain probe on the test phone (`WhenUnlocked`, group, sync flag) |
| 6 | **P import and export** | BrowserImportTests (Safari zip, Chrome CSV, hostile CSV: huge fields, formulas, bad encodings), export file lifecycle tests |
| 7 | **P Credential Provider extension** (own decision, D5) | Its own design note first |

Under S, steps 1 and 4 to 7 are not built; step 1's branch is dropped unmerged.

## 8. Review

Filled in after the adversarial rounds (Codex and Neon, in parallel): findings, what changed,
what stays open. See the end of this file.

## 9. Decisions for the owner

| # | Question | Recommendation |
|---|---|---|
| D1 | Save into iOS's own manager through the new system call (S), or into Plain's own store (P, the 2026-12-09 decision made before this API was known)? | **S**, once step 2's device check shows the system sheet works on the TestFlight build. P only if it fails |
| D2 | (P) Sync by iCloud Keychain items, with Face ID asked by Plain rather than enforced by the Keychain (a synced item can't have both)? | **Yes.** The alternative is passwords that stay on one phone |
| D3 | (P) "Account" means the Apple Account, not the Plain account: no password ever goes to Plain's server, even encrypted. Android would need a later, separate decision | **Yes** |
| D4 | Private tabs: never offer to save; (P) fill saved logins | **Yes**, the card rule |
| D5 | (P) A Credential Provider extension, so Plain's passwords work in Safari and apps | **Later**, after the in-app store ships |

Chosen without asking (reversible): exact-site matching; https only; no cross-origin frames; no
strong-password suggestion; no passkey storage; Face ID on every fill; 60-second local-only
clipboard; 2,000 logins; no "never for this site" list.
