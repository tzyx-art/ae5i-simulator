# 架构说明

## 1. 总览（高保真 + 通用 + 可插拔）

```
┌──────────────────────────── macOS Host（Swift / AppKit / Liquid Glass）──────────────────────────┐
│  AppDelegate/Boot/Input/Runtime/UI                                                              │
│  FirmwareOverlayBuilder：GEMINI 校验 + 从用户 BIN 解包 rootfs./spsdk./spapp. + 叠加 runtime/platform │
│  QEMUController：启动 qemu-arm-softmmu（-M vexpress-a9, -display none, 3 个串口）                  │
│  SimControlClient：连接 /tmp/ae5i-ser2.sock，发送 CTRL / KEY / TRIGGER，接收 TELEMETRY / PORTS  │
│  TriggerManifest：读取 sim-runtime/triggers/*.json，动态生成右侧触发器按钮                        │
│  VcuDashboardView：12 张玻璃卡展示 telemetry 信号                                                │
└───────────────────────────────┬────────────────────────────────────────────────────────────────┘
             QEMU 串口 2（/dev/ttyAMA2 ↔ /tmp/ae5i-ser2.sock）
┌───────────────────────────────┴──────────── guest（ARM Linux，所选固件）──────────────────────────┐
│  模拟器 init（补原厂 /init 的职责：解析 init.rc、管服务、维护属性）                              │
│   · 解析固件 /init.rc（及 import）→ 按 service/setenv/on trigger/on property 启动与管理服务       │
│   · /dev/__properties__（libcutils trie 布局）+ /dev/socket/property_service（ro/persist/ctl.*）  │
│   · 开机动画 / bootlogo / spawn_simctl；原厂应用层完全来自用户 BIN                               │
│   · spawn_simctl：独占 ttyAMA2，接收 CTRL/KEY/TRIGGER 原子写 /tmp/sp/{controls,ae5.key,trigger}   │
│     推送 TELEMETRY（限速 ≥400ms/条，因为 115200 串口约 11KB/s）与 PORTS（TCP LISTEN 变化时）      │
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

**22 端口归属**：QEMU 网络为 `virtio-net-device`（用户态 NAT，`hostfwd` 转发 2222/10086/10950/18080）。如果所加载固件用户态自带 sshd，则 2222 可连；否则端口不存在。这属于固件行为，不是模拟器能力。

## 2. 数据链路

### 2.1 用户输入 → 固件
- 面板按键：`KEY seq key mode hold` → simctl 原子写 `/tmp/sp/ae5.key` → `keyinject` 注入 OEM QKey。左手面板底部「按住 10 秒：下 + SET（10086）」按钮：mouseDown 先按住「下」，0.5s 后按住「SET」；mouseUp 先松 SET、隔 80ms 再松下（避免 keyinject 30ms 轮询覆盖丢事件），窗口失焦同样立即松开。
  - 自定义固件（zlink 皮肤 KeyService）：DOWN+SET 持续按住 ≥5s 触发救砖/安全模式并确保 10086 等端口。
  - 原厂固件：Qt 层没有「下+SET」组合判定，真机由 MCU 把 10s 组合翻译成 OTA 键 `0x1100232`（`KEY_OTA`），原厂 Launcher 的 `BaseWidget::app_key_ota` 收到后启动 `p2ptoolserver`（`cfmoto_P2p_server`）。按钮因此在 SET 按住满 10s 时补发一次 `0x1100232` 点击，2.5s 后再自动发一次 `wifi_p2p.connect` 触发器模拟手机 Wi-Fi P2P 连接 → 原厂 p2p server 进入 TCP 10086 监听（见下文 Wi-Fi P2P 模拟）。
  - 原厂 `cfmoto_P2p_server` 启动后会等手机 P2P 连接（反汇编：`Waiting for the peer phone to initiate a P2P connection request...` → 事件 8 `CONNECT_SUCCESS` 后 `p2pConnect` → `pthread_create` 监听 10086）；模拟器没有真实 Wi-Fi 对端，由 `wifi_p2p` 插件 + `libae5i_sim_wifi_p2p.so` 补上（见第 7 节）。
- 物理输入（档位/灯光/刹车/油门百分比/Ready）：`CTRL throttle=.. brake=.. gear=.. drive_mode=.. ...` → `/tmp/sp/controls`。
- 触发器：`TRIGGER seq <plugin> <trigger> [arg...]` → `/tmp/sp/trigger` → core 调 `plugin->on_trigger`。
- 固件设备访问：Launcher 打开 `/dev/cfmoto_cfcp` → 核心按设备路径分发给 `cfcp` 插件；`cfcp` 从信号表取 `switch.* / hall.* / ctrl.* / battery.* / sensor.* / chassis.* / tpms.*` 拼帧。核心支持 `AE5I_SIM_ONLY=id1,id2` 白名单（只加载指定插件），供 `/usr/local/bin/cfcp_probe` 等诊断/回归探针使用；探针的 `0x4566` 语义（坏指针 EFAULT、毒 fd oops）以及 TX(`0x4512/0x4522/0x4532`)/UPGRADE(`0x4544`) 的坏指针 EFAULT 由 `tests/sim/cfcp_probe.py` 在 v025 回归中端到端验证。`/usr/local/bin/cfcp_probe` 只在 runtime 目录含该文件时由 overlay 注入，`package_dmg.sh` 会把它从 dist App 的 `sim-runtime` 删掉（正式 App 不携带回归探针；回归用 `AE5I_SIM_RUNTIME_DIR=build/guest/rootfs` 注入）。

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
- **BLE 救援刷机桥（v0.28+ 固件）**：`zlink-rescue` 拉起 `/usr/local/bin/zlink-ble-ota`；它 `dlopen` 模拟器注入的 `libbt-ipc-ble-mock.so`（不替换真 `libbt-ipc.so`），注册 GATT 回调后由 mock 读 `/tmp/sp/ble-ota.in`（`connect` / `mtu N` / `write <hex>` / `disconnect`）回调 event 2/14/5/3；桥把 RX 字节流灌给 `127.0.0.1:10950`，把 10950 回包经 `BleGattMgr_WriteData` 追加到 `/tmp/sp/ble-ota.tx`（每行一段 hex notify）。`tests/sim/ble_ota_probe.py` 在 v0.28 用例中验证 VERSION/START/DATA/END 全链路及断开后 10086 不受影响。
- Host `SimControlClient` 解析 `TELEMETRY k=v ...` 后回主线程更新 `telemetry` 与 `vcuView`；`VcuDashboardView` 只在数值变化时更新 label。
- **监听端口实时上报**：init 的 simctl 每 ~500ms 扫 `/proc/net/tcp` + `/proc/net/tcp6` 的 TCP LISTEN（state 0A）端口，首次（含空列表）及集合变化时发一行 `PORTS 10086 10950 18080`（按端口号升序去重；无监听则 `PORTS`）。Host 收到后更新 `listenPorts` / `listenPortsKnown`，并在状态栏右上（`modeLabel`）显示「平台：AE5i · 完全仿真 · 监听 10086 10950 18080」（无监听显示「监听端口 无」，首次上报前显示「检测中…」）；`/state` 同步暴露 `listenPorts`、`listenPortsKnown`、`modeText` 供回归断言。该机制不依赖固件进程名或端口清单，原厂固件拉起 `p2ptoolserver` 监听 10086 时同步出现。

## 3. 插件运行时与信号表（ABI v2）

- 入口符号：`ae5i_sim_plugin_v2`（`AE5I_SIM_PLUGIN_DEFINE` 宏导出）；`AE5I_SIM_PLUGIN_ABI_VERSION = 2`。
- 插件 kind：DEVICE（路径拦截）与 SERVICE（后台模型/桥接）。
- 进程内全局信号表：`host->signal_set/get/has/count/name/value`，上限 192 项，互斥锁保护。`libae5i_sim_core.so` 通过 `LD_PRELOAD` 注入 Launcher 进程，所有插件（模型、协议桥、输入注入）都在该进程内加载并共享同一信号表；init 不加载 core，只负责开机、拉服务与 `ttyAMA2` simctl。
- 进程间通路：Host `CTRL` 命令写 `/tmp/sp/controls`，`switches` / `hall` 插件读取后更新信号；`telemetry` 插件把信号表写 `/tmp/sp/telemetry.env`，init 的 simctl 读取并推回 Host。这样在固件启动早期或 Host 未连接时，模型与 CFCP 仍能独立运行。
- 触发器分发：core 的 `trigger_dispatch_thread` 每 50ms 轮询 `{state_dir}/trigger`，解析 `seq plugin trigger arg`，按 seq 去重后调用插件 `on_trigger(trigger, arg)`。
- 插件 manifest：`guest/plugins/<id>/manifest.json` 构建时复制到 `rootfs/triggers/<id>.json`，打包到 App 的 `Resources/sim-runtime/triggers/`，Host 启动时动态加载成按钮。

## 4. init 流程与属性服务

模拟器 init（`guest/init/init.c`）只补原厂 `/init` 的职责，不猜固件行为。启动顺序：

1. mount proc/sys/dev/pts → 9p 持久化 userdata → binderfs；建立 `/dev/__properties__`（运行时生成，见下）与 `/dev/socket/property_service`；加载 `/default.prop`（及 `system/*.prop` 若存在）与持久化的 `persist.*`。
2. 解析固件 `/init.rc`（标准 `import` 递归）：service（setenv/class/disabled/oneshot/console/critical，user root/group root 等价）、`on <trigger>`、`on property:key=value|*` 动作命令。超过容量、缺失 import、未仿真 service 选项都会在启动日志告警，不静默丢弃。
3. 按原厂序列执行 `early-init → init → late-init（若声明）→ early-boot → boot（若声明）`（固件内的 `trigger sdk-boot`、`sdk_laterc/app_laterc` 级联由 rc 命令本身驱动；仅 qinit 自动执行的启动序列会对启动阶段去重：若 late-init 内部已 `trigger early-boot/boot`，qinit 后续序列跳过不重复执行；固件运行期显式 `trigger`（含再次 `trigger boot`）走 rc_exec_trigger 仍可重复触发）。`sdk_laterc/app_laterc` 的 `LATERC` 文件走同一解析器，不再用单独行解析；`export` 有独立容量（128 槽，不再与 service env 混用），溢出立即打 `rc export overflow` 告警。`exec` 用固件全局 env（on init 的 export：PATH/LD_LIBRARY_PATH 等，去掉模拟器 LD_PRELOAD）执行，bare command（如 `exec mdev -s`）按 PATH 查找。action 的命令数组按需堆上分配（8 条起步翻倍、单 action 封顶 96 条），`rc_config_t` 静态占用从 ~13MB 降到 ~0.7MB。
4. 服务设置来自固件 service 块（setenv/LD_PRELOAD 等）；模拟器只在 `LD_PRELOAD` 前加核心插桩库（Launcher 用 `libae5i_sim_core.so`，其它服务加 `libae5i_sim_ota_hook.so`）和平台 `ipcshim.so`。
5. 属性服务（原厂 init 职责，见 `prop_service.c`）：
   - `/dev/__properties__`：按固件 `libcutils.so` 的 Android 8+ trie 布局现建（`bytes_used/serial/"PROP"/0xfc6ed0ab` + 20 字节 trie 节点 + `serial+value[128]+name@0x84` 的 prop_info；BST 按“先段长再内容”排序）。默认大小与固件 `__system_property_area_init` 一致（`0x5000` = 20KB，data 20352B）；仅调试需要更大容量时用 cmdline `qpropsize=<bytes>`（0x1000..0x40000）显式覆盖并打告警。固件进程的 `property_get/property_set`（来自 spsdk `libcutils.so`）直接读写它，**不再使用 LD_PRELOAD 的 fakeprop**。
   - `/dev/socket/property_service`：接收 `prop_msg{cmd=1,name[64],value[128]}`（196 字节）→ 校验命名/值 → `ro.*` 只写一次（已存在即只读，与值是否为空无关）、`persist.*` 原子落盘到 `userdata/property/persist.properties`、`ctl.start/stop/restart` 转服务控制 → 写属性区并触发匹配的 `on property:` 动作（队列+最外层 drain，避免递归）。socket 客户端用非阻塞状态机（16 个并发槽，每槽 500ms 绝对截止）：只读当前可读数据，慢速滴流/只连不发的客户端不会拖住 init 主循环；槽满时新连接留在 listen backlog（不 accept 不丢），活跃客户端 fd 纳入主循环 poll 且超时不超过最近截止时间。回包用 MSG_NOSIGNAL/SO_NOSIGPIPE，客户端 send 后立刻关闭不会触发 SIGPIPE；qinit 不全局忽略 SIGPIPE（避免 fork/exec 出的固件服务继承该 disposition 改变其管道/套接字写行为）。
   - 服务启动/退出时发布真实 `init.svc.<name>`（running/stopped），固件库（libappframework/libexesvc `SDK_LATE_START` 等）据此判断就绪；不再伪造一律 running。属性动作统一入队、只在最外层驱动点（trigger 返回 / 主循环处理完属性 socket 后）drain，action 内 setprop 或 `init.svc.*` 发布不会递归执行动作。
   - 服务崩溃按原厂式 crash-loop 保护重启：退避 1/2/4/8s；4 分钟窗口内崩溃达到 5 次（即最多重启 4 次后仍崩）标记 disabled；`oneshot` 不重启；`stop` 停掉的不自动重启。
6. 首帧、`spawn_simctl()`（ttyAMA2 串口控制/遥测）与调试 shell（ttyAMA1）。主循环 poll 属性 socket，`setprop` 立即唤醒处理。

**NVM 默认夹具**：真机 `/media/flash/nvm` 是独立持久分区（`btlib.ini` 等出厂/首次探测即存在）；模拟器 nvm 每次启动是干净的 initramfs 目录。qinit 在跑 `init.rc` 前按平台 profile 把 `platform/etc/ae5i-sim/nvm/<profile>/` 下的默认文件拷入 `/tmp/sp/media/flash/nvm`（目标已存在不覆盖，日志 `nvm profile=<profile> dir=<dir>` 与 `nvm default seeded: <name>`）。profile 优先取内核 cmdline `qnvm_profile=`（非法 token 记告警后回退自动识别），否则从固件 `/application/appinfo.rc` 的 `SP_CONFIG_MODEL_PLATFORM_CFG` 自动识别（支持引号、跳过注释行）；无匹配 profile 夹具（目录不存在或无常规文件）时回退 `/etc/ae5i-sim/nvm` 根目录（仅当确有常规文件），两者都没有则不注入（避免把 AE5i 专用 NVM 塞给未知车型）。现有 AE5i 夹具：`nvm/cfmoto_8368_U_5_inch_cfg/btlib.ini = /usr/local/lib/BW2231`（AE5i 实际 WiFi/BT 芯片为 RTL8821CS/BW2231 方案，`8733bs.ko`）。不预置会让 `chipcheck` 在 QEMU 里读不到 GPIO/串口而返回 RG450，导致 `insmod_wifi_driver.sh` 选错 8821cs、`bluetooth_server` 加载 RG450 库并在约 25s 后以 code=255 崩溃循环；预置后脚本走 BW2231/8733bs 分支、`bluetooth_server` 保持运行。`8733bs.ko` 在 vexpress 内核上仍加载失败（invalid module format）、无 `wlan0`，因此 `startAp_p2pl`（`nw_control`）失败退出属平台边界。

**平台差异（集中列在启动日志 `platform-adapt` 一行）**：QEMU vexpress 内核非车机 mach-gemini 内核、Qt 用 linuxfb 代替固件 `QT_QPA_PLATFORM=directfb`、`DFBARGS` 追加 `no-vt`、virtio-net 代替网卡、`/sbin/sys_setup.sh` `/sbin/launcherAdj.sh` 与 `console/watchdog_pet/readbtchip` 服务不执行（每条都会打 `rc skip:` 日志）、`insmod/mount/ifup` 等内核/硬件命令只记录不执行、`write` 仅允许 `/proc/sys` `/sys` `/tmp`。硬件外设（CFCP/开关/霍尔/控制器/电池/传感器）仍由 guest 插件模拟；其中 cfcp 插件是“已建模”的原厂驱动行为，不是真实 `rcar-taurus-cfcp.ko`。

**`exec` / 脚本审计（SW/WS init.rc）**：
- `on property:ro.sdkstep0.start=1`：`write /proc/sys/kernel/hotplug` 在 vexpress 内核无 `uevent_helper`，现记 `rc skip:`；`exec mdev -s` 会实际执行（约 0.9–1s），期间 qinit 通过 `qinit_pump_props_ms()` 继续服务属性 socket（`msleep` / `wait` 同样处理），避免固件 `setprop` 250ms 回包超时；`ifup lo` 属平台跳过。
- `on property:ro.wifi.start=1`：`exec /bin/sh /usr/local/bin/insmod_wifi_driver.sh` 实际执行；`spsdc.ko`/`8733bs.ko` 在 vexpress 上 `invalid module format`，脚本退出 8，后续 `startAp_p2pl` 因无 `wlan0`/`nw_control` 退出，属内核边界。
- `on property:ro.sdklate.start=1`：当前 SW/WS 启动路径未置该属性；其中 `/usr/local/bin/usb_uphy` 与 `/usr/local/bin/usb_control` 在固件镜像中本就不存在（`volume_control`/`device_control` 存在），若未来固件置位会按原厂 exec 失败处理并打日志。
- `sys_setup.sh` / `launcherAdj.sh` 因 zram/overlay/oom_score_adj 依赖真实内核而显式跳过。

## 5. 固件合成与校验

- `FirmwareOverlayBuilder.inspect` 校验：文件头 `GEMINI`、偏移 `0x400` 处 `Gemini_ISP_image`、`0x06` 处声明长度 == 实际大小、`0xc80..0x1600` 分区表每项 `payloadOffset+length` 不越界。
- 校验通过后才解包 `rootfs.`、`spsdk.`、`spapp.`；`unsquashfs` 产物按 `rootfs → spsdk → spapp` 覆盖顺序合成 newc CPIO，并叠加：
  - 模拟器运行时：`init`、`libae5i_sim_core.so`、全部插件 `.so`、`triggers/*.json`（`build/guest/rootfs`）
  - 平台文件：`platform/`（busybox、ipcshim、`etc/ae5i-sim/*.conf`；属性区/fakeprop 已下线）
- 不内置任何应用层；加载哪个 BIN 就运行哪个 BIN 自己的 Launcher/UI/库。

## 6. Host 代码结构

- `Core/Constants.swift`：窗口 1480×900，仪表画面 `(16,176,1024,600)`，侧栏 `(1056,16,408,872)`。
- `Core/SimPaths.swift`：资源/VM/运行时/platform/triggers/工具路径解析与环境变量覆盖。
- `Core/QEMUController.swift`：QEMU 进程参数；移除 `qssh=1`；保留 2222 端口转发但由固件 sshd 决定。
- `Core/SimControlClient.swift`：Unix socket 串口客户端（250ms 重连、非阻塞写、行解析 TELEMETRY / PORTS）。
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
- 示例：`wifi_p2p`（模拟手机 Wi-Fi P2P 连接/断开，原厂 10086 的前置条件）：触发 `connect`/`disconnect` → 插件写 `/tmp/sp/wifi-p2p.event`（`<verb> <seq>`）→ qinit 只给 `p2ptoolserver` 服务额外 preload 的 `libae5i_sim_wifi_p2p.so`（`guest/core/wifi_p2p_hook.c`）在 `cfmoto_P2p_server` 进程里轮询该文件 → `connect` 时调 `libspwifi_manager` 的 `SPWifiEventListenerImpl::self()->onWifiP2pEvent(WifiP2pEventDetail{event=8,...})` 触发原厂回调，并在模拟窗口内把 `network::WifiManager::p2pConnect` 拦成返回 0（模拟器无真实 Wi-Fi supplicant，真实调用会失败并让原厂 server 退出）→ 原厂 server 进入 `socket/bind/listen` 10086。**不影响自定义固件**：钩子只在 `cfmoto_P2p_server` 进程工作；若 `/proc/net/tcp` 显示 10086 已在监听（自定义固件 v2 p2p server 直接 listen），或从未触发过 `wifi_p2p connect`，则完全走原逻辑/什么都不做；hostfwd 端口映射与固件二进制均未改动。
- 示例：`iphone_notify` 的模拟通知/来电/挂断。**固件带 zancsd（v0.26+）时走 ANCS 模拟通道**：插件写 `/tmp/ae5i-ancs.events`（`notify\t<app_id>\t<title>\t<body>`）→ 模拟器注入的 `libbt-ipc-ancs-mock.so`（`/usr/local/lib/libbt-ipc-ancs-mock.so`）按原厂 `libbt-ipc` 回调协议（event 9/11/13/12，`ancs_ind_data_t` 0x594 字节）回调 zancsd → zancsd 解析 app_id/title/body 写 `/media/flash/userdata/zlink/zlink-notify.log`（`icon\ttitle\tbody`，图标 `notify_wechat/notify_qq/notify_bell`）→ Qt 皮肤每秒轮询弹 toast。没有 zancsd 的旧固件退回插件直写 `zlink-notify.log`。`notify` 参数形如 `微信: 新消息`（按文本识别 app/图标、冒号拆标题/正文），`call` 发铃铛「来电」，`hangup` 仅清 `phone.call_active`（文件协议无撤回字段）。mock 库只服务 zancsd，不替换真正的 `libbt-ipc.so`（`bluetooth_server` 等照旧加载真库）。
- CarPlay 具体协议桥接（AirPlay/MFi/Binder/蓝牙 PBAP/MAP 等）尚无固件接口定义，仓库保留 `init` 的 `qcarplay=1` 钩子作为后续接入点；接入时按上述方式新增触发器插件即可，不需要改 Host。
