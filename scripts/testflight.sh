#!/bin/zsh
# Ship the current checkout to TestFlight: archive a Release build on this Mac, upload it, wait
# for App Store Connect to process it, set "What to Test", and give it to the beta group. For an
# external group it also submits the build to Beta App Review and waits for approval.
#
# Usage: scripts/testflight.sh <notes-file> [--build N] [--skip-upload] [--cloud | --auto] [--app-store] [--dry-run]
#   notes-file     the "What to Test" text (at most 4000 characters)
#   --build N      build number (default yyMMddHHmm); must be higher than the last upload
#   --skip-upload  continue with build N, already uploaded (needs --build)
#   --cloud        archive the pushed branch head on Xcode Cloud instead of this Mac
#   --auto         --cloud when this Mac is busy and Xcode Cloud can take it, else local
#   --app-store    also put the build on the App Store version that has this checkout's
#                  MARKETING_VERSION and is still open for edits (Prepare for Submission or
#                  rejected), in place of the build that is there. It never submits for review,
#                  never releases: the owner does that in App Store Connect
#                  (docs/app-store-submission.md, "The 1.0 build")
#   --dry-run      check the setup with read-only calls; builds, uploads and changes nothing
#
# The cut: docs/help/releases/next.md (Plain Team's release notes) becomes <build>.md and a fresh
# next.md starts; refused when next.md has no lines. --dry-run only says it would.
#
# The phone check (scripts/phone-check.sh; docs/testing.md, "The phone check") runs on the test
# iPhone beside every archive and is waited for before the upload (at most 10 minutes): a crash or
# a failed check stops the upload; the phone away, locked or not paired is said loudly and the cut
# goes on. An Xcode Cloud build uploads by itself, so the check is waited for before it starts.
#
# Settings come from the environment or scripts/local.env: ASC_KEY_ID, ASC_ISS, optional ASC_KEY,
# TESTFLIGHT_APP_ID, TESTFLIGHT_GROUP_ID, and for --cloud and --auto XCODE_CLOUD_WORKFLOW_ID and
# TESTFLIGHT_INTERNAL_GROUP_ID. See docs/development.md, TestFlight and Xcode Cloud.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
# scripts/local.env fills in what the environment leaves unset; the environment wins.
typeset -A _env
for v in ASC_KEY_ID ASC_ISS ASC_KEY TESTFLIGHT_APP_ID TESTFLIGHT_GROUP_ID TESTFLIGHT_INTERNAL_GROUP_ID XCODE_CLOUD_PRODUCT_ID XCODE_CLOUD_WORKFLOW_ID; do
  [[ -n ${(P)v:-} ]] && _env[$v]=${(P)v}
done
[[ -f scripts/local.env ]] && source scripts/local.env
for v in ${(k)_env}; do typeset -g $v=${_env[$v]}; done

usage() { print -u2 "usage: scripts/testflight.sh <notes-file> [--build N] [--skip-upload] [--cloud | --auto] [--app-store] [--dry-run]"; exit 2; }
die() { print -u2 "testflight.sh: $*"; exit 1; }
say() { print -r -- "$(date +%H:%M:%S) $*"; }

NOTES_FILE="" BUILD="" SKIP_UPLOAD=0 DRY=0 WHERE=local STORE=0
while (( $# )); do
  case $1 in
    --build) (( $# >= 2 )) || usage; BUILD=$2; shift 2 ;;
    --skip-upload) SKIP_UPLOAD=1; shift ;;
    --cloud) [[ $WHERE == local ]] || usage; WHERE=cloud; shift ;;
    --auto) [[ $WHERE == local ]] || usage; WHERE=auto; shift ;;
    --app-store) STORE=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -*) usage ;;
    *) [[ -z $NOTES_FILE ]] || usage; NOTES_FILE=$1; shift ;;
  esac
