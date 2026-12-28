#!/bin/zsh
# The owner's one step for the TestFlight and App Store pipeline: puts the App Store Connect key into
# GitHub (docs/development.md, "TestFlight"). Agents never run it.
#
#   scripts/tf-secrets-setup.sh
#
# It asks for three things: the key file Apple gave you, its key id and the issuer id. Nothing you type
# or paste is shown, written to a file, or put on a command line: each value goes straight to
# `gh secret set`, which encrypts it before it leaves this Mac. It stops before it asks for anything
# when GitHub's two environments are missing or open to other branches. At the end it lists names only.
# Run it again to put in a new key; the old values are replaced.
set -euo pipefail
unsetopt xtrace verbose
cd "${0:A:h:h}"
die() { print -u2 -r -- "Stopped: $*"; exit 1; }
ENVS=(testflight app-store)
PAGE=https://appstoreconnect.apple.com/access/integrations/api

command -v gh >/dev/null || die "the GitHub command line tool (gh) is not installed."
gh auth status >/dev/null 2>&1 || die "gh is not signed in. Run: gh auth login"
REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner) || die "gh does not know this repository."
for e in $ENVS; do
  GITHUB_REPOSITORY=$REPO python3 -I scripts/lib/tf_rules.py environment $e \
    || die "the environment $e is not ready on GitHub. Nothing was asked or sent. Tell the lead."
done

print -r -- "
1. In App Store Connect: Users and Access > Integrations > App Store Connect API > Team Keys.
   $PAGE
2. Press +, name it \"Plain GitHub\", give it the access \"Admin\", press Generate.
3. Press Download next to it. Apple lets you do that once.

This key can do everything your account can in App Store Connect, for all your apps. If it ever leaks,
press Revoke on that same page: it stops working at once.
"
[[ -n ${TF_SETUP_NO_OPEN:-} ]] || open $PAGE 2>/dev/null || true

print -n "Drag the downloaded AuthKey_….p8 file into this window and press Return: "
read -r FILE || die "no file given."
FILE=${(Q)${FILE% }}   # the Terminal adds a space and escapes what it must
FILE=${FILE/#\~\//$HOME/}
[[ -f $FILE ]] || die "there is no file there."
[[ $(head -1 < $FILE) == "-----BEGIN PRIVATE KEY-----"* ]] || die "that file is not an App Store Connect key."

# Apple's file name holds the key id.
KEY_ID=""
[[ ${FILE:t} =~ '^AuthKey_([A-Z0-9]{8,14})( ?\([0-9]+\))?\.p8$' ]] && KEY_ID=$match[1]
if [[ -z $KEY_ID ]]; then
  print -n "Key ID (in the list next to the key; not shown here): "
  read -rs KEY_ID || die "no key id given."; print
fi
[[ $KEY_ID =~ '^[A-Z0-9]{8,14}$' ]] || die "that is not a key id (10 letters and digits)."
print -n "Issuer ID (above the list, press Copy; not shown here): "
read -rs ISSUER || die "no issuer id given."; print
ISSUER=${ISSUER//[[:space:]]/}
[[ $ISSUER =~ '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$' ]] || die "that is not an issuer id."

# One read-only question that only an Admin key gets answered, so a wrong key never reaches GitHub.
answer=$(ASC_KEY=$FILE ASC_KEY_ID=$KEY_ID ASC_ISS=$ISSUER node scripts/asc.mjs GET "/v1/users?limit=1&fields%5Busers%5D=roles" 2>/dev/null) \
  || die "could not ask Apple. Is this Mac online?"
case ${answer%%$'\n'*} in
  200) ;;
  401) die "Apple does not know this key: the key, its id and the issuer id do not belong together." ;;
  403) die "Apple says this key is not an Admin key. Make one with the access \"Admin\"." ;;
  *) die "Apple answered ${answer%%$'\n'*}. Try again in a few minutes." ;;
esac
unset answer

for e in $ENVS; do
  gh secret set ASC_KEY_P8 --env $e --repo $REPO < $FILE >/dev/null || die "GitHub did not take ASC_KEY_P8 for $e. Run this again."
  print -rn -- $KEY_ID | gh secret set ASC_KEY_ID --env $e --repo $REPO >/dev/null || die "GitHub did not take ASC_KEY_ID for $e. Run this again."
  print -rn -- $ISSUER | gh secret set ASC_ISSUER_ID --env $e --repo $REPO >/dev/null || die "GitHub did not take ASC_ISSUER_ID for $e. Run this again."
done
unset KEY_ID ISSUER

print
for e in $ENVS; do
  names=(${(f)"$(gh secret list --env $e --repo $REPO --json name -q '.[].name')"})
  for n in ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_P8; do
    (( ${names[(Ie)$n]} )) || die "$e has no $n. Run this again."
  done
  print -r -- "$e holds: ${(j:, :)names}"
done
print -r -- "
Done. Last thing: keep the key file in your password manager, then delete the download."
