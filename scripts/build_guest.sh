#!/bin/bash
# 编译 guest 侧：init、插件宿主核心、插件（CFCP / keyinject / example）
# 优先使用 Docker 容器（默认 zlink-build），也可以本机交叉工具链：
#   AE5I_USE_LOCAL=1 CROSS_COMPILE=arm-linux-gnueabihf- SYSROOT=/path/to/sysroot ./scripts/build_guest.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONTAINER="${AE5I_BUILD_CONTAINER:-zlink-build}"
BUILD_DIR="$ROOT/build/guest"
SYSROOT_IN_CONTAINER="${AE5I_SYSROOT:-/work/work/ae5i_libs/rootfs}"

mkdir -p "$BUILD_DIR"
if [ "${AE5I_USE_LOCAL:-0}" != "1" ] && command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
  echo "[guest] 使用容器 $CONTAINER 编译"
  docker exec "$CONTAINER" rm -rf /tmp/ae5i-sim-build /tmp/ae5i-sim-src
  docker exec "$CONTAINER" mkdir -p /tmp/ae5i-sim-src
  docker cp "$ROOT/guest" "$CONTAINER:/tmp/ae5i-sim-src/guest"
  docker exec "$CONTAINER" sh -c "cd /tmp/ae5i-sim-src/guest && make BUILD=/tmp/ae5i-sim-build guest example SYSROOT='$SYSROOT_IN_CONTAINER'"
  rm -rf "$BUILD_DIR/rootfs" "$BUILD_DIR/example"
  docker cp "$CONTAINER:/tmp/ae5i-sim-build/rootfs" "$BUILD_DIR/rootfs"
  docker cp "$CONTAINER:/tmp/ae5i-sim-build/example" "$BUILD_DIR/example"
else
  echo "[guest] 使用本机交叉工具链编译（SYSROOT=${SYSROOT:-未设置}）"
  : "${SYSROOT:?本机模式需要 SYSROOT 指向目标 ARM rootfs}"
  make -C "$ROOT/guest" BUILD="$BUILD_DIR" guest example
fi
chmod 755 "$BUILD_DIR/rootfs/init" "$BUILD_DIR/rootfs/usr/local/lib/libae5i_sim_core.so" \
          "$BUILD_DIR/rootfs/usr/local/lib/libae5i_sim_ota_hook.so" \
          "$BUILD_DIR/rootfs/usr/local/lib/ae5i-sim/plugins/"*.so
echo "[guest] 输出: $BUILD_DIR/rootfs"
