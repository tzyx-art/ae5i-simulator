# 架构说明

## 1. 总览

```
┌──────────────────────────── macOS Host ────────────────────────────┐
│  AE5iViewer (SwiftPM)                                              │
│  ├─ App/AppDelegate+UI      仪表画面、彩色按键面板、档位、油门、截屏 │
│  ├─ Core/QEMUController      启动 QEMULauncher + QEMU arm 框架       │
│  ├─ Core/MonitorClient       读 framebuffer、发 monitor 指令          │
│  ├─ Core/SSHControlChannel   写 /tmp/sp/ae5.key、读状态/日志          │
│  ├─ Firmware/FirmwareOverlay 解包 BIN 应用层 squashfs 并追加到 cpio   │
│  └─ Core/SimPaths            Bundle/外部路径、工具链定位              │
└───────────────┬───────────────────────────────┬────────────────────┘
                │ QEMU vexpress-a9 + zImage      │ SSH 2222 / state files
                ▼                                ▼
┌──────────────────────────── guest Linux ───────────────────────────┐
│  /init（模拟器裁剪版，启动原厂 userspace 服务：                     │
│        servicemanager / resourcemanager / pfc_server / vs_server /  │
│        Launcher(Qt) / dropbear）                                    │
│                                                                     │
│  Launcher 进程 LD_PRELOAD=libae5i_sim_core.so libae5settings.so     │
│  └─ libae5i_sim_core.so（插件宿主）                                  │
│       ├─ 拦截 libc open/openat/read/write/ioctl/close               │
│       ├─ 扫描 /usr/local/lib/ae5i-sim/plugins/*.so                  │
│       ├─ 解析 ae5i_sim_plugin_v1 符号                                │
│       ├─ DEVICE 插件按路径匹配分发设备操作                            │
│       └─ SERVICE 插件调用 start() 启线程                             │
│           ├─ libae5i_sim_cfcp.so      模拟 /dev/cfmoto_cfcp          │
│           └─ libae5i_sim_keyinject.so 轮询 /tmp/sp/ae5.key 注入按键   │
└─────────────────────────────────────────────────────────────────────┘
```

## 2. guest 插件宿主核心

- `guest/core/ae5i_sim_core.c` 以 `LD_PRELOAD` 方式进入 Launcher。
- 构造函数阶段：读取环境变量（`AE5I_SIM_STATE_DIR`、`AE5I_SIM_PLUGIN_DIR`、`AE5I_SIM_DISABLE`），扫描插件目录、按顺序 `dlopen`，调用 `init()`；把 DEVICE 插件按 `priority` 排序。
- 被拦截的 libc 调用：
  - `open/open64/openat/openat64`：对每个已注册 DEVICE 做路径匹配（精确路径或 `*` 前缀），命中则交给插件 `open()`，返回一个内部 fd（不创建真实文件）。
  - `read/write/ioctl/close`：对内部 fd 路由到对应插件操作；`close` 时触发插件清理。
  - 其它路径：原样走真实 libc。
- SERVICE 插件在其 `start()` 里自建线程，使用 host 提供的 `mono_ms()` 等能力，不依赖被拦截的 open 调用（核心在初始化期间对内部调用有直通保护）。
- 日志：`{state_dir}/log/ae5i-sim-core.log`、`ae5i-sim.log`，插件各自写 `cfcp-driver-sim.log`、`keyinject.log`。`state_dir` 默认 `/tmp/sp`。
- 缺省插件位置：`/usr/local/lib/ae5i-sim/plugins/`。
- 容错：单个插件加载失败只记日志，不影响 Launcher 启动；`AE5I_SIM_DISABLE` 可按插件 id 禁用。

## 3. CFCP 设备插件

- 设备路径 `/dev/cfmoto_cfcp`，优先级 100。
- 维护标准帧/扩展帧格式的周期返回数据与 `ioctl` 命令应答（`START/TX` 等）。
- 动力学模型：油门 0–100% 与刹车输入经过一阶响应得到车速、转速、功率等，与真实控制器上报链路一致（Host 滑块 → 控制器模型 → MCU 数据 → 仪表显示）。
- 模式由环境变量 `AE5_CFCP_SIM` 控制：
  - `0`：关闭模拟，走真实路径（无设备时 Launcher 表现取决于原厂逻辑）。
  - `1`：忠实模式：复现原厂驱动对重复 open 的毒 fd 行为（二次 open 返回毒 fd，ioctl 触发 SIGSEGV），用于复现 qt-ui 卡死故障。
  - `2`：兼容模式：交互式调试，重复 open 返回主通道，数据实时刷新。
- 状态文件：`/tmp/sp/cfcp_state`（Host 写油门/刹车等）。

## 4. keyinject 服务插件

- SERVICE 插件，id `keyinject`，优先级 50。
- Host 将按键动作追加到 `/tmp/sp/ae5.key`（格式 `seq key mode hold`），插件线程轮询文件，通过 Qt QPA `QWindowSystemInterface::handleKeyEvent` 注入 OEM QKey；长按/松开由 Host 通过带 hold 与 release 的事件序列表达。
- 与真实按键走同一条 Qt 事件分发链，仅替换硬件输入源，因此可以验证换挡、页面切换、触摸/长按等原厂逻辑。

## 5. Host 应用

SwiftPM 模块按职责拆分：

- `Core/Constants.swift`、`Palette` 等：尺寸、按键码、颜色。
- `Core/QEMUController.swift`：拼接 QEMU 参数、启动/停止、等待画面。
- `Core/MonitorClient.swift`：HMP/monitor framebuffer 抓帧与 PNG/JPEG 生成。
- `Core/SSHControlChannel.swift`：建立 SSH（端口 2222）写状态文件、执行命令。
- `Firmware/FirmwareOverlay.swift`：解析 GEMINI BIN 包头与分区，提取应用层 squashfs 并以 newc CPIO 追加到基础 initramfs。
- `App/AppDelegate+*.swift`：UI 构建、开关机、BIN 选择、按键注入、档位/倒车/油门/灯光、自测与日志轮询。

## 6. 启动流程

1. Host 选择 BIN（可选）：`FirmwareOverlay` 生成叠加后的 initramfs；否则使用内置基础 initramfs。
2. `QEMUController` 通过 `QEMULauncher`（`dlopen` UTM 的 `qemu-arm-softmmu.framework`）启动 vexpress-a9 QEMU，内核 + DTB + initramfs，挂载 framebuffer 控制台与 monitor。
3. guest `/init` 启动原厂服务与 Launcher；Launcher 的 `LD_PRELOAD` 加载 `libae5i_sim_core.so`，核心按目录加载插件。
4. Host 通过 framebuffer 读帧显示到窗口；鼠标操作 → SSH 写入 `/tmp/sp/ae5.key` 与 `/tmp/sp/cfcp_state`；插件生效后帧变化反映到窗口。
5. 停止时 Host 关闭 QEMU 进程并清理临时文件。

## 7. 打包产物布局

```
AE5i 模拟器.app/Contents/
├── MacOS/AE5iViewer
├── Info.plist
├── Frameworks/              # 24 个 QEMU 依赖 framework + 自编译 QEMULauncher
└── Resources/
    ├── vm/{zImage, vexpress-v2p-ca9.dtb, initramfs.cpio, bootanim_preview/}
    ├── qemu/                # QEMU 运行库/rom
    ├── tools/{unsquashfs, lib/*.dylib}
    └── sim_ed25519
```

应用为 ad-hoc 签名，DMG 为 UDZO 压缩镜像，内含 `/Applications` 快捷方式。
