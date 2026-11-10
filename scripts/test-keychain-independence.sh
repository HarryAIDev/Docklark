#!/bin/bash
# Verify both source trees and a built executable; Security framework RNG is allowed.
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$task_root"
if /usr/bin/grep -R -n -E --include='*.swift' --include='*.c' --include='*.h' 'Sec(Item[A-Za-z0-9_]*|Keychain[A-Za-z0-9_]*)' Sources Tests; then
  echo 'FAIL: platform credential APIs remain in the source tree.' >&2
  exit 1
else
  [[ "$?" == 1 ]] || { echo 'FAIL: source scan could not complete.' >&2; exit 1; }
fi
if /usr/bin/grep -R -n -E 'DOCKLARK_LEGACY_CREDENTIAL_MIGRATION|includesLegacyKeychainMigration' Package.swift Sources; then
  echo 'FAIL: retired migration feature can still be enabled.' >&2
  exit 1
else
  [[ "$?" == 1 ]] || { echo 'FAIL: migration switch scan could not complete.' >&2; exit 1; }
fi
if [[ "$#" -gt 1 ]]; then echo 'Usage: bash scripts/test-keychain-independence.sh [executable]' >&2; exit 2; fi
if [[ "$#" == 1 ]]; then
  [[ -x "$1" ]] || { echo 'FAIL: missing executable.' >&2; exit 1; }
  symbols="$(/usr/bin/xcrun nm -u "$1")"
  if printf '%s\n' "$symbols" | /usr/bin/grep -E '_Sec(Item|Keychain)[A-Za-z0-9_]+'; then
    echo 'FAIL: executable imports platform credential APIs.' >&2
    exit 1
  fi
fi
echo 'PASS: no platform credential APIs or migration feature switch remain.'
