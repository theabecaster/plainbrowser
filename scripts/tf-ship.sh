#!/bin/zsh
# The pipeline's build on a GitHub Mac (.github/workflows/testflight.yml; docs/development.md,
# "TestFlight"). Locally, scripts/testflight.sh does the same work its own way.
#
#   scripts/tf-ship.sh archive <build>  compile and archive. No key: the archive is signed ad hoc, which
#                                       keeps the entitlements in it, and Apple signs it at the export.
#                                       Needs TEAM (the entitlements name it)
#   scripts/tf-ship.sh sign <build>     Apple's cloud signing makes the .ipa. Needs the key (scripts/tf-key.sh)
#   scripts/tf-ship.sh signed <build>   checks the app in the .ipa. No key
#   scripts/tf-ship.sh upload <build>   sends it, with its symbols. Needs the key
#
# The log is public: xcodebuild's own output stays in files that go with the runner, and only its error
# lines are shown. The archive, the .ipa and the dSYMs never leave the runner except to Apple.
set -euo pipefail
cd "${0:A:h:h}"
die() { print -r -- "::error::$*"; exit 1; }
[[ $# == 2 && $2 == <-> && ${#2} == 10 ]] || { print -u2 "usage: scripts/tf-ship.sh archive|sign|signed|upload <build>"; exit 2; }
BUILD=$2 OUT=${RUNNER_TEMP:?}/ship
mkdir -p $OUT
errors() { grep -E 'error:|\*\* [A-Z ]+FAILED' $1 | sort -u | head -20 || true; }

case $1 in
  archive)
    [[ ${TEAM:-} =~ '^[A-Z0-9]{10}$' ]] || die "no team"
    # The app's help is stamped with this build: an article that is not out yet stays out.
    scripts/help-build.sh --build $BUILD || die "could not stamp the help for build $BUILD"
    xcodegen generate --quiet
    began=$SECONDS
    xcodebuild -project Plain.xcodeproj -scheme Plain -configuration Release -destination 'generic/platform=iOS' \
        -archivePath $OUT/Plain.xcarchive -derivedDataPath $OUT/dd \
        CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- AD_HOC_CODE_SIGNING_ALLOWED=YES DEVELOPMENT_TEAM=$TEAM \
        AppIdentifierPrefix=$TEAM. CURRENT_PROJECT_VERSION=$BUILD archive > $OUT/archive.log 2>&1 \
      || { errors $OUT/archive.log; die "the archive failed: this commit does not compile for a phone"; }
    print "archived in $(( SECONDS - began )) s"
    python3 -I scripts/lib/tf_rules.py app-check $OUT/Plain.xcarchive/Products/Applications/Plain.app --build $BUILD ;;
  sign)
    cat > $OUT/ExportOptions.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>teamID</key><string>${TEAM:?}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
EOF
    xcodebuild -exportArchive -archivePath $OUT/Plain.xcarchive -exportOptionsPlist $OUT/ExportOptions.plist \
        -exportPath $OUT/export -allowProvisioningUpdates -authenticationKeyPath $ASC_KEY \
        -authenticationKeyID $ASC_KEY_ID -authenticationKeyIssuerID $ASC_ISS > $OUT/sign.log 2>&1 \
      || { errors $OUT/sign.log; die "Apple's signing failed. Nothing was uploaded"; }
    [[ -f $OUT/export/Plain.ipa ]] || die "the export made no Plain.ipa. Nothing was uploaded" ;;
  signed)
    # What Apple signed is what people get: checked again, now with the production rights.
    mkdir -p $OUT/ipa
    ditto -xk $OUT/export/Plain.ipa $OUT/ipa
    python3 -I scripts/lib/tf_rules.py app-check $OUT/ipa/Payload/Plain.app --build $BUILD --signed ;;
  upload)
    xcrun altool --upload-package $OUT/export/Plain.ipa --api-key $ASC_KEY_ID --api-issuer $ASC_ISS \
        --p8-file-path $ASC_KEY > $OUT/upload.log 2>&1 \
      || { grep -iE 'error' $OUT/upload.log | sort -u | head -20 || true; die "the upload failed"; }
    print "uploaded build $BUILD" ;;
  *) die "unknown step $1" ;;
esac
