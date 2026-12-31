#!/bin/bash
# 打包完全仿真版 AE5i 模拟器 macOS APP + DMG（内置官方 SW.1.01.15 固件）。
# 与空壳版（scripts/package_dmg.sh）并存、互不影响：
#   - 开机默认直接启动内置官方 SW.1.01.15；
#   - 持久化 /media/flash/userdata（virtio-9p 挂载至宿主机 AppSupport/FullSim/userdata）；
#   - 手机可通过局域网/回环连接 10950（OTA）/ 10086（P2P）直接刷写任意 GEMINI 包，
#     虚拟 Bootloader 校验 GEMINI_PACK.BIN 后自动替换 active.bin 并重启进入新固件；
#   - 若刷入的固件出问题但救砖口存活，可直接连 10950 刷回原厂 SW.1.01.15；
#   - 另提供「恢复出厂」按钮兜底重置。
#
# 用法：
#   ./scripts/package_full_dmg.sh [STOCK_BIN]
# 默认读取：$ROOT/../zlink-os/GEMINI_PACK_SW.1.01.15.BIN（或 AE5I_STOCK_BIN 环境变量）
# 输出：dist/AE5i 完全仿真模拟器.app 与 dist/AE5i-Full-Simulator-macOS-arm64.dmg
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STOCK_BIN="${1:-${AE5I_STOCK_BIN:-$ROOT/../zlink-os/GEMINI_PACK_SW.1.01.15.BIN}}"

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

if [ -n "${UNSQUASHFS:-}" ]; then
  :
elif [ -x "/opt/homebrew/bin/unsquashfs" ]; then
  UNSQUASHFS="/opt/homebrew/bin/unsquashfs"
elif [ -x "/Applications/AE5i 模拟器.app/Contents/Resources/tools/unsquashfs" ]; then
  UNSQUASHFS="/Applications/AE5i 模拟器.app/Contents/Resources/tools/unsquashfs"
else
  UNSQUASHFS="/opt/homebrew/bin/unsquashfs"
fi

APP_NAME="AE5i 完全仿真模拟器"
BUNDLE_ID="com.zlink.ae5i.simulator.full"
BUILD="$ROOT/build"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"
RUNTIME="$BUILD/guest/rootfs"
PLATFORM_SRC="$ROOT/platform"
ICON="$ROOT/assets/icon/AppIcon.icns"

[ -f "$STOCK_BIN" ] || { echo "缺少官方基线固件: $STOCK_BIN" >&2; exit 1; }
[ -f "$VM_DIR/zImage" ] && [ -f "$VM_DIR/vexpress-v2p-ca9.dtb" ] || { echo "缺少 VM_DIR 内核/DTB: $VM_DIR" >&2; exit 1; }
[ -x "$UNSQUASHFS" ] || { echo "缺少 unsquashfs: $UNSQUASHFS" >&2; exit 1; }
[ -f "$PLATFORM_SRC/etc/__properties__.bin" ] && [ -f "$PLATFORM_SRC/lib/fakeprop.so" ] && [ -f "$PLATFORM_SRC/lib/ipcshim.so" ] || {
  echo "缺少平台运行时文件: $PLATFORM_SRC" >&2; exit 1;
}
[ -f "$ICON" ] || { echo "缺少图标: $ICON" >&2; exit 1; }

echo "[0/6] 校验官方基线固件头: $STOCK_BIN"
STOCK_SHA="$(python3 - "$STOCK_BIN" <<'PY'
import hashlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    head = f.read(0x410)
    if head[:6] != b"GEMINI" or head[0x400:0x410] != b"Gemini_ISP_image":
        raise SystemExit("ERROR: not a valid GEMINI image")
    ver = head[0x40:0x80].split(b"\x00", 1)[0].decode("utf-8", "replace")
    if ver != "SW.1.01.15":
        raise SystemExit(f"ERROR: expected SW.1.01.15 baseline, got {ver!r}")
    f.seek(0)
    h = hashlib.sha256()
    while True:
        chunk = f.read(4 * 1024 * 1024)
        if not chunk:
            break
        h.update(chunk)
