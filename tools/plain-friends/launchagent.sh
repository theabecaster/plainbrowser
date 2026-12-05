#!/bin/sh
# Runs the test friends on this Mac under a LaunchAgent (docs/decisions.md,
# "Messages: test friends on the dev server"). Run it on the always-on Mac:
#   launchagent.sh install <plain-friends binary>   copy it to ~/.local/bin, (re)start the agent
#   launchagent.sh uninstall                         stop it and remove the agent and binary (state kept)
#   launchagent.sh status | logs
# The dev sign-in secret must be in this Mac's login Keychain, service
# plain-dev-auth-secret. State: ~/Library/Application Support/plain-friends.
set -eu
LABEL=com.plainbrowser.plain-friends
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
BIN=$HOME/.local/bin/plain-friends
LOG=$HOME/Library/Logs/plain-friends.log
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
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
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
  echo "removed (state kept in ~/Library/Application Support/plain-friends)" ;;
status) launchctl print "$DOMAIN/$LABEL" | grep -E "state|pid|last exit" ;;
logs) tail -n "${2:-50}" "$LOG" ;;
*) echo "usage: $0 install <binary> | uninstall | status | logs [n]" >&2; exit 2 ;;
esac
