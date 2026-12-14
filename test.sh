#!/bin/zsh
# Runs the self-test as a real app bundle (its window appears for ~10s).
# Output images and PDFs land in build/selftest-out.
set -euo pipefail
cd "${0:A:h}"

B=build/QuickPDFTest.app
OUT="$PWD/build/selftest-out"
rm -rf "$B" "$OUT"
mkdir -p "$B/Contents/MacOS"
cp Info.plist "$B/Contents/Info.plist"
plutil -replace CFBundleExecutable -string selftest "$B/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.satya.QuickPDFTest "$B/Contents/Info.plist"
plutil -replace CFBundleName -string QuickPDFTest "$B/Contents/Info.plist"
plutil -remove CFBundleDocumentTypes "$B/Contents/Info.plist"

swiftc -swift-version 5 -module-name QuickPDF -target arm64-apple-macosx14.0 \
  ${(@)$(ls Sources/*.swift | grep -v main.swift)} Tests/main.swift -o "$B/Contents/MacOS/selftest"
codesign --force --sign - "$B" 2>/dev/null

rm -f build/selftest.log build/selftest.err
open -W -n "$B" --stdout build/selftest.log --stderr build/selftest.err --args "$OUT"
grep -E "^(PASS|FAIL)|PASSED|FAILURES|TIMEOUT" build/selftest.log
grep -q "ALL PASSED" build/selftest.log
