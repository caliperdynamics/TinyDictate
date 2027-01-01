#!/bin/sh
# Build TinyDictate.app, linking the static tinyasr library.
#   TINYASR=/path/to/tinyasr   (default: ../tinyasr)
#   MODEL=en-ru-uk             model file stem in tinyasr/models
set -eu

ROOT="$(cd "$(dirname "$0")" && pwd)"
TINYASR="${TINYASR:-$ROOT/../tinyasr}"
MODEL="${MODEL:-en-ru-uk}"
APP="$ROOT/build/TinyDictate.app"
RES="$APP/Contents/Resources"

ASR_LIB=$(TINYASR="$TINYASR" "$ROOT/scripts/tinyasr.sh")

SDK=$("$ROOT/scripts/sparkle.sh")
mkdir -p "$APP/Contents/Frameworks"
ditto "$SDK/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
LLAMA=$("$ROOT/scripts/llama.sh")
rm -rf "$APP/Contents/Frameworks/llama.framework"
ditto "$LLAMA/llama.framework" "$APP/Contents/Frameworks/llama.framework"
rm -rf "$APP/Contents/Frameworks/llama.framework/Headers" "$APP/Contents/Frameworks/llama.framework/Modules" \
  "$APP/Contents/Frameworks/llama.framework/Versions/A/Headers" "$APP/Contents/Frameworks/llama.framework/Versions/A/Modules"
mkdir -p "$APP/Contents/MacOS" "$RES/models"

mkdir -p "$ROOT/build"
SHIM="$ROOT/build/ExceptionShim.o"
xcrun clang -fobjc-arc -O -target arm64-apple-macosx15.0 \
  -c "$ROOT/Sources/ExceptionShim.m" -o "$SHIM"

xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 \
  -import-objc-header "$ROOT/Sources/bridging.h" \
  -Xcc -I"$TINYASR/include" \
  -L "$ASR_LIB" -ltinyasr \
  -F"$LLAMA" -framework llama \
  -F"$SDK" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -framework AppKit -framework AVFoundation -framework ApplicationServices -framework CoreGraphics \
  -o "$APP/Contents/MacOS/TinyDictate" \
  "$SHIM" "$ROOT"/Sources/*.swift

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
if [ -n "${LOCAL_BUNDLE_ID:-}" ]; then
  if [ "$LOCAL_BUNDLE_ID" != "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" ]; then
    plutil -replace SUFeedURL -string 'https://github.com/caliperdynamics/TinyDictate/releases/latest/download/appcast.xml' "$APP/Contents/Info.plist"
  fi
  plutil -replace CFBundleIdentifier -string "$LOCAL_BUNDLE_ID" "$APP/Contents/Info.plist"
fi
cp "$ROOT/Resources/AppIcon.icns" "$ROOT/Resources/Mark.svg" "$RES/"
ditto "$ROOT/Resources/Integrations" "$RES/Integrations"
mkdir -p "$RES/sounds"
cp "$ROOT"/Resources/sounds/*.wav "$RES/sounds/"
mkdir -p "$RES/Licenses"
cp "$SDK/LICENSE" "$RES/Licenses/Sparkle.txt"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md" "$RES/Licenses/"
cp "$ROOT"/LICENSES/* "$RES/Licenses/"

gzip -dc "$TINYASR/models/$MODEL.tzf.gz" > "$RES/models/model.tzf"
gzip -dc "$TINYASR/models/silero_vad.onnx.gz" > "$RES/models/silero_vad.onnx"
gzip -dc "$TINYASR/models/tinypar.tpar.gz" > "$RES/models/tinypar.tpar"

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/"Apple Development: / {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
  echo "No signing identity found. Using ad hoc signing." >&2
  IDENTITY=-
fi
codesign --force --sign "$IDENTITY" "$APP/Contents/Frameworks/llama.framework"
# codesign takes its identifier from the built Info.plist.
codesign --force --sign "$IDENTITY" "$APP"
echo "Built $APP (model: $MODEL)"
