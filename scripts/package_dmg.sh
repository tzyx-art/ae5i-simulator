#!/bin/bash
# 打包纯模拟器 macOS APP + DMG（空壳模拟器，不内置任何固件；默认开启持久 userdata 与完全仿真 OTA/回滚）。
# 控制/遥测通过串口 ttyAMA2（/tmp/ae5i-ser2.sock）完成，不注入 SSH，也不依赖 SSH 私钥。
#
# 外部依赖（因版权/体积不提交进仓库），通过环境变量提供：
#   VM_DIR       含 zImage、vexpress-v2p-ca9.dtb
#   UTM_CONTENTS UTM.app/Contents（提供 QEMU frameworks；默认 /Applications/UTM.app/Contents）
#   UNSQUASHFS   Homebrew unsquashfs（运行时用于解包用户选择的固件 BIN）
#
# 输出：dist/AE5i 模拟器.app 与 dist/AE5i-Simulator-macOS-arm64.dmg
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ -n "${VM_DIR:-}" ]; then
  :
elif [ -f "$ROOT/external/vm/zImage" ]; then
  VM_DIR="$ROOT/external/vm"
elif [ -f "/Applications/AE5i 模拟器.app/Contents/Resources/vm/zImage" ]; then
  VM_DIR="/Applications/AE5i 模拟器.app/Contents/Resources/vm"
else
  VM_DIR="$ROOT/external/vm"
fi
if [ -n "${UTM_CONTENTS:-}" ]; then
  :
elif [ -d "/Applications/UTM.app/Contents/Frameworks/qemu-arm-softmmu.framework" ]; then
  UTM_CONTENTS="/Applications/UTM.app/Contents"
elif [ -d "/Applications/AE5i 模拟器.app/Contents/Frameworks/qemu-arm-softmmu.framework" ]; then
  UTM_CONTENTS="/Applications/AE5i 模拟器.app/Contents"
else
  UTM_CONTENTS="/Applications/UTM.app/Contents"
fi
UNSQUASHFS="${UNSQUASHFS:-/opt/homebrew/bin/unsquashfs}"
APP_NAME="AE5i 模拟器"
BUILD="$ROOT/build"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
RUNTIME="$BUILD/guest/rootfs"
PLATFORM_SRC="$ROOT/platform"
ICON="$ROOT/assets/icon/AppIcon.icns"

[ -f "$VM_DIR/zImage" ] && [ -f "$VM_DIR/vexpress-v2p-ca9.dtb" ] || { echo "缺少 VM_DIR 内核/DTB: $VM_DIR" >&2; exit 1; }
[ -x "$UNSQUASHFS" ] || { echo "缺少 unsquashfs: $UNSQUASHFS" >&2; exit 1; }
[ -f "$PLATFORM_SRC/lib/ipcshim.so" ] || {
  echo "缺少平台运行时文件: $PLATFORM_SRC" >&2; exit 1;
}
[ -f "$ICON" ] || { echo "缺少图标: $ICON" >&2; exit 1; }

echo "[1/6] 编译 guest 插件运行时（init + libae5i_sim_core + libae5i_sim_ota_hook + 插件 + triggers）"
"$ROOT/scripts/build_guest.sh"

echo "[2/6] 编译 Swift Host（SwiftPM release）"
swift build --disable-sandbox --package-path "$ROOT/host/AE5iViewer" -c release >/dev/null
HOST_BIN="$ROOT/host/AE5iViewer/.build/release/AE5iViewer"

echo "[3/6] 准备平台运行文件（ipcshim / 默认插件配置；属性区由 guest init 运行时生成，无 SSH）"
PLATFORM_STAGE="$BUILD/platform_stage"
rm -rf "$PLATFORM_STAGE"
mkdir -p "$PLATFORM_STAGE"
cp -a "$PLATFORM_SRC/." "$PLATFORM_STAGE/"
# 防御：旧工作区里若残留 dropbear / authorized_keys / 已下线的 fakeprop、静态属性区也不打进包
rm -f "$PLATFORM_STAGE/bin/dropbear" "$PLATFORM_STAGE/lib/fakeprop.so" "$PLATFORM_STAGE/etc/__properties__.bin"
rm -rf "$PLATFORM_STAGE/root"

echo "[4/6] 组装 APP bundle（空壳模拟器，默认支持完全仿真，无内置固件，无注入 SSH）"
FRAMEWORKS=(
  crypto.1.1 epoxy.0 ffi.8 gio-2.0.0 glib-2.0.0 gmodule-2.0.0 gobject-2.0.0
  gstapp-1.0.0 gstbase-1.0.0 gstreamer-1.0.0 iconv.2 intl.8 jpeg.62 opus.0
  pixman-1.0 qemu-arm-softmmu slirp.0 spice-server.1 ssl.1.1 usb-1.0.0
  usbredirparser.1 virglrenderer.1 vulkan.1 zstd.1
)
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" \
         "$APP/Contents/Resources/vm" \
         "$APP/Contents/Resources/qemu" \
         "$APP/Contents/Resources/tools/lib" \
         "$APP/Contents/Resources/sim-runtime" \
         "$APP/Contents/Resources/platform"
