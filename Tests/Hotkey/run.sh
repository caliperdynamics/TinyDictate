#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 Sources/Hotkey.swift Tests/Hotkey/main.swift -o build/hotkey-tests
build/hotkey-tests
