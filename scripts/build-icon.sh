#!/bin/bash
# Pin original website vector artwork in Git. No network fetch or third-party runtime dependency.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
root="$(cd "$(dirname "$0")/.." && pwd -P)"
out="${1:?Usage: bash scripts/build-icon.sh OUTPUT.icns}"
resources="$(dirname "$out")"
mkdir -p "$resources"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Docklark.iconset"
# Exact light/dark website variants for the running Dock icon and About panel.
/usr/bin/xcrun swiftc "$root/Sources/XShellMac/BrandArtwork.swift" "$root/scripts/render-brand.swift" -o "$work/render-brand"
"$work/render-brand" "$resources"
# Traditional ICNS fallback. Native .icon below supplies system-managed dark/mono appearances.
for size in 16 32 128 256 512; do
  /usr/bin/sips -z "$size" "$size" "$resources/Docklark-light.png" --out "$work/Docklark.iconset/icon_${size}x${size}.png" >/dev/null
  twice=$((size * 2))
  /usr/bin/sips -z "$twice" "$twice" "$resources/Docklark-light.png" --out "$work/Docklark.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$work/Docklark.iconset" -o "$out"
# Keep target-device and platform explicit for stand-alone SwiftPM app packaging.
# mark.svg contains closed stroke outlines: native fill overrides cannot fill the > opening.
/usr/bin/xcrun actool --compile "$resources" --platform macosx --target-device mac \
  --minimum-deployment-target 27.0 --app-icon Docklark \
  --output-partial-info-plist "$work/icon-info.plist" "$root/Resources/Docklark.icon"
[[ -s "$resources/Assets.car" && -s "$out" ]]
/usr/bin/plutil -lint "$work/icon-info.plist"
mkdir -p "$root/build/ui"
cp "$work/icon-info.plist" "$root/build/icon-info.plist"
/usr/bin/xcrun assetutil --info "$resources/Assets.car" > "$root/build/icon-assets.json"
# actool may replace the initial ICNS. Check the FINAL file used by Finder / the DMG,
# alongside both runtime variants; checking only pre-actool PNGs misses export regressions.
/usr/bin/xcrun swiftc "$root/Sources/XShellMac/BrandArtwork.swift" "$root/scripts/check-icon.swift" -o "$work/check-icon"
/usr/bin/iconutil -c iconset "$resources/Docklark.icns" -o "$work/compiled.iconset"
# Native actool exports may contain only 16@2x, 128 and 128@2x ICNS entries.
# Larger/system appearances live in Assets.car. Do not invent missing ICNS filenames.
native_images=()
largest=0
preview=""
shopt -s nullglob
for image in "$work/compiled.iconset"/*.png; do
  pixels="$(/usr/bin/sips -g pixelWidth "$image" | /usr/bin/awk '/pixelWidth:/ {print $2}')"
  [[ "$pixels" =~ ^[0-9]+$ ]] || { echo "Cannot read icon size: $image" >&2; exit 1; }
  if [[ "$pixels" -ge 128 ]]; then
    native_images+=("$image")
    if [[ "$pixels" -gt "$largest" ]]; then largest="$pixels"; preview="$image"; fi
  fi
done
[[ "${#native_images[@]}" -ge 1 && "$largest" -ge 256 ]] || { echo 'No sufficiently detailed native ICNS representation.' >&2; exit 1; }
# Keep diagnostic artwork even when a subsequent validation rejects the build.
cp "$preview" "$root/build/ui/icon-native-default.png"
"$work/check-icon" --self-test
"$work/check-icon" "$resources/Docklark-light.png" "$resources/Docklark-dark.png" "${native_images[@]}"
printf 'Native icon catalog and light/dark Dock artwork generated and silhouette-checked.\n'
