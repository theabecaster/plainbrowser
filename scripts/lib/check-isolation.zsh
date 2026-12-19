#!/bin/zsh
# Refuses a test run unless every UI test launch is isolated from the device owner's data
# (docs/development.md, "Test isolation"). scripts/test.sh and scripts/perf-gate.sh run it first;
# a failure stops them before anything is built or launched, on a simulator or the phone.
#
# Checks, statically:
#   1. UI tests make Plain only through XCUIApplication.isolated() (IsolatedApplication, which
#      refuses to launch without an isolation argument and stops when the app doesn't report it).
#      The only other XCUIApplications allowed are Springboard, Spotlight and Settings (activated or
#      launched, to send Plain to the background where Home doesn't: the Duo's simulator).
#   2. No test overwrites or edits launchArguments (which could drop the isolation argument);
#      tests only append with +=. The factory's one assignment is the exception.
#   3. The app honors the isolation arguments in every build configuration: TestIsolation has no
#      #if DEBUG, and the app's store and the shared website data, thumbnails and downloads read it.
#      So do profiles: each profile's website data store goes through AppWebsiteData (a fresh,
#      recorded store per profile in an isolated run) and its history database lives beside the
#      app's store (the test folder, or memory).
#   4. App code touches the owner's state (standard defaults, general pasteboard, default website
#      data, icon, Documents, scene state, Photos, tips, Spotlight, widgets, App Groups and their
#      defaults, Handoff, App Shortcuts and intent donations, Keychain) only in the files that
#      route it through TestIsolation; the system hooks' files must check TestIsolation.isActive.
#   5. The hosted unit tests (PlainTests) launch their host app isolated: the Smoke plan passes
#      the isolation argument to it.
#   6. Browse for Me's hidden pages use a non-persistent store of their own, never the tabs'.
set -euo pipefail
cd "${0:A:h:h:h}"

