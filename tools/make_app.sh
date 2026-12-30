#!/bin/sh
# make_app.sh -- wrap boggart-studio in a macOS app bundle.
#
#   tools/make_app.sh <boggart-studio> <out-dir> <version>
#
# Writes "<out-dir>/Boggart Studio.app". The studio is one self-contained
# file (studio/data is baked in), so the bundle is that file in
# Contents/MacOS, an Info.plist and the icon. A bundle rather than a bare
# binary because macOS ties privacy grants (the microphone, for voice) and
# the Dock icon to a bundle identifier and its signature, not to a path.
#
# Signing: CODESIGN_IDENTITY names a code-signing identity in the keychain of
# the machine running this; unset, the bundle is signed ad hoc. Either way the
# identifier is fixed, so the designated requirement does not change from one
# build to the next. Notarization needs an Apple developer account and is the
# caller's step, not this script's: nothing secret is read here.
set -eu

studio=${1:?usage: make_app.sh <boggart-studio> <out-dir> <version>}
out=${2:?usage: make_app.sh <boggart-studio> <out-dir> <version>}
version=${3:?usage: make_app.sh <boggart-studio> <out-dir> <version>}
here=$(cd "$(dirname "$0")/.." && pwd)

test -x "$studio" || { echo "make_app.sh: $studio is not an executable" >&2; exit 1; }
# CFBundleShortVersionString must be numbers and dots; the +suffix that names
# the build goes in CFBundleVersion, which may carry it.
short=$(printf '%s' "$version" | sed -E 's/^v//; s/[^0-9.].*$//')
test -n "$short" || { echo "make_app.sh: no x.y.z in version '$version'" >&2; exit 1; }

app="$out/Boggart Studio.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$studio" "$app/Contents/MacOS/boggart-studio"
chmod 755 "$app/Contents/MacOS/boggart-studio"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Boggart Studio</string>
  <key>CFBundleDisplayName</key><string>Boggart Studio</string>
  <key>CFBundleIdentifier</key><string>dev.boggart.studio</string>
  <key>CFBundleExecutable</key><string>boggart-studio</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$short</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>CFBundleIconFile</key><string>boggart</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>dev.boggart.studio.inbox</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>CFBundleURLSchemes</key><array><string>bmux</string></array>
  </dict></array>
  <key>NSMicrophoneUsageDescription</key><string>Boggart Studio listens when you dictate a prompt.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Boggart Studio transcribes what your speakers play when you choose system audio as the voice source.</string>
</dict>
</plist>
PLIST

# The icon, from the PNGs in assets/, when this Mac has the tools to make an
# .icns. A bundle without one still runs; it shows the generic icon.
if command -v iconutil >/dev/null 2>&1 && command -v sips >/dev/null 2>&1; then
  set_dir=$(mktemp -d)/boggart.iconset
  mkdir -p "$set_dir"
  for s in 16 32 128 256 512; do
    src="$here/assets/boggart-icon-$s.png"
    test -f "$src" || continue
    cp "$src" "$set_dir/icon_${s}x${s}.png"
    half=$((s / 2))
    test "$half" -ge 16 && cp "$src" "$set_dir/icon_${half}x${half}@2x.png"
  done
  iconutil -c icns -o "$app/Contents/Resources/boggart.icns" "$set_dir" 2>/dev/null || true
fi

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign "${CODESIGN_IDENTITY:--}" --identifier dev.boggart.studio \
    ${CODESIGN_IDENTITY:+--options runtime --timestamp} "$app"
fi
echo "$app"
