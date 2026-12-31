#!/bin/sh
# Build TinyDictate.app, linking the static tinyasr library.
#   TINYASR=/path/to/tinyasr   (default: ../tinyasr)
#   MODELS="en-ru-uk hi-mr-ur" model pack stems in tinyasr/models (space separated)
#   MODEL=en-ru-uk             legacy single-pack override (used when MODELS is unset)
#
# The first pack is bundled as Resources/models/model.tzf (primary); each
# additional pack becomes Resources/models/model-<stem>.tzf (e.g.
# model-hi-mr-ur.tzf). All packs share silero_vad.onnx and tinypar.tpar.
set -eu

ROOT="$(cd "$(dirname "$0")" && pwd)"
TINYASR="${TINYASR:-$ROOT/../tinyasr}"
MODELS="${MODELS:-${MODEL:-en-ru-uk hi-mr-ur}}"
APP="$ROOT/build/TinyDictate.app"
RES="$APP/Contents/Resources"

ASR_LIB=$(TINYASR="$TINYASR" "$ROOT/scripts/tinyasr.sh")

SDK=$("$ROOT/scripts/sparkle.sh")
mkdir -p "$APP/Contents/Frameworks"
ditto "$SDK/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
mkdir -p "$APP/Contents/MacOS" "$RES/models"

mkdir -p "$ROOT/build"
SHIM="$ROOT/build/ExceptionShim.o"
xcrun clang -fobjc-arc -O -target arm64-apple-macosx15.0 \
  -c "$ROOT/Sources/ExceptionShim.m" -o "$SHIM"

xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 \
  -import-objc-header "$ROOT/Sources/bridging.h" \
  -Xcc -I"$TINYASR/include" \
  -L "$ASR_LIB" -ltinyasr \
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

# Remove stale bundles from earlier builds with a different MODELS list.
rm -f "$RES"/models/model.tzf "$RES"/models/model-*.tzf
FIRST=1
for PACK in $MODELS; do
  if [ "$FIRST" = 1 ]; then
    gzip -dc "$TINYASR/models/$PACK.tzf.gz" > "$RES/models/model.tzf"
    FIRST=0
  else
    gzip -dc "$TINYASR/models/$PACK.tzf.gz" > "$RES/models/model-$PACK.tzf"
  fi
done
gzip -dc "$TINYASR/models/silero_vad.onnx.gz" > "$RES/models/silero_vad.onnx"
gzip -dc "$TINYASR/models/tinypar.tpar.gz" > "$RES/models/tinypar.tpar"

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/"Apple Development: / {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
  echo "No signing identity found. Using ad hoc signing." >&2
  IDENTITY=-
fi
# codesign takes its identifier from the built Info.plist.
codesign --force --sign "$IDENTITY" "$APP"
echo "Built $APP (models: $MODELS)"
