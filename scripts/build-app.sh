#!/bin/bash
# Builds build/Tecc.app and signs it locally: with the certificate "Tecc Local
# Signing" if the keychain has it, so that macOS keeps the access it was given
# across rebuilds, and ad hoc if not.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app="$root/build/Tecc.app"

if [ ! -f "$root/controller/venv/.tecc-ready" ]; then
    echo "The controller is missing or incomplete. Run controller/setup.sh first." >&2
    exit 1
fi

swift build --package-path "$root" -c release
bin="$(swift build --package-path "$root" -c release --show-bin-path)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Tecc" "$app/Contents/MacOS/Tecc"
cp "$root/LICENSE" "$app/Contents/Resources/LICENSE"
cp -R "$root/licenses" "$app/Contents/Resources/licenses"

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>local.tecc.app</string>
    <key>CFBundleName</key>
    <string>Tecc</string>
    <key>CFBundleExecutable</key>
    <string>Tecc</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>27.0</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

# The computer controller, made by controller/setup.sh.
mkdir -p "$app/Contents/Resources/controller"
for part in noca venv; do
    cp -R "$root/controller/$part" "$app/Contents/Resources/controller/$part"
done

certificate="Tecc Local Signing"
if [[ "$(security find-identity -p codesigning)" == *"\"$certificate\""* ]]; then
    codesign --force --timestamp=none -s "$certificate" "$app"
    echo "Built $app, signed with \"$certificate\""
else
    codesign --force -s - "$app"
    echo "Built $app, signed ad hoc: macOS may ask for access again"
fi
