# 架构说明

## 1. 总览（高保真 + 通用 + 可插拔）

```
┌──────────────────────────── macOS Host（Swift / AppKit / Liquid Glass）──────────────────────────┐
│  AppDelegate/Boot/Input/Runtime/UI                                                              │
│  FirmwareOverlayBuilder：GEMINI 校验 + 从用户 BIN 解包 rootfs./spsdk./spapp. + 叠加 runtime/platform │
│  QEMUController：启动 qemu-arm-softmmu（-M vexpress-a9, -display none, 3 个串口）                  │
│  SimControlClient：连接 /tmp/ae5i-ser2.sock，发送 CTRL / KEY / TRIGGER，接收 TELEMETRY           │
│  TriggerManifest：读取 sim-runtime/triggers/*.json，动态生成右侧触发器按钮                        │
│  VcuDashboardView：12 张玻璃卡展示 telemetry 信号                                                │
└───────────────────────────────┬────────────────────────────────────────────────────────────────┘
             QEMU 串口 2（/dev/ttyAMA2 ↔ /tmp/ae5i-ser2.sock）
┌───────────────────────────────┴──────────── guest（ARM Linux，所选固件）──────────────────────────┐
│  裁剪版 init                                                                                    │
│   · 开机动画 / bootlogo / 拉起固件服务 / Launcher（原厂应用层完全来自用户 BIN）                   │
│   · spawn_simctl：独占 ttyAMA2，接收 CTRL/KEY/TRIGGER 原子写 /tmp/sp/{controls,ae5.key,trigger}   │
│     推送 TELEMETRY（限速 ≥400ms/条，因为 115200 串口约 11KB/s）                                    │
│  libae5i_sim_core.so（LD_PRELOAD 进 Launcher）                                                  │
│   · 插件加载（ABI v2）/ DEVICE 路径拦截分发                                                      │
│   · 线程安全命名信号表（192 项）                                                                │
│   · 插件配置读取：{state_dir}/config/<id>.conf → /etc/ae5i-sim/<id>.conf                       │
│   · trigger_dispatch_thread：轮询 /tmp/sp/trigger → 调插件 on_trigger                            │
│  硬件域插件（只模拟真实硬件，不替代固件应用层）：                                                │
│   switches · hall · controller · battery · thermals · abs_tcs · tpms · telemetry · iphone_notify │
│  协议桥插件：cfcp（把信号表拼成 PROP_VEHICLE_INFO / 指示灯 / 电池 / ODO 帧）                       │
│  输入注入：keyinject（把 ae5.key 注入固件 OEM QKey）                                             │
└─────────────────────────────────────────────────────────────────────────────────────────────────┘
```

**不注入 SSH**：模拟器不再内置 dropbear、不生成 `authorized_keys`、不需要 `sim_ed25519`。`ttyAMA2` 由 init 独占用于 simctl（调试 shell 仍在 `ttyAMA1`）。

**22 端口归属**：QEMU 只提供 lan9118 网卡与 `hostfwd tcp:127.0.0.1:2222-:22`。如果所加载固件用户态自带 sshd，则 2222 可连；否则端口不存在。这属于固件行为，不是模拟器能力。

## 2. 数据链路

### 2.1 用户输入 → 固件
- 面板按键：`KEY seq key mode hold` → simctl 原子写 `/tmp/sp/ae5.key` → `keyinject` 注入 OEM QKey。
- 物理输入（档位/灯光/刹车/油门百分比/Ready）：`CTRL throttle=.. brake=.. gear=.. drive_mode=.. ...` → `/tmp/sp/controls`。
- 触发器：`TRIGGER seq <plugin> <trigger> [arg...]` → `/tmp/sp/trigger` → core 调 `plugin->on_trigger`。
- 固件设备访问：Launcher 打开 `/dev/cfmoto_cfcp` → 核心按设备路径分发给 `cfcp` 插件；`cfcp` 从信号表取 `switch.* / hall.* / ctrl.* / battery.* / sensor.* / chassis.* / tpms.*` 拼帧。

### 2.2 硬件模型（由用户操作驱动，假数据来自插件）
```
switches ─┐
hall ─────┼→ controller ─→ ctrl.speed_kph/power_w/rpm/dc_current_a/phase_current_a/torque_nm
          ├→ battery ────→ battery.soc_pct/voltage_v/current_a/power_w/temp_c/range_km
          ├→ thermals ───→ sensor.ambient_c/motor_c/controller_c
          ├→ abs_tcs ────→ chassis.abs_* / tcs_*
          └→ tpms ───────→ tpms.front_kpa/rear_kpa/front_c/rear_c/status
telemetry：每 200ms 将信号表写 /tmp/sp/telemetry.env；init simctl 变化且 ≥400ms 才发给 Host
```
- P 档（gear=0）时控制器油门切断；启动解除 P 后进入街道 D（gear=2）。
- 档位顺序 A(4)→经济(1)→街道(2)→运动(3)；长按降档 2.5s 进入临时倒车 R(5)，松手恢复。
- 配置默认值：`platform/etc/ae5i-sim/{battery,thermals,abs_tcs,tpms,hall,controller}.conf`；运行时覆盖目录 `{state_dir}/config/<plugin>.conf`（即 `/tmp/sp/config/`）。TPMS/温度等传感器没有面板开关，改默认值请改配置。

### 2.3 遥测 → Host
- TTY 线路速率 115200 bps ≈ 11KB/s；全量 49 项信号一行约 1.3KB。init 将推送限制为最多 2.5Hz，避免队列积压导致遥测延迟数秒并挤占控制命令。
- Host `SimControlClient` 解析 `TELEMETRY k=v ...` 后回主线程更新 `telemetry` 与 `vcuView`；`VcuDashboardView` 只在数值变化时更新 label。

