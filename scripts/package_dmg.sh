#!/bin/bash
# 打包纯模拟器 macOS APP + DMG（不内置任何固件应用层；用户运行时选择自己的 BIN）。
#
# 外部依赖（因版权/体积不提交进仓库），通过环境变量提供：
#   VM_DIR          含 zImage、vexpress-v2p-ca9.dtb
#   SSH_KEY         用于 guest 调试 SSH 的私钥（默认 ~/.ssh/ae5i_qemu_ed25519）
#   UTM_CONTENTS    UTM.app/Contents（提供 QEMU frameworks；默认 /Applications/UTM.app/Contents）
#   UNSQUASHFS      Homebrew unsquashfs（运行时用于解包用户选择的固件 BIN）
#
# 输出：dist/AE5i 模拟器.app 与 dist/AE5i-Simulator-macOS-arm64.dmg
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VM_DIR="${VM_DIR:-$ROOT/external/vm}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/ae5i_qemu_ed25519}"
UTM_CONTENTS="${UTM_CONTENTS:-/Applications/UTM.app/Contents}"
UNSQUASHFS="${UNSQUASHFS:-/opt/homebrew/bin/unsquashfs}"
APP_NAME="AE5i 模拟器"
BUILD="$ROOT/build"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
RUNTIME="$BUILD/guest/rootfs"
PLATFORM_SRC="$ROOT/platform"
ICON="$ROOT/assets/icon/AppIcon.icns"

[ -f "$VM_DIR/zImage" ] && [ -f "$VM_DIR/vexpress-v2p-ca9.dtb" ] || { echo "缺少 VM_DIR 内核/DTB: $VM_DIR" >&2; exit 1; }
[ -f "$SSH_KEY" ] || { echo "缺少 SSH_KEY: $SSH_KEY" >&2; exit 1; }
[ -x "$UNSQUASHFS" ] || { echo "缺少 unsquashfs: $UNSQUASHFS" >&2; exit 1; }
[ -f "$PLATFORM_SRC/bin/dropbear" ] && [ -f "$PLATFORM_SRC/lib/fakeprop.so" ] && [ -f "$PLATFORM_SRC/lib/ipcshim.so" ] || {
  echo "缺少平台运行时文件: $PLATFORM_SRC" >&2; exit 1;
}
[ -f "$ICON" ] || { echo "缺少图标: $ICON" >&2; exit 1; }

echo "[1/7] 编译 guest 插件运行时（init + libae5i_sim_core + 插件）"
"$ROOT/scripts/build_guest.sh"

echo "[2/7] 编译 Swift Host（SwiftPM）"
swift build --package-path "$ROOT/host/AE5iViewer" -c release >/dev/null
HOST_BIN="$ROOT/host/AE5iViewer/.build/release/AE5iViewer"

echo "[3/7] 准备平台运行文件（dropbear / fakeprop / ipcshim / authorized_keys）"
PLATFORM_STAGE="$BUILD/platform_stage"
rm -rf "$PLATFORM_STAGE"
mkdir -p "$PLATFORM_STAGE"
cp -a "$PLATFORM_SRC/." "$PLATFORM_STAGE/"
mkdir -p "$PLATFORM_STAGE/root/.ssh"
printf '%s ae5i-qemu-debug\n' "$(ssh-keygen -y -f "$SSH_KEY" | awk '{print $1" "$2}')" > "$PLATFORM_STAGE/root/.ssh/authorized_keys"
chmod 600 "$PLATFORM_STAGE/root/.ssh/authorized_keys"

echo "[4/7] 组装 APP bundle（纯模拟器，无内置固件）"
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
if [ -d "$UTM_CONTENTS/Resources/qemu" ]; then
  cp -a "$UTM_CONTENTS/Resources/qemu/." "$APP/Contents/Resources/qemu/"
fi
# 模拟器运行时（guest init/插件）与平台文件
cp -a "$RUNTIME/." "$APP/Contents/Resources/sim-runtime/"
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
# 让打包进来的工具优先使用随包 lib
for bin in "$APP/Contents/Resources/tools/unsquashfs"; do
  for dep in $(otool -L "$bin" | tail -n +2 | awk '/\/opt\/homebrew/{print $1}'); do
    leaf="$(basename "$dep")"
    [ -f "$APP/Contents/Resources/tools/lib/$leaf" ] || cp "$dep" "$APP/Contents/Resources/tools/lib/$leaf"
  done
done
cp "$SSH_KEY" "$APP/Contents/Resources/sim_ed25519"
chmod 600 "$APP/Contents/Resources/sim_ed25519"

echo "[5/7] Ad-hoc 签名"
codesign --force --deep --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"

echo "[6/7] 准备 DMG 内容与卷图标"
STAGE="$BUILD/dmg_stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -a "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp "$ICON" "$STAGE/.VolumeIcon.icns"

echo "[7/7] 生成 DMG"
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
