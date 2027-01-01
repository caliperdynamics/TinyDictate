#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build/recent-terms
xcrun swiftc -swift-version 5 Sources/RecentTermRow.swift Tests/RecentTerms/main.swift -o build/recent-terms/test
build/recent-terms/test
