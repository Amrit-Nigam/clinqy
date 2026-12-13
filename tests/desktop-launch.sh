#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -parse-as-library Sources/Clinqy/{ClinqyApplication,DesktopLaunch}.swift tests/DesktopLaunchTests.swift -o "$TEST_DIR/desktop-launch"
"$TEST_DIR/desktop-launch"

# Run the actual bundled wrapper through a symlink with an isolated home and fake
# desktop helpers. Never pass a test URL to Launch Services or the installed app.
(
    export HOME="$TEST_DIR/home"
    export MOCK_LOG="$TEST_DIR/mock.log"
    app="$TEST_DIR/Some Folder/Clinqy.app"
    mkdir -p "$HOME/.config/clinqy" "$app/Contents/Resources" "$app/Contents/MacOS" "$TEST_DIR/tools"
    cp bin/clinqy "$app/Contents/Resources/clinqy"
    ln -s "$app/Contents/Resources/clinqy" "$TEST_DIR/tools/clinqy"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$TEST_DIR/tools/pgrep"
    cat > "$app/Contents/MacOS/Clinqy" <<'STUB'
#!/bin/sh
echo "native $*" >> "$MOCK_LOG"
if [ "$1" = "--check-desktop" ]; then exit "${MOCK_STATUS:-0}"; fi
STUB
    cat > "$TEST_DIR/tools/open" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" >> "$MOCK_LOG"
STUB
    chmod +x "$app/Contents/MacOS/Clinqy" "$TEST_DIR/tools/open" "$TEST_DIR/tools/pgrep"
    export PATH="$TEST_DIR/tools:/usr/bin:/bin"
    printf '%s\n' sample-token > "$HOME/.config/clinqy/cli-token"
    /bin/zsh -f "$TEST_DIR/tools/clinqy" doctor
    grep -Fxq "native doctor" "$MOCK_LOG"
    if MOCK_STATUS=1 /bin/zsh -f "$TEST_DIR/tools/clinqy" extension reload; then
        echo "FAIL: wrapper ignored failed desktop preflight"
        exit 1
    fi
    grep -Fxq "native --check-desktop" "$MOCK_LOG"
    if grep -q "clinqy://" "$MOCK_LOG"; then exit 1; fi
    /bin/zsh -f "$TEST_DIR/tools/clinqy" extension reload >/dev/null
    grep -Fxq "$(cd "$app" && pwd -P)" "$MOCK_LOG"
    grep -Fxq "clinqy://reload-extension?token=sample-token" "$MOCK_LOG"
    echo "PASS: bundled CLI symlink, rejected launch and local routing"
)
