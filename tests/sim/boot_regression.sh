#!/bin/bash
# 模拟器启动回归（会启动/退出 AE5i 模拟器，独占 /tmp/ae5i-*.sock，运行前请先退出正在跑的模拟器）
# 用法：tests/sim/boot_regression.sh
# 可选环境变量：
#   AE5I_APP        模拟器可执行文件路径（默认优先用本仓库 dist/AE5i 模拟器.app，其次 /Applications）
#   AE5I_SIM_RUNTIME_DIR  guest 运行时目录（默认 build/guest/rootfs）
#   FW_STOCK / FW_V025 / FW_V026 / FW_POISON  固件路径覆盖
#   SKIP_POISON=1   跳过毒包用例（约 60s）
#   SKIP_GUEST_PROBE=1  跳过 v0.25/v0.26 用例后的 guest 内探针（getprop / cfcp / ancs）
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
FW_V026="${FW_V026:-$ZLINK/artifacts/firmware/zlink_ui_v0.26.BIN}"
FW_V040="${FW_V040:-$ZLINK/artifacts/firmware/zlink_ui_v0.40.BIN}"
FW_POISON="${FW_POISON:-$ZLINK/artifacts/firmware/zlink_ui_enabled_test.BIN}"
CONSOLE=/tmp/ae5i-console.log
OUT="${OUT_DIR:-/tmp/ae5i-regression}"
# 测试隔离：回归用例会在自定义固件启动 15s 内杀进程，而固件的 Boot-loop Safe Mode
# 会计数写在 /media/flash/userdata/zlink/.boot_strikes（模拟器 FullSim 持久化目录）。
# 之前直接用用户真实 userdata，几轮回归就会把计数攒到 3，下次用户开机弹红色 SAFE MODE。
# 统一改用回归专用 FullSim 目录，不碰 ~/Library/Application Support/AE5iSimulator/FullSim。
REGRESSION_FULLSIM="${AE5I_REGRESSION_FULLSIM:-$OUT/fullsim}"
rm -rf "$REGRESSION_FULLSIM"
mkdir -p "$REGRESSION_FULLSIM"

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
  if [ "$name" = "v040" ]; then
    # 预置“历史遗留/demo”通知行：验证 v0.29 开机只记基线不回放（不再出现开机弹窗）
    mkdir -p "$REGRESSION_FULLSIM/userdata/zlink"
    printf 'notify_bell\tOLD-DEMO\tboot-should-not-show\nnotify_wechat\tOLD-DEMO-WX\tboot-should-not-show\nnotify_qq\tOLD-DEMO-QQ\tboot-should-not-show\n' \
      > "$REGRESSION_FULLSIM/userdata/zlink/zlink-notify.log"
  fi
  echo "== case $name: $(basename "$bin")"
  AE5I_FULL_SIM_DIR="$REGRESSION_FULLSIM" \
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
  if { [ "$name" = "v025" ] || [ "$name" = "v026" ]; } && grep -q "/usr/local/lib/RG450\|VERSION IS RG450" "$log" 2>/dev/null; then
    echo "  FAIL $name: WiFi/BT chip branch fell back to RG450 (expected BW2231 from NVM fixture)"; ok=0; FAIL=1
  fi
  if [ "$name" = "stock" ] && [ "${SKIP_GUEST_PROBE:-0}" != "1" ] && [ "$ok" = 1 ]; then
    # 原厂固件 10086 入口链路：KEY_OTA(0x1100232) → app_key_ota → p2ptoolserver →
    # wifi_p2p 插件触发器（模拟手机 Wi-Fi P2P 连接）→ 原厂 server 进入 listen 10086。
    if ! python3 "$ROOT/tests/sim/stock_p2p_probe.py"; then
      echo "  FAIL stock: guest stock p2p probe failed"; ok=0; FAIL=1
    else
      echo "  PASS stock guest 10086 probe (KEY_OTA -> p2ptoolserver -> wifi_p2p connect -> listen 10086)"
    fi
    # 状态栏端口实时显示：10086 打开后 Host 右上状态栏应同步出现 10086（guest PORTS 上报 -> /state）
    if python3 "$ROOT/tests/sim/ports_probe.py" --timeout 10 10086; then
      echo "  PASS stock host port status probe (10086 shown in status bar)"
    else
      echo "  FAIL stock: host port status probe failed (10086 not shown)"; ok=0; FAIL=1
    fi
  fi
  if [ "$name" = "v025" ] && [ "${SKIP_GUEST_PROBE:-0}" != "1" ] && [ "$ok" = 1 ]; then
    if ! python3 "$ROOT/tests/sim/guest_props_probe.py"; then
      echo "  FAIL v025: guest property probe failed"; ok=0; FAIL=1
    else
      echo "  PASS v025 guest property probe (getprop/setprop/ro/ctl/init.svc)"
    fi
    # CFCP 0x4566 端到端：主 fd 合法缓冲=0 / 坏指针=EFAULT；毒 fd 坏指针=EFAULT 不 oops；
    # 毒 fd 合法缓冲 → 复刻原厂 private_data NULL 写 → 进程 SIGSEGV（zsh/ash 退出码 139）。
    if ! python3 "$ROOT/tests/sim/cfcp_probe.py"; then
      echo "  FAIL v025: guest cfcp 0x4566 probe failed"; ok=0; FAIL=1
    else
      echo "  PASS v025 guest cfcp 0x4566 probe (EFAULT on bad ptr / oops on poison fd)"
    fi
    # 探针进程的 cfcp 插件日志写到 guest /dev/console，补抓一次 console 再断言对应日志标记
    for pat in "ioctl primary 0x4566 copy ok -> private_data+9=1" \
               "ioctl poison req=0x4566 (0x4566 copy ok)" \
               "simulated kernel oops (SIGSEGV)" \
               "ioctl primary TX(0x4512) arg=" \
               "ioctl UPGRADE(0x4544) arg=" \
               "unreadable -> EFAULT"; do
      n=0
      while ! grep -q -- "$pat" "$log" 2>/dev/null && [ "$n" -lt 10 ]; do
        sleep 0.2; n=$((n+1)); cp -f "$CONSOLE" "$log" 2>/dev/null || true
      done
      if ! grep -q -- "$pat" "$log" 2>/dev/null; then
        echo "  FAIL v025: missing cfcp console marker: $pat"; ok=0; FAIL=1
      fi
    done
  fi
  if [ "$name" = "v026" ] && [ "${SKIP_GUEST_PROBE:-0}" != "1" ] && [ "$ok" = 1 ]; then
    # v0.26 ANCS 端到端：事件文件 → mock libbt-ipc-ancs-mock.so → zancsd 回调解析 →
    # zlink-notify.log → Qt 皮肤 toast（经串口写 guest 文件并查三份日志）。
    if ! python3 "$ROOT/tests/sim/ancs_probe.py"; then
      echo "  FAIL v026: guest ancs probe failed"; ok=0; FAIL=1
    else
      echo "  PASS v026 guest ancs probe (events -> mock ANCS -> zancsd -> zlink-notify.log -> toast)"
    fi
    # 状态栏端口实时显示：自定义固件 10086 / 10950 / 18080 应全部出现在 Host 状态栏与 /state.listenPorts
    if python3 "$ROOT/tests/sim/ports_probe.py" --timeout 12 10086 10950 18080; then
      echo "  PASS v026 host port status probe (10086 10950 18080 shown in status bar)"
    else
      echo "  FAIL v026: host port status probe failed (10086 10950 18080 not all shown)"; ok=0; FAIL=1
    fi
  fi
  if [ "$name" = "v040" ] && [ "${SKIP_GUEST_PROBE:-0}" != "1" ] && [ "$ok" = 1 ]; then
    # 开机不回放历史通知（v0.29）：zui2.log 同目录跨用例是追加文件，只看「本次启动 primed 之后」
    # 到探针触发之前的内容：应出现 primed lines=3（预置了 3 行旧通知），且无 OLD-DEMO / shown=。
    ZUI="$REGRESSION_FULLSIM/userdata/zlink/zui2.log"
    LASTBOOT="$(awk '/notify_file primed/{buf=""; next} {buf=buf $0 "\n"} END{printf "%s", buf}' "$ZUI" 2>/dev/null || true)"
    if ! grep -q "notify_file primed lines=3" "$ZUI" 2>/dev/null; then
      echo "  FAIL v040: boot did not log 'notify_file primed lines=3' (preseeded history not suppressed as expected)"; ok=0; FAIL=1
    elif printf '%s' "$LASTBOOT" | grep -q "OLD-DEMO"; then
      echo "  FAIL v040: old persisted notifications were replayed at boot (toast for OLD-DEMO)"; ok=0; FAIL=1
    elif printf '%s' "$LASTBOOT" | grep -q "notify_file shown="; then
      echo "  FAIL v040: history lines shown at boot (notify_file shown= after primed, before any trigger)"; ok=0; FAIL=1
    else
      echo "  PASS v040 boot: history notifications not replayed (OLD-DEMO lines suppressed)"
    fi
    # 模拟器下方「模拟通知」按钮注入的新通知仍应正常走 ANCS → zancsd → zlink-notify.log → toast
    if python3 "$ROOT/tests/sim/ancs_probe.py"; then
      echo "  PASS v040 guest ancs probe (new button triggers still toast after baseline)"
    else
      echo "  FAIL v040: guest ancs probe failed"; ok=0; FAIL=1
    fi
    # BLE 救援刷机端到端：zlink-rescue 拉起 zlink-ble-ota → dlopen 假栈 → 模拟 iPhone
    # 连接/写/MTU → 字节流桥到 10950 → VERSION/START/DATA/END 回包经 TX 通知回传。
    if python3 "$ROOT/tests/sim/ble_ota_probe.py"; then
      echo "  PASS v040 ble rescue bridge probe (zlink-ble-ota -> fake GATT -> local 10950 -> tx notify)"
    else
      echo "  FAIL v040: ble rescue bridge probe failed"; ok=0; FAIL=1
    fi
  fi
  [ "$ok" = 1 ] && echo "  PASS $name (${waited}s)"
  kill -9 "$app_pid" 2>/dev/null || true
}

