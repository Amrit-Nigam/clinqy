#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -f "$out"/{ObjCCatch.o,module.modulemap,live}; rmdir "$out"' EXIT
clang -mmacosx-version-min=14.0 -fobjc-arc -I Sources/ObjCCatch/include -c Sources/ObjCCatch/ObjCCatch.m -o "$out/ObjCCatch.o"
printf 'module ObjCCatch { header "%s/Sources/ObjCCatch/include/ObjCCatch.h" export * }\n' "$PWD" > "$out/module.modulemap"
swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -I "$out" "$out/ObjCCatch.o" Sources/Clinqy/{PlaybackMode,Secrets,InstantCommand,LiveRealtimeProtocol,LiveRealtime,LiveMicrophone,LiveCompanion,LiveCompanionView}.swift tests/LiveCompanionTests.swift -o "$out/live"
"$out/live"
