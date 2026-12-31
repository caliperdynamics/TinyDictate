#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build
dir=$(mktemp -d "$PWD/build/stream-test.XXXXXX")
trap 'rm -rf "$dir"' EXIT
say -o "$dir/test.aiff" 'Hello, this is a test of tiny A S R dictation.'
ffmpeg -v error -i "$dir/test.aiff" -ar 48000 -ac 1 -f f32le "$dir/test.raw"
ASR_LIB=$(scripts/tinyasr.sh)
SHIM="$dir/ExceptionShim.o"
xcrun clang -fobjc-arc -O -target arm64-apple-macosx15.0 -c Sources/ExceptionShim.m -o "$SHIM"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 \
  -import-objc-header Sources/bridging.h -Xcc -I"${TINYASR:-../tinyasr}/include" \
  -L "$ASR_LIB" -ltinyasr "$SHIM" \
  Sources/Recorder.swift Sources/Microphones.swift Sources/Log.swift Sources/Transcriber.swift \
  Sources/HinglishTransliteration.swift Sources/HinglishLexicon.swift \
  Sources/Hud.swift Sources/VoiceSpectrum.swift Sources/DictationFocus.swift Sources/LiveDictation.swift Sources/LiveCancellation.swift Sources/Continuation.swift \
  Sources/Hotkey.swift Sources/CaretSpacing.swift Sources/Vocabulary.swift Sources/TerminalEdit.swift \
  Sources/AgentIntegrations.swift Sources/PromptHook.swift Sources/TextComparison.swift \
  Tests/Streaming/main.swift -o "$dir/test"
"$dir/test" "${1:-build/TinyDictate.app}/Contents/Resources/models" "$dir/test.raw"
