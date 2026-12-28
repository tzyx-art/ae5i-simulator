# 构建与打包

## 1. 前置

- macOS 12+（Apple Silicon）、Xcode Command Line Tools
- Docker（可选；用于 guest ARM 交叉编译，容器默认名 `zlink-build`）
- 或本机 `arm-linux-gnueabihf-gcc-12` + 目标 ARM sysroot（含 glibc/Qt 库）
- `/Applications/UTM.app`（提供 QEMU frameworks 与 qemu 运行库）
- Homebrew `unsquashfs`
- `VM_DIR`：含 `zImage`、`vexpress-v2p-ca9.dtb`
- SSH 调试私钥 `~/.ssh/ae5i_qemu_ed25519`（或 `SSH_KEY` 覆盖）

参考 `configs/local.env.example` 设置环境变量。

仓库不内置任何固件 BIN、内核或 initramfs；`platform/` 是模拟器的平台运行支撑文件（busybox、dropbear、fakeprop/ipcshim、SSH 公钥、`__properties__.bin`、拉丁后备字体），使用前请确认你对这些运行时文件拥有合法使用权。

## 2. guest 侧编译

```bash
./scripts/build_guest.sh
```

- 默认使用 Docker 容器 `zlink-build`：把 `guest/` 拷入容器编译后拷贝回 `build/guest/rootfs`。
- 也可以 `AE5I_USE_LOCAL=1 CROSS_COMPILE=arm-linux-gnueabihf- SYSROOT=/path/to/sysroot ./scripts/build_guest.sh`。
- 产物：
  - `build/guest/rootfs/init`
  - `build/guest/rootfs/usr/local/lib/libae5i_sim_core.so`
  - `build/guest/rootfs/usr/local/lib/ae5i-sim/plugins/libae5i_sim_cfcp.so`
  - `build/guest/rootfs/usr/local/lib/ae5i-sim/plugins/libae5i_sim_keyinject.so`
  - `build/guest/example/libae5i_sim_example_sensor.so`（模板，不默认装入镜像）

## 3. Host 编译

```bash
swift build --package-path host/AE5iViewer -c release
clang -O2 -o build/tools/QEMULauncher host/tools/qemu_launcher.c
```

Host 支持以下环境变量覆盖路径（便于开发调试）：

| 变量 | 说明 |
|---|---|
| `AE5I_SIM_VM_DIR` | 含 `zImage`、`vexpress-v2p-ca9.dtb` 的目录 |
| `AE5I_SIM_FRAMEWORKS_DIR` | 含 QEMU framework 与 `QEMULauncher` 的目录 |
| `AE5I_SIM_QEMU_LAUNCHER` | QEMULauncher 可执行路径 |
| `AE5I_SIM_QEMU_LIB_DIR` | QEMU 运行库目录（默认 `/Applications/UTM.app/Contents/Resources/qemu`） |
| `AE5I_SIM_TOOLS_DIR` | 含 `unsquashfs` 的目录 |
| `AE5I_FIRMWARE_BIN` | 自动载入的固件 BIN 路径 |
| `AE5I_AUTOSTART=1` | 载入后自动开机 |
| `AE5I_BOOT_MODE=1\|2` | 1=真实固件模式，2=假数据模式 |
| `AE5I_SELFTEST=1` | 等待真实 UI 首帧后自动执行按键/油门/倒车自测 |

## 4. 打包 APP 与 DMG

```bash
export VM_DIR=/path/to/vm
export SSH_KEY="$HOME/.ssh/ae5i_qemu_ed25519"
./scripts/package_dmg.sh
```

输出：`dist/AE5i 模拟器.app`、`dist/AE5i-Simulator-macOS-arm64.dmg`。

打包脚本步骤（7 步）：
1. 编译 guest（`scripts/build_guest.sh`）。
2. 编译 Swift Host（SwiftPM release）。
3. 准备平台运行文件与 `authorized_keys`（由 `SSH_KEY` 公钥生成）。
4. 组装 `.app`：Swift 可执行文件、Info.plist、2D 冰蓝车图标、`QEMULauncher`、UTM 的 24 个 QEMU framework、仅 `zImage`/DTB、qemu 运行库、`sim-runtime`、`platform`、`unsquashfs` 及依赖 dylib、调试 SSH 私钥。
5. ad-hoc `codesign --deep` 并校验。
6. 准备 DMG 内容（`/Applications` 快捷方式与卷图标）。
7. 生成 UDZO DMG。

APP 内**不含任何固件 BIN 或 initramfs**；initramfs 在运行时由用户选择的 BIN 解包合成。

## 5. 启动参数（调试用）

QEMU 参数由 `Core/QEMUController.swift` 生成，核心为：

```
-M vexpress-a9 -cpu cortex-a9 -smp 1 -m 512M
-kernel zImage -dtb vexpress-v2p-ca9.dtb -initrd <合成后的 initramfs.cpio>
-append "console=ttyAMA0,115200 root=/dev/ram rdinit=/init ... qssh=1 qzui=0 qearly=0 qcfcpsim=<1|2>"
-icount shift=0,align=off,sleep=off -display none
-net nic,model=lan9118 -net user,hostfwd=tcp:127.0.0.1:2222-:22
```

`qcfcpsim=1` 对应真实固件模式（复现原厂二次 open 毒 fd），`qcfcpsim=2` 对应假数据模式（兼容交互）。

## 6. 自测与日志

- 应用内「截屏 PNG」可保存当前仪表画面到桌面；`AE5I_SELFTEST=1` 自动保存 `/tmp/selftest_{throttle,key,reverse}.png`。
- 通过 SSH 查看 guest：
  ```bash
  ssh -i ~/.ssh/ae5i_qemu_ed25519 -p 2222 -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null root@127.0.0.1 \
      'ls -l /tmp/sp/log; cat /tmp/sp/log/ae5i-sim-core.log; tail -n 50 /tmp/sp/log/cfcp-driver-sim.log; tail -n 30 /tmp/sp/log/keyinject.log'
  ```
- 常见日志：
  - `/tmp/sp/media/flash/userdata/zlink/zui2.log`（zlink qt-ui 固件自身日志）
  - `/tmp/sp/log/launcher.log`、`/tmp/sp/log/cfcp-driver-sim.log`、`/tmp/sp/log/keyinject.log`
- `AE5I_SIM_DISABLE=cfcp` 可用于对照验证；`AE5_CFCP_SIM=1` 用于复现原厂毒 fd 卡死问题。
