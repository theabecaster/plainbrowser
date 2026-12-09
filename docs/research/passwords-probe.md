# Passwords: the device probe (2026-12-09, passwords lane)

Owner, 2026-12-09: passwords go the iOS route first (S in docs/research/passwords-design.md §0:
hand the save to iOS with `ASCredentialDataManager.save`), with a device test on the spare
iPhone 14 Pro; Plain's own store (P) only if the test fails. This is that test: what it asks,
how to put it on the phone, what a person taps, and what each result means.

Nobody has run it yet. The lead runs it; a person holds the phone (the system's sheets need a
tap).

## The two questions

1. **Does iOS 27.2 already ask by itself** to save a password when a form is sent in a browser
   that holds the web-browser entitlement? If it does, nothing needs building.
2. **Does `ASCredentialDataManager().save(password:for:title:anchor:)` work** for such a browser,
   for a site that is not an associated domain: does it throw, does iOS show a sheet, does the
   login land in the Passwords app?

Neither can be answered in a simulator (it has no AutoFill bar) or by Plain Dev (it signs
without the entitlement).

## The command

```
~/.claude/scripts/plain-remote.zsh device passwords 'scripts/password-probe.sh install'
```

Read the report off the phone afterwards, and remove everything:

```
~/.claude/scripts/plain-remote.zsh device passwords 'scripts/password-probe.sh report'
~/.claude/scripts/plain-remote.zsh device passwords 'scripts/password-probe.sh uninstall'
```

From the `passwords` worktree. `relaunch` launches the installed probe again without building.
`uninstall` removes the app and its data from the phone and the build from this Mac; after an
`install --over` it refuses (below). One thing is left for a person: the entry `plain-probe` at `example.com`
in the phone's Passwords app, if a save went through (Passwords > search "example" > Delete).

## Over the owner's own Plain (owner, 2026-12-09)

The owner chose to run the probe on his own phone, over his TestFlight Plain: same bundle id,
so the probe build sits on his real data container until he updates from TestFlight again.

```
~/.claude/scripts/plain-remote.zsh duo passwords 'PLAIN_DEVICE=<his phone's id> scripts/password-probe.sh install --over'
```

(`duo` is the queue's lock for his phone; the id comes from `xcrun devicectl list devices` and
goes in the command, since `scripts/local.env` names the spare phone. `relaunch` and `report`
take the same `PLAIN_DEVICE`.)

