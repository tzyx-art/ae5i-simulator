#!/bin/bash
# 模拟器启动回归（会启动/退出 AE5i 模拟器，独占 /tmp/ae5i-*.sock，运行前请先退出正在跑的模拟器）
# 用法：tests/sim/boot_regression.sh
# 可选环境变量：
#   AE5I_APP        模拟器可执行文件路径（默认优先用本仓库 dist/AE5i 模拟器.app，其次 /Applications）
#   AE5I_SIM_RUNTIME_DIR  guest 运行时目录（默认 build/guest/rootfs）
#   FW_STOCK / FW_V025 / FW_POISON  固件路径覆盖
#   SKIP_POISON=1   跳过毒包用例（约 60s）
#   SKIP_GUEST_PROBE=1  跳过 v0.25 用例后的 guest 内 getprop/setprop 探针
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DIST_APP="$ROOT/dist/AE5i 模拟器.app/Contents/MacOS/AE5iViewer"
if [ -z "${AE5I_APP:-}" ]; then
  if [ -x "$DIST_APP" ]; then AE5I_APP="$DIST_APP"; else AE5I_APP="/Applications/AE5i 模拟器.app/Contents/MacOS/AE5iViewer"; fi
fi
APP="$AE5I_APP"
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
echo "app=$APP"
echo "runtime=$RUNTIME"

# 只清理模拟器自己的进程：AE5iViewer 主进程 + 模拟器 QEMU（QEMULauncher 是仓库 host/tools 的专用启动器，
# 进程名唯一；macOS 的 pgrep -f 对靠后的 argv（-name AE5I-HMI）匹配不到，不能靠它）。
# 不按 qemu-arm-softmmu 泛杀，避免误杀宿主上其它 UTM/QEMU 虚拟机。
cleanup_procs() {
  pkill -9 -f "Contents/MacOS/AE5iViewer" 2>/dev/null || true
  pkill -9 -f "Frameworks/QEMULauncher" 2>/dev/null || true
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
  local waited=0 ok=1 all
  while [ "$waited" -lt "$timeout" ]; do
    sleep 1; waited=$((waited+1))
    all=1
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
  if grep -q "capacity overflow\|export overflow\|property service init failed\|init.rc missing" "$log" 2>/dev/null; then
    echo "  FAIL $name: unexpected warning/init failure in console"; ok=0; FAIL=1
  fi
  # rc 的 exec 命令（走固件全局 env + PATH，不再因 execv 找不到 bare command 而失败）
  if grep -qE "rc exec .* failed" "$log" 2>/dev/null; then
    echo "  FAIL $name: rc exec failed in console: $(grep -m1 -E 'rc exec .* failed' "$log" | cut -c1-120)"; ok=0; FAIL=1
  fi
  if [ "$name" = "v025" ] && [ "${SKIP_GUEST_PROBE:-0}" != "1" ] && [ "$ok" = 1 ]; then
    if ! python3 "$ROOT/tests/sim/guest_props_probe.py"; then
      echo "  FAIL v025: guest property probe failed"; ok=0; FAIL=1
    else
      echo "  PASS v025 guest property probe (getprop/setprop/ro/ctl/init.svc)"
    fi
  fi
  [ "$ok" = 1 ] && echo "  PASS $name (${waited}s)"
  kill -9 "$app_pid" 2>/dev/null || true
}

LATERC_MARKERS=("rc laterc: parse /usr/local/sdkinfo.rc" "rc laterc: parse /application/appinfo.rc" "PROJECT_CODE=AE5I")
run_case stock "$FW_STOCK" 40 "property service ready" "first_frame ms=" "${LATERC_MARKERS[@]}"
run_case v025 "$FW_V025" 40 "property service ready" "first_frame ms=" "started p2ptoolserver" "started nwserver" "${LATERC_MARKERS[@]}"
if [ "${SKIP_POISON:-0}" != "1" ]; then
  run_case poison "$FW_POISON" 80 "ZLINK_UI_ACTIVE='1'" "open #2 -> POISON" "Launcher exited signal=11" "Launcher crash loop disabled"
fi
cleanup_procs
[ "$FAIL" = 0 ] && echo "ALL PASS (logs in $OUT)" || { echo "SOME FAILED (logs in $OUT)"; exit 1; }
