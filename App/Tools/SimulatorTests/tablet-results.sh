#!/bin/bash
# Called after each tablet phase, including when XCTest reported a failure.
set -euo pipefail
case "$1" in
  layout) result=Layout ;;
  ipad) result=iPad ;;
  *) exit 2 ;;
esac
out="$GITHUB_WORKSPACE/build"
folder="$out/$1"
if [[ -d "$out/$result.xcresult" ]]; then
  xcrun xcresulttool export attachments --path "$out/$result.xcresult" --output-path "$folder" ||
    echo "::warning::Could not extract all the iPad screenshots"
fi
mkdir -p "$folder"
awk -v start="=== $1 ===" '
     /^=== / { active = ($0 == start) }
     active && /error:|Test [Cc]ase .* (passed|failed|skipped)|Executed .* tests?/ { print }' \
  "$out/xcodebuild.log" > "$folder/results.txt"
