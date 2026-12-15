#!/bin/bash
# Local Mac integration check. Run in an unlocked desktop session.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} == --skip-build ]]; then shift; else swift build -j 4; fi
mode=offscreen
if [[ ${1:-} == --menu ]]; then mode=menu; shift; fi
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir "$out/home"
cp website/public/fonts/Geist*.woff2 "$out/"
arch=$(uname -m)

# Link the debug app without its process entry point. SwiftPM uses either
# the Xcode build system or its native directory layout.
if [[ -e .build/debug/ObjCCatch.o ]]; then
    base=.build/out/Intermediates.noindex
    module=$base/Clinqy.build/Debug/Clinqy-p.build/Objects-normal/$arch
    map=$base/GeneratedModuleMaps/ObjCCatch.modulemap
    links=$module/Clinqy.LinkFileList
else
    module=.build/debug/Modules
    map=.build/debug/ObjCCatch.build/module.modulemap
    links=.build/debug/Clinqy.product/Objects.LinkFileList
fi
python3 - "$links" > "$out/objects" <<'PY'
import pathlib, shlex, sys
lines = pathlib.Path(sys.argv[1]).read_text().splitlines()
paths = lines if all(pathlib.Path(line).is_file() for line in lines) else shlex.split(" ".join(lines))
assert len([p for p in paths if p.endswith(("/main.o", "/main.swift.o"))]) == 1
for path in paths:
    if not path.endswith(("/main.o", "/main.swift.o")):
        print(path)
PY
swiftc -parse-as-library -target "$arch-apple-macosx14.0" -I "$module" \
    -Xcc "-fmodule-map-file=$PWD/$map" -framework Carbon -framework ApplicationServices \
    tests/CompanionCenterTests.swift -Xlinker -filelist -Xlinker "$out/objects" -o "$out/check"
env -i PATH=/usr/bin:/bin PROVIDER=ollama HOME="$out/home" CFFIXED_USER_HOME="$out/home" \
    "$out/check" "$out/home" "$mode"
if [[ $# == 1 ]]; then
    mkdir -p "$1"
    cp "$out/home/"*.png "$1/"
fi
