# Passwords: design (2026-12-09, passwords lane)

Phase 1 of the save-password work (docs/research/feature-gap-audit.md, row 12). Owner, 2026-12-09:
"Build Plain's own store" for the save-password offer, and it must not get in the way of native
iOS Passwords. This is the design, its review, and the build plan. Facts marked **SDK** were read
in the iOS 27.2 SDK on this Mac; **Source** in a project's public source; **Apple** in Apple's
documentation; **to measure** means nobody has run it on a phone yet. The API facts are also in
docs/research/notes.md, "Passwords". Revised after one adversarial round by Codex and by Neon
(§8).

## 0. The finding that changes the question

The owner chose "own store" because the audit said iOS gives a browser no way to write a password
into the Passwords app. That was true until iOS 26.2. It is not true on iOS 27.2, Plain's floor:

- `ASCredentialDataManager().save(password:for:title:anchor:)` (iOS 26.2+, **SDK**, **Apple**):
  "Save or update a password credential to the user's preferred password manager in the system.
  This functionality is equivalent to the saving behavior that occurs when submitting a form with
  a password field." Its note: "The scope's URL must be listed as an associated domain for Web
  Credentials for the current app *or* the app must have the `com.apple.developer.web-browser`
  entitlement." Plain's TestFlight and App Store id holds that entitlement (granted 2026-12-02).
