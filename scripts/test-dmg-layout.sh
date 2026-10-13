#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [[ "$(uname -s)" == Darwin ]]; then
  export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
  /usr/bin/xcrun swiftc -swift-version 6 "$root/scripts/dmg-layout.swift" -o "$work/layout"
  /usr/bin/xcrun clang -Wall -Wextra -Werror -Wno-deprecated-declarations "$root/scripts/dmg-alias.c" -framework CoreServices -o "$work/alias"
else
  swiftc -swift-version 6 "$root/scripts/dmg-layout.swift" -o "$work/layout"
fi
gzip -dc "$root/Resources/DMG/FinderLayout.dsstore.gz" > "$work/template"
"$work/layout" self-test "$root/Resources/DMG/installer.json" "$work/template"
if [[ "$(uname -s)" == Darwin ]]; then
  "$work/layout" render "$root/Resources/DMG/installer.json" "$work/background.tiff" "$work/preview.png"
  # A normal same-volume alias round trip; final DMG remount is tested by package-dmg.sh.
  cp "$work/template" "$work/from"
  "$work/alias" create "$work/from" "$work/background.tiff" "$work/alias.data"
  "$work/alias" verify "$work/from" "$work/background.tiff" "$work/alias.data"
fi
