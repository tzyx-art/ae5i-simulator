# AE5i 模拟器 Agent 调试指南

本文面向需要自动排查「所选固件在模拟器里为什么异常」的 AI Agent / 脚本。目标：不用看 GUI、不靠猜，通过本机 HTTP 或 MCP 获取**状态、三路日志、仪表截图、遥测**，并可注入物理输入复现问题。

> 高保真原则：模拟器不伪造固件行为、不注入演示 UI、不替固件启动 sshd。面板按钮只是修改物理插件（开关量 / 霍尔 / 电池 / 控制器）的值，再经 MCU/CFCP 链路送给固件。

## 1. 快速连通

模拟器启动后自动监听 `127.0.0.1` 的 HTTP 调试端口：

- 默认 `19353`，可用环境变量 `AE5I_DEBUG_PORT=<port>` 指定；若 >19353 的默认端口被占用会顺延。
- 实际端口写入 `/tmp/ae5i-debug.port`。**脚本必须先读这个文件**，不要写死端口。

```bash
P=$(cat /tmp/ae5i-debug.port)
curl -s http://127.0.0.1:$P/health
# {"ok":true,"service":"ae5i-simulator-debug","port":19353,"endpoints":[...]}
```

全部端点也支持加 `/api` 前缀（例如 `/api/state`）。

## 2. 四个核心端点

| 端点 | 用途 | 示例 |
|---|---|---|
| `GET /health` | 确认调试服务存活，拿端口 | `curl -s http://127.0.0.1:$P/health` |
| `GET /state`（或 `/status`） | 运行状态、Host 物理输入 state、遥测、控制器/电池配置 | `curl -s http://127.0.0.1:$P/state \| jq .` |
| `GET /telemetry` | 仅 guest 遥测 `key=value` 转 JSON | `curl -s http://127.0.0.1:$P/telemetry \| jq .` |
| `GET /logs?source=all\|host\|console\|qemu&lines=200&grep=xxx` | 三路日志尾部检索 | `curl -s "http://127.0.0.1:$P/logs?source=console&lines=200&grep=cfcp"` |
| `GET /screenshot.png`（或 `/screenshot`） | 最新 VNC 仪表帧，1024×600 PNG；无帧返回 503 | `curl -s -o /tmp/shot.png http://127.0.0.1:$P/screenshot.png && open /tmp/shot.png` |
| `POST /input` | 注入物理输入（与鼠标点击等价） | 见第 4 节 |
| `POST /config` | 热更新控制器/电池参数（控制器范围：最高车速≤500km/h、最高转速≤6000rpm、相电流/母线电流≤5000A） | `{"plugin":"controller","values":{"max_speed_kph":80,"max_rpm":1000}}` |

### 三路日志怎么选

| source | 文件/来源 | 排查什么 |
|---|---|---|
| `host` | `/tmp/ae5i-host.log` | Swift Host 状态机：串口控制通道、VNC 连接、固件加载/合成、QEMU 启动参数、Launcher 退出检测、调试端口 |
| `console` | `/tmp/ae5i-console.log` | guest Linux 串口：init 启动、插件加载、`/tmp/sp/controls`、固件用户态 stderr、CFCP/MCU、Launcher 输出 |
| `qemu` | `/tmp/ae5i-qemu.log` | QEMU 自身报错（framework 加载失败、sock/串口占用、CPU 异常） |

`lines` 范围 `1..2000`，默认 200，取文件尾部最多 512 KiB。`grep` 不区分大小写，在当前尾部结果里做子串过滤。

> 若怀疑日志被截断：先不传 `grep`，拉 `lines=2000` 看完整尾部，再针对性 grep。

## 3. `/state` 关键字段

| 字段 | 含义 / 判读 |
|---|---|
| `qemuRunning` / `qemuPid` | QEMU 进程是否活着 |
| `streaming` / `vncReady` / `vncHasFrame` / `vncFrameSeq` | VNC 是否出帧；`vncFrameSeq` 是否随时间增长可判断画面是否卡死 |
| `controlReady` | Host 与 guest 串口控制通道（`/dev/ttyAMA2` ↔ `/tmp/ae5i-ser2.sock`）是否就绪。未就绪时输入不会到达固件，先查 host/console 日志 |
| `firmware` / `firmwareOverlay` / `overlayBuilding` | 所选 BIN、合成 initramfs 路径、是否仍在合成 |
| `selectedTab` | 0 仪表 / 1 控制器 / 2 电池 |
| `status` | Host 状态栏文字（如启动失败原因、Launcher 已退出） |
| `modeText` | 状态栏右上「平台：AE5i · 完全仿真 · 监听 …」文案（实时 TCP 监听端口） |
| `listenPorts` / `listenPortsKnown` | guest init 扫描 `/proc/net/tcp{,6}` 上报的当前 TCP LISTEN 端口（升序）；`known=false` 表示本轮尚未收到首次上报 |
| `gearState` / `gearBeforeReverse` | 档位：0 P / 1 经济 E / 2 街道 D / 3 运动 S / 4 助力 A / 5 倒车 R；长按降档进 R 后记住原档位 |
| `cruiseOn` / `leftBrakeOn` / `rightBrakeOn` / `throttleSlider` / `throttleReturning` | 当前物理输入状态 |
| `controllerConfig` / `batteryConfig` | Host 侧插件参数表（实时下发给 guest `.conf`） |
| `state` | Host 写入 `/tmp/sp/controls` 的原始键值（throttle/brake/gear/high_beam/turn_left/...） |
| `telemetry` | guest telemetry 插件经串口回传的 `key=value`，字段见第 6 节 |

