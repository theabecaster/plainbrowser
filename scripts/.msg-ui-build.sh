scripts/build.sh >/dev/null 2>&1; r=$?
grep -E "error:" build/build.log | grep -E "^/|Sources/" | sed "s|.*/Packages/PlainKit/||" | sort -u | head -${1:-60}
echo "exit $r"
