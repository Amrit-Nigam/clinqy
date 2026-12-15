#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -parse-as-library Sources/Clinqy/Config.swift Sources/Clinqy/AskingPolicy.swift Sources/Clinqy/Safety.swift Sources/Clinqy/NativeInputTiming.swift Sources/Clinqy/SkyLight.swift Sources/Clinqy/ActionOutcome.swift Sources/Clinqy/TaskContext.swift Sources/Clinqy/ObservationGeometry.swift Sources/Clinqy/NativeWindowObservation.swift Sources/Clinqy/AXEngine.swift Sources/Clinqy/AXLabelFallback.swift Sources/Clinqy/AXTreeBudget.swift Sources/Clinqy/InputPlan.swift Sources/Clinqy/Clipboard.swift tests/NativeCompatibilityTests.swift -o "$TEST_DIR/native-compatibility"
"$TEST_DIR/native-compatibility"
