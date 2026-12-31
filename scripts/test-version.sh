#!/bin/bash
# Offline throwaway Git repositories. Does not modify the user's repo or global Git config.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
repo="$work/repo with spaces"
mkdir -p "$repo/scripts"
git -C "$repo" init -q -b main
commit() {
  GIT_AUTHOR_DATE='2026-10-11T16:05:00+0000' GIT_COMMITTER_DATE='2026-10-11T16:05:00+0000' \
    git -C "$repo" -c user.name=VersionTest -c user.email=version-test@example.invalid -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -q --allow-empty -m "$1"
}
printf 'seed\n' > "$repo/README.md"
git -C "$repo" add README.md; commit seed
anchor="$(git -C "$repo" rev-parse HEAD)"
cp "$root/scripts/version.sh" "$repo/scripts/version.sh"
printf '0.2.0\n' > "$repo/VERSION"; printf '%s\n' "$anchor" > "$repo/VERSION_BASE"
git -C "$repo" add .; commit 'add version configuration'
first="$(git -C "$repo" rev-parse HEAD)"
actual="$(bash "$repo/scripts/version.sh")"
[[ "$actual" == '0.2.1_2026.10.12' ]]
[[ "$(TZ=Pacific/Honolulu bash "$repo/scripts/version.sh")" == "$actual" ]]
[[ "$(bash "$repo/scripts/version.sh")" == "$actual" ]]
# Exercise the real macOS binary with an incompatible date ahead of it in PATH.
# Keep the shim outside the fixture repo so dirty-input checks remain meaningful.
if [[ "$(/usr/bin/uname -s)" == Darwin ]]; then
  shadow="$work/shadow date"
  mkdir -p "$shadow"
  cat > "$shadow/date" <<'SH'
#!/bin/bash
printf 'Unexpected PATH date invocation: %s\n' "$*" >&2
exit 97
SH
  chmod +x "$shadow/date"
  [[ "$(PATH="$shadow:$PATH" /bin/bash -c 'command -v date')" == "$shadow/date" ]]
  for version_format in --display --numeric --metadata; do
    expected="$(/bin/bash "$repo/scripts/version.sh" "$version_format")"
    received="$(PATH="$shadow:$PATH" /bin/bash "$repo/scripts/version.sh" "$version_format")"
    [[ "$received" == "$expected" ]] || {
      printf 'Version output changed with a shadowed date (%s).\n' "$version_format" >&2
      exit 1
    }
  done
  printf 'PASS macOS system date: shadowed PATH date cannot affect display, numeric or metadata output.\n'
else
  printf 'SKIP macOS PATH date regression: requires native macOS /bin/date.\n'
fi
printf 'docs\n' >> "$repo/README.md"; git -C "$repo" add README.md; commit 'docs-only commit'
[[ "$(bash "$repo/scripts/version.sh" --numeric)" == '0.2.2' ]]
commit 'empty commit'; [[ "$(bash "$repo/scripts/version.sh" --numeric)" == '0.2.3' ]]
mkdir -p "$repo/Sources"; printf 'untracked code\n' > "$repo/Sources/test.swift"
if bash "$repo/scripts/version.sh" > /dev/null 2>&1; then echo 'Dirty source unexpectedly accepted' >&2; exit 1; fi
rm "$repo/Sources/test.swift"
mkdir -p "$repo/Vendor/SwiftTerm"
printf 'local dependency source\n' > "$repo/Vendor/SwiftTerm/search.swift"
if bash "$repo/scripts/version.sh" > /dev/null 2>&1; then echo 'Untracked vendored source unexpectedly accepted' >&2; exit 1; fi
git -C "$repo" add Vendor; commit 'vendor test source'
printf 'changed dependency\n' >> "$repo/Vendor/SwiftTerm/search.swift"
if bash "$repo/scripts/version.sh" > /dev/null 2>&1; then echo 'Modified vendored source unexpectedly accepted' >&2; exit 1; fi
git -C "$repo" reset -q --hard HEAD~1
printf 'locally changed bundled notices\n' > "$repo/THIRD_PARTY.md"
if bash "$repo/scripts/version.sh" > /dev/null 2>&1; then echo 'Untracked bundled notices unexpectedly accepted' >&2; exit 1; fi
rm "$repo/THIRD_PARTY.md"
printf 'locally changed project license\n' > "$repo/LICENSE"
if bash "$repo/scripts/version.sh" > /dev/null 2>&1; then echo 'Untracked project license unexpectedly accepted' >&2; exit 1; fi
rm "$repo/LICENSE"
printf 'changed\n' >> "$repo/scripts/version.sh"
if bash "$repo/scripts/version.sh" > /dev/null 2>&1; then echo 'Modified build script unexpectedly accepted' >&2; exit 1; fi
git -C "$repo" checkout -- scripts/version.sh
git -C "$repo" checkout -q --detach "$first"
[[ "$(bash "$repo/scripts/version.sh")" == "$actual" ]]
git -C "$repo" switch -q main
for n in 4 5 6 7 8 9 10; do commit "increment $n"; done
[[ "$(bash "$repo/scripts/version.sh" --numeric)" == '0.2.10' ]]
bash "$repo/scripts/version.sh" --metadata | grep -q '^BUILD_NUMBER=11$'
shallow="$work/shallow"
git clone -q --depth=1 "file://$repo" "$shallow"
if bash "$shallow/scripts/version.sh" > /dev/null 2>&1; then echo 'Shallow history unexpectedly accepted' >&2; exit 1; fi
git -C "$shallow" fetch -q --unshallow
[[ "$(bash "$shallow/scripts/version.sh")" == '0.2.10_2026.10.12' ]]
printf 'invalid\n' > "$repo/VERSION"; git -C "$repo" add VERSION; commit 'invalid version'
if bash "$repo/scripts/version.sh" > /dev/null 2>&1; then echo 'Malformed version unexpectedly accepted' >&2; exit 1; fi
printf 'PASS versioning: per-commit increment, docs/empty commits, reproducible date/timezone, detached HEAD, dirty input rejection, patch 9->10, shallow-clone recovery, malformed version rejection.\n'
