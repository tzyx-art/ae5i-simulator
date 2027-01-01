# 驱动插件 API（ABI v2）

头文件：`guest/include/ae5i_sim_plugin.h`；通用工具：`guest/include/sim_common.h`。

## 1. 插件类型与入口

| kind | 值 | 说明 |
|---|---|---|
| `AE5I_SIM_PLUGIN_DEVICE` | 1 | 虚拟设备：按路径匹配拦截 `open/read/write/ioctl/close` |
| `AE5I_SIM_PLUGIN_SERVICE` | 2 | 常驻服务：`init` 后执行 `start()`，可创建线程做周期模型 |

插件通过 `AE5I_SIM_PLUGIN_DEFINE(plugin)` 导出唯一符号 `ae5i_sim_plugin_v2`；ABI 版本常量为 `AE5I_SIM_PLUGIN_ABI_VERSION = 2`。

## 2. 插件结构 `ae5i_sim_plugin_t`

```c
typedef struct ae5i_sim_plugin {
    uint32_t abi_version;        // 必须等于 AE5I_SIM_PLUGIN_ABI_VERSION (2)
    const char *id;              // 唯一短名：cfcp / controller / iphone_notify ...
    const char *version;         // 语义版本
    const char *description;
    ae5i_sim_plugin_kind_t kind; // DEVICE / SERVICE
    int priority;                // DEVICE 匹配优先级；SERVICE 初始化排序
    int (*init)(const ae5i_sim_host_t *host);
    const ae5i_device_ops_t *devices;
    size_t device_count;
    int (*start)(void);          // 可为 NULL
    void (*shutdown)(void);      // 可为 NULL

    // ---- v2: 触发器（固件个性化功能）----
    const char *const *triggers; // 可选元数据：支持的 trigger 名
    size_t trigger_count;
    int (*on_trigger)(const char *trigger, const char *arg); // 返回 0 成功
} ae5i_sim_plugin_t;
```

## 3. host 能力 `ae5i_sim_host_t`

- `abi_version`：宿主 ABI 版本。
- `mono_ms()`：单调毫秒。
- `log(tag, fmt, ...)`：写 `{state_dir}/log/ae5i-sim.log` 与 `/dev/console`。
- `getenv(name)`：环境变量。
- `state_dir`：状态目录（默认 `/tmp/sp`，可用 `AE5I_SIM_STATE_DIR` 覆盖）。
- `log_dir`：日志目录（默认 `{state_dir}/log`）。
- `plugin_dir`：插件目录（默认 `/usr/local/lib/ae5i-sim/plugins`）。

### 3.1 进程内命名信号表（插件间唯一通信方式）

| 函数 | 说明 |
|---|---|
| `signal_set(name, value)` | 不存在则注册（最多 192 项），存在则更新；线程安全 |
| `signal_get(name, fallback)` | 取值，不存在返回 fallback |
| `signal_has(name)` | 是否存在 |
| `signal_count()` | 当前信号数量 |
| `signal_name(index)` | 第 index 项名字 |
| `signal_value(index)` | 第 index 项数值 |

约定命名：`switch.*`、`hall.*`、`ctrl.*`、`battery.*`、`sensor.*`、`chassis.*`、`tpms.*`、`phone.*` 等。模型插件只发布自己的信号；`cfcp` 协议桥只读信号拼帧，不反向依赖具体插件实现。

### 3.2 插件配置读取

```c
double config_get_double(const char *plugin_id, const char *key, double fallback);
```

查找顺序：
1. `{state_dir}/config/<plugin_id>.conf`（运行时覆盖，guest 中即 `/tmp/sp/config/`）
2. `/etc/ae5i-sim/<plugin_id>.conf`（打包进去的默认值，来自 `platform/etc/ae5i-sim/`）
3. `fallback`

配置为 `key=value` 行文本，`#` 开头为注释。TPMS、温度、电池初始 SOC、ABS/TCS 开关、霍尔电压范围、控制器限速等默认值都走配置；传感器类不要做成 Host 面板开关。

## 4. 设备操作 `ae5i_device_ops_t`

```c
typedef struct ae5i_device_ops {
    const char *path;   // 精确路径，或以 '*' 结尾表示前缀匹配
    int priority;
    int (*open)(void **ctx, const char *path, int flags, mode_t mode);
    ssize_t (*read)(void *ctx, void *buf, size_t count);
    ssize_t (*write)(void *ctx, const void *buf, size_t count);
    int (*ioctl)(void *ctx, unsigned long request, void *arg);
    int (*close)(void *ctx);
} ae5i_device_ops_t;
```

