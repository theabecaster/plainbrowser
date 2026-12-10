set -u
xcodegen generate --quiet
mkdir -p build
xcodebuild -project Plain.xcodeproj -scheme Plain -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath build/sim ARCHS=$(uname -m) SWIFT_EMIT_LOC_STRINGS=YES build-for-testing > build/build.log 2>&1; echo "build exit $?"
grep -E 'error:' build/build.log | sort -u | head
echo "stringsdata: $(find build/sim -name '*.stringsdata' | wc -l)"
python3 scripts/l10n.py verify build/sim 2>&1 | tail -5
app=$(find build/sim/Build/Products -maxdepth 2 -name Plain.app | head -1); echo "app $app"
ls $app | grep -E 'lproj|loctable|strings'; ls $app/*.lproj 2>/dev/null
for x in $app/PlugIns/*.appex; do echo "$x: $(ls $x | grep -E 'lproj|loctable' | tr '\n' ' ')"; done
ls build/sim/Build/Products/*/ | head -30
rm -rf build/l10n && mkdir -p build/l10n && find build/sim -name '*.stringsdata' -print0 | tar -czf build/l10n/stringsdata.tgz --null -T -
ls -la build/l10n
ls $(find build/sim/Build/Products -maxdepth 2 -name "PlainUITests-Runner.app" | head -1)/PlugIns/*.xctest 2>/dev/null | grep -E "lproj|loctable"
echo "df $(df -h / | tail -1)"