print(h.hexdigest())
PY
)"
echo "      基线版本 SW.1.01.15  SHA-256=$STOCK_SHA"

echo "[1/6] 编译 guest 插件运行时（init + libae5i_sim_core + libae5i_sim_ota_hook + 插件 + triggers）"
"$ROOT/scripts/build_guest.sh"

echo "[2/6] 编译 Swift Host（SwiftPM release）"
swift build --disable-sandbox --package-path "$ROOT/host/AE5iViewer" -c release >/dev/null
HOST_BIN="$ROOT/host/AE5iViewer/.build/release/AE5iViewer"

echo "[3/6] 准备平台运行文件（fakeprop / ipcshim / 默认插件配置 / __properties__；无 SSH）"
PLATFORM_STAGE="$BUILD/platform_stage_full"
rm -rf "$PLATFORM_STAGE"
mkdir -p "$PLATFORM_STAGE"
cp -a "$PLATFORM_SRC/." "$PLATFORM_STAGE/"
rm -f "$PLATFORM_STAGE/bin/dropbear"
rm -rf "$PLATFORM_STAGE/root"

echo "[4/6] 组装 APP bundle（完全仿真版，内置官方 SW.1.01.15）"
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
         "$APP/Contents/Resources/platform" \
         "$APP/Contents/Resources/firmware"
cp "$HOST_BIN" "$APP/Contents/MacOS/AE5iViewer"
chmod +x "$APP/Contents/MacOS/AE5iViewer"
cp "$ROOT/host/AE5iViewer/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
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
cp "$VM_DIR/zImage" "$VM_DIR/vexpress-v2p-ca9.dtb" "$APP/Contents/Resources/vm/"
if [ -d "$UTM_CONTENTS/Resources/qemu" ]; then
  cp -a "$UTM_CONTENTS/Resources/qemu/." "$APP/Contents/Resources/qemu/"
elif [ -d "/Applications/AE5i 模拟器.app/Contents/Resources/qemu" ]; then
  cp -a "/Applications/AE5i 模拟器.app/Contents/Resources/qemu/." "$APP/Contents/Resources/qemu/"
fi
cp -a "$RUNTIME/." "$APP/Contents/Resources/sim-runtime/"
cp -a "$PLATFORM_STAGE/." "$APP/Contents/Resources/platform/"

# 内置官方原厂固件（仅放入打包产物，不提交进 git 仓库）
cp "$STOCK_BIN" "$APP/Contents/Resources/firmware/stock.bin"
cat > "$APP/Contents/Resources/firmware/mode.json" <<EOF
{
  "mode": "full",
  "baseline_software": "SW.1.01.15",
  "stock_sha256": "$STOCK_SHA"
}
EOF

cp "$UNSQUASHFS" "$APP/Contents/Resources/tools/unsquashfs"
chmod +x "$APP/Contents/Resources/tools/unsquashfs"
UNSQ_DIR="$(dirname "$UNSQUASHFS")"
for libname in liblzo2.2.dylib liblz4.1.dylib liblzma.5.dylib libzstd.1.dylib; do
  for cand in /opt/homebrew/opt/*/lib/$libname "$UNSQ_DIR/../lib/$libname" "$UNSQ_DIR/lib/$libname"; do
    if [ -f "$cand" ]; then cp "$cand" "$APP/Contents/Resources/tools/lib/"; break; fi
  done
done
for dep in $(otool -L "$UNSQUASHFS" | tail -n +2 | awk '/\/opt\/homebrew/{print $1}'); do
  leaf="$(basename "$dep")"
  [ -f "$APP/Contents/Resources/tools/lib/$leaf" ] || cp "$dep" "$APP/Contents/Resources/tools/lib/$leaf"
done

echo "[5/6] Ad-hoc 签名"
codesign --force --deep --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"

echo "[6/6] 生成完全仿真版 DMG"
STAGE="$BUILD/dmg_stage_full"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -a "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp "$ICON" "$STAGE/.VolumeIcon.icns"

DMG="$DIST/AE5i-Full-Simulator-macOS-arm64.dmg"
WORK_DMG="$BUILD/AE5i-full-rw.dmg"
MNT="$BUILD/dmg_mnt_full"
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
