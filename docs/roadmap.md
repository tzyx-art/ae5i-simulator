# Roadmap / 明确推迟项

更新时间：2027-01-01

## 已落地（本轮）

- 一键门禁：`scripts/verify.sh`（quick / `--full` / `--package`）。
- init 构建零 `-Wformat-truncation`，`-Werror=format-truncation` 上闸。
- NVM 默认夹具按平台 profile 选择（`qnvm_profile=` / `appinfo.rc` `PLATFORM_CFG` 自动识别）。
- 其余 `exec` 工具/脚本审计（`mdev -s`、`insmod_wifi_driver.sh`、`usb_*`、`volume_control`、`device_control`）。
- qinit 在同步 `exec` / `msleep` / `wait` 等待期间继续服务属性 socket。
- CFCP 小版本：active-open 引用计数与 close 语义、0x4512/0x4522/0x4532 TX（用户缓冲先校验可读，NULL/野指针 → -EFAULT，模拟 copy_from_user）、0x4545 毒 fd oops、0x4566（先 copy_from_user(0x208) 成功后同样写 private_data+9 → 毒 fd oops；失败 EFAULT 不碰 private_data）、0x4544 upgrade（用户帧先校验可读 → 坏指针 EFAULT，可读但帧头/校验和非法 EINVAL）、未知 cmd 按原厂返回 0，host 单测 `test_cfcp`（refcount/open/ioctl 分类共用同一 inline 实现）；guest 端到端探针 `/usr/local/bin/cfcp_probe` + `tests/sim/cfcp_probe.py` 覆盖 `0x4566` 主/毒 fd 的 EFAULT 与 SIGSEGV 路径、`tx-bad`、`upgrade-bad`（v025 回归内置，正式 App 的 sim-runtime 不含该探针）。

## 明确推迟（Deferred）

1. **原厂 `/bin/init` 运行 spike（1–2 天时间盒）**  
   在现有 vexpress 内核上尝试用原厂固件 rootfs 的 `/init -> bin/init`（56KB glibc ELF）取代 qinit 的 init.rc/服务/属性层。  
   已验证前提：overlay 已含 `/bin/init` 与固件 glibc；关键风险是原厂 init 自身接管属性服务与 /dev/__properties__、qinit 的 `LD_PRELOAD` 插件注入必须另行解决、`init.platform.rc` 的 squashfs/yaffs2 mount 在 QEMU 无对应块设备。  
   触发条件：需要原厂 init.rc 语义作为 oracle，或需要长期通用固件兼容时再开限时支线；默认继续使用 qinit。

2. **通用 init.rc 服务选项（`user/group`、`socket`、`umask`、`seclabel`、`onrestart`、`critical`）**  
   AE5i 的 SW/WS init.rc 实际只使用 `user root`，以上选项当前零使用；等有明确的第三方/通用固件需求再实现，避免无需求扩写。

3. **完整 Wi‑Fi / wlan0 真驱动仿真**  
   vexpress 内核无法加载 mach-gemini 的 `spsdc.ko`/`8733bs.ko`；不采用替换固件 `nw_control` 二进制的方式冒充硬件。当前只保留审计与平台边界记录；真正的 Wi‑Fi 需单独立项评估虚拟 Wi‑Fi 硬件后端/内核方案。已知现象：停止 `nwserver` 时 v025 Launcher 会触发 `WifiManager.cpp:546 getSupplicantApAttr` 断言，探针已改用 `logserver` 做 ctl 测试。

4. **CFCP 跨进程全局 refcount**  
   cfcp 插件随 `libae5i_sim_core.so` 注入，只加载在 Launcher 进程；`g_active_opens` 是进程内静态，和原厂驱动的内核全局 refcount 不同（其他服务走 `ota_hook` 的 cfcp 桩）。当前 poisons 固件场景（同一进程两次 open）不依赖跨进程；若要覆盖多进程并发 open/close 或非 Launcher 进程的 cfcp 访问，需要把 refcount/poison 状态放到 `/tmp/sp` 共享文件 + 锁，并评估其他服务进程接入的真实性。

5. **NVM 持久化未建模**  
   真机 `/media/flash/nvm` 是独立 yaffs2 持久分区；模拟器里它只是 initramfs（tmpfs）目录，qinit 每次启动从 `platform/etc/ae5i-sim/nvm/<profile>` 播种（已存在不覆盖）。因此固件对 NVM 的写入（回写 `btlib.ini`、`softap.conf`、`peer_devices.txt` 等）重启即失，也会让“首次探测分支写 NVM”永远走不到。若以后需要验证跨重启 NVM 行为，需像 userdata 一样给 `nvm` 挂 9p 宿主持久目录（保留已有的不覆盖，缺的再从夹具补），并增加关闭播种的开关。

## 不做

- **原厂 Linux 4.9.217 mach-gemini 内核 / QEMU machine 移植**：成本过高且当前用户态/插件路线已覆盖主要目标；除非必须运行原厂 `.ko`/内核态动作，否则不启动。
