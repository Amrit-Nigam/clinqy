#!/bin/bash
# Compile just the form state, substituting storage, terminal and network adapters.
# No UI, system prompts, credentials or paid requests.
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
python3 - "$out" <<'PY'
import pathlib, sys
source = pathlib.Path("Sources/Clinqy")
root = pathlib.Path(sys.argv[1])
def section(name, start, end):
    content = (source / (name + ".swift")).read_text()
    return content[content.index(start):content.index(end, content.index(start))]
providers = section("Providers", "enum Provider:", "final class APIChat:")
setup = section("Onboarding", "enum ModelChoice:", "    /// Opens Terminal")
dashboard = section("Dashboard", "@MainActor\nfinal class DashboardModel:", "    func saveLimits()")
(root / "Forms.swift").write_text(
    "import SwiftUI\n" + providers + "\n" + setup +
    "\n    let browsers = [FixtureBrowser]()\n    func watchAutoLoad() {}\n" +
    "    var pendingTest: Task<Void, Never> { connectionTest! }\n}\n" + dashboard + "\n}\n")
PY
swiftc -parse-as-library "$out/Forms.swift" Sources/Clinqy/{ConnectionDrafts,Secrets}.swift tests/ProviderSetupTests.swift -o "$out/forms"
env -i PATH=/usr/bin:/bin HOME="$out" CFFIXED_USER_HOME="$out" "$out/forms"
