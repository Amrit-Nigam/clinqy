#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# Use real field-editor key events without a window or a running model.
sed '/^struct CommandShortcutsView:/,$d' Sources/Clinqy/CommandShortcutsView.swift > "$out/Keys.swift"
swiftc -parse-as-library Sources/Clinqy/{CommandPresentation,WorkspaceShortcut}.swift "$out/Keys.swift" tests/CommandPresentationTests.swift -o "$out/test"
"$out/test"
