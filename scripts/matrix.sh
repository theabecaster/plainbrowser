#!/bin/zsh
# The device matrix (docs/device-matrix.md): runs the capture tests, and any UI tests you name, on
# every screen class Plain supports, one simulator at a time, and makes a contact sheet per screen.
#
#   scripts/matrix.sh [--quick|--full] [--rows <id,id>] [--out <dir>] [--host <name> | --local]
#                     [--no-build] [--resizable] [-only-testing:<test>]...
#   scripts/matrix.sh --sheets-only --out <dir>    remake the contact sheets of an earlier run
#
#   --quick      the screen-class rows (default): se, 17, max, duo-outer, duo-inner, ipad-mini,
#                ipad-pro-land.
#   --full       every row: also mini, air, landscape, Duo inner portrait, large text, dark,
#                Reduce Motion. Before each TestFlight release, when the machine allows.
#   --rows       only these rows (ids from the table below, or docs/device-matrix.md).
#   --out        where the shots, sheets and logs go (default build/matrix; relative paths are
#                from the repo root). Emptied first.
#   --host       run on this test Mac (scripts/lib/remote.zsh) and bring the results back to
#                --out. `local`: a slot of this Mac's shared ones (waits for it). `auto:<name>`:
#                this Mac's slot when one is free, else <name> (only this Mac's, for rows that
#                need Device Hub, unless <name> is in PLAIN_FOLD_HOSTS). `fold`: a host whose Device Hub
#                can be driven, for the Duo's inner rows (this Mac, or the first test Mac of
#                PLAIN_FOLD_HOSTS). Default: PLAIN_TEST_HOST, from the environment or
#                scripts/local.env.
#   --local      run on this Mac even when PLAIN_TEST_HOST is set.
#   --no-build   reuse the last scripts/build.sh output (build/sim).
#   --resizable  skip Device Hub: the Duo's inner rows use the resizable window stand-in.
#   --record     record each row's screen while its tests run (`simctl io recordVideo`):
#                <out>/<row>/run.mp4 (the Duo: run-<n>.mp4, one per screen), and run-t0.txt, the
#                recording's start in epoch seconds, to find a test's printed moments in it.
#   --app-arg <arg>  pass <arg>, one word, to the app on every launch, the window warm-up's
#                too (repeatable; Debug switches such as -PlainIdleProbe). With -PlainIdleProbe the probe's log comes back as
#                <out>/<row>/plain-idle-probe.log (docs/development.md).
#   --lang <l>   show Plain in this language (docs/localization.md): `es` (Spanish as a Latin
#                American phone has it; text the catalog misses shows in CAPITALS) or `double`
#                (Apple's double-length pseudolanguage: every string twice, to find what clips).
#                Default: English. summary.txt names it.
#   -only-testing:PlainUITests/<Class>[/<test>]   the tests to run (repeatable). Without a
#                capture test among them, the default capture test runs too. Default:
#                FocusCaptureTests/testCaptureAddressFocus (--quick); CaptureTests and
#                FocusCaptureTests (--full).
#
# Output: <out>/<row>/<screen>.png, <out>/sheets/<screen>.png (that screen on every row, side by
# side), <out>/<row>/xcodebuild.log (and result.xcresult, on the Mac that ran it),
# <out>/summary.txt.
#
# Simulators come from this Mac's simulator set (scripts/lib/sim.zsh): the run claims one set,
# resets the set's device before every row to its saved clean copy, boots it alone, and shuts it
# down after the row; the exit trap shuts down any device this run used. Nothing is deleted and
# no other simulator is touched.
# The Duo's fold comes from scripts/duo-fold.sh (Device Hub). The rows that fold it open run only
# where Device Hub can be driven: this Mac, and the test Macs named in PLAIN_FOLD_HOSTS (the
# environment or scripts/local.env; none by default). Asked of another test Mac, the run stops at
# once and says so; on the Mac that runs it, `duo-fold.sh --probe` checks Device Hub before the
# build, and a Mac that can't drive it ends the run there. When Device Hub fails later
# (Mac locked, no Accessibility access), an inner row is NOT captured: the summary says so, with
# the reason, and the run exits 1. Only --resizable uses the resizable window
# (devicectl appResize at the inner screen's size) and summary.txt says so.
set -euo pipefail
setopt extended_glob
source "${0:A:h}/lib/common.zsh"
source "${0:A:h}/lib/sim.zsh"


