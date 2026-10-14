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
mkdir -p "$root/build/ui" "$root/dist" "$root/.build/dmg.noindex"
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
layout="$root/Resources/DMG/installer.json"
icon="$app/Contents/Resources/Docklark.icns"
[[ -s "$icon" ]] || { echo 'Missing project icon: Docklark.icns' >&2; exit 1; }
/usr/bin/xcrun swiftc -swift-version 6 -parse-as-library "$root/scripts/dmg-icon.swift" -o "$work/dmg-icon"
"$work/dmg-icon" self-test "$icon"
/usr/bin/xcrun swiftc -swift-version 6 "$root/scripts/dmg-layout.swift" -o "$work/dmg-layout"
# Finder still requires a Carbon Alias in icvp, rather than modern bookmark data.
/usr/bin/xcrun clang -Wall -Wextra -Werror -Wno-deprecated-declarations "$root/scripts/dmg-alias.c" -framework CoreServices -o "$work/dmg-alias"
"$work/dmg-layout" self-test "$layout" "$work/payload/.DS_Store"
"$work/dmg-layout" render "$layout" "$work/payload/.background/installer.tiff" "$root/build/ui/installer-background.png"
# The alias must be created on the real volume, with its actual file IDs.
# A reference to the build directory or a reusable template alias goes stale.
scratch="$work/writable.dmg"
image="$work/Docklark.dmg"
/usr/bin/hdiutil create -quiet -volname Docklark -srcfolder "$work/payload" -format UDRW -fs HFS+ "$scratch"
attached=1
/usr/bin/hdiutil attach "$scratch" -nobrowse -mountpoint "$mountpoint" -plist > "$work/attached.plist"
# Write both the icon and root Finder flag on the actual writable volume.
"$work/dmg-icon" install-volume "$mountpoint" "$icon"
"$work/dmg-alias" create "$mountpoint/.DS_Store" "$mountpoint/.background/installer.tiff" "$work/background.alias"
"$work/dmg-layout" configure "$layout" "$mountpoint/.DS_Store" "$work/background.alias"
cp "$mountpoint/.DS_Store" "$work/expected.DS_Store"
/usr/bin/hdiutil detach "$mountpoint" -quiet
attached=0
/usr/bin/hdiutil convert "$scratch" -format UDZO -o "$image" -quiet
/usr/bin/hdiutil verify "$image"
# Verify at a different mount path, with the writable original unmounted.
mountpoint="$work/verify-mounted"
mkdir -p "$mountpoint"
attached=1
/usr/bin/hdiutil attach "$image" -readonly -nobrowse -mountpoint "$mountpoint" -plist > "$work/verified.plist"
[[ "$(readlink "$mountpoint/Applications")" == /Applications ]]
[[ -f "$mountpoint/.DS_Store" && -d "$mountpoint/Docklark.app" && -f "$mountpoint/.metadata_never_index" ]]
# The embedded volume icon must survive compression and a relocated read-only mount.
"$work/dmg-icon" verify-volume "$mountpoint" "$icon"
cmp "$work/expected.DS_Store" "$mountpoint/.DS_Store"
cmp "$work/payload/.background/installer.tiff" "$mountpoint/.background/installer.tiff"
"$work/dmg-layout" verify "$layout" "$mountpoint/.DS_Store" "$work/verified.alias"
"$work/dmg-layout" image "$layout" "$mountpoint/.background/installer.tiff"
"$work/dmg-alias" verify "$mountpoint/.DS_Store" "$mountpoint/.background/installer.tiff" "$work/verified.alias"
[[ "$(read_key DocklarkDisplayVersion "$mountpoint/Docklark.app/Contents/Info.plist")" == "$DISPLAY_VERSION" ]]
[[ "$(read_key DocklarkCommit "$mountpoint/Docklark.app/Contents/Info.plist")" == "$COMMIT_SHA" ]]
/usr/bin/codesign --verify --strict "$mountpoint/Docklark.app"
# Verify that a drag-copy preserves resources and signing without writing /Applications.
mkdir -p "$work/copy-test"
/usr/bin/ditto "$mountpoint/Docklark.app" "$work/copy-test/Docklark.app"
/usr/bin/codesign --verify --strict "$work/copy-test/Docklark.app"
/usr/bin/hdiutil detach "$mountpoint" -quiet
attached=0
# Convenience icon for the DMG file itself; the embedded volume icon above is portable.
"$work/dmg-icon" set-file "$image" "$icon"
name="Docklark_${DISPLAY_VERSION}_arm64.dmg"
mv -f "$image" "$root/dist/$name"
(cd "$root/dist" && /usr/bin/shasum -a 256 "$name" > "$name.sha256")
{
  printf '%s\n' "$metadata"
  printf 'DMG=%s\nFINDER_LAYOUT=Docklark.app (left), Applications -> /Applications (right)\n' "$name"
  printf 'FINDER_BACKGROUND=English drag-to-install artwork; 720x440 points; 1x/2x TIFF\n'
  printf 'FINDER_ICON=Docklark.icns; embedded .VolumeIcon.icns and volume custom-icon flag; DMG file custom icon\n'
  printf 'CHECKS=image verification, relocated read-only mount, metadata, Finder layout, volume icon and Finder flag, DMG file icon, background alias resolution, Retina artwork, symlink, app signature, simulated drag-copy signature\n'
  printf 'SIGNING=ad-hoc local development; not Developer ID notarized\n'
} > "$root/build/package-info.txt"
printf '\nInstaller: %s/dist/%s\n' "$root" "$name"
printf 'Drag Docklark.app to Applications. Existing applications are never overwritten by this script.\n'
