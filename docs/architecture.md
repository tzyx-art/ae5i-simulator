# 架构说明

## 1. 总览

```
┌──────────────────────────── macOS Host ────────────────────────────┐
│  AE5iViewer (SwiftPM)                                              │
│  ├─ App/AppDelegate+UI      仪表画面、左右手按键面板、档位、油门、截屏 │
│  ├─ App/AppDelegate+Input   QKey 注入、启动解 P、档位/倒车/刹车/灯光   │
│  ├─ App/AppDelegate+Boot    BIN 选择/合成 initramfs、开关机、模式      │
│  ├─ Core/QEMUController      启动 QEMULauncher + QEMU arm 框架       │
│  ├─ Core/MonitorClient       读 framebuffer、发 monitor 指令          │
│  ├─ Core/SSHControlChannel   原子写 /tmp/sp/ae5.key、/tmp/sp/cfcp_state│
│  ├─ Firmware/FirmwareOverlay 解析 GEMINI BIN，合成纯固件 initramfs     │
│  └─ Core/SimPaths            Bundle/外部路径、工具链定位              │
└───────────────┬───────────────────────────────┬────────────────────┘
                │ QEMU vexpress-a9 + zImage      │ SSH 2222 / state files
                ▼                                ▼
┌──────────────────────────── guest Linux ───────────────────────────┐
│  /init（模拟器裁剪版：开机动画/Logo、原厂服务及 Launcher，暂代实体机）│
│        servicemanager / resourcemanager / pfc_server / vs_server /  │
│        Launcher(Qt) / as_server / device_server / dropbear           │
│                                                                     │
│  Launcher 进程 LD_PRELOAD=libae5i_sim_core.so libae5settings.so     │
│  └─ libae5i_sim_core.so（插件宿主）                                  │
│       ├─ 拦截 libc open/openat/read/write/ioctl/close               │
│       ├─ 扫描 /usr/local/lib/ae5i-sim/plugins/*.so                  │
│       ├─ DEVICE 插件按路径匹配分发设备操作                            │
│       └─ SERVICE 插件调用 start() 启线程                             │
│           ├─ libae5i_sim_cfcp.so      模拟 /dev/cfmoto_cfcp          │
│           └─ libae5i_sim_keyinject.so 轮询 /tmp/sp/ae5.key 注入按键   │
└─────────────────────────────────────────────────────────────────────┘
```

## 2. 纯固件 initramfs 合成

`Firmware/FirmwareOverlay.swift` 解析 GEMINI BIN 包头与分区表，提取：

- `rootfs.`：内核/根文件系统基础文件（含 `/etc/__properties__.bin` 等）
- `spsdk.`：系统运行库、Qt 运行时、原厂服务
- `spapp.`：应用层（`/application/bin/Launcher`、皮肤资产、字体、模块库等）

三者按 `rootfs → spsdk → spapp` 覆盖顺序合成一个 newc CPIO，再叠加平台支持文件（`platform/`：dropbear、fakeprop、ipcshim、SSH 公钥、旧版 busybox、`__properties__.bin`、缺失时的拉丁后备字体）与模拟器运行时（`init`、`libae5i_sim_core.so`、插件）。**不会加载任何外部基础 initramfs 的旧应用层**，因此加载 WS 官方固件得到的就是 WS 自己的 UI。

平台支持文件各自作用：

| 文件 | 作用 |
|---|---|
| `platform/bin/busybox` | 提供可用的 `ash`/基础命令（部分固件自带 busybox 运行 `ash` 会 SIGILL） |
| `platform/bin/dropbear` | 调试 SSH 服务端 |
| `platform/lib/fakeprop.so`、`ipcshim.so` | 属性/服务 IPC 最小兼容层 |
| `platform/etc/__properties__.bin` | 建立 `/dev/__properties__`（原厂 Launcher 初始化依赖；部分固件 rootfs 未携带） |
| `platform/tmp/sp/application/fonts/AlibabaSansViet-Md.ttf` | 原厂拉丁后备字体（官方 WS 固件中同样存在；某些 qt-ui 固件把它裁掉了，缺少时拉丁字母会显示方框） |

## 3. guest init 与启动流程

1. mount proc/sys/dev/pts，建立 binderfs、`/dev/__properties__`，补齐 `/etc/machine-id` 和 `/etc/shells`（dropbear 拒绝 `/bin/ash` root 登录时需要）。
2. 播放开机动画（`/tmp/sp/bootanim.zpk`，缺失时回退静态 Logo），保存开机结束参考帧。
3. 启动 servicemanager / resourcemanager / pfc_server / vs_server，随后启动 Launcher（按 qdefer/delay 策略拉起 as_server / device_server）。
4. `spawn_fbprobe` 通过对比开机参考帧识别 Launcher 真正首帧；**不再重绘静态 Logo**，避免 Logo 盖掉 Launcher 首帧。
5. 启动 dropbear（端口 2222）供 Host 写状态文件和调试。

