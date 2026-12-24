#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
VER="$(cat VERSION | tr -d ' \n\r')"
python3 - <<'PY'
import shutil, os
for p in ("dist", "回到访达.app"):
    if os.path.isdir(p):
        shutil.rmtree(p)
PY
mkdir -p dist "回到访达.app/Contents/MacOS" "回到访达.app/Contents/Resources/en.lproj" "回到访达.app/Contents/Resources/zh-Hans.lproj"
echo "== compile swift"
/usr/bin/swiftc -O -target arm64-apple-macos12.0 -framework AppKit -framework Foundation src/main.swift src/usage.swift src/updatecheck.swift -o "回到访达.app/Contents/MacOS/BackToFinder"
sed "s/__VERSION__/${VER}/g" Info.plist > "回到访达.app/Contents/Info.plist"
cp build/icon.icns "回到访达.app/Contents/Resources/icon.icns"
cp src/en.lproj/InfoPlist.strings "回到访达.app/Contents/Resources/en.lproj/InfoPlist.strings"
cp src/zh-Hans.lproj/InfoPlist.strings "回到访达.app/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
printf 'APPL????' > "回到访达.app/Contents/PkgInfo"
/usr/bin/codesign --force --deep --sign - "回到访达.app" >/dev/null
/usr/bin/codesign --verify --deep --strict "回到访达.app"
ZIP="dist/backtofinder-${VER}-macos-arm64.zip"
/usr/bin/ditto -c -k --keepParent "回到访达.app" "$ZIP"
echo "built $ZIP"
shasum -a 256 "$ZIP"
