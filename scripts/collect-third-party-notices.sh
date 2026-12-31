#!/bin/bash
# Copy redistribution notices into a staging directory without changing dependency sources.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
[[ "$#" == 2 ]] || { echo 'Usage: collect-third-party-notices.sh REPOSITORY_ROOT OUTPUT_DIRECTORY' >&2; exit 2; }
repository_root="$(cd "$1" && pwd -P)"
output_directory="$2"
mkdir -p "$output_directory"
/usr/bin/install -m 0644 "$repository_root/LICENSE" "$output_directory/LICENSE"
/usr/bin/install -m 0644 "$repository_root/THIRD_PARTY.md" "$output_directory/THIRD_PARTY.md"
if [[ -f "$repository_root/Sources/SessionCore/Resources/ThemeLicenses.txt" ]]; then
  /usr/bin/install -m 0644 "$repository_root/Sources/SessionCore/Resources/ThemeLicenses.txt" "$output_directory/ThemeLicenses.txt"
fi
if [[ -f "$repository_root/Sources/SessionCore/Resources/ThemeSources.json" ]]; then
  /usr/bin/install -m 0644 "$repository_root/Sources/SessionCore/Resources/ThemeSources.json" "$output_directory/ThemeSources.json"
fi
for notice in ProviderIconLicenses.txt ProviderIconSources.json; do
  if [[ -f "$repository_root/Sources/SessionCore/Resources/AIProviderIcons/$notice" ]]; then
    /usr/bin/install -m 0644 "$repository_root/Sources/SessionCore/Resources/AIProviderIcons/$notice" "$output_directory/$notice"
  fi
done

shopt -s nullglob
for dependency in "$repository_root"/Vendor/* "$repository_root"/.build/checkouts/*; do
  [[ -d "$dependency" ]] || continue
  name="$(basename "$dependency")"
  # SwiftPM can retain an obsolete checkout after switching to a local package.
  # Choose one source per dependency instead of mixing notices from both versions.
  if [[ "${dependency%/*}" == "$repository_root/.build/checkouts" && -d "$repository_root/Vendor/$name" ]]; then
    continue
  fi
  destination="$output_directory/$name"
  mkdir -p "$destination"
  for notice in "$dependency"/LICENSE* "$dependency"/COPYING* "$dependency"/NOTICE*; do
    [[ -f "$notice" ]] || continue
    # cp inherits SwiftPM's 0444 mode. install also replaces an existing read-only
    # output safely, while leaving the source's content and permissions untouched.
    /usr/bin/install -m 0644 "$notice" "$destination/$(basename "$notice")"
  done
done
