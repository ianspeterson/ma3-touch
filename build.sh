#!/bin/bash
# Builds MA3Touch.app.
#
#   ./build.sh                      local build, ad-hoc signed (anyone can build and run this)
#   DEV=1 ./build.sh                local build whose permission survives rebuilds (development only, see below)
#   DEVELOPER_ID="Developer ID Application: Name (TEAMID)" ./build.sh
#                                   release build: hardened runtime + Developer ID signature
#   ... NOTARY_PROFILE=profile      also notarize and staple (profile from `xcrun notarytool store-credentials`)
#
# Other settings: VERSION (default 1.0.0), BUNDLE_ID (default local.ma3touch.bridge).
# Output: MA3Touch.app next to this script, and dist/MA3Touch-<version>.zip for release builds.
set -euo pipefail
cd "$(dirname "$0")"

APP="MA3Touch.app"
VERSION="${VERSION:-1.0.0}"
BUNDLE_ID="${BUNDLE_ID:-local.ma3touch.bridge}"

# --- toolchain: direct touch needs the macOS 27 SDK -------------------------------------------------
SWIFTC="xcrun swiftc"; SDK="$(xcrun --show-sdk-path 2>/dev/null || true)"
sdk_major() {   # major version of an SDK, or 0 if it can't be read
  local v=""
  [ -n "$1" ] && v="$(/usr/libexec/PlistBuddy -c "Print :Version" "$1/SDKSettings.plist" 2>/dev/null | cut -d. -f1 || true)"
  case "$v" in ''|*[!0-9]*) echo 0 ;; *) echo "$v" ;; esac
}
CLT=/Library/Developer/CommandLineTools
if [ "$(sdk_major "$SDK")" -lt 27 ]; then
  if [ "$(sdk_major "$CLT/SDKs/MacOSX.sdk")" -ge 27 ]; then
    SDK="$CLT/SDKs/MacOSX.sdk"
  else
    echo "error: MA3 Touch needs the macOS 27 SDK or newer (update Xcode or the Command Line Tools)." >&2; exit 1
  fi
fi
# The compiler must come from the same toolchain as the SDK (an older Xcode's swiftc can't read a newer SDK).
case "$SDK" in "$CLT"/*) SWIFTC="$CLT/usr/bin/swiftc" ;; esac
echo "SDK: $SDK"
echo "Compiler: $SWIFTC"

# --- compile ----------------------------------------------------------------------------------------
mkdir -p build
$SWIFTC -O -sdk "$SDK" MA3Touch.swift -o build/MA3Touch

# --- icon -------------------------------------------------------------------------------------------
if [ ! -f AppIcon.icns ]; then
  $SWIFTC -sdk "$SDK" tools/make_icon.swift -o build/make_icon && build/make_icon build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o AppIcon.icns
fi

# --- bundle -----------------------------------------------------------------------------------------
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/MA3Touch "$APP/Contents/MacOS/MA3Touch"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>MA3Touch</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleName</key><string>MA3 Touch</string>
  <key>CFBundleDisplayName</key><string>MA3 Touch</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSUIElement</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
EOF

# --- sign -------------------------------------------------------------------------------------------
if [ -n "${DEVELOPER_ID:-}" ]; then
  codesign --force --options runtime --timestamp -s "$DEVELOPER_ID" "$APP"
  codesign --verify --strict --verbose=2 "$APP"
  mkdir -p dist; ZIP="dist/MA3Touch-${VERSION}.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  if [ -n "${NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    ditto -c -k --keepParent "$APP" "$ZIP"      # re-zip with the stapled ticket
    echo "Notarized release: $ZIP"
  else
    echo "Signed release (NOT notarized; set NOTARY_PROFILE to notarize): $ZIP"
  fi
elif [ "${DEV:-0}" = "1" ]; then
  # Development only: ties the macOS permission to the bundle id instead of the exact build, so it survives
  # rebuilds. Never ship this: any app using the same bundle id would inherit the permission.
  codesign --force -s - -r="designated => identifier \"${BUNDLE_ID}\"" "$APP"
  echo "Development build (permission survives rebuilds; do not distribute): $APP"
else
  codesign --force -s - "$APP"
  mkdir -p dist; ZIP="dist/MA3Touch-${VERSION}-unsigned.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Ad-hoc build (no Developer ID; users must approve it in System Settings): $ZIP"
fi
