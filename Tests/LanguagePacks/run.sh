#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 Sources/LanguagePacks.swift Tests/LanguagePacks/main.swift -o build/language-packs-tests
build/language-packs-tests
