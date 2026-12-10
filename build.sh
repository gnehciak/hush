#!/bin/bash
# Builds Hush.app. Pass --install to copy it into /Applications.
# UNIVERSAL=1 builds for Apple silicon and Intel together.
#
# Signed with a local key kept in .signing, not ad hoc, so macOS sees every rebuild as the same app.
set -euo pipefail
cd "$(dirname "$0")"

# 26.5 has NSGlassEffectView.
SDK="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
[ -d "$SDK" ] || SDK="$(xcrun --show-sdk-path)"
TARGET="$(uname -m)-apple-macosx14.0"

mkdir -p build assets .signing

KC="$PWD/.signing/hush.keychain-db"
if [ ! -f "$KC" ]; then
    cd .signing
    cat > cert.cnf <<'CNF'
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=Hush Local Signing
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
    openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 7300 -config cert.cnf 2>/dev/null
    openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:hush -name "Hush Local Signing" \
        -macalg sha1 -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES
    security create-keychain -p hush "$KC"
    security set-keychain-settings "$KC"
    security unlock-keychain -p hush "$KC"
    security import id.p12 -k "$KC" -P hush -T /usr/bin/codesign -A >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k hush "$KC" >/dev/null 2>&1
    rm -f id.p12 key.pem cert.cnf
    cd ..
fi
security unlock-keychain -p hush "$KC"
IDENTITY="$(openssl x509 -in .signing/cert.pem -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)"

if [ ! -f assets/AppIcon.icns ]; then
    swiftc -O -sdk "$SDK" -target "$TARGET" tools/make_icon.swift -o build/make_icon
    build/make_icon assets/icon_1024.png
    ICONSET=build/AppIcon.iconset
    rm -rf "$ICONSET" && mkdir -p "$ICONSET"
    for s in 16 32 128 256 512; do
        sips -z $s $s assets/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        sips -z $((s * 2)) $((s * 2)) assets/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o assets/AppIcon.icns
fi

if [ "${UNIVERSAL:-}" = 1 ]; then
    # Apple silicon and Intel in one app, for releases.
    for arch in arm64 x86_64; do
        swiftc -O -wmo -sdk "$SDK" -target "$arch-apple-macosx14.0" Sources/*.swift -o "build/Hush-$arch"
    done
    lipo -create build/Hush-arm64 build/Hush-x86_64 -output build/Hush
else
    swiftc -O -wmo -sdk "$SDK" -target "$TARGET" Sources/*.swift -o build/Hush
fi

APP="build/Hush.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/Hush "$APP/Contents/MacOS/Hush"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Login item: launchd starts Hush hidden at login once Hush › Open at Login is on (SMAppService.agent).
mkdir -p "$APP/Contents/Library/LaunchAgents"
cat > "$APP/Contents/Library/LaunchAgents/local.hush.app.login.plist" <<'AGENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>local.hush.app.login</string>
    <key>BundleProgram</key><string>Contents/MacOS/Hush</string>
    <key>ProgramArguments</key><array><string>Contents/MacOS/Hush</string><string>--background</string></array>
    <key>RunAtLoad</key><true/>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
AGENT

# Page files, with the commit time of page/ so the app can tell whether a downloaded copy is newer.
mkdir -p "$APP/Contents/Resources/page"
cp page/start.js page/page.js page/clean.css page/block.json page/manifest.json "$APP/Contents/Resources/page/"
PAGE_SHA="$(git log -1 --format=%H -- page 2>/dev/null || true)"
PAGE_TIME="$(git log -1 --format=%ct -- page 2>/dev/null || true)"
# Uncommitted page changes count as now.
if [ -z "$PAGE_TIME" ] || [ -n "$(git status --porcelain -- page 2>/dev/null)" ]; then PAGE_TIME="$(date +%s)"; fi
printf '{"sha":"%s","time":%s}\n' "$PAGE_SHA" "$PAGE_TIME" > "$APP/Contents/Resources/page/source.json"

VERSION="$(cat VERSION)"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Hush</string>
    <key>CFBundleDisplayName</key><string>Hush</string>
    <key>CFBundleIdentifier</key><string>local.hush.app</string>
    <key>CFBundleExecutable</key><string>Hush</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSMicrophoneUsageDescription</key><string>Voice calls in Discord.</string>
    <key>NSCameraUsageDescription</key><string>Video calls in Discord.</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

# codesign only finds the key while its keychain is on the search list, so add it for the signing and put the list back.
ORIG_KCS=()
while IFS= read -r line; do ORIG_KCS+=("$(echo "$line" | sed 's/^ *"//; s/"$//')"); done < <(security list-keychains -d user)
security list-keychains -d user -s "${ORIG_KCS[@]}" "$KC"
trap 'security list-keychains -d user -s "${ORIG_KCS[@]}"' EXIT
codesign --force --keychain "$KC" --sign "$IDENTITY" --identifier local.hush.app "$APP"
security list-keychains -d user -s "${ORIG_KCS[@]}"
trap - EXIT
echo "Built: $APP"

if [ "${1:-}" = "--install" ]; then
    pkill -x Hush 2>/dev/null || true
    sleep 0.4
    rm -rf /Applications/Hush.app
    cp -R "$APP" /Applications/Hush.app
    echo "Installed: /Applications/Hush.app"
fi