- `password` is an `ASPasswordCredential(user:password:)`; the scope is
  `ASAutoFillURLScope(scheme:host:port:path:)`: any https host. Plain passes the exact host and
  port the password was typed on, an empty path, and no title (never the page's own title: a
  page could name the entry in iOS's sheet).
- **Apple:** "`ASCredentialDataManager` does not indicate whether the operation succeeded. A
  successful call only indicates that the parameters passed were well formed." Plain never learns
  whether the user saved, whether the password was already saved, or whether a manager is on.
- In production: Signal-iOS saves its recovery key this way, for its own domain (**Source**,
  `Signal/Backups/RecoveryKey/PasswordManagerManager.swift`). That proves the call, not its
  behavior in a browser.

So there are two ways to give the user "Save password?":

| | **S: hand it to iOS** | **P: Plain's own store** (the 2026-12-09 decision) |
|---|---|---|
| Where the password lives | The user's own manager: Passwords, or 1Password and the like | Plain's Keychain items, synced by iCloud Keychain |
| Fill | The keyboard's bar, as today. Plain draws nothing | Plain's capsule over the keyboard, beside the keyboard's bar |
| Works in Safari and other apps | Yes | Only with a Credential Provider extension the user turns on in Settings |
| What Plain builds | Detect a hand-typed sign-in; one call | Store, lock, fill UI, Passwords screen, import, export, an extension |
| Can it get in the way of iOS Passwords | It can ask twice (Plain's offer, then iOS's sheet) | Yes: a person who uses iOS Passwords and types a password by hand is asked to save it in a second place |
| Secrets Plain holds at rest | None | Every saved password |

**Nothing is decided before the device probe (step 0, §7).** It runs on the TestFlight id, on a
phone (the simulator has no AutoFill bar), and has three outcomes:

1. **iOS 27.2 already asks by itself** when a form with a password is sent in Plain's
   `WKWebView`. Then there is nothing to build: no S, no P, and this lane closes.
2. **The call works** (iOS shows its own sheet, or saves quietly). Then S. Plain never makes
   the call without the user's tap on Plain's own offer: what iOS shows after it depends on the
   manager the user chose and can change, and a call nobody agreed to could save, or replace, a
   password without a question. Where iOS then asks too, the button reads "Save…", as buttons
   that lead to a system sheet do: two taps, never a silent save.
3. **The call does nothing visible, or fails for a browser.** Then S is out.

The probe also checks: AutoFill turned off; a third-party manager chosen, and two at once; a
password already saved (does iOS ask again, say Update, or stay quiet); Cancel; the thrown error
for a bad scope. A thrown error is never answered by saving into P instead. With AutoFill
off, if the call does nothing and says nothing, a tap on Save saves nothing and Plain cannot
know: the probe must show that case, and it weighs in D1.

**Recommendation: S if the probe allows it** (outcome 1 or 2).
It is what the owner asked for in spirit ("he likes native iOS passwords"), it is the 2026-11-26
reasoning ("a second store is one more to keep in sync, to secure and to export") with its one
blocker removed, and it leaves Plain with nothing at rest to leak. P is the answer if the probe
fails, or if the owner wants passwords that belong to Plain whatever iOS can do (for example to
carry them to Android later; then see D3).

The rest of this document designs both, P in full, because P is the standing decision and the
part with risk. Sections 1.2, 1.3 and 3 (when to offer, how the page is read) serve both.

## 1. What the user gets

For a first-time user who has never heard of a password manager. Words follow
docs/ui-reference.md; every value named here goes in `FixedChoices` with its reason.

### 1.1 Staying out of iOS's way: what can be promised

1. **Plain never touches a login field's keyboard.** No input accessory, no change to the
   field's `autocomplete` hints, focus or keyboard type, no script in the page's own world. The
   keyboard's bar (Passwords, other managers, passkeys, one-time codes) works exactly as today.
   This is the engine's state now (docs/research/sign-in.md, `SignInTests`) and stays a test.
2. **Plain offers to save only a password that looks typed by hand,** after a sign-in that
   looks like it worked. A password the keyboard's bar filled, a pasted one, one a manager's
   keyboard inserted whole, and one Plain filled are not offered.
3. **(P only) Plain's own suggestion shows only on a site Plain holds a login for,** in the
   capsule card AutoFill already uses, never as a sheet, never on load.

What this does and does not prove:

- Rules 1 and 3 are facts of the build. A person whose passwords are all in iOS has nothing in
  Plain's store, so sees no capsule, ever.
- Rule 2 is an eligibility test, not proof of who the user is. A person who uses iOS Passwords
  and types a password by hand (a new account; a site where the bar did not offer) is eligible.
  **Under S that offer is the right one:** the password goes into their own manager, as Safari
  would have asked. **Under P it is a second place for their passwords**, and no rule can remove
  it: iOS gives no API that says whether the user has a manager on (**SDK**:
  `ASCredentialIdentityStore.state` reports only the app's own extension). "No nag for users of
  iOS Passwords" is fully true only under S. Under P it is bounded (once per login and password
  per launch, quiet after three passes, §1.2), or it takes a switch that is off until the user
  finds it, which a first-time user never does. That is D1's real question.
- If the same site is saved in both places (P), both suggestions show: Plain's capsule above the
  keyboard and iOS's key in its bar. They are the user's own two saves. Plain does not try to
  guess which the user prefers (an earlier draft hid Plain's after an "iOS filled this" guess;
  both reviewers showed the guess is forgeable and goes stale, §8).

"Typed by hand", in the isolated world, per field:

- Typing fires `beforeinput` and a trusted `InputEvent` whose `inputType` is `insertText`,
  `insertCompositionText` or a delete. The system's fill goes through WebKit's
  `AutofillElements::autofill`, which calls `setValueForUser`: a plain `input` with no
  `inputType` and no `beforeinput` (**Source**, WebKit `AutofillElements.cpp`,
  `HTMLInputElement::setValueForUser`). A paste is `insertFromPaste`.
- The record is a chain. At every trusted typing event the field's value before the event must
  be the value the record last saw; an insert outside an IME composition must add one character
  (a manager's keyboard and a text replacement insert many at once). One unexplained change (a
  fill, a paste, a write by the page with or without an event, a multi-character insert) breaks
  the chain until the field is empty again, and a field whose chain is broken is never
  reported.
- The chain grows only while that field is the focused element and passes §3.3's visibility
  test: typing "into" a hidden field while the user types elsewhere is not typing.
- What is reported is the value at the last link of an unbroken chain, read in a capture-phase
  listener when the form is sent, before the page's own handlers clear or hash the field.
- Natively, the offer also needs the web view to have been first responder with the keyboard up
  while the chain grew.
- Composition (`insertCompositionText`) may add many characters at once: a keyboard that types
  through marked text could pass as a hand. **To measure** with real manager keyboards at step
  2; if one passes, composition inserts on password fields stop counting.
- **A page can forge this** (`document.execCommand('insertText')` fires trusted events,
  **to measure**). What it gains: an offer, naming the page's own site, to save a password the
  page chose, under the page's own site key. It cannot make Plain offer for another site, read
  anything, or skip the user's tap.
- **To measure** (step 3's device check): that the keyboard bar's fill and a third-party
  manager's fill arrive as described on iOS 27.2. If either looks like typing, the offer for
  that shape is cut, never widened.

### 1.2 Offer to save

- **When:** a sign-in or sign-up form was sent with an eligible password, and the page that
  followed looks signed in (§3.4). This is a judgment, so the offer is only ever an offer.
- **Where and wording:** the toast AutoFill's save offer uses, above the
  pill, 8 seconds, one button. "Save password for accounts.example.com?" **Save**. With a
  username: "Save ada@example.com's password for accounts.example.com?" The host is the exact
  host the password was typed on (with `:port` when it is not 443), in ASCII, never a shortened
  or registrable form, never the host the sign-in ended on.
- **S:** the same toast; the button is "Save…" where iOS asks again in its own sheet.
- **Then:** S: nothing more; Plain cannot know the outcome and says nothing about one. P: saved;
  toast "Saved. Passwords are in Settings.", the first time only.
- **Never:** in a private tab (D4); on an `http:` page or a form that posts to `http:`; for a
  password that was filled, pasted or inserted whole; for a login already saved with that
  password (P); twice in one launch for the same site, username and password (a different
  password for that login is offered: that is how a wrong save is put right); when the device
  has no passcode (P: nothing can be kept); for a field that looks like a one-time code (§3.4).
- **Stops by itself:** three offers let pass in a row and Plain stops offering for 30 days
  (`passwordsSaveOffersBeforeQuiet`, `passwordsQuietPeriod`); a Save, or adding a login by hand
  (P), ends the quiet. Its own count, not AutoFill's, and one site counts once however often it
  is passed, so one page can't use the count up. No switch.

### 1.3 Update a changed password

- **P:** same trigger, on a site where a login with that username exists and the typed password
  differs: "Update ada@example.com's password for accounts.example.com?" **Update**, then Face
  ID: replacing a saved password from an offer needs the owner (someone holding the unlocked
  phone must not be able to swap a saved password for junk by signing in wrong). Inside the
  Passwords screen its own unlock covers an edit: that screen already shows every password. The replaced password is
  kept one step back and shown in the login's screen ("Previous password", with its date), so an
  Update taken by mistake (a sign-in Plain misjudged, a typo) can be undone.
- **Change-password forms** (current, new, confirm) usually show no username. New and confirm
  must be equal. P offers Update for the login the user filled into the current-password field
  of that form (§1.4), or, when it was typed, only when exactly one saved login for that site
  has the typed current password; otherwise nothing. S: offered only when the username is known from this sign-in session; otherwise
  nothing (a password saved under an empty username helps nobody).
- **S:** the same system call ("save or update"); the wording is always "Save".

### 1.4 Fill on a login form (P only)

- Focus on a username or current-password field of a site Plain holds a login for: the capsule
  rises over the keyboard's top edge (it rides `keyboardLayoutGuide`, above the system's bar,
  and the page scrolls the field clear, as for cards) with one row per login: the key glyph and
  the username ("ada@example.com"; "Password" when there is none). At most three rows, then
  "More" opens the Passwords screen filtered to the site.
- Tap: Face ID (or the passcode), every time, then the username and the password go into that
  sign-in form. Nothing fills on load or on focus. Nothing submits.
- **Never into a new-password or confirm field:** a saved password is for signing in. A
  sign-up form gets no capsule; a change-password form gets it on its current-password field
  only, and the fill writes that one field.
- A login with no username writes the password only: a username the user typed stays.
- A page with only the username step fills the username; the password step, on its own page,
  offers again and asks again.
- A login a newer Plain wrote in a form this build can't read is refused before Face ID is
  asked: "Update Plain to use this password."

### 1.5 The Passwords screen (P only)

Settings > Passwords. Face ID to open (no passcode on the device: the row says "Set a passcode
to keep passwords." and opens nothing).

- List by site, search by site or username. A row: site icon, host, username.
- A login: host, username, password as dots. Tap the dots to show; **Copy Password**; Edit
  (username, password); Delete (confirmed: "Delete this password? It is also deleted on your
  other devices that use iCloud Keychain."). The website row opens the site. "Previous
  password" when there is one, treated exactly as the password is: dots until tapped, hidden
  on resign active, the same local, 60-second copy.
- Locks when Plain goes to the background, when the app is inactive for more than
  `passwordsLockGrace` (30 seconds: a notification banner or Face ID's own sheet does not lock
  it), when the screen closes, after 5 minutes without use, and after 15 minutes whatever the
  use. A shown password hides when the app resigns active.
- **+** adds one by hand. The menu: Import Passwords, Export Passwords.

### 1.6 Import and export (P only)

- **Import:** from the Passwords screen only (so behind its Face ID). The import flow
  (`BrowserImport`) starts reading `Passwords.csv` in Safari's export zip and a lone Chrome or
  Safari CSV (columns by header name; title, notes and one-time-code columns are dropped). Each
  row with an `https` address, a password and sizes within the limits becomes a login. A row
  that matches a saved login (same site and username) is skipped, never written over. The
  summary counts all three: "214 saved, 3 already here, 5 not imported", and the not-imported
  rows are listed with the reason (not https, too long, the limit reached). Nothing is cut
  short and nothing is dropped silently. The app's own copies (the unzipped file, the read
  buffer) get complete file protection and are deleted afterwards; the user's original file is
  theirs.
- **Export:** a sheet: "Anyone who opens this file can read your passwords." **Export**, then
  Face ID (asked after the warning, so its one-time grant is not spent while the user reads;
  the grant is its own kind, not the screen's). A CSV in Chrome's column order (`name,url,username,password`), every field quoted
  by RFC 4180, created with complete file protection in the app's temporary folder, handed to
  the share sheet, in a folder iOS never backs up. Plain's copy is deleted the next time Plain
  comes to the foreground or launches once 10 minutes have passed since the sheet closed (a
  share to AirDrop or Files reads it after the sheet is gone; a timer alone would not run while
  Plain is suspended). The same sweep removes an import's copies after a crash. The copy the
  user shared is theirs; Plain can't take it back and says so in the sheet.

### 1.7 Out

- **Strong-password suggestion: out of v1.** iOS gives a third-party `WKWebView` none (the
  provider-side `ASGeneratePasswordsRequest`, iOS 26.2, is for password manager extensions). Under
  P Plain could offer one on `new-password` fields, but a generated password the user never saw
  is lost if the save or the sign-up fails; that needs its own design. Backlog.
- **Passkeys: out.** They work through the entitlement and live in the user's manager. Keeping
  passkeys is a different product (a provider with `ProvidesPasskeys`). Not trivial.
- **HTTP Basic auth, one-time codes, notes, sharing, breach checks, strength warnings.**

## 2. Storage and crypto (P)

### 2.1 Where a password lives

One Keychain item per login. No database, no file, no CloudKit record, no cipher of Plain's own.

| Attribute | Value | Why |
|---|---|---|
| class | `kSecClassGenericPassword`, `kSecUseDataProtectionKeychain` | As AutoFill's and Messages' items |
| `kSecAttrService` | `plain.passwords.v1` | One query lists them. A format old builds can't read at all would be a new service |
| `kSecAttrAccount` | site key, U+001F, username | The item's identity: the same login saved on two devices is one item, with no merge code |
| `kSecAttrAccessGroup` | the app's own group (`<prefix>.<bundle id>`), named in every query | Never the default group, which is the one shared with the share and notification extensions (first in `keychain-access-groups`) |
| `kSecAttrSynchronizable` | true | iCloud Keychain carries it, end to end, to the user's other devices |
| `kSecAttrAccessible` | `WhenUnlocked` | The strictest class a synced item can have (**SDK**, `SecItem.h`) |
| `kSecValueData` | `0x01`, the password, the password it replaced (or none) and when | The only place a password is. Lists never ask for it |
| `kSecAttrType` | 1, the value's format | An attribute, so a list sees the format without reading a value, and a change can be made to depend on it |
| dates | the Keychain's own creation and modification dates | No write on use, so no sync churn |

- **Site key** (`PasswordSite`): `https://` + host (lowercase ASCII as the engine gives it; an
  IPv6 address in brackets) + `:port` when it is not 443. Only `https`; a host with a trailing
  dot, a user name in the address, or any character outside letters, digits, `-`, `_`, `.` is no
  site. One function makes the key for saving, matching, frame checks, Add and Import; it
  reads the host in its wire form (`URLComponents.encodedHost`: `URL.host` gives an
  international name back in Unicode), and every part from one parse of the address. An IPv6
  address must be a real one (`inet_pton`) and is kept in the system's one short spelling, so
  two spellings are one site; a port that is not a number from 1 to 65535 is no site.
- **Username:** as typed, trimmed of the spaces around it (a keyboard adds one after an
  address), otherwise scalar for scalar: no case folding, no Unicode normalization, because what
  is filled must be what the site was given (the reviewers split on this; exactness won over
  merging look-alike names). After trimming, a control character (C0, DEL, C1, the line and
  paragraph separators; so U+001F too) or a direction override (U+202A to U+202E, U+2066 to
  U+2069, U+200E, U+200F, U+061C: they would let a name read as another in the offer) makes it
  invalid, so the account string splits at its first U+001F and nowhere else. The 512-byte limit
  is on the trimmed name. Empty is allowed.
- **The value is bytes, not JSON:** format byte, `u16` length and the password in UTF-8, `u16`
  length and the replaced password (0 for none), and for a replaced one a `u64` of seconds since
  1970; integers big-endian; an empty password, a short buffer or bytes after the end are
  "damaged". A password
  goes from the Keychain's data into `SecretText` without being a `String`. Another format byte
  is "a newer Plain's". The same number is the item's `kSecAttrType`, so a list knows a login
  it can't read without reading it (`isReadable`), nobody is asked Face ID for one, and the
  Keychain call that replaces or renames an item matches only this build's format: an item
  that sync turned into a newer format between the store's read and its write is refused by
  the Keychain itself, not written over. Only Delete works on such a login.
- **The access group is checked, not assumed:** the three extension entitlements list only the
  shared group (`$(AppIdentifierPrefix)$(PLAIN_KEYCHAIN_GROUP)`), and the app's own group is
  derived the way Messages derives its account key's (`MessagesSharedEnvironment.
  appKeychainGroup`). Every query goes through one function that sets the group and the sync
  flag; there is no query without them. **To measure** (step 5's device probe, before any
  user's password is written): a read from each extension finds nothing.
- **What protects them:** on the device the value is encrypted under a per-item key wrapped by
  the `WhenUnlocked` class key, which is gone while the phone is locked. The attributes (site
  key, username) are encrypted under the Keychain's metadata key, which iOS keeps available for
  fast queries (**Apple**, Platform Security, "Keychain data protection"): treat the list of
  sites and usernames as readable by a forensic tool on a phone that was unlocked once since it
  started, like every app's Keychain attributes and iOS's own. In iCloud, iCloud Keychain is
  end-to-end encrypted with or without Advanced Data Protection (**Apple**, "iCloud data
  security overview").
- **Why not Plain's own encrypted store** (SQLite rows sealed with a key in the Keychain, synced
  by CloudKit or Plain's server): it would add a key whose loss loses everything, a merge
  protocol, and a place where a server sees sizes and times, to gain an OS-enforced Face ID on a
  synced secret (§2.3), which it would not get either (its key would be a synced item too).

### 2.2 Following the account

- "Account" is the Apple Account, as for favorites, history and AutoFill addresses. Browsing
  needs no Plain account and passwords do not either (D3).
- Plain is a vault in the device's Keychain that iCloud Keychain syncs when it is on. Plain
  adds no account rules of its own and shows no sync UI.
- **iCloud Keychain on** (the default): logins reach the user's other devices and a new phone.
  **Off:** they stay on this device; they move with an encrypted backup or a device-to-device
  transfer. **Reinstall:** iOS has so far kept an app's Keychain items when the app is deleted,
  and sync brings them back; Apple does not promise the first.
- **Another Apple Account signs in on the phone:** iOS's own Keychain rules apply (it asks what
  to do with the Keychain); Plain neither moves nor hides items. **To measure** in the device
  pass: sign-out keeping and removing data, and a switch of account.
- **Signed out of Messages, or never signed in:** nothing changes. Passwords never touch the
  Messages account, its keys or Plain's server.
- **Plain Dev and TestFlight** have different groups and never see each other's items.

### 2.3 The lock

- **The Keychain can't ask for Face ID on a synced item.** An item with an access control
  (`SecAccessControl`, user presence) is never synchronized: adding one with
  `kSecAttrSynchronizable` fails (Apple DTS, forum 794851; docs/research/autofill.md, the same
  finding for cards). **To measure** in step 5's probe on iOS 27.2: if the pair is accepted and
  syncs after all, the store takes the Keychain's guard, handing it the context Plain's ask
  already evaluated (`kSecUseAuthenticationContext`), so there is still one ask. Until then the ask is Plain's: `LAContext.evaluatePolicy(.deviceOwnerAuthentication)`
  (Face ID, Touch ID, Optic ID, or the passcode), a fresh context each time, no reuse window.
- **Enforced by the store, not by each caller.** A password leaves the store only against an
  unlock the store itself granted after the system said yes. The store keeps the record of each
  grant; a `PasswordUnlock` value is only a ticket naming one. A copied, kept or made-up ticket
  is worth nothing once its record is gone.
  - `.fill(login)`: read that login's password, once. Used up by its first use, right or wrong.
    Dies after `passwordsFillUnlockLifetime` (10 seconds: it is granted after the yes, so it only
    spans the hop to the read).
  - `.change(login)`: replace that login's password, once. Same lifetime.
  - `.manage`: the Passwords screen: list everything, read, change, rename, delete, import,
    export. Dies at `lock()`, after `passwordsManageUnlockLifetime` (5 minutes) without a call,
    and after `passwordsManageUnlockCeiling` (15 minutes) whatever the use.
  - `lock()` ends every grant and any ask: one on screen is taken down
    (`LAContext.invalidate()`), one not yet shown never shows, and an answer that arrives
    anyway is thrown away. It is not `async`: a scene callback calls it as it is, and it is
    ahead of every call made after it. A caller whose task is cancelled while the system asks
    takes its ask down the same way and gets no grant. The shell
    calls it on background and when the screen closes. Lifetimes run on a clock that keeps
    going while the phone sleeps and that the user can't set (`ContinuousClock`).
  - Each call checks and uses its grant and does its Keychain work in one turn on the store's
    serial queue, so two calls can't share one grant.
- **Without an unlock:** listing a site's usernames for the capsule (iOS shows usernames in its
  bar without an ask too); adding a login that is not saved yet (it reads nothing and destroys
  nothing); asking whether a typed password is new, the same, or differs (the comparison happens
  inside the store, in constant time, and only the answer comes out). That comparison is the
  one place the store reads a value nobody unlocked. Neon would forbid
  that (a person with the unlocked phone can ask "is this the saved password?" by signing in
  with a guess, and it could not survive a Keychain-enforced ask); Codex asked for it. It stays
  because without it a correct, already saved password typed by hand would be offered as an
  Update every time, and the site itself answers the same question to the same person. If step
  5's probe lets the Keychain do the asking, the compare goes and Update is offered blind.
- **No passcode, no passwords.** `canEvaluatePolicy` false: nothing is saved, listed, offered or
  filled, items synced to this phone are not read, and every grant ends (a passcode set again
  later starts from a new ask).
- **What the lock is for:** a person holding the unlocked phone. It does not stop code running
  as Plain; web content does not run as Plain (§5).

### 2.4 Hygiene (best effort, said plainly)

- **Where a password exists while Plain handles it:** the page's field (the site's); the script
  message that reports a sent form (a string in WebKit's and Plain's process); the pending save
  in the tab (`SecretText`); the Keychain's data buffer (Plain empties its own copy; the one
  the system made is the system's); the argument of the
  one fill call (a string, to WebKit); the `ASPasswordCredential` (S); a shown field and the
  edit field in the Passwords screen; the clipboard after Copy Password; an export file. Plain
  shortens each and zeroes what it owns. Strings that Swift, WebKit or UIKit own are freed, not
  zeroed.
- **`SecretText`:** bytes in one buffer, zeroed with `memset_s` when the last reference goes;
  prints as `<secret>` to `print`, `dump`, interpolation and reflection; not `Codable`; compared
  in constant time. The store keeps no password after it returns one and caches nothing: every
  list is read from the Keychain when asked (attributes only), so a login that arrived or left
  by sync is never stale. **To measure:** that read at 2,000 items on a phone; a cache comes only
  if it is slow, and then it is refreshed on every foreground and focus.
- **Deadlines are checked when used, not by timers alone:** a pending save past its lifetime is
  refused at the tap on Save; a grant past its expiry is refused at the call.
- **Logs, signposts, crashes:** signposts carry a fixed operation name (`passwords.store`:
  `site`, `add`, `read`, `replace`, `delete`...), never a site, username or count. Errors carry
  an `OSStatus` at most. No log line names a site.
- **Clipboard:** Copy Password only, from the Passwords screen: `.localOnly` (never Universal
  Clipboard) and `.expirationDate` 60 seconds out. Fills never use the pasteboard.
- **Screens:** a shown password hides on resign active; the Passwords screen is covered in the
  app switcher. A password the user chose to show can be captured by a screenshot or a
  recording while it shows; hidden, it is a secure field.
- **Never written:** defaults, Spotlight, Handoff, widgets, Plain's database, Plain's files
  (export and import copies aside, §1.6).
- **Limits:** `passwordsLimit` (2,000) is a limit on adding on this device. A login that
  arrived by sync past it is never hidden or dropped, and a full store still lists, fills,
  updates, deletes and exports. Username 512 bytes, password 1,024 bytes: longer is refused,
  never cut.

## 3. The page side (S and P)

### 3.1 The script

One more part of the AutoFill script, same world: all frames, document start, the engine's
configured content world (`autofillScriptingEnabled`, `allowAccessingClosedShadowRoots`). The
page's own world gets nothing: no global, no handler, no event, no attribute, no style. Private
tabs get the script without its reporting part.

- **Describe on focus:** what the site wrote about the form's fields, never a value.
  `PasswordFormClassifier` (BrowserCore, off main) decides: sign-in (username? + one
  current-password), sign-up (new + confirm), change (current + new), or not a login form.
  `autocomplete` tokens first, then `type=password` and position. A form whose roles are not
  clear is not a login form.
- **Keep the typed-by-hand chain** per field (§1.1).
- **Report a sent form** only for a real send: a `submit` event, or Enter or a tap on the
  form's submit control followed by the password field leaving. A link, Cancel, Back or the
  page just leaving is not a send. It posts the username and the chain's password only when the
  page and the form's resolved `action` are `https`, the frame rule (§3.3) holds and the tab is
  not private. This is the one moment a password crosses from the page to Plain's process.
- **The message is bounded before it is read:** more than the size limits, or a shape that is
  not the expected one, is dropped whole.

### 3.2 Matching (P): exact site

- A saved login is offered only where the frame's site key equals the login's: scheme `https`,
  host and port exactly. `accounts.example.com` and `www.example.com` are different sites.
- Why not the registrable domain, which iOS and most managers use: Plain has a public suffix
  list (`PublicSuffixRules`, updated by script), but a suffix match hands a parent site's
  password to any sibling host, and user-content and taken-over subdomains are siblings unless
  the list happens to name them. Exact match fails closed: the cost is typing the password once
  more on a second host of the same site, which then offers to save it there.
- **Lookalikes** (`examp1e.com`, a punycode twin): never equal, so no capsule. The missing
  suggestion is the warning, as with iOS's bar. Plain shows punycode in ASCII already.
- Later, if exact match proves too strict: a second-tier row that names its host
  ("ada · accounts.example.com"), same tap and ask. Not v1.

### 3.3 Frames, hidden fields, HTTPS

Every rule is decided natively (`WebViewPool`) and checked again by the script as it writes.
The AutoFill rules (docs/decisions.md, "AutoFill") apply; these differ or matter most:

- **HTTPS only**, all of: the frame's `WKFrameInfo.securityOrigin` is `https`; its request URL
  is `https`; in the document `location.protocol` is `https:` and `origin` is not `null` (a
  sandboxed frame); the form (found through the field's own `form`, so a `form=` attribute
  counts) posts to `https`: its `action` and every submit control's `formaction`, and at a send
  the submitter's; a field with no form on an https page is the page's script's to send and is
  allowed; the host had no certificate error the user went past in this session, in any tab
  (the engine's own record, by origin, not `WKFrameInfo`). Not
  `about:`, `srcdoc`, `blob:` or `data:` documents, whatever origin they inherit.
- **Main frame, or a frame whose origin equals the main frame's and every frame between**
  (`location.ancestorOrigins` all equal: a same-origin frame inside another site's frame is
  that site's to cover). Another origin gets no fill and reports nothing, even a same-site one. The site key is the frame's own origin and must
  equal the main frame's: a page can never receive a password saved for a frame it embeds, nor
  the reverse.
- **Only on the user's tap, and only the focused sign-in form:** one username field and one
  current-password field. Never a new or confirm field. The password goes only into
  `type=password`.
- **Only fields a person can see and edit:** AutoFill's test, stricter for the password field:
  at least 16 by 16 px after transforms, ancestors' opacity at least 0.5, no `filter` or
  `clip-path` hiding it, not covered. A username-focused fill writes the password only if the
  password field passes too; otherwise the username alone. The `pointer-events:none` cover
  stays a hole, as for cards; it lets a page hide a field from the user, not get a password it
  could not already ask its own form for (below).
- **The fill is bound to one moment.** The offer carries the web view's document id (the script
  instance), the frame, its origin, the form's key and the chosen login. Any of these changing
  while Face ID is up (a navigation starting in any frame of the page, a new document, focus
  moving to another form, the tab leaving the screen, the app going to the background) ends it
  natively, before the password is handed to the page's process at all. The native side checks again
  after the yes, and the script checks each field again just before each write, including after
  the username's events.
- **What a fill gives the page.** A filled password is readable by every script that runs in
  that document: the site's own, and any third-party script the site loads. That is true of
  every password manager and of typing. Plain's part: fill only on a tap, only the exact site,
  and send `input` and `change` without the value in the event (`data` stays null for a
  password).

### 3.4 "It looks signed in"

Plain holds the sent username and password in memory, in the tab: a pending save bound to the
tab, the document, the exact frame origin where it was typed, the form and this one attempt. It
is never on disk and is dropped when the tab closes, when another attempt starts, on any
navigation the user starts (Back, Reload, a link, the address bar), on Clear History and Data,
and after `passwordsPendingSaveLifetime` (2 minutes;
long enough for a code from another app, so it survives a short stay in the background and is
checked again on return). The offer is made only when all hold:

1. The form was sent (§3.1).
2. The main frame's next response, when there is one, is not an HTTP 4xx or 5xx.
3. After the page settles (load finished, or for a script-sent form the password field gone,
   plus `passwordsSettleWait`, 1.5 seconds): no visible password field for signing in is on the
   page, and the page did not come back to the same form.
4. The field was not a one-time code: `autocomplete="one-time-code"`, `inputmode="numeric"`,
   a `maxlength` of 8 or less, or a value of only 4 to 8 digits is never a password to save.
5. The tab is on screen.

The login is saved for the origin it was typed on (rule: the pending save's own), never for
where the sign-in ended. A sign-in that passes through other hosts (single sign-on) is saved
for the host that showed the password field.

What this cannot do, said plainly: a site that hides its form and shows an error with HTTP 200
passes; so can a page that asks for a second factor after a wrong password. Then a wrong
password is offered. The user sees the site and the username in the offer; under P the
replaced password is kept (§1.3); the next good sign-in offers again.

**Two-step sign-ins** (username step, then password step): the username is carried only into
the step the username form's send led to (the next document, or the same document when the page
swaps its fields in place), in the same tab and origin, for the pending save's lifetime; Back,
another navigation, another attempt or the save itself clears it. A password step with no carried username offers under
an empty username only when the site has no saved login (P), and never under S.

## 4. A Credential Provider extension

What it would do: Plain's passwords appear in the iOS keyboard's bar in every app and browser
(`ASCredentialProviderViewController`, identities in `ASCredentialIdentityStore`), and since
iOS 26.2 iOS can hand Plain passwords to save (`SupportsSavePasswordCredentials`, **SDK**).
Firefox, DuckDuckGo and Brave each ship one (**Source**: `firefox-ios/CredentialProvider`,
`apple-browsers/iOS/AutofillCredentialProvider`, `brave-ios/App/AutoFillProvider`).

- **Cost:** a fifth extension target with its own UI (list, search, Face ID, empty and locked
  states) inside a tight memory limit; the capability `AutoFill Credential Provider`
  (self-serve); a Keychain group shared by the app and that extension only, and moving the
  items into it; keeping the identity store in step with every save, delete and sync arrival
  (iCloud Keychain gives no change notice, so on each foreground); the user must turn Plain on
  in Settings > General > AutoFill & Passwords (iOS 18's `ASSettingsHelper.
  requestToTurnOnCredentialProviderExtension` shows a system prompt, one request per 10
  seconds, **SDK**).
- **Risk:** it makes Plain a system password manager: its fills go into other apps, matched by
  iOS's own domain rules (registrable domain and app associations), not Plain's exact-site rule.
  Review treats it as a password manager.
- **Recommendation:** not in v1, and only under P. Under S it has no purpose. Under P it is the
  only cure for "my password is in Plain but not in Safari", so it is the last step, decided
  after the in-app store has shipped. When it is on (`ASCredentialIdentityStore.state.
  isEnabled`), Plain's own capsule stops showing: its logins are in the keyboard's bar.

## 5. Threat model

| Threat | S | P |
|---|---|---|
| **Malicious page** steals a saved password | Holds none | Gets one only after a tap and Face ID on that exact https site; no globals or handlers in its world; nothing fills on load, so the invisible-form harvest (Princeton, "No boundaries", 2017) has nothing to take |
| **Compromised site** (XSS, a hostile third-party script in the real page) | Reads what the user types, as today | Reads the password once the user fills it, as with any manager or typing. It cannot trigger a fill |
| **Malicious page** makes Plain save junk | Can forge "typed" (§1.1): an offer naming its own site; the user must tap; iOS's sheet | Same; lands under its own site key only; a saved password is never replaced without Update and Face ID; the replaced one is kept |
| **Malicious page** learns that a login exists | No | The capsule is native; the script returns nothing to the page; a fill's timing is the user's |
| **Malicious iframe** (ad, widget) | Its sent forms are ignored | No fill, no capture in a frame of another origin, a sandboxed frame or a `srcdoc` one |
| **Page embeds the real site** to borrow its fill | n/a | The real site is another origin: no fill |
| **Form posts to http or another site** | No offer for an http action | No fill, no offer for an http action. A cross-site https action is the site's own choice (single sign-on does it) |
| **Lookalike domain** | iOS's bar shows nothing | Exact site key: no capsule |
| **Subdomain takeover / user-content host** | iOS's rule | Exact host: a sibling gets nothing |
| **Shoulder surfing** | n/a | Dots until tapped; hides on resign active; app-switcher cover; an offer never shows a password |
| **Phone taken while unlocked** | iOS's Face ID per fill | Face ID per fill, per Update and to open Passwords; grants die on background; clipboard 60 s, local. Adding a new login needs no ask (it reads and destroys nothing). With the passcode the thief has everything, as with iOS Passwords |
| **Phone taken while locked** | n/a | Passwords: the `WhenUnlocked` key is not in memory. Sites and usernames: assume readable by forensic tools after first unlock (§2.1) |
| **Backup extraction** | n/a | Unencrypted backup: Keychain items stay wrapped by a device key. Encrypted backup: protected by its password. Plain's container holds no password (export and import copies are protected, short-lived and outside what Plain keeps) |
| **Compromised Plain server** | Sees nothing | Sees nothing: the feature makes no request |
| **Compromised iCloud** | Apple's | iCloud Keychain end-to-end encryption |
| **Extensions of Plain** (they parse outside input) | n/a | Not in their Keychain group; checked by entitlements and a device probe |
| **Code running as Plain** | Sees a password between the page and the system call | Can read every saved password while unlocked: the lock is not a boundary against it. No third-party code in the app; web content runs in WebKit's processes |
| **Sync conflict** (two devices change one login offline) | iOS's | One item per site and username; iCloud Keychain keeps one version and which one is Apple's rule, not Plain's. The other version is gone. Accepted: a site's password can only be changed online, so two different new passwords for one login on two offline devices means one of them was never the site's; the next sign-in with the right one offers Update. Keeping every revision as its own item and merging them was weighed and left out (a merge protocol for a case iCloud Keychain's own passwords have too). A delete can lose to a later edit elsewhere and the login come back. Never a half item: every change is one write of one item, a rename included |
| **Newer Plain's format** | n/a | Listed, refused before Face ID, never written over |
| **Export file** | n/a | Complete protection, not backed up, swept on foreground and launch once 10 minutes old; what the user shared is out of Plain's hands, and the sheet says so |

## 6. App Review, privacy, settings

- **Entitlements:** S and P need none beyond what Plain has. The extension (later) needs the
  AutoFill Credential Provider capability.
- **Review notes:** S: "Save Password uses `ASCredentialDataManager` (iOS 26.2) with the
  web-browser entitlement; Plain stores no passwords." P: "Passwords are stored in the device
  Keychain and synced by the user's iCloud Keychain. Plain's server receives nothing." Under S
  with a toast, a Save that iOS turns into nothing (AutoFill off) must not look like a dead
  button: the probe decides the wording, and whether the toast may exist at all.
- **Export compliance:** unchanged: no cipher of Plain's own.
- **Privacy label:** nothing about passwords is sent to Plain's server, so nothing is added to
  what Plain collects.
- **Privacy policy (docs/privacy.md), sentences to add.**
  - S: "**Passwords:** when you sign in to a site with a password you typed, Plain may offer to
    save it. If you agree, Plain passes it to iOS for the password manager you turned on in the
    Settings app; iOS decides whether and where it is saved, and Plain is not told. Plain keeps
    no copy and sends it nowhere else. Until then the password is held in memory only, for at
    most two minutes. Plain never offers in a private tab."
  - P: "**Passwords:** passwords you save in Plain are kept in your phone's Keychain. If iCloud
    Keychain is on, it carries them to your other devices end-to-end encrypted. Plain's server
    never receives a password, a site or a username. Plain offers to save a password after you
    typed it and sent the sign-in form (held in memory only, for at most two minutes, until you
    answer), never in a private tab, and keeps nothing if you don't tap Save. A saved password
    goes to a website only when you tap its suggestion and iOS has checked Face ID, Touch ID,
    Optic ID or your passcode, and only on the exact secure (HTTPS) site it was saved for; the
    site and its scripts can then read it, as if you had typed it. Copy Password puts it on this
    phone's clipboard for one minute. Export writes a file anyone can read; Plain deletes its
    own copy soon after, and cannot delete the one you shared. Delete a password in Settings > Passwords; iCloud Keychain then
    removes it from your other devices. Clear History and Data leaves passwords alone."
  - P also changes the import sentence: "Passwords in Safari's export, or in a passwords file
    from Chrome, are added to your passwords in Plain when you import from Settings > Passwords;
    payment cards are set aside unread."
- **No setting.** Nothing to turn on. With nothing saved, nothing shows. The offer goes quiet
  for 30 days after three passes. There is no "never for this site" list (it would be a list of
  sites the user signs in to). P adds one Settings row, Passwords, which is a screen, not a
  switch. No switch is unavoidable.

## 7. Build plan

Nothing of this lane merges into `dev` before step 0 has run and the owner has decided D1.
Every step: tests failing first where practical, `scripts/check.sh`, lint, one adversarial Codex
round and, for steps that touch secrets or the page, Neon in parallel.

| # | Step | Tests and gates |
|---|---|---|
| 0 | **Device probe of the system save** (the lead, on the TestFlight id; decides S, P or nothing): a Debug-only action that calls `ASCredentialDataManager.save` for a test site, and a plain sign-in form on a test page. Read: does iOS ask by itself on a sent form; what the call shows; AutoFill off; a third-party manager; two managers; an already saved password; Cancel; a bad scope's error | Result in docs/research/notes.md. **D1 after this** |
| 1 | **P storage layer** (built in this run, on the branch, not wired, not merged): `PasswordSite`, `LoginID`, `SecretText`, `PasswordValue`, `PasswordStore` over a Keychain seam, `PasswordUnlock` grants, `FixedChoices`, signpost. No UI, no script. Tests use the in-memory Keychain only; nothing touches a real Keychain | BrowserCoreTests and StorageTests on macOS. Codex + Neon |
| 2 | **Page side:** classifier, the typed-by-hand chain, sent-form report, the pending save, the "looks signed in" test. Under S it ends in the system call (with or without the toast, by the probe); under P in the toast and the store | WebEngineTests fixtures: typed, filled, pasted, inserted whole, forged with `execCommand`, React-controlled, cleared on submit; failed sign-in; script-sent; two-step; one-time codes; frames, sandbox, `srcdoc`; http action; private. UI test and matrix for the toast. Device check of §1.1's facts. Codex + Neon |
| 3 | **P fill:** capsule rows for logins, Face ID, the bound fill | Engine tests for every §3.3 rule, each with its attack page; UI tests; matrix; Codex + Neon + design round |
| 4 | **P Passwords screen:** list, search, view, copy, edit, delete, add, previous password, lock and cover | FeatureUITests, UI tests, matrix keyboard-up on every row, design round |
| 5 | **P wiring and the real Keychain:** the app's own group, the store made at launch, a Debug probe on the test phone: group, sync flag, `WhenUnlocked`, a read from each extension finds nothing, sync plus access control refused or not, a rename (the account changed by `SecItemUpdate`) arriving on a second device, list time at 2,000 items, Apple Account sign-out and switch | The lead's device pass. Before this step no user's password is written |
| 6 | **P import and export** | BrowserImportTests (Safari zip, Chrome CSV, hostile CSV: huge fields, formulas, bad encodings, zip bombs), export file lifecycle |
| 7 | **P Credential Provider extension** (D5) | Its own design note first |

Steps 3 and 4 ship together with 5 (a store nobody can see is not shipped to users). Under S,
steps 1 and 3 to 7 are not built and step 1's code is dropped with the branch.

## 8. Review (round 1, 2026-12-09)

Codex and Neon each reviewed the first draft adversarially, in parallel, without seeing each
other (`build/passwords-proof/reviews/design-1-codex.md`, `design-1-neon.md`). Codex: 19
blocking, 3 minor; step 1 safe to build as isolated, unwired, unmerged code. Neon: 21 blocking,
3 minor; step 1 not safe to build: probe first, and fix the storage spec. What changed:

| Finding (who) | Handling |
|---|---|
| "Typed by hand" does not mean "has no manager"; P nags people who use iOS Passwords and type one password (Codex 1, Neon 4) | Real, and not fixable under P. §1.1 now says what can be promised; it is the main reason for D1 = S |
| The typed test can be forged (`execCommand`), fooled by silent writes, and a manager's keyboard looks like typing (Codex 2, Neon 3, 4) | The chain rule, one character per insert, the value taken at the last typed event, a native keyboard check; the forgery's reach is stated |
| "iOS fills this" suppression: unreliable, forgeable, stale, nowhere to keep it (Codex 3, Neon 5) | Removed |
| S unproven: double prompts, silent failure, already-saved (Codex 4, Neon 1) | §0: nothing decided before the probe; three outcomes; no toast when iOS asks; no fallback to P on error |
| Wrong host after redirects; the toast hid the real host (Codex 5, Neon 2) | Saved and shown for the exact origin typed on (§1.2, §3.4) |
| "Sign-in worked" is a guess; one-time codes; Cancel and links counted as a send; background dropped two-factor sign-ins (Codex 6, 7, Neon 17) | §3.1, §3.4 rewritten; claims cut to what holds |
| Update could destroy a working password with no ask (Codex 12, Neon 9) | Update needs Face ID; the replaced password is kept; adding stays without an ask |
| Change-password and two-step forms could save under the wrong or an empty username (Codex 7, Neon 18) | §1.3, §3.4 |
| A fill hands the password to the page's scripts; event carried the value (Codex 8) | Stated in §3.3, §5 and the privacy text; no value in the event |
| Fill binding across Face ID; certificate exceptions (Codex 9) | §3.3 |
| The unlock was a copyable value with a 60 s life; `.manage` could live forever (Codex 11, Neon 10) | Store-owned grants, used up atomically, 10 s, a 15-minute ceiling, a lock generation |
| Sync plus access control: the cited reason was wrong or unproven (Codex 10, Neon 22) | Reworded to what the sources say; a device probe decides (§2.3, step 5) |
| Sync is not loss recovery; delete can come back; rename was two writes (Codex 13, Neon 11) | Claims cut; previous password kept; rename is one Keychain update |
| Reinstall, account switch overpromised (Codex 14) | §2.2 |
| The limit under sync and updates (Codex 15, Neon 12) | A limit on adding only |
| Access group must be proven and on every call (Codex 17, Neon 7) | Entitlements checked; one query function; device probe before any user's password |
| Memory and screen claims overstated; JSON made strings (Codex 18, 19, Neon 21) | §2.4 rewritten; the value is bytes |
| Attributes are not protected like values while locked (Neon 8, Codex 19) | §2.1, §5 |
| Stale cache; unknown format found only after Face ID (Neon 12) | No cache; format checked before the ask |
| Saved password filled into new and confirm fields (Neon 13) | Never (§1.4, §3.3) |
| `https` page posting to `http` (Neon 14) | Checked for fill and offer |
| Sandboxed and `srcdoc` frames (Neon 15) | §3.3 |
| Hidden password field on a username-focused fill (Neon 16) | Stricter test for the password field; the hole that stays is named |
| Quiet rule could never be undone and shared AutoFill's count (Neon 6) | Own count, 30 days |
| Import and export: extra files, partial results, share race, CSV quoting (Codex 20, Neon 19) | §1.6 |
| Privacy sentences promised what Plain can't know (Codex 21, Neon 20) | Rewritten |
| Username identity: U+001F, empty, normal form (Codex 16, Neon 11) | Control characters refused, NFC, first-separator split; case kept on purpose |
| Capsule against the system's bar (Neon 23) | §1.4: rides `keyboardLayoutGuide`, checked in the matrix at step 3 |
| Plan: step 1 before the probe; "lands on dev" contradiction (Neon 24, Codex 22) | Probe is step 0; nothing merges before D1. Step 1 is still built in this run because the owner's standing decision is P and the lane was told to; it is unwired and unmerged, and dropped if D1 = S. Neon's objection to building it at all before D1 stands as its view |

### Round 2

Each reviewer was asked what was still open, what the revision broke, and whether step 1 is
safe to build and worth building before D1 (`design-2-codex.md`, `design-2-neon.md`).

| Finding (who) | Handling |
|---|---|
| P still asks people who use iOS Passwords, and shows two suggestions when both hold a login; saying so does not close it (Codex 1) | Agreed: it can't be closed inside P without a switch that is off by default. It is D1 |
| S: one probe can't promise one prompt for every manager and setting; an unasked call could save or replace silently (Codex 2) | Plain never calls without the user's tap on its own offer; "Save…" where iOS asks too (§0) |
| Trimming and NFC could merge two usernames and fill another than was typed (Codex 3; Neon had asked for NFC in round 1) | No normalization; trimming of outer spaces stays |
| The format byte is in the value, lists can't see it; a change after sync must check again (Codex 4) | The store reads the value itself before the ask and inside every change (§2.1); in the code and its tests |
| One "previous" does not save two offline updates (Codex 5) | Accepted with its reason (§5) |
| Once per site and username per launch would block the correcting offer (Codex 6) | Per site, username and password (§1.2) |
| The Passwords screen's unlock replaces a password without a new ask (Codex 7) | Kept, and said (§1.3): the screen already shows every password |
| Export's timed delete can't run while suspended; import copies after a crash (Codex 8) | A sweep on foreground and launch, no backup, no promised minute (§1.6, §6) |
| Step 1: safe to build now, yes; worth building before D1, no (Codex 9) | Built on the lane's order; unwired, unmerged, dropped under S |

Neon, round 2 (it read the text before the Codex round 2 changes above):

| Finding (Neon) | Handling |
|---|---|
| 1, 2: the store reads values nobody unlocked (format check, new/same/differs); a guess oracle, and impossible under a Keychain-enforced ask | Kept, with the reason and the exit (§2.3). The two reviewers disagree here; this is the lane's call |
| 3: a broken chain was not said to disqualify; hidden-field forgery; composition; one page using up the quiet count | §1.1, §1.2 |
| 4: S: a silent no-op with AutoFill off; the quiet count under a direct call; title and path | Always Plain's tap first (so the count works); AutoFill off is a probe item for D1; exact host, empty path, no title (§0) |
| 5: `formaction`, `form=`, fields with no form | §3.3 |
| 6: a same-origin frame inside another site's frame; a frame navigating while Face ID is up; certificate exceptions cached for the session | §3.3 |
| 7: export's ask before its warning; the clock; the system sheet left up after a lock | §1.6, §2.3; `lock()` takes the sheet down in the code |
| 8: no capsule on a change form's current-password field; new must equal confirm | §1.3, §1.4 |
| 9: site and value format underspecified; direction overrides in usernames; the "emptied buffer" claim | §2.1, §2.4; overrides refused in the code |
| 10: "Previous password" must be masked like the password | §1.5 |
| 11: a synced rename is unproven | Step 5's probe |
| 12 to 15: in-place two-step sign-ins; pending save on Back and Reload; empty-username fill; import picker copies; one ask with the Keychain's guard | §3.4, §1.4, §2.3; the picker opens files in place at step 6 |
| Step 1: no safety reason to wait for the probe; safe once §2 was patched; not worth building before D1 | §2 patched. Both reviewers say "not worth building before D1"; it was built on the lane's order and is dropped under S |

### Code rounds (step 1)

Codex and Neon each reviewed the storage layer's diff adversarially, in parallel, three times
(`build/passwords-proof/reviews/code-1-*.md`, `code-2-*.md`, `code-3-*.md`). Found and fixed:

| Finding (who) | Fix |
|---|---|
| A one-time unlock survived a wrong first use on a manage-only call (both, round 1) | Every call uses the unlock first; a wrong use spends it. The tests try the unlock's own use afterwards |
| `lock()` left the system's ask on screen; a lock could land before the ask started (both) | Asks are held from before they start; a lock, a vanished passcode or a caller that gives up cancels them (`LAContext.invalidate()`); `lock()` is synchronous |
| Sync could turn an item into a newer format between the store's read and its write (Codex) | The format is also the item's `kSecAttrType`; replace and rename are one update that matches only this build's format |
| `SecretText` could be freed, and wiped, while being read (Neon) | Every read holds it alive; `timingsafe_bcmp`; no intermediate array |
| The account was split by `range(of:)`: a username starting with a combining mark vanished from every list (Neon) | Split, equality and hashing by Unicode scalars; the in-memory Keychain keyed by bytes |
| `PasswordSite` took any colons and hex for an IPv6 address, kept two spellings apart, read the address with two parsers (Neon) | One parse; `inet_pton` and `inet_ntop`; bad ports and empty user names refused |
| Passwords that are not text, or past the limit, were accepted and stored items like them returned (both) | Checked in place when adding and when reading |
| `make(isolated: false)` reached the real Keychain in an isolated launch (Codex) | Isolation can only be added by the caller |
| The passcode was checked after the unlock was used; `isAvailable()` and an ask's `.noPasscode` left old unlocks alive (Neon, Codex) | Passcode first; any sight of a missing passcode ends every unlock and ask |
| Rename: returned early for a login that is gone; trusted the format mark alone (Neon, Codex) | Checks the item and its value first |
| A caller's cancelled task still got an unlock and left the sheet up (Neon) | Cancellation takes the ask down and gets `.cancelled` |
| `.full` before `.exists`; `saveState` offered what `add` would refuse; unexpected Keychain results read as empty; whole-store reads for one login; copies left by buffer growth and autorelease (Neon) | Each fixed |
| Round 3: a caller cancelled after the yes but before the unlock was recorded still got one; cancellation was checked before passcode loss; short values were copied when bridged; the scripted ask read its answer before its hook (both) | The give-up flag is read on the queue and again before hand-over, and a late unlock is taken back; passcode loss first; the value's buffer is never copied and wipes itself. Fixed after the last round, so these four fixes were tested, not re-reviewed |

Left as it is, with the reviewer's objection: a replace is conditional on the item's format, not
on a per-write revision, so a same-format change that sync installs inside the one Keychain call
between the store's read and its write is overwritten (Codex, round 2). iCloud Keychain settles
such a conflict by its own rule on either side of that window, so a local compare-and-swap would
not make the outcome safe; §5 says what is lost.

## 9. Decisions for the owner

| # | Question | Recommendation |
|---|---|---|
| D1 | After the probe (step 0): save into iOS's own manager through the new system call (S), or into Plain's own store (P, the 2026-12-09 decision made before this API was known)? | **S** when the probe allows it. Only S keeps "no nag for people who use iOS Passwords". P if the probe fails |
| D2 | (P) Sync by iCloud Keychain, with Face ID asked by Plain's store rather than by the Keychain (a synced item can't have the Keychain's own ask)? | **Yes.** The alternative is passwords that stay on one phone |
| D3 | (P) "Account" means the Apple Account: no password ever goes to Plain's server, even encrypted. Android would need a later, separate decision | **Yes** |
| D4 | Private tabs: never offer to save; (P) fill saved logins | **Yes**, the card rule |
| D5 | (P) A Credential Provider extension, so Plain's passwords work in Safari and apps | **Later**, after the in-app store ships |

Chosen without asking (reversible): exact-site matching; https only; no frames of another
origin; no strong-password suggestion; no passkey storage; Face ID on every fill and every
Update; the replaced password kept one step back; 60-second local-only clipboard; 2,000 logins;
no "never for this site" list; quiet for 30 days after three passes.
