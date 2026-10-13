#!/bin/bash
# Compile, test, stamp a commit-derived version, sign locally, package and open a drag-install DMG.
set -euo pipefail
# Prefer macOS tools even when Homebrew GNU utilities are ahead of them in the interactive PATH.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo 'This build requires an Apple Silicon Mac running a native terminal.' >&2; exit 2
fi
mode="${1:-}"
if [[ "$#" -gt 1 || ( -n "$mode" && "$mode" != --build-only && "$mode" != --run-app ) ]]; then
  echo 'Usage: bash scripts/build-and-run.sh [--build-only|--run-app]' >&2; exit 2
fi
root="$(cd "$(dirname "$0")/.." && pwd -P)"; cd "$root"
mkdir -p build
log="$root/build/build.log"
exec > >(tee "$log") 2>&1
trap 'echo "Build stopped. Log: $log" >&2' ERR
stage=""
cleanup() { if [[ -n "$stage" && -d "$stage" ]]; then rm -rf -- "$stage"; fi; }
trap cleanup EXIT
bash scripts/cleanup-build-apps.sh "$root"
/usr/bin/xcodebuild -version
os_major="$(/usr/bin/sw_vers -productVersion | cut -d. -f1)"
[[ "$os_major" -ge 27 ]] || { echo 'macOS 27 or later is required for this build.' >&2; exit 1; }
metadata="$(bash scripts/version.sh --metadata)"
VERSION= DISPLAY_VERSION= BUILD_NUMBER= VERSION_DATE= COMMIT_SHA=
while IFS='=' read -r key value; do
  case "$key" in
    VERSION) VERSION="$value" ;; DISPLAY_VERSION) DISPLAY_VERSION="$value" ;;
    BUILD_NUMBER) BUILD_NUMBER="$value" ;; VERSION_DATE) VERSION_DATE="$value" ;; COMMIT_SHA) COMMIT_SHA="$value" ;;
  esac
done <<< "$metadata"
[[ -n "$VERSION" && -n "$DISPLAY_VERSION" && -n "$COMMIT_SHA" ]]
printf 'Building Docklark %s (%s)\n' "$DISPLAY_VERSION" "$COMMIT_SHA"
export MACOSX_DEPLOYMENT_TARGET=27.0
export SDKROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
bash scripts/test-version.sh
bash scripts/test-build-cleanup.sh
/usr/bin/xcrun swift test --arch arm64
/usr/bin/xcrun swift build --arch arm64 --configuration release --product XShellMac
bin_dir="$(/usr/bin/xcrun swift build --arch arm64 --configuration release --show-bin-path)"
binary="$bin_dir/XShellMac"
[[ -x "$binary" ]] || { echo 'Expected executable was not produced.' >&2; exit 1; }
mkdir -p "$root/.build/packaging.noindex"
stage="$(mktemp -d "$root/.build/packaging.noindex/stage.XXXXXX")"
app="$stage/Docklark.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/ThirdPartyNotices"
cp "$binary" "$app/Contents/MacOS/Docklark"
cp Resources/Info.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :DocklarkDisplayVersion string $DISPLAY_VERSION" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :DocklarkCommit string $COMMIT_SHA" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :DocklarkVersionDate string $VERSION_DATE" "$app/Contents/Info.plist"
bash scripts/build-icon.sh "$app/Contents/Resources/Docklark.icns"
cp THIRD_PARTY.md "$app/Contents/Resources/ThirdPartyNotices/"
shopt -s nullglob
for bundle in "$bin_dir"/*.bundle; do /usr/bin/ditto "$bundle" "$app/$(basename "$bundle")"; done
for checkout in "$root"/.build/checkouts/* "$root"/Vendor/*; do
  [[ -d "$checkout" ]] || continue
  notices="$app/Contents/Resources/ThirdPartyNotices/$(basename "$checkout")"; mkdir -p "$notices"
  for license in "$checkout"/LICENSE* "$checkout"/COPYING* "$checkout"/NOTICE*; do
    [[ -f "$license" ]] && cp "$license" "$notices/"
  done
done
/usr/bin/plutil -lint "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
/usr/bin/file "$app/Contents/MacOS/Docklark"
bash scripts/package-dmg.sh "$app"
dmg="$root/dist/Docklark_${DISPLAY_VERSION}_arm64.dmg"
printf '\nDMG: %s\n' "$dmg"
echo 'Local ad-hoc signature only; this package is not Developer ID notarized.'
echo 'Drag Docklark to Applications, choose Replace when upgrading, then eject the installer.'
case "$mode" in
  --build-only) ;;
  # Keep the temporary bundle only while this foreground development run is alive.
  --run-app) "$app/Contents/MacOS/Docklark" ;;
  *) /usr/bin/open "$dmg" ;;
esac
