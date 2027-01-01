#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build
dir=$(mktemp -d "$PWD/build/cleanup-test.XXXXXX")
trap 'rm -rf "$dir"' EXIT
LLAMA=$(scripts/llama.sh)
xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 \
  -F"$LLAMA" -framework llama -Xlinker -rpath -Xlinker "$LLAMA" \
  Sources/Log.swift Sources/TextComparison.swift Sources/CleanupText.swift Sources/TextCleanup.swift \
  Tests/Cleanup/main.swift -o "$dir/test"
mkdir "$dir/home"
CFFIXED_USER_HOME="$dir/home" "$dir/test" --download
"$dir/test" "$@"
