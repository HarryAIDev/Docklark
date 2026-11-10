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
ai_live_report="$ai_live_root/build/ai-live-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$ai_live_report"
printf 'Real OpenAI requests will be sent. Credentials stay in memory.\nReport: %s\n' "$ai_live_report"
/usr/bin/python3 - "$ai_live_xctest" "$ai_live_bin/DocklarkTests.xctest" "$ai_live_report" "${1:-}" <<'PYTHON'
import os, subprocess, sys, termios
runner, bundle, report, model = sys.argv[1:]
with open('/dev/tty', 'rb', buffering=0) as tty:
    original = termios.tcgetattr(tty.fileno())
    quiet = list(original); quiet[3] &= ~(termios.ECHO | termios.ECHONL)
    termios.tcsetattr(tty.fileno(), termios.TCSANOW, quiet)
    try:
        print('LIVE_AI_READY_FOR_SECRET_INPUT', flush=True)
        key = bytearray()
        while len(key) <= 16384:
            byte = tty.read(1)
            if not byte or byte in (b'\n', b'\r'): break
            key.extend(byte)
    finally:
        termios.tcsetattr(tty.fileno(), termios.TCSANOW, original)
try:
    if not key.startswith(b'sk-') or not 30 < len(key) <= 16384:
        raise SystemExit('Invalid API key input.')
    env = {'PATH':'/usr/bin:/bin:/usr/sbin:/sbin', 'DOCKLARK_UI_LANGUAGE':'zh-Hans',
           'DOCKLARK_LIVE_AI':'1', 'DOCKLARK_LIVE_AI_STDIN':'1', 'DOCKLARK_LIVE_AI_REPORT':report}
    if model: env['DOCKLARK_LIVE_AI_MODEL'] = model
    for case in ['AILiveAcceptanceTests/testRealOpenAIAvailabilityAndAssistantWorkflow',
                 'AIInstalledAcceptanceTests/testInstalledOpenAIModelsAndNativeToolRoundtrip']:
        child_env = dict(env)
        if case.startswith('AIInstalled'): child_env['DOCKLARK_INSTALLED_AI_LIVE'] = '1'
        result = subprocess.run([runner, '-XCTest', 'DocklarkTests.' + case, bundle], input=key, env=child_env)
        if result.returncode: raise SystemExit(result.returncode)
finally:
    for i in range(len(key)): key[i] = 0
PYTHON
