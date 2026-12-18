#!/bin/bash
# Compile local service and protocol fixtures. No Keychain access or external request is performed.
set -eu
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library Sources/Clinqy/{Secrets,ServiceConnections,ConnectionTransport,ConnectionInvocation,DirectConnectionTools,GoogleConnectionTools}.swift \
  tests/ConnectionTests.swift -o "$out/connections"
"$out/connections"
if [[ "${1:-}" == "--loopback" ]]; then
  swiftc -parse-as-library Sources/Clinqy/{Secrets,ServiceConnections,ConnectionTransport}.swift \
    tests/MCPLoopbackTests.swift -o "$out/mcp"
  node tests/mcp-loopback.mjs "$out/mcp"
fi
