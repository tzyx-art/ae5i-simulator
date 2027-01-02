# AE5i 高保真模拟器（ae5i-simulator）

面向春风极核 AE5i 仪表（Linux + Qt）的可分发、可插拔 macOS 高保真模拟器。目标是把「实车仪表」背后的硬件域（霍尔、控制器、电池、温度、ABS/TCS、TPMS、按键/开关、CFCP/MCU 协议桥）都做成独立、可替换的模拟插件，让拿到固件的开发者能在电脑上高保真复现问题、验证 UI 与个性化功能，并持续贡献新的驱动模拟。

> ⚠️ 仅用于研究与开发：不是实车验证。仓库不内置任何固件、内核、initramfs、QEMU framework 或私有工具；使用者需自行提供自己拥有合法使用权的固件 BIN 与运行环境。

## 截图

<p align="center">
  <img src="docs/screenshots/dashboard.png" width="100%" alt="AE5i 模拟器仪表页：固件 1024×600 实时画面、左右手按键面板与运行日志" />
</p>

<p align="center">
  <img src="docs/screenshots/controller.png" width="100%" alt="AE5i 模拟器控制器页：限速/转速/电流/电压参数与实时遥测" />
</p>

## 特性

- **独立 macOS APP / DMG（纯模拟器）**：不内置固件。启动后先点击「选择固件…」载入自己的 GEMINI 固件 BIN，校验通过后才能点击「开机」。开机按钮在不可用时真正禁用，不会出现“灰显但能点”。图标为高亮冰蓝玻璃质感的 2D 踏板车（`scripts/bake_icon.swift` 可重新烘焙）。
- **固件格式校验**：选择固件时立即检查 GEMINI / Gemini_ISP_image 头、声明长度、分区表与分区边界，错误直接弹窗说明原因。
- **纯固件合成 initramfs**：只提取所选 BIN 的 `rootfs.`、`spsdk.`、`spapp.` 分区，与模拟器运行时/平台文件合成，不混入旧基础镜像或旧 qt-ui 应用层；加载 WS 官方固件显示的就是 WS 自己的 UI。
- **可插拔底层硬件插件（ABI v2）**：`libae5i_sim_core.so` 提供线程安全命名信号表、插件配置读取、触发器分发；`LD_PRELOAD` 把 `/dev/cfmoto_cfcp` 等设备路径分发给 DEVICE 插件。带 `manifest.json` 的插件会在 Host 右侧自动生成触发按钮，不需要改 Host 即可扩展固件个性化功能。
- **已实现插件**
  - `cfcp`：纯 MCU/CFCP 协议桥，只把信号表拼成车辆帧，不再自己算油门/电池/温度模型。
  - `hall`：油门转把霍尔电压/百分比、刹车。
  - `controller`：消费霍尔 + 档位开关，计算车速、功率、转速、DC/相电流、扭矩；参数热更新：最高车速/最高转速/相电流上限/母线电流上限/工作电压（Host「控制器」页实时下发，同时限制各档最高速度与输出功率）。默认按 AE5i Pro 公开参数（72V / 1100W 额定 / 1700W 峰值 / 47km/h / 540rpm；25km/h 匀速约 0.4kW、47km/h 约 1.5kW）并用滚阻+风阻+加速惯量物理模型计算功率，不再是“油门% × 档位最大功率”。峰值功率不再写死：由相电流上限 × 最高转速 / 效率与工作电压 × 母线电流上限实时推导（默认 ≈1700W），调大这些参数即可模拟改装控制器突破原厂限速。
  - `battery`：电压/电流/功率、SOC 缓慢积分、内阻压降、温度、续航；参数热更新：化学体系（磷酸铁锂/三元锂/铅酸）、额定电压、容量、初始 SOC、续航、基础温度、内阻（Host「电池」页实时下发）。
  - `thermals`：环境/电机/控制器温度。
  - `abs_tcs`：ABS/TCS 状态与故障开关（来自配置）。
  - `tpms`：胎压/胎温/状态；默认值写在配置文件，不用面板开关。
  - `switches`：档位、模式、远近光、转向灯、双闪、Ready 等开关量。
  - `telemetry`：把信号表周期快照到 `{state_dir}/telemetry.env`，经串口推给 Host。
  - `iphone_notify`：带 `manifest.json` 的触发器（模拟通知/来电/挂断）。固件带 zancsd（v0.26+）时写 `/tmp/ae5i-ancs.events`，由模拟器注入的 `libbt-ipc-ancs-mock.so` 按原厂 ANCS 回调协议喂给 zancsd，再由 zancsd 写 `/media/flash/userdata/zlink/zlink-notify.log` 给 Qt 皮肤弹 toast；旧固件退回直写该通知文件。
  - `wifi_p2p`：模拟手机 Wi-Fi P2P 连接/断开（`connect` / `disconnect`）。原厂 `cfmoto_P2p_server` 要等手机 P2P 连上才会监听 TCP 10086；插件写 `/tmp/sp/wifi-p2p.event`，由只 preload 给 `p2ptoolserver` 服务的 `libae5i_sim_wifi_p2p.so` 在 `cfmoto_P2p_server` 进程里调原厂 `SPWifiEventListenerImpl::onWifiP2pEvent`（事件 8）完成。已监听 10086（自定义固件 v2 p2p server 直接 listen）或未触发时不做任何事，不影响自定义固件刷机链路。
  - `keyinject`：把 Host 串口 `KEY` 命令注入 OEM QKey 事件。
