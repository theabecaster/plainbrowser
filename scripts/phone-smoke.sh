#!/bin/zsh
# Phone smoke: a short real-phone check of Messages' notification extension and countdowns before
# a new Messages feature's first TestFlight (docs/testing.md, "Phone smoke"). The spare test iPhone
# is the receiver only: Plain Dev on it, signed in to the dev-server account PLAIN_SMOKE_TO. The
# sender is `plain-friends smoke` (tools/plain-friends/smoke.go), an account of its own on the dev
# server, run here. The phone is read with devicectl only: processes, Plain Dev's own database
# (copied, queried, deleted), screenshots and crash logs. Nothing on the phone is changed except
# that Plain Dev is terminated (and launched again at the end if it was running).
#
# Run it through the queue's device host, never by hand:
#   PLAIN_PHONE_HOST= ~/.claude/scripts/plain-remote.zsh device <lane> 'scripts/phone-smoke.sh [--tap-in] [--after-zero] [--out <dir>]'
# PLAIN_PHONE_HOST= keeps it on this Mac, where the sender's keys are; the phone must answer here.
#
# Steps (each PASS, FAIL or NOT OBSERVABLE, with evidence in <out>):
#   A  Plain Dev terminated, a message: the extension (PlainNotifications) runs.
#   B  A 2-minute countdown: the server takes it, Plain holds exactly one Live Activity card for it;
#      the verification record and pending reminder exist only after an In answer (--tap-in).
#   D  The sender starts another while it runs: it replaces B (owner, 2026-12-15) and the card
#      changes in place; Plain, opened for a pass, holds exactly one card, D's, none for B.
#   C  Plain Dev terminated, the sender cancels B: the extension runs; past B's end, no reminder.
#   T  B's card on the island: its time moves (+5/+15/+25 s, OCR); TD the same after D.
#   E  No crash log of Plain Dev or its extensions since the run began.
# A run starts two countdowns (B, then D replacing it); the server has no hourly or daily cap.
#
# --after-zero: D comes 76 s after B's zero instead of while B runs (TestFlight b84: the owner saw
#   two cards); B's card then shows Now (B-now.png) and D must take it over all the same.
# --tap-in: one tap per run. After D the script asks for "I'm In" on B's countdown (notification
#   button or the Live Activity) and waits 90 s for it; then the reminder and its verification
#   record are checked (R), and C checks that the cancel removed it (C2).
# --out <dir>: where the evidence goes (default build/phone-smoke/<UTC time>).
# Exit: 0 every step PASS or NOT OBSERVABLE; 1 a FAIL; 2 usage or no phone; 3 needs the owner once.
set -uo pipefail
source "${0:A:h}/lib/common.zsh"
# The environment wins over scripts/local.env: above all the phone the queue checked (PLAIN_DEVICE).
env_to=${PLAIN_SMOKE_TO:-} env_device=${PLAIN_DEVICE:-} on_test_mac=${PLAIN_PHONE_HOST:-}
[[ -f scripts/local.env ]] && source scripts/local.env
PLAIN_SMOKE_TO=${env_to:-${PLAIN_SMOKE_TO:-}} PLAIN_DEVICE=${env_device:-${PLAIN_DEVICE:-}}
if [[ -n $on_test_mac && ${PLAIN_ON_DEVICE:-} == 1 ]]; then
  print -u2 "phone-smoke: not from a test Mac, the sender's keys are on the owner's Mac only: with the phone on this Mac's cable or Wi-Fi, queue it with PLAIN_PHONE_HOST= (empty)"
  exit 2
fi
require_device

TAP_IN=0 AFTER_ZERO=0 OUT="" MIN=2  # --tap-in: 4 (room for the tap before the cancel)
while (( $# )); do
  case $1 in
    --tap-in) TAP_IN=1 ;;
    --after-zero) AFTER_ZERO=1 ;;
    --out) OUT=${2:?--out needs a folder}; shift ;;
    *) print -u2 "usage: scripts/phone-smoke.sh [--tap-in] [--after-zero] [--out <dir>]"; exit 2 ;;
  esac
  shift
