#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(mktemp -d "$PWD/build/language-test.XXXXXX")
trap 'rm -rf "$dir"' EXIT
lib=$(scripts/tinyasr.sh)
xcrun swiftc -swift-version 5 -O -import-objc-header Sources/bridging.h -Xcc -I"${TINYASR:-../tinyasr}/include" \
  -L "$lib" -ltinyasr Sources/Transcriber.swift Sources/LanguagePacks.swift Sources/LanguageWindow.swift Tests/Languages/main.swift -o "$dir/test"
mkdir "$dir/resources"
cp Resources/LanguagePacks.json "$dir/resources/"
ln -s "$PWD/build/TinyDictate.app/Contents/Resources/models" "$dir/resources/models"
"$dir/test" "$dir" "${TINYASR:-../tinyasr}/models" "$@"
