#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
xcrun swiftc -swift-version 5 Sources/SmartDictation.swift Sources/CaretSpacing.swift Sources/Vocabulary.swift Tests/main.swift -o build/smart-tests
build/smart-tests "$@"
