#!/bin/bash
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
[[ "$(uname -s)" == Darwin ]] || { echo 'Build-copy cleanup tests require macOS; not executed.'; exit 0; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fixture="$work/repository with spaces"
mkdir -p "$fixture/build" "$work/outside"
make_app() {
  mkdir -p "$1/Contents/MacOS"
  printf '%s\n' '<?xml version="1.0"?><plist version="1.0"><dict></dict></plist>' > "$1/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $2" "$1/Contents/Info.plist"
  touch "$1/Contents/MacOS/$(basename "$1" .app)"
}
make_app "$fixture/build/stage.AAAAAA/Docklark.app" dev.harry.xshellmac.prototype
make_app "$fixture/build/stage.BBBBBB/Docklark.app" other.application
make_app "$work/outside/Docklark.app" dev.harry.xshellmac.prototype
ln -s "$work/outside" "$fixture/build/stage.CCCCCC"
mkdir -p "$fixture/build/stage.DDDDDD"
ln -s "$work/outside/Docklark.app" "$fixture/build/stage.DDDDDD/Docklark.app"
make_app "$fixture/build/stage.EEEEEE/Docklark.app" dev.harry.xshellmac.prototype
touch "$fixture/build/stage.EEEEEE/keep.txt"
make_app "$fixture/build/stage.user-data/Docklark.app" dev.harry.xshellmac.prototype
make_app "$fixture/build/stage.FFFFFF/XShellMac.app" dev.harry.xshellmac.prototype
make_app "$fixture/build/stage.GGGGGG/XShellMac.app" other.application
make_app "$work/outside/XShellMac.app" dev.harry.xshellmac.prototype
mkdir -p "$fixture/build/stage.HHHHHH"
ln -s "$work/outside/XShellMac.app" "$fixture/build/stage.HHHHHH/XShellMac.app"
make_app "$fixture/build/stage.IIIIII/XShellMac.app" dev.harry.xshellmac.prototype
make_app "$fixture/build/stage.IIIIII/Docklark.app" dev.harry.xshellmac.prototype
# An open executable must be preserved, including under the original product name.
make_app "$fixture/build/stage.JJJJJJ/XShellMac.app" dev.harry.xshellmac.prototype
mkdir -p "$fixture/build/stage.KKKKKK" # An empty directory alone does not identify an old app.
exec 9< "$fixture/build/stage.JJJJJJ/XShellMac.app/Contents/MacOS/XShellMac"
bash "$root/scripts/cleanup-build-apps.sh" "$fixture"
[[ ! -e "$fixture/build/stage.AAAAAA" ]]
[[ -d "$fixture/build/stage.BBBBBB/Docklark.app" ]]
[[ -L "$fixture/build/stage.CCCCCC" && -d "$work/outside/Docklark.app" ]]
[[ -L "$fixture/build/stage.DDDDDD/Docklark.app" ]]
[[ ! -e "$fixture/build/stage.EEEEEE/Docklark.app" && -f "$fixture/build/stage.EEEEEE/keep.txt" ]]
[[ -d "$fixture/build/stage.user-data/Docklark.app" ]]
[[ ! -e "$fixture/build/stage.FFFFFF" && ! -e "$fixture/build/stage.IIIIII" ]]
[[ -d "$fixture/build/stage.GGGGGG/XShellMac.app" ]]
[[ -L "$fixture/build/stage.HHHHHH/XShellMac.app" && -d "$work/outside/XShellMac.app" ]]
[[ -d "$fixture/build/stage.JJJJJJ/XShellMac.app" ]]
[[ -d "$fixture/build/stage.KKKKKK" ]]
exec 9<&-
bash "$root/scripts/cleanup-build-apps.sh" "$fixture"
[[ ! -e "$fixture/build/stage.JJJJJJ" ]]
echo 'PASS: Docklark and XShellMac legacy copies removed; running copies, other identities, symlinks, unrelated files and non-generated paths preserved.'
