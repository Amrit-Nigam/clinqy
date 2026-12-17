#!/bin/bash
# The optional --system fixture briefly keeps the display awake. No desktop capture or media is needed.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir "$out/home"
binary="$out/clinqy-playback-${out##*.}"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    Sources/Clinqy/{PlaybackMode,VideoPlayback}.swift tests/PlaybackTests.swift -o "$binary"
env -i PATH=/usr/bin:/bin HOME="$out/home" CFFIXED_USER_HOME="$out/home" "$binary" "$out/home" "$@"
