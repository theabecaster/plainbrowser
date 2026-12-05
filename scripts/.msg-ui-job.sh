# One lean job: unit tests of the lane's own logic, then captures on a few screens.
set -u
(cd Packages/PlainKit && swift test --filter 'MessagesUITests' 2>&1 | grep -E 'Test run with|✘' | tail -8)
scripts/matrix.sh --local --rows "${1:-17}" --out build/msg-ui-shots -only-testing:PlainUITests/MessagesCaptureTests 2>&1 | grep -E '^==|passed|failed' | tail -25
for d in build/msg-ui-shots/*/; do grep -E "error:" $d/xcodebuild.log 2>/dev/null | sed 's|.*PlainUITests/||' | sort -u | head -20; done
echo "job done"
