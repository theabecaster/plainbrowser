#!/usr/bin/env bash
# Runs one command of the pipeline with the App Store Connect key in a file, and removes the file when
# the command ends, however it ends (.github/workflows/testflight.yml). Only the steps that talk to
# Apple use it; the compile, XcodeGen and the app's checks never see the key.
#
#   ASC_KEY_P8=... ASC_KEY_ID=... ASC_ISSUER_ID=... scripts/tf-key.sh <command> [arguments]
#
# The command gets ASC_KEY (the file), ASC_KEY_ID and ASC_ISS, and not the key's text. A missing secret
# is a failure: the environment exists by the time this runs, so somebody has to know.
set -euo pipefail
for name in ASC_KEY_P8 ASC_KEY_ID ASC_ISSUER_ID; do
  if [[ -z ${!name:-} ]]; then
    echo "::error::The secret $name is missing in this environment. The owner runs scripts/tf-secrets-setup.sh once"
    exit 1
  fi
done
export ASC_KEY="${RUNNER_TEMP:?}/asc-key.p8" ASC_ISS=$ASC_ISSUER_ID ASC_KEY_ID
trap 'rm -f "$ASC_KEY"' EXIT
trap 'exit 130' INT TERM HUP
rm -f "$ASC_KEY"
(umask 077; printf '%s\n' "$ASC_KEY_P8" > "$ASC_KEY")
unset ASC_KEY_P8 ASC_ISSUER_ID
if ! grep -q 'BEGIN PRIVATE KEY' "$ASC_KEY"; then
  echo "::error::The secret ASC_KEY_P8 does not hold a .p8 key. The owner runs scripts/tf-secrets-setup.sh again"
  exit 1
fi
"$@"