LATERC_MARKERS=("rc laterc: parse /usr/local/sdkinfo.rc" "rc laterc: parse /application/appinfo.rc" "PROJECT_CODE=AE5I")
run_case stock "$FW_STOCK" 40 "property service ready" "first_frame ms=" "${LATERC_MARKERS[@]}"
run_case v025 "$FW_V025" 40 "property service ready" "first_frame ms=" "started p2ptoolserver" "started nwserver" "nvm profile=cfmoto_8368_U_5_inch_cfg" "nvm default seeded: btlib.ini" "started bluetooth_server" "/usr/local/lib/BW2231" "${LATERC_MARKERS[@]}"
# v0.26：新增 zancsd（ANCS 订阅）由 sdk-boot 拉起；探针再验证 ANCS 回调→通知文件→toast 全链路
run_case v026 "$FW_V026" 40 "property service ready" "first_frame ms=" "started zancsd" "started nwserver" "nvm default seeded: btlib.ini" "started bluetooth_server" "/usr/local/lib/BW2231" "${LATERC_MARKERS[@]}"
# v0.40：含 zancsd、zlink-ble-ota、开机不回放历史通知、蓝牙库芯片门禁、10950 失败页 BACK 退出与 verify 前移；
# 探针先验证旧通知行被忽略、按钮注入的新通知仍弹 toast，再走 BLE 救援桥 + 10950 端到端
run_case v040 "$FW_V040" 40 "property service ready" "first_frame ms=" "started zancsd" "nvm default seeded: btlib.ini" "started bluetooth_server" "/usr/local/lib/BW2231" "${LATERC_MARKERS[@]}"
# v0.40 芯片门禁：运行时去掉 ANCS/BLE 假栈 + NVM 夹具 btlib.ini=/usr/local/lib/BW2231（= AE5i 实车栈）。
# 预期：zancsd 与 zlink-ble-ota 识别 BW2231 后禁用自身并空闲存活（不加载根目录 goc 库、不发错栈命令），
#       10086/Launcher 等既有功能不受影响。
if [ "${SKIP_BW_GATE_CASE:-0}" != "1" ]; then
  BWRUN="$OUT/runtime-nomock"
  rm -rf "$BWRUN"; cp -a "$RUNTIME/." "$BWRUN/"
  rm -f "$BWRUN/usr/local/lib/libbt-ipc-ancs-mock.so" "$BWRUN/usr/local/lib/libbt-ipc-ble-mock.so"
  cleanup_procs
  rm -f "$CONSOLE" /tmp/ae5i-host.log /tmp/ae5i-qemu.log
  echo "== case bw-gate (BW2231 btlib.ini, no mocks)"
  AE5I_FULL_SIM_DIR="$REGRESSION_FULLSIM" \
  AE5I_SIM_RUNTIME_DIR="$BWRUN" AE5I_FIRMWARE_BIN="$FW_V040" AE5I_AUTOSTART=1 \
    "$APP" > "$OUT/bw-gate.host.log" 2>&1 &
  app_pid=$!
  waited=0
  while [ "$waited" -lt 40 ]; do
    sleep 1; waited=$((waited+1))
    grep -q "first_frame ms=" "$CONSOLE" 2>/dev/null && break
  done
  sleep 3
  cp -f "$CONSOLE" "$OUT/bw-gate.console.log" 2>/dev/null || true
  if python3 "$ROOT/tests/sim/bw_gate_probe.py"; then
    echo "  PASS bw-gate (ANCS/BLE disabled on BW2231; 10086 alive)"
  else
    echo "  FAIL bw-gate: chip gate probe failed"; FAIL=1
  fi
  kill -9 "$app_pid" 2>/dev/null || true
