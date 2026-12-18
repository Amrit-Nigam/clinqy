#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -f "$out/instant"; rmdir "$out"' EXIT
swiftc -parse-as-library -O Sources/Clinqy/{Secrets,InputPlan,InstantCommand}.swift tests/InstantCommandTests.swift -o "$out/instant"
"$out/instant"
