#!/bin/bash
# 打包独立 macOS APP + DMG。
#
# 外部依赖（因版权/体积不提交进仓库），通过环境变量提供：
#   BASE_INITRAMFS  含目标固件 userspace 的基础 initramfs.cpio
#   VM_DIR          含 zImage、vexpress-v2p-ca9.dtb、bootanim_preview/
#   SSH_KEY         用于 guest 调试 SSH 的私钥（默认 ~/.ssh/ae5i_qemu_ed25519）
#   UTM_CONTENTS    UTM.app/Contents（提供 QEMU frameworks；默认 /Applications/UTM.app/Contents）
#   UNSQUASHFS      Homebrew unsquashfs（用于运行时解包固件 BIN）
#
# 输出：dist/AE5i 模拟器.app 与 dist/AE5i-Simulator-macOS-arm64.dmg
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_INITRAMFS="${BASE_INITRAMFS:-$ROOT/external/initramfs.cpio}"
VM_DIR="${VM_DIR:-$ROOT/external/vm}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/ae5i_qemu_ed25519}"
UTM_CONTENTS="${UTM_CONTENTS:-/Applications/UTM.app/Contents}"
UNSQUASHFS="${UNSQUASHFS:-/opt/homebrew/bin/unsquashfs}"
APP_NAME="AE5i 模拟器"
BUILD="$ROOT/build"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
RUNTIME="$BUILD/guest/rootfs"
INITRAMFS="$BUILD/initramfs.cpio"

[ -f "$BASE_INITRAMFS" ] || { echo "缺少 BASE_INITRAMFS: $BASE_INITRAMFS" >&2; exit 1; }
[ -f "$VM_DIR/zImage" ] && [ -f "$VM_DIR/vexpress-v2p-ca9.dtb" ] || { echo "缺少 VM_DIR 内核/DTB: $VM_DIR" >&2; exit 1; }
[ -f "$SSH_KEY" ] || { echo "缺少 SSH_KEY: $SSH_KEY" >&2; exit 1; }
[ -x "$UNSQUASHFS" ] || { echo "缺少 unsquashfs: $UNSQUASHFS" >&2; exit 1; }

echo "[1/6] 编译 guest 插件运行时"
[ -x "$RUNTIME/init" ] || "$ROOT/scripts/build_guest.sh"
"$ROOT/scripts/build_guest.sh"

echo "[2/6] 生成模拟器 initramfs（基础镜像 + 插件运行时）"
python3 "$ROOT/scripts/overlay_initramfs.py" --base "$BASE_INITRAMFS" --root "$RUNTIME" --out "$INITRAMFS"

echo "[3/6] 编译 Swift Host（SwiftPM）"
swift build --package-path "$ROOT/host/AE5iViewer" -c release >/dev/null
HOST_BIN="$ROOT/host/AE5iViewer/.build/release/AE5iViewer"

echo "[4/6] 组装 APP bundle"
FRAMEWORKS=(
  crypto.1.1 epoxy.0 ffi.8 gio-2.0.0 glib-2.0.0 gmodule-2.0.0 gobject-2.0.0
  gstapp-1.0.0 gstbase-1.0.0 gstreamer-1.0.0 iconv.2 intl.8 jpeg.62 opus.0
  pixman-1.0 qemu-arm-softmmu slirp.0 spice-server.1 ssl.1.1 usb-1.0.0
  usbredirparser.1 virglrenderer.1 vulkan.1 zstd.1
)
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" \
         "$APP/Contents/Resources/vm/bootanim_preview" \
         "$APP/Contents/Resources/qemu" "$APP/Contents/Resources/tools/lib"
cp "$HOST_BIN" "$APP/Contents/MacOS/AE5iViewer"
chmod +x "$APP/Contents/MacOS/AE5iViewer"
cp "$ROOT/host/AE5iViewer/Info.plist" "$APP/Contents/Info.plist"

mkdir -p "$BUILD/tools"
clang -O2 -o "$BUILD/tools/QEMULauncher" "$ROOT/host/tools/qemu_launcher.c"
cp "$BUILD/tools/QEMULauncher" "$APP/Contents/Frameworks/QEMULauncher"
chmod +x "$APP/Contents/Frameworks/QEMULauncher"
for f in "${FRAMEWORKS[@]}"; do
  src="$UTM_CONTENTS/Frameworks/$f.framework"
  [ -d "$src" ] || { echo "缺少 framework: $src" >&2; exit 1; }
  cp -a "$src" "$APP/Contents/Frameworks/"
done
cp "$VM_DIR/zImage" "$VM_DIR/vexpress-v2p-ca9.dtb" "$APP/Contents/Resources/vm/"
cp "$INITRAMFS" "$APP/Contents/Resources/vm/initramfs.cpio"
if [ -d "$VM_DIR/bootanim_preview" ]; then
  cp "$VM_DIR"/bootanim_preview/frame_*.png "$APP/Contents/Resources/vm/bootanim_preview/" 2>/dev/null || true
fi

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
cp "$SSH_KEY" "$APP/Contents/Resources/sim_ed25519"
chmod 600 "$APP/Contents/Resources/sim_ed25519"

echo "[5/6] Ad-hoc 签名"
codesign --force --deep --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"

echo "[6/6] 打包 DMG"
STAGE="$BUILD/dmg_stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -a "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="$DIST/AE5i-Simulator-macOS-arm64.dmg"
rm -f "$DMG"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
echo "完成: $DMG"
ls -lh "$DMG"
