#!/bin/sh
# Smoke test for the streaming session (--livetest) and the full-context pass (--selftest).
# Requires a built app: ./build.sh
set -eu
cd "$(dirname "$0")/.."
APP=build/TinyDictate.app/Contents/MacOS/TinyDictate
if [ ! -x "$APP" ]; then
    echo "build the app first: ./build.sh" >&2
    exit 1
fi
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tinydictate-live.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# Pin a voice tinyasr handles reliably (the default system voice varies per Mac).
say -v Samantha -o "$TMP/t.aiff" "Hello, this is a test of live tiny A S R dictation."
afconvert -f WAVE -d LEI16@16000 -c 1 "$TMP/t.aiff" "$TMP/t.wav"
python3 - "$TMP/t.wav" "$TMP/t.f32le" <<'PY'
import struct, sys, wave
with wave.open(sys.argv[1]) as w:
    assert w.getframerate() == 16000 and w.getnchannels() == 1
    raw = w.readframes(w.getnframes())
samples = struct.unpack("<%dh" % (len(raw) // 2), raw)
with open(sys.argv[2], "wb") as f:
    f.write(struct.pack("<%df" % len(samples), *[s / 32768.0 for s in samples]))
PY

LIVE=$("$APP" --livetest "$TMP/t.f32le" --lang en --chunk-ms 100 2>"$TMP/live.err")
echo "live final: $LIVE"
grep -qi "preview" "$TMP/live.err"
echo "$LIVE" | grep -qi "dictation"

FULL=$("$APP" --selftest "$TMP/t.f32le" --lang en --beam 16 2>/dev/null)
echo "full pass:  $FULL"
echo "$FULL" | grep -qi "dictation"

echo "live smoke test passed"
