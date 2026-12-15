#!/bin/bash
# Builds Clinqy.app (no Xcode needed) and optionally launches it: ./build.sh [run]
# ./build.sh --bundle-only builds build/Clinqy.app and stops there (make-dmg.sh uses it).
# ./build.sh --preview creates a separate local archive, without installing, launching or using the Keychain.
# ./build.sh --signed-preview uses the project's existing development identity, without installing or resetting permissions.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(tr -d '[:space:]' < MAC_VERSION)
[[ "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo "Invalid MAC_VERSION" >&2; exit 1; }
IFS=. read -r VERSION_MAJOR VERSION_MINOR VERSION_PATCH <<< "$VERSION"
BUILD_NUMBER=$((10#$VERSION_MAJOR * 10000 + 10#$VERSION_MINOR * 100 + 10#$VERSION_PATCH))
IDENTITY="CursorBoy Local Signing"
case "${1:-}" in
  --preview|--signed-preview)
    if [[ "$1" == "--signed-preview" ]] && ! security find-identity -p codesigning | grep -Fq "\"$IDENTITY\""; then
      echo "No existing Clinqy development identity. Use --preview for an ad-hoc build." >&2
      exit 1
    fi
    swift build -c release -j 4
    mkdir -p build/previews
    PREVIEW_DIR=$(mktemp -d "build/previews/$(date +%Y%m%d-%H%M)-XXXXXX")
    APP="$PREVIEW_DIR/Clinqy.app"
    ;;
  ""|run|--bundle-only)
    swift build -c release
    APP="build/Clinqy.app"
    rm -rf "$APP"
    ;;
  *)
    echo "Usage: ./build.sh [run|--bundle-only|--preview|--signed-preview]" >&2
    exit 2
    ;;
esac
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp .build/release/Clinqy "$APP/Contents/MacOS/Clinqy"
# What a downloaded copy needs without the repo: the browser extension (setup copies it out for "Load unpacked"),
# the `clinqy` command (setup links it into ~/.local/bin) and the fonts setup is drawn with.
cp -R extension "$APP/Contents/Resources/extension"
cp bin/clinqy "$APP/Contents/Resources/clinqy"
cp env.example "$APP/Contents/Resources/env.example"
cp -R skills "$APP/Contents/Resources/skills"
cp website/public/fonts/GeistPixel-Square.woff2 website/public/fonts/GeistMono-Variable.woff2 "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Clinqy</string>
  <key>CFBundleIdentifier</key><string>com.amritnigam.clinqy</string>
  <key>CFBundleExecutable</key><string>Clinqy</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Clinqy controls apps on your behalf.</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>Clinqy</string>
    <key>CFBundleURLSchemes</key><array><string>clinqy</string></array>
  </dict></array>
  <key>NSMicrophoneUsageDescription</key><string>Clinqy uses the microphone for voice requests, dictation and optional hands-free follow-ups.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Clinqy turns what you say into requests.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Clinqy finds and adds events when asked. An optional daily brief reads timed events in calendars you choose.</string>
  <key>NSRemindersFullAccessUsageDescription</key><string>Clinqy adds and checks off reminders when asked. An optional daily brief reads upcoming and overdue reminders in lists you choose.</string>
</dict>
</plist>
PLIST

if [[ "${1:-}" == "--preview" || "${1:-}" == "--signed-preview" ]]; then
  plutil -insert ClinqyLocalPreview -bool true "$APP/Contents/Info.plist"
  plutil -lint "$APP/Contents/Info.plist"
  if [[ "$1" == "--signed-preview" ]]; then
    codesign --force --sign "$IDENTITY" "$APP"
    echo "Signed with the existing Clinqy development identity."
  else
    codesign --force --sign - "$APP"
    echo "Ad-hoc signed."
  fi
  codesign --verify --deep --strict "$APP"
  # Keep AppleDouble sidecar files out of portable archives.
  ditto -c -k --norsrc --keepParent "$APP" "$PREVIEW_DIR/Clinqy-Preview.zip"
  echo "Local preview: $PREVIEW_DIR/Clinqy-Preview.zip"
  echo "Uses normal Clinqy settings. No installation or launch."
  exit 0
fi

# Stable local identity keeps macOS permissions across rebuilds. macOS keys Accessibility and Screen Recording
# grants to the signature: an ad-hoc one changes every build, so a rebuilt app silently loses them while
# System Settings still shows the switch on. Signing with the same certificate every time keeps them.
if ! security find-identity | grep -q "$IDENTITY"; then
  echo "Creating the self-signed \"$IDENTITY\" certificate in your login keychain (once per Mac)…"
  TMP=$(mktemp -d)
  cat > "$TMP/cfg" <<EOF
[req]
distinguished_name=dn
prompt=no
x509_extensions=ext
[dn]
CN=$IDENTITY
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
  if /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cfg" \
       -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null \
     && /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
       -out "$TMP/id.p12" -passout pass:clinqy \
     && security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P clinqy -T /usr/bin/codesign >/dev/null; then
    # Grants made to earlier ad-hoc builds point at a signature that no longer exists; clear them so the
    # switches in System Settings match reality and Clinqy can ask again.
    for service in Accessibility ScreenCapture PostEvent ListenEvent; do
      tccutil reset "$service" com.amritnigam.clinqy >/dev/null 2>&1 || true
    done
    echo "Signing identity created. Turn Clinqy on again under Accessibility and Screen Recording; from now on rebuilds keep it."
  fi
  rm -rf "$TMP"
fi
if security find-identity | grep -q "$IDENTITY"; then
  codesign --force --deep --sign "$IDENTITY" "$APP"
else
  echo "warning: couldn't create \"$IDENTITY\"; signing ad-hoc, so macOS permissions reset on every rebuild." >&2
  codesign --force --deep --sign - "$APP"
fi
echo "Built $APP"
[[ "${1:-}" == "--bundle-only" ]] && exit 0

# Run from /Applications, not from inside ~/Desktop: an app living in a protected folder keeps
# getting macOS's "access files in your Desktop/Documents folder" prompt on every launch.
INSTALLED="/Applications/Clinqy.app"
rm -rf "$INSTALLED"
ditto "$APP" "$INSTALLED"
echo "Installed $INSTALLED"

# The `clinqy` command (for terminals and coding agents), on the PATH next to `agy`.
mkdir -p "$HOME/.local/bin"
ln -sf "$PWD/bin/clinqy" "$HOME/.local/bin/clinqy"

if [[ "${1:-}" == "run" ]]; then
  pkill -x Clinqy 2>/dev/null && sleep 1 || true
  open "$INSTALLED"
fi
