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

# The folder itself stays: a shortcut in the Dock follows it, not its name.
mkdir -p "$app"
find "$app" -mindepth 1 -delete
xattr -c "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Tecc" "$app/Contents/MacOS/Tecc"
cp "$root/LICENSE" "$app/Contents/Resources/LICENSE"
cp -R "$root/licenses" "$app/Contents/Resources/licenses"

partial="$(mktemp)"
xcrun actool "$root/Resources/Tecc.icon" --compile "$app/Contents/Resources" --app-icon Tecc \
    --platform macosx --target-device mac --minimum-deployment-target 27.0 \
    --output-partial-info-plist "$partial" --errors --warnings > /dev/null
rm -f "$partial"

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
    <key>CFBundleIconFile</key>
    <string>Tecc</string>
    <key>CFBundleIconName</key>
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
    <key>NSMicrophoneUsageDescription</key>
    <string>Tecc listens only while you hold Option-Space, to turn what you say into a request. The sound does not leave your Mac.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Tecc turns what you say into text on this Mac. The sound does not leave your Mac.</string>
</dict>
</plist>
PLIST

# The computer controller, made by controller/setup.sh.
mkdir -p "$app/Contents/Resources/controller"
for part in noca venv; do
    cp -R "$root/controller/$part" "$app/Contents/Resources/controller/$part"
done

# An Apple certificate has a team, which lets macOS see each new build as the
# same app, also for the key in the keychain. Our own one does that for all but
# the keychain.
identities="$(security find-identity -v -p codesigning)"
apple="$(sed -n 's/.*"\(Apple Development: .*\)"$/\1/p' <<< "$identities" | head -1)"
own="Tecc Local Signing"
if [ -n "$apple" ]; then
    codesign --force --timestamp=none -s "$apple" "$app"
    echo "Built $app, signed with your Apple certificate"
elif [[ "$(security find-identity -p codesigning)" == *"\"$own\""* ]]; then
    codesign --force --timestamp=none -s "$own" "$app"
    echo "Built $app, signed with \"$own\""
else
    codesign --force -s - "$app"
    echo "Built $app, signed ad hoc: macOS may ask for access again"
fi

# After signing, which refuses an app with an icon like this.
swift "$root/scripts/set-icon.swift" "$root/Resources/Tecc.icon/Assets/mark.svg" "$app"