## 3. 插件运行时与信号表（ABI v2）

- 入口符号：`ae5i_sim_plugin_v2`（`AE5I_SIM_PLUGIN_DEFINE` 宏导出）；`AE5I_SIM_PLUGIN_ABI_VERSION = 2`。
- 插件 kind：DEVICE（路径拦截）与 SERVICE（后台模型/桥接）。
- 进程内全局信号表：`host->signal_set/get/has/count/name/value`，上限 192 项，互斥锁保护。`libae5i_sim_core.so` 通过 `LD_PRELOAD` 注入 Launcher 进程，所有插件（模型、协议桥、输入注入）都在该进程内加载并共享同一信号表；init 不加载 core，只负责开机、拉服务与 `ttyAMA2` simctl。
- 进程间通路：Host `CTRL` 命令写 `/tmp/sp/controls`，`switches` / `hall` 插件读取后更新信号；`telemetry` 插件把信号表写 `/tmp/sp/telemetry.env`，init 的 simctl 读取并推回 Host。这样在固件启动早期或 Host 未连接时，模型与 CFCP 仍能独立运行。
- 触发器分发：core 的 `trigger_dispatch_thread` 每 50ms 轮询 `{state_dir}/trigger`，解析 `seq plugin trigger arg`，按 seq 去重后调用插件 `on_trigger(trigger, arg)`。
- 插件 manifest：`guest/plugins/<id>/manifest.json` 构建时复制到 `rootfs/triggers/<id>.json`，打包到 App 的 `Resources/sim-runtime/triggers/`，Host 启动时动态加载成按钮。

## 4. init 流程（裁剪版）

1. mount proc/sys/dev/pts，建立 binderfs、`/dev/__properties__`，补齐 `/etc/machine-id` 等。
2. 准备 `/tmp/sp` 状态目录；启动开机动画/bootlogo（来自固件资源）。
3. 启动原厂 servicemanager/resourcemanager/pfc_server/vs_server 与 Launcher（来自用户 BIN 的 rootfs/spsdk/spapp）。
4. `spawn_simctl()` 独占 `/dev/ttyAMA2`：raw + 非阻塞，逐行处理 `CTRL/KEY/TRIGGER/PING`，每 100ms 检查遥测快照并按 ≥400ms 限速推送 `TELEMETRY`。
5. 调试串口 `/dev/ttyAMA1` 保留调试 shell；不再启动 dropbear，不再处理 `qssh=` 参数。

## 5. 固件合成与校验

- `FirmwareOverlayBuilder.inspect` 校验：文件头 `GEMINI`、偏移 `0x400` 处 `Gemini_ISP_image`、`0x06` 处声明长度 == 实际大小、`0xc80..0x1600` 分区表每项 `payloadOffset+length` 不越界。
- 校验通过后才解包 `rootfs.`、`spsdk.`、`spapp.`；`unsquashfs` 产物按 `rootfs → spsdk → spapp` 覆盖顺序合成 newc CPIO，并叠加：
  - 模拟器运行时：`init`、`libae5i_sim_core.so`、全部插件 `.so`、`triggers/*.json`（`build/guest/rootfs`）
  - 平台文件：`platform/`（busybox、fakeprop、ipcshim、`etc/__properties__.bin`、`etc/ae5i-sim/*.conf`）
- 不内置任何应用层；加载哪个 BIN 就运行哪个 BIN 自己的 Launcher/UI/库。

## 6. Host 代码结构

- `Core/Constants.swift`：窗口 1480×900，仪表画面 `(16,176,1024,600)`，侧栏 `(1056,16,408,872)`。
- `Core/SimPaths.swift`：资源/VM/运行时/platform/triggers/工具路径解析与环境变量覆盖。
- `Core/QEMUController.swift`：QEMU 进程参数；移除 `qssh=1`；保留 2222 端口转发但由固件 sshd 决定。
- `Core/SimControlClient.swift`：Unix socket 串口客户端（250ms 重连、非阻塞写、行解析 TELEMETRY）。
- `Core/TriggerManifest.swift`：解析 `triggers/*.json`。
- `Firmware/FirmwareOverlay.swift`：GEMINI 校验与 initramfs 合成。
- `UI/Glass.swift`：`AmbientBackgroundView`、`GlassCard`（macOS 26+ `NSGlassEffectView`，旧系统半透明回退）、`ClosureButton`（`.glass` bezel + 半透明底）、`glassLabel`、`FlippedView`。
- `UI/VcuDashboardView.swift`：12 张玻璃卡实时 VCU 数据页。
- `UI/PadButton.swift`：支持启用/禁用视觉与真正拦截点击，按下/松开双回调。
- `App/AppDelegate*.swift`：属性、启动/固件校验、串口输入与档位/油门/灯光/刹车/触发器、日志取帧/自测、Liquid Glass 界面布局。

## 7. 个性化固件功能（通知 / CarPlay 等）

仓库提供通用**触发器接口 + manifest 动态按钮**，不再为每个固件功能写死 Host UI：
- 插件实现 `on_trigger(trigger, arg)`，把事件翻译成目标固件私有接口（Binder/AIDL/本地服务 socket/文件信号/蓝牙协议等）。
- `manifest.json` 声明按钮标题、触发 id、默认参数；Host 自动在「插件触发器」卡片生成按钮并发送 `TRIGGER`。
- 示例：`iphone_notify` 的模拟通知/来电/挂断。
- CarPlay 具体协议桥接（AirPlay/MFi/Binder/蓝牙 PBAP/MAP 等）尚无固件接口定义，仓库保留 `init` 的 `qcarplay=1` 钩子作为后续接入点；接入时按上述方式新增触发器插件即可，不需要改 Host。