- **Never uninstall it.** Removing the app deletes his real Plain data. `install --over` leaves
  a mark (in `build/password-probe/` and in the repository's shared git folder, per phone), and
  `uninstall` refuses while either is there. The way back is **updating Plain from TestFlight**
  on the phone: that replaces the build and keeps the data.
- **The tree must be current.** Merge `origin/dev` first: an older tree must never be the code
  in front of a newer database. (The probe launch opens none of his stores; this is for the
  case every guard below fails.)

### The guard (`TestBuildGuard`)

A Debug build with the production bundle id on a device is a guarded build. It runs in one of
two ways and no other:

| How it was opened | What runs |
|---|---|
| With both `-PlainPasswordSaveProbe` and `-PlainInMemoryStore` (the script's launch) | The app, in an isolated in-memory launch, with the probe over it |
| Any other way: its icon, a link from another app, a notification, a widget, a Shortcut, a background launch, a silent push, one argument without the other, `-PlainTestStore` | One screen, "Test build. Open it from the Mac.", and none of the app |

- **Where:** `Plain/main.swift`, before anything of the app's exists, picks `StoppedAppDelegate`
  for a stopped launch. UIKit makes the real `SceneDelegate` for a scene session it restores
  whatever the app delegate says, so every scene callback there returns first too, and the
  delegate no longer reaches the app's services when it is made. `AppServices.shared`, the one
  door to the database, the stores, Messages, iCloud sync and the share inbox, ends the process
  if a stopped launch ever reaches it: a crash touches nothing.
- **A stopped launch does not:** open a database or run a migration; read or write the App
  Group; start iCloud sync (a development-signed build would talk to CloudKit's Development
  environment with production change tokens); start Messages or call its server; register for
  push or set a notification delegate; read or write the Keychain, the defaults or the scene
  sessions (his windows restore as they were); index Spotlight or reload widgets. It registers
  one thing: an empty handler for the background task the Info.plist names, which iOS insists
  on, and which ends at once.
- **The probe launch** is test isolation's in-memory mode, the mode UI tests already run in on
  the owner's phone (`scripts/lib/check-isolation.zsh` enforces it file by file). The database
  is in memory; tab state, thumbnails, downloads, tips, the App Group stand-in and Messages'
  files go to a new folder in the app's temporary directory; defaults go to a separate suite,
  emptied at launch; website data goes to a separate store; the Keychain stores are in-memory
  stand-ins; iCloud sync, push, Spotlight, widgets, Handoff and Shortcuts are off; the scene
  session is read from the test defaults, never written.
- **What it does write, none of it his:** that temporary folder and the probe's report
  (`tmp/`), the test defaults suite, the separate website data store (cookies of the test
  sign-in in step 3), and the system's URL cache. All in the same container, beside his files,
  not in them; they stay after the TestFlight update until iOS clears `tmp` (the website data
  store and the suite stay for good: a few hundred kilobytes).
- **The one thing it writes outside:** the login `plain-probe` at `example.com` in his real
  password manager, on his tap on Call Save. That is the test.
- **The extensions in the build** run on their own, without launch arguments, so they have no
  probe mode: in a guarded build the share extension shows "Test build. Sharing is off." and
  Close (no session, no Keychain, no App Group, nothing sent or saved), and the notification
  extension passes a push through as it came (no key read, nothing fetched). The widgets are
  left as they are: they only read the favorites file and write nothing; a tap on one opens
  the stopped screen.
- **While the probe build is installed:** Plain on that phone does not browse, sync, receive
  messages or show message previews, and Share to Plain is off. Messages sent to him wait on
  the server. Everything comes back with the TestFlight update.
- **Not guarded, by nature:** what iOS itself does when a development-signed build replaces a
  TestFlight one (the push token changes; the next TestFlight launch registers again, as every
  launch does), and whether the TestFlight update keeps the container. An update over the same
  bundle id from the same team keeps it; nobody here has done this exact round trip.
- **Side effect elsewhere:** any Debug build with the production id on a device is guarded,
  so a build run straight from Xcode onto a phone without the `.dev` suffix now shows the
  stopped screen. That build had the same danger. Plain Dev, Release builds and simulators are
  not guarded.

## What gets installed, and how it is signed

- **A Debug build of this tree under the production bundle id**
  (`dev.abrahamgonzalez.plainbrowser`), the one id Apple granted the entitlement to
  (2026-12-02). Debug, because the probe is compiled only there. No `PLAIN_BUNDLE_SUFFIX`, so it
  signs with `Plain/Plain.entitlements`, which holds `com.apple.developer.web-browser`.
- **Signed for development, by Xcode's automatic signing**
  (`Config/Signing.xcconfig`: `CODE_SIGN_STYLE = Automatic`; the team from the gitignored
  `Config/Signing.local.xcconfig`; `-allowProvisioningUpdates`). Xcode makes or refreshes a
  development profile for the production App ID and its three extensions. No signing secret,
  xcconfig or project file changes; the values are passed on the command line:
  `-configuration Debug PLAIN_BUNDLE_SUFFIX= "PLAIN_DISPLAY_SUFFIX= Probe" PLAIN_DEV_AUTH_SECRET=`.
- **Can a development profile carry the entitlement?** It should: a managed capability that is
  ticked on the App ID (the owner did that for TestFlight; the memory note of 2026-12-02) goes
  into every profile Xcode makes for that App ID, development included, and the App ID's other
  capabilities (iCloud, push, Sign in with Apple, associated domains, the App Group) are the
  ones the App Store build already uses. Not proven for this team until the build runs. The
  script checks: after the build it reads the app's signature and refuses to install unless
  the key is in it.
- **No TestFlight app and no Apple ID on the phone are needed.** The build goes over the wire
  (`devicectl device install app`). The phone only has to be registered to the team, which it
  is (Plain Dev installs on it).
- **Beside Plain Dev, never over it.** Plain Dev is `…plainbrowser.dev`: another bundle id,
  another container, App Group and Keychain group. Its data is not touched. The probe shows as
  "Plain Probe" on the Home Screen.
- **It would replace a TestFlight install of Plain** on that phone (same bundle id). The script
  lists the phone's apps first and stops if that id is there; `install --over` is the override
  ("Over the owner's own Plain", above).
- **It touches nothing of Plain's own.** It launches with `-PlainInMemoryStore` (test
  isolation): an empty in-memory profile, no iCloud sync, no Messages, nothing written to disk
  but the probe's report in the app's temporary folder. The build names the production Messages
  server (no suffix), and isolation is what keeps it from ever calling it; the dev sign-in
  secret is left out of the build (`PLAIN_DEV_AUTH_SECRET=`).

### If signing fails

"Provisioning profile … doesn't include the Default Web Browser capability" means the
development profile did not get the key. Then:

1. Developer portal > Identifiers > `dev.abrahamgonzalez.plainbrowser` > Additional
   Capabilities: check Default Web Browser is ticked (the owner's step), and run install again.
2. If it is ticked and development profiles still lack it, the grant is for distribution only.
   Then the probe must ride a TestFlight build: the probe's `#if DEBUG` gate would have to
   become a launch argument in a Release build, which is a decision for the owner (it ships
   test code to TestFlight users, hidden behind an argument). Not done here.

## On the phone, before starting

- A passcode is set (iOS keeps no passwords without one; the probe's third line says).
- Settings > General > AutoFill & Passwords: "AutoFill Passwords and Passkeys" on, with
  Passwords ticked. Later runs repeat with it off, and with another manager ticked.
- In the Passwords app, nothing saved for `example.com` (delete an old probe entry).

## What the person does

The probe opens by itself: a few buttons, a log, and room for a test form. The log is also the
report the lead pulls. After every step, tap **iOS Asked** or **iOS Did Not Ask**: the log
can see that Plain went inactive, but only a person can see a prompt.

**Step 1: does iOS ask by itself? (sign-in form)**

1. Tap **Sign-in Form**. A page for `https://example.com` shows (the page is the probe's own
   text; nothing goes over the network).
2. Tap the Username field. Look at the keyboard's bar: is there a Passwords key? Type
   `plain-probe`.
3. Tap Password, type any made-up password by hand, tap **Sign In**. The page goes blank
   (the form went to `about:blank`).
4. Watch for a few seconds: does iOS show "Save Password?" (a sheet or a banner)? Tap **iOS
   Asked** or **iOS Did Not Ask**. If it asked, tap Not Now.

**Step 2: the same for a sign-up (new password)**

5. Tap **Sign-up Form**. Tap New password: does the keyboard offer a strong password? Type
   one by hand in both fields, tap **Sign Up**. The page says "Signed up (the form is gone)".
6. Watch, then **iOS Asked** or **iOS Did Not Ask**. If it asked, Not Now.

**Step 3: a real site, in a real tab (Plain's own scripts in the page)**

7. Tap **Use Browser**. In the address field open `the-internet.herokuapp.com/login`, a public
   page made for testing sign-ins. Type `tomsmith` and `SuperSecretPassword!` (its published
   test login; nothing of anyone's), tap Login. It lands on "Secure Area".
8. Watch for a save prompt. Tap **Probe** (top right), then **iOS Asked** or **iOS Did Not
   Ask**. If it asked, Not Now.

**Step 4: the system's save, called by Plain**

9. Tap **Call Save**. Plain asks iOS to save `plain-probe` at `example.com` with a random
   password (the log shows its last four characters).
10. If a sheet shows: read its words, note them, tap its save button. Then **iOS Asked**. If
    nothing shows, **iOS Did Not Ask**. The log gains a `save:` line: returned or ERROR, how
    long, and whether Plain went inactive.
11. Open the Passwords app: is `plain-probe` at `example.com` there, with a password ending in
    those four characters? Tell the lead yes or no.
12. Back in the probe, tap **Call Save** again (a second password for the same login): does
    iOS ask to update, save without asking, or do nothing? Answer with the buttons, and look
    in Passwords again.
13. Once more, and tap the sheet's cancel: the `save:` line should say canceled.

**Step 5: two more settings (each: Call Save, answer, look in Passwords)**

14. Settings > General > AutoFill & Passwords > turn "AutoFill Passwords and Passkeys" off.
    Call Save.
15. If another manager is on the phone (1Password, Bitwarden): tick it instead of Passwords,
    Call Save; then tick both, Call Save. Skip if none is installed.

Then the lead runs `report`, and `uninstall`. Put the settings back.

## What the results mean

| Result | Meaning for the plan |
|---|---|
| **Step 1, 2 or 3: iOS asked by itself**, and a login saved that way is in Passwords | **Nothing to build.** iOS already does it for an entitled browser. Close the lane; fix the docs that say it can't. If it asks in steps 1 and 2 but not in step 3, Plain's page scripts are in iOS's way: that is a bug to find, not a feature to build |
| iOS did not ask by itself; **Call Save returned without error, a system sheet showed, and the login is in Passwords** | **S, fully.** Plain detects a hand-typed sign-in (design §3) and, on the user's tap on Plain's own offer, calls the system's save. The button reads "Save…" because iOS asks once more in its own sheet |
| iOS did not ask by itself; **Call Save returned without error, no sheet, and the login is in Passwords** | **S with Plain's offer as the only question.** Plain's toast is the consent; the call saves quietly. The button reads "Save" |
| Call Save returned without error, **no sheet, nothing in Passwords** (with AutoFill on) | **S fails: P.** The call is accepted and does nothing for a browser. Apple's documentation says a return only means the request was well formed |
| Call Save **threw** `failed` (1004), `unknown` (1000) or `notHandled` (1003) with AutoFill on and Passwords ticked | **S fails: P**, unless the error names a fixable cause (the build lacks the entitlement: the probe's second line and the script's signature check say). Send the exact domain, code and text to the lead |
| Call Save threw `canceled` (1001) only when the person cancelled (step 13) | As expected. Plain treats it as "no" and says nothing |
| **Step 12** (second save): iOS offers Update, or replaces quietly | S covers the update flow with the same call. If it makes a second entry for the same login, note it: Plain can't tell a new login from a changed one under S, and iOS makes duplicates |
| **Step 14** (AutoFill off): the call throws, or returns and saves nothing | Either is fine for S: a person who turned password AutoFill off wants no saved passwords. If it throws, Plain can stop offering for the session; if it returns silently, Plain's Save does nothing there and can't know (design §0). Not a reason for P by itself |
| **Step 15** (another manager): the save lands in the manager that is ticked, or in both | S serves people with other managers too. If it only ever lands in Passwords, say so in the privacy text |
| The keyboard's bar shows no Passwords key in step 2 | The entitlement is not in effect on this build; nothing else in the run counts. Check the signature |
| The keyboard offers a strong password in step 5 | A bonus: note it. The design assumed iOS gives a third-party browser none |

**Pass for S:** no ask by itself, and Call Save puts the login in the Passwords app with
AutoFill on (with or without a sheet). **S is not needed** if iOS asks by itself. **Fail (P):**
the call throws for an entitled build, or returns and saves nothing.

## What the log looks like

```
  0.0  probe: iOS 27.2, bundle dev.abrahamgonzalez.plainbrowser
  0.0  entitlement (by bundle id): yes
  0.0  passcode: set
  0.0  api: available (ASCredentialDataManager, iOS 26.2+)
 12.4  form: signIn at https://example.com/ (type by hand; note what the keyboard's bar offers)
 12.6  page: loaded https://example.com/
 20.1  page: field probe-password changed (insertText)
 24.8  page: signIn form sent (does iOS ask to save? answer with the buttons)
 31.0  PERSON: iOS showed nothing after: signIn form sent
 40.2  save: calling ASCredentialDataManager.save for plain-probe @ https://example.com (password ends 3f9a)
 40.3  app: went inactive (after: Call Save)
 46.9  app: active again
 46.9  save: returned without error after 6.7 s; Plain went inactive during the call (a system sheet took over)
 50.3  PERSON: iOS showed a prompt or sheet after: Call Save
```

The `field … changed (insertText)` lines are a second result: they show how typing, the
keyboard bar's fill and a manager's fill each reach the page (the design's "typed by hand"
test, §1.1, rests on the bar's fill arriving with no `inputType`). To see it, save a login
in step 4, open the Sign-in Form again, fill it from the keyboard's bar, and read the line.

## What was checked without a phone

- `TestBuildGuardTests` (BrowserCoreTests): every combination of build, bundle id, arguments
  and override; the extensions' rule. `TestBuildGuardTests` (UI test, simulator, the guard
  switched on by `PLAIN_TEST_BUILD_GUARD=1`): a launch without the probe shows only the
  stopped screen; with both arguments the probe runs.

- `PasswordProbeTests` (UI test, simulator): the probe comes up with `-PlainPasswordSaveProbe`,
  its form loads at `https://example.com/` and reports a send, Use Browser and Probe switch.
  It never taps Call Save: an isolated test run writes to no password manager.
- `PasswordSaveProbeTests` (BrowserCoreTests): the report's lines and what each error code is
  taken to mean; the forms send nothing anywhere and never read a field's value.
- The probe is compiled in Debug builds only (`#if DEBUG`), and shows only with its argument.