**画面是否卡死不要只看截图**：间隔 1 秒取两次 `/state`，比较 `vncFrameSeq`、`vncHasFrame` 以及日志尾部是否增长。

## 4. 注入物理输入（POST /input）

请求体必须是 JSON 对象，可同时带 `action` 和 `state`。

```bash
P=$(cat /tmp/ae5i-debug.port)
# 动作：等价于点击/按下-松开对应面板控件
curl -s -X POST -H 'Content-Type: application/json' \
  -d '{"action":"turn_left"}' http://127.0.0.1:$P/input

# 状态：直接改物理插件值并立即下发（allowed keys 外的键会被忽略）
curl -s -X POST -H 'Content-Type: application/json' \
  -d '{"state":{"throttle":"60","gear":2}}' http://127.0.0.1:$P/input
```

支持的 `action`：

- `start`（解除 P 档）、`cruise`（切换定速巡航）
- `turn_left`、`turn_right`、`hazard`、`high_beam`、`low_beam`
- `gear_up`、`gear_down`（进入 R 需像 UI 一样长按；单次 `gear_down` 只降一档）
- `brake_left_down` / `brake_left_up`、`brake_right_down` / `brake_right_up`
- `focus_loss`（模拟失焦，取消刹车/倒车长按/下+SET 组合键等保持项）
- `rescue_combo_down` / `rescue_combo_up`（等价按住/松开左手「按住 10 秒：下 + SET（10086）」按钮：先按下下、0.5s 后再按 SET，松开先松 SET 隔 80ms 再松下）

支持的 `state` 键：`throttle`(0..100)、`brake`(0/1)、`gear`(0..5)、`drive_mode`、`auto_hold`、`big_light`、`pos_light`、`high_beam`、`turn_left`、`turn_right`、`hazard`、`ready`、`auto_lamp`、`cruise`(0/1)。

响应会返回 `applied`、`status`、`state` 及 `warning`（未知 action / 空请求）。**判断是否生效**：看响应里的 `state`，再等 0.5–1 秒查 `/telemetry` 与 `/screenshot.png`。

### 热更新控制器/电池参数

控制器可调上限已放宽到：**最高车速 500 km/h、电机最高转速 6000 rpm、相/母线电流上限 5000 A**（默认仍是 AE5i Pro 原厂 47 km/h、600 rpm、23 A、35 A；极端值仅用于压力测试/探索固件表显上限，不代表实车）。CFCP 协议速度字已支持到 500 km/h。

```bash
# 模拟改装控制器突破默认 50km/h 天花板：4 个上限要一起调大
curl -s -X POST -H 'Content-Type: application/json' -d '{"plugin":"controller","values":{"max_speed_kph":80,"max_rpm":1000,"max_phase_current_a":50,"max_dc_current_a":60}}' http://127.0.0.1:$P/config

# 500 km/h / 6000 rpm / 相电流 5000A / 母线电流 5000A 压力测试
curl -s -X POST -H 'Content-Type: application/json' -d '{"plugin":"controller","values":{"max_speed_kph":500,"max_rpm":6000,"max_phase_current_a":5000,"max_dc_current_a":5000}}' http://127.0.0.1:$P/config
```

响应里的 `config` 是合并后的完整配置；0.45s / 1.1s 后会重发以保证单核 guest 收到。

## 5. 标准排查流程（推荐按顺序）

1. **确认链路**
   - `GET /health` 是否通；
   - `GET /state`：`qemuRunning=true`、`controlReady=true`、`firmware` 是预期 BIN；`streaming` 是否 true。
   - 不通时拉 `logs?source=host&lines=300` 与 `qemu`，优先看 `firmwareOverlay`、QEMU 启动报错、串口 socket 占用。
