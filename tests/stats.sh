#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -parse-as-library Sources/Clinqy/Stats.swift tests/StatsTests.swift -o "$TEST_DIR/stats-tests"
"$TEST_DIR/stats-tests"