fi
# synthetic init.rc：验证启动阶段 trigger 顺序与去重（经 AE5I_SIM_PLATFORM_DIR 以 platform 树覆盖 /init.rc）
# 预期：late-init 内 trigger early-boot/boot 已执行 → qinit 外部序列跳过（各一条 skipped），
#       固件运行期属性动作再 trigger boot 仍执行一次 → rc trigger boot 共 2 次。
if [ "${SKIP_TRIGGER_CASE:-0}" != "1" ]; then
  SYN="$OUT/synthetic-platform"
  rm -rf "$SYN"; mkdir -p "$SYN"
  cp -R "$ROOT/platform/." "$SYN/"
  cat > "$SYN/init.rc" <<'RC'
on early-init
    setprop test.phase early-init
on init
    setprop test.phase init
on late-init
    setprop test.phase late-init
    trigger early-boot
    trigger boot
    setprop test.retrigger 1
on property:test.retrigger=1
    trigger boot
on property:test.block=1
    setprop test.block_running 1
    exec /bin/sleep 3
    setprop test.block_done 1
on early-boot
    setprop test.phase early-boot
on boot
    setprop test.phase boot
service syn_dummy /bin/true
    disabled
RC
  cleanup_procs
  rm -f "$CONSOLE" /tmp/ae5i-host.log /tmp/ae5i-qemu.log
  echo "== case trigger-order (synthetic init.rc)"
  AE5I_FULL_SIM_DIR="$REGRESSION_FULLSIM" \
  AE5I_SIM_PLATFORM_DIR="$SYN" AE5I_SIM_RUNTIME_DIR="$RUNTIME" AE5I_FIRMWARE_BIN="$FW_STOCK" AE5I_AUTOSTART=1 \
    "$APP" > "$OUT/trigger-order.host.log" 2>&1 &
  app_pid=$!
  waited=0
  while [ "$waited" -lt 40 ]; do
    sleep 1; waited=$((waited+1))
    grep -q "rc trigger boot skipped" "$CONSOLE" 2>/dev/null && break
  done
  cp -f "$CONSOLE" "$OUT/trigger-order.console.log" 2>/dev/null || true
  if python3 - "$OUT/trigger-order.console.log" <<'PY'
