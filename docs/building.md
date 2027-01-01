# 构建与打包

## 1. 依赖

- macOS 12+、Xcode 命令行工具（`swift`、`clang`、`codesign`、`hdiutil`、`sips`）
- `/Applications/UTM.app`（借用 `Contents/Frameworks` 中的 QEMU framework 与 `Contents/Resources/qemu`）
- Homebrew `unsquashfs`：`brew install squashfs`
- 自备 `VM_DIR`：`zImage`、`vexpress-v2p-ca9.dtb`
- 编译 guest：Docker 容器 `zlink-build`（`arm-linux-gnueabihf-gcc-12` + 目标 sysroot `/work/work/ae5i_libs/rootfs`），或本机交叉工具链并设置 `SYSROOT`
- **不再需要 SSH 私钥 / dropbear / authorized_keys**

仓库不内置任何固件 BIN、内核或 initramfs；`platform/` 是模拟器平台运行支撑文件（busybox、ipcshim、`etc/ae5i-sim/*.conf`），使用前请确认你对这些运行时文件拥有合法使用权。
属性区 `/dev/__properties__` 与 `/dev/socket/property_service` 由 guest init 运行时按固件 `libcutils.so` 的布局/协议生成，不再需要静态 `__properties__.bin` 或 `fakeprop.so`。

## 2. 编译 guest 运行时

```bash
./scripts/build_guest.sh
# 等价于在 guest/ 下用 Docker zlink-build 执行 make guest
```

产物在 `build/guest/rootfs/`：
- `init`
- `usr/local/lib/libae5i_sim_core.so`
- `usr/local/lib/ae5i-sim/plugins/libae5i_sim_*.so`（cfcp/switches/hall/controller/battery/thermals/abs_tcs/tpms/telemetry/iphone_notify/keyinject）
- `triggers/*.json`（由各插件 `manifest.json` 自动生成）

## 3. 编译 Host（Swift）

```bash
swift build --package-path host/AE5iViewer -c debug
swift build --package-path host/AE5iViewer -c release
```

调试二进制运行需显式指定虚拟机目录与 QEMULauncher：

```bash
AE5I_SIM_VM_DIR=/path/to/AE5I_QEMU_Mac \
AE5I_SIM_QEMU_LAUNCHER=$PWD/build/tools/QEMULauncher \
AE5I_FIRMWARE_BIN=/path/to/firmware.BIN \
AE5I_AUTOSTART=1 \
host/AE5iViewer/.build/debug/AE5iViewer
```

（`build/tools/QEMULauncher` 由 `package_dmg.sh` 或 `clang -O2 -o build/tools/QEMULauncher host/tools/qemu_launcher.c` 生成。）

## 4. 一条命令打包 APP + DMG

```bash
export VM_DIR=/path/to/vm            # 含 zImage、vexpress-v2p-ca9.dtb
export UTM_CONTENTS=/Applications/UTM.app/Contents
export UNSQUASHFS=/opt/homebrew/bin/unsquashfs
./scripts/package_dmg.sh
```

脚本步骤：
1. `scripts/build_guest.sh` 编译 guest 运行时
2. `swift build -c release` 编译 Host
3. 拷贝 `platform/` 到 staging（剔除任何残留 dropbear/root 文件）
4. 组装 `dist/AE5i 模拟器.app`：Host 二进制、Info.plist、AppIcon.icns、QEMULauncher、UTM QEMU frameworks、仅 `zImage`+DTB、`Resources/qemu`、`Resources/sim-runtime`（init/core/plugins/triggers）、`Resources/platform`（含 `etc/ae5i-sim` 配置）、`unsquashfs` 及 dylib
5. ad-hoc 签名并校验
6. 生成 `dist/AE5i-Simulator-macOS-arm64.dmg`（含车图标与 Applications 快捷方式）

产物不含任何固件 BIN、initramfs、bootanim_preview 或模拟器注入 SSH。

## 5. 运行时路径与环境变量