done
[[ -n $NOTES_FILE ]] || usage
(( SKIP_UPLOAD )) && [[ -z $BUILD ]] && die "--skip-upload needs --build"
(( SKIP_UPLOAD )) && [[ $WHERE != local ]] && die "--skip-upload builds nothing, so it takes no --cloud or --auto"
[[ -n $BUILD && $WHERE != local ]] && die "--build is for local builds; Xcode Cloud numbers its own"
# Xcode Cloud's workflow uploads internal-only builds, which the App Store never takes.
(( STORE )) && [[ $WHERE != local ]] && die "--app-store builds on this Mac: Xcode Cloud builds are internal-only (no --cloud or --auto)"
BUILD_GIVEN=$BUILD
BUILD=${BUILD:-$(date +%y%m%d%H%M)}
[[ $BUILD =~ '^[0-9]+$' ]] || die "build number '$BUILD' must be digits"
[[ -f $NOTES_FILE ]] || die "no notes file at $NOTES_FILE"
NOTES=$(<$NOTES_FILE)
[[ -n ${NOTES//[[:space:]]/} ]] || die "$NOTES_FILE is empty"
(( ${#NOTES} <= 4000 )) || die "notes have ${#NOTES} characters; App Store Connect takes 4000"
# The pipeline (.github/workflows/testflight.yml) sends every push to dev; one commit never goes out
# twice. GitHub not answering is no reason to stop: this is the way for when it is down.
if (( ! SKIP_UPLOAD && ! DRY )); then
  store_flag=(); [[ $STORE == 1 || $(git rev-parse --abbrev-ref HEAD) == release/* ]] && store_flag=(--store)
  why="" cut_rc=0; why=$(python3 -I "${0:A:h}/lib/tf_rules.py" local-cut $store_flag 2>&1) || cut_rc=$?
  (( cut_rc != 3 )) || die "$why"
  (( cut_rc == 0 )) || say "note: could not ask GitHub about the pipeline ($why); going on"
  if [[ -z $store_flag && -z $BUILD_GIVEN ]]; then
    same=$(python3 -I "${0:A:h}/lib/tf_rules.py" same HEAD) || same=""
    [[ -z $same ]] || die "the app is the same as in build $same; nothing to send (--build N sends it anyway)"
  fi
fi
# Plain Team's release notes (docs/help/releases, docs/research/team-assistant-next.md §1): the cut
# renames next.md to <build>.md and starts a fresh one. A build whose next.md has no lines is not
# cut: every build's note says what it changed.
HB="${0:A:h}/help-build.sh" CUT=0 NOTE_LINES=0
if (( ! SKIP_UPLOAD )); then
  NOTE_LINES=$("$HB" --cut-check) || die "docs/help/releases/next.md has no lines, or a bad one: add one per user-visible change (docs/help/releases/README.md)"
fi
# Cookie banner rules get fixes almost daily: say so when the bundled ones are behind. A warning
# only; it never stops a release (docs/workflow.md, Land).
"${0:A:h}/../tools/autoconsent/check.sh" || true
# The commit being released should have a green tier-2 result (docs/testing.md). A warning only.
"${0:A:h}/check.sh" --status HEAD || true

for v in ASC_KEY_ID ASC_ISS TESTFLIGHT_APP_ID TESTFLIGHT_GROUP_ID; do
  [[ -n ${(P)v:-} ]] || die "$v is not set (environment or scripts/local.env)"
done
export ASC_KEY_ID ASC_ISS
ASC_KEY=${ASC_KEY:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}
export ASC_KEY
[[ -f $ASC_KEY ]] || die "no API key file at $ASC_KEY"
APP_ID=$TESTFLIGHT_APP_ID GROUP_ID=$TESTFLIGHT_GROUP_ID

# asc METHOD PATH [BODY]: prints the body; fails with Apple's error text unless the status is 2xx.
asc() {
  local out code body
  out=$(node scripts/asc.mjs "$@") || { print -u2 "testflight.sh: $1 $2 did not complete"; return 1; }
  code=${out%%$'\n'*}; body=${out#*$'\n'}
  if [[ $code != 2?? ]]; then
    print -u2 "testflight.sh: $1 $2 answered $code: $(print -r -- "$body" | json 'd.errors?.map(e=>e.detail||e.title).join("; ")' 2>/dev/null)"
    return 1
  fi
  print -r -- "$body"
}
# json EXPR: evaluates EXPR on the JSON read from stdin (`d` is the value) and prints it.
json() {
  node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>{const d=JSON.parse(s);const v=new Function("d","return ("+process.argv[1]+")")(d);console.log(v??"")})' "$1"
}
build_state() {
  asc GET "/v1/builds?filter%5Bapp%5D=$APP_ID&filter%5Bversion%5D=$BUILD&fields%5Bbuilds%5D=processingState&limit=1" \
    | json 'd.data?.[0] ? d.data[0].id+" "+d.data[0].attributes.processingState : ""'
}
review_state() {
  asc GET "/v1/builds/$1/betaAppReviewSubmission?fields%5BbetaAppReviewSubmissions%5D=betaReviewState" 2>/dev/null \
    | json 'd.data?.attributes?.betaReviewState' 2>/dev/null || true
}

APP=$(asc GET "/v1/apps/$APP_ID?fields%5Bapps%5D=name,bundleId" | json 'd.data.attributes.name+" ("+d.data.attributes.bundleId+")"') \
  || die "App Store Connect has no app $APP_ID for this key"
# Sets GROUP_ID, GROUP ("<name> internal|external") and INTERNAL for the group id given.
use_group() {
  GROUP_ID=$1
  GROUP=$(asc GET "/v1/betaGroups/$GROUP_ID?fields%5BbetaGroups%5D=name,isInternalGroup" \
    | json 'd.data.attributes.name+(d.data.attributes.isInternalGroup?" internal":" external")') \
    || die "App Store Connect has no beta group $GROUP_ID"
  INTERNAL=0; [[ $GROUP == *" internal" ]] && INTERNAL=1
  return 0
}
BRANCH=$(git rev-parse --abbrev-ref HEAD)

# --app-store: the App Store version this checkout's build belongs on. Sets STORE_VERSION (the
# marketing version), STORE_ID and STORE_NOW ("<build> (<its version>)" or "no build").
# App Store Connect takes a build only while the version is open for edits.
store_version() {
  STORE_VERSION=$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' project.yml | head -1)
  [[ -n $STORE_VERSION ]] || die "--app-store: no MARKETING_VERSION in project.yml"
  local found
  found=$(asc GET "/v1/apps/$APP_ID/appStoreVersions?filter%5BversionString%5D=$STORE_VERSION&filter%5Bplatform%5D=IOS&fields%5BappStoreVersions%5D=versionString,appStoreState&limit=1" \
    | json 'd.data?.[0] ? d.data[0].id+" "+d.data[0].attributes.appStoreState : ""') || die "--app-store: could not read the App Store versions"
  [[ -n $found ]] || die "--app-store: App Store Connect has no iOS version $STORE_VERSION (project.yml MARKETING_VERSION); create it there first"
  STORE_ID=${found%% *}
  case ${found#* } in
    PREPARE_FOR_SUBMISSION|DEVELOPER_REJECTED|REJECTED|METADATA_REJECTED|INVALID_BINARY) ;;
    *) die "--app-store: version $STORE_VERSION is ${found#* }; a build can be changed only before submission or after a rejection" ;;
  esac
  local had its=""
  had=$(asc GET "/v1/appStoreVersions/$STORE_ID/build?fields%5Bbuilds%5D=version" 2>/dev/null \
    | json 'd.data ? d.data.id+" "+d.data.attributes.version : ""' 2>/dev/null) || had=""
  if [[ -n $had ]]; then
    its=$(asc GET "/v1/builds/${had%% *}/preReleaseVersion?fields%5BpreReleaseVersions%5D=version" 2>/dev/null \
      | json 'd.data?.attributes?.version' 2>/dev/null) || its=""
    STORE_NOW="build ${had#* } (version ${its:-unknown})"
  else
    STORE_NOW="no build"
  fi
}
# Puts build $ID on the version and reads it back. Changes nothing else: no submission, no release.
store_attach() {
  local its now
  its=$(asc GET "/v1/builds/$ID/preReleaseVersion?fields%5BpreReleaseVersions%5D=version" | json 'd.data?.attributes?.version') || its=""
  [[ $its == $STORE_VERSION ]] || die "--app-store: build $BUILD is version ${its:-unknown}, not $STORE_VERSION; it was not put on the App Store version"
  asc PATCH "/v1/appStoreVersions/$STORE_ID/relationships/build" "{\"data\":{\"type\":\"builds\",\"id\":\"$ID\"}}" >/dev/null \
    || die "--app-store: could not put build $BUILD on version $STORE_VERSION"
  now=$(asc GET "/v1/appStoreVersions/$STORE_ID/build?fields%5Bbuilds%5D=version" | json 'd.data?.attributes?.version') || now=""
  [[ -n $now ]] || die "--app-store: Apple took build $BUILD for version $STORE_VERSION, but the read-back did not answer; check with: scripts/testflight.sh <notes> --app-store --dry-run"
  [[ $now == $BUILD ]] || die "--app-store: version $STORE_VERSION shows build $now, not $BUILD; rerun with --app-store --skip-upload --build $BUILD"
  say "App Store version $STORE_VERSION now has build $BUILD (was $STORE_NOW); not submitted for App Review. TestFlight steps follow; if one fails, the App Store version keeps this build"
}

# Why this Mac is too busy to archive, or nothing. Two xcodebuilds already compete for the CPU.
# A 1-minute load above 1.5x the core count means every core already has more work queued than it
# runs (one archive alone sits near 1x), so a local archive would take far longer and slow the rest.
busy_reason() {
  local cores load builds
  cores=$(sysctl -n hw.ncpu); load=$(sysctl -n vm.loadavg | awk '{print $2}')
  builds=$({ pgrep -x xcodebuild || true; } | wc -l | tr -d ' ')
  if (( builds >= 2 )); then print -r -- "$builds xcodebuild processes running"
  elif (( load > cores * 1.5 )); then print -r -- "1-minute load $load is over 1.5 x $cores cores"
  fi
}
# Why Xcode Cloud can't build what this checkout would ship, or nothing. It builds the pushed head.
cloud_blocker() {
  [[ -n ${XCODE_CLOUD_WORKFLOW_ID:-} ]] || { print "Xcode Cloud is not set up (no XCODE_CLOUD_WORKFLOW_ID)"; return; }
  [[ -n ${TESTFLIGHT_INTERNAL_GROUP_ID:-} ]] || { print "no TESTFLIGHT_INTERNAL_GROUP_ID for Xcode Cloud's internal-only builds"; return; }
  [[ $BRANCH != HEAD ]] || { print "HEAD is detached"; return; }
  [[ -z $(git status --porcelain) ]] || { print "uncommitted changes would not ship"; return; }
  [[ $(git ls-remote origin "refs/heads/$BRANCH" | cut -f1) == $(git rev-parse HEAD) ]] \
    || print "HEAD is not the pushed head of origin/$BRANCH"
}
CLOUD_FALLBACK=0
if (( ! SKIP_UPLOAD )); then
  if [[ $WHERE == auto ]]; then
    WHY=$(busy_reason)
    if [[ -z $WHY ]]; then
      WHERE=local; say "this Mac is free: archiving here"
    elif B=$(cloud_blocker); [[ -n $B ]]; then
      WHERE=local; say "busy ($WHY), but $B: archiving here"
    else
      WHERE=cloud CLOUD_FALLBACK=1; say "busy ($WHY): archiving on Xcode Cloud"
    fi
  elif [[ $WHERE == cloud ]]; then
    B=$(cloud_blocker); [[ -z $B ]] || die "--cloud: $B"
  fi
fi
export TESTFLIGHT_APP_ID XCODE_CLOUD_PRODUCT_ID XCODE_CLOUD_WORKFLOW_ID
# Xcode Cloud uploads internal-only builds, which only internal groups can test.
if [[ $WHERE == cloud ]]; then
  use_group $TESTFLIGHT_INTERNAL_GROUP_ID
  if (( ! INTERNAL )); then
    (( CLOUD_FALLBACK )) || die "TESTFLIGHT_INTERNAL_GROUP_ID is an external group; Xcode Cloud builds are internal-only"
    WHERE=local; say "TESTFLIGHT_INTERNAL_GROUP_ID is not internal: archiving here"
  fi
fi
[[ $WHERE == cloud ]] || use_group $TESTFLIGHT_GROUP_ID
# Plain Team's help ships only once the lead has read what changed in it since the last TestFlight
# build (scripts/help-build.sh --diff, then --approve; docs/research/team-friend-design.md §5.2).
# Checked once the build's place is known. Xcode Cloud archives the committed bundle unstamped, so
# an article not out yet (exit 3) sends an --auto build here, where stamping leaves it out.
if (( ! SKIP_UPLOAD )); then
  help_rc=0
  if [[ $WHERE == cloud ]]; then "${0:A:h}/help-build.sh" --gate --cloud || help_rc=$?
  else "${0:A:h}/help-build.sh" --gate || help_rc=$?; fi
  if (( help_rc == 3 && CLOUD_FALLBACK )); then
    WHERE=local; use_group $TESTFLIGHT_GROUP_ID; say "help not out yet is in the bundle: archiving here, where the build leaves it out"
  elif (( help_rc == 3 )); then
    die "--cloud would ship help that is not out yet; archive here (no --cloud) to leave it out"
  elif (( help_rc )); then
    die "the help changed and is not approved: scripts/help-build.sh --diff, then --approve"
  fi
fi
# Plain Team's eval numbers (smoke, retrieval) never block a TestFlight build: they gate turning
# production's AI on (plain-team check-config; docs/messages-prod-deploy.md §11).
if [[ $WHERE == cloud ]]; then say "Xcode Cloud build of $BRANCH $(git rev-parse --short HEAD) for $APP, group ${GROUP% *}"
else say "build $BUILD of $BRANCH $(git rev-parse --short HEAD) for $APP, group ${GROUP% *}"; fi

(( STORE )) && store_version
if (( DRY )); then
  [[ -z $(git status --porcelain) ]] || say "note: uncommitted changes would ship"
  (( STORE )) && say "App Store version $STORE_VERSION has $STORE_NOW; this build would take its place (never submitted from here)"
  if (( ! SKIP_UPLOAD )); then
    say "would run the phone check on the test iPhone beside the archive and wait for it before the upload"
    if [[ $WHERE == cloud ]]; then say "would rename docs/help/releases/next.md ($NOTE_LINES lines) to <Xcode Cloud's build>.md, start a fresh next.md and write the bot's help for that build"
    else say "would rename docs/help/releases/next.md ($NOTE_LINES lines) to $BUILD.md, start a fresh next.md and write the bot's help-$BUILD.json"; fi
  fi
  [[ $WHERE == cloud ]] || (( SKIP_UPLOAD )) || [[ -z $(build_state) ]] || die "build $BUILD already exists; pick a higher number"
  if [[ $WHERE == cloud ]] && ! node scripts/xcode-cloud.mjs start "$BRANCH" --dry-run; then
    (( CLOUD_FALLBACK )) || die "Xcode Cloud can't start"
    say "Xcode Cloud can't start; would archive here"
  fi
  say "dry run: setup is fine; nothing built or changed"
  exit 0
fi

OUT=build/testflight
# The phone check's own folder: $OUT is cleared again when Xcode Cloud can't start and this Mac archives.
PHONE=build/testflight-phone
source "${0:A:h}/lib/phone-gate.zsh"
if [[ $WHERE == cloud ]]; then
  rm -rf $OUT; mkdir -p $OUT
  phone_gate_start $PHONE ${PWD:t}
  trap phone_gate_stop EXIT
  say "waiting for the phone check before Xcode Cloud builds and uploads (at most 10 minutes; $PHONE)"
  phone_gate_wait || die "$(phone_gate_words). Not built or uploaded ($PHONE)"
  trap - EXIT
  if node scripts/xcode-cloud.mjs start "$BRANCH" > $OUT/cloud.log 2>&1; then
    cat $OUT/cloud.log; RUN=$(tail -1 $OUT/cloud.log)
  else
    cat $OUT/cloud.log >&2
    (( CLOUD_FALLBACK )) || die "Xcode Cloud did not start"
    WHERE=local; use_group $TESTFLIGHT_GROUP_ID
    say "Xcode Cloud did not start: build $BUILD here, group ${GROUP% *}"
  fi
fi
if [[ $WHERE == cloud ]]; then
  # Xcode Cloud archives and uploads; the steps below take it from there.
  node scripts/xcode-cloud.mjs wait "$RUN" | tee $OUT/cloud-wait.log || die "no cloud build; see run $RUN"
  BUILD=$(tail -1 $OUT/cloud-wait.log); BUILD=${BUILD#build }
  BUILT=$(tail -2 $OUT/cloud-wait.log | head -1); BUILT=${BUILT#commit }
  [[ $BUILD =~ '^[0-9]+$' ]] || die "run $RUN gave no build number"
  # Ship only what the notes and the tf/ tag describe: the run must have built this HEAD. Until
  # the build is added to the group below, no tester has it.
  [[ $BUILT == $(git rev-parse HEAD) ]] \
    || die "run $RUN built ${BUILT/unknown/an unreported commit}, not HEAD; build $BUILD went to no group"
  say "Xcode Cloud uploaded build $BUILD"
  "$HB" --cut $BUILD || say "note: could not cut the release notes for build $BUILD (scripts/help-build.sh --cut $BUILD)"
  "$HB" --bot $BUILD && say "the bot's help for build $BUILD: tools/plain-friends/help/help-$BUILD.json, with docs/help/releases and help-dev.json (commit them)" \
    || say "note: could not write the bot's help for build $BUILD (scripts/help-build.sh --bot $BUILD)"
  git tag "tf/$BUILD" HEAD && git push -q origin "tf/$BUILD" || say "note: could not tag tf/$BUILD"
  rm -rf $OUT
elif (( ! SKIP_UPLOAD )); then
  [[ -z $(build_state) ]] || die "build $BUILD already exists; pick a higher number"
  TEAM=$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' Config/Signing.local.xcconfig 2>/dev/null | head -1)
  [[ -n $TEAM ]] || die "no DEVELOPMENT_TEAM in Config/Signing.local.xcconfig"
  AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISS")
  rm -rf $OUT; mkdir -p $OUT
  # The project once, before the phone check builds beside the archive (nothing regenerates it after).
  xcodegen generate --quiet
  # Once per cut: a fall back from Xcode Cloud already has its verdict.
  phone_gate_start $PHONE ${PWD:t}
  say "phone check on the test iPhone beside the archive ($PHONE)"
  cat > $OUT/ExportOptions.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
EOF
  # The archive gets the help stamped with this build (articles not out yet left out), and the bot
  # gets its copy with this build's release note; the committed dev bundle comes back after the
  # archive, whatever happens, and the note goes back to next.md unless the upload succeeds.
  HELP_JSON=Packages/PlainKit/Sources/FeatureUI/Resources/help.json
  cp $HELP_JSON $OUT/help.json.dev
  restore_help() { [[ -f $OUT/help.json.dev ]] && mv -f $OUT/help.json.dev $HELP_JSON; return 0; }
  uncut_notes() { (( CUT )) && { "$HB" --uncut $BUILD; rm -f tools/plain-friends/help/help-$BUILD.json; }; CUT=0; return 0; }
  trap 'phone_gate_stop; restore_help; uncut_notes' EXIT
  trap 'phone_gate_stop; restore_help; uncut_notes; exit 130' INT TERM
  "$HB" --cut $BUILD || die "could not cut the release notes for build $BUILD"
  CUT=1
  "$HB" --build $BUILD || die "could not stamp the help for build $BUILD"
  say "archiving (log: $OUT/archive.log)"
  xcodebuild -project Plain.xcodeproj -scheme Plain -configuration Release -destination 'generic/platform=iOS' \
      -archivePath $OUT/Plain.xcarchive -derivedDataPath build/device "${AUTH[@]}" \
      CURRENT_PROJECT_VERSION=$BUILD archive > $OUT/archive.log 2>&1 \
    || { grep -E 'error:' $OUT/archive.log | sort -u | head -20; die "archive failed"; }
  restore_help; trap 'phone_gate_stop; uncut_notes' EXIT; trap 'phone_gate_stop; uncut_notes; exit 130' INT TERM
  say "waiting for the phone check (at most 10 minutes from its start)"
  phone_gate_wait || die "$(phone_gate_words). Not uploaded ($PHONE)"
  trap uncut_notes EXIT; trap 'uncut_notes; exit 130' INT TERM
  say "uploading (log: $OUT/upload.log)"
  xcodebuild -exportArchive -archivePath $OUT/Plain.xcarchive -exportOptionsPlist $OUT/ExportOptions.plist \
      -exportPath $OUT/export "${AUTH[@]}" > $OUT/upload.log 2>&1 \
    || { grep -iE 'error' $OUT/upload.log | sort -u | head -20; die "upload failed"; }
  CUT=0; trap - EXIT INT TERM
  rm -rf $OUT/Plain.xcarchive $OUT/export
  # The tag marks what each build contains, so the next build's notes start from it.
  git tag "tf/$BUILD" HEAD && git push -q origin "tf/$BUILD" || say "note: could not tag tf/$BUILD"
  say "the bot's help for build $BUILD: tools/plain-friends/help/help-$BUILD.json, with docs/help/releases and help-dev.json (commit them)"
fi

ID="" ST=""
for i in {1..90}; do
  R=$(build_state) || R=""
  [[ -n $R ]] && { ID=${R%% *}; ST=${R#* }; }
  say "processing: ${ST:-not there yet}"
  [[ $ST == VALID ]] && break
  [[ $ST == (INVALID|FAILED) ]] && die "build $BUILD is $ST in App Store Connect"
  sleep 30
done
[[ -n $ID && $ST == VALID ]] || die "build $BUILD did not become VALID in 45 minutes; rerun with --skip-upload --build $BUILD"
# Before the TestFlight steps: a new version's first build waits for Beta App Review, which the
# App Store version does not need.
(( STORE )) && store_attach

NOTES_JSON=$(print -r -- "$NOTES" | node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>console.log(JSON.stringify(s.replace(/\n$/,""))))')
LOCS=$(asc GET "/v1/builds/$ID/betaBuildLocalizations?fields%5BbetaBuildLocalizations%5D=locale" | json 'd.data.map(x=>x.id).join(" ")')
if [[ -z $LOCS ]]; then
  asc POST /v1/betaBuildLocalizations "{\"data\":{\"type\":\"betaBuildLocalizations\",\"attributes\":{\"locale\":\"en-US\",\"whatsNew\":$NOTES_JSON},\"relationships\":{\"build\":{\"data\":{\"type\":\"builds\",\"id\":\"$ID\"}}}}}" >/dev/null \
    || die "could not set the notes"
else
  for LOC in ${=LOCS}; do
    asc PATCH "/v1/betaBuildLocalizations/$LOC" "{\"data\":{\"type\":\"betaBuildLocalizations\",\"id\":\"$LOC\",\"attributes\":{\"whatsNew\":$NOTES_JSON}}}" >/dev/null \
      || die "could not set the notes"
  done
fi
say "notes set"

if (( ! INTERNAL )); then
  OUT_ERR=$(mktemp); trap "rm -f $OUT_ERR" EXIT
  if [[ -z $(review_state $ID) ]]; then
    # Only one build per version can be in review; wait for the one ahead (up to 4 hours).
    for i in {1..120}; do
      asc POST /v1/betaAppReviewSubmissions "{\"data\":{\"type\":\"betaAppReviewSubmissions\",\"relationships\":{\"build\":{\"data\":{\"type\":\"builds\",\"id\":\"$ID\"}}}}}" >/dev/null 2>$OUT_ERR \
        && break
      grep -q "already in beta review" $OUT_ERR || { cat $OUT_ERR >&2; die "could not submit for Beta App Review"; }
      (( i == 1 )) && say "another build is in review; waiting to submit"
      # Testers only need the newest build: a newer upload takes over this build's place in line.
      NEWEST=$(asc GET "/v1/builds?filter%5Bapp%5D=$APP_ID&sort=-version&fields%5Bbuilds%5D=version&limit=1" | json 'd.data?.[0]?.attributes.version')
      if (( NEWEST > BUILD )); then say "build $NEWEST is newer; not submitting $BUILD"; exit 0; fi
      sleep 120
    done
    grep -q "already in beta review" $OUT_ERR 2>/dev/null && [[ -z $(review_state $ID) ]] && die "the build ahead stayed in review for 4 hours; rerun with --skip-upload --build $BUILD"
    say "submitted for Beta App Review"
  fi
  RS=""
  for i in {1..120}; do
    RS=$(review_state $ID)
    say "review: ${RS:-unknown}"
    [[ $RS == APPROVED ]] && break
    [[ $RS == REJECTED ]] && die "Beta App Review rejected build $BUILD"
    sleep 60
  done
  [[ $RS == APPROVED ]] || die "not approved in 2 hours; rerun with --skip-upload --build $BUILD"
fi

# An internal group set to "all builds" gets every valid build by itself, except Xcode Cloud
# builds: Apple says those are always added by hand.
if (( INTERNAL )) && [[ $WHERE != cloud ]]; then
  rm -rf build/testflight
  say "done: build $BUILD is available to ${GROUP% *}"
  exit 0
fi
for i in {1..14}; do  # Apple can take minutes to show a new build to this call
  if asc POST "/v1/betaGroups/$GROUP_ID/relationships/builds" "{\"data\":[{\"type\":\"builds\",\"id\":\"$ID\"}]}" >/dev/null \
      || asc POST "/v1/builds/$ID/relationships/betaGroups" "{\"data\":[{\"type\":\"betaGroups\",\"id\":\"$GROUP_ID\"}]}" >/dev/null; then
    rm -rf build/testflight
    say "done: build $BUILD is in ${GROUP% *}"
    exit 0
  fi
  sleep 30
done
die "could not add build $BUILD to the group"
