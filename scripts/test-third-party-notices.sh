#!/bin/bash
# Offline fixtures only; no changes to the repository's checkouts, Vendor or installed app.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
root="$(cd "$(dirname "$0")/.." && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
repository="$work/仓库 with spaces"
output="$work/打包输出 with spaces/ThirdPartyNotices"
collector="$root/scripts/collect-third-party-notices.sh"
fail() { printf 'FAIL third-party notices: %s\n' "$*" >&2; exit 1; }
mode() {
  case "$(uname -s)" in
    Darwin) /usr/bin/stat -f '%Lp' "$1" ;;
    *) /usr/bin/stat -c '%a' "$1" ;;
  esac
}
same() { cmp "$1" "$2" || fail "Unexpected content: $2"; }
writable_notice() { [[ "$(mode "$1")" == 644 ]] || fail "Expected mode 0644: $1"; }

mkdir -p "$repository/.build/checkouts/SwiftTerm" "$repository/Vendor/SwiftTerm" \
  "$repository/.build/checkouts/仅缓存 Dependency" "$repository/Vendor/OnlyVendor" \
  "$repository/Vendor/NoNotices/LICENSES"
printf 'Docklark MIT license\n' > "$repository/LICENSE"
printf 'Project redistribution notice\n' > "$repository/THIRD_PARTY.md"
printf 'Old cached SwiftTerm license\n' > "$repository/.build/checkouts/SwiftTerm/LICENSE"
printf 'Obsolete cache-only notice\n' > "$repository/.build/checkouts/SwiftTerm/COPYING.old"
printf 'Current vendored SwiftTerm license\n' > "$repository/Vendor/SwiftTerm/LICENSE"
printf 'Vendor attribution\n' > "$repository/Vendor/SwiftTerm/NOTICE.txt"
printf 'Cache-only license\n' > "$repository/.build/checkouts/仅缓存 Dependency/LICENSE.md"
printf 'Additional COPYING notice\n' > "$repository/.build/checkouts/仅缓存 Dependency/COPYING.LGPL"
printf 'Vendor-only MIT license\n' > "$repository/Vendor/OnlyVendor/LICENSE-MIT"
chmod 0444 "$repository/THIRD_PARTY.md" "$repository/.build/checkouts/SwiftTerm/"* \
  "$repository/.build/checkouts/仅缓存 Dependency/"*
chmod 0644 "$repository/Vendor/SwiftTerm/"* "$repository/Vendor/OnlyVendor/LICENSE-MIT"

bash "$collector" "$repository" "$output"
same "$repository/LICENSE" "$output/LICENSE"
same "$repository/THIRD_PARTY.md" "$output/THIRD_PARTY.md"
same "$repository/Vendor/SwiftTerm/LICENSE" "$output/SwiftTerm/LICENSE"
same "$repository/Vendor/SwiftTerm/NOTICE.txt" "$output/SwiftTerm/NOTICE.txt"
same "$repository/.build/checkouts/仅缓存 Dependency/LICENSE.md" "$output/仅缓存 Dependency/LICENSE.md"
same "$repository/.build/checkouts/仅缓存 Dependency/COPYING.LGPL" "$output/仅缓存 Dependency/COPYING.LGPL"
same "$repository/Vendor/OnlyVendor/LICENSE-MIT" "$output/OnlyVendor/LICENSE-MIT"
[[ ! -e "$output/SwiftTerm/COPYING.old" ]] || fail 'Mixed obsolete cache notices with Vendor notices'
[[ ! -e "$output/NoNotices/LICENSES" ]] || fail 'Copied a directory matching LICENSE*'
while IFS= read -r -d '' file; do writable_notice "$file"; done < <(find "$output" -type f -print0)

# Reproduce a staging file previously copied from a read-only SwiftPM checkout.
printf 'Stale output to be replaced\n' > "$output/SwiftTerm/LICENSE"
chmod 0444 "$output/SwiftTerm/LICENSE" "$output/THIRD_PARTY.md"
bash "$collector" "$repository" "$output"
bash "$collector" "$repository" "$output"
same "$repository/Vendor/SwiftTerm/LICENSE" "$output/SwiftTerm/LICENSE"
writable_notice "$output/SwiftTerm/LICENSE"
writable_notice "$output/THIRD_PARTY.md"
[[ "$(mode "$repository/.build/checkouts/SwiftTerm/LICENSE")" == 444 ]] || fail 'Changed cached source permissions'
[[ "$(mode "$repository/.build/checkouts/仅缓存 Dependency/LICENSE.md")" == 444 ]] || fail 'Changed cache-only source permissions'
[[ "$(mode "$repository/Vendor/SwiftTerm/LICENSE")" == 644 ]] || fail 'Changed vendored source permissions'
[[ "$(cat "$repository/.build/checkouts/SwiftTerm/LICENSE")" == 'Old cached SwiftTerm license' ]] || fail 'Changed cached source content'
[[ "$(cat "$repository/Vendor/SwiftTerm/LICENSE")" == 'Current vendored SwiftTerm license' ]] || fail 'Changed vendored source content'

# No dependency directories or no matching files must not trip errexit/nullglob.
empty="$work/empty repository"
mkdir -p "$empty"
printf 'Only the project notice\n' > "$empty/THIRD_PARTY.md"
if bash "$collector" "$empty" "$work/empty output" > "$work/missing-license.log" 2>&1; then
  fail 'Packaged without the project license'
fi
cp "$repository/LICENSE" "$empty/LICENSE"
bash "$collector" "$empty" "$work/empty output"
same "$empty/LICENSE" "$work/empty output/LICENSE"
same "$empty/THIRD_PARTY.md" "$work/empty output/THIRD_PARTY.md"

# Filesystem and copy errors must propagate to the unified build script.
printf 'not a directory\n' > "$work/blocked output"
if bash "$collector" "$repository" "$work/blocked output" > "$work/failure.log" 2>&1; then
  fail 'Accepted an invalid output directory'
fi
if [[ "$EUID" != 0 ]]; then
  chmod 0000 "$repository/Vendor/SwiftTerm/LICENSE"
  if bash "$collector" "$repository" "$work/unreadable output" > "$work/failure.log" 2>&1; then
    fail 'Ignored an unreadable selected license'
  fi
  chmod 0644 "$repository/Vendor/SwiftTerm/LICENSE"
fi
printf 'PASS third-party notices: Vendor precedence, read-only cache/output, repeated collection, all notice patterns, source preservation, empty inputs, spaced/Unicode paths and failure propagation.\n'
