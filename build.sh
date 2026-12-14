#!/bin/zsh
# Builds QuickPDF.app and installs it to ~/Applications.
set -euo pipefail
cd "${0:A:h}"

APP=build/QuickPDF.app
mkdir -p build
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -module-name QuickPDF -target arm64-apple-macosx14.0 \
  Sources/*.swift -o "$APP/Contents/MacOS/QuickPDF"

if [[ ! -f build/AppIcon.icns ]]; then
  swiftc -O Tools/make_icon.swift -o build/make_icon
  rm -rf build/AppIcon.iconset
  build/make_icon build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi

cp Info.plist "$APP/Contents/"
cp build/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"

if [[ "${1:-}" != "--no-install" ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/QuickPDF.app
  cp -R "$APP" ~/Applications/
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/QuickPDF.app
  echo "Installed ~/Applications/QuickPDF.app"
fi
