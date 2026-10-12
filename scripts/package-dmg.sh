#!/bin/bash
# Native drag-to-Applications image. No Finder automation, administrator privileges or network.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
[[ "$(uname -s)" == Darwin ]] || { echo 'DMG packaging requires macOS.' >&2; exit 2; }
[[ "$#" == 1 ]] || { echo 'Usage: bash scripts/package-dmg.sh /path/to/Docklark.app' >&2; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
app="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
[[ -d "$app" && ! -L "$app" && "$(basename "$app")" == Docklark.app ]] || { echo 'Expected a real Docklark.app bundle.' >&2; exit 1; }
metadata="$(bash "$root/scripts/version.sh" --metadata)"
VERSION= DISPLAY_VERSION= BUILD_NUMBER= VERSION_DATE= COMMIT_SHA=
while IFS='=' read -r key value; do
  case "$key" in
    VERSION) VERSION="$value" ;; DISPLAY_VERSION) DISPLAY_VERSION="$value" ;;
    BUILD_NUMBER) BUILD_NUMBER="$value" ;; VERSION_DATE) VERSION_DATE="$value" ;; COMMIT_SHA) COMMIT_SHA="$value" ;;
  esac
done <<< "$metadata"
[[ -n "$COMMIT_SHA" && -n "$DISPLAY_VERSION" ]] || exit 1
plist="$app/Contents/Info.plist"
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$2"; }
[[ "$(read_key CFBundleShortVersionString "$plist")" == "$VERSION" ]]
[[ "$(read_key CFBundleVersion "$plist")" == "$BUILD_NUMBER" ]]
[[ "$(read_key DocklarkDisplayVersion "$plist")" == "$DISPLAY_VERSION" ]]
[[ "$(read_key DocklarkCommit "$plist")" == "$COMMIT_SHA" ]]
/usr/bin/codesign --verify --strict "$app"
mkdir -p "$root/build" "$root/dist" "$root/.build/dmg.noindex"
work="$(mktemp -d "$root/.build/dmg.noindex/work.XXXXXX")"
mountpoint="$work/mounted"
attached=0
cleanup() {
  if [[ "$attached" == 1 ]]; then
    if ! /usr/bin/hdiutil detach "$mountpoint" -quiet; then
      echo "Unable to confirm unmount at $mountpoint; inspect/eject it manually. Preserving packaging workspace." >&2
      return
    fi
  fi
  rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/payload" "$mountpoint"
/usr/bin/ditto "$app" "$work/payload/Docklark.app"
ln -s /Applications "$work/payload/Applications"
# This is an installer volume, not a second installed application to index.
touch "$work/payload/.metadata_never_index"
/usr/bin/gzip -dc "$root/Resources/DMG/FinderLayout.dsstore.gz" > "$work/payload/.DS_Store"
[[ -s "$work/payload/.DS_Store" ]]
image="$work/Docklark.dmg"
/usr/bin/hdiutil create -quiet -volname Docklark -srcfolder "$work/payload" -format UDZO -fs HFS+ "$image"
/usr/bin/hdiutil verify "$image"
attached=1
/usr/bin/hdiutil attach "$image" -readonly -nobrowse -mountpoint "$mountpoint" -plist > "$work/attached.plist"
[[ "$(readlink "$mountpoint/Applications")" == /Applications ]]
[[ -f "$mountpoint/.DS_Store" && -d "$mountpoint/Docklark.app" && -f "$mountpoint/.metadata_never_index" ]]
cmp "$work/payload/.DS_Store" "$mountpoint/.DS_Store"
[[ "$(read_key DocklarkDisplayVersion "$mountpoint/Docklark.app/Contents/Info.plist")" == "$DISPLAY_VERSION" ]]
[[ "$(read_key DocklarkCommit "$mountpoint/Docklark.app/Contents/Info.plist")" == "$COMMIT_SHA" ]]
/usr/bin/codesign --verify --strict "$mountpoint/Docklark.app"
# Verify that a drag-copy preserves resources and signing without writing /Applications.
mkdir -p "$work/copy-test"
/usr/bin/ditto "$mountpoint/Docklark.app" "$work/copy-test/Docklark.app"
/usr/bin/codesign --verify --strict "$work/copy-test/Docklark.app"
/usr/bin/hdiutil detach "$mountpoint" -quiet
attached=0
name="Docklark_${DISPLAY_VERSION}_arm64.dmg"
mv -f "$image" "$root/dist/$name"
(cd "$root/dist" && /usr/bin/shasum -a 256 "$name" > "$name.sha256")
{
  printf '%s\n' "$metadata"
  printf 'DMG=%s\nFINDER_LAYOUT=Docklark.app (left), Applications -> /Applications (right)\n' "$name"
  printf 'CHECKS=image verification, read-only mount, metadata, Finder layout, symlink, app signature, simulated drag-copy signature\n'
  printf 'SIGNING=ad-hoc local development; not Developer ID notarized\n'
} > "$root/build/package-info.txt"
printf '\nInstaller: %s/dist/%s\n' "$root" "$name"
printf 'Drag Docklark.app to Applications. Existing applications are never overwritten by this script.\n'
