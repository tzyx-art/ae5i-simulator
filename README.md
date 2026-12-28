# AE5i 高保真模拟器（ae5i-simulator）

面向春风极核 AE5i 仪表（Linux + Qt）的可分发、可插拔 macOS 高保真模拟器。目标是把「实车仪表」背后的硬件域（霍尔、控制器、电池、温度、ABS/TCS、TPMS、按键/开关、CFCP/MCU 协议桥）都做成独立、可替换的模拟插件，让拿到固件的开发者能在电脑上高保真复现问题、验证 UI 与个性化功能，并持续贡献新的驱动模拟。

> ⚠️ 仅用于研究与开发：不是实车验证。仓库不内置任何固件、内核、initramfs、QEMU framework 或私有工具；使用者需自行提供自己拥有合法使用权的固件 BIN 与运行环境。

## 特性

- **独立 macOS APP / DMG（纯模拟器）**：不内置固件。启动后先点击「选择固件…」载入自己的 GEMINI 固件 BIN，校验通过后才能点击「开机」。开机按钮在不可用时真正禁用，不会出现“灰显但能点”。图标为 2D 冰蓝车。
- **固件格式校验**：选择固件时立即检查 GEMINI / Gemini_ISP_image 头、声明长度、分区表与分区边界，错误直接弹窗说明原因。
- **纯固件合成 initramfs**：只提取所选 BIN 的 `rootfs.`、`spsdk.`、`spapp.` 分区，与模拟器运行时/平台文件合成，不混入旧基础镜像或旧 qt-ui 应用层；加载 WS 官方固件显示的就是 WS 自己的 UI。
- **可插拔底层硬件插件（ABI v2）**：`libae5i_sim_core.so` 提供线程安全命名信号表、插件配置读取、触发器分发；`LD_PRELOAD` 把 `/dev/cfmoto_cfcp` 等设备路径分发给 DEVICE 插件。带 `manifest.json` 的插件会在 Host 右侧自动生成触发按钮，不需要改 Host 即可扩展固件个性化功能。
- **已实现插件**
  - `cfcp`：纯 MCU/CFCP 协议桥，只把信号表拼成车辆帧，不再自己算油门/电池/温度模型。
  - `hall`：油门转把霍尔电压/百分比、刹车。
  - `controller`：消费霍尔 + 档位开关，计算车速、功率、转速、DC/相电流、扭矩（档位限速：A 12km/h·600W、E 30·2500W、D 55·5000W、S 95·12000W、R 7·500W、P 0）。
  - `battery`：电压/电流/功率、SOC 缓慢积分、内阻压降、温度、续航。
  - `thermals`：环境/电机/控制器温度。
  - `abs_tcs`：ABS/TCS 状态与故障开关（来自配置）。
  - `tpms`：胎压/胎温/状态；默认值写在配置文件，不用面板开关。
  - `switches`：档位、模式、远近光、转向灯、双闪、Ready 等开关量。
  - `telemetry`：把信号表周期快照到 `{state_dir}/telemetry.env`，经串口推给 Host。
  - `iphone_notify`：带 `manifest.json` 的触发器范例（模拟通知/来电/挂断），演示固件专属功能如何靠 manifest 动态露出按钮。
  - `keyinject`：把 Host 串口 `KEY` 命令注入 OEM QKey 事件。
- **两种启动模式**
  1. `真实固件（原样运行，含固件自身缺陷）`：保留原厂 CFCP 二次 open 毒 fd 行为，固件自身缺陷自然复现（qt-ui 测试包会卡死）。
  2. `假数据（模拟底层硬件数据）`：CFCP 兼容交互模式，由用户在面板上的油门/刹车/灯光/档位操作驱动独立硬件插件，再经 MCU/CFCP 链路回给固件。
- **Liquid Glass Host UI（macOS 26 系统组件）**：深色氛围背景 + `NSGlassEffectView` 玻璃卡片；顶部「仪表 / 控制器 · VCU」页签；仪表页 1024×600 实时画面；控制器页 12 张玻璃卡实时展示车速/功率/电池电压/母线电流/转速/相电流/扭矩/油门刹车/SOC/续航/温度/ABS/TCS/胎压/通知。
- **左右手按键面板**：左手在上、右手在下。左手：上、下、返回、SET、远光、近光、定速巡航、自定义按键、喇叭、左转向灯、右转向灯、双闪、左刹车；右手：升档、降档、启动（解除 P 档）、右刹车、油门转把滑块（霍尔→控制器→MCU→仪表）。档位 A → 经济 → 街道 → 运动；长按降档 2.5 秒进入倒车 R，松手恢复原档位。
- **无注入 SSH**：模拟器不再内置/启动 dropbear，也不需要 SSH 私钥。按键/车辆输入/触发器/遥测走 QEMU 串口 2（`/dev/ttyAMA2` ↔ `/tmp/ae5i-ser2.sock`）。22 端口完全由所加载固件的用户态决定：固件自带 sshd 才会暴露（Host 仍保留 `127.0.0.1:2222→22` 转发）。
- **Host 性能**：仪表页按 ~30fps 抓帧；切到 VCU 页或窗口不可见/最小化时停止抓帧；VCU 卡片只在数值变化时更新 label。