2. **看日志找根因**
   - 先拉 `source=all&lines=300` 总览；
   - 固件应用/Launcher 问题看 `console`；Host 状态机/VNC 问题看 `host`；进程起不来/异常退出看 `qemu`。
   - 关注关键字：`Launcher exited`、`crash`、`segfault`、`cfcp`、`timeout`、`plugin`、`controlReady`、`VNC`。
   - 如 `status` 显示「Launcher 已退出」，说明固件自身的 Launcher 崩溃/退出，模拟器按原样保留最后一帧——这是**固件缺陷复现**，不是模拟器吞错。
3. **复现输入并对照画面/遥测**
   - 用 `POST /input` 依次执行操作（如 `start` → `throttle=60` → `cruise`）；
   - 每一步后取 `/state` 的 `state`/`telemetry`，并 `GET /screenshot.png` 对照仪表；
   - 画面不动时，检查 `vncFrameSeq` 是否增长、`console` 是否有固件报错。
4. **记录证据**
   - 把 `/state` 关键字段、对应时间段的 `logs` 尾部、最后一张截图保存到工作目录，再下结论。

### 常见症状 → 优先检查

| 症状 | 优先看 |
|---|---|
| 选固件后无法开机 / 合成失败 | `host` 日志、`/state.firmwareOverlay`、`overlayBuilding` |
| 开机后黑屏/停在首帧 | `vncReady/vncHasFrame/vncFrameSeq`、`qemu` 日志、`host` 中 VNC 连接日志 |
| 点击面板按钮无反应 | `controlReady`、`state` 是否变化、`console` 中 simctl/插件日志；灯光/转向类直接调 `POST /input` 的 `action` 排除命中区域问题 |
| 固件 Launcher 崩溃/卡死 | `console` 中 `Launcher exited` 前后、固件 stderr、最后一张截图；确认是否只在特定输入后触发 |
| 车辆无速度/功率 | `/telemetry` 的 `ctrl.*`、`hall.*`、`battery.*`；检查 `gearState` 是否 P 档、`throttle`、控制器配置 `max_speed_kph/max_rpm` |
| 定速巡航不保持 | `state.cruise`、`telemetry` 的 `ctrl.cruise_*`、`cfcp.target_speed_valid`、`hall.throttle_pct` |
| 22 端口连不上 | 属固件用户态能力：固件 rootfs 自带 sshd 才会监听；模拟器不注入 SSH。看 `console` 是否有 sshd 启动，再看 `127.0.0.1:2222` 转发 |
| 电池/控制器数值不合理 | `/telemetry` 与 `controllerConfig`/`batteryConfig`；控制器功率由物理阻力模型计算，见第 6 节 |

## 6. 遥测字段与合理范围（AE5i Pro 默认配置）

常用前缀：`hall.*`、`switch.*`、`ctrl.*`、`battery.*`、`cfcp.*`。

| 关键字段 | 含义 / 预期 |
|---|---|
| `hall.throttle_pct` / `hall.throttle_v` | 油门转把百分比与霍尔电压 |
| `ctrl.speed_kph` | 车速；默认 S 档 47 km/h，D 档 40，E 档 30，A 档 12，R 档 7 |
| `ctrl.rpm` | 轮毂转速 ≈ `speed_kph × 12`（45 km/h ≈ 540 rpm） |
| `ctrl.power_w` | 电池端功率（W）。物理模型：`(滚阻 + 风阻 + 加速惯量) / 效率 + 15W 附件`，总质量 195kg、Crr 0.015、CdA 0.65、效率 0.85。**25 km/h 匀速约 350–450 W，47 km/h 约 1.4–1.6 kW**；不要期待 25 km/h 显示 1.8 kW（旧版线性模型已修复）。加速瞬间会更高、回油门可能小幅负值（能量回收） |
| `ctrl.dc_current_a` | 母线电流 ≈ `power_w / battery.voltage_v`，受 `max_dc_current_a` 限制（默认 35A） |
| `ctrl.phase_current_a` | 相电流估算 ≈ 扭矩(N·m) / 1.0，受 `max_phase_current_a` 限制（默认 23A，额定约 18A） |
| `ctrl.torque_nm` | 轮端扭矩估算；额定约 19 N·m、峰值约 23 N·m |
| `ctrl.max_speed_limit_kph` | 实际 S 档限速 = `min(max_speed_kph, max_rpm / 12)`，默认 `min(47, 50)=47`；看到「转速限制 50 km/h」是因为默认 `max_rpm=600 / 12`，只调最高车速不改转速则仍被 50 卡住 |
| `ctrl.max_power_w` | 系统峰值功率上限 = `min(工作电压×母线电流上限, 相电流上限×1.0×最高转速角速度/0.85)`，默认 ≈1700W；想模拟改装突破 50km/h 需同时调大最高车速、最高转速、相电流、母线电流（仅调母线电流不够，会被相电流/转速限住） |
| `battery.voltage_v/current_a/power_w/soc_pct` | 电池包输出；电流随 `ctrl.power_w` 变化，SOC 极慢积分 |

