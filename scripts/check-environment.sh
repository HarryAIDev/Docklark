#!/bin/bash
# Read-only preflight for xshell_for_mac. No installs, sudo, networking or SSH config reads.
# Run with: bash scripts/check-environment.sh
# Exit codes: 0 = baseline checks passed, 1 = attention required, 2 = non-macOS.
set -u
set -o pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
    printf 'This check requires macOS. No changes were made.\n' >&2
    exit 2
fi

failures=0
probe() {
    local label="$1"
    shift
    printf '\n== %s ==\n' "$label"
    if "$@"; then
        return 0
    else
        printf '[ATTENTION] Check failed: %s\n' "$label" >&2
        failures=$((failures + 1))
        return 0
    fi
}

printf 'xshell_for_mac: read-only environment check\n'
probe 'macOS version' /usr/bin/sw_vers -productVersion
probe 'Process architecture' /usr/bin/uname -m
if [[ "$(/usr/bin/uname -m)" != "arm64" ]]; then
    printf '[ATTENTION] The planned build targets arm64. Check for a translated terminal.\n'
    failures=$((failures + 1))
fi

printf '\n== Toolchain overrides (selected variables only) ==\n'
printf 'DEVELOPER_DIR=%s\n' "${DEVELOPER_DIR:-<unset>}"
printf 'TOOLCHAINS=%s\n' "${TOOLCHAINS:-<unset>}"
printf 'SDKROOT=%s\n' "${SDKROOT:-<unset>}"
printf 'MACOSX_DEPLOYMENT_TARGET=%s\n' "${MACOSX_DEPLOYMENT_TARGET:-<unset>}"

printf '\n== Selected developer directory ==\n'
developer_dir="$(/usr/bin/xcode-select -p 2>/dev/null)" || developer_dir=''
printf '%s\n' "${developer_dir:-<unavailable>}"
if [[ -z "$developer_dir" ]]; then
    printf '[ATTENTION] No selected developer directory. Open/install compatible Xcode.\n'
    exit 1
fi

# xcrun/xcodebuild may use DEVELOPER_DIR instead of xcode-select's global selection.
effective_dir="${DEVELOPER_DIR:-$developer_dir}"
printf 'Effective developer directory: %s\n' "$effective_dir"
if [[ "$effective_dir" == *'/CommandLineTools'* ]]; then
    printf '[ATTENTION] Command Line Tools are active; full Xcode may still be installed.\n'
    printf 'Open Xcode, finish first launch, then explicitly select its developer directory.\n'
    failures=$((failures + 1))
else
    probe 'Xcode version' /usr/bin/xcodebuild -version
fi

probe 'macOS SDK version' /usr/bin/xcrun --sdk macosx --show-sdk-version
probe 'macOS SDK path' /usr/bin/xcrun --sdk macosx --show-sdk-path
probe 'Selected Swift executable' /usr/bin/xcrun --find swift
probe 'Selected Swift version' /usr/bin/xcrun swift --version
probe 'Swift default target (not the final app deployment target)' /usr/bin/xcrun swift -print-target-info
probe 'SSH version (no connection)' /usr/bin/ssh -V

printf '\n== Result ==\n'
if [[ "$failures" -gt 0 ]]; then
    printf '%s check(s) need attention. Nothing was installed or changed.\n' "$failures"
    exit 1
fi
printf 'Baseline checks passed. This does not prove SDK/deployment compatibility or an app build.\n'
printf 'No GUI build, JumpServer connection or ZMODEM transfer was tested.\n'