# id | device type | screen (fold state, or orientation) | text size | appearance | motion
# (normal, reduce: Reduce Motion, contrast: Increase Contrast, transparency: Reduce
# Transparency) | in --quick
ROWS=(
  "se|iPhone-SE-3rd-generation|portrait|large|light|normal|quick"
  "mini|iPhone-13-mini|portrait|large|light|normal|"
  "se-land|iPhone-SE-3rd-generation|landscape|large|light|normal|"
  "mini-land|iPhone-13-mini|landscape|large|light|normal|"
  "17|iPhone-17|portrait|large|light|normal|quick"
  "air|iPhone-Air|portrait|large|light|normal|"
  "max|iPhone-18-Pro-Max|portrait|large|light|normal|quick"
  "17-land|iPhone-17|landscape|large|light|normal|"
  "max-land|iPhone-18-Pro-Max|landscape|large|light|normal|"
  "duo-outer|iPhone-Duo|Closed|large|light|normal|quick"
  "duo-outer-land|iPhone-Duo|Closed+Rotate Right|large|light|normal|"
  "duo-inner|iPhone-Duo|Open|large|light|normal|quick"
  "duo-inner-portrait|iPhone-Duo|Open+Rotate Right|large|light|normal|"
  "17-xxxl|iPhone-17|portrait|extra-extra-extra-large|light|normal|"
  "se-ax3|iPhone-SE-3rd-generation|portrait|accessibility-extra-large|light|normal|"
  "17-ax3|iPhone-17|portrait|accessibility-extra-large|light|normal|"
  "duo-outer-ax3|iPhone-Duo|Closed|accessibility-extra-large|light|normal|"
  "17-dark|iPhone-17|portrait|large|dark|normal|"
  "duo-outer-dark|iPhone-Duo|Closed|large|dark|normal|"
  "duo-inner-dark|iPhone-Duo|Open|large|dark|normal|"
  "duo-inner-portrait-dark|iPhone-Duo|Open+Rotate Right|large|dark|normal|"
  "se-dark|iPhone-SE-3rd-generation|portrait|large|dark|normal|"
  "17-motion|iPhone-17|portrait|large|light|reduce|"
  "duo-inner-motion|iPhone-Duo|Open|large|light|reduce|"
  "17-contrast|iPhone-17|portrait|large|light|contrast|"
  "17-dark-contrast|iPhone-17|portrait|large|dark|contrast|"
  "se-ax5|iPhone-SE-3rd-generation|portrait|accessibility-extra-extra-extra-large|light|normal|"
  "17-ax5|iPhone-17|portrait|accessibility-extra-extra-extra-large|light|normal|"
  "17-dark-ax3|iPhone-17|portrait|accessibility-extra-large|dark|normal|"
  "17-dark-contrast-ax3|iPhone-17|portrait|accessibility-extra-large|dark|contrast|"
  "17-transparency-ax3|iPhone-17|portrait|accessibility-extra-large|light|transparency|"
  "duo-inner-ax3|iPhone-Duo|Open|accessibility-extra-large|light|normal|"
  "duo-inner-ax5|iPhone-Duo|Open|accessibility-extra-extra-extra-large|light|normal|"
  # iPad: full screen in both orientations, then system windows held at a size
  # (window:<orientation>:<width>x<height>, `-PlainWindowSize`, Windowed Apps on).
  "ipad-mini|iPad-mini-A20-Pro|portrait|large|light|normal|quick"
  "ipad-mini-land|iPad-mini-A20-Pro|landscape|large|light|normal|"
  "ipad-mini-motion|iPad-mini-A20-Pro|portrait|large|light|reduce|"
  "ipad-mini-dark|iPad-mini-A20-Pro|portrait|large|dark|normal|"
  "ipad-air|iPad-Air-11-inch-M4|portrait|large|light|normal|"
  "ipad-air-land|iPad-Air-11-inch-M4|landscape|large|light|normal|"
  "ipad-pro|iPad-Pro-13-inch-M5-12GB|portrait|large|light|normal|"
  "ipad-pro-land|iPad-Pro-13-inch-M5-12GB|landscape|large|light|normal|quick"
  "ipad-pro-half|iPad-Pro-13-inch-M5-12GB|window:landscape:684x980|large|light|normal|"
  "ipad-pro-third|iPad-Pro-13-inch-M5-12GB|window:landscape:440x980|large|light|normal|"
  "ipad-air-half|iPad-Air-11-inch-M4|window:landscape:586x780|large|light|normal|"
  "ipad-stage-small|iPad-Air-11-inch-M4|window:landscape:520x620|large|light|normal|"
)

mode=quick out=build/matrix build=1 resizable=0 record=0 picked="" tests=() host="" local_run=0 forward=() sheets_only=0 app_args=() lang=""
while (( $# )); do
  case $1 in
    --quick|--full) mode=${1#--}; forward+=$1 ;;
    --rows) picked=$2; forward+=($1 $2); shift ;;
    --out) out=$2; shift ;;
    --host) host=$2; shift ;;
    --local) local_run=1 ;;
    --sheets-only) sheets_only=1 ;;
    --no-build) build=0; forward+=$1 ;;
    --resizable) resizable=1; forward+=$1 ;;
    --record) record=1; forward+=$1 ;;
    --lang) lang=$2; forward+=($1 $2); shift
      [[ $lang == (es|double) ]] || { print -u2 "--lang: es or double"; exit 1; } ;;
    --app-arg)
      # One word each: the test runner splits PLAIN_MATRIX_ARGS on spaces (IsolatedApplication).
      [[ -n ${2:-} && $2 != *[[:space:]]* ]] || { print -u2 -r -- "--app-arg takes one word: '${2:-}'"; exit 1; }
      app_args+=$2; forward+=($1 $2); shift ;;
    -only-testing:*) tests+=$1; forward+=$1 ;;
    -h|--help) sed -n '2,46p' $0; exit 0 ;;
    *) print -u2 "unknown argument: $1 (see --help)"; exit 1 ;;
  esac
  shift
