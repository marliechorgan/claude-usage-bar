#!/bin/bash
# Build "Claude Usage Bar" (Apple Silicon + Intel) and put it in /Applications, then start it.
# Needs Xcode's command line tools: xcode-select --install
# ./build.sh --no-install builds dist/Claude Usage Bar.app only.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="$here/dist/Claude Usage Bar.app"
tmp="$(mktemp -d)"
# Some Command Line Tools ship a newer SDK whose SwiftUI needs a macro plugin only Xcode includes, so
# @State won't compile with it. Then use the newest SDK they include that does (or set SDKROOT yourself).
if [ -z "${SDKROOT:-}" ]; then
  printf 'import SwiftUI\nstruct P: View { @State var x = 0\n  var body: some View { Text("") } }\n' > "$tmp/probe.swift"
  if ! swiftc -typecheck -parse-as-library -target arm64-apple-macos14 "$tmp/probe.swift" 2>/dev/null; then
    for sdk in $(ls -d "$(xcode-select -p)"/SDKs/MacOSX[0-9]*.sdk 2>/dev/null | sort -rV); do
      if SDKROOT="$sdk" swiftc -typecheck -parse-as-library -target arm64-apple-macos14 "$tmp/probe.swift" 2>/dev/null; then
        export SDKROOT="$sdk"
        echo "The default SDK can't build SwiftUI here; using $sdk"
        break
      fi
    done
  fi
fi
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos14" \
    "$here/ClaudeUsageBar.swift" -o "$tmp/ClaudeUsageBar-$arch"
done
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "$tmp/ClaudeUsageBar-arm64" "$tmp/ClaudeUsageBar-x86_64" -output "$app/Contents/MacOS/ClaudeUsageBar"
cp "$here/Info.plist" "$app/Contents/Info.plist"
cp "$here/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"
echo "Built $app"
[ "${1:-}" = "--no-install" ] && exit 0
pkill -x ClaudeUsageBar 2>/dev/null && sleep 0.5 || true
rm -rf "/Applications/Claude Usage Bar.app"
cp -R "$app" "/Applications/"
open "/Applications/Claude Usage Bar.app"
echo "Installed and started. Look for it in the menu bar."
