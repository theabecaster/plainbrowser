# One lean job: unit tests of the lane's own logic, then captures on a few screens.
set -u
(cd Packages/PlainKit && swift test --filter 'MessagesUITests' 2>&1 | grep -E 'Test run with|error|failed|✘|passed' | tail -25)
scripts/matrix.sh --local --rows "${1:-17}" --out build/msg-ui-shots -only-testing:PlainUITests/MessagesCaptureTests 2>&1 | tail -25
cat build/msg-ui-shots/summary.txt 2>/dev/null | tail -20
for d in build/msg-ui-shots/*/; do grep -E "error:|XCTAssert|failed -" $d/xcodebuild.log 2>/dev/null | sort -u | head -20; done
ls build/msg-ui-shots/*/ | head -80