| 变量 | 用途 |
|---|---|
| `AE5I_SIM_VM_DIR` | 覆盖 VM 目录（zImage/DTB，开发期也用于找 bootanim_preview） |
| `AE5I_SIM_RUNTIME_DIR` | 覆盖模拟器运行时（init/core/plugins/triggers） |
| `AE5I_SIM_PLATFORM_DIR` | 覆盖平台文件目录 |
| `AE5I_SIM_QEMU_LAUNCHER` | 覆盖 QEMULauncher 路径 |
| `AE5I_SIM_QEMU_LIB_DIR` | 覆盖 QEMU 动态库目录 |
| `AE5I_SIM_FRAMEWORKS_DIR` | 覆盖 QEMU framework 目录 |
| `AE5I_SIM_TOOLS_DIR` | 覆盖 unsquashfs 目录 |
| `AE5I_FIRMWARE_BIN` | 启动时自动准备并加载固件 |
| `AE5I_AUTOSTART=1` | 固件准备完成后自动开机 |
| `AE5I_SELFTEST=1` | 自动测试：解 P → 油门 60% → 截图 → 按键 → 触发器 → 长按降档倒车 R → 松手恢复 |
| `AE5I_UITEST=1` | 合成 NSEvent 驱动真实按钮/滑块：解 P、油门回零、定速巡航、刹车即时触发/失焦取消、VNC 刷新延迟 |
| `AE5I_START_TAB=vcu` | 启动后直接切到「控制器 · VCU」页 |

## 6. 自测与验收

```bash
rm -f /tmp/selftest_*.png
AE5I_SIM_VM_DIR=/path/to/AE5I_QEMU_Mac \
AE5I_SIM_QEMU_LAUNCHER=$PWD/build/tools/QEMULauncher \
AE5I_FIRMWARE_BIN=/path/to/WS.2.81_qt_ui_assets.BIN \
AE5I_AUTOSTART=1 AE5I_SELFTEST=1 \
host/AE5iViewer/.build/debug/AE5iViewer > /tmp/selftest.log 2>&1 &
sleep 45
```

日志应包含：
- `started qemu firmware=...`
- `vnc frame stream connected (RFB raw updates)`
- `sim control connected (serial ttyAMA2)`
- `boot preview start frames=19` → `first_frame -> live streaming`
- `selftest ready controlReady=true streaming=true`
- `selftest telemetry speed=... power=... voltage=... current=...`
- `selftest trigger telemetry phone_notify=1.00`
- `selftest long-press gear=5 expect=5` → `selftest release gear=2 expect=2`

生成 `/tmp/selftest_throttle.png`（油门后仪表显示速度/功率）、`/tmp/selftest_key.png`（按键切页）、`/tmp/selftest_reverse.png`（倒车 R）。

## 7. QEMU 启动参数要点

```
-M vexpress-a9 -cpu cortex-a9 -smp 1 -m 512M
-kernel zImage -dtb vexpress-v2p-ca9.dtb -initrd <合成 initramfs>
-append "console=ttyAMA0,115200 root=/dev/ram rdinit=/init ... qwait_scale=0 quiet loglevel=0 qzui=0 qearly=0 qcfcpsim=1"
-display none -vnc unix:/tmp/ae5i-view-vnc.sock
-monitor unix:/tmp/ae5i-mon.sock  -monitor unix:/tmp/ae5i-view.sock
-serial file:/tmp/ae5i-console.log       # ttyAMA0 内核/控制台日志
-serial unix:/tmp/ae5i-ser1.sock         # ttyAMA1 调试 shell
-serial unix:/tmp/ae5i-ser2.sock         # ttyAMA2 simctl 控制/遥测（Host SimControlClient）
-net nic,model=lan9118 -net user,hostfwd=tcp:127.0.0.1:2222-:22
-device virtio-rng-device
```

不再传 `qssh=1`，不再注入 dropbear。2222 只是 QEMU 用户网转发：固件用户态自带 sshd 时才能连；若固件自带 sshd，可用 `ssh -p 2222 root@127.0.0.1` 调试（密码/密钥由固件决定）。

## 8. 修改默认硬件参数

编辑 `platform/etc/ae5i-sim/` 下配置后重新打包：
- `battery.conf`：初始 SOC / 续航 / 容量 / 温度 / 内阻
- `thermals.conf`：环境 / 电机 / 控制器温度
- `abs_tcs.conf`：ABS/TCS 存在与故障/关闭
- `tpms.conf`：前后胎压 kPa、胎温 ℃、状态
- `hall.conf`：霍尔电压范围与滤波
- `controller.conf`：各档位限速/功率等