cp "$HOST_BIN" "$APP/Contents/MacOS/AE5iViewer"
chmod +x "$APP/Contents/MacOS/AE5iViewer"
cp "$ROOT/host/AE5iViewer/Info.plist" "$APP/Contents/Info.plist"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"

mkdir -p "$BUILD/tools"
clang -O2 -o "$BUILD/tools/QEMULauncher" "$ROOT/host/tools/qemu_launcher.c"
cp "$BUILD/tools/QEMULauncher" "$APP/Contents/Frameworks/QEMULauncher"
chmod +x "$APP/Contents/Frameworks/QEMULauncher"
for f in "${FRAMEWORKS[@]}"; do
  src="$UTM_CONTENTS/Frameworks/$f.framework"
  [ -d "$src" ] || { echo "缺少 framework: $src" >&2; exit 1; }
  cp -a "$src" "$APP/Contents/Frameworks/"
done
# 仅内核 + DTB；不打包 initramfs / bootanim_preview / 任何固件应用层
cp "$VM_DIR/zImage" "$VM_DIR/vexpress-v2p-ca9.dtb" "$APP/Contents/Resources/vm/"
# QEMU 的 -L 数据目录只挑 vexpress-a9 + -kernel + virtio 启动真正会用到的文件：
# 以前整目录拷贝会把 UTM 里给 aarch64/riscv/loongarch/x86/ppc/sparc 用的 EDK2 固件、
# SLOF/OpenBIOS/Skiboot 等 ~316MB 无关数据也打进来（App 因此虚胖到 430MB）。
# 本模拟器是 -M vexpress-a9 -kernel zImage + virtio-net/9p，不加载任何外置固件，
# 只需保留 keymaps（其它文件需要时再按需加回）。
if [ -d "$UTM_CONTENTS/Resources/qemu/keymaps" ]; then
  mkdir -p "$APP/Contents/Resources/qemu/keymaps"
  cp -a "$UTM_CONTENTS/Resources/qemu/keymaps/." "$APP/Contents/Resources/qemu/keymaps/"
fi
# 模拟器运行时（guest init/插件/triggers）与平台文件（含插件默认配置）
cp -a "$RUNTIME/." "$APP/Contents/Resources/sim-runtime/"
# 正式 App 不夹带回归探针（/usr/local/bin/cfcp_probe 保留在 build/guest/rootfs，verify/boot_regression
# 用 AE5I_SIM_RUNTIME_DIR 指向 build 运行时仍可注入；用户直接跑 App 资源里的运行时则不带探针）
rm -f "$APP/Contents/Resources/sim-runtime/usr/local/bin/cfcp_probe"
cp -a "$PLATFORM_STAGE/." "$APP/Contents/Resources/platform/"

cp "$UNSQUASHFS" "$APP/Contents/Resources/tools/unsquashfs"
chmod +x "$APP/Contents/Resources/tools/unsquashfs"
UNSQ_DIR="$(dirname "$UNSQUASHFS")"
for libname in liblzo2.2.dylib liblz4.1.dylib liblzma.5.dylib libzstd.1.dylib; do
  for cand in /opt/homebrew/opt/*/lib/$libname "$UNSQ_DIR/../lib/$libname" "$UNSQ_DIR/lib/$libname"; do
    if [ -f "$cand" ]; then cp "$cand" "$APP/Contents/Resources/tools/lib/"; break; fi
  done
done
# 某些安装路径的 dylib 名不同，按 unsquashfs 依赖补齐
for dep in $(otool -L "$UNSQUASHFS" | tail -n +2 | awk '/\/opt\/homebrew/{print $1}'); do
  leaf="$(basename "$dep")"
  [ -f "$APP/Contents/Resources/tools/lib/$leaf" ] || cp "$dep" "$APP/Contents/Resources/tools/lib/$leaf"
done
for bin in "$APP/Contents/Resources/tools/unsquashfs"; do
  for dep in $(otool -L "$bin" | tail -n +2 | awk '/\/opt\/homebrew/{print $1}'); do
    leaf="$(basename "$dep")"
    [ -f "$APP/Contents/Resources/tools/lib/$leaf" ] || cp "$dep" "$APP/Contents/Resources/tools/lib/$leaf"
  done
done

echo "[5/6] Ad-hoc 签名"
codesign --force --deep --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"

echo "[6/6] 准备 DMG 内容并生成 DMG"
STAGE="$BUILD/dmg_stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -a "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp "$ICON" "$STAGE/.VolumeIcon.icns"

DMG="$DIST/AE5i-Simulator-macOS-arm64.dmg"
WORK_DMG="$BUILD/AE5i-rw.dmg"
MNT="$BUILD/dmg_mnt"
rm -f "$DMG" "$WORK_DMG"
rm -rf "$MNT"
mkdir -p "$MNT" "$DIST"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDRW -fs HFS+ "$WORK_DMG" >/dev/null
hdiutil attach -nobrowse -mountpoint "$MNT" "$WORK_DMG" >/dev/null
cp "$ICON" "$MNT/.VolumeIcon.icns"
if command -v SetFile >/dev/null 2>&1; then
  SetFile -a C "$MNT" || true
fi
sync
hdiutil detach "$MNT" >/dev/null
hdiutil convert "$WORK_DMG" -format UDZO -o "$DMG" >/dev/null
rm -f "$WORK_DMG"
echo "完成: $DMG"
ls -lh "$DMG"
