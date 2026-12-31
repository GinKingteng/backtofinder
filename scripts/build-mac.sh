#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
VER="$(cat VERSION | tr -d ' \n\r')"
APP="青藤右键.app"
EXT="$APP/Contents/PlugIns/QingTengFinderSync.appex"
python3 - <<'PY'
import shutil, os
for p in ("dist", "青藤右键.app", "回到访达.app"):
    if os.path.isdir(p):
        shutil.rmtree(p)
PY
mkdir -p dist "$APP/Contents/MacOS" "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/zh-Hans.lproj"
mkdir -p "$EXT/Contents/MacOS" "$EXT/Contents/Resources"
echo "== compile main app"
/usr/bin/swiftc -O -target arm64-apple-macos12.0 -framework AppKit -framework Foundation -framework FinderSync \
  src/main.swift src/usage.swift src/updatecheck.swift src/rightclick.swift src/pathjump.swift \
  -o "$APP/Contents/MacOS/QingTengRightClick"
sed "s/__VERSION__/${VER}/g" Info.plist > "$APP/Contents/Info.plist"
cp build/icon.icns "$APP/Contents/Resources/icon.icns"
cp src/en.lproj/InfoPlist.strings "$APP/Contents/Resources/en.lproj/InfoPlist.strings"
cp src/zh-Hans.lproj/InfoPlist.strings "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
printf 'APPL????' > "$APP/Contents/PkgInfo"
echo "== compile FinderSync extension"
/usr/bin/swiftc -O -target arm64-apple-macos12.0 -module-name QingTengFinderSync -framework Foundation -framework AppKit -framework FinderSync -parse-as-library -Xlinker -e -Xlinker _NSExtensionMain \
  src/findersync.swift -o "$EXT/Contents/MacOS/QingTengFinderSync"
cp src/ext-icons/*.png "$EXT/Contents/Resources/"
sed "s/__VERSION__/${VER}/g" FinderSyncInfo.plist > "$EXT/Contents/Info.plist"
echo "== sign extension, then main app"
/usr/bin/codesign --force --sign - --entitlements src/FinderSync.entitlements "$EXT" >/dev/null
/usr/bin/codesign --force --sign - "$APP" >/dev/null
/usr/bin/codesign --verify --strict "$EXT"
/usr/bin/codesign --verify --strict "$APP"
ZIP="dist/backtofinder-${VER}-macos-arm64.zip"
/usr/bin/ditto -c -k --keepParent "$APP" "$ZIP"
echo "built $ZIP"
shasum -a 256 "$ZIP"