- **纯固件运行（无启动模式切换）**：始终原样运行所选固件并保留原厂 CFCP 行为（`qcfcpsim=1`），固件自身缺陷会自然复现；面板上的按键/油门/刹车/灯光/巡航/档位只是修改物理插件（switches / hall / controller / battery 等）的值，再由 MCU/CFCP 链路回给固件，等价于真实车把与外设输入。
- **Liquid Glass Host UI（macOS 26 系统组件 + 旧系统渐变毛玻璃回退）**：多彩夜景氛围背景 + `NSGlassEffectView` 玻璃卡片；顶部「仪表 / 控制器 / 电池」三个页签：仪表页显示 1024×600 固件实时画面；控制器页左侧 5 个参数滑块（最高车速 25–500 km/h、转速 300–6000 rpm、相/母线电流 5–5000 A、工作电压 36–96 V）+ 右侧 2×4 实时遥测；电池页左侧化学体系/额定电压/容量/SOC/续航/温度/内阻 + 右侧 2×3 实时遥测。
- **左右手按键面板**：左手在上、右手在下。左手：上、下、返回、SET、远光、近光、定速巡航、自定义按键、喇叭、左转向灯、右转向灯、双闪、左刹车，以及「按住 10 秒：下 + SET（10086）」物理组合键按钮（鼠标按住期间保持，先按下再按住 SET，松手或窗口失焦自动松开；SET 按住满 10s 时补发一次 OTA 键 `0x1100232` 模拟原厂 MCU 的组合翻译，2.5s 后再自动发 `wifi_p2p.connect` 模拟手机 P2P 连接 → 原厂固件 10086 监听；自定义固件 5s 即触发自己的救砖组合）；右手：升档、降档、启动（解除 P 档）、右刹车、油门转把滑块（霍尔→控制器→MCU→仪表）。档位 A → 经济 → 街道 → 运动；长按降档 2.5 秒进入倒车 R，松手恢复原档位。转向灯/双闪/远近光点击立即下发（无 80ms 合并延迟）；窗口空白区域仍可拖动，但按钮、滑块、页签、红绿灯等控件声明 `mouseDownCanMoveWindow = false`，不会再被窗口拖动抢走点击或与油门滑块冲突。底部「运行日志」是可滚动视图，鼠标滚轮可查看最近 500 行历史；滚到底部时自动跟随新日志，向上翻阅时不会被打断。
- **本地调试接口（供 AI 排查日志）**：Host 启动后自动监听 `127.0.0.1:19353`（可用 `AE5I_DEBUG_PORT` 指定，端口写入 `/tmp/ae5i-debug.port`），提供只读日志/状态/截图和物理输入注入；同时附带零依赖 MCP stdio 桥 `scripts/ae5i-debug-mcp.py`。配套的 Agent 排查手册见 [docs/AGENT_DEBUG_GUIDE.md](docs/AGENT_DEBUG_GUIDE.md)。
- **无注入 SSH**：模拟器不再内置/启动 dropbear，也不需要 SSH 私钥。按键/车辆输入/触发器/遥测走 QEMU 串口 2（`/dev/ttyAMA2` ↔ `/tmp/ae5i-ser2.sock`）。22 端口完全由所加载固件的用户态决定：固件自带 sshd 才会暴露（Host 仍保留 `127.0.0.1:2222→22` 转发）。
- **状态栏实时监听端口**：界面右上状态栏（「平台：AE5i · 完全仿真 · 监听 …」）实时显示当前固件正在监听的 TCP 端口（10950 / 10086 / 18080 / 22 等），由 guest init 每 500ms 扫描 `/proc/net/tcp{,6}` 经串口上报，端口打开或关闭后约 1 秒内同步刷新；无监听显示「无」。可经 `/state` 的 `listenPorts` / `modeText` 查询。
- **Host 性能**：仪表画面走 QEMU VNC(RFB) 增量脏矩形通道（`VNCFrameClient`），不再每帧调用 HMP `screendump` 写 1.8MB PPM 抢 QEMU BQL；VNC 帧传输约 35–40ms，点击到仪表出现实际视觉变化实测约 0.3–0.5s（含 guest 插件采样、15ms/帧的模拟 MCU 投递和单核固件渲染）。按钮/滑块全部为非阻塞鼠标事件，按住刹车/拖动油门不会停住主线程与画面刷新；油门松手后按 30%/s 缓慢回零，定速巡航由控制器插件保持目标车速，刹车按下立即触发、失焦自动松开。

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
├── platform/                      # 平台运行支撑文件（busybox/ipcshim/etc/ae5i-sim/*.conf）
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
2. 点击「开机」；首帧出现后，在右侧面板用鼠标操作按键、换挡、拖油门/刹车/灯光。
4. 顶部切到「控制器」可实时调整限速/转速/相电流/母线电流/工作电压，并观察油门 → 控制器 → 电池 → MCU 遥测；切到「电池」可调整化学体系/电压/容量/SOC/续航/温度/内阻；「插件触发器」里可点固件专属功能的 manifest 按钮。

