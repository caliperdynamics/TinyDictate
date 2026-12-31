#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build
xcrun swiftc -swift-version 5 Sources/HinglishTransliteration.swift Sources/HinglishLexicon.swift \
    Sources/Log.swift Sources/SpeechModel.swift Tests/Hinglish/main.swift -o build/hinglish-tests
build/hinglish-tests "$@"