import re, sys
txt = open(sys.argv[1], errors='replace').read().replace('\r', '')
lines = txt.splitlines()
def exact(pat):
    return sum(1 for l in lines if re.search(r'\] ' + pat + r'$', l))
ok = True
def chk(name, got, want):
    global ok
    print(f"  {name}: got={got} want={want} [{'ok' if got == want else 'FAIL'}]")
    if got != want:
        ok = False
chk("trigger late-init executed", exact(r'rc trigger late-init'), 1)
chk("trigger early-boot executed", exact(r'rc trigger early-boot'), 1)
chk("trigger boot executed (late-init + runtime retrigger)", exact(r'rc trigger boot'), 2)
chk("early-boot skipped by qinit sequence", sum(1 for l in lines if 'rc trigger early-boot skipped (already fired during boot sequence)' in l), 1)
chk("boot skipped by qinit sequence", sum(1 for l in lines if 'rc trigger boot skipped (already fired during boot sequence)' in l), 1)
chk("boot phase setprop count", sum(1 for l in lines if 'rc setprop test.phase=boot' in l), 2)
if not ok:
    print('\n'.join(lines[-40:]))
sys.exit(0 if ok else 1)
PY
  then
    echo "  PASS trigger-order (${waited}s)"
    if python3 "$ROOT/tests/sim/exec_pump_probe.py"; then
      echo "  PASS trigger-order exec-pump probe"
    else
      echo "  FAIL trigger-order: exec-pump probe"; FAIL=1
    fi
  else
    echo "  FAIL trigger-order"; FAIL=1
  fi
  kill -9 "$app_pid" 2>/dev/null || true
fi
if [ "${SKIP_POISON:-0}" != "1" ]; then
  run_case poison "$FW_POISON" 80 "ZLINK_UI_ACTIVE='1'" "open #2 -> POISON" "Launcher exited signal=11" "Launcher crash loop disabled"
fi
cleanup_procs
[ "$FAIL" = 0 ] && echo "ALL PASS (logs in $OUT)" || { echo "SOME FAILED (logs in $OUT)"; exit 1; }
