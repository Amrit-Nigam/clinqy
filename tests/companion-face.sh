#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    Sources/Clinqy/CompanionFace.swift tests/CompanionFaceTests.swift -o "$out/check"
"$out/check" "$@"
