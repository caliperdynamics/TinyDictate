#!/bin/sh
# Fetch the pinned llama.cpp framework and keep only what the app embeds.
set -eu
cd "$(dirname "$0")/.."
version=b13876
dir="build/llama-$version"
if [ ! -d "$dir/llama.framework" ]; then
    mkdir -p build
    tmp=$(mktemp -d build/llama.XXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    curl --proto '=https' -fsSL "https://github.com/ggml-org/llama.cpp/releases/download/$version/llama-$version-xcframework.zip" -o "$tmp/archive.zip"
    echo "a90cdf6b0b8548ac9629ab3f8a89fd67d6b28dc0776846d0d98133d4b0b36765  $tmp/archive.zip" | shasum -a 256 -c - >&2
    ditto -xk "$tmp/archive.zip" "$tmp/sdk"
    mkdir "$tmp/out"
    ditto --arch arm64 "$tmp/sdk/build-apple/llama.xcframework/macos-arm64_x86_64/llama.framework" "$tmp/out/llama.framework"
    mv "$tmp/out" "$dir"
fi
echo "$PWD/$dir"
