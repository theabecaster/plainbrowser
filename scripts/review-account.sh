#!/bin/zsh
# App Review's accounts (docs/app-review-guide.md, "The review accounts"; decisions "App Review:
# the review accounts"). Never prints a code; prints an address only when asked (address).
#
#   scripts/review-account.sh generate             make both addresses and codes; store them in this
#                                                  Mac's login Keychain: plain-review-account (the
#                                                  reviewer) and plain-review-team (Plain Team)
#   scripts/review-account.sh rotate               new codes, same addresses (then railway, a redeploy,
#                                                  bot-keychain, and `plain-server review unlock`)
#   scripts/review-account.sh railway              set the four PLAIN_REVIEW_* variables on production
#                                                  (plain-server, production), from the Keychain, by
#                                                  stdin, without a deploy (run where `railway link`
#                                                  points at plainbrowser-prod)
#   scripts/review-account.sh bot-keychain <host>  copy plain-review-team into <host>'s login Keychain
#                                                  (the Mac that runs `launchagent.sh --review`): a
#                                                  test Mac's alias (mac2) or an ssh host name
#   scripts/review-account.sh reset [team <id>] [api]  delete the reviewer's (or, with team, Plain Team's
#                                                  account <id>) through the API, as the
#                                                  app's Delete Account does (default api: production);
#                                                  then run `railway ssh -- ./plain-server review setup`
#   scripts/review-account.sh address              print the reviewer's address (for App Store Connect)
#   scripts/review-account.sh code                 copy the reviewer's code to the clipboard (not printed)
set -eu
REVIEW=plain-review-account
TEAM=plain-review-team
DOMAIN=plainbrowser.com

die() { print -u2 -- "review-account: $*"; exit 1; }
have() { /usr/bin/security find-generic-password -s "$1" >/dev/null 2>&1; }
account_of() { /usr/bin/security find-generic-password -s "$1" 2>/dev/null | sed -n 's/^ *"acct"<blob>="\(.*\)"$/\1/p'; }
code_of() { /usr/bin/security find-generic-password -s "$1" -w 2>/dev/null; }

# 6 digits from the OS's CSPRNG, never one digit repeated or a straight run (config.ReviewCodeStrong).
new_code() {
  /usr/bin/python3 -I -c '
import secrets
while True:
    c = "".join(secrets.choice("0123456789") for _ in range(6))
    d = [(int(c[i+1]) - int(c[i])) % 10 for i in range(5)]
    if not (all(x == 0 for x in d) or all(x == 1 for x in d) or all(x == 9 for x in d)):
        print(c); break'
}
# A local part no one guesses: <prefix>-<8 random letters and digits>.
new_address() { print -- "$1-$(/usr/bin/python3 -I -c 'import secrets; print("".join(secrets.choice("abcdefghjkmnpqrstuvwxyz23456789") for _ in range(8)))')@$DOMAIN"; }

# Writes one generic password through `security -i` on stdin, so the code is never in a process's arguments.
store() { # service account code
  print -r -- "add-generic-password -U -s $1 -a $2 -w $3" | /usr/bin/security -i >/dev/null
}

cmd=${1:-}
case $cmd in
generate)
  if have $REVIEW || have $TEAM; then
    die "the Keychain already holds $REVIEW or $TEAM; use rotate for new codes (the addresses stay: the accounts are theirs)"
  fi
  r=$(new_code); t=$(new_code)
  while [ "$t" = "$r" ]; do t=$(new_code); done
  store $REVIEW "$(new_address review)" "$r"
  store $TEAM "$(new_address team)" "$t"
  unset r t
  print "stored $REVIEW and $TEAM in the login Keychain"
  ;;
rotate)
  have $REVIEW && have $TEAM || die "run generate first"
  old_r=$(code_of $REVIEW); old_t=$(code_of $TEAM)
  r=$(new_code); while [ "$r" = "$old_r" ]; do r=$(new_code); done
  t=$(new_code); while [ "$t" = "$r" ] || [ "$t" = "$old_t" ]; do t=$(new_code); done
  store $REVIEW "$(account_of $REVIEW)" "$r"
  store $TEAM "$(account_of $TEAM)" "$t"
  unset r t old_r old_t
  print "new codes for $REVIEW and $TEAM (same addresses); now: railway, a redeploy, bot-keychain <host>, then railway ssh -- ./plain-server review unlock"
  ;;
