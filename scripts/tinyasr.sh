#!/bin/sh
# Build the app's streaming variant without modifying the shared tinyasr checkout.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
src=${TINYASR:-"$root/../tinyasr"}
revision=$(cat "$root/scripts/tinyasr.rev")
if [ "$(git -C "$src" rev-parse HEAD)" != "$revision" ]; then
    echo "Expected tinyasr $revision. See README.md for checkout instructions." >&2
    exit 1
fi
model=${MODEL:-en-ru-uk}
case "$model" in ''|*[!a-zA-Z0-9_-]*) echo "Invalid model name: $model" >&2; exit 1;; esac
# The same Git tree pins the library, headers and all selectable model packs.
changes=$(git -C "$src" status --porcelain --untracked-files=all -- Cargo.toml src include)
if [ -n "$changes" ]; then
    echo "Build requires unmodified tinyasr sources at $revision." >&2
    exit 1
fi
for file in "models/$model.tzf.gz" models/silero_vad.onnx.gz models/tinypar.tpar.gz; do
    expected=$(git -C "$src" rev-parse "$revision:$file")
    if [ "$(git hash-object "$src/$file")" != "$expected" ]; then
        echo "Missing or modified tinyasr model: $file" >&2
        exit 1
    fi
done
work="$root/build/tinyasr-preview"
session="$src/src/session.rs"
if ! grep -Fqx '            w.text = close(&w.text, false, lang);' "$session" ||
   ! grep -qx 'const REFRESH: i64 = 5120;' "$session" ||
   ! grep -qx 'pub(crate) const SR: i64 = 16000;' "$session"; then
    echo "Unexpected tinyasr session code. Recheck the preview adaptations in scripts/tinyasr.sh." >&2
    exit 1
fi
mkdir -p "$work/src"
cp -p "$src/Cargo.toml" "$work/"
rsync -a --checksum --delete --exclude=/session.rs "$src/src/" "$work/src/"
# After 720 ms of continuous quiet, show a provisional full stop in display().
# Leave the actual sentence boundary and finish pass to tinyasr.
tmp=$(mktemp "$work/session.XXXXXX")
trap 'rm -f "$tmp"' EXIT
sed -e '1i\
// Modified by Tiny Dictate: 240 ms refresh and provisional full stop after 720 ms of quiet.
' -e 's/^const REFRESH: i64 = 5120;$/const REFRESH: i64 = SR * 240 \/ 1000;/' \
    -e 's/^            w.text = close(\&w.text, false, lang);$/            w.text = close(\&w.text, self.quiet * FR >= SR * 720 \/ 1000, lang);/' \
    -e 's/Re-decode at least this often (0.32 s)/Re-decode at least this often (0.24 s)/' \
    -e 's/every 0.32 s of new audio/every 0.24 s of new audio/' "$session" > "$tmp"
if ! cmp -s "$tmp" "$work/src/session.rs"; then
    mv "$tmp" "$work/src/session.rs"
fi
cargo build --manifest-path "$work/Cargo.toml" --target-dir "$work/target" --release --features c-api >&2
echo "$work/target/release"