done
(( TAP_IN )) && MIN=4
if [[ ${PLAIN_PHONE:-} == duo || ( -n ${PLAIN_DUO_DEVICE:-} && $PLAIN_DEVICE == $PLAIN_DUO_DEVICE ) ]]; then
  print -u2 "phone-smoke: refused, never on the owner's Duo"; exit 2
fi
if [[ ${PLAIN_ON_DEVICE:-} != 1 ]]; then
  print -u2 "phone-smoke: run it through the queue: ~/.claude/scripts/plain-remote.zsh device <lane> 'scripts/phone-smoke.sh'"
  exit 2
fi
[[ -n ${PLAIN_SMOKE_TO:-} ]] || { print -u2 "phone-smoke: set PLAIN_SMOKE_TO (the phone's dev-server handle) in scripts/local.env"; exit 2; }

APP=dev.abrahamgonzalez.plainbrowser.dev
DB_DIR="Library/Application Support/Messages.dev"
OUT=${OUT:-build/phone-smoke/$(date -u +%Y%m%d-%H%M%S)}
mkdir -p $OUT
OUT=${OUT:A}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/phone-smoke.XXXXXX")
APP_WAS_RUNNING=0
cleanup() {
  if (( APP_WAS_RUNNING )) && [[ -z $(app_pids main) ]]; then
    xcrun devicectl device process launch --device $PLAIN_DEVICE --timeout 60 -q $APP >/dev/null 2>&1
  fi
  rm -rf $TMP
}
trap cleanup EXIT
START=$(date +%s)
log() { print -r -- "$(date +%H:%M:%S) $*" | tee -a $OUT/run.log; }

# --- The sender ---------------------------------------------------------------------------------
BIN=$TMP/plain-friends
( cd tools/plain-friends && go build -o $BIN . ) 2>$OUT/build.log || { print -u2 "phone-smoke: the sender does not build (see $OUT/build.log)"; exit 2; }
# Reads banners off screenshots; without it the banner checks fall back to processes only.
OCR=$TMP/ocr
xcrun swiftc -O -o $OCR scripts/lib/ocr.swift 2>>$OUT/build.log || OCR=""
# One JSON line per command on stdout; its log on stderr goes to sender.log.
# Ids in the sender's log (accounts, devices) are redacted.
send() {
  $BIN smoke -to $PLAIN_SMOKE_TO "$@" 2> >(sed -E 's/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<id>/g' >>$OUT/sender.log) | tee -a $OUT/sender.jsonl
}
jget() { jq -r ".$1 // empty" <<<"$2"; }