> 调试环境变量：`AE5I_FIRMWARE_BIN=/path/x.BIN AE5I_AUTOSTART=1 .../AE5iViewer`；`AE5I_SELFTEST=1` 运行内置自测（会等待串口控制就绪与首帧）；`AE5I_UITEST=1` 用合成鼠标事件驱动真实按钮/滑块，验证解 P、油门回零、定速巡航保持、刹车即时触发/失焦取消及 VNC 刷新延迟；`AE5I_START_TAB=controller|battery` 可直接打开控制器/电池页；`AE5I_SELFTEST_CFG=1` 会在自测中验证控制器/电池参数热更新链路。

### 4. AI / 脚本排查调试接口

模拟器运行时 Host 会在本机回环地址启动 HTTP 调试接口（默认 `127.0.0.1:19353`，实际端口见 `/tmp/ae5i-debug.port`）：

```bash
P=$(cat /tmp/ae5i-debug.port)
curl -s http://127.0.0.1:$P/state                         # QEMU/串口/VNC、物理输入 state、遥测、配置
curl -s "http://127.0.0.1:$P/logs?source=all&lines=200"   # host / console(guest 串口) / qemu 三路日志
curl -s "http://127.0.0.1:$P/logs?source=console&grep=cfcp"
curl -s -o /tmp/shot.png http://127.0.0.1:$P/screenshot.png
curl -s -X POST -H 'Content-Type: application/json' \
  -d '{"action":"turn_left"}' http://127.0.0.1:$P/input   # 也可 {"state":{"throttle":"60","turn_left":"1"}}
```

端口只绑定 `127.0.0.1`，不暴露到局域网；日志也可直接看 `/tmp/ae5i-host.log`、`/tmp/ae5i-console.log`、`/tmp/ae5i-qemu.log`。

MCP 客户端（Claude Desktop / 其他支持 stdio MCP 的客户端）可直接挂载：

```json
{
  "mcpServers": {
    "ae5i-simulator": {
      "command": "python3",
      "args": ["/Users/liruixin/IdeaProjects/ae5i-simulator/scripts/ae5i-debug-mcp.py"],
      "env": { "AE5I_DEBUG_URL": "http://127.0.0.1:19353" }
    }
  }
}
```

MCP 工具：`sim_status`、`sim_state`、`sim_telemetry`、`sim_logs(source, lines, grep)`、`sim_screenshot`、`sim_input(action/state)`。AI 可以先拉日志与状态，再用 `sim_input` 复现故障、用 `sim_screenshot` 对照仪表画面。

更多细节见 [docs/building.md](docs/building.md)。

## 文档

- [Agent 调试指南](docs/AGENT_DEBUG_GUIDE.md)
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
