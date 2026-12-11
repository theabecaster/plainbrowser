#!/bin/sh
# Runs the test friends on this Mac under a LaunchAgent (docs/decisions.md,
# "Messages: test friends on the dev server"). Run it on the always-on Mac:
#   launchagent.sh [--review] install <plain-friends binary>   copy it to ~/.local/bin, (re)start the agent
#   launchagent.sh [--review] uninstall                         stop it and remove the agent and binary (state kept)
#   launchagent.sh [--review] status | logs [n] | restart
#   launchagent.sh [--review] new-device   after a server database restore: stop, forget the
#                                          session (keys kept), start; it enrolls a new device
#   launchagent.sh [--review] health    is it up? agent loaded, process alive, heartbeat fresh,
#                                       event stream connected, Mac set never to sleep; exit 1 if not
# The dev sign-in secret must be in this Mac's login Keychain, service
# plain-dev-auth-secret. State: ~/Library/Application Support/plain-friends.
# --review runs Plain Team for App Review on production instead (review.go;
# docs/app-review-guide.md): its own agent, binary, log and state
# (plain-review-friend), and the Keychain item plain-review-team.
set -eu
NAME=plain-friends
ARGS=""
if [ "${1:-}" = "--review" ]; then
  NAME=plain-review-friend
  ARGS="<string>-review</string>"
  shift
fi
STATE="$HOME/Library/Application Support/$NAME"
LABEL=com.plainbrowser.$NAME
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
BIN=$HOME/.local/bin/$NAME
LOG=$HOME/Library/Logs/$NAME.log
DOMAIN=gui/$(id -u)
case "${1:-}" in
install)
  [ -x "${2:-}" ] || { echo "usage: $0 install <binary>" >&2; exit 2; }
  mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  install -m 0755 "$2" "$BIN"
  cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string>$ARGS</array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
PL
  launchctl bootstrap "$DOMAIN" "$PLIST"
  echo "installed; logs: $LOG" ;;
uninstall)
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  rm -f "$PLIST" "$BIN"
  echo "removed (state kept in ~/Library/Application Support/$NAME)" ;;
status) launchctl print "$DOMAIN/$LABEL" | grep -E "state|pid|last exit" ;;
logs) tail -n "${2:-50}" "$LOG" ;;
restart) launchctl kickstart -k "$DOMAIN/$LABEL" && echo "restarted" ;;
new-device)
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  ok=0
  "$BIN" $(printf '%s' "$ARGS" | sed 's/<[^>]*>//g') -new-device || ok=1
  launchctl bootstrap "$DOMAIN" "$PLIST"
  if [ "$ok" = 0 ]; then echo "started; it signs in as a new device"
  else echo "the session could not be reset (see above); started again as it was" >&2; exit 1; fi ;;
health)
  # The bot rewrites <state>/<name>.heartbeat.json every minute (stream.go). It holds
  # no message content, keys or codes, so it is printed whole.
  bad=0
  if info=$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null); then
    pid=$(printf '%s\n' "$info" | awk '$1 == "pid" && $2 == "=" { print $3; exit }')
    exit_line=$(printf '%s\n' "$info" | awk -F' = ' '/last exit code/ { print $2; exit }')
    runs=$(printf '%s\n' "$info" | awk -F' = ' '$1 ~ /^[[:space:]]*runs$/ { print $2; exit }')
    echo "agent: loaded ($LABEL), started ${runs:-?} times since loaded, last exit: ${exit_line:-none}"
    [ "${runs:-0}" -le 3 ] || echo "  many starts: read the logs for FATAL (a disk that can't be written)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      echo "process: alive, pid $pid"
    else
      echo "process: NOT running"; bad=1
    fi
  else
    echo "agent: NOT loaded ($LABEL)"; bad=1
  fi
  found=0
  for hb in "$STATE"/*.heartbeat.json; do
    [ -f "$hb" ] || continue
    found=1
    age=$(( $(date +%s) - $(stat -f %m "$hb") ))
    if [ "$age" -le 180 ]; then
      echo "heartbeat: fresh, ${age} s old ($(basename "$hb"))"
    else
      echo "heartbeat: STALE, ${age} s old ($(basename "$hb"))"; bad=1
    fi
    cat "$hb"
    grep -q '"state": "connected"' "$hb" || { echo "event stream: NOT connected"; bad=1; }
  done
  [ "$found" = 1 ] || { echo "heartbeat: none in $STATE"; bad=1; }
  sleep_min=$(pmset -g 2>/dev/null | awk '$1 == "sleep" { print $2; exit }')
  if [ "${sleep_min:-}" = "0" ]; then
    echo "sleep: never"
  else
    echo "sleep: after ${sleep_min:-?} min; App Review needs it never to sleep (sudo pmset -a sleep 0)"; bad=1
  fi
  [ "$bad" = 0 ] && echo "OK" || echo "NOT OK"
  exit "$bad" ;;
*) echo "usage: $0 [--review] install <binary> | uninstall | status | logs [n] | restart | new-device | health" >&2; exit 2 ;;
esac