## 仓库结构

```
ae5i-simulator/
├── guest/                         # ARM 侧（跑在仪表 Linux 里）
│   ├── include/ae5i_sim_plugin.h  # 插件 ABI v2（信号表/配置/触发器）
│   ├── include/sim_common.h       # raw syscall 读 controls/config/日志小工具
│   ├── core/ae5i_sim_core.c       # 插件宿主/信号表/配置/触发线程/设备分发
│   ├── plugins/<id>/              # cfcp, hall, controller, battery, thermals,
│   │                              # abs_tcs, tpms, switches, telemetry,
│   │                              # keyinject, iphone_notify (含 manifest.json)
│   ├── examples/example_sensor.c  # DEVICE 插件模板（ABI v2）
│   ├── init/init.c                # 裁剪版模拟器 init（开机动画/服务/ttyAMA2 simctl）
│   └── Makefile                   # PLUGINS 列表自动构建 + 拷贝 manifest
├── host/AE5iViewer/               # macOS SwiftPM 应用
│   └── Sources/AE5iViewer/{Core,UI,Firmware,App}
├── host/tools/qemu_launcher.c     # dlopen QEMU framework 的小启动器
├── platform/                      # 平台运行支撑文件（busybox/fakeprop/ipcshim/
│                                  # etc/__properties__.bin / etc/ae5i-sim/*.conf）
├── assets/icon/                   # 2D 冰蓝车 APP/DMG 图标
├── scripts/                       # 编译 guest、打包 DMG
├── docs/                          # 架构、插件 API、构建文档
├── build/ dist/ external/         # 构建输出 / 分发产物 / 使用者自备内核
```

## 快速开始

### 1. 准备外部依赖

- macOS 12+（推荐 macOS 26 以获得 Liquid Glass 效果）、Xcode 命令行工具
- `/Applications/UTM.app`（只借用其 `Contents/Frameworks` 里的 QEMU framework）
- Homebrew `unsquashfs`（`brew install squashfs`）
- `VM_DIR` 目录：`zImage`、`vexpress-v2p-ca9.dtb`
- 编译 guest 二选一：Docker 容器 `zlink-build`（含 `arm-linux-gnueabihf-gcc-12`），或本机 ARM 交叉工具链 + 目标 sysroot
- 不再需要 SSH 私钥

### 2. 一条命令构建 DMG

```bash
export VM_DIR=/path/to/vm        # 含 zImage 与 vexpress-v2p-ca9.dtb
./scripts/package_dmg.sh
```

产物在 `dist/AE5i 模拟器.app` 与 `dist/AE5i-Simulator-macOS-arm64.dmg`。DMG 不含任何固件 BIN，也不含模拟器注入的 SSH。

### 3. 使用

1. 打开「AE5i 模拟器」，点击「选择固件…」选择 GEMINI BIN（立即校验并合成 initramfs）。
2. 选择启动模式（真实固件 / 假数据）。
3. 点击「开机」；首帧出现后，在右侧面板用鼠标操作按键、换挡、拖油门/刹车/灯光。
4. 顶部切到「控制器 · VCU」查看推动油门后的底层硬件遥测；「插件触发器」里可点固件专属功能的 manifest 按钮。

> 调试环境变量：`AE5I_FIRMWARE_BIN=/path/x.BIN AE5I_AUTOSTART=1 AE5I_BOOT_MODE=2 .../AE5iViewer`；`AE5I_SELFTEST=1` 运行内置自测（会等待串口控制就绪与首帧）；`AE5I_START_TAB=vcu` 可直接打开控制器页。

更多细节见 [docs/building.md](docs/building.md)。

## 文档

- [架构说明](docs/architecture.md)
- [驱动插件 API（ABI v2）](docs/driver-plugin-api.md)
- [构建与打包](docs/building.md)

## 扩展硬件插件与个性化触发器

- 新硬件域：复制参考插件写法，在 `guest/plugins/<id>/` 新建 `*_plugin.c`，用 `host->signal_set()` 发布信号、`host->config_get_double()` 读默认值；在 `guest/Makefile` 的 `PLUGINS` 增加 id 即可自动编译并打入 rootfs。
- 固件个性化功能（通知/CarPlay 等）：提供插件实现 `on_trigger` 与 `manifest.json`，Host 会自动为每个 trigger 生成按钮；插件负责把事件翻译成目标固件的私有接口（Binder/AIDL/本地服务/socket/文件信号等）。
- 可插拔配置：默认值放 `platform/etc/ae5i-sim/<id>.conf`；运行时覆盖可放 `{state_dir}/config/<id>.conf`。
- 禁用/替换插件：`AE5I_SIM_DISABLE=id1,id2`、`AE5I_SIM_PLUGIN_DIR=/tmp/my-plugins`。

详见 [docs/driver-plugin-api.md](docs/driver-plugin-api.md)。

## 许可

MIT，见 [LICENSE](LICENSE)。使用本仓库前请确认你对所加载的固件与系统镜像拥有合法使用权。
