#!/bin/bash
# Remove only verified app bundles left by the old build/stage.XXXXXX pipeline.
# Never scan /Applications, remove user configuration, kill apps or reset Launch Services.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
[[ $# == 1 ]] || { echo 'Usage: bash scripts/cleanup-build-apps.sh /path/to/repository' >&2; exit 2; }
root="$(cd "$1" && pwd -P)"
[[ "$root" != / && ! -L "$root/build" ]] || { echo 'Refusing an unsafe build directory.' >&2; exit 1; }
[[ -d "$root/build" ]] || exit 0
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for directory in "$root"/build/stage.*; do
  [[ -d "$directory" && ! -L "$directory" ]] || continue
  [[ "$(basename "$directory")" =~ ^stage\.[[:alnum:]]{6}$ ]] || continue
  removed=0
  # Early builds used XShellMac for both the bundle and executable names.
  for name in Docklark XShellMac; do
    app="$directory/$name.app"
    [[ -d "$app" && ! -L "$app" && -f "$app/Contents/Info.plist" && ! -L "$app/Contents" ]] || continue
    identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)"
    [[ "$identifier" == dev.harry.xshellmac.prototype ]] || continue
    [[ -f "$app/Contents/MacOS/$name" ]] || continue
    if [[ ! -x /usr/sbin/lsof ]] || /usr/sbin/lsof -t "$app/Contents/MacOS/$name" >/dev/null 2>&1; then
      printf 'Preserving possibly running development copy: %s. Quit it and rebuild to clean up.\n' "$app"
      continue
    fi
    if [[ -x "$lsregister" ]]; then "$lsregister" -u "$app" >/dev/null 2>&1 || true; fi
    rm -rf -- "$app"
    removed=1
    printf 'Removed obsolete build copy: %s\n' "$app"
  done
  if [[ "$removed" == 1 ]]; then
    rmdir "$directory" 2>/dev/null || true # Keep any unrelated files in this directory.
  fi
done
