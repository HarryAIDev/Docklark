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
phase="环境检查"
artifact_ready=0
failure() {
  local status="$1"
  printf '\n构建停止：%s（退出码 %s）\n完整日志：%s\n' "$phase" "$status" "$log" >&2
  if [[ "$artifact_ready" == 1 ]]; then
    echo 'DMG 已生成并核验；失败发生在后续打开或运行阶段。' >&2
  else
    echo '本次构建未完成 DMG 打包；dist 中已有的文件可能属于旧版本。' >&2
  fi
  exit "$status"
}
trap 'failure $?' ERR
source "$root/scripts/build-reporting.sh"
run_logs="$root/build/steps/$(date +%Y%m%d-%H%M%S)-$$"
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
bash scripts/test-third-party-notices.sh
bash scripts/test-build-reporting.sh
phase="编译测试目标"
run_logged_step "$phase" "$run_logs/test-build.log" /usr/bin/xcrun swift build --arch arm64 --build-tests
# Run AppKit first: its failure must be visible before a long successful core suite.
# Keep all XCTest cases; do not bypass the gate or run UI tests concurrently.
for product in DocklarkTests SessionCoreTests; do
  phase="运行 $product"
  run_logged_step "$phase" "$run_logs/$product.log" /usr/bin/xcrun swift test --arch arm64 \
    --skip-build --test-product "$product" --enable-xctest --disable-swift-testing --no-parallel --verbose
  require_xctest_completion "$product" "$run_logs/$product.log"
done
phase="Release 编译"
run_logged_step "$phase" "$run_logs/release-build.log" /usr/bin/xcrun swift build --arch arm64 --configuration release --product Docklark
bin_dir="$(/usr/bin/xcrun swift build --arch arm64 --configuration release --show-bin-path)"
binary="$bin_dir/Docklark"
[[ -x "$binary" ]] || { echo 'Expected executable was not produced.' >&2; exit 1; }
bash scripts/test-keychain-independence.sh "$binary"
mkdir -p "$root/.build/packaging.noindex"
stage="$(mktemp -d "$root/.build/packaging.noindex/stage.XXXXXX")"
app="$stage/Docklark.app"
phase="组装应用和本地签名"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/ThirdPartyNotices"
cp "$binary" "$app/Contents/MacOS/Docklark"
cp Resources/Info.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :DocklarkDisplayVersion string $DISPLAY_VERSION" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :DocklarkCommit string $COMMIT_SHA" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :DocklarkVersionDate string $VERSION_DATE" "$app/Contents/Info.plist"
bash scripts/build-icon.sh "$app/Contents/Resources/Docklark.icns"
bash scripts/collect-third-party-notices.sh "$root" "$app/Contents/Resources/ThirdPartyNotices"
shopt -s nullglob
for bundle in "$bin_dir"/*.bundle; do
  # A reused build directory may still contain the old package's generated resource bundle.
  [[ "$(basename "$bundle")" == XShellMac_SessionCore.bundle ]] && continue
  /usr/bin/ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"
done
/usr/bin/plutil -lint "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
/usr/bin/file "$app/Contents/MacOS/Docklark"
phase="制作并验证 DMG"
run_logged_step "$phase" "$run_logs/package-dmg.log" bash scripts/package-dmg.sh "$app"
dmg="$root/dist/Docklark_${DISPLAY_VERSION}_arm64.dmg"
[[ -f "$dmg" && -s "$dmg" && -f "$dmg.sha256" && -s "$dmg.sha256" ]] || {
  echo '打包命令结束，但未找到预期的 DMG 或校验文件。' >&2; failure 1
}
(cd "$root/dist" && /usr/bin/shasum -a 256 -c "$(basename "$dmg").sha256")
artifact_ready=1
phase="打开安装镜像或运行应用"
printf '\nDMG: %s\n' "$dmg"
echo 'Local ad-hoc signature only; this package is not Developer ID notarized.'
echo 'Drag Docklark to Applications, choose Replace when upgrading, then eject the installer.'
case "$mode" in
  --build-only) ;;
  # Keep the temporary bundle only while this foreground development run is alive.
  --run-app) "$app/Contents/MacOS/Docklark" ;;
  *) /usr/bin/open "$dmg" ;;
esac
