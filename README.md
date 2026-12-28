# AE5i 高保真模拟器（ae5i-simulator）

面向春风极核 AE5i 仪表（Linux + Qt）的可分发、可插拔 macOS 高保真模拟器。目标是把「实车仪表」的驱动层、车辆总线和输入设备做成可替换的模拟插件，让任何拿到固件的开发者都能在电脑上复现问题、验证 UI 与刷写链路，并持续贡献新的驱动模拟。

> ⚠️ 仅用于研究与开发：不是实车验证。仓库不内置任何固件、内核、initramfs、QEMU framework 或私有工具；使用者需自行提供自己拥有合法使用权的固件 BIN 与运行环境。

## 特性

- **独立 macOS APP / DMG**：纯模拟器，不内置固件；启动后必须先载入用户自己的 GEMINI 固件 BIN 才能点击「开机」。图标来自 zlink-ui 的 2D 冰蓝车。
- **纯固件合成 initramfs**：加载任意固件 BIN 时，只提取该 BIN 的 `rootfs.`、`spsdk.`、`spapp.` 分区并合成 initramfs，不混入旧 qt-ui/旧基础镜像的应用层，因此加载 WS 官方固件会显示 WS 自己的 UI。
- **可插拔 guest 插件框架**：`libae5i_sim_core.so` 通过 `LD_PRELOAD` 拦截 libc 文件/ioctl 访问，按设备路径把 `/dev/cfmoto_cfcp` 等设备分发给独立插件，插件可动态增删。
- **已实现插件**
  - `cfcp`：整车 CAN/CFCP 驱动模拟，真实帧格式、油门/刹车一阶动力学，支持故障复现（原厂二次 open 毒 fd）与兼容交互模式。
  - `keyinject`：把 Host 的鼠标点击/长按注入 OEM QKey 事件，驱动原厂 Qt 按键链路。
  - `example_sensor`：模板 DEVICE 插件，演示如何新增设备。
- **两种启动模式**
  1. `真实固件（原样运行，含固件自身缺陷）`：按原厂二次 open 毒 fd 行为运行，固件自身 CFCP 缺陷会自然复现。
  2. `假数据（模拟底层硬件数据）`：启用兼容 CFCP；油门 / 刹车 / 灯光 / 档位 / 电量 / 续航由面板操作写入 `/tmp/sp/cfcp_state`，经 CFCP 插件模拟控制器与 MCU 上报给固件。
- **高保真 Host 界面**：1024×600 仪表实时画面；左侧面板按「左手在上、右手在下」排版全部实体按键（上/下/返回/SET、远近光、定速巡航、自定义、喇叭、转向灯、双闪、左刹车；升档/降档/启动、右刹车、油门转把滑块）；档位按 A → 经济 → 街道 → 运动，长按降档 2.5 秒进入倒车 R、松手恢复；另有电量/续航、灯光、截屏与自测。
- **调试链路**：guest 内 `/tmp/sp` 状态文件和日志通过 SSH（端口 2222）可读，方便自动化验证。

## 仓库结构

```
ae5i-simulator/
├── guest/                     # ARM 侧（跑在仪表 Linux 里）
│   ├── include/ae5i_sim_plugin.h   # 插件 ABI v1
│   ├── core/ae5i_sim_core.c        # 插件宿主/设备分发核心
│   ├── plugins/cfcp/               # CFCP 设备插件
│   ├── plugins/keyinject/          # 按键注入服务插件
│   ├── examples/example_sensor.c   # 插件模板
│   ├── init/init.c                 # 裁剪版模拟器 init（开机动画/服务/SSH/调试）
│   └── Makefile
├── host/AE5iViewer/           # macOS SwiftPM 应用（UI/QEMU/固件解包/自测）
│   └── Sources/AE5iViewer/{Core,UI,Firmware,App}
├── host/tools/qemu_launcher.c # dlopen QEMU framework 的小启动器
├── platform/                  # 平台运行支撑文件（由使用者自备合法副本，见 docs/building.md）
├── assets/icon/               # 2D 冰蓝车 APP/DMG 图标
├── scripts/                   # 编译 guest、生成图标、打包 DMG
├── configs/                   # 本地构建配置示例
├── docs/                      # 架构、插件 API、构建文档
├── build/                     # 构建输出（不入库）
├── dist/                      # APP/DMG 输出（不入库）
└── external/                  # 使用者自备的内核/工具（不入库）
```

## 快速开始

### 1. 准备外部依赖

仓库不包含受版权保护或体积过大的文件。需要：

- macOS 12+、Xcode 命令行工具（`swift`、`clang`、`codesign`、`hdiutil`）
- `/Applications/UTM.app`（只借用其 `Contents/Frameworks` 里的 QEMU framework）
- Homebrew `unsquashfs`（`brew install squashfs`）
- 调试用 SSH 私钥 `~/.ssh/ae5i_qemu_ed25519`（或 `SSH_KEY` 覆盖）
- `VM_DIR` 目录：`zImage`、`vexpress-v2p-ca9.dtb`（可从自己的 AE5i 内核/模拟器环境提取）
- 编译 guest 二选一：Docker 容器 `zlink-build`（含 `arm-linux-gnueabihf-gcc-12`），或本机 ARM 交叉工具链 + 目标 sysroot

### 2. 一条命令构建 DMG

```bash
export VM_DIR=/path/to/vm        # 含 zImage 与 vexpress-v2p-ca9.dtb
./scripts/package_dmg.sh
```

产物在 `dist/AE5i 模拟器.app` 与 `dist/AE5i-Simulator-macOS-arm64.dmg`。DMG 不含任何固件 BIN。

### 3. 使用

1. 打开「AE5i 模拟器」。
2. 点击「选择 BIN…」载入自己的 GEMINI 固件 BIN（解包并合成 initramfs）。
3. 选择启动模式（真实固件 / 假数据）。
4. 点击「开机」；首帧出现后即可在右侧面板用鼠标点击按键、换挡、拖油门/刹车。

> 调试环境变量：`AE5I_FIRMWARE_BIN=/path/x.BIN AE5I_AUTOSTART=1 AE5I_BOOT_MODE=2 ./AE5i\ 模拟器.app/Contents/MacOS/AE5iViewer`；`AE5I_SELFTEST=1` 可运行内置自动化自测。

更多细节见 [docs/building.md](docs/building.md)。

## 文档

- [架构说明](docs/architecture.md)
- [驱动插件 API](docs/driver-plugin-api.md)
- [构建与打包](docs/building.md)

## 开发新驱动插件

复制 `guest/examples/example_sensor.c`，编写 `ae5i_device_ops_t`，用 `AE5I_SIM_PLUGIN_DEFINE` 导出插件结构，放到 `guest/plugins/<name>/` 并在 `guest/Makefile` 增加一个目标即可。运行时可通过 `AE5I_SIM_DISABLE=id1,id2` 关闭插件、用 `AE5I_SIM_PLUGIN_DIR` 指定目录。详见 [docs/driver-plugin-api.md](docs/driver-plugin-api.md)。

## 许可

MIT，见 [LICENSE](LICENSE)。使用本仓库前请确认你对所加载的固件与系统镜像拥有合法使用权。