## 4. guest 插件宿主核心

- `guest/core/ae5i_sim_core.c` 以 `LD_PRELOAD` 方式进入 Launcher。
- 构造函数阶段：读取环境变量（`AE5I_SIM_STATE_DIR`、`AE5I_SIM_PLUGIN_DIR`、`AE5I_SIM_DISABLE`），扫描插件目录、`dlopen`、`init()`；DEVICE 插件按 `priority` 排序。
- 被拦截的 libc 调用：
  - `open/open64/openat/openat64`：命中 DEVICE 路径则交给插件 `open()`，返回内部 fd。
  - `read/write/ioctl/close`：路由到对应插件；`close` 触发插件清理。
  - 其它路径原样走 libc。
- 日志：`{state_dir}/log/ae5i-sim-core.log`，插件各自写 `cfcp-driver-sim.log`、`keyinject.log`。

## 5. CFCP 设备插件

- 设备路径 `/dev/cfmoto_cfcp`，优先级 100。
- 维护原厂帧/扩展帧格式的周期返回数据与 `ioctl` 命令应答（`START/TX` 等）。
- 动力学模型：`/tmp/sp/cfcp_state` 中的 `throttle=0..100`、`brake=0..100`、`gear` 经一阶响应得到车速/功率；档位限速限功率：A 12km/h、E 30、D 55、S 95、R 7。
- 档位映射到原厂 `vehicle_info2.gear` 原始值：Host P(0)→raw 1，R(5)→raw 2，其它→raw 0，再由固件 UI 映射 P/R/A-E-D-S。
- 模式由环境变量 `AE5_CFCP_SIM`（来自 QEMU `qcfcpsim=`）控制：
  - `1`：真实固件模式：复现原厂驱动对重复 open 的毒 fd 行为（二次 open 返回毒 fd，ioctl 触发 oops），用于复现 qt-ui 卡死。
  - `2`：假数据模式：兼容交互，重复 open 返回主通道，数据实时刷新。
- 状态文件：`/tmp/sp/cfcp_state`（Host 用临时文件 + `mv` 原子写入）。

## 6. keyinject 服务插件

- SERVICE 插件，id `keyinject`，优先级 50。
- Host 将按键动作原子写入 `/tmp/sp/ae5.key`（格式 `seq key mode hold`：mode 0 单击、1 按下、2 抬起、3 连发、5 双击）。
- 插件线程轮询文件，通过 Qt QPA `QWindowSystemInterface::handleKeyEvent` 注入 OEM QKey；与真实按键走同一 Qt 事件分发链，可验证换挡、页面切换、长按等原厂逻辑。
- 注入时机需 Launcher 窗口已创建（Host 自测会等待真实 UI 首帧）。

## 7. Host 应用

- `Core/Constants.swift`、`Core/BootMode.swift`：尺寸、QKey 码、两种模式。
- `Core/QEMUController.swift`：拼接 QEMU 参数、启动/停止。
- `Core/MonitorClient.swift`：HMP framebuffer 抓帧与 PNG 生成。
- `Core/SSHControlChannel.swift`：常驻 SSH 写管道（端口 2222），Host 按操作写状态文件。
- `Firmware/FirmwareOverlay.swift`：GEMINI 解包 + 纯固件 CPIO 合成。
- `App/AppDelegate+{UI,Boot,Input,Runtime}.swift`：UI、BIN 选择/开关机、按键/档位/油门/灯光、自测与日志轮询。
- `UI/PadButton.swift`：高对比彩色按钮（鼠标按下/松开对应 QKey down/up，刹车/档位支持长按）。

## 8. 打包产物布局

```
AE5i 模拟器.app/Contents/
├── MacOS/AE5iViewer
├── Info.plist
├── Frameworks/              # UTM 的 24 个 QEMU 依赖 framework + 自编译 QEMULauncher
└── Resources/
    ├── AppIcon.icns         # 2D 冰蓝车图标
    ├── vm/{zImage, vexpress-v2p-ca9.dtb}   # 不含任何 initramfs / 固件
    ├── qemu/                # QEMU 运行库/rom
    ├── tools/{unsquashfs, lib/*.dylib}
    ├── sim-runtime/         # guest init + 插件
    ├── platform/            # 平台支持文件
    └── sim_ed25519          # 调试 SSH 私钥（仅本机调试）
```

应用为 ad-hoc 签名，DMG 为 UDZO 压缩镜像，内含 `/Applications` 快捷方式与卷图标。
