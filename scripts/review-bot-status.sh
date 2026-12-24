#!/bin/zsh
# Is Plain Team, the App Review bot, up? (docs/app-review-guide.md, "Keeping Plain Team up".)
# Runs `launchagent.sh --review health` on the Mac that runs the bot, over ssh: the LaunchAgent is
# loaded, the process is alive, the heartbeat is under 3 minutes old, the event stream is
# connected, and the Mac never sleeps. Prints no secret. Exit 0 when all hold, 1 when not.
#
#   scripts/review-bot-status.sh [host]   host: a test Mac's alias (default mac2, from
#                                         PLAIN_BUILD_HOSTS in scripts/local.env) or an ssh host name
set -eu
root=${0:A:h:h}
host=${1:-mac2}
# A test Mac's alias becomes its ssh host. Messages name the alias, never the machine.
if r=$( (cd "$root" && zsh scripts/lib/plain-remote.zsh --resolve "$host") 2>/dev/null); then
  ssh_host=${r#* } host=${r%% *}
else
  ssh_host=$host host=remote
fi
print "Plain Team on $host:"
ssh -o ConnectTimeout=10 -o BatchMode=yes "$ssh_host" 'sh -s -- --review health' \
  < "$root/tools/plain-friends/launchagent.sh"
