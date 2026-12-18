#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'if [ -f "$out/live-realtime" ]; then unlink "$out/live-realtime"; fi; rmdir "$out"' EXIT
swiftc -parse-as-library Sources/Clinqy/{Secrets,InstantCommand,LiveRealtimeProtocol,LiveRealtime}.swift tests/LiveRealtimeTests.swift -o "$out/live-realtime"
"$out/live-realtime"
