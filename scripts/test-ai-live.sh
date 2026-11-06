#!/bin/bash
# Opt-in OpenAI acceptance. The key is read without echo by XCTest, never by this shell.
set -euo pipefail
if [[ "$#" -gt 1 || "${1:-}" == sk-* ]]; then
  echo 'Usage: bash scripts/test-ai-live.sh [model-id]. Enter the API key only at the no-echo prompt.' >&2
  exit 2
fi
ai_live_root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ai_live_root"
xcrun swift build --arch arm64 --build-tests
ai_live_bin="$(xcrun swift build --arch arm64 --show-bin-path)"
ai_live_xctest="$(xcrun --find xctest)"
ai_live_account="live-openai-$(/usr/bin/uuidgen)"
ai_live_report="$ai_live_root/build/ai-live-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$ai_live_report"
ai_live_env=(/usr/bin/env -i 'PATH=/usr/bin:/bin:/usr/sbin:/sbin' 'DOCKLARK_UI_LANGUAGE=zh-Hans'
  'DOCKLARK_LIVE_AI=1' "DOCKLARK_LIVE_AI_ACCOUNT=$ai_live_account" "DOCKLARK_LIVE_AI_REPORT=$ai_live_report")
if [[ -n "${1:-}" ]]; then ai_live_env+=("DOCKLARK_LIVE_AI_MODEL=$1"); fi
ai_live_cleanup() {
  local ai_live_status="$?"
  trap - EXIT
  if ! "${ai_live_env[@]}" DOCKLARK_LIVE_AI_CLEANUP=1 "$ai_live_xctest" \
      -XCTest DocklarkTests.AILiveAcceptanceTests/testRemoveTemporaryLiveKeychainSeed "$ai_live_bin/DocklarkTests.xctest"; then
    echo "Temporary Keychain cleanup needs attention: $ai_live_account" >&2
    [[ "$ai_live_status" -ne 0 ]] || ai_live_status=1
  fi
  exit "$ai_live_status"
}
trap ai_live_cleanup EXIT
printf 'Real OpenAI requests will be sent. The API key prompt has echo disabled.\nReport: %s\n' "$ai_live_report"
"${ai_live_env[@]}" "$ai_live_xctest" \
  -XCTest DocklarkTests.AILiveAcceptanceTests/testRealOpenAIAvailabilityAndAssistantWorkflow "$ai_live_bin/DocklarkTests.xctest"

"${ai_live_env[@]}" DOCKLARK_INSTALLED_AI_LIVE=1 "$ai_live_xctest" \
  -XCTest DocklarkTests.AIInstalledAcceptanceTests/testInstalledOpenAIModelsAndNativeToolRoundtrip "$ai_live_bin/DocklarkTests.xctest"
