#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$root/scripts/build-reporting.sh"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
run_logged_step success "$work/success.log" bash -c 'echo stdout; echo stderr >&2' >/dev/null
[[ "$(cat "$work/success.log")" == $'stdout\nstderr' ]]
code=0
run_logged_step failure "$work/failure.log" bash -c 'echo native-failure >&2; exit 37' >/dev/null 2>&1 || code=$?
[[ "$code" == 37 ]]
grep -q native-failure "$work/failure.log"
mkdir "$work/not-a-file"
code=0
run_logged_step broken-log "$work/not-a-file" bash -c 'echo output' >/dev/null 2>&1 || code=$?
[[ "$code" -ne 0 ]]
cat > "$work/passed.log" <<'LOG'
Test Suite 'XShellMacTests.xctest' passed at 2026-10-14 19:23:36.726.
         Executed 12 tests, with 1 test skipped and 0 failures (0 unexpected) in 1.0 seconds
LOG
require_xctest_completion XShellMacTests "$work/passed.log"
for summary in \
  'Executed 0 tests, with 0 failures (0 unexpected)' \
  'Executed 12 tests, with 12 tests skipped and 0 failures (0 unexpected)' \
  'Executed 12 tests, with 1 failures (0 unexpected)'; do
  printf "Test Suite 'XShellMacTests.xctest' passed\n%s\n" "$summary" > "$work/invalid.log"
  if require_xctest_completion XShellMacTests "$work/invalid.log" >/dev/null 2>&1; then exit 1; fi
done
cat > "$work/aggregate.log" <<'LOG'
Test Suite 'SessionCoreTests.xctest' passed
Executed 375 tests, with 4 tests skipped and 0 failures (0 unexpected)
Test run with 0 tests in 0 suites passed
Note: Some test targets reported failures:
  - XShellMacTests (XCTest)
LOG
if require_xctest_completion XShellMacTests "$work/aggregate.log" >/dev/null 2>&1; then exit 1; fi
require_xctest_completion SessionCoreTests "$work/aggregate.log"
echo '构建报告回归检查通过（8 项）：退出码、stderr、日志写入失败、目标完成、零测试、全跳过、失败数及聚合摘要。'
