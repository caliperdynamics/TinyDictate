#!/bin/sh
# Build the app's streaming variant without modifying the shared tinyasr checkout.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
src=${TINYASR:-"$root/../tinyasr"}
work="$root/build/tinyasr-240ms"
session="$src/src/session.rs"
if ! grep -qx 'const REFRESH: i64 = 5120;' "$session" ||
   ! grep -qx 'pub(crate) const SR: i64 = 16000;' "$session"; then
    echo "Unexpected tinyasr refresh or sample rate. Recheck the 240 ms adaptation in scripts/tinyasr.sh." >&2
    exit 1
fi
mkdir -p "$work/src"
cp -p "$src/Cargo.toml" "$work/"
rsync -a --checksum --delete --exclude=/session.rs "$src/src/" "$work/src/"
# Keep the 320 ms first pass, silence thresholds and adaptive CPU limit intact.
tmp=$(mktemp "$work/session.XXXXXX")
trap 'rm -f "$tmp"' EXIT
sed -e 's/^const REFRESH: i64 = 5120;$/const REFRESH: i64 = SR * 240 \/ 1000;/' \
    -e 's/Re-decode at least this often (0.32 s)/Re-decode at least this often (0.24 s)/' \
    -e 's/every 0.32 s of new audio/every 0.24 s of new audio/' "$session" > "$tmp"
if ! cmp -s "$tmp" "$work/src/session.rs"; then
    mv "$tmp" "$work/src/session.rs"
fi
cargo build --manifest-path "$work/Cargo.toml" --target-dir "$work/target" --release --features c-api >&2
echo "$work/target/release"
