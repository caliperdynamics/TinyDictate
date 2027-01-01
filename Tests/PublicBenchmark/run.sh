#!/bin/sh
# Run the app's plain batch decoder on public recordings.
set -eu
cd "$(dirname "$0")/../.."
dir=${BENCH_DIR:-build/real-asr}
mkdir -p "$dir"
if [ "$#" -eq 0 ]; then
    set -- build/public-bench/cv/manifest-300.json build/public-bench/librispeech/manifest-300.json build/public-bench/fleurs/en_us/manifest-250.json
fi
for manifest do
    test -f "$manifest" || { echo "Missing manifest $manifest" >&2; exit 1; }
done
res=build/TinyDictate.app/Contents/Resources
# Compile together to reuse the exact private audio loader and normalization.
{ cat Sources/Bench.swift; echo; cat Tests/PublicBenchmark/compare.swift; } > "$dir/main.swift"
ASR_LIB=$(scripts/tinyasr.sh)
xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 \
    -import-objc-header Sources/bridging.h -Xcc -I"${TINYASR:-../tinyasr}/include" -L "$ASR_LIB" -ltinyasr \
    Sources/Transcriber.swift Sources/TextComparison.swift "$dir/main.swift" -o "$dir/compare"
"$dir/compare" "$res/models" "$@" > "$dir/paired.jsonl.tmp"
python3 Tests/PublicBenchmark/report.py "$dir/paired.jsonl.tmp"
mv "$dir/paired.jsonl.tmp" "$dir/paired.jsonl"
