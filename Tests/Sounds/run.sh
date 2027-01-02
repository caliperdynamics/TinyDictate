#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build
xcrun swiftc -swift-version 5 Sources/Log.swift Sources/Sounds.swift Tests/Sounds/main.swift -o build/sound-tests
build/sound-tests "${1:-build/TinyDictate.app}"