done
out=${out:A}

rows=()
for row in $ROWS; do
  id=${row%%|*}
  if [[ -n $picked ]]; then
    [[ ",$picked," == *",$id,"* ]] && rows+=$row
  elif [[ $mode == full || $row == *"|quick" ]]; then
    rows+=$row
  fi
done
(( ${#rows} )) || { print -u2 "no rows match: $picked"; exit 1; }

# Picks each shot's screen: a test may attach every screen (FocusCaptureTests), and on the Duo
# the screen that is off (the inner one while closed, the outer one while open) is black. The
# shot is the largest screen that shows something. In the resizable window that is the whole
# Resizable display, cut here to the window in its top left corner (<row>/.crop).
pick_shots() {
  local dir=$1 f base best area best_area crop="" foreign=0
  [[ -f $dir/.crop ]] && crop=$(<$dir/.crop)
  local -A bases
  for f in $dir/*@*.png(N); do bases[${${f:t}%@*}]=1; done
  for base in ${(k)bases}; do
    best="" best_area=-1
    for f in $dir/$base@*.png(N); do
      # A black screen: (almost) no light in a small copy.
      (( $(magick $f -scale 64x64 -format '%[fx:int(mean*1000)]' info:) > 5 )) || continue
      area=$(magick identify -format '%[fx:w*h]' $f)
      (( area > best_area )) && { best=$f; best_area=$area; }
    done
    [[ -n $best ]] || best=$(ls -S $dir/$base@*.png | head -1)
    # -auto-orient: a screenshot carries its screen's orientation as metadata (the Duo open is a
    # portrait buffer marked RightTop); the sheets drew it sideways without it.
    if [[ -n $crop && $best == *@2560x1440.png ]]; then
      magick $best -auto-orient -crop $crop +repage $dir/$base.png
    elif [[ -f $dir/.turned && $(magick identify -format '%[orientation]' $best) == (TopLeft|Undefined) ]]; then
      # The Duo held open and turned to portrait (Rotate Right): the inner screen's buffer is
      # turned half a circle from the interface, but XCUIScreen tags it TopLeft, so the picture
      # came out upside down. The app itself is upright (it takes every orientation). A shot that
      # does carry a turn in its tag is left to -auto-orient above.
      magick $best -auto-orient -rotate 180 $dir/$base.png
    else
      magick $best -auto-orient $dir/$base.png
    fi
    [[ -n $crop && ${best:t} != *@2560x1440.png ]] && foreign=1
    rm -f $dir/$base@*.png(N)
  done
  # A shot taken with the screen turned (the Duo's inner panel, a landscape iPad) keeps its
  # pixels upright for the panel and an orientation tag (EXIF 6) that turns them: viewers obey
  # the tag and the sheets did not, so tiles came out sideways. Every tagged shot is turned by
  # its tag here, and the tag dropped. (From lane ship-gaps, 2bdcbd931.)
  for f in $dir/*.png(N); do
    case $(magick identify -format '%[orientation]' $f) in
      TopLeft|Undefined) ;;
      *) magick $f -auto-orient $f ;;
    esac
  done
  if (( foreign )); then
    # Not this row's screen: its shots leave the sheets, and the run fails.
    print -r -- "${dir:t}: NOT captured: the resizable window showed nothing; its shots were another screen and are left out" | tee -a $out/summary.txt >&2
    rm -f $dir/*.png(N)
    failed=1
  fi
  rm -f $dir/.crop
}

# A contact sheet per screen: that screen on every row, in the matrix's order, the same height,
# each labeled with its row and pixel size. Needs ImageMagick; without it (a test Mac) the Mac
# that pulls the results makes them.
make_sheets() {
  if ! command -v magick >/dev/null; then
    print "sheets: none here (no ImageMagick)" >> $out/summary.txt
    return
  fi
  local font=/System/Library/Fonts/Helvetica.ttc
  local -A seen
  local order=() s f row id tiles tmp upright
  for row in $rows; do
    pick_shots $out/${row%%|*}
    for f in $out/${row%%|*}/*.png(N); do
      s=${f:t:r}
      (( ${+seen[$s]} )) || { seen[$s]=1; order+=$s; }
    done
  done
  mkdir -p $out/sheets
  tmp=$out/sheets/.tiles
  for s in $order; do
    rm -rf $tmp; mkdir -p $tmp
    tiles=()
    for row in $rows; do
      id=${row%%|*}
      f=$out/$id/$s.png
      [[ -f $f ]] || continue
      # The Duo's inner screen held open is landscape, but its shots come in the panel's own
      # portrait frame, the picture on its side: turned upright here, so the sheet reads as the
      # screen does. Only a row whose fold Device Hub drove (<row>/.upright); a shot already
      # upright, a portrait row, or a fallback window is left as it is.
      upright=()
      [[ -f $out/$id/.upright ]] && (( $(magick identify -format '%[fx:h>w]' $f) )) && upright=(-rotate 90)
      magick $f $upright -resize x900 -background '#e8e8e8' -gravity south -splice 0x40 -font $font \
        -pointsize 22 -annotate +0+8 "$id $(magick identify -format '%wx%h' $f)" \
        -bordercolor '#e8e8e8' -border 16 $tmp/${#tiles}.png
      tiles+=$tmp/${#tiles}.png
    done
    magick $tiles +append -background '#e8e8e8' -gravity north -splice 0x48 -font $font \
      -pointsize 28 -annotate +0+12 $s $out/sheets/$s.png
  done
  rm -rf $tmp
  sed -i '' '/^sheets: /d' $out/summary.txt
  print -r -- "sheets: ${#order} in $out/sheets" | tee -a $out/summary.txt
}

if (( sheets_only )); then
  [[ -f $out/summary.txt ]] || { print -u2 "no matrix run in $out"; exit 1; }
  rows=()
  for row in $ROWS; do [[ -d $out/${row%%|*} ]] && rows+=$row; done
  rm -rf $out/sheets
  make_sheets
  exit ${failed:-0}
fi

sim_reset_env=""
if [[ -n ${PLAIN_SIM_RESET:-} ]]; then
  [[ $PLAIN_SIM_RESET == (restore|erase) ]] || {
    print -u2 "matrix.sh: PLAIN_SIM_RESET must be restore or erase (got $PLAIN_SIM_RESET)"
    exit 1
  }
  sim_reset_env="PLAIN_SIM_RESET=$PLAIN_SIM_RESET "
fi
# Idle guard for xcodebuild: must stay above the 600 s maximum test allowance.
xcb_idle=${PLAIN_XCODEBUILD_IDLE:-900}
if [[ ! $xcb_idle =~ '^[1-9][0-9]*$' ]] || (( xcb_idle <= 600 )); then
  print -u2 "matrix.sh: PLAIN_XCODEBUILD_IDLE must be an integer greater than 600 (got $xcb_idle)"
  exit 2
fi
xcb_idle_env=""
[[ -n ${PLAIN_XCODEBUILD_IDLE:-} ]] && xcb_idle_env="PLAIN_XCODEBUILD_IDLE=$PLAIN_XCODEBUILD_IDLE "

# --host local, or auto:<name> while one of this Mac's shared slots is free: the same matrix here,
# nice'd, in that slot (scripts/lib/remote.zsh), then the build output removed. Otherwise, on a
# test Mac: sync this checkout there, run the same matrix in one of its job slots, bring the
# shots, sheets, logs and summary back (not the result bundles), and make the sheets here if the
# host could not.
# The rows that need Device Hub to fold the Duo open (every Duo row but the closed ones), unless
# --resizable stands in for it; and the test Macs whose Device Hub can be driven.
hub_rows=()
if (( ! resizable )); then
  for row in $rows; do
    IFS='|' read -r rid rtype rscreen _ <<<"$row"
    [[ $rtype == iPhone-Duo && $rscreen != Closed ]] && hub_rows+=$rid
  done
fi
# The same source as the queue's fold host: the environment, else the main checkout's local.env.
fold_hosts=${PLAIN_FOLD_HOSTS-}
main_env=$(git -C $ROOT rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && main_env=${main_env:h}/scripts/local.env
[[ -z ${PLAIN_FOLD_HOSTS+x} && -n $main_env && -f $main_env ]] \
  && fold_hosts=$(source $main_env >/dev/null 2>&1; print -r -- ${PLAIN_FOLD_HOSTS:-})
fold_aliases=(${=fold_hosts})
if [[ ${PLAIN_MATRIX_ON_HOST:-0} != 1 ]] && (( ! local_run )); then
  source scripts/lib/remote.zsh
  [[ -n $host ]] || host=$(remote_default_host)
  if [[ $host == fold ]]; then
    host=local
    for h in $fold_aliases; do host=auto:$h; break; done
  fi
  # A test Mac whose Device Hub can't be driven never gets the rows that need it: auto: waits for
  # this Mac's slot instead; a test Mac named outright stops the run now, not after a sync, a
  # wait in the queue and a build.
  if (( ${#hub_rows} )) && [[ -n $host && $host != local ]]; then
    target=$(build_host ${host#auto:} 2>/dev/null) && target=${target%% *} || target=${host#auto:}
    if (( ! ${fold_aliases[(Ie)$target]} )) && [[ $host == auto:* ]]; then
      print "matrix: ${(j:, :)hub_rows} need Device Hub, which $target can't drive: waiting for this Mac's slot"
      host=local
    elif (( ! ${fold_aliases[(Ie)$target]} )); then
      print -u2 -r -- "matrix: ${(j:, :)hub_rows} need Device Hub to fold the Duo, and it can't be driven on $target (PLAIN_FOLD_HOSTS: ${fold_hosts:-none}). Run them with --host fold (this Mac), or leave them out of --rows."
      exit 2
    fi
  fi
  if [[ $host == local || $host == auto:* ]]; then
    here="${sim_reset_env}${xcb_idle_env}PLAIN_MATRIX_ON_HOST=1 scripts/matrix.sh ${(j: :)${(@q)forward}} --out ${(q)out}; r=\$?; rm -rf build/sim build/build.log; exit \$r"
    rc=0
    if [[ $host == local ]]; then
      print "== matrix on this Mac (local slot)"
      local_slot_run wait $here || rc=$?
      exit $rc
    fi
    local_slot_run try $here || rc=$?
    if (( rc != 75 )); then
      print "results: $out (this Mac's local slot)"
      exit $rc
    fi
    host=${host#auto:}
    print "matrix: this Mac's slot is taken; running on $host"
  fi
  if [[ -n $host ]]; then
    lane=$(remote_lane)
    remote_out=build/matrix-out
    print "== matrix on $host (lane $lane)"
    rc=0
    remote_run $host $lane \
      "rm -rf $remote_out; ${sim_reset_env}${xcb_idle_env}PLAIN_MATRIX_ON_HOST=1 scripts/matrix.sh ${(j: :)${(@q)forward}} --out $remote_out" \
      || rc=$?
    rm -rf $out
    mkdir -p $out
    remote_pull $host $lane $remote_out/ $out/ --exclude '*.xcresult' || true
    # No summary: the run stopped before its rows (a host that can't drive Device Hub exits 2).
    [[ -f $out/summary.txt ]] || { print -u2 "no results came back from $host"; exit $(( rc ? rc : 1 )); }
    failed=0
    [[ -d $out/sheets ]] || make_sheets
    (( failed && ! rc )) && rc=1
    print "results: $out"
    exit $rc
  fi
fi

if [[ ${PLAIN_MATRIX_ON_HOST:-0} != 1 ]]; then
  print "matrix: running on this Mac (no --host, no PLAIN_TEST_HOST)"
fi
if (( ! ${#tests} )) || [[ "${tests[*]}" != *Capture* ]]; then
  if [[ $mode == full ]]; then
    tests+=(-only-testing:PlainUITests/CaptureTests -only-testing:PlainUITests/FocusCaptureTests)
  else
    tests+=(-only-testing:PlainUITests/FocusCaptureTests/testCaptureAddressFocus)
  fi
fi

# The Mac that runs the rows: Device Hub must answer before anything is built (test Macs on
# 2026-12-17: -1712 on every Duo inner row, found only after the build and the phone rows).
if (( ${#hub_rows} )) && ! probe=$(scripts/duo-fold.sh --probe 2>&1); then
  print -u2 -r -- "matrix: ${(j:, :)hub_rows} need Device Hub to fold the Duo, and it can't be driven on this Mac: ${probe##*duo-fold: }. Run them with --host fold, or leave them out of --rows."
  exit 2
fi

# Every launch is isolated from the owner's data (docs/development.md, "Test isolation").
scripts/lib/check-isolation.zsh
(( build )) && scripts/build.sh

rm -rf $out
mkdir -p $out
summary=$out/summary.txt
note() { print -r -- "$*" | tee -a $summary; }

background=()
recorders=()
# Ends the row's recordings: `simctl io recordVideo` writes its file on SIGINT; one that is still
# going 30 s later is killed.
stop_recorders() {
  local pid i
  for pid in $recorders; do kill -INT $pid 2>/dev/null || true; done
  for pid in $recorders; do
    for i in {1..30}; do kill -0 $pid 2>/dev/null || break; sleep 1; done
    if kill -0 $pid 2>/dev/null; then
      kill -9 $pid 2>/dev/null || true
      note "a recording was killed before it was written; its video may be cut short"
    fi
    wait $pid 2>/dev/null || true
  done
  recorders=()
}
duo_open=""
duo_open_udid=""
cleanup() {
  local pid u state=""
  stop_recorders
  for pid in $background; do kill $pid 2>/dev/null || true; done
  for u in $SIM_SET_USED; do
    pkill -f "appResize start --device $u" 2>/dev/null || true
  done
  if [[ -n $duo_open ]]; then
    if [[ -n $duo_open_udid ]]; then
      state=$(_sim_device_state "$duo_open_udid") || state=""
    fi
    if [[ -z $duo_open_udid || $state == Booted ]]; then
      if scripts/duo-fold.sh "$duo_open" Closed >/dev/null 2>&1 \
         || scripts/duo-fold.sh "$duo_open" Closed >/dev/null 2>&1; then
        duo_open=""
        duo_open_udid=""
      else
        print -u2 "matrix: could not fold $duo_open back Closed on exit"
      fi
    fi
  fi
  sim_set_release_devices
}
trap cleanup EXIT
trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
# Every screen is in set 1 only; a second copy is made only for the devices two jobs need at once.
PLAIN_SIM_SET=${PLAIN_SIM_SET:-1} sim_set_claim
RUNTIME=$(sim_runtime_for com.apple.CoreSimulator.SimDeviceType.iPhone-17) || exit 1
DUO_RUNTIME=$(sim_runtime_for com.apple.CoreSimulator.SimDeviceType.iPhone-Duo) || exit 1

close_duo() {
  local row_id=$1 sim_name=$2 log=$3 was_opened=${4:-1}
  local rc1=0 rc2=0
  scripts/duo-fold.sh "$sim_name" Closed >>"$log" 2>&1 || rc1=$?
  if (( rc1 == 0 )); then
    duo_open=""
    duo_open_udid=""
    return 0
  fi
  scripts/duo-fold.sh "$sim_name" Closed >>"$log" 2>&1 || rc2=$?
  if (( rc2 == 0 )); then
    duo_open=""
    duo_open_udid=""
    return 0
  fi
  if (( ! was_opened && rc1 == 3 && rc2 == 3 )); then
    duo_open=""
    duo_open_udid=""
    return 0
  fi
  note "$row_id: could not fold Duo back Closed after retry (see $row_id/duo-fold.log)"
  print -u2 "matrix: $row_id: could not fold $sim_name back Closed after retry (see $row_id/duo-fold.log)"
  failed=1
  return 1
}

# Keeps the app in the simulator's resizable window at the given size while the tests run,
# starting a new appResize session each time the tests relaunch the app.
keep_resized() {
  local udid=$1 size=$2 owner=$3 last="" pid session="" state=""
  while true; do
    if ! kill -0 "$owner" 2>/dev/null; then
      [[ -n $session ]] && kill "$session" 2>/dev/null || true
      return 0
    fi
    state=$(_sim_device_state "$udid") || state=""
    if [[ $state != Booted ]]; then
      [[ -n $session ]] && kill "$session" 2>/dev/null || true
      return 0
    fi
    # awk reads to the end: an early exit can SIGPIPE simctl, and pipefail with set -e ends the loop.
    pid=$(with_timeout 60 xcrun simctl spawn $udid launchctl list 2>/dev/null | awk '/UIKitApplication:dev\.abrahamgonzalez\.plainbrowser\[/ && !found {print $1; found = 1}') || pid=""
    # A new app (the tests relaunched it), or a session that ended without taking the app.
    [[ -n $session ]] && ! kill -0 $session 2>/dev/null && last=""
    if [[ -n $pid && $pid != - && $pid != $last ]]; then
      [[ -n $session ]] && kill "$session" 2>/dev/null || true
      sleep 1
      xcrun devicectl device appResize start --device $udid --preferred-size $size >/dev/null 2>&1 &
      session=$!
      last=$pid
    fi
    sleep 2
  done
}

note "matrix: $mode, ${#rows} rows, tests: ${tests[*]#-only-testing:}${lang:+, language $lang}"
note "started $(date '+%Y-%m-%d %H:%M'), $(git rev-parse --short HEAD 2>/dev/null || print unknown)"
failed=0
for row in $rows; do
  IFS='|' read -r id type screen size appearance motion _ <<<"$row"
  dir=$out/$id
  mkdir -p $dir
  print "== $id ($type, $screen, text $size, $appearance, motion $motion)"

  runtime=$RUNTIME
  [[ $type == iPhone-Duo ]] && runtime=$DUO_RUNTIME
  devtype=com.apple.CoreSimulator.SimDeviceType.$type
  udid=$(sim_set_device $devtype $runtime) || exit 1
  name=$(sim_set_name $SIM_SET $devtype) || exit 1
  # Every row resets the device, even when two rows share a device type, so settings never leak.
  sim_set_reset $udid $runtime || exit 1
  sim_boot $udid || exit 1
  with_timeout 60 xcrun simctl ui $udid appearance $appearance
  with_timeout 60 xcrun simctl ui $udid content_size $size
  # A new simulator's keyboard first shows its slide-to-type introduction over the keys.
  with_timeout 60 xcrun simctl spawn $udid defaults write com.apple.Preferences DidShowContinuousPathIntroduction -bool true
  # iOS 27 still showed it with that key alone (keyboard pass, 2026-12-05): the keyboard's own
  # domain and the gesture keyboard's key too.
  with_timeout 60 xcrun simctl spawn $udid defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
  with_timeout 60 xcrun simctl spawn $udid defaults write com.apple.Preferences DidShowGestureKeyboardIntroduction -bool true
  if [[ $motion == reduce ]]; then
    with_timeout 60 xcrun simctl spawn $udid defaults write com.apple.Accessibility ReduceMotionEnabled -bool true
  elif [[ $motion == contrast ]]; then
    with_timeout 60 xcrun simctl ui $udid increase_contrast enabled
  elif [[ $motion == transparency ]]; then
    with_timeout 60 xcrun simctl spawn $udid defaults write com.apple.Accessibility EnhancedBackgroundContrastEnabled -bool true
  fi

  orientation=portrait extra="" how="" held="" duo_opened=0 resize_pid=""
  case $screen in
    landscape) orientation=landscape ;;
    portrait) ;;
    window:*)  # An iPad window: the UI tests drag the system's resize grabber to this size.
      IFS=: read -r _ orientation held <<<"$screen"
      note "$id: a window of $held pt (resize grabber, -PlainWindowSize)"
      ;;
    *)  # The Duo: a fold state, then a rotation for the inner portrait rows.
      how="Device Hub"
      for step in ${(s:+:)screen}; do
        if (( resizable )); then
          how=""
          break
        fi
        if [[ $step != Closed ]]; then
          duo_open=$name
          duo_open_udid=$udid
        fi
        fold_rc=0
        scripts/duo-fold.sh "$name" "$step" >>$dir/duo-fold.log 2>&1 || fold_rc=$?
        if (( fold_rc != 0 )); then
          if (( fold_rc == 3 )) && [[ $step == Open ]] && (( ! duo_opened )); then
            # Open failed before pressing any button: nothing changed.
            duo_open=""
            duo_open_udid=""
          elif [[ $step != Closed ]]; then
            duo_opened=1
          fi
          how=""
          break
        fi
        if [[ $step != Closed ]]; then
          duo_opened=1
        elif [[ $duo_open == "$name" ]]; then
          duo_open=""
          duo_open_udid=""
        fi
        sleep 2
      done
      if [[ -z $how && $screen == Open* ]] && (( ! resizable )); then
        # Never a silent stand-in: a row that was not captured says so, loudly, and fails the run.
        # A locked screen hides Device Hub's windows and menus from System Events.
        why="Device Hub not driven: see $id/duo-fold.log"
        ioreg -n Root -d1 | grep -q '"CGSSessionScreenIsLocked"=Yes' && why="screen locked ($why)"
        note "$id: NOT captured: $why"
        print -r -- "matrix: $id NOT captured: $why" >&2
        failed=1
        if (( duo_opened )); then
          close_duo "$id" "$name" "$dir/duo-fold.log" || exit 1
        fi
        _sim_set_shutdown "$udid" || {
          note "$id: failed to shut down $name ($udid)"
          print -u2 "matrix: failed to shut down $name ($udid)"
          exit 1
        }
        continue
      elif [[ -z $how && $screen == Open* ]]; then
        how="the resizable window (--resizable), not the Duo's inner screen"
        extra="-PlainIgnoreOcclusions"
        window=951x669
        [[ $screen == *Rotate* ]] && window=669x951
        keep_resized $udid $window $$ &
        resize_pid=$!
        background+=($resize_pid)
      elif [[ -z $how ]]; then
        how="the simulator's default (closed); Device Hub not driven"
      fi
      ;;
  esac
  [[ -n $how ]] && note "$id: fold from $how"
  # The inner screen held open, driven for real: its shots come sideways (make_sheets).
  [[ $how == "Device Hub" && $screen == Open ]] && touch $dir/.upright
  # Turned to portrait for real: its shots come upside down, untagged (pick_shots).
  [[ $how == "Device Hub" && $screen == Open+Rotate* ]] && touch $dir/.turned

  result=$dir/result.xcresult
  warmup_rc=0
  if [[ -n $held ]]; then
    # A new install's first scene comes up full screen whatever its size restrictions say: one
    # run of the warm-up test first saves the window's scene, which the row's own run restores.
    xcb_idle_guard "$xcb_idle" "$dir/warmup.log" \
      env TEST_RUNNER_PLAIN_MATRIX_ARGS="-PlainWindowSize $held${app_args:+ ${app_args[*]}}" TEST_RUNNER_PLAIN_MATRIX_WINDOW="$held" \
      TEST_RUNNER_PLAIN_MATRIX_ORIENTATION="$orientation" TEST_RUNNER_PLAIN_TEST_LANGUAGE="$lang" \
      xcodebuild -project Plain.xcodeproj -scheme Plain -destination "id=$udid" -derivedDataPath build/sim \
      -only-testing:PlainUITests/IPadCaptureTests/testCapture0WindowWarmUp test-without-building || warmup_rc=$?
  fi
  xcb_rc=0
  recorders=()
  if (( record )) && (( warmup_rc != 124 )); then
    # A device records one screen at a time. The Duo: the screen the row is on, from its ports
    # in `simctl io enumerate` (a "Display class: 0" port each; the inner one the wider), else
    # the default screen.
    displays=("")
    if [[ $type == iPhone-Duo ]]; then
      with_timeout 60 xcrun simctl io $udid enumerate >$dir/displays.txt 2>&1 || true
      pick=$(awk -v open=$([[ $screen == Open* ]] && print 1 || print 0) 'BEGIN { RS = ""; best = ""; }
        /Display class: 0/ {
          if (!match($0, /[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}/)) next
          id = substr($0, RSTART, RLENGTH); w = 0
          if (match(tolower($0), /width[^0-9]*[0-9]+/)) { s = substr(tolower($0), RSTART, RLENGTH); gsub(/[^0-9]/, "", s); w = s + 0 }
          if (best == "" || (open && w > bw) || (!open && w < bw)) { best = id; bw = w }
        }
        END { print best }' $dir/displays.txt 2>/dev/null || true)
      if [[ -n $pick ]]; then
        displays=($pick)
      else
        note "$id: no screen found in $id/displays.txt; the default screen is recorded"
      fi
    fi
    n=0
    for display in "${displays[@]}"; do
      n=$(( n + 1 ))
      file=$dir/run.mp4 log=$dir/rec.log
      [[ -n $display ]] && file=$dir/run-$n.mp4 log=$dir/rec-$n.log
      xcrun simctl io $udid recordVideo --codec=h264 --force ${display:+--display=$display} $file >$log 2>&1 &
      recorders+=($!)
    done
    started=0
    for i in {1..40}; do
      cat $dir/rec*.log(N) /dev/null | grep -q "Recording started" && { started=1; break; }
      sleep 0.25
    done
    (( started )) || note "$id: the recording did not start (see $id/rec*.log)"
    /usr/bin/python3 -c 'import time; print("%.3f" % time.time())' >$dir/run-t0.txt
  fi
  if (( warmup_rc == 124 )); then
    verdict=failed
    failed=1
  else
    xcb_idle_guard "$xcb_idle" "$dir/xcodebuild.log" \
      env TEST_RUNNER_PLAIN_CAPTURE=1 TEST_RUNNER_PLAIN_CAPTURE_FAVORITES=1 TEST_RUNNER_PLAIN_CAPTURE_HISTORY=1 \
      TEST_RUNNER_PLAIN_CAPTURE_TAG=focus TEST_RUNNER_PLAIN_MATRIX_ARGS="$extra${held:+ -PlainWindowSize $held}${app_args:+ ${app_args[*]}}" TEST_RUNNER_PLAIN_MATRIX_WINDOW="$held" \
      TEST_RUNNER_PLAIN_MATRIX_ORIENTATION="$orientation" TEST_RUNNER_PLAIN_TEST_LANGUAGE="$lang" TEST_RUNNER_PLAIN_MATRIX_TEXT_SIZE="$size" \
      xcodebuild -project Plain.xcodeproj -scheme Plain -destination "id=$udid" \
      -derivedDataPath build/sim -resultBundlePath "$result" \
      -test-timeouts-enabled YES -default-test-execution-time-allowance 300 \
      -maximum-test-execution-time-allowance 600 $tests \
      test-without-building || xcb_rc=$?
    if (( xcb_rc == 0 )); then
      verdict=passed
    else
      verdict=failed
      failed=1
    fi
  fi
  stop_recorders
  # A display that recorded nothing (an id that was no screen) leaves an empty file.
  if (( record )); then
    for file in $dir/run*.mp4(N); do [[ -s $file ]] || rm -f $file; done
    if [[ -z $(print -l $dir/run*.mp4(N)) ]]; then
      note "$id: no recording was saved"
      failed=1
    fi
  fi
  if [[ -n $extra ]]; then
    if [[ -n $resize_pid ]]; then
      kill $resize_pid 2>/dev/null || true
      wait $resize_pid 2>/dev/null || true
      background=(${background:#$resize_pid})
      resize_pid=""
    fi
    pkill -f "appResize start --device $udid" 2>/dev/null || true
  fi
  counts=""
  if [[ -f $result/Info.plist ]]; then
    counts=$(xcrun xcresulttool get test-results summary --path $result 2>/dev/null \
      | jq -r '"\(.passedTests) passed, \(.failedTests) failed, \(.skippedTests) skipped"' 2>/dev/null) || counts=""
    # Every screen a test attached, as <screen>@<width>x<height>.png (FocusCaptureTests names
    # each <screen>-<width>x<height>); make_sheets picks one per screen (pick_shots).
    if xcrun xcresulttool export attachments --path $result --output-path $dir/attachments >/dev/null 2>&1; then
      jq -r '.[].attachments[] | [.exportedFileName, .suggestedHumanReadableName] | @tsv' \
        $dir/attachments/manifest.json | while IFS=$'\t' read -r file label; do
        [[ $file == *.png || $file == *.jpeg || $file == *.jpg ]] || continue
        shot=${label%.*}
        shot=${shot%_[0-9]*_*}              # Xcode's _<index>_<uuid> suffix
        size=main
        if [[ $shot == *-[0-9]##x[0-9]## ]]; then
          size=${shot##*-}
          shot=${shot%-*}
        fi
        shot=${shot//[^A-Za-z0-9._-]/_}
        sips -s format png $dir/attachments/$file --out $dir/$shot@$size.png >/dev/null
      done
    fi
    rm -rf $dir/attachments
    # In the resizable window the shots are the whole Resizable display (3x), the window in its
    # top left corner.
    [[ -n $extra ]] && print -r -- "$(( ${window%x*} * 3 ))x$(( ${window#*x} * 3 ))+0+0" > $dir/.crop
  fi
  if (( warmup_rc == 124 )); then
    note "$id: $verdict; warm-up xcodebuild stopped after $xcb_idle s without output; log: $id/warmup.log"
  else
    idle_note=""
    (( xcb_rc == 124 )) && idle_note="; xcodebuild stopped after $xcb_idle s without output"
    note "$id: $verdict${counts:+ ($counts)}$([[ -f $result/Info.plist ]] || print ' (no complete result bundle)')${idle_note}; log: $id/xcodebuild.log"
  fi
  # A key test whose launch got no key skipped: named, so it never reads as a pass.
  note_key_skips $dir/xcodebuild.log $id
  # The idle probe's log is in the app's container, which goes with the simulator: keep it first.
  if (( ${app_args[(I)-PlainIdleProbe]} )); then
    container=$(with_timeout 60 xcrun simctl get_app_container $udid dev.abrahamgonzalez.plainbrowser data 2>/dev/null) \
      && cp $container/tmp/plain-idle-probe.log $dir/ 2>/dev/null \
      || note "$id: no idle probe log"
  fi
  if (( duo_opened )); then
    close_duo "$id" "$name" "$dir/duo-fold.log" || exit 1
  fi
  # One booted simulator at a time: the machine is shared and often loaded.
  _sim_set_shutdown "$udid" || {
    note "$id: failed to shut down $name ($udid)"
    print -u2 "matrix: failed to shut down $name ($udid)"
    exit 1
  }
done

make_sheets
exit $failed