运行时临时覆盖：在 guest 的 `/tmp/sp/config/<id>.conf` 放同名配置（例如通过外部调试串口写入）。

## 9. 新增插件/触发器

见 [driver-plugin-api.md](driver-plugin-api.md)。简表：
- 插件源码：`guest/plugins/<id>/<name>_plugin.c`
- 默认配置：`platform/etc/ae5i-sim/<id>.conf`
- 触发器按钮：`guest/plugins/<id>/manifest.json`
- 构建列表：`guest/Makefile` 的 `PLUGINS`

## 一键验证门禁（改运行时后先跑这一条）

```bash
./scripts/verify.sh            # 快速：构建 guest(零警告；-Werror=format-truncation) + 主机单测 + stock/v025/trigger-order 回归
./scripts/verify.sh --full     # 完整：再跑毒包 poison 用例（约 +40s）
./scripts/verify.sh --full --package  # 顺带重打 dist App/DMG
./scripts/verify.sh --skip-build      # 跳过 guest 构建
./scripts/verify.sh --skip-regression # 只跑主机单测（无 GUI 环境）
```

- 任一步失败即返回非 0，并在结尾汇总失败项与日志目录（默认 `/tmp/ae5i-regression`，含 `build_guest.log` / `host/run.log` / `boot_regression.log` / `*.console.log`）。
- 构建阶段若出现任何 `warning:` 也判失败（目前 init 禁用 `-Wformat-truncation` 告警回归）。
- 回归会启动/退出模拟器、独占 `/tmp/ae5i-*.sock`，请先退出手工打开的模拟器；需要正常 GUI 会话。

## 主机侧单测

不依赖 QEMU/固件，可直接在 macOS/Linux 主机运行：

```bash
tests/host/run.sh
```

覆盖：属性区 trie 与固件 libcutils 查找算法一致性（含跨进程 mmap 可见性、参考实现交叉验证）、属性服务语义（ro 只写一次 / persist 落盘恢复 / ctl.start|stop / 命名校验 / 容量溢出）、init.rc 解析器（service 选项、默认 class、property 通配、`${prop}`、laterc 语法、export 容量、溢出告警）。

模拟器级回归（需要已构建的 App 与固件 BIN，会启动/退出模拟器）：

```bash
tests/sim/boot_regression.sh
```

覆盖：stock / v0.25 / 毒包启动、`sdk_laterc/app_laterc` 加载与 `SP_CONFIG_MODEL_GEMINI_PROJECT_CODE=AE5I`、毒包 `open #2 -> POISON` + 4 次退避重启后 `Launcher crash loop disabled`；v0.25 用例还会用 guest 内固件自带的 `getprop/setprop` 跑 `tests/sim/guest_props_probe.py`（跨进程读写、ro 只写一次、`ctl.stop/start` 与 `init.svc.*` 状态、Launcher `/proc/<pid>/environ` 的 `SP_CONFIG_MODEL_*`）；另有一个 synthetic `init.rc`（经 `AE5I_SIM_PLATFORM_DIR` 覆盖 `/init.rc`）验证 `late-init → trigger early-boot/boot` 后 qinit 外部序列跳过不重复、运行期属性动作再 `trigger boot` 仍可重复执行；v025 还断言 NVM profile 自动识别 `cfmoto_8368_U_5_inch_cfg`；并跑 `tests/sim/cfcp_probe.py`（guest 内 `/usr/local/bin/cfcp_probe`，来自 `build/guest/rootfs`，`LD_PRELOAD` 核心库且 `AE5I_SIM_ONLY=cfcp`）做 CFCP ioctl 端到端：`0x4566`（主 fd 坏指针 EFAULT / 合法 0x208 缓冲返回 0；毒 fd 坏指针 EFAULT 且进程存活；毒 fd 合法缓冲复刻原厂 `private_data+9` 写 oops，进程被 SIGSEGV 终止、shell 退出码 139）、TX `0x4512/0x4522` 与 UPGRADE `0x4544` 坏指针 EFAULT（对应 `copy_from_user` 失败，不直接解引用）、UPGRADE 可读但帧头非法 EINVAL；并断言 console 出现对应 `[cfcp-sim]` 日志。正式 App 的 `sim-runtime` 不含该探针（`package_dmg.sh` 显式删除），回归经 `AE5I_SIM_RUNTIME_DIR` 从构建目录注入。
