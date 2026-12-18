#!/bin/bash
# Offscreen Mac dashboard integration tests. The executable never starts the app delegate.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} == --skip-build ]]; then shift; else swift build -j 4; fi
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir "$out/home" "$out/tmp"
cp website/public/fonts/Geist*.woff2 "$out/"
cp assets/AppIcon.icns "$out/"
arch=$(uname -m)

# Use SwiftPM's debug link inputs, omitting the desktop app's main.swift.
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
objects = [p for p in paths if not p.endswith(("/main.o", "/main.swift.o"))]
assert len(paths) == len(objects) + 1, "Expected one desktop entry point"
print(*objects, sep="\n")
PY
swiftc -parse-as-library -target "$arch-apple-macosx14.0" -I "$module" \
    -Xcc "-fmodule-map-file=$PWD/$map" -framework Carbon -framework ApplicationServices \
    tests/DashboardTests.swift -Xlinker -filelist -Xlinker "$out/objects" -o "$out/dashboard-tests"

# An explicit missing executable prevents fallback searches of Homebrew and /usr/local.
env -i PATH=/usr/bin:/bin HOME="$out/home" CFFIXED_USER_HOME="$out/home" TMPDIR="$out/tmp/" \
    CLAUDE_PATH="$out/missing" CODEX_PATH="$out/missing" AGY_PATH="$out/missing" \
    "$out/dashboard-tests" "$out/home" ${1:+--renders}
if [[ -n ${1:-} ]]; then
    mkdir -p "$1"
    cp "$out/home/"*.png "$1/"
fi
