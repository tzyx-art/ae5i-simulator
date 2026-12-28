# AE5i 高保真模拟器（ae5i-simulator）

面向春风极核 AE5i 仪表（Linux + Qt）的可分发、可插拔的 macOS 高保真模拟器。目标是把「实车仪表」的驱动层、车辆总线和输入设备做成可替换的模拟插件，让任何拿到固件的开发者都能在电脑上复现问题、验证 UI 与刷写链路，并持续贡献新的驱动模拟。

> ⚠️ 仅用于研究与开发：不是实车验证。专有固件、内核、initramfs、QEMU framework 和 SSH 私钥不随仓库分发，需要使用者从自己拥有权利的副本中提供。

## 特性

- **独立 macOS APP / DMG**：不依赖 UTM 界面，双击选择固件 BIN 即可开机；直接基于 UTM 的 QEMU arm 框架运行，可脱离开发环境分发。
- **可插拔 guest 插件框架**：`libae5i_sim_core.so` 通过 `LD_PRELOAD` 拦截 libc 文件/ioctl 访问，按设备路径把 `/dev/cfmoto_cfcp` 等设备分发给独立插件，插件可动态增删。
- **已实现插件**
  - `cfcp`：整车 CAN/CFCP 驱动模拟，真实帧格式、油门/刹车 一阶动力学、故障复现（oops/兼容/关闭）三种模式。
  - `keyinject`：把 Host 的鼠标点击/长按注入 OEM QKey 事件，驱动原厂 Qt 按键链路。
  - `example_sensor`：模板 DEVICE 插件，演示如何新增设备。
- **高保真 Host 界面**：仪表画面实时显示，右侧带高对比彩色按键面板、档位 +/−（A→经济→街道→运动，长按减号切 R、松手恢复）、油门转把滑块、刹车、灯光、快捷场景、截屏与自测。
- **固件 BIN 加载**：支持把 GEMINI 整包里的应用层 `squashfs` 叠加到 initramfs（只覆盖 app 层，不动内核/其它分区）。
- **工作状态数据**：`/tmp/sp` 下的状态文件与日志通过 SSH（端口 2222）可读，方便自动化验证。

## 仓库结构

```
ae5i-simulator/
├── guest/                     # ARM 侧（跑在仪表 Linux 里）
│   ├── include/ae5i_sim_plugin.h   # 插件 ABI v1
│   ├── core/ae5i_sim_core.c        # 插件宿主/设备分发核心
│   ├── plugins/cfcp/               # CFCP 设备插件
│   ├── plugins/keyinject/          # 按键注入服务插件
│   ├── examples/example_sensor.c   # 插件模板
│   ├── init/init.c                 # 裁剪版模拟器 init
│   └── Makefile
├── host/AE5iViewer/           # macOS SwiftPM 应用（UI/QEMU/固件覆盖/自测）
│   └── Sources/AE5iViewer/{Core,UI,Firmware,App}
├── host/tools/qemu_launcher.c # dlopen QEMU framework 的小启动器
├── scripts/                   # 编译、覆盖 initramfs、打包 DMG
├── configs/                   # 本地构建配置示例
├── docs/                      # 架构、插件 API、构建文档
├── build/                     # 构建输出（不入库）
├── dist/                      # APP/DMG 输出（不入库）
└── external/                  # 使用者自备的内核/initramfs/工具（不入库）
```

## 快速开始

### 1. 准备外部依赖

仓库不包含受版权保护或体积过大的文件。在 `external/` 自备：

```text
external/
├── initramfs.cpio        # 已包含目标固件 userspace 的 initramfs 基准
└── vm/
    ├── zImage
    ├── vexpress-v2p-ca9.dtb
    └── bootanim_preview/frame_*.png
```

另外需要：

- macOS 12+、Xcode 命令行工具（`swift`、`clang`、`codesign`、`hdiutil`）
- `/Applications/UTM.app`（只借用其 `Contents/Frameworks` 里的 QEMU framework）
- Homebrew `unsquashfs`（`brew install squashfs`）
- 调试用 SSH 私钥 `~/.ssh/ae5i_qemu_ed25519`（或 `SSH_KEY` 覆盖）
- 编译 guest 二选一：Docker 容器 `zlink-build`（含 `arm-linux-gnueabihf-gcc-12`），或本机 ARM 交叉工具链 + 目标 sysroot

### 2. 一条命令构建 DMG

```bash
export BASE_INITRAMFS="$PWD/external/initramfs.cpio"
export VM_DIR="$PWD/external/vm"
./scripts/package_dmg.sh
```

产物在 `dist/AE5i 模拟器.app` 与 `dist/AE5i-Simulator-macOS-arm64.dmg`。

### 3. 开发模式运行（不打包）

```bash
./scripts/build_guest.sh
python3 scripts/overlay_initramfs.py \
  --base "$BASE_INITRAMFS" --root build/guest/rootfs --out build/initramfs.cpio
mkdir -p build/vm/bootanim_preview
cp "$VM_DIR/zImage" "$VM_DIR/vexpress-v2p-ca9.dtb" build/vm/
cp build/initramfs.cpio build/vm/initramfs.cpio
cp "$VM_DIR"/bootanim_preview/*.png build/vm/bootanim_preview/ 2>/dev/null || true
clang -O2 -o build/tools/QEMULauncher host/tools/qemu_launcher.c
swift build --package-path host/AE5iViewer -c release

AE5I_SIM_VM_DIR="$PWD/build/vm" \
AE5I_SIM_QEMU_LAUNCHER="$PWD/build/tools/QEMULauncher" \
host/AE5iViewer/.build/release/AE5iViewer
```

更多细节见 [docs/building.md](docs/building.md)。

## 文档

- [架构说明](docs/architecture.md)
- [驱动插件 API](docs/driver-plugin-api.md)
- [构建与打包](docs/building.md)

## 开发新驱动插件

复制 `guest/examples/example_sensor.c`，编写 `ae5i_device_ops_t`，用 `AE5I_SIM_PLUGIN_DEFINE` 导出插件结构，放到 `guest/plugins/<name>/` 并在 `guest/Makefile` 增加一个目标即可。运行时可通过 `AE5I_SIM_DISABLE=id1,id2` 关闭插件、用 `AE5I_SIM_PLUGIN_DIR` 指定目录。详见 [docs/driver-plugin-api.md](docs/driver-plugin-api.md)。

## 许可

MIT，见 [LICENSE](LICENSE)。使用本仓库前请确认你对所加载的固件与系统镜像拥有合法使用权。
