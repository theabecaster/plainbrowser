cd Packages/PlainKit
swift test --filter 'MessagesTests\.' > ../../build-live.txt 2>&1
grep -E 'error:|✘|Test run with' ../../build-live.txt | head -60
