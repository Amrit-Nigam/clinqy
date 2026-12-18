#!/bin/bash
# Local JS/TS fixtures only. No app launch, account, model or outside folder.
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d /private/tmp/clinqy-project-XXXXXX)
trap 'rm -rf "$out"' EXIT
sed '/^\/\/ MARK: - Projection/,$d' Sources/Clinqy/OnboardingArt.swift > "$out/Brand.swift"
swiftc -parse-as-library "$out/Brand.swift" Sources/Clinqy/{ProjectWalkthroughReader,ProjectWalkthrough}.swift tests/ProjectWalkthroughTests.swift -o "$out/walkthrough"
cd "$out"
env -i HOME="$out" CFFIXED_USER_HOME="$out" PATH=/usr/bin:/bin "$out/walkthrough" "$out"
