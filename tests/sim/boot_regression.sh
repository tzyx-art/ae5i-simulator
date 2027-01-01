#!/bin/bash
# 模拟器启动回归（非无头：会启动/退出 AE5i 模拟器.app，独占 /tmp/ae5i-*.sock，运行前请先退出正在跑的模拟器）
# 用法：tests/sim/boot_regression.sh
# 固件路径可用环境变量覆盖：FW_STOCK / FW_V025 / FW_POISON；可用 SKIP_POISON=1 跳过毒包（约 60s）
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${AE5I_APP:-/Applications/AE5i 模拟器.app/Contents/MacOS/AE5iViewer}"
RUNTIME="${AE5I_SIM_RUNTIME_DIR:-$ROOT/build/guest/rootfs}"
ZLINK="${ZLINK_OS_DIR:-$ROOT/../zlink-os}"
FW_STOCK="${FW_STOCK:-$ZLINK/GEMINI_PACK_SW.1.01.15.BIN}"
FW_V025="${FW_V025:-$ZLINK/artifacts/firmware/zlink_ui_v0.25.BIN}"
FW_POISON="${FW_POISON:-$ZLINK/artifacts/firmware/zlink_ui_enabled_test.BIN}"
CONSOLE=/tmp/ae5i-console.log
OUT="${OUT_DIR:-/tmp/ae5i-regression}"

[ -x "$APP" ] || { echo "SKIP: app not found: $APP"; exit 2; }
[ -x "$RUNTIME/init" ] || { echo "SKIP: runtime not built: $RUNTIME (run scripts/build_guest.sh)"; exit 2; }
mkdir -p "$OUT"

cleanup_procs() {
  pkill -9 -f "AE5i 模拟器.app/Contents/MacOS/AE5iViewer" 2>/dev/null || true
  pkill -9 -f "QEMULauncher" 2>/dev/null || true
  pkill -9 -f "qemu-arm-softmmu" 2>/dev/null || true
  sleep 0.5
  rm -f /tmp/ae5i-*.sock /tmp/ae5i-debug.port
}

FAIL=0
# run_case <name> <firmware> <timeout_s> <must1> [must2 ...]
run_case() {
  local name="$1" bin="$2" timeout="$3"; shift 3
  local log="$OUT/$name.console.log"
  [ -f "$bin" ] || { echo "SKIP $name: missing $bin"; return; }
  cleanup_procs
  rm -f "$CONSOLE" /tmp/ae5i-host.log /tmp/ae5i-qemu.log
  echo "== case $name: $(basename "$bin")"
  AE5I_SIM_RUNTIME_DIR="$RUNTIME" AE5I_FIRMWARE_BIN="$bin" AE5I_AUTOSTART=1 \
    "$APP" > "$OUT/$name.host.log" 2>&1 &
  local app_pid=$!
  local waited=0 ok=1
  while [ "$waited" -lt "$timeout" ]; do
    sleep 1; waited=$((waited+1))
    local all=1
    for pat in "$@"; do
      grep -q -- "$pat" "$CONSOLE" 2>/dev/null || { all=0; break; }
    done
    [ "$all" = 1 ] && break
  done
  cp -f "$CONSOLE" "$log" 2>/dev/null || true
  for pat in "$@"; do
    if ! grep -q -- "$pat" "$log" 2>/dev/null; then
      echo "  FAIL $name: missing marker: $pat"; ok=0; FAIL=1
    fi
  done
  if grep -q "capacity overflow\|property service init failed\|init.rc missing" "$log" 2>/dev/null; then
    echo "  FAIL $name: unexpected warning/init failure in console"; ok=0; FAIL=1
  fi
  [ "$ok" = 1 ] && echo "  PASS $name (${waited}s)"
  kill -9 "$app_pid" 2>/dev/null || true
}

run_case stock "$FW_STOCK" 40 "property service ready" "first_frame ms="
run_case v025 "$FW_V025" 40 "property service ready" "first_frame ms=" "started p2ptoolserver" "started nwserver"
if [ "${SKIP_POISON:-0}" != "1" ]; then
  run_case poison "$FW_POISON" 80 "ZLINK_UI_ACTIVE='1'" "open #2 -> POISON" "Launcher exited signal=11" "disabled (crash loop)"
fi
cleanup_procs
[ "$FAIL" = 0 ] && echo "ALL PASS (logs in $OUT)" || { echo "SOME FAILED (logs in $OUT)"; exit 1; }