problems=()
tests=(PlainUITests/**/*.swift)
# Swift source with its comments left out and its line numbers kept: `//` lines, and `/* ... */`
# blocks that start a line (a block opened mid-line, like the "*/*" in a string, is left alone).
# code_grep PATTERN FILE...  prints file:line:code for each code line matching the (Perl) pattern.
code_grep() {
  perl -e '
    my $re = qr/@{[shift]}/;
    for my $f (@ARGV) {
      open my $h, "<", $f or next;
      local $/; my $s = <$h>;
      $s =~ s{^[ \t]*/\*.*?\*/}{ (my $m = $&) =~ s/[^\n]//g; $m }gsme;
      my $n = 0;
      for my $l (split /\n/, $s, -1) { $n++; next if $l =~ m{^\s*//}; print "$f:$n:$l\n" if $l =~ $re; }
    }' "$@"
}
# The same for the UI tests.
code_matching() { code_grep "$1" $tests; }

while IFS= read -r line; do
  [[ -n $line ]] && problems+="bare XCUIApplication (use XCUIApplication.isolated()): $line"
done < <(code_matching 'XCUIApplication\(' | grep -v -e 'bundleIdentifier: "com.apple.springboard"' -e 'bundleIdentifier: "com.apple.Preferences").activate()' -e 'bundleIdentifier: "com.apple.Preferences").launch()' \
  -e 'bundleIdentifier: "com.apple.Spotlight")' || true)

while IFS= read -r line; do
  [[ -n $line ]] && problems+="launchArguments overwritten or edited (append with +=): $line"
done < <(code_matching 'launchArguments *(=[^=]|\.remove|\.insert|\[)' \
  | grep -v 'app.launchArguments = \[IsolatedApplication.inMemoryArgument\]' || true)

grep -q 'override func launch()' PlainUITests/Support/IsolatedApplication.swift \
  || problems+="IsolatedApplication.launch() (the launch-time isolation check) is missing"
# A Plain link spelled out in a test reaches the TestFlight app from a Plain Dev run, unisolated:
# tests take the scheme of the app under test (PlainLinkScheme in PlainUITests/Info.plist).
while IFS= read -r line; do
  [[ -n $line ]] && problems+="literal plainbrowser: link in a UI test (use the PlainLinkScheme of the app under test): $line"
done < <(code_matching '"plainbrowser(\.[a-z]+)?:' || true)
grep -q 'override func open(_ url: URL)' PlainUITests/Support/IsolatedApplication.swift \
  || problems+="IsolatedApplication.open(_:) (the isolation check for a launch from a link) is missing"

isolation=Packages/PlainKit/Sources/BrowserCore/TestIsolation.swift
if [[ ! -f $isolation ]]; then
  problems+="$isolation is missing"
elif grep -q '#if DEBUG' $isolation; then
  problems+="$isolation must not depend on the build configuration (#if DEBUG)"
fi
grep -q 'TestIsolation.directory' Plain/SceneDelegate.swift \
  || problems+="Plain/SceneDelegate.swift does not take its store folder from TestIsolation"
grep -q 'TestIsolationMarker.install' Plain/SceneDelegate.swift \
  || problems+="Plain/SceneDelegate.swift does not install the isolation marker"
for needle in 'AppWebsiteData.store' 'AppWebsiteData.store(forProfile:' 'TestIsolation.folder("Thumbnails")' 'TestIsolation.folder(EngineChoices.downloadsFolderName)'; do
  grep -qF "$needle" Packages/PlainKit/Sources/WebEngine/WebViewPool.swift \
    || problems+="WebViewPool does not use $needle"
done
websiteData=Packages/PlainKit/Sources/WebEngine/AppWebsiteData.swift
for needle in 'guard let base = isolatedBase else { return id }' 'IsolatedStores().profileStore(for: id, base: base)'; do
  grep -qF "$needle" $websiteData \
    || problems+="AppWebsiteData does not map profile stores through the isolated run ($needle)"
done
grep -qF 'ProfileDataLocation(directory: inMemory ? nil : directory)' Plain/SceneDelegate.swift \
  || problems+="Plain/SceneDelegate.swift does not keep profile data beside the (isolated) store" 

# Browse for Me's hidden pages load in a store made for each run, never the tabs' store (the
# owner's cookies and logins): the readers make it non-persistent and never name AppWebsiteData,
# and the pool's hidden views take the store they are given.
hidden=Packages/PlainKit/Sources/Intelligence/HiddenBrowsing.swift
grep -q 'WKWebsiteDataStore.nonPersistent()' $hidden \
  || problems+="$hidden does not make its own non-persistent website data store"
grep -rqn 'AppWebsiteData' Packages/PlainKit/Sources/Intelligence \
  && problems+="Intelligence names AppWebsiteData: hidden pages must never use the tabs' store"
grep -q 'configuration.websiteDataStore = dataStore' Packages/PlainKit/Sources/WebEngine/HiddenPages.swift \
  || problems+="WebViewPool's hidden views do not take the run's own store"

# 4. App code reaches the owner's state only through the isolation-aware places. A new use of one of
#    these elsewhere must go through TestIsolation (or join this list after a look at isolation).
sources=(Plain/**/*.swift(N) PlainWidgets/**/*.swift(N) PlainNotifications/**/*.swift(N) PlainShare/**/*.swift(N) Packages/PlainKit/Sources/**/*.swift(N))
typeset -A allowed=(
  'UserDefaults\.standard'        'BrowserCore/TestIsolation.swift'
  'UIPasteboard\.general'         'WebEngine/AppWebsiteData.swift|FeatureUI/Pasteboard.swift'
  'WKWebsiteDataStore\.default'   '^$'
  'setAlternateIconName\('        'FeatureUI/Intro/AppIconChoice.swift'
  'documentDirectory|documentsDirectory' 'WebEngine/WebViewPool.swift'
  'applicationSupportDirectory'   'Plain/SceneDelegate.swift|Messages/MessagesService\+Live.swift|WebEngine/AppWebsiteData.swift'
  'session\.userInfo|sessionRole' 'ShellUI/SceneState.swift|Plain/AppDelegate.swift'
  'shared\.openSessions|requestSceneSessionDestruction' 'ShellUI/SceneState.swift'
  'PHPhotoLibrary'                'WebEngine/LinkMenu.swift|FeatureUI/Messages/MediaSaving.swift'
  'Tips\.configure'               'ShellUI/TabsMenuTip.swift|ShellUI/FeatureTips.swift'
  # AutoFill's store: `KeychainAutoFillStore.make` hands an isolated run the in-memory store. The
  # one launch that reaches the Keychain on purpose is the hardware probe (`AutoFillDeviceTests`,
  # test data only, removed afterwards).
  # iCloud sync's device id: `KeychainSyncInstallID.make` hands an isolated run none.
  'SecItem(Add|Update|Delete|CopyMatching)' 'MessagesCore/Keychain.swift|Storage/AutoFillStore.swift|CloudSync/SyncInstallID.swift'
  # The system hooks (docs/development.md, "Test isolation"): an isolated run keeps its own App
  # Group folder and never clears Spotlight, reloads widgets or offers Handoff.
  'CSSearchableIndex|deleteAllSavedUserActivities' 'SystemSync/SpotlightIndex.swift'
  'WidgetCenter|ControlCenter\.shared' 'SystemSync/SystemSync.swift'
  'CoreSpotlightIndex\(\)|[^A-Za-z]SystemSync\(' 'SystemSync/SystemSync.swift'
  'containerURL\(forSecurityApplicationGroupIdentifier' 'PlainShared/SharedFavorites.swift|Messages/Notifications/MessagesSharedEnvironment.swift'
  'UserDefaults\(suiteName' 'BrowserCore/TestIsolation.swift|WebEngine/AppWebsiteData.swift'
  'becomeCurrent\(' 'ShellUI/BrowserViewController\+System.swift'
  # Windows only hands its activity to a new-window request; it never becomes current (Handoff).
  'NSUserActivity\(' 'ShellUI/BrowserViewController\+System.swift|ShellUI/Windows.swift'
  'IntentDonationManager|\.donate\(' 'ShellUI/TabsMenuTip.swift|ShellUI/FeatureTips.swift|Messages/Notifications/NotificationPresenter.swift'
  # Messages' notifications: the permission prompt, the badge, delivered rows and the device token
  # only through MessagesNotifications (which does nothing in an isolated run) and the Notification
  # Service Extension's presenter (which no test launches, and which donates nothing in one).
  # Countdowns' Live Activities read the preview setting only outside an isolated run.
  'UNUserNotificationCenter\.current\(\)' 'Messages/Notifications/MessagesNotifications.swift|Messages/Notifications/NotificationPresenter.swift|FeatureUI/MessagesSafety/SafetyViews.swift|FeatureUI/Passport/PassportCoordinator.swift|Plain/CountdownActivities.swift'
  'registerForRemoteNotifications\(' 'Plain/MessagesPushWiring.swift|FeatureUI/Passport/PassportCoordinator.swift'
  # Profiles: each profile's website data store, and its history database, through the isolated run.
  'WKWebsiteDataStore\(forIdentifier|WKWebsiteDataStore\.remove\(forIdentifier|DataStoreIdentifiers' 'WebEngine/AppWebsiteData.swift'
  'ProfileDataLocation\(directory:' 'Plain/SceneDelegate.swift|ShellUI/BrowserSession.swift'
  # iCloud sync: the user's iCloud only through CloudKitSync, which never starts in an isolated run.
  'CKContainer|CKSyncEngine\(' 'CloudSync/CloudKitSync.swift'
)
for pattern in ${(k)allowed}; do
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    file=${line%%:*}
    [[ $file =~ ${allowed[$pattern]} ]] && continue
    problems+="owner state outside TestIsolation ($pattern): $line"
  done < <(code_grep "$pattern" $sources)
done

# The files above that reach the system for Plain decide with TestIsolation themselves, and the
# app makes its sync only through SystemSync.live (isolated stand-ins in a test run).
for file in Packages/PlainKit/Sources/SystemSync/SpotlightIndex.swift Packages/PlainKit/Sources/SystemSync/SystemSync.swift \
    Packages/PlainKit/Sources/PlainShared/SharedFavorites.swift Packages/PlainKit/Sources/ShellUI/BrowserViewController+System.swift \
    Packages/PlainKit/Sources/CloudSync/CloudKitSync.swift Packages/PlainKit/Sources/MessagesCore/Keychain.swift \
    Packages/PlainKit/Sources/CloudSync/SyncInstallID.swift \
    Packages/PlainKit/Sources/Messages/Notifications/MessagesSharedEnvironment.swift \
    Packages/PlainKit/Sources/Messages/Notifications/MessagesNotifications.swift \
    Packages/PlainKit/Sources/Messages/Notifications/NotificationPresenter.swift Plain/CountdownActivities.swift; do
  [[ -f $file ]] || continue
  code_grep 'TestIsolation\.isActive' $file | grep -q . \
    || problems+="$file reaches the system without checking TestIsolation.isActive"
done
# Plain puts no page in Spotlight or Siri suggestions (FixedChoices.spotlightGetsNoPages, owner
# 2026-12-18): nothing indexes, no activity is made searchable or predictable (only `= false` is
# allowed), no App Entity is indexed, nothing updates App Shortcut parameters, and no App Shortcut
# phrase takes a parameter (one Spotlight tile per favorite). The one call left on the index is the
# clear (SpotlightIndex.swift). Whole files, comments stripped, so a phrase list over several lines
# is caught too. Fixtures: spotlight_guard below runs on made-up code first.
spotlight_guard() {
  perl -e '
    for my $f (@ARGV) {
      open my $h, "<", $f or next; local $/; my $s = <$h>;
      $s =~ s{/\*.*?\*/}{ (my $m = $&) =~ s/[^\n]//g; $m }gse;
      $s =~ s{^([^"\n]*(?:"(?:[^"\\\n]|\\.)*"[^"\n]*)*?)//[^\n]*}{$1}gm;
      my @hits;
      while ($s =~ /\b(indexSearchableItems|CSSearchableItem\s*\(|CSSearchableItemAttributeSet|IndexedEntity|indexAppEntities|updateAppShortcutParameters)/g) { push @hits, [$-[0], $1] }
      while ($s =~ /\bisEligibleFor(?:Search|Prediction|PublicIndexing)\s*+=(?!=)\s*+(?!false\b)/g) { push @hits, [$-[0], "eligible"] }
      while ($s =~ /\bphrases\s*:\s*\[(?:[^\[\]]|\[[^\[\]]*\])*?\\\(\s*\\\.\$/gs) { push @hits, [$-[0], "phrase parameter"] }
      for my $hit (@hits) {
        my $line = 1 + (() = substr($s, 0, $hit->[0]) =~ /\n/g);
        print "$f:$line: $hit->[1]\n";
      }
    }' "$@"
}
spotlight_fixture=$(mktemp -d)
{
  print -r -- 'let a = CSSearchableItem(uniqueIdentifier: nil, domainIdentifier: nil, attributeSet: x)'
  print -r -- 'activity.isEligibleForSearch = enabled'
  print -r -- 'AppShortcut(intent: X(), phrases: ['
  print -r -- '    "Open a page in \(.applicationName)",'
  print -r -- '    "Open \(\.$target) in \(.applicationName)"'
  print -r -- '], shortTitle: "X", systemImageName: "x")'
} > $spotlight_fixture/bad.swift
{
  print -r -- '// CSSearchableItem( in a comment'
  print -r -- 'activity.isEligibleForSearch = false'
  print -r -- 'AppShortcut(intent: X(), phrases: ["Open a favorite in \(.applicationName)"], shortTitle: "X", systemImageName: "x")'
} > $spotlight_fixture/good.swift
[[ $(spotlight_guard $spotlight_fixture/bad.swift | wc -l) -eq 3 ]] \
  || problems+="the Spotlight guard missed a fixture: $(spotlight_guard $spotlight_fixture/bad.swift | tr '\n' ' ')"
[[ -z $(spotlight_guard $spotlight_fixture/good.swift) ]] \
  || problems+="the Spotlight guard flagged allowed code: $(spotlight_guard $spotlight_fixture/good.swift | tr '\n' ' ')"
rm -rf $spotlight_fixture
while IFS= read -r line; do
  [[ -n $line ]] && problems+="Plain must put nothing in Spotlight or Siri suggestions: $line"
done < <(spotlight_guard $sources)

# 5. A plan that runs the hosted unit tests passes the isolation argument to their host app.
for plan in PlainUITests/*.xctestplan(N); do
  grep -q '"name" : "PlainTests"' $plan || continue
  grep -q '"argument" : "-PlainInMemoryStore"' $plan \
    || problems+="$plan runs PlainTests without -PlainInMemoryStore for the host app"
done

if (( ${#problems} )); then
  print -u2 "test isolation check failed: a test could touch the device owner's data."
  for p in $problems; do print -u2 "  - $p"; done
  exit 1
fi
echo "test isolation: ok"