- `open` 返回 0 成功；返回负 errno 失败；路径不归本插件处理返回 `-ENOENT`。
- 核心为每次成功 open 分配内部 fd（>=1000），后续按 fd 路由。
- 同一路径只交给第一个匹配插件（按插件与设备 priority 降序）。
- `close` 必须释放 `ctx`；核心只调用一次。
- `ioctl` 的 `arg` 现在是 `void *`（ABI v2 与旧版 `unsigned long` 不同，迁移旧插件时注意）。

## 5. 触发器接口（自定义固件功能）

固件个性化功能（通知、来电、CarPlay 事件、自定义按键宏等）用「插件 `on_trigger` + manifest.json」扩展，**不需要改 Host**。

1. 在插件结构填写 `triggers` / `trigger_count` / `on_trigger`：

```c
static const char *const g_triggers[] = { "notify", "call", "hangup" };

static int my_on_trigger(const char *trigger, const char *arg) {
    if (strcmp(trigger, "notify") == 0) {
        g_host->signal_set("phone.notify_count", ++g_count);
        // 在这里对接固件私有接口：写 socket / Binder / 文件信号 / 蓝牙协议等
        return 0;
    }
    return -2;
}
```

2. 在 `guest/plugins/<id>/manifest.json` 声明按钮（构建时复制到 `rootfs/triggers/<id>.json`）：

```json
{
  "schema": 1,
  "id": "iphone_notify",
  "title": "iPhone 通知",
  "description": "示例：模拟通知/来电",
  "triggers": [
    { "id": "notify", "label": "模拟通知", "arg": "微信: 新消息" },
    { "id": "call",   "label": "模拟来电", "arg": "138****0000" },
    { "id": "hangup", "label": "清除/挂断", "arg": "" }
  ]
}
```

Host 启动时读取所有 manifest，在右侧「插件触发器」卡片生成按钮。点击后经串口发送：

```
TRIGGER <seq> <manifest_id> <trigger_id> <arg...>
```

init simctl 原子写 `/tmp/sp/trigger`，核心 `trigger_dispatch_thread` 每 50ms 轮询、按 seq 去重并调用对应插件 `on_trigger`。

## 6. 参考实现

- 模型插件：`guest/plugins/controller/controller_plugin.c`、`battery`、`switches`、`hall`。
- 配置驱动传感器：`guest/plugins/tpms/tpms_plugin.c`、`thermals`、`abs_tcs`。
- 协议桥：`guest/plugins/cfcp/cfcp_plugin.c`。
- 触发器范例：`guest/plugins/iphone_notify/iphone_notify_plugin.c` + `manifest.json`（固件带 `/usr/local/bin/zancsd` 时写 `/tmp/ae5i-ancs.events`，经 `guest/mocks/bt_ipc_ancs_mock.c` 生成的 `libbt-ipc-ancs-mock.so` 走原厂 ANCS 回调协议 → zancsd → `zlink-notify.log` → Qt toast；无 zancsd 的旧固件直写通知文件）。
- DEVICE 模板：`guest/examples/example_sensor.c`（`make example`）。

## 7. 编写与打包流程

1. 新建 `guest/plugins/<id>/<name>_plugin.c`（和可选 `manifest.json`）。
2. 在 `guest/Makefile` 的 `PLUGINS` 追加 `<id>`；`make guest` 会自动编译 `.so`、拷贝 manifest 到 `rootfs/triggers/`。
3. 如需默认配置，在 `platform/etc/ae5i-sim/<id>.conf` 添加。
4. `./scripts/package_dmg.sh` 会重新编译 guest 并把运行时打进 APP。

## 8. 调试与禁用

- 禁用插件：`AE5I_SIM_DISABLE="cfcp,iphone_notify"`（逗号分隔 id）。
- 替换插件目录：`AE5I_SIM_PLUGIN_DIR=/tmp/my-plugins`。
- 状态/日志目录：`AE5I_SIM_STATE_DIR=/tmp/sp2`。
- 日志：`{state_dir}/log/ae5i-sim-core.log`、`ae5i-sim.log`；控制台日志 `/tmp/ae5i-console.log` 中可见 `[ae5i-sim:core]` / `[cfcp-sim]` / `[iphone_notify]` 等前缀。

## 9. 约束

- 插件运行在注入 Launcher 的 `LD_PRELOAD` 进程中；文件/网络等系统调用可能被核心拦截，读取状态文件/配置建议使用 `sim_common.h` 里的 raw syscall 辅助函数。
- 只在目标 ARMv7 hard-float、旧 glibc 环境编译；链接使用目标 sysroot 的 libc（见 `guest/Makefile`）。
- 插件的全局变量、信号名、配置 key 请加自己的 id 前缀，避免与其它插件冲突。
- ABI 变更时递增 `AE5I_SIM_PLUGIN_ABI_VERSION`；核心会拒绝 `abi_version` 不匹配的插件。
