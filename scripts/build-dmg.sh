#!/bin/bash
# Compatibility entry point: the unified build picks its exact app path, never a stale bundle.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
exec bash "$root/scripts/build-and-run.sh" "$@"