railway)
  have $REVIEW && have $TEAM || die "run generate first"
  set_var() { # name value-from-stdin
    railway variable set "$1" --stdin --skip-deploys -s plain-server -e production >/dev/null || die "railway refused $1"
    print "set $1"
  }
  account_of $REVIEW | set_var PLAIN_REVIEW_EMAIL
  code_of $REVIEW | set_var PLAIN_REVIEW_CODE
  account_of $TEAM | set_var PLAIN_REVIEW_TEAM_EMAIL
  code_of $TEAM | set_var PLAIN_REVIEW_TEAM_CODE
  print "no deploy was started; the variables apply at the next deploy"
  ;;
bot-keychain)
  host=${2:-}; [ -n "$host" ] || die "usage: bot-keychain <host>"
  have $TEAM || die "run generate first"
  # A test Mac's alias (PLAIN_BUILD_HOSTS in scripts/local.env) becomes its ssh host.
  # Messages name the alias, never the machine.
  if r=$( (cd "${0:A:h:h}" && zsh scripts/lib/plain-remote.zsh --resolve "$host") 2>/dev/null); then
    ssh_host=${r#* } host=${r%% *}
  else
    ssh_host=$host host=remote
  fi
  print -r -- "add-generic-password -U -s $TEAM -a $(account_of $TEAM) -w $(code_of $TEAM)" |
    ssh "$ssh_host" /usr/bin/security -i >/dev/null || die "could not write $host's Keychain (is the user logged in?)"
  ssh "$ssh_host" /usr/bin/security find-generic-password -s $TEAM >/dev/null || die "$host does not show $TEAM"
  print "copied $TEAM to $host's login Keychain"
  ;;
reset)
  # reset [team [<expected account id>]] [api]: the reviewer by default; `team` deletes Plain Team's
  # review-made account (docs/messages-prod-deploy.md §11 step 3), and only when it is the expected id.
  item=$REVIEW who=reviewer expect=""
  if [ "${2:-}" = team ]; then item=$TEAM who=team expect=${3:-}; shift 2; [ -n "$expect" ] && shift; else shift; fi
  [ "$who" = team ] && [ -z "$expect" ] && die "reset team needs the account id it must delete (review status prints it)"
  api=${1:-https://api.plainbrowser.com}
  have $item || die "run generate first"
  # The address and code go to Python on stdin, never in its arguments or environment.
  { account_of $item; code_of $item; } | /usr/bin/python3 -I -c '
import json, sys, urllib.request, urllib.error
api = sys.argv[1]
email, code = sys.stdin.readline().strip(), sys.stdin.readline().strip()
def call(path, body, token=None):
    req = urllib.request.Request(api + path, data=json.dumps(body).encode(), method="POST",
        headers={"Content-Type": "application/json", "Plain-Client": "ios/1/1"})
    if token: req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read(); return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read(); return e.code, (json.loads(raw) if raw else {})
s, b = call("/v1/auth/email/start", {"email": email})
if s != 204: sys.exit("start: %d %s (retry in a minute if rate_limited)" % (s, b.get("error")))
s, b = call("/v1/auth/email/finish", {"email": email, "code": code, "allow_create": False})
if s == 401 and b.get("error") == "email_code_expired":
    # The server stores the review code only for the marked account: none to delete.
    print("the reviewer has no account to delete (check: railway ssh -- ./plain-server review status)"); sys.exit(0)
if s != 200: sys.exit("finish: %d %s (a wrong code: are the Keychain and Railway codes the same?)" % (s, b.get("error")))
account = b["account"]["id"]
who, expect = sys.argv[2], sys.argv[3]
if expect and account != expect: sys.exit("refused: signed in as %s, expected %s; nothing deleted" % (account, expect))
s, b = call("/v1/account/delete", {}, b["session_token"])
if s != 200: sys.exit("delete: %d %s" % (s, b.get("error")))
print("deleted the %s account %s; now run: railway ssh -- ./plain-server review setup" % (who, account))' "$api" "$who" "$expect"
  ;;
address)
  have $REVIEW || die "run generate first"
  account_of $REVIEW
  ;;
code)
  have $REVIEW || die "run generate first"
  code_of $REVIEW | tr -d '\n' | pbcopy
  print "the reviewer's code is on the clipboard"
  ;;
*)
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
  ;;
esac
