#!/bin/bash
# 模拟器一键验证门禁：改完 guest/host 运行时后先跑这一个命令。
#
# 用法：
#   scripts/verify.sh            # 快速模式：构建 guest + 主机单测 + stock/v025/trigger-order 启动回归（跳过 ~40s 毒包）
#   scripts/verify.sh --full     # 完整模式：再把毒包（poison）用例跑上
#   scripts/verify.sh --package  # 额外重新打包 dist/AE5i 模拟器.app 与 DMG（较慢）
#   scripts/verify.sh --skip-build   # 跳过 guest 构建（确认运行时已是最新时）
#   scripts/verify.sh --skip-regression  # 只做主机单测（不启动模拟器，适合没 GUI 的终端）
#
# 环境变量：
#   AE5I_BUILD_CONTAINER  容器名（默认 zlink-build，见 scripts/build_guest.sh）
#   OUT_DIR               回归日志目录（默认 /tmp/ae5i-regression）
#
# 退出码：0 = 全部通过；1 = 有步骤失败（失败原因与日志路径会打印在末尾）。
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

MODE="quick"
PACKAGE=0
SKIP_BUILD=0
SKIP_REGRESSION=0
for arg in "$@"; do
  case "$arg" in
    --full) MODE="full" ;;
    --quick) MODE="quick" ;;
    --package) PACKAGE=1 ;;
    --skip-build) SKIP_BUILD=1 ;;
    --skip-regression) SKIP_REGRESSION=1 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "未知参数: ${arg}（见 --help）" >&2; exit 2 ;;
  esac
done

LOGDIR="${OUT_DIR:-/tmp/ae5i-regression}"
mkdir -p "$LOGDIR/host"
FAILED=()
START_ALL=$(date +%s)
step_t0=$(date +%s)
section() { echo; echo "=== [$1] $2 ==="; step_t0=$(date +%s); }
done_section() { echo "--- 用时 $(( $(date +%s) - step_t0 ))s"; }

# 1) 构建 guest（init + 插件）；-Werror=format-truncation 在这里生效，有截断告警直接失败
if [ "$SKIP_BUILD" = 0 ]; then
  section "1/4" "构建 guest 运行时 (scripts/build_guest.sh)"
  if ./scripts/build_guest.sh > "$LOGDIR/build_guest.log" 2>&1; then
    if grep -q "warning:" "$LOGDIR/build_guest.log"; then
      echo "  FAIL: 构建日志中出现编译警告（详见 $LOGDIR/build_guest.log）"
      grep -m5 "warning:" "$LOGDIR/build_guest.log"
      FAILED+=("guest-build-warnings")
    else
      echo "  OK: guest 构建通过、零警告"
    fi
  else
    echo "  FAIL: guest 构建失败（详见 $LOGDIR/build_guest.log）"
    tail -15 "$LOGDIR/build_guest.log"
    FAILED+=("guest-build")
  fi
  done_section
else
  echo "[skip] guest 构建"
fi

# 2) 主机侧单测（不依赖 QEMU/固件）
section "2/4" "主机单测 (tests/host/run.sh)"
if ./tests/host/run.sh > "$LOGDIR/host/run.log" 2>&1; then
  grep -E "test_props: OK|test_init_rc: OK|sizeof" "$LOGDIR/host/run.log" | sed 's/^/  /'
  echo "  PASS host tests"
else
  echo "  FAIL: 主机单测失败（详见 $LOGDIR/host/run.log）"
  tail -25 "$LOGDIR/host/run.log"
  FAILED+=("host-tests")
fi
done_section

# 3) 模拟器启动回归（会启动/退出模拟器，独占 /tmp/ae5i-*.sock；请先退出手工打开的模拟器）
if [ "$SKIP_REGRESSION" = 0 ]; then
  section "3/4" "模拟器启动回归 (tests/sim/boot_regression.sh, mode=$MODE)"
  if [ "$MODE" = "full" ]; then
    SKIP_POISON=0 ./tests/sim/boot_regression.sh > "$LOGDIR/boot_regression.log" 2>&1
  else
    SKIP_POISON=1 ./tests/sim/boot_regression.sh > "$LOGDIR/boot_regression.log" 2>&1
  fi
  rc=$?
  # 过滤 shell 对后台进程 kill -9 的 "Killed: 9" 噪声
  grep -E "^(== case|  PASS|  FAIL|  trigger |  early-boot |  boot |  probe |ALL PASS|SOME FAILED|SKIP)" "$LOGDIR/boot_regression.log" \
    | grep -v "Killed: 9" | sed 's/^/  /'
  if [ "$rc" = 0 ] && grep -q "ALL PASS" "$LOGDIR/boot_regression.log"; then
    echo "  PASS boot regression ($MODE)"
  else
    echo "  FAIL: 启动回归失败（详见 $LOGDIR/boot_regression.log 与 $LOGDIR/*.console.log）"
    FAILED+=("boot-regression")
  fi
  done_section
else
  echo "[skip] 启动回归"
fi

# 4) 可选：重新打包 dist App/DMG
if [ "$PACKAGE" = 1 ]; then
  section "4/4" "重新打包 dist App/DMG (scripts/package_dmg.sh)"
  if ./scripts/package_dmg.sh > "$LOGDIR/package_dmg.log" 2>&1; then
    tail -2 "$LOGDIR/package_dmg.log" | sed 's/^/  /'
    echo "  PASS package"
  else
    echo "  FAIL: 打包失败（详见 $LOGDIR/package_dmg.log）"
    tail -15 "$LOGDIR/package_dmg.log"
    FAILED+=("package")
  fi
  done_section
else
  echo "[skip] 打包（需要时加 --package）"
fi

TOTAL=$(( $(date +%s) - START_ALL ))
echo
echo "================ 验证汇总（${TOTAL}s, mode=${MODE}） ================"
if [ "${#FAILED[@]}" = 0 ]; then
  echo "RESULT: PASS  日志目录: $LOGDIR"
  exit 0
else
  echo "RESULT: FAIL  失败项: ${FAILED[*]}"
  echo "日志目录: ${LOGDIR}（build_guest.log / host/run.log / boot_regression.log / *.console.log）"
  exit 1
fi