**控制器参数默认值来源**：极核 AE5i Pro 公开资料——72V、额定 1100W / 峰值 1700W、最高 47 km/h、额定转速 540 rpm、额定/峰值相电流 18A/23A、额定扭矩 19 N·m。这些不是原厂标定，只用于高保真近似；改参数后以 `/telemetry` 实测为准。

**关于「50 km/h 限速」**：这是模拟器控制器插件的物理约束，不是固件下发的限制。默认有两层：① `max_rpm=600`、`rpm_per_kph=12` → 转速上限 50 km/h；② 23A 相电流 × 600rpm × 1/0.85 → 功率上限 1700W（≈50 km/h 平地稳态所需）。把控制器页 4 个参数一起调大（如最高车速 80、最高转速 1000、相电流 50、母线电流 60）即可突破；只拉母线电流会被相电流或转速限制挡住。

### 快速验证功率模型

```bash
P=$(cat /tmp/ae5i-debug.port)
curl -s -X POST -H 'Content-Type: application/json' -d '{"action":"start"}' http://127.0.0.1:$P/input
curl -s -X POST -H 'Content-Type: application/json' -d '{"state":{"gear":2,"throttle":"60"}}' http://127.0.0.1:$P/input
sleep 4
curl -s http://127.0.0.1:$P/telemetry | jq '.telemetry | with_entries(select(.key|startswith("ctrl.") or startswith("battery.")))'
```

预期（D 档 60% 油门，目标约 24 km/h）：稳定后 `ctrl.speed_kph` ≈ 24、`ctrl.power_w` ≈ 350–450、`ctrl.rpm` ≈ 290、`ctrl.phase_current_a` ≈ 9–11。全油门 S 档稳定 45–47 km/h 时 `ctrl.power_w` 约 1.4–1.6 kW。

## 7. MCP 方式（给支持 MCP 的客户端）

零依赖 stdio 桥：`scripts/ae5i-debug-mcp.py`（Python 标准库）。客户端配置示例：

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

工具：

- `sim_status()` — 等价 `GET /health`
- `sim_state()` — 等价 `GET /state`
- `sim_telemetry()` — 等价 `GET /telemetry`
- `sim_logs(source="all", lines=200, grep="")` — 三路日志
- `sim_screenshot()` — 返回/保存最新仪表截图
- `sim_input(action=null, state=null)` — 注入物理输入

端口默认来自 `/tmp/ae5i-debug.port`，也可用 `AE5I_DEBUG_URL` 覆盖。

## 8. 无头/脚本启动与回归

```bash
# 打包 app 带固件自启动（验证用；不要同时运行两份模拟器，会抢 /tmp/ae5i-*.sock）
AE5I_FIRMWARE_BIN=/path/to/GEMINI_PACK.BIN AE5I_AUTOSTART=1 \
  "dist/AE5i 模拟器.app/Contents/MacOS/AE5iViewer"

# 内置自测
AE5I_FIRMWARE_BIN=/path/to/GEMINI_PACK.BIN AE5I_AUTOSTART=1 AE5I_SELFTEST=1 \
  "dist/AE5i 模拟器.app/Contents/MacOS/AE5iViewer"

# UI 合成点击回归（灯光加 AE5I_LAMPTEST=1）
AE5I_FIRMWARE_BIN=/path/to/GEMINI_PACK.BIN AE5I_AUTOSTART=1 AE5I_UITEST=1 AE5I_LAMPTEST=1 \
  "dist/AE5i 模拟器.app/Contents/MacOS/AE5iViewer"
```

调试相关环境变量：`AE5I_DEBUG_PORT`、`AE5I_START_TAB=controller|battery`、`AE5I_SIM_VM_DIR`、`AE5I_SIM_QEMU_LAUNCHER`、`AE5I_SELFTEST_CFG`。

**注意**：若直接运行 `.build/debug/AE5iViewer` 出现 VNC 首帧后不再刷新，这是本地调试可执行的历史环境问题；验证固件/画面请使用 `scripts/package_dmg.sh` 打出的 `.app`。

## 9. 相关源码索引

- 调试 HTTP：`host/AE5iViewer/Sources/AE5iViewer/Core/DebugHTTPServer.swift`、`App/AppDelegate+DebugServer.swift`
- 固件/模拟器 UI 与状态：`App/AppDelegate.swift`、`App/AppDelegate+Runtime.swift`、`App/AppDelegate+Input.swift`
- 控制器模型：`guest/plugins/controller/controller_plugin.c` + 默认参数 `platform/etc/ae5i-sim/controller.conf`
- 电池模型：`guest/plugins/battery/battery_plugin.c` + `platform/etc/ae5i-sim/battery.conf`
- 插件 ABI：`guest/include/ae5i_sim_plugin.h`、`docs/driver-plugin-api.md`
