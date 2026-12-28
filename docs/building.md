# 构建与打包

## 1. 前置

- macOS 12+（Apple Silicon）、Xcode Command Line Tools
- Docker（可选；用于 guest ARM 交叉编译，容器默认名 `zlink-build`）
- 或本机 `arm-linux-gnueabihf-gcc-12` + 目标 ARM sysroot（含 glibc/Qt 库）
- `/Applications/UTM.app`（提供 QEMU frameworks 与 qemu 运行库）
- Homebrew `unsquashfs`
- 外部文件：基础 initramfs、`zImage`、DTB、开机动画预览图；SSH 调试私钥

参考 `configs/local.env.example` 设置环境变量。

## 2. guest 侧编译

```bash
./scripts/build_guest.sh
```

- 默认寻找 Docker 容器 `zlink-build`：把 `guest/` 拷入容器 `/tmp/ae5i-sim-src/guest`，以 `SYSROOT=/work/work/ae5i_libs/rootfs` 编译，拷贝回 `build/guest/rootfs` 和 `build/guest/example/`。
- 也可以通过 `AE5I_USE_LOCAL=1 CROSS_COMPILE=arm-linux-gnueabihf- SYSROOT=/path/to/sysroot ./scripts/build_guest.sh` 使用本机工具链。
- 产物：
  - `build/guest/rootfs/init`
  - `build/guest/rootfs/usr/local/lib/libae5i_sim_core.so`
  - `build/guest/rootfs/usr/local/lib/ae5i-sim/plugins/libae5i_sim_cfcp.so`
  - `build/guest/rootfs/usr/local/lib/ae5i-sim/plugins/libae5i_sim_keyinject.so`
  - `build/guest/example/libae5i_sim_example_sensor.so`（模板，不默认装入镜像）

## 3. 生成模拟器 initramfs

```bash
python3 scripts/overlay_initramfs.py \
  --base "$BASE_INITRAMFS" \
  --root build/guest/rootfs \
  --out build/initramfs.cpio
```

脚本以 newc CPIO 追加：
- `init`（替换基础镜像里的 `/init`）
- `usr/local/lib/libae5i_sim_core.so`
- `usr/local/lib/ae5i-sim/plugins/*.so`

基础镜像的其它文件保持不变。基础镜像必须来自目标固件的 userspace（含 Qt Launcher 与系统服务），脚本不负责生成它。

## 4. Host 编译

```bash
swift build --package-path host/AE5iViewer -c release
clang -O2 -o build/tools/QEMULauncher host/tools/qemu_launcher.c
```

Host 支持以下环境变量覆盖路径（便于开发调试）：

| 变量 | 说明 |
|---|---|
| `AE5I_SIM_VM_DIR` | 含 zImage/DTB/initramfs/bootanim_preview 的目录 |
| `AE5I_SIM_FRAMEWORKS_DIR` | 含 `qemu-arm-softmmu.framework` 与 `QEMULauncher` 的目录 |
| `AE5I_SIM_QEMU_LAUNCHER` | QEMULauncher 可执行路径 |
| `AE5I_SIM_QEMU_LIB_DIR` | QEMU 运行库目录（默认 `/Applications/UTM.app/Contents/Resources/qemu`） |
| `AE5I_SIM_TOOLS_DIR` | 含 `unsquashfs` 的目录 |

## 5. 打包 APP 与 DMG

```bash
export BASE_INITRAMFS="$PWD/external/initramfs.cpio"
export VM_DIR="$PWD/external/vm"
export SSH_KEY="$HOME/.ssh/ae5i_qemu_ed25519"
./scripts/package_dmg.sh
```

输出：`dist/AE5i 模拟器.app`、`dist/AE5i-Simulator-macOS-arm64.dmg`。

打包脚本步骤：
1. 编译 guest（若未编译则自动调用 `build_guest.sh`）。
2. 生成 `build/initramfs.cpio`。
3. `swift build -c release`。
4. 组装 `.app`：Swift 可执行文件、Info.plist、自编译 `QEMULauncher`、UTM 的 24 个 QEMU framework、内核/DTB/initramfs/预览图、unsquashfs 及其 Homebrew 依赖 dylib、SSH 私钥。
5. ad-hoc `codesign --deep` 并校验。
6. 生成 DMG（UDZO）与 `/Applications` 快捷方式。

## 6. 启动参数（调试用）

QEMU 参数由 `host/AE5iViewer/Sources/AE5iViewer/Core/QEMUController.swift` 生成，核心为：

```
-M vexpress-a9 -cpu cortex-a9 -smp 1 -m 512M
-kernel zImage -dtb vexpress-v2p-ca9.dtb -initrd initramfs.cpio
-append "console=ttyAMA0,115200 root=/dev/ram rdinit=/init ... qcfcpsim=2"
-icount shift=0,align=off,sleep=off -display none
```

`qcfcpsim` 控制 CFCP 初始模式；Host 之后会按界面选择通过状态文件调整。

## 7. 自测与日志

- Host 启动后会自动等待首帧，可用应用内「截屏」或自测模式验证。
- 通过 SSH 查看 guest：
  ```bash
  ssh -i ~/.ssh/ae5i_qemu_ed25519 -p 2222 -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null root@127.0.0.1 \
      'ls -l /tmp/sp /tmp/sp/log; cat /tmp/sp/log/ae5i-sim-core.log; tail -n 50 /tmp/sp/log/cfcp-driver-sim.log'
  ```
- `AE5I_SIM_DISABLE=cfcp` 可用于对照验证；`AE5_CFCP_SIM=1` 用于复现原厂毒 fd 卡死问题。
