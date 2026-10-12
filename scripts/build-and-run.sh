#!/bin/bash
# Builds local source; downloads Swift packages on the first build. No sudo or server access.
set -euo pipefail
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo 'This app build requires an Apple Silicon Mac running a native terminal.' >&2
  exit 2
fi
mode="${1:-}"
if [[ -n "$mode" && "$mode" != --build-only ]]; then
  echo 'Usage: bash scripts/build-and-run.sh [--build-only]' >&2
  exit 2
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
mkdir -p build
log="$root/build/build.log"
exec > >(tee "$log") 2>&1
trap 'echo "Build stopped. Log: $log" >&2' ERR
/usr/bin/xcodebuild -version
os_major="$(/usr/bin/sw_vers -productVersion | cut -d. -f1)"
if [[ "$os_major" -lt 27 ]]; then
  echo 'This build currently targets macOS 27 or later; older systems are not validated.' >&2
  exit 1
fi
export MACOSX_DEPLOYMENT_TARGET=27.0
export SDKROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
echo 'Running core and offline AppKit tests, then compiling the optimized native app…'
/usr/bin/xcrun swift test --arch arm64
/usr/bin/xcrun swift build --arch arm64 --configuration release --product XShellMac
bin_dir="$(/usr/bin/xcrun swift build --arch arm64 --configuration release --show-bin-path)"
binary="$bin_dir/XShellMac"
[[ -x "$binary" ]] || { echo 'Expected executable was not produced.' >&2; exit 1; }
# Create a fresh, project-local app bundle. Never delete/overwrite an installed app.
stage="$(mktemp -d "$root/build/stage.XXXXXX")"
app="$stage/XShellMac.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/ThirdPartyNotices"
cp "$binary" "$app/Contents/MacOS/XShellMac"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp THIRD_PARTY.md "$app/Contents/Resources/ThirdPartyNotices/"
# Bundle.module may search relative to Bundle.main.bundleURL in SwiftPM executables.
shopt -s nullglob
for bundle in "$bin_dir"/*.bundle; do /usr/bin/ditto "$bundle" "$app/$(basename "$bundle")"; done
for checkout in "$root"/.build/checkouts/*; do
  [[ -d "$checkout" ]] || continue
  notices="$app/Contents/Resources/ThirdPartyNotices/$(basename "$checkout")"
  mkdir -p "$notices"
  for license in "$checkout"/LICENSE* "$checkout"/COPYING* "$checkout"/NOTICE*; do
    [[ -f "$license" ]] && cp "$license" "$notices/"
  done
done
/usr/bin/plutil -lint "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
/usr/bin/file "$app/Contents/MacOS/XShellMac"
echo "Local development app: $app"
echo 'Ad-hoc signed only; not notarized and not a public release.'
if [[ "$mode" != --build-only ]]; then /usr/bin/open "$app"; fi
