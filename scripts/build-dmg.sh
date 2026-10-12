#!/bin/bash
# Build a local Apple Silicon drag-to-Applications disk image.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo "Requires an Apple Silicon Mac" >&2; exit 2; }
bash scripts/build-and-run.sh --build-only
app="$(find "$root/build" -maxdepth 3 -type d -name 'XShellMac.app' -print | sort | tail -1)"
[[ -n "$app" ]] || { echo "App bundle missing" >&2; exit 1; }
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Contents/Info.plist")"
date_stamp="$(date +%Y.%m.%d)"
name="Docklark_${version}_${date_stamp}_arm64"
mkdir -p "$root/dist"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
/usr/bin/ditto "$app" "$staging/Docklark.app"
ln -s /Applications "$staging/Applications"
# CI-friendly disk image. Finder positions/background will be enhanced separately.
hdiutil create -volname "Docklark ${version}" -srcfolder "$staging" -format UDZO -imagekey zlib-level=9 -ov "$root/dist/${name}.dmg"
hdiutil verify "$root/dist/${name}.dmg"
echo "DMG: $root/dist/${name}.dmg (bundle build $build)"
echo "Ad-hoc signed for local testing; not Developer ID notarized."
