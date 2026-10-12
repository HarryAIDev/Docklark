#!/bin/bash
# Pin original website vector artwork in Git. No network fetch or third-party runtime dependency.
set -euo pipefail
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
/usr/bin/xcrun actool --compile "$resources" --platform macosx --target-device mac \
  --minimum-deployment-target 27.0 --app-icon Docklark \
  --output-partial-info-plist "$work/icon-info.plist" "$root/Resources/Docklark.icon"
[[ -s "$resources/Assets.car" && -s "$out" ]]
/usr/bin/plutil -lint "$work/icon-info.plist"
mkdir -p "$root/build"
cp "$work/icon-info.plist" "$root/build/icon-info.plist"
/usr/bin/xcrun assetutil --info "$resources/Assets.car" > "$root/build/icon-assets.json"
printf 'Native icon catalog and light/dark Dock artwork generated.\n'
