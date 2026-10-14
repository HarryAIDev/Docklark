#!/bin/bash
# Sourced by the native build and its portable shell regression tests.

run_logged_step() {
  local phase="$1" step_log="$2"
  shift 2
  local statuses code
  mkdir -p "$(dirname "$step_log")" || return $?
  printf '\n=== %s ===\n日志：%s\n' "$phase" "$step_log"
  if "$@" 2>&1 | tee "$step_log"; then
    return 0
  else
    statuses=("${PIPESTATUS[@]}")
  fi
  code="${statuses[0]}"
  [[ "$code" -ne 0 ]] || code="${statuses[1]}"
  printf '\n阶段失败：%s（退出码 %s）\n完整日志：%s\n' "$phase" "$code" "$step_log" >&2
  return "$code"
}

require_xctest_completion() {
  local product="$1" step_log="$2"
  # A successful core suite or Swift Testing's "0 tests" must not mask a
  # missing/crashed AppKit test bundle. Check this product's own summary.
  if awk -v product="$product" '
    index($0, "Test Suite '\''" product ".xctest'\'' passed") { seen=1; next }
    seen && /Executed [0-9]+ tests?, with/ {
      count=0; skipped=0; failures=-1
      for (i=1; i<=NF; i++) {
        if ($i == "Executed") count=$(i+1)+0
        if ($i == "skipped") skipped=$(i-2)+0
        if ($i == "failures") failures=$(i-1)+0
      }
      valid=(count>skipped && failures==0); exit
    }
    END { exit !valid }
  ' "$step_log"; then
    return 0
  fi
  printf '未确认 %s 实际执行并通过 XCTest；停止打包，不能把零测试当作通过。\n日志：%s\n' "$product" "$step_log" >&2
  return 1
}
