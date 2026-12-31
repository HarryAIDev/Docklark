#!/bin/bash
# Deterministic version: VERSION + first-parent commits after VERSION_BASE.
# Read-only. No auto-commit, tag, push, network request, or dependence on build wall-clock.
set -euo pipefail
fail() { printf 'Version error: %s\n' "$*" >&2; exit 1; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
format="${1:---display}"
[[ "$#" -le 1 ]] || fail 'Usage: bash scripts/version.sh [--display|--numeric|--metadata]'
case "$format" in --display|--numeric|--metadata) ;; *) fail 'Unknown version format.' ;; esac
command -v git >/dev/null || fail 'Git is required.'
repo="$(git -C "$root" rev-parse --show-toplevel 2>/dev/null)" || fail 'Build from a Git clone, not a source archive.'
[[ "$(cd "$repo" && pwd -P)" == "$root" ]] || fail 'The source directory is not the repository root.'
[[ "$(git -C "$root" rev-parse --is-shallow-repository)" == false ]] || fail 'Shallow clone: run git fetch --unshallow first.'
base_version="$(cat "$root/VERSION")"
anchor="$(cat "$root/VERSION_BASE")"
[[ "$base_version" =~ ^([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})$ ]] || fail 'VERSION must contain major.minor.patch, numeric only.'
major=$((10#${BASH_REMATCH[1]})); minor=$((10#${BASH_REMATCH[2]})); patch_base=$((10#${BASH_REMATCH[3]}))
[[ "$anchor" =~ ^[0-9a-f]{40}$ ]] || fail 'VERSION_BASE must be a full commit SHA.'
head="$(git -C "$root" rev-parse --verify HEAD)"
lineage="$(git -C "$root" rev-list --first-parent HEAD)"
grep -Fxq "$anchor" <<< "$lineage" || fail 'VERSION_BASE is missing from the first-parent history; fetch full history or review the version epoch.'
# Only tracked/untracked build inputs matter. Logs, packages and local backup files are not bundled.
dirty="$(git -C "$root" status --porcelain --untracked-files=normal -- Sources Tests Resources scripts Vendor .github Package.swift Package.resolved VERSION VERSION_BASE LICENSE THIRD_PARTY.md)"
[[ -z "$dirty" ]] || { printf '%s\n' "$dirty" >&2; fail 'Uncommitted build inputs: commit or safely set aside your changes before packaging.'; }
increment="$(git -C "$root" rev-list --first-parent --count "$anchor..HEAD")"
build="$(git -C "$root" rev-list --first-parent --count HEAD)"
patch=$((patch_base + increment))
numeric="$major.$minor.$patch"
epoch="$(git -C "$root" show -s --format=%ct HEAD)"
case "$(uname -s)" in
  # GNU date may shadow BSD date in PATH (for example, Homebrew coreutils/gnubin).
  # Its -r option expects a file, not an epoch; always use the macOS system binary.
  Darwin) day="$(TZ=Asia/Shanghai /bin/date -r "$epoch" +%Y.%m.%d)" ;;
  Linux) day="$(TZ=Asia/Shanghai date -d "@$epoch" +%Y.%m.%d)" ;;
  *) fail 'Only macOS and Linux version checks are supported.' ;;
esac
display="${numeric}_${day}"
case "$format" in
  --numeric) printf '%s\n' "$numeric" ;;
  --display) printf '%s\n' "$display" ;;
  --metadata) printf 'VERSION=%s\nDISPLAY_VERSION=%s\nBUILD_NUMBER=%s\nVERSION_DATE=%s\nCOMMIT_SHA=%s\n' "$numeric" "$display" "$build" "$day" "$head" ;;
esac
