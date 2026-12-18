#!/bin/bash
# Use the real executable and two synthetic terminal clients. Never use the operator's CLIs.
set -euo pipefail
cd "$(dirname "$0")/.."
binary="${1:-.build/release/Clinqy}"
[[ -x "$binary" ]]
out="$(mktemp -d)"
server=""
trap 'if [[ -n "$server" ]]; then kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; fi; rm -rf "$out"' EXIT
mkdir -p "$out/home" "$out/tmp"
cat > "$out/codex" <<'CODEX'
#!/bin/bash
set -eu
[[ -z "${OPENAI_API_KEY:-}${ANTHROPIC_API_KEY:-}" ]] || exit 8
if [[ "$*" == "login status" ]]; then echo 'Logged in using ChatGPT' >&2; exit 0; fi
[[ "$1" == "app-server" ]] || exit 9
exec /usr/bin/python3 "$FAKE_SERVER" stream "$FIXTURE/codex.log" "$@"
CODEX
cat > "$out/claude" <<'CLAUDE'
#!/bin/bash
set -eu
[[ -z "${OPENAI_API_KEY:-}${ANTHROPIC_API_KEY:-}" ]] || exit 8
if [[ "$*" == *"auth status --json" ]]; then
    if [[ -f "$FIXTURE/signed-out" ]]; then echo '{"loggedIn":false}'; exit 1; fi
    echo '{"loggedIn":true,"authMethod":"claude.ai"}'
    exit 0
fi
[[ "$*" == *"--strict-mcp-config"* && "$*" == *"--include-partial-messages"* ]] || exit 9
while IFS= read -r line; do
    echo received >> "$FIXTURE/claude.log"
    echo '{"type":"result","subtype":"success","is_error":false,"result":"OK"}'
done
CLAUDE
chmod +x "$out/claude" "$out/codex"
python3 tests/fake-http-provider.py "$out/port" &
server=$!
source tests/wait-for-provider.sh
wait_for_provider "$server" "$out/port"
endpoint="http://127.0.0.1:$(cat "$out/port")/packaged"
run_fixture() {
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$out/home" CFFIXED_USER_HOME="$out/home" TMPDIR="$out/tmp/" \
        PROVIDER="$1" USE_AGY=0 CLAUDE_PATH="$out/claude" CODEX_PATH="$out/codex" CODEX_TRANSPORT=app-server \
        OPENAI_BASE_URL="$endpoint" OPENAI_MODEL=fixture OPENAI_API_KEY=local-test-only ANTHROPIC_API_KEY=local-test-only FIXTURE="$out" \
        FAKE_SERVER="$PWD/tests/fake-codex-server.py" "$binary" model "${@:2}"
}
run_fixture auto > "$out/choices"
grep -q 'Clinqy uses: claude ' "$out/choices"
run_fixture claude-cli test
test "$(wc -l < "$out/claude.log")" -eq 1
touch "$out/signed-out"
run_fixture auto > "$out/choices"
grep -q 'Clinqy uses: codex ' "$out/choices"
run_fixture codex-cli test
test "$(grep -c 'turn/start' "$out/codex.log")" -eq 1
run_fixture openai test
curl -fsS "$endpoint" | python3 -c 'import json,sys; assert len(json.load(sys.stdin)["packaged"]) == 1'
echo 'PASS: packaged app, automatic login selection, isolated Claude and Codex turns and local API response'
