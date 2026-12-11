# Locked private browsing: what Safari does (2026-12-02)

Owner, 2026-12-02: "support for private mode we should hide the web view content when in the app
switcher and require touch id or face id respectively (watch the copy on devices as each is
available) to open the private mode once there's at least one tab in it or whatever safari does
now. also a cold start never starts in private tabs ever"

## Safari on iPhone and iPad (iOS 17 and later)

- **The setting.** Settings > Apps > Safari > Privacy & Security: "Require Face ID to Unlock
  Private Browsing" ("Require Touch ID …" on Touch ID models, "Require Passcode …" with neither).
  It needs a device passcode. [1][2]
- **Default.** On for new setups: WWDC23 and the press called the private tabs "redacted by
  default" [4][5]; Apple's article says it is on by default on the Mac, and that iPhone and iPad
  users "can opt in the first time you use Private Browsing after updating" [1]. So: on unless
  turned off, offered once to people who upgraded.
- **When it locks.** "When Safari isn't running in the foreground, when you switch away from
  Private Browsing, and when the device locks." [1] The iPhone guide adds: "Private Browsing may
  not lock immediately." [2]
- **When it does not lock.** A private window that has not loaded a web page, and one playing
  audio or video. [1]
- **The locked screen.** The private tabs are hidden (redacted) and the screen says "Private
  Browsing is Locked" with an Unlock button. [1][2][5] Unlocking: "Swipe right on the tab bar …
  until Private Browsing opens, then tap Unlock." [2] The regular tabs stay one swipe away with
  no unlock.
- **Unlocking.** "With Touch ID, Face ID, or your device passcode or password." [1] The system's
  own sheet asks; a failed biometric falls back to the passcode.
- **The app switcher.** Safari's snapshot shows the locked (redacted) private tabs, never the
  page. No source states it as a rule; it follows from the lock closing as Safari leaves the
  foreground.
- **Wording per device.** Settings names what the device has: Face ID, Touch ID, or Passcode.
  Optic ID (Vision Pro) follows the same pattern in the system's own strings.

## Plain's choices (docs/decisions.md, "Private tabs lock when you leave")

- Safari's default with **no setting** (`FixedChoices.privateTabsLock`): protection that almost
  everyone keeps on is not worth a switch. Someone who never wants it has nothing to configure:
  without a passcode nothing locks.
- **Locks** when the app goes to the background (the device locking included) and when no window
  shows private any more (a regular tab picked, the switcher's Tabs side), only with a private
  page open and a passcode set. Not when the private tabs are all empty.
- **Covered** in the app switcher always (`FixedChoices.privateCoverInSwitcher`), locked or not:
  the cover goes up as the app resigns active, before the system's snapshot.
- **Locked screen:** Safari's title, "Private Browsing is Locked"; the button names what will
  ask: "Unlock with Face ID", "Unlock with Touch ID", "Unlock with Optic ID", or "Unlock" when
  only the passcode can (`PrivateLockRules`). Leave Private beside it, as Safari's swipe to the
  regular tabs.
- **Media, as Safari** (owner, 2026-12-02: "Match Safari"): while a private tab plays audio or
  video (picture in picture and AirPlay too), leaving does not lock. Once nothing plays, the
  next return (before its first frame) or the next leave locks. The app-switcher cover stays on
  while media plays: Safari's snapshot in that case could not be checked (the simulator has no
  passcode, so Safari never locks there); it is a device-pass check.
- **Not copied:** the "may not lock immediately" grace (no delay is documented; locking at once
  is the safe reading).
- **Cold start:** a launch is never private. The one stated exception is the user's own New
  Private Tab shortcut (App Intent): a new empty tab (owner, 2026-12-02: "Keep it"). Since
  2026-12-03 the private tabs themselves come back, locked, behind the switcher's Private side
  (docs/decisions.md, "Private tabs come back, locked"), and the locked screen asks Face ID by
  itself once per appearance (Safari waits for a tap; banking and password apps ask at once,
  which the owner asked for).

## Sources

1. Apple, "How to use Locked Private Browsing in Safari", https://support.apple.com/en-us/105028
2. Apple, iPhone User Guide, "Browse the web privately in Safari on iPhone",
   https://support.apple.com/guide/iphone/browse-the-web-privately-iphb01fc3c85/ios
3. MacRumors, "Disable iPhone Private Browsing Authentication in Safari",
   https://www.macrumors.com/how-to/disable-private-browsing-tabs-lock-safari/
4. MacRumors, "iOS 17 Locks Your Safari Private Browsing Behind Face ID" (WWDC23),
   https://www.macrumors.com/2023/06/05/ios-17-safari-private-browsing-face-id/
5. 9to5Mac, "iOS 17 private browsing tabs behind Face ID" (WWDC23),
   https://9to5mac.com/2023/06/05/ios-17-private-browsing-tabs-behind-face-id/
