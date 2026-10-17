#!/bin/bash
# Build an isolated offline Debug app for native pointer/keyboard acceptance.
set -euo pipefail
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--home" && "$1" != "--onboarding" && "$1" != "--sftp" && "$1" != "--activity" ) ]]; then
    printf 'Usage: %s [--home|--onboarding|--sftp|--activity]\n' "$0" >&2
    exit 2
fi
root="$(cd "$(dirname "$0")/../.." && pwd -P)"
cd "$root"
xcrun swift build --arch arm64 --product XShellMac
bin_dir="$(xcrun swift build --arch arm64 --show-bin-path)"
app="$root/build/preview.noindex/Docklark Preview.app"
if [[ "${1:-}" == "--onboarding" ]]; then app="$root/build/preview.noindex/Docklark Onboarding Preview.app"; fi
if [[ "${1:-}" == "--activity" ]]; then app="$root/build/preview.noindex/Docklark Activity Preview.app"; fi
# Remove only the obsolete resource layout left by earlier development previews.
if [[ -d "$app/XShellMac_SessionCore.bundle" ]]; then rm -rf -- "$app/XShellMac_SessionCore.bundle"; fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/XShellMac" "$app/Contents/MacOS/DocklarkPreview"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DocklarkPreview</string>
<key>CFBundleIdentifier</key><string>dev.harry.docklark.workspace-preview</string>
<key>CFBundleName</key><string>Docklark Preview</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSHighResolutionCapable</key><true/>
<key>DocklarkOfflinePreview</key><true/>
</dict></plist>
PLIST
if [[ "${1:-}" == "--sftp" ]]; then
    /usr/libexec/PlistBuddy -c 'Add :DocklarkSFTPPreview bool true' "$app/Contents/Info.plist"
fi
if [[ "${1:-}" == "--home" ]]; then
    /usr/libexec/PlistBuddy -c 'Add :DocklarkHomePreview bool true' "$app/Contents/Info.plist"
fi
if [[ "${1:-}" == "--activity" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.harry.docklark.activity-preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Docklark Activity Preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :DocklarkActivityPreview bool true' "$app/Contents/Info.plist"
fi
if [[ "${1:-}" == "--onboarding" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.harry.docklark.onboarding-preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Docklark Onboarding Preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :DocklarkOnboardingPreview bool true' "$app/Contents/Info.plist"
fi
shopt -s nullglob
for bundle in "$bin_dir"/*.bundle; do /usr/bin/ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"; done
/usr/bin/codesign --force --sign - "$app"
printf '\nOffline preview: %s\n' "$app"
if [[ "${1:-}" == "--onboarding" ]]; then
    printf 'Setup preview keeps its isolated preferences and onboarding-data catalog across restarts; it does not start SSH.\n'
else
    printf 'Open this app in Finder. It uses a temporary catalog and does not start SSH.\n'
fi