# --- Reading the phone (read-only) --------------------------------------------------------------
dcj() { # devicectl <words...> with this phone; the JSON result on stdout
  local f=$TMP/dc.json
  xcrun devicectl "$@" --device $PLAIN_DEVICE --timeout 30 -q -j $f >/dev/null 2>&1 || return 1
  cat $f
}
APPURL=""
# Running processes of Plain Dev: "<pid> main|nse|widgets|share" (paths are never printed).
app_procs() {
  local j; j=$(dcj device info processes) || return 1
  jq -r --arg u "$APPURL" '.result.runningProcesses[]
    | select(.executable | startswith($u))
    | [.processIdentifier, (if (.executable|test("PlainNotifications.appex")) then "nse"
        elif (.executable|test("PlainWidgets.appex")) then "widgets"
        elif (.executable|test("PlainShare.appex")) then "share" else "main" end)] | @tsv' <<<"$j"
}
app_pids() { app_procs | awk -v k=$1 '$2 == k { print $1 }'; }
# Polls the processes for <seconds>; prints each "<kind>:<pid>" seen; writes <name>-procs.txt.
watch_procs() {
  local name=$1 until=$(( $(date +%s) + $2 )) seen="" now p k
  while (( $(date +%s) < until )); do
    now=$(( $(date +%s) - START ))
    if p=$(app_procs); then p=$(awk '{print $2 ":" $1}' <<<"$p" | sort -u | tr '\n' ' ')
    else p="unreadable"; fi
    print -r -- "t+${now}s ${p:-none}" >>$OUT/$name-procs.txt
    for k in ${=p}; do [[ " $seen " == *" $k "* ]] || seen="$seen $k"; done
  done
  print -r -- ${seen# }
}
# 0 when <seen> (watch_procs) holds an extension process that was not running before (<before>: pids).
new_nse() {
  local k
  for k in ${=1}; do [[ $k == nse:* && " $2 " != *" ${k#nse:} "* ]] && return 0; done
  return 1
}
# 0 when the screenshot <name>.png shows <text> (Vision OCR; its text goes to <name>.txt).
shows() {
  [[ -n $OCR && -s $OUT/$1.png ]] || return 1
  $OCR $OUT/$1.png >$OUT/$1.txt 2>/dev/null && grep -qiF -- "$2" $OUT/$1.txt
}
# The time the island shows in screenshot <name>.png ("3:59"), read off its right half (the status
# bar's clock is left of the island); empty when it cannot be read (no OCR, no ImageMagick, Now).
island_time() {
  [[ -n $OCR && -s $OUT/$1.png ]] && command -v magick >/dev/null || return 0
  magick $OUT/$1.png -crop 40%x5%+600+20 +repage $OUT/$1-island.png 2>/dev/null || return 0
  $OCR $OUT/$1-island.png 2>/dev/null | grep -Eo '[0-9]{1,3}:[0-9]{2}(:[0-9]{2})?' | head -1
}
# The time moves (TestFlight b84 to b88: a gradient froze the island's time at its last render):
# shots of the island at +5, +15 and +25 s after <t0> (epoch s), their times must all differ.
# A FAIL when two read the same, NOT OBSERVABLE when fewer than two can be read.
time_moves() {
  local step=$1 t0=$2 at times=() t
  for at in 5 15 25; do
    (( $(date +%s) < t0 + at )) && sleep $(( t0 + at - $(date +%s) ))
    shot $step-t$at
    t=$(island_time $step-t$at); times+=(${t:--})
  done
  log "$step: island times at +5/+15/+25 s: ${times[*]}"
  local read=(${times:#-})
  if (( ${#read} < 2 )); then result $step "NOT OBSERVABLE" "the island's time could not be read (${times[*]}; $step-t*.png)"
  elif (( ${#${(u)read}} < ${#read} )); then result $step FAIL "the island's time did not move: ${times[*]} ($step-t*.png)"
  else result $step PASS "the island's time moves: ${times[*]} ($step-t*.png)"; fi
}
# Two screenshots while a banner shows; 0 when either shows <text>.
banner() {
  sleep 2; shot $1-1; sleep 2; shot $1-2
  shows $1-1 "$2" || shows $1-2 "$2"
}
# 0 only when the process list was read and holds no Plain Dev app process.
terminate_app() {
  local pid p
  p=$(app_procs) || return 1
  for pid in $(awk '$2 == "main" { print $1 }' <<<"$p"); do
    xcrun devicectl device process terminate --device $PLAIN_DEVICE --timeout 30 -q --pid $pid >/dev/null 2>&1
  done
  sleep 2
  p=$(app_procs) || return 1
  [[ -z $(awk '$2 == "main"' <<<"$p") ]]
}
shot() { xcrun devicectl device capture screenshot --device $PLAIN_DEVICE --timeout 30 -q --destination $OUT/$1.png >/dev/null 2>&1 || print -u2 "screenshot $1 failed"; }
# Copies Plain Dev's Messages database, writes the countdown tables to <name>-db.txt, deletes the copy.
db_snap() {
  local name=$1 d=$TMP/db f
  rm -rf $d; mkdir -p $d
  for f in messages.sqlite messages.sqlite-wal messages.sqlite-shm; do
    xcrun devicectl device copy from --device $PLAIN_DEVICE --timeout 60 -q --domain-type appDataContainer \
      --domain-identifier $APP --source "$DB_DIR/$f" --destination $d/$f >/dev/null 2>&1
  done
  [[ -s $d/messages.sqlite ]] || { rm -rf $d; return 1; }
  {
    print "# countdown_local: key rem_state(0 none,1 arming,2 armed,3 removing,4 consumed) rem_fire_ms verification_end_ms stop_mark fired"
    sqlite3 -readonly -separator ' ' $d/messages.sqlite "select key, rem_state, ifnull(rem_fire_ms,'-'), ifnull(verification_end_ms,'-'), stop_mark, fired from countdown_local order by key"
    print "# countdown_card_local: key is_local seen verified ending activity_id"
    sqlite3 -readonly -separator ' ' $d/messages.sqlite "select key, is_local, seen, verified, ending, activity_id from countdown_card_local order by key"
    print "# countdown: client duration_s void unsent_seq"
    sqlite3 -readonly -separator ' ' $d/messages.sqlite "select lower(hex(client_id)), duration_s, void, ifnull(unsent_seq,'-') from countdown order by message_id desc limit 10"
  } >$OUT/$name-db.txt 2>&1
  rm -rf $d
}
# Live cards Plain holds for <key> (or every key with "*").
cards() { awk -v k=$2 '/^# countdown_card_local/{on=1;next} /^#/{on=0} on && ($1==k || k=="*") && $5==0 {n++} END{print n+0}' $OUT/$1-db.txt; }
# 0 when Plain has stored the countdown message <client> (its countdown row).
stored() { awk -v c=${2//-/} '/^# countdown:/{on=1;next} /^#/{on=0} on && $1==c {f=1} END{exit !f}' $OUT/$1-db.txt; }
local_field() { awk -v k=$2 -v c=$3 '/^# countdown_local/{on=1;next} /^#/{on=0} on && $1==k {print $c}' $OUT/$1-db.txt; }
crash_list() { # crash logs of Plain Dev and its extensions newer than START: "<name>"
  dcj device info files --domain-type systemCrashLogs | jq -r --argjson s $START '.result.files[]?
    | select(.relativePath | split("/") | last | test("^(Plain|PlainNotifications|PlainWidgets|PlainShare)[-_.]"))
    | select((.metadata.lastModDate | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) >= $s) | .relativePath'
}

typeset -A RES EVID
result() { RES[$1]=$2 EVID[$1]=$3; log "$1 $2: $3"; }

# --- Preflight ----------------------------------------------------------------------------------
lock=$(dcj device info lockState) || { print -u2 "phone-smoke: the phone is not reachable"; exit 2; }
APPURL=$(dcj device info apps --bundle-id $APP | jq -r '.result.apps[0].url // empty')
BUILD=$(dcj device info apps --bundle-id $APP | jq -r '.result.apps[0].bundleVersion // empty')
[[ -n $APPURL ]] || { print -u2 "phone-smoke: Plain Dev is not installed (scripts/install-duo.sh)"; exit 2; }
setup=$(send setup); rc=$?
if (( rc == 3 )); then
  print ""
  print "NEEDS THE OWNER ONCE: on the test iPhone, open Plain Dev > Messages, open the request from"
  print "  $(jget sender "$setup") (Phone Smoke) and tap Accept. Once accepted it stays; run this again."
  exit 3
fi
(( rc == 0 )) || { print -u2 "phone-smoke: the sender is not ready: $(jget error "$setup")"; exit 2; }
(( TAP_IN )) && print "NEEDS THE OWNER THIS RUN (--tap-in): when asked, tap \"I'm In\" on the countdown on the test iPhone."
log "Plain Dev build $BUILD; sender $(jget sender "$setup") -> @$PLAIN_SMOKE_TO; locked=$(jq -r .result.passcodeRequired <<<$lock); out $OUT"
[[ -n $(app_pids main) ]] && APP_WAS_RUNNING=1
send poll >/dev/null

# --- A: a message to a terminated Plain Dev ------------------------------------------------------
DEADLINE=$(( START + 470 ))  # the whole run stays under 8 minutes
stamp=$(date +%H:%M:%S)
before=$(app_pids nse | tr '\n' ' ')
if ! terminate_app; then
  result A FAIL "Plain Dev could not be confirmed terminated"
elif ! a=$(send say -text "Phone smoke A $stamp") || [[ $(jget ok "$a") != true ]]; then
  result A FAIL "the sender could not send: $(jget error "$a")"
else
  # The extension decrypts the push: the banner shows the words. Without it (or when it fails) the
  # banner is the generic one, which never holds them.
  banner A-banner "$stamp"; shown=$?
  seen=$(watch_procs A 12)
  if (( shown == 0 )); then result A PASS "the banner shows the decrypted words (A-banner-*.png/.txt; processes: $seen)"
  elif new_nse "$seen" "$before" || [[ -n ${before// /} ]]; then result A "NOT OBSERVABLE" "no banner captured; a PlainNotifications process was there, but iOS reuses it across pushes (A-banner-*.png, A-procs.txt)"
  else result A FAIL "no decrypted banner and no new PlainNotifications process (A-banner-*.png, A-procs.txt)"; fi
fi

# --- B: a countdown -------------------------------------------------------------------------------
b=$(send countdown -min $MIN -text "Phone smoke B")
KB="" BAT=""
if [[ $(jget countdown "$b") == accepted ]]; then KB=$(jget key "$b") BAT=$(jget accepted_at_ms "$b") CB=$(jget client "$b"); fi
if [[ -z $KB ]]; then
  result B FAIL "the server did not take the countdown (countdown=$(jget countdown "$b") $(jget error "$b"))"
else
  bt0=$(date +%s)
  time_moves T $bt0
  seen=$(watch_procs B 5); shot B-activity
  # Plain opened for one pass and closed again, so its database holds B's card and its activity id
  # (D compares it with the card after the replace).
  xcrun devicectl device process launch --device $PLAIN_DEVICE --timeout 60 -q $APP >/dev/null 2>&1; sleep 15
  terminate_app || log "B: Plain Dev could not be confirmed terminated after its pass"
  shot B-activity-2
  db_snap B || log "B: no database copy"
  n=$(cards B $KB); all=$(cards B '*')
  if [[ $n == 1 && $all == 1 ]]; then result B PASS "one Live Activity card for $KB (B-db.txt, B-activity.png; processes: $seen)"
  elif [[ $all == 0 ]] && ! stored B $CB; then
    result B "NOT OBSERVABLE" "Plain has not stored the countdown yet, so its database holds no card; look at B-activity.png (B-db.txt)"
  else result B FAIL "$n cards for the countdown, $all live in all (B-db.txt, B-activity.png; processes: $seen)"; fi
fi

# --- D: the sender's new countdown replaces B in place (only when B runs) ----------------------------
# One running countdown per chat, and a sender replaces their own (owner, 2026-12-15); the replaced
# card changes in place to the new one (lane countdown-replace-in-place). D is longer than B, so the
# island's time moves visibly (B-activity.png before, D-activity.png after: ONE activity, new time).
# Plain Dev is then opened for a pass and closed again, and its database must hold one live card,
# D's, and none for B. Where the server does not move cards yet (a server before that lane), the
# server ends B's card and starts D's: one card either way, which is all a screenshot can show.
CUR_TEXT="Phone smoke B"
if [[ -z $KB ]]; then
  result D "NOT OBSERVABLE" "B did not start"
else
if (( AFTER_ZERO )); then
  # The owner's case (TestFlight b84): D 76 s after B's zero, while B's card shows Now.
  wait_s=$(( BAT / 1000 + MIN * 60 + 76 - $(date +%s) ))
  (( wait_s > 0 )) && { log "D: waiting ${wait_s}s to 76 s past B's zero"; sleep $wait_s; }
  shot B-now
fi
DMIN=$(( MIN + 2 ))
d=$(send countdown -min $DMIN -text "Phone smoke D")
KD=$(jget key "$d")
if [[ $(jget ok "$d") != true ]]; then
  result D FAIL "the second countdown was not sent ($(jget error "$d"))"
elif [[ $(jget countdown "$d") != accepted ]]; then
  result D FAIL "the server did not take the sender's replace (countdown=$(jget countdown "$d"))"
else
  # The moved (or new) card's time moves too, with Plain still closed.
  time_moves TD $(date +%s)
  seen=$(watch_procs D 5); shot D-activity
  xcrun devicectl device process launch --device $PLAIN_DEVICE --timeout 60 -q $APP >/dev/null 2>&1; sleep 15
  terminate_app || log "D: Plain Dev could not be confirmed terminated after its pass"
  shot D-activity-2
  db_snap D || log "D: no database copy"
  n=$(cards D $KB) new=$(cards D $KD) all=$(cards D '*')
  # The same Live Activity before and after (owner, 2026-12-15): B's card id, then D's.
  idB=$(awk -v k=$KB '/^# countdown_card_local/{on=1;next} /^#/{on=0} on && $1==k && $5==0 {print $6}' $OUT/B-db.txt | head -1)
  idD=$(awk -v k=$KD '/^# countdown_card_local/{on=1;next} /^#/{on=0} on && $1==k && $5==0 {print $6}' $OUT/D-db.txt | head -1)
  if [[ -n $idB && $idB == $idD ]]; then log "D: the same activity before and after (in place)"
  elif [[ -n $idB && -n $idD ]]; then log "D: a new activity after the replace (end + start)"
  else log "D: activity ids not both read (B: ${idB:-none}, D: ${idD:-none})"; fi
  if [[ $n == 0 && $new == 1 && $all == 1 ]]; then result D PASS "the replace left one card, D's, none for B; activity ${idB:+$([[ $idB == $idD ]] && print same || print new)} (D-db.txt; B-activity*.png, D-activity*.png)"
  elif [[ $all == 0 ]] && ! stored D ${(L)$(jget client "$d")}; then
    result D "NOT OBSERVABLE" "Plain has not stored D yet, so its database holds no card; look at D-activity*.png (D-db.txt)"
  else result D FAIL "$n cards for B, $new for D, $all live in all (D-db.txt, D-activity*.png)"; fi
  # From here the running countdown is D.
  KB=$KD BAT=$(jget accepted_at_ms "$d") MIN=$DMIN CUR_TEXT="Phone smoke D"
fi
fi

# --- B': the reminder and its verification record (an In answer only) --------------------------------
ARMED=0
if (( TAP_IN )) && [[ -n $KB ]]; then
  print "NOW: on the test iPhone, tap \"I'm In\" on \"$CUR_TEXT\" (the notification's button or the Live Activity)."
  room=$(( BAT / 1000 + MIN * 60 - 60 - $(date +%s) ))  # leave a minute for the cancel
  (( room > 90 )) && room=90
  (( room < 5 )) && room=5
  w=$(send wait-answer -timeout $room)
  if [[ $(jget answer "$w") == in || $(jget answer "$w") == late ]]; then
    sleep 5; db_snap R
    st=$(local_field R $KB 2) ve=$(local_field R $KB 4)
    if [[ $st == 2 && $ve != - && -n $ve ]]; then ARMED=1; result R PASS "In answered; reminder armed and verification record written (R-db.txt)"
    else result R FAIL "In answered but rem_state=${st:-none} verification_end_ms=${ve:-none} (R-db.txt)"; fi
  else
    result R "NOT OBSERVABLE" "no In answer within ${room} s"
  fi
else
  result R "NOT OBSERVABLE" "a recipient's reminder and verification record exist only after an In answer, a tap (--tap-in)"
fi

# --- C: the sender cancels while Plain Dev is terminated ----------------------------------------------
before=$(app_pids nse | tr '\n' ' ')
cstamp=$(date +%H:%M:%S)
if [[ -z $KB ]]; then
  result C "NOT OBSERVABLE" "B did not start"
elif ! terminate_app; then
  result C FAIL "Plain Dev could not be confirmed terminated"
elif ! c=$(send cancel -key $KB -text "Countdown cancelled $cstamp") || [[ $(jget countdown "$c") != accepted ]]; then
  result C FAIL "the server did not take the cancel (countdown=$(jget countdown "$c") $(jget error "$c"))"
else
  banner C-banner "$cstamp"; shown=$?
  seen=$(watch_procs C 12)
  if (( shown == 0 )) || new_nse "$seen" "$before"; then result C PASS "the extension ran for the cancel (C-banner-*.png/.txt, C-procs.txt)"
  elif [[ -n ${before// /} ]]; then
    # iOS keeps one extension process for several pushes: a process that was already there may
    # have served this one too, and a change message may show no banner.
    result C "NOT OBSERVABLE" "no banner; the extension process that was already running may have served it (C-banner-*.png, C-procs.txt)"
  else result C FAIL "no banner and no PlainNotifications process after the cancel (C-banner-*.png, C-procs.txt)"; fi
  # Wait past B's end (when its reminder would have rung) and look.
  wait_s=$(( (BAT + MIN * 60000) / 1000 + 8 - $(date +%s) ))
  (( $(date +%s) + wait_s > DEADLINE )) && wait_s=$(( DEADLINE - $(date +%s) ))
  (( wait_s > 0 )) && { log "waiting ${wait_s}s past the end"; sleep $wait_s; }
  shot C-after-end
  if (( ARMED )); then
    # Plain applies the extension's mark when it next runs: launch it, then read its record.
    xcrun devicectl device process launch --device $PLAIN_DEVICE --timeout 60 -q $APP >/dev/null 2>&1; sleep 8
    st=""; db_snap C && st=$(local_field C $KB 2)
    # 0 none: removed before it rang. 4 consumed would mean it rang; 1-3 or no row: not proven.
    case $st in
      0) result C2 PASS "Plain holds no reminder for B after the cancel (rem_state 0; C-db.txt; C-after-end.png for a banner)" ;;
      2|4) result C2 FAIL "rem_state=$st (2 armed, 4 rang) after the cancel and the end (C-db.txt, C-after-end.png)" ;;
      *) result C2 "NOT OBSERVABLE" "rem_state=${st:-no row} after the cancel (C-db.txt, C-after-end.png)" ;;
    esac
  else
    result C2 "NOT OBSERVABLE" "no reminder was armed (no In answer), so none could ring; the NSE mark is in the App Group root, outside devicectl's access"
  fi
fi

# --- E: crash logs ------------------------------------------------------------------------------------
crashes=$(crash_list); rc=$?
if (( rc != 0 )); then result E "NOT OBSERVABLE" "the crash log list could not be read"
elif [[ -z $crashes ]]; then result E PASS "no crash log of Plain Dev or its extensions since the start"
else
  mkdir -p $OUT/crashes
  for f in ${(f)crashes}; do
    xcrun devicectl device copy from --device $PLAIN_DEVICE --timeout 60 -q --domain-type systemCrashLogs --source "$f" --destination "$OUT/crashes/${f:t}" >/dev/null 2>&1
  done
  result E FAIL "$(print -r -- $crashes | wc -l | tr -d ' ') crash logs (crashes/)"
fi

# --- Summary --------------------------------------------------------------------------------------------
print ""
print "Phone smoke, Plain Dev $BUILD, $(( $(date +%s) - START )) s, evidence in $OUT"
for k in A B T D TD R C C2 E; do [[ -n ${RES[$k]:-} ]] && printf "  %-3s %-15s %s\n" $k "${RES[$k]}" "${EVID[$k]}"; done | tee $OUT/summary.txt
for k in ${(k)RES}; do [[ ${RES[$k]} == FAIL ]] && exit 1; done
exit 0
