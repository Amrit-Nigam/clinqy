#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -parse-as-library Sources/Clinqy/{SQLiteDatabase,TaskContext,ActionOutcome,TaskStore,BackgroundPolicy,RunSupervisor,CompanionTasks}.swift tests/CompanionTaskTests.swift -o "$TEST_DIR/check"
"$TEST_DIR/check"
