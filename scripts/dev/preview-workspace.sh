#!/bin/bash
# Build an isolated Debug app for native pointer/keyboard acceptance.
# --live permits real connections using a separate validation catalog and app identity.
set -euo pipefail
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--home" && "$1" != "--onboarding" && "$1" != "--sftp" && "$1" != "--activity" && "$1" != "--glass" && "$1" != "--live" && "$1" != "--tools" && "$1" != "--operations" && "$1" != "--commands" && "$1" != "--connections" ) ]]; then
    printf 'Usage: %s [--home|--onboarding|--sftp|--activity|--glass|--live|--tools|--operations|--commands|--connections]\n' "$0" >&2
    exit 2
fi
root="$(cd "$(dirname "$0")/../.." && pwd -P)"
cd "$root"
xcrun swift build --arch arm64 --product Docklark
bin_dir="$(xcrun swift build --arch arm64 --show-bin-path)"
app="$root/build/preview.noindex/Docklark Preview.app"
if [[ "${1:-}" == "--live" ]]; then app="$root/build/preview.noindex/Docklark.app"; fi
if [[ "${1:-}" == "--onboarding" ]]; then app="$root/build/preview.noindex/Docklark Onboarding Preview.app"; fi
if [[ "${1:-}" == "--activity" ]]; then app="$root/build/preview.noindex/Docklark Activity Preview.app"; fi
if [[ "${1:-}" == "--commands" ]]; then app="$root/build/preview.noindex/Docklark Command Preview.app"; fi
if [[ "${1:-}" == "--connections" ]]; then app="$root/build/preview.noindex/Docklark Connections Preview.app"; fi
if [[ "${1:-}" == "--operations" ]]; then app="$root/build/preview.noindex/Docklark Operations Preview.app"; fi
if [[ "${1:-}" == "--tools" ]]; then app="$root/build/preview.noindex/Docklark Tools Preview.app"; fi
if [[ "${1:-}" == "--glass" ]]; then app="$root/build/preview.noindex/Docklark Glass Preview.app"; fi
# Remove only the obsolete resource layout left by earlier development previews.
if [[ -d "$app/XShellMac_SessionCore.bundle" ]]; then rm -rf -- "$app/XShellMac_SessionCore.bundle"; fi
if [[ -d "$app/Contents/Resources/XShellMac_SessionCore.bundle" ]]; then rm -rf -- "$app/Contents/Resources/XShellMac_SessionCore.bundle"; fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/Docklark" "$app/Contents/MacOS/DocklarkPreview"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DocklarkPreview</string>
<key>CFBundleIdentifier</key><string>dev.harry.docklark.workspace-preview</string>
<key>CFBundleName</key><string>Docklark Preview</string>
<key>CFBundleIconName</key><string>Docklark</string>
<key>CFBundleIconFile</key><string>Docklark.icns</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Docklark connects to the local network SSH hosts you select for validation. Docklark 连接你选择的局域网 SSH 测试主机。</string>
<key>DocklarkOfflinePreview</key><true/>
</dict></plist>
PLIST
if [[ "${1:-}" == "--glass" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.harry.docklark.glass-preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Docklark Glass Preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :DocklarkGlassPreview bool true' "$app/Contents/Info.plist"
fi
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
if [[ "${1:-}" == "--tools" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.harry.docklark.tools-preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Docklark Tools Preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :DocklarkToolsPreview bool true' "$app/Contents/Info.plist"
fi
if [[ "${1:-}" == "--operations" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.harry.docklark.operations-preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Docklark Operations Preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :DocklarkOperationsPreview bool true' "$app/Contents/Info.plist"
fi
if [[ "${1:-}" == "--commands" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.harry.docklark.command-preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Docklark Command Preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :DocklarkCommandEditorPreview bool true' "$app/Contents/Info.plist"
fi
if [[ "${1:-}" == "--connections" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.harry.docklark.connections-preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Docklark Connections Preview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :DocklarkConnectionSidebarPreview bool true' "$app/Contents/Info.plist"
fi
if [[ "${1:-}" == "--live" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.harry.docklark.validation' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Docklark' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleDisplayName string Docklark' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :DocklarkOfflinePreview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :DocklarkLiveValidation bool true' "$app/Contents/Info.plist"
fi
shopt -s nullglob
for bundle in "$bin_dir"/*.bundle; do
  # A reused build directory may still contain the old package's generated resource bundle.
  [[ "$(basename "$bundle")" == XShellMac_SessionCore.bundle ]] && continue
  /usr/bin/ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"
done
bash "$root/scripts/build-icon.sh" "$app/Contents/Resources/Docklark.icns"
/usr/bin/codesign --force --sign - "$app"
printf '\nDebug validation app: %s\n' "$app"
if [[ "${1:-}" == "--live" ]]; then
    printf 'Real connections enabled. Catalog: build/preview.noindex/validation-data/catalog.json; isolated preferences.\n'
elif [[ "${1:-}" == "--onboarding" ]]; then
    printf 'Setup preview keeps its isolated preferences and onboarding-data catalog across restarts; it does not start SSH.\n'
else
    printf 'Open this app in Finder. It uses a temporary catalog and does not start SSH.\n'
fi
